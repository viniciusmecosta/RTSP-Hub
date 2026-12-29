import 'dart:async';
import 'dart:io' show Platform;
import 'dart:ui' show Rect;

import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../../domain/rtsp_live_tuning.dart';
import '../../domain/rtsp_render_size.dart';
import '../diagnostics/session_metrics.dart';
import '../rtsp_decode_budget.dart';
import 'frame_pacing.dart';
import 'legacy_player_factory.dart';
import 'native_player_properties.dart';
import 'windows_video_queue.dart';

typedef HealthSample = ({double? videoPts, double? inputBytesPerSecond});

typedef MpvOptionsSnapshot = Map<String, MetricValue<String>>;

@immutable
class PlaybackMetrics {
  const PlaybackMetrics({
    required this.decoder,
    required this.decodeDrops,
    required this.renderDrops,
    this.textureId = const MetricUnavailable(),
    this.estimatedVfFps = const MetricUnavailable(),
    this.mpvOptions,
  });

  final MetricValue<String> decoder;
  final MetricValue<int> decodeDrops;
  final MetricValue<int> renderDrops;
  final MetricValue<int> textureId;
  final MetricValue<double> estimatedVfFps;
  final MpvOptionsSnapshot? mpvOptions;
}

abstract interface class PlaybackAdapter {
  Player get player;
  VideoController? get videoController;
  Stream<PlayerLog> get logs;
  Stream<String> get errors;
  Stream<Duration> get positions;
  Stream<bool> get playingEvents;
  Stream<void> get videoSizeChanges;
  bool get playing;
  bool get buffering;
  bool get completed;
  int? get width;
  int? get height;
  String? get currentResolution;
  double? get currentFramesPerSecond;
  int? get currentBitrate;

  Future<void> prepare({required bool liveTuning});
  void attachSurface();
  Future<void> open();
  Future<void> disableAudio();
  Future<void> waitForFirstFrame({
    required bool Function() isCurrent,
    required VoidCallback onSignal,
  });
  Future<void> setDecodeBudget(bool background);
  Future<bool> applyDecodeBudget(String skipFrame);
  void releaseDecodeBudget();
  Future<void> setTextureSize(RtspRenderSize? size);
  Future<HealthSample> probeHealth();
  Future<double?> probeLatency();
  bool get supportsDiagnostics;
  Future<String?> readHardwareDecoder();
  Future<int?> readDroppedFrames();
  Future<PlaybackMetrics> probeMetrics();
  Future<Uint8List?> screenshot();
  Future<void> close();
}

class LegacyPlaybackAdapter implements PlaybackAdapter {
  LegacyPlaybackAdapter({
    required this.factory,
    required this.resolveStream,
    this.timeout = const Duration(seconds: 8),
    required int bufferSize,
    WindowsVideoQueue? windowsQueue,
    FramePacing? framePacing,
    this.diagnostics = SessionDiagnosticsFlag.enabled,
    this.propertyReader,
    Map<String, String>? decodeOverrides,
  }) : _windowsQueue = windowsQueue ?? WindowsVideoQueue.current,
       _framePacing = framePacing ?? FramePacing.current,
       _decodeOverridesForSession = decodeOverrides ?? _decodeOverrides,
       player = factory.createPlayer(
         PlayerConfiguration(
           bufferSize: bufferSize,
           muted: true,
           logLevel: MPVLogLevel.error,
           protocolWhitelist: _protocolWhitelist,
         ),
       );

  final LegacyPlayerFactory factory;
  final Uri Function() resolveStream;
  final Duration? timeout;
  final bool diagnostics;
  final Future<String> Function(String name)? propertyReader;
  final Map<String, String> _decodeOverridesForSession;
  MpvOptionsSnapshot? _mpvOptions;
  final WindowsVideoQueue _windowsQueue;
  final FramePacing _framePacing;
  final _released = Completer<void>();
  @override
  final Player player;
  VideoController? _videoController;
  @override
  VideoController? get videoController => _videoController;
  RtspDecodeBudget? _decodeBudget;
  final _unavailableHealthProperties = <String>{};
  final _waitCancels = <VoidCallback>{};
  bool _closed = false;
  Future<void>? _closing;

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

  static final bool desktop =
      !kIsWeb && (Platform.isLinux || Platform.isWindows || Platform.isMacOS);

  static final String? _hwdecOverride = desktop
      ? (RtspLiveTuning.hwdecOverride(Platform.environment) ??
            (Platform.isLinux ? 'vaapi,vaapi-copy,auto-copy' : null))
      : null;

  static final bool _softwareVideo =
      desktop && RtspLiveTuning.softwareVideo(Platform.environment);

  static final Map<String, String> _decodeOverrides = resolveDecodeOverrides(
    desktop: desktop,
    environment: () => Platform.environment,
  );

  @visibleForTesting
  static Map<String, String> resolveDecodeOverrides({
    required bool desktop,
    required Map<String, String> Function() environment,
  }) => desktop
      ? Map.unmodifiable(RtspLiveTuning.decodeOverrides(environment()))
      : const {};

  @override
  Stream<PlayerLog> get logs => player.stream.log;
  @override
  Stream<String> get errors => player.stream.error;
  @override
  Stream<Duration> get positions => player.stream.position;
  @override
  Stream<bool> get playingEvents => player.stream.playing;
  @override
  Stream<void> get videoSizeChanges => player.stream.videoParams
      .map((_) => (width, height))
      .distinct()
      .map<void>((_) {});
  @override
  bool get playing => player.state.playing;
  @override
  bool get buffering => player.state.buffering;
  @override
  bool get completed => player.state.completed;
  @override
  int? get width => player.state.width;
  @override
  int? get height => player.state.height;

  VideoTrack get _track => player.state.tracks.video.firstWhere(
    (item) => item.id != 'auto' && item.id != 'no',
    orElse: () => player.state.track.video,
  );

  @override
  String? get currentResolution {
    final track = _track;
    final width = track.w ?? player.state.videoParams.w;
    final height = track.h ?? player.state.videoParams.h;
    return width == null || height == null ? null : '$width×$height';
  }

  @override
  double? get currentFramesPerSecond {
    final fps = _track.fps;
    return fps == null || fps <= 0 ? null : fps;
  }

  @override
  int? get currentBitrate {
    final bitrate = _track.bitrate;
    return bitrate == null || bitrate <= 0 ? null : bitrate;
  }

  @override
  Future<void> prepare({required bool liveTuning}) async {
    final backend = player.platform;
    if (backend != null && isNativePlayerBackend(backend)) {
      if (WindowsVideoQueue.supported) {
        await _windowsQueue.ensureConfigured();
        if (_closing != null) return;
      }
      if (_framePacing.enabled) {
        await _framePacing.ensureConfigured();
        if (_closing != null) return;
      }
      final tuning = {
        if (liveTuning)
          ...RtspLiveTuning.properties(protocolWhitelist: _protocolWhitelist)
        else
          'cache-on-disk': 'no',
        ..._decodeOverridesForSession,
        'aid': 'no',
      };
      for (final entry in tuning.entries) {
        final call = setNativePlayerProperty(backend, entry.key, entry.value);
        final limit = timeout;
        await (limit == null ? call : call.timeout(limit));
        if (_closing != null) return;
      }
      _decodeBudget = RtspDecodeBudget(
        applySkipFrame: (value) => setNativePlayerProperty(
          backend,
          'vd-lavc-skipframe',
          value,
          waitForInitialization: false,
        ),
      );
    }
  }

  @override
  void attachSurface() {
    _videoController = factory.createController(
      player,
      VideoControllerConfiguration(
        enableHardwareAcceleration: !_softwareVideo,
        hwdec: _hwdecOverride,
      ),
    );
  }

  @override
  Future<void> open() =>
      player.open(Media(resolveStream().toString()), play: true);

  @override
  Future<void> disableAudio() => player.setAudioTrack(AudioTrack.no());

  @override
  Future<void> waitForFirstFrame({
    required bool Function() isCurrent,
    required VoidCallback onSignal,
  }) async {
    if (_closed || !isCurrent()) return;
    final controller = _videoController!;
    final signaled = Completer<void>();
    void cancelSignal() {
      if (!signaled.isCompleted) signaled.complete();
    }

    _waitCancels.add(cancelSignal);
    unawaited(
      controller.waitUntilFirstFrameRendered.then(
        (_) => cancelSignal(),
        onError: (Object error, StackTrace stackTrace) {
          if (!signaled.isCompleted) {
            if (_closed || !isCurrent()) {
              signaled.complete();
            } else {
              signaled.completeError(error, stackTrace);
            }
          }
        },
      ),
    );
    try {
      await signaled.future;
    } finally {
      _waitCancels.remove(cancelSignal);
    }
    if (_closed || !isCurrent()) return;
    onSignal();
    bool isReady() => hasRenderableFrame(
      videoRect: controller.rect.value,
      videoWidth: player.state.width,
      videoHeight: player.state.height,
    );
    if (isReady()) return;
    final completer = Completer<void>();
    void check() {
      if (!completer.isCompleted && (_closed || !isCurrent() || isReady())) {
        completer.complete();
      }
    }

    _waitCancels.add(check);
    controller.rect.addListener(check);
    final widthSub = player.stream.width.listen(
      (_) => check(),
      onDone: check,
      onError: (Object _, StackTrace _) => check(),
    );
    final heightSub = player.stream.height.listen(
      (_) => check(),
      onDone: check,
      onError: (Object _, StackTrace _) => check(),
    );
    try {
      check();
      await completer.future;
    } finally {
      _waitCancels.remove(check);
      controller.rect.removeListener(check);
      await widthSub.cancel();
      await heightSub.cancel();
    }
  }

  @override
  Future<void> setDecodeBudget(bool background) =>
      _decodeBudget?.setBackground(background) ?? Future.value();

  @override
  Future<bool> applyDecodeBudget(String skipFrame) async {
    final backend = player.platform;
    if (backend == null ||
        !isNativePlayerBackend(backend) ||
        _closing != null) {
      return true;
    }
    try {
      await setNativePlayerProperty(
        backend,
        'vd-lavc-skipframe',
        skipFrame,
        waitForInitialization: false,
      );
      return true;
    } on Object {
      return false;
    }
  }

  @override
  void releaseDecodeBudget() {
    _decodeBudget?.dispose();
    _decodeBudget = null;
  }

  @override
  Future<void> setTextureSize(RtspRenderSize? size) =>
      _videoController!.setSize(width: size?.width, height: size?.height);

  @override
  Future<HealthSample> probeHealth() async {
    final backend = player.platform;
    Future<double?> property(String name) async {
      if (backend == null ||
          !isNativePlayerBackend(backend) ||
          _unavailableHealthProperties.contains(name)) {
        return null;
      }
      try {
        final value = await getNativePlayerProperty(
          backend,
          name,
        ).timeout(const Duration(milliseconds: 750));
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

    return (videoPts: values[0], inputBytesPerSecond: values[1]);
  }

  @override
  Future<double?> probeLatency() async {
    final backend = player.platform;
    if (backend == null || !isNativePlayerBackend(backend)) return null;
    try {
      return double.tryParse(
        await getNativePlayerProperty(
          backend,
          'demuxer-cache-duration',
        ).timeout(const Duration(milliseconds: 750)),
      );
    } on Object {
      return null;
    }
  }

  @override
  bool get supportsDiagnostics => isNativePlayerBackend(player.platform);

  @override
  Future<String?> readHardwareDecoder() async {
    final backend = player.platform;
    if (backend == null || !isNativePlayerBackend(backend)) return null;
    try {
      return await getNativePlayerProperty(backend, 'hwdec-current');
    } on Object {
      return null;
    }
  }

  @override
  Future<int?> readDroppedFrames() async {
    final backend = player.platform;
    if (backend == null || !isNativePlayerBackend(backend)) return null;
    try {
      final rendered = await getNativePlayerProperty(
        backend,
        'frame-drop-count',
      );
      final decoded = await getNativePlayerProperty(
        backend,
        'decoder-frame-drop-count',
      );
      return (int.tryParse(rendered) ?? 0) + (int.tryParse(decoded) ?? 0);
    } on Object {
      return null;
    }
  }

  static const _mpvOptionNames = {
    'scale': 'scale',
    'cscale': 'cscale',
    'dscale': 'dscale',
    'dither': 'dither',
    'hwdec_current': 'hwdec-current',
    'hwdec_interop': 'hwdec-interop',
    'video_out_w': 'video-out-params/dw',
    'video_out_h': 'video-out-params/dh',
    'mpv_version': 'mpv-version',
    'vd_lavc_threads': 'vd-lavc-threads',
    'hwdec_extra_frames': 'hwdec-extra-frames',
  };

  Future<MetricValue<String>> _readProperty(String name) async {
    final reader = propertyReader;
    final backend = reader == null ? player.platform : null;
    if (reader == null &&
        (backend == null || !isNativePlayerBackend(backend))) {
      return const MetricUnavailable();
    }
    try {
      final value =
          await (reader != null
                  ? reader(name)
                  : getNativePlayerProperty(backend!, name))
              .timeout(const Duration(milliseconds: 750));
      return value.isEmpty ? const MetricUnavailable() : MetricKnown(value);
    } on Object {
      return const MetricUnavailable();
    }
  }

  @override
  Future<PlaybackMetrics> probeMetrics() async {
    final decoder = await _readProperty('hwdec-current');
    final decodeDrops = await _readProperty('decoder-frame-drop-count');
    final renderDrops = await _readProperty('frame-drop-count');
    MetricValue<double> estimatedVfFps = const MetricUnavailable();
    if (diagnostics) {
      estimatedVfFps = (await _readProperty('estimated-vf-fps'))
          .map(double.tryParse);
      _mpvOptions ??= {
        for (final entry in _mpvOptionNames.entries)
          entry.key: await _readProperty(entry.value),
      };
    }
    final textureId = diagnostics ? _videoController?.id.value : null;

    return PlaybackMetrics(
      decoder: decoder,
      decodeDrops: decodeDrops.map(int.tryParse),
      renderDrops: renderDrops.map(int.tryParse),
      textureId: textureId == null
          ? const MetricUnavailable()
          : MetricKnown(textureId),
      estimatedVfFps: estimatedVfFps,
      mpvOptions: _mpvOptions,
    );
  }

  @override
  Future<Uint8List?> screenshot() =>
      Future.any([player.screenshot(), _released.future.then((_) => null)]);

  @override
  Future<void> close() {
    _closed = true;
    for (final cancel in _waitCancels.toList()) {
      cancel();
    }
    _waitCancels.clear();
    return _closing ??= _disposePlayer();
  }

  Future<void> _disposePlayer() async {
    releaseDecodeBudget();
    try {
      await player.stop().timeout(const Duration(milliseconds: 1800));
    } on Object {
      debugPrint('Falha ao encerrar a reprodução RTSP.');
    }
    try {
      await player.dispose();
    } on Object {
      debugPrint('Falha ao liberar o player RTSP.');
      await Completer<void>().future;
    }
    _released.complete();
  }
}

bool hasRenderableFrame({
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
