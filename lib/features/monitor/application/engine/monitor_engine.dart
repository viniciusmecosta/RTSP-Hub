import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math';
import 'dart:ui' show Size;

import 'package:flutter/foundation.dart';

import '../../domain/reconnect_policy.dart';
import '../../domain/rtsp_failure_message.dart';
import '../../domain/rtsp_latency_guard.dart';
import '../../domain/rtsp_playback_health.dart';
import '../../domain/rtsp_render_size.dart';
import '../diagnostics/session_metrics.dart';
import '../rtsp_connection_coordinator.dart';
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
  int get reconnectAttempts;
  int? get firstFrameLatencyMs;
  Duration? get nextRetryDelay;
  String? get hardwareDecoder;
  int? get droppedFrames;
  bool get isBackground;
  bool authenticationFailed = false;

  void attachMetrics(SessionMetricsTrack metrics);
  Future<void> setBackground(bool background);
  Future<void> refreshDiagnostics();
  void updateRenderBox(Size physicalSize);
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
  });

  final PlaybackAdapter Function() createPlayback;
  final VoidCallback notifyListeners;
  final bool Function() liveTuningEnabled;
  final Duration firstFrameTimeout;
  final bool retryEnabled;
  final RtspConnectionCoordinator? connectionCoordinator;
  final int connectionPriority;

  RtspConnectionTicket? _connectionTicket;
  PlaybackAdapter? _playback;

  @override
  PlaybackAdapter? get playback => _playback;

  StreamSubscription<String>? _errorSubscription;
  StreamSubscription<bool>? _playingSubscription;
  StreamSubscription<Duration>? _positionSubscription;
  Timer? _retryTimer;
  Timer? _progressTimer;
  Future<void>? _starting;
  Future<void>? _closing;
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
  SessionMetricsTrack _metrics = SessionMetricsTrack.disabled;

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
        await _closePlayback(playback);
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
        await playback.close();
        return;
      }
      lease?.release();
      lease = null;
      _metrics.opening(generation);
      await playback.open().timeout(firstFrameTimeout);
      if (generation != _generation || _disposed) return;
      await playback.disableAudio();
      if (generation != _generation || _disposed) return;
      await playback
          .waitForFirstFrame(
            isCurrent: () => generation == _generation && !_disposed,
            onSignal: () => _metrics.frameSignal(generation),
          )
          .timeout(firstFrameTimeout);
      if (generation == _generation && !_disposed) {
        await playback.setDecodeBudget(_background);
        if (generation != _generation || _disposed) return;
        _renderSize = null;
        _applyRenderSize();
        _firstFrameLatencyMs = started.elapsedMilliseconds;
        _failures = 0;
        _health.begin(_healthClock.elapsed);
        firstFrameRendered.value = true;
        _metrics.ready(
          generation,
          inputWidth: playback.width,
          inputHeight: playback.height,
        );
        status.value = CameraPlaybackStatus.playing;
        error.value = null;
        notifyListeners();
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

  static final bool _sizedTextures = !kIsWeb && Platform.isLinux;

  @override
  void updateRenderBox(Size physicalSize) {
    if (!_sizedTextures || _disposed) return;
    _renderBox = physicalSize;
    _applyRenderSize();
  }

  void _applyRenderSize() {
    final box = _renderBox;
    final playback = _playback;
    if (box == null || playback == null || !firstFrameRendered.value) return;
    final videoWidth = playback.width;
    final videoHeight = playback.height;
    if (videoWidth == null || videoHeight == null) return;
    final target = RtspRenderSize.fit(
      videoWidth: videoWidth,
      videoHeight: videoHeight,
      boxWidth: box.width,
      boxHeight: box.height,
    );
    final current = _renderSize;
    if (target == current) return;
    if (target != null && target.closeTo(current)) return;
    _renderSize = target;
    _metrics.textureSized(
      _generation,
      width: target?.width ?? videoWidth,
      height: target?.height ?? videoHeight,
    );

    unawaited(playback.setTextureSize(target).catchError((Object _) {}));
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
    _errorSubscription = null;
    _playingSubscription = null;
    _positionSubscription = null;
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
    _errorSubscription = null;
    _playingSubscription = null;
    _positionSubscription = null;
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

  Future<void> _closePlayback(PlaybackAdapter playback) {
    final previous = _closing;
    final closing = () async {
      if (previous != null) await previous;
      await playback.close();
    }();
    _closing = closing;
    return closing;
  }
}
