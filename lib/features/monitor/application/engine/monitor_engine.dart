import 'dart:async';
import 'dart:math';
import 'dart:ui' show Size;

import 'package:flutter/foundation.dart';

import '../../../camera_catalog/domain/camera_device.dart';
import '../../domain/reconnect_policy.dart';
import '../../domain/rtsp_failure_message.dart';
import '../../domain/rtsp_latency_guard.dart';
import '../../domain/rtsp_playback_health.dart';
import '../../domain/rtsp_render_size.dart';
import '../diagnostics/session_metrics.dart';
import '../rtsp_connection_coordinator.dart';
import 'engine_flags.dart';
import 'playback_adapter.dart';

enum CameraPlaybackStatus {
  idle,
  connecting,
  playing,
  reconnecting,
  error,
  paused,
}

abstract class MonitorEngine {
  final ValueNotifier<CameraPlaybackStatus> status = ValueNotifier(
    CameraPlaybackStatus.idle,
  );
  final ValueNotifier<String?> error = ValueNotifier(null);
  final ValueNotifier<bool> firstFrameRendered = ValueNotifier(false);

  PlaybackAdapter? get playback;
  int get generation;
  int get reconnectAttempts;
  int? get firstFrameLatencyMs;
  Duration? get nextRetryDelay;
  String? get hardwareDecoder;
  int? get droppedFrames;
  bool get isBackground;
  bool authenticationFailed = false;
  CameraDevice? get currentCamera => null;
  bool? get currentMainStream => null;

  void attachMetrics(SessionMetricsTrack metrics);
  Future<void> setBackground(bool background);
  Future<void> refreshDiagnostics();
  void updateRenderBox(Size physicalSize);
  void updateConnectionPriority(int priority) {}
  Future<void> start();
  Future<void> pause();
  Future<void> disposeSession();
}

class LegacyMonitorEngine extends MonitorEngine {
  LegacyMonitorEngine({
    required this.createPlayback,
    required this.notifyListeners,
    required this.liveTuningEnabled,
    required this.firstFrameTimeout,
    required this.retryEnabled,
    required this.connectionCoordinator,
    required this.connectionPriority,
    this.closeTimeout = const Duration(seconds: 10),
  });

  final PlaybackAdapter Function() createPlayback;
  final VoidCallback notifyListeners;
  final bool Function() liveTuningEnabled;
  final Duration firstFrameTimeout;
  final bool retryEnabled;
  final RtspConnectionCoordinator? connectionCoordinator;
  int connectionPriority;
  final Duration closeTimeout;

  RtspConnectionTicket? _connectionTicket;
  PlaybackAdapter? _playback;

  @override
  PlaybackAdapter? get playback => _playback;

  StreamSubscription<String>? _errorSubscription;
  StreamSubscription<bool>? _playingSubscription;
  StreamSubscription<Duration>? _positionSubscription;
  StreamSubscription<void>? _videoSizeSubscription;
  Timer? _retryTimer;
  Timer? _progressTimer;
  Future<void>? _starting;
  Future<void>? _closing;
  (PlaybackAdapter, RtspConnectionLease)? _openSlot;
  final Map<PlaybackAdapter, Future<void>> _closings = {};
  Future<void>? _disposing;
  int _generation = 0;
  int _failures = 0;
  int _totalReconnectAttempts = 0;
  bool _disposed = false;
  bool _background = false;
  int? _firstFrameLatencyMs;
  Duration? _nextRetryDelay;
  final _health = RtspPlaybackHealth();
  final _healthClock = Stopwatch()..start();
  bool _checkingHealth = false;
  String? _hardwareDecoder;
  int? _droppedFrames;
  String? _lastDecodeError;
  final _latencyGuard = RtspLatencyGuard();
  Size? _renderBox;
  RtspRenderSize? _renderSize;
  bool _resizing = false;
  SessionMetricsTrack _metrics = SessionMetricsTrack.disabled;

  @override
  int get generation => _generation;
  @override
  int get reconnectAttempts => _totalReconnectAttempts;
  @override
  int? get firstFrameLatencyMs => _firstFrameLatencyMs;
  @override
  Duration? get nextRetryDelay => _nextRetryDelay;
  @override
  String? get hardwareDecoder => _hardwareDecoder;
  @override
  int? get droppedFrames => _droppedFrames;
  @override
  bool get isBackground => _background;

  @override
  void attachMetrics(SessionMetricsTrack metrics) {
    if (_disposed) return;
    _metrics = metrics;
    metrics.bindSampler(_sampleMetrics);
  }

  @override
  Future<void> setBackground(bool background) {
    if (_disposed) return Future.value();
    _background = background;
    if (!firstFrameRendered.value) return Future.value();
    return _playback?.setDecodeBudget(background) ?? Future.value();
  }

  @override
  Future<void> refreshDiagnostics() async {
    final current = _playback;
    if (_disposed ||
        current == null ||
        !current.supportsDiagnostics ||
        !firstFrameRendered.value) {
      return;
    }
    final decoder = await current.readHardwareDecoder();
    if (_disposed || !identical(_playback, current)) return;
    _hardwareDecoder = decoder;
    final dropped = await current.readDroppedFrames();
    if (!_disposed && identical(_playback, current)) _droppedFrames = dropped;
  }

  @override
  Future<void> start() {
    if (_disposed) return Future.value();
    if (status.value == CameraPlaybackStatus.playing && _playback != null) {
      return Future.value();
    }
    final pending = _starting;
    if (pending != null) {
      if (status.value == CameraPlaybackStatus.paused ||
          status.value == CameraPlaybackStatus.error ||
          status.value == CameraPlaybackStatus.reconnecting) {
        return pending.then((_) async {
          if (_disposed ||
              status.value == CameraPlaybackStatus.playing ||
              status.value == CameraPlaybackStatus.connecting) {
            return;
          }
          await start();
        });
      }
      return pending;
    }
    final operation = _start();
    late final Future<void> tracked;
    tracked = operation.whenComplete(() {
      if (identical(_starting, tracked)) _starting = null;
    });
    _starting = tracked;
    return tracked;
  }

  Future<void> _start() async {
    _retryTimer?.cancel();
    _progressTimer?.cancel();
    _nextRetryDelay = null;
    authenticationFailed = false;
    _hardwareDecoder = null;
    _droppedFrames = null;
    _lastDecodeError = null;
    final generation = ++_generation;
    _renderSize = null;
    _resizing = false;
    _metrics.requested(generation);
    final started = Stopwatch();
    RtspConnectionLease? lease;
    status.value = _failures == 0
        ? CameraPlaybackStatus.connecting
        : CameraPlaybackStatus.reconnecting;
    error.value = null;
    firstFrameRendered.value = false;
    notifyListeners();
    try {
      final closing = _closing;
      if (closing != null) await closing;
      if (generation != _generation || _disposed) return;
      final coordinator = connectionCoordinator;
      if (coordinator != null) {
        final ticket = coordinator.request(priority: connectionPriority);
        _connectionTicket = ticket;
        lease = await ticket.ready;
        if (identical(_connectionTicket, ticket)) _connectionTicket = null;
        if (lease == null || generation != _generation || _disposed) return;
      }
      _metrics.admitted(generation);
      started.start();

      final playback = createPlayback();
      _playback = playback;
      await playback.prepare(liveTuning: liveTuningEnabled());
      if (generation != _generation || _disposed) {
        unawaited(_closePlayback(playback));
        return;
      }
      playback.attachSurface();
      notifyListeners();
      if (generation != _generation || _disposed) return;
      _errorSubscription = playback.errors.listen((message) {
        if (generation != _generation || _disposed) return;
        if (firstFrameRendered.value && playback.playing) return;
        if (RtspFailureMessage.isDecodeError(message)) {
          _lastDecodeError = message;
          return;
        }
        authenticationFailed = RtspFailureMessage.isAuthenticationFailure(
          message,
        );
        _markFailure(
          RtspFailureMessage.describe(message),
          retry: RtspFailureMessage.canRetry(message),
        );
      });
      _positionSubscription = playback.positions.listen((position) {
        if (generation != _generation || _disposed) return;
        _health.positionChanged(position, _healthClock.elapsed);
      });
      if (_sizedTextures) {
        _videoSizeSubscription = playback.videoSizeChanges.listen((_) {
          if (firstFrameRendered.value) {
            unawaited(_applyRenderSize(playback, generation));
          }
        });
      }
      _latencyGuard.reset();
      _progressTimer = Timer.periodic(const Duration(seconds: 5), (_) {
        unawaited(_checkPlaybackHealth(playback, generation));
        if (liveTuningEnabled()) unawaited(_checkLatency(playback, generation));
      });
      _playingSubscription = playback.playingEvents.listen((playing) {
        if (generation != _generation || _disposed) return;
        if (playing) {
          _metrics.playing(generation);
          status.value = CameraPlaybackStatus.playing;
          error.value = null;
        }
        notifyListeners();
      });
      if (generation != _generation || _disposed) {
        unawaited(_closePlayback(playback));
        return;
      }
      lease?.release();
      lease = null;
      if (coordinator != null && coordinator.capsOpens) {
        final ticket = coordinator.requestOpen(priority: connectionPriority);
        _connectionTicket = ticket;
        final openLease = await ticket.ready;
        if (identical(_connectionTicket, ticket)) _connectionTicket = null;
        if (openLease == null || generation != _generation || _disposed) {
          if (openLease != null) _openSlot = (playback, openLease);
          unawaited(_closePlayback(playback));
          return;
        }
        _openSlot = (playback, openLease);
      }
      _metrics.opening(generation);
      await playback.open().timeout(firstFrameTimeout);
      if (generation != _generation || _disposed) return;
      await playback.disableAudio().timeout(firstFrameTimeout);
      if (generation != _generation || _disposed) return;
      await playback
          .waitForFirstFrame(
            isCurrent: () => generation == _generation && !_disposed,
            onSignal: () => _metrics.frameSignal(generation),
          )
          .timeout(firstFrameTimeout);
      if (generation == _generation && !_disposed) {
        _releaseOpenSlot(playback);
        final budget = playback.setDecodeBudget(_background);
        _firstFrameLatencyMs = started.elapsedMilliseconds;
        _failures = 0;
        _health.begin(_healthClock.elapsed);
        _metrics.ready(
          generation,
          inputWidth: playback.width,
          inputHeight: playback.height,
        );
        unawaited(_applyRenderSize(playback, generation));
        if (generation != _generation || _disposed) return;
        firstFrameRendered.value = true;
        if (generation != _generation || _disposed) return;
        status.value = CameraPlaybackStatus.playing;
        error.value = null;
        notifyListeners();
        await budget;
      }
    } on Object catch (exception) {
      if (generation == _generation && !_disposed) {
        final decodeError = _lastDecodeError;
        final failure = exception is TimeoutException && decodeError != null
            ? decodeError
            : exception;
        authenticationFailed = RtspFailureMessage.isAuthenticationFailure(
          failure,
        );
        _markFailure(
          RtspFailureMessage.describe(failure),
          retry: RtspFailureMessage.canRetry(failure),
        );
      }
    } finally {
      lease?.release();
    }
  }

  Future<void> _checkPlaybackHealth(
    PlaybackAdapter playback,
    int generation,
  ) async {
    if (_disposed ||
        generation != _generation ||
        !firstFrameRendered.value ||
        _checkingHealth) {
      return;
    }
    final now = _healthClock.elapsed;
    if (!_health.needsProbe(now) &&
        playback.playing &&
        !playback.buffering &&
        !playback.completed) {
      return;
    }
    _checkingHealth = true;
    try {
      final sample = await playback.probeHealth();
      if (_disposed ||
          generation != _generation ||
          !identical(_playback, playback)) {
        return;
      }
      if (_health.isStalled(
        _healthClock.elapsed,
        playing: playback.playing,
        buffering: playback.buffering,
        videoPts: sample.videoPts,
        inputBytesPerSecond: sample.inputBytesPerSecond,
        endOfStream: playback.completed,
      )) {
        _markFailure(
          'O vídeo parou de responder. Tentando restabelecer a conexão.',
        );
      }
    } finally {
      _checkingHealth = false;
    }
  }

  static final bool _sizedTextures = EngineFlags.current.sizesTextures;

  @override
  void updateConnectionPriority(int priority) {
    if (connectionCoordinator?.capsOpens != true) return;
    connectionPriority = priority;
    _connectionTicket?.priority = priority;
  }

  @override
  void updateRenderBox(Size physicalSize) {
    if (!_sizedTextures ||
        _disposed ||
        !physicalSize.isFinite ||
        physicalSize.isEmpty) {
      return;
    }
    _renderBox = physicalSize;
    final playback = _playback;
    if (playback != null && firstFrameRendered.value) {
      unawaited(_applyRenderSize(playback, _generation));
    }
  }

  ({Size box, int width, int height})? _renderRequest(
    PlaybackAdapter playback,
  ) {
    final box = _renderBox;
    final width = playback.width;
    final height = playback.height;
    if (box == null ||
        width == null ||
        height == null ||
        width <= 0 ||
        height <= 0) {
      return null;
    }
    return (box: box, width: width, height: height);
  }

  Future<void> _applyRenderSize(
    PlaybackAdapter playback,
    int generation,
  ) async {
    bool isCurrent() =>
        !_disposed &&
        generation == _generation &&
        identical(_playback, playback);
    if (_resizing || !isCurrent()) return;
    _resizing = true;
    try {
      var request = _renderRequest(playback);
      while (request != null && isCurrent()) {
        final target = RtspRenderSize.fit(
          videoWidth: request.width,
          videoHeight: request.height,
          boxWidth: request.box.width,
          boxHeight: request.box.height,
        );
        if (target == _renderSize || (target?.closeTo(_renderSize) ?? false)) {
          return;
        }
        var applied = false;
        try {
          await playback.setTextureSize(target);
          applied = true;
        } on Object {
          applied = false;
        }
        if (!isCurrent()) return;
        if (applied) {
          _renderSize = target;
          _metrics.textureSized(
            generation,
            width: target?.width ?? request.width,
            height: target?.height ?? request.height,
          );
        }
        final latest = _renderRequest(playback);
        if (latest == request) return;
        request = latest;
      }
    } finally {
      if (isCurrent()) _resizing = false;
    }
  }

  Future<void> _checkLatency(PlaybackAdapter playback, int generation) async {
    if (_disposed || generation != _generation || !firstFrameRendered.value) {
      return;
    }
    final buffered = await playback.probeLatency();
    if (_disposed ||
        generation != _generation ||
        !identical(_playback, playback)) {
      return;
    }
    if (_latencyGuard.shouldResync(buffered)) {
      _markFailure('Atualizando a imagem para o ao vivo.');
    }
  }

  @override
  Future<void> pause() async {
    if (_disposed) return;
    ++_generation;
    _metrics.ended(SessionEndReason.pause);
    _connectionTicket?.cancel();
    _connectionTicket = null;
    _retryTimer?.cancel();
    _progressTimer?.cancel();
    _nextRetryDelay = null;
    _playback?.releaseDecodeBudget();
    final playback = _playback;
    _playback = null;
    firstFrameRendered.value = false;
    await _errorSubscription?.cancel();
    await _playingSubscription?.cancel();
    await _positionSubscription?.cancel();
    await _videoSizeSubscription?.cancel();
    _errorSubscription = null;
    _playingSubscription = null;
    _positionSubscription = null;
    _videoSizeSubscription = null;
    if (playback != null) {
      await _closePlayback(playback);
    }
    if (!_disposed) {
      status.value = CameraPlaybackStatus.paused;
      notifyListeners();
    }
  }

  @override
  Future<void> disposeSession() => _disposing ??= _disposeSession();

  Future<void> _disposeSession() async {
    _disposed = true;
    _metrics.close();
    _playback?.releaseDecodeBudget();
    ++_generation;
    _connectionTicket?.cancel();
    _connectionTicket = null;
    _retryTimer?.cancel();
    _progressTimer?.cancel();
    await _errorSubscription?.cancel();
    await _playingSubscription?.cancel();
    await _positionSubscription?.cancel();
    await _videoSizeSubscription?.cancel();
    final playback = _playback;
    _playback = null;
    if (playback != null) await _closePlayback(playback);
    final closing = _closing;
    if (closing != null) await closing;
    status.value = CameraPlaybackStatus.idle;
    notifyListeners();
  }

  Future<void> _sampleMetrics() async {
    final metrics = _metrics;
    if (!metrics.enabled || _disposed) return;
    final generation = _generation;
    final playback = _playback;
    final live = firstFrameRendered.value;

    final sample = await (live ? playback?.probeMetrics() : null);
    if (_disposed ||
        generation != _generation ||
        !identical(_playback, playback)) {
      return;
    }
    MetricValue<int> dimension(int? value) => !live
        ? const MetricUnknown()
        : value == null || value <= 0
        ? const MetricUnavailable()
        : MetricKnown(value);
    metrics.sample(
      SessionProbe(
        generation: generation,
        active: live,
        reconnects: _totalReconnectAttempts,
        inputWidth: dimension(playback?.width),
        inputHeight: dimension(playback?.height),
        decoder: sample?.decoder ?? const MetricUnknown(),
        decodeDrops: sample?.decodeDrops ?? const MetricUnknown(),
        renderDrops: sample?.renderDrops ?? const MetricUnknown(),
        textureId: sample?.textureId ?? const MetricUnknown(),
        nominalFps: !live
            ? const MetricUnknown()
            : switch (playback?.currentFramesPerSecond) {
                final double fps => MetricKnown(fps),
                _ => const MetricUnavailable(),
              },
        estimatedVfFps: sample?.estimatedVfFps ?? const MetricUnknown(),
        networkIssue: live
            ? playback != null &&
                  (playback.buffering ||
                      !playback.playing ||
                      playback.completed)
            : null,
        background: _background,
        mpvOptions: sample?.mpvOptions,
      ),
    );
  }

  void _markFailure(String message, {bool retry = true}) {
    ++_generation;
    _metrics.ended(SessionEndReason.failure);
    _playback?.releaseDecodeBudget();
    _connectionTicket?.cancel();
    _connectionTicket = null;
    final oldPlayback = _playback;
    _progressTimer?.cancel();
    _playback = null;
    firstFrameRendered.value = false;
    _errorSubscription?.cancel();
    _playingSubscription?.cancel();
    _positionSubscription?.cancel();
    _videoSizeSubscription?.cancel();
    _errorSubscription = null;
    _playingSubscription = null;
    _positionSubscription = null;
    _videoSizeSubscription = null;
    if (oldPlayback != null) unawaited(_closePlayback(oldPlayback));
    _failures++;
    error.value = message;
    status.value = retryEnabled && retry
        ? CameraPlaybackStatus.reconnecting
        : CameraPlaybackStatus.error;
    if (retryEnabled && retry) _scheduleRetry();
    notifyListeners();
  }

  void _scheduleRetry() {
    _retryTimer?.cancel();
    _nextRetryDelay = _retryDelay();
    _retryTimer = Timer(_nextRetryDelay!, () {
      if (!_disposed) {
        _totalReconnectAttempts++;
        start();
      }
    });
  }

  Duration _retryDelay() {
    return ReconnectPolicy.delayFor(
      _failures,
      jitterFactor: Random.secure().nextDouble(),
    );
  }

  void _releaseOpenSlot(PlaybackAdapter playback) {
    final slot = _openSlot;
    if (slot == null || !identical(slot.$1, playback)) return;
    _openSlot = null;
    slot.$2.release();
  }

  Future<void> _closePlayback(PlaybackAdapter playback) {
    if (_closings[playback] case final pending?) return pending;
    final previous = _closing;
    final coordinator = connectionCoordinator;
    late final Future<void> closing;
    closing = () async {
      if (previous != null) await previous;
      var stuck = false;
      final deadline = Timer(closeTimeout, () {
        stuck = true;
        coordinator?.markStuck();
        _releaseOpenSlot(playback);
      });
      try {
        await playback.close();
      } finally {
        deadline.cancel();
        if (stuck) coordinator?.clearStuck();
        _releaseOpenSlot(playback);
        if (identical(_closings[playback], closing)) _closings.remove(playback);
      }
    }();
    _closings[playback] = closing;
    _closing = closing;
    return closing;
  }
}
