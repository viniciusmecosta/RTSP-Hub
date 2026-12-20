import 'dart:async';
import 'dart:ui' show Rect, Size;

import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../../camera_catalog/domain/camera_device.dart';
import '../domain/rtsp_buffer_policy.dart';
import '../domain/rtsp_stream_uri.dart';
import 'diagnostics/session_metrics.dart';
import 'engine/bridge/engine_envelope.dart';
import 'engine/legacy_player_factory.dart';
import 'engine/monitor_engine.dart';
import 'engine/playback_adapter.dart' as playback;
import 'engine/shadow_engine.dart';
import 'engine/shadow_monitor.dart';
import 'rtsp_connection_coordinator.dart';

export 'engine/monitor_engine.dart' show CameraPlaybackStatus;

class RtspSession extends ChangeNotifier {
  RtspSession({
    required this._camera,
    required this.password,
    required this.defaultPort,
    required this.bufferMs,
    required this._useMainStream,
    this.firstFrameTimeout = const Duration(seconds: 8),
    this.retryEnabled = true,
    this.connectionCoordinator,
    this.connectionPriority = 0,
    LegacyPlayerFactory playerFactory = const LegacyPlayerFactory(),
    ShadowMonitors? shadowMonitors,
    ShadowLayoutSpec? shadowLayout,
  }) {
    final coordinator = connectionCoordinator;
    _engine = createMonitorEngine(
      shadows: shadowMonitors ?? ShadowMonitors.platform,
      shadow: coordinator == null
          ? null
          : ShadowSessionSpec(
              owner: coordinator,
              key: _camera.id,
              mainStream: _useMainStream,
              hasSubStream: _camera.activeChannel?.sub != null,
              desktop: playback.LegacyPlaybackAdapter.desktop,
              profile: televisionDevice
                  ? EngineAdmissionProfile.television
                  : EngineAdmissionProfile.standard,
              focused: connectionPriority > 0,
              layout: shadowLayout,
              bufferMs: bufferMs,
              firstFrameTimeout: firstFrameTimeout,
              retryEnabled: retryEnabled,
              liveTuning: liveTuningEnabled,
            ),
      legacy: (tap, notify) => LegacyMonitorEngine(
        createPlayback: () => tap(
          playback.LegacyPlaybackAdapter(
            factory: playerFactory,
            resolveStream: () => _streamUri,
            timeout: firstFrameTimeout,
            bufferSize: RtspBufferPolicy.bytesFor(
              targetMilliseconds: bufferMs,
              mainStream: _useMainStream,
            ),
          ),
        ),
        notifyListeners: notify,
        liveTuningEnabled: () => liveTuningEnabled,
        firstFrameTimeout: firstFrameTimeout,
        retryEnabled: retryEnabled,
        connectionCoordinator: connectionCoordinator,
        connectionPriority: connectionPriority,
      ),
      notifyListeners: notifyListeners,
    );
  }

  RtspSession.managed({
    required this._camera,
    required this.defaultPort,
    required this.bufferMs,
    required this._useMainStream,
    required MonitorEngine Function(VoidCallback notifyListeners) createEngine,
    this.firstFrameTimeout = const Duration(seconds: 8),
    this.retryEnabled = true,
  }) : password = null,
       connectionCoordinator = null,
       connectionPriority = 0 {
    _engine = createEngine(notifyListeners);
  }

  static bool televisionDevice = false;

  static bool get liveTuningEnabled =>
      playback.LegacyPlaybackAdapter.desktop || televisionDevice;

  final CameraDevice _camera;
  final String? password;
  final int defaultPort;
  final int bufferMs;
  final bool _useMainStream;
  final Duration firstFrameTimeout;
  final bool retryEnabled;
  final RtspConnectionCoordinator? connectionCoordinator;
  final int connectionPriority;

  CameraDevice get camera => _engine.currentCamera ?? _camera;
  bool get useMainStream => _engine.currentMainStream ?? _useMainStream;

  late final MonitorEngine _engine;
  Future<void>? _disposing;
  final _ended = Completer<void>();

  Future<void> get whenDisposed => _ended.future;

  static bool hasRenderableFrame({
    required Rect? videoRect,
    required int? videoWidth,
    required int? videoHeight,
  }) => playback.hasRenderableFrame(
    videoRect: videoRect,
    videoWidth: videoWidth,
    videoHeight: videoHeight,
  );

  ValueNotifier<CameraPlaybackStatus> get status => _engine.status;
  ValueNotifier<String?> get error => _engine.error;
  ValueNotifier<bool> get firstFrameRendered => _engine.firstFrameRendered;
  Player? get player => _engine.playback?.player;
  VideoController? get videoController => _engine.playback?.videoController;
  int get generation => _engine.generation;
  Stream<PlayerLog>? get logs => _engine.playback?.logs;
  int get reconnectAttempts => _engine.reconnectAttempts;
  int? get firstFrameLatencyMs => _engine.firstFrameLatencyMs;
  Duration? get nextRetryDelay => _engine.nextRetryDelay;
  String? get hardwareDecoder => _engine.hardwareDecoder;
  int? get droppedFrames => _engine.droppedFrames;
  bool get isBackground => _engine.isBackground;
  bool get authenticationFailed => _engine.authenticationFailed;
  set authenticationFailed(bool value) => _engine.authenticationFailed = value;
  String? get currentResolution => _engine.playback?.currentResolution;
  double? get currentFramesPerSecond =>
      _engine.playback?.currentFramesPerSecond;
  int? get currentBitrate => _engine.playback?.currentBitrate;

  void attachMetrics(SessionMetricsTrack metrics) =>
      _engine.attachMetrics(metrics);
  Future<void> setBackground(bool background) =>
      _engine.setBackground(background);
  Future<void> refreshDiagnostics() => _engine.refreshDiagnostics();
  void updateRenderBox(Size physicalSize) =>
      _engine.updateRenderBox(physicalSize);
  void updateConnectionPriority(int priority) =>
      _engine.updateConnectionPriority(priority);
  Future<Uint8List?> screenshot() =>
      _engine.playback?.screenshot() ?? Future.value();
  Future<void> start() => _engine.start();
  Future<void> pause() => _engine.pause();
  Future<void> resume() => start();

  Future<void> disposeSession() => _disposing ??= _disposeSession();

  Future<void> disposeProbe() => disposeSession().timeout(
    const Duration(milliseconds: 3600),
    onTimeout: () {},
  );

  Future<void> _disposeSession() async {
    await _engine.disposeSession();
    _ended.complete();
    status.dispose();
    error.dispose();
    firstFrameRendered.dispose();
    dispose();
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
}
