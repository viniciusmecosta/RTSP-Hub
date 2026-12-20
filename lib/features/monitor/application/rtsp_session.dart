import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math';
import 'dart:ui' show Rect, Size;

import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../../camera_catalog/domain/camera_device.dart';
import '../domain/rtsp_buffer_policy.dart';
import '../domain/reconnect_policy.dart';
import '../domain/rtsp_failure_message.dart';
import '../domain/rtsp_latency_guard.dart';
import '../domain/rtsp_live_tuning.dart';
import '../domain/rtsp_render_size.dart';
import '../domain/rtsp_stream_uri.dart';
import '../domain/rtsp_playback_health.dart';
import 'diagnostics/session_metrics.dart';
import 'engine/legacy_player_factory.dart';
import 'rtsp_connection_coordinator.dart';
import 'rtsp_decode_budget.dart';

enum CameraPlaybackStatus {
  idle,
  connecting,
  playing,
  reconnecting,
  error,
  paused,
}

class RtspSession extends ChangeNotifier {
  RtspSession({
    required this.camera,
    required this.password,
    required this.defaultPort,
    required this.bufferMs,
    required this.useMainStream,
    this.firstFrameTimeout = const Duration(seconds: 8),
    this.retryEnabled = true,
    this.connectionCoordinator,
    this.connectionPriority = 0,
    this.playerFactory = const LegacyPlayerFactory(),
  });

  static const _protocolWhitelist = [
    'rtsp',
    'tcp',
    'udp',
    'rtp',
    'tls',
    'crypto',
    'data',
    'file',
  ];

  static final bool _desktop =
      !kIsWeb && (Platform.isLinux || Platform.isWindows || Platform.isMacOS);

  static bool televisionDevice = false;

  static bool get liveTuningEnabled => _desktop || televisionDevice;

  static final String? _hwdecOverride = _desktop
      ? RtspLiveTuning.hwdecOverride(Platform.environment)
      : null;

  static final bool _softwareVideo =
      _desktop && RtspLiveTuning.softwareVideo(Platform.environment);

  final CameraDevice camera;
  final String? password;
  final int defaultPort;
  final int bufferMs;
  final bool useMainStream;
  final Duration firstFrameTimeout;
  final bool retryEnabled;
  final RtspConnectionCoordinator? connectionCoordinator;
  final int connectionPriority;
  final LegacyPlayerFactory playerFactory;
  RtspConnectionTicket? _connectionTicket;
  final ValueNotifier<CameraPlaybackStatus> status = ValueNotifier(
    CameraPlaybackStatus.idle,
  );
  final ValueNotifier<String?> error = ValueNotifier(null);
  final ValueNotifier<bool> firstFrameRendered = ValueNotifier(false);
  Player? _player;
  VideoController? _videoController;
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
  RtspDecodeBudget? _decodeBudget;
  int? _firstFrameLatencyMs;
  Duration? _nextRetryDelay;
  final _health = RtspPlaybackHealth();
  final _healthClock = Stopwatch()..start();
  final _unavailableHealthProperties = <String>{};
  bool _checkingHealth = false;
  bool authenticationFailed = false;
  String? _hardwareDecoder;
  int? _droppedFrames;
  String? _lastDecodeError;
  final _latencyGuard = RtspLatencyGuard();
  Size? _renderBox;
  RtspRenderSize? _renderSize;
  SessionMetricsTrack _metrics = SessionMetricsTrack.disabled;

  static bool hasRenderableFrame({
    required Rect? videoRect,
    required int? videoWidth,
    required int? videoHeight,
  }) {
    final hasRect =
        videoRect != null && videoRect.width > 1.0 && videoRect.height > 1.0;
    final hasDimensions =
        videoWidth != null &&
        videoWidth > 0 &&
        videoHeight != null &&
        videoHeight > 0;
    return hasRect && hasDimensions;
  }

  Player? get player => _player;
  VideoController? get videoController => _videoController;
  int get reconnectAttempts => _totalReconnectAttempts;
  int? get firstFrameLatencyMs => _firstFrameLatencyMs;
  Duration? get nextRetryDelay => _nextRetryDelay;
  String? get hardwareDecoder => _hardwareDecoder;
  int? get droppedFrames => _droppedFrames;
  bool get isBackground => _background;

  void attachMetrics(SessionMetricsTrack metrics) {
    if (_disposed) return;
    _metrics = metrics;
    metrics.bindSampler(_sampleMetrics);
  }

  Future<void> setBackground(bool background) {
    if (_disposed) return Future.value();
    _background = background;
    if (!firstFrameRendered.value) return Future.value();
    return _decodeBudget?.setBackground(background) ?? Future.value();
  }

  Future<void> refreshDiagnostics() async {
    final currentPlayer = _player;
    final backend = currentPlayer?.platform;
    if (_disposed || backend is! NativePlayer || !firstFrameRendered.value) {
      return;
    }
    try {
      final decoder = await backend.getProperty('hwdec-current');
      if (identical(_player, currentPlayer)) _hardwareDecoder = decoder;
    } on Object {
      if (identical(_player, currentPlayer)) _hardwareDecoder = null;
    }
    try {
      final rendered = await backend.getProperty('frame-drop-count');
      final decoded = await backend.getProperty('decoder-frame-drop-count');
      if (identical(_player, currentPlayer)) {
        _droppedFrames =
            (int.tryParse(rendered) ?? 0) + (int.tryParse(decoded) ?? 0);
      }
    } on Object {
      if (identical(_player, currentPlayer)) _droppedFrames = null;
    }
  }

  String? get currentResolution {
    final player = _player;
    if (player == null) return null;
    final track = player.state.tracks.video.firstWhere(
      (item) => item.id != 'auto' && item.id != 'no',
      orElse: () => player.state.track.video,
    );
    final width = track.w ?? player.state.videoParams.w;
    final height = track.h ?? player.state.videoParams.h;
    return width == null || height == null ? null : '$width×$height';
  }

  double? get currentFramesPerSecond {
    final player = _player;
    if (player == null) return null;
    final track = player.state.tracks.video.firstWhere(
      (item) => item.id != 'auto' && item.id != 'no',
      orElse: () => player.state.track.video,
    );
    final fps = track.fps;
    return fps == null || fps <= 0 ? null : fps;
  }

  int? get currentBitrate {
    final player = _player;
    if (player == null) return null;
    final bitrate = player.state.tracks.video
        .firstWhere(
          (item) => item.id != 'auto' && item.id != 'no',
          orElse: () => player.state.track.video,
        )
        .bitrate;
    return bitrate == null || bitrate <= 0 ? null : bitrate;
  }

  Future<void> start() {
    if (_disposed) return Future.value();
    if (status.value == CameraPlaybackStatus.playing && _player != null) {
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
    _unavailableHealthProperties.clear();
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
      final player = playerFactory.createPlayer(
        PlayerConfiguration(
          bufferSize: RtspBufferPolicy.bytesFor(
            targetMilliseconds: bufferMs,
            mainStream: useMainStream,
          ),
          muted: true,
          logLevel: MPVLogLevel.error,
          protocolWhitelist: _protocolWhitelist,
        ),
      );
      _player = player;
      final backend = player.platform;
      if (backend is NativePlayer) {
        final tuning = {
          if (liveTuningEnabled)
            ...RtspLiveTuning.properties(protocolWhitelist: _protocolWhitelist)
          else
            'cache-on-disk': 'no',
          'aid': 'no',
        };
        for (final entry in tuning.entries) {
          await backend
              .setProperty(entry.key, entry.value)
              .timeout(firstFrameTimeout);
        }
        _decodeBudget = RtspDecodeBudget(
          applySkipFrame: (value) => backend.setProperty(
            'vd-lavc-skipframe',
            value,
            waitForInitialization: false,
          ),
        );
      }
      if (generation != _generation || _disposed) {
        await _closePlayer(player);
        return;
      }
      _videoController = playerFactory.createController(
        player,
        VideoControllerConfiguration(
          enableHardwareAcceleration: !_softwareVideo,
          hwdec: _hwdecOverride,
        ),
      );
      notifyListeners();
      _errorSubscription = player.stream.error.listen((message) {
        if (generation != _generation || _disposed) return;
        if (firstFrameRendered.value && player.state.playing) return;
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
      _positionSubscription = player.stream.position.listen((position) {
        if (generation != _generation || _disposed) return;
        _health.positionChanged(position, _healthClock.elapsed);
      });
      _latencyGuard.reset();
      _progressTimer = Timer.periodic(const Duration(seconds: 5), (_) {
        unawaited(_checkPlaybackHealth(player, generation));
        if (liveTuningEnabled) unawaited(_checkLatency(player, generation));
      });
      _playingSubscription = player.stream.playing.listen((playing) {
        if (generation != _generation || _disposed) return;
        if (playing) {
          _metrics.playing(generation);
          status.value = CameraPlaybackStatus.playing;
          error.value = null;
        }
        notifyListeners();
      });
      if (generation != _generation || _disposed) {
        await _disposePlayer(player);
        return;
      }
      lease?.release();
      lease = null;
      _metrics.opening(generation);
      await player
          .open(Media(_streamUri.toString()), play: true)
          .timeout(firstFrameTimeout);
      if (generation != _generation || _disposed) return;
      await player.setAudioTrack(AudioTrack.no());
      final controller = _videoController;
      if (controller == null || generation != _generation || _disposed) return;
      await _waitForFirstRenderableFrame(
        player,
        controller,
        generation,
      ).timeout(firstFrameTimeout);
      if (generation == _generation && !_disposed) {
        await _decodeBudget?.setBackground(_background);
        if (generation != _generation || _disposed) return;
        _renderSize = null;
        _applyRenderSize();
        _firstFrameLatencyMs = started.elapsedMilliseconds;
        _failures = 0;
        _health.begin(_healthClock.elapsed);
        firstFrameRendered.value = true;
        _metrics.ready(
          generation,
          inputWidth: player.state.width,
          inputHeight: player.state.height,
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

  Future<void> _waitForFirstRenderableFrame(
    Player player,
    VideoController controller,
    int generation,
  ) async {
    await controller.waitUntilFirstFrameRendered;
    if (generation != _generation || _disposed) return;
    _metrics.frameSignal(generation);
    bool isReady() => hasRenderableFrame(
      videoRect: controller.rect.value,
      videoWidth: player.state.width,
      videoHeight: player.state.height,
    );
    if (isReady()) return;
    final completer = Completer<void>();
    void check() {
      if (!completer.isCompleted &&
          (generation != _generation || _disposed || isReady())) {
        completer.complete();
      }
    }

    controller.rect.addListener(check);
    final widthSub = player.stream.width.listen((_) => check());
    final heightSub = player.stream.height.listen((_) => check());
    try {
      check();
      await completer.future;
    } finally {
      controller.rect.removeListener(check);
      await widthSub.cancel();
      await heightSub.cancel();
    }
  }

  Future<void> _checkPlaybackHealth(Player player, int generation) async {
    if (_disposed ||
        generation != _generation ||
        !firstFrameRendered.value ||
        _checkingHealth) {
      return;
    }
    final now = _healthClock.elapsed;
    if (!_health.needsProbe(now) &&
        player.state.playing &&
        !player.state.buffering &&
        !player.state.completed) {
      return;
    }
    _checkingHealth = true;
    try {
      final backend = player.platform;
      Future<double?> property(String name) async {
        if (backend is! NativePlayer ||
            _unavailableHealthProperties.contains(name)) {
          return null;
        }
        try {
          final value = await backend
              .getProperty(name)
              .timeout(const Duration(milliseconds: 750));
          final parsed = double.tryParse(value);
          if (parsed == null) _unavailableHealthProperties.add(name);
          return parsed;
        } on Object {
          _unavailableHealthProperties.add(name);
          return null;
        }
      }

      final values = await Future.wait([
        property('video-pts'),
        property('cache-speed'),
      ]);
      if (_disposed ||
          generation != _generation ||
          !identical(_player, player)) {
        return;
      }
      if (_health.isStalled(
        _healthClock.elapsed,
        playing: player.state.playing,
        buffering: player.state.buffering,
        videoPts: values[0],
        inputBytesPerSecond: values[1],
        endOfStream: player.state.completed,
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

  void updateRenderBox(Size physicalSize) {
    if (!_sizedTextures || _disposed) return;
    _renderBox = physicalSize;
    _applyRenderSize();
  }

  void _applyRenderSize() {
    final box = _renderBox;
    final player = _player;
    final controller = _videoController;
    if (box == null ||
        player == null ||
        controller == null ||
        !firstFrameRendered.value) {
      return;
    }
    final videoWidth = player.state.width;
    final videoHeight = player.state.height;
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
    unawaited(
      controller
          .setSize(width: target?.width, height: target?.height)
          .catchError((Object _) {}),
    );
  }

  Future<void> _checkLatency(Player player, int generation) async {
    final backend = player.platform;
    if (_disposed ||
        generation != _generation ||
        !firstFrameRendered.value ||
        backend is! NativePlayer) {
      return;
    }
    double? buffered;
    try {
      buffered = double.tryParse(
        await backend
            .getProperty('demuxer-cache-duration')
            .timeout(const Duration(milliseconds: 750)),
      );
    } on Object {
      return;
    }
    if (_disposed || generation != _generation || !identical(_player, player)) {
      return;
    }
    if (_latencyGuard.shouldResync(buffered)) {
      _markFailure('Atualizando a imagem para o ao vivo.');
    }
  }

  Future<void> pause() async {
    if (_disposed) return;
    ++_generation;
    _metrics.ended(SessionEndReason.pause);
    _connectionTicket?.cancel();
    _connectionTicket = null;
    _retryTimer?.cancel();
    _progressTimer?.cancel();
    _nextRetryDelay = null;
    _decodeBudget?.dispose();
    _decodeBudget = null;
    final player = _player;
    _player = null;
    _videoController = null;
    firstFrameRendered.value = false;
    await _errorSubscription?.cancel();
    await _playingSubscription?.cancel();
    await _positionSubscription?.cancel();
    _errorSubscription = null;
    _playingSubscription = null;
    _positionSubscription = null;
    if (player != null) {
      await _closePlayer(player);
    }
    if (!_disposed) {
      status.value = CameraPlaybackStatus.paused;
      notifyListeners();
    }
  }

  Future<void> resume() => start();

  Future<void> disposeSession() => _disposing ??= _disposeSession();

  Future<void> _disposeSession() async {
    _disposed = true;
    _metrics.close();
    _decodeBudget?.dispose();
    _decodeBudget = null;
    ++_generation;
    _connectionTicket?.cancel();
    _connectionTicket = null;
    _retryTimer?.cancel();
    _progressTimer?.cancel();
    await _errorSubscription?.cancel();
    await _playingSubscription?.cancel();
    await _positionSubscription?.cancel();
    final player = _player;
    _player = null;
    _videoController = null;
    if (player != null) await _closePlayer(player);
    final closing = _closing;
    if (closing != null) await closing;
    status.value = CameraPlaybackStatus.idle;
    notifyListeners();
    status.dispose();
    error.dispose();
    firstFrameRendered.dispose();
    dispose();
  }

  Future<void> _sampleMetrics() async {
    final metrics = _metrics;
    if (!metrics.enabled || _disposed) return;
    final generation = _generation;
    final player = _player;
    final live = firstFrameRendered.value;
    final backend = player?.platform;
    Future<MetricValue<String>> property(String name) async {
      if (player == null || !live) return const MetricUnknown();
      if (backend is! NativePlayer) return const MetricUnavailable();
      try {
        final value = await backend
            .getProperty(name)
            .timeout(const Duration(milliseconds: 750));
        return value.isEmpty ? const MetricUnavailable() : MetricKnown(value);
      } on Object {
        return const MetricUnavailable();
      }
    }

    final decoder = await property('hwdec-current');
    final decodeDrops = await property('decoder-frame-drop-count');
    final renderDrops = await property('frame-drop-count');
    if (_disposed || generation != _generation || !identical(_player, player)) {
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
        inputWidth: dimension(player?.state.width),
        inputHeight: dimension(player?.state.height),
        decoder: decoder,
        decodeDrops: decodeDrops.map(int.tryParse),
        renderDrops: renderDrops.map(int.tryParse),
      ),
    );
  }

  Uri get _streamUri {
    final stream = camera.playbackStream(useMainStream: useMainStream);
    return RtspStreamUri.build(
      host: stream.host ?? camera.host,
      port: stream.port ?? camera.effectivePort(defaultPort),
      path: stream.path,
      username: camera.username,
      password: password,
    );
  }

  void _markFailure(String message, {bool retry = true}) {
    ++_generation;
    _metrics.ended(SessionEndReason.failure);
    _decodeBudget?.dispose();
    _decodeBudget = null;
    _connectionTicket?.cancel();
    _connectionTicket = null;
    final oldPlayer = _player;
    _progressTimer?.cancel();
    _player = null;
    _videoController = null;
    firstFrameRendered.value = false;
    _errorSubscription?.cancel();
    _playingSubscription?.cancel();
    _positionSubscription?.cancel();
    _errorSubscription = null;
    _playingSubscription = null;
    _positionSubscription = null;
    if (oldPlayer != null) unawaited(_closePlayer(oldPlayer));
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

  Future<void> _disposePlayer(Player player) async {
    try {
      await player.stop().timeout(const Duration(milliseconds: 1800));
    } on Object {
      debugPrint('Falha ao encerrar a reprodução RTSP.');
    }
    try {
      await player.dispose().timeout(const Duration(milliseconds: 1800));
    } on Object {
      debugPrint('Falha ao liberar o player RTSP.');
    }
  }

  Future<void> _closePlayer(Player player) {
    final previous = _closing;
    final closing = () async {
      if (previous != null) await previous;
      await _disposePlayer(player);
    }();
    _closing = closing;
    return closing;
  }
}
