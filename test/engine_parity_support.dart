import 'dart:async';
import 'dart:io';
import 'dart:ui' show Rect, Size;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:rtsp_hub/features/camera_catalog/domain/camera_device.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_abi.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_bridge.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_envelope.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_event_queue.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_library_locator.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_native.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_native_ffi.dart';
import 'package:rtsp_hub/features/monitor/application/engine/engine_flags.dart';
import 'package:rtsp_hub/features/monitor/application/engine/legacy_player_factory.dart';
import 'package:rtsp_hub/features/monitor/application/engine/shadow_diagnostics.dart';
import 'package:rtsp_hub/features/monitor/application/engine/shadow_monitor.dart';
import 'package:rtsp_hub/features/monitor/application/rtsp_connection_coordinator.dart';
import 'package:rtsp_hub/features/monitor/application/rtsp_session.dart';
import 'package:rtsp_hub/features/monitor/domain/stream_selection_policy.dart';

final String parityLibrary =
    '${Directory.current.path}/rust/target/release/librtsp_ffi.so';

FfiEngineNative loadParityNative() {
  final file = File(parityLibrary);
  if (!file.existsSync()) {
    throw StateError(
      'biblioteca Rust ausente em rust/target/release/librtsp_ffi.so; '
      'rode cargo build --release --locked -p rtsp-ffi',
    );
  }
  return FfiEngineNative.load(
    EngineLibraryLoader(
      platform: EngineHostPlatform.linux,
      candidates: [parityLibrary],
    ),
  );
}

final class BatchCost {
  BatchCost(
    this.events,
    this.queueDepth,
    this.payloadBytes,
    this.queueMicros,
    this.encodeMicros,
    this.ffiMicros,
  );

  final int events;
  final int queueDepth;
  final int payloadBytes;
  final int queueMicros;
  final int encodeMicros;
  final int ffiMicros;

  int get totalMicros => queueMicros + encodeMicros + ffiMicros;
}

final class SyncEngineBridge implements EngineBridge {
  SyncEngineBridge({
    required this.clock,
    EngineNativeFactory? native,
    EngineEventQueue? queue,
  }) : _core = EngineWorkerCore(native ?? loadParityNative),
       _queue = queue ?? EngineEventQueue() {
    _alarm = EngineAlarm(clock: clock, onDue: () => submit(const TickEvent()));
  }

  final EngineClock clock;
  final EngineWorkerCore _core;
  final EngineEventQueue _queue;
  late final EngineAlarm _alarm;
  final StreamController<EngineStepOutput> _outputs =
      StreamController.broadcast(sync: true);
  final StreamController<EngineBridgeFailure> _failures =
      StreamController.broadcast(sync: true);
  final costs = <BatchCost>[];
  final batches = <List<EngineEvent>>[];
  EngineConfig? _config;
  EngineBridgeFailure? _failure;
  EngineBridgeState _state = EngineBridgeState.idle;
  bool _scheduled = false;
  int _seq = 0;
  int _queueMicros = 0;
  int _maxQueueDepth = 0;

  int get maxQueueDepth => _maxQueueDepth;

  @override
  EngineBridgeState get state => _state;

  @override
  EngineBridgeFailure? get failure => _failure;

  @override
  Stream<EngineStepOutput> get outputs => _outputs.stream;

  @override
  Stream<EngineBridgeFailure> get failures => _failures.stream;

  @override
  Future<EngineBridgeFailure?> start(EngineConfig config) async {
    _config = config;
    final reply = _core.start(config.encode());
    if (reply is EngineWorkerFailure) return _fail(reply.reason);
    _state = EngineBridgeState.ready;
    _schedule();
    return null;
  }

  @override
  EngineAdmission submit(EngineEvent event) {
    if (_state == EngineBridgeState.failed ||
        _state == EngineBridgeState.closed) {
      return EngineAdmission.rejected;
    }
    final watch = Stopwatch()..start();
    final admission = _queue.add(event);
    _queueMicros += watch.elapsedMicroseconds;
    if (_queue.length > _maxQueueDepth) _maxQueueDepth = _queue.length;
    if (admission == EngineAdmission.rejected) {
      _fail(EngineFallbackReason.queueOverflow);
    } else {
      _schedule();
    }
    return admission;
  }

  void _schedule() {
    if (_scheduled) return;
    _scheduled = true;
    scheduleMicrotask(() {
      _scheduled = false;
      pump();
    });
  }

  void pump() {
    final config = _config;
    if (config == null || _state != EngineBridgeState.ready) return;
    while (!_queue.isEmpty && _state == EngineBridgeState.ready) {
      final depth = _queue.length;
      final watch = Stopwatch()..start();
      final events = _queue.peek(EngineLimits.maxEventsPerBatch);
      final bytes = EngineBatch(
        epoch: config.epoch,
        seq: EngineId.of(++_seq),
        nowMs: clock(),
        events: events,
      ).encode();
      _queue.removeFirst(events.length);
      final encoded = watch.elapsedMicroseconds;
      final reply = _core.step(bytes);
      final stepped = watch.elapsedMicroseconds - encoded;
      costs.add(
        BatchCost(
          events.length,
          depth,
          bytes.length,
          _queueMicros,
          encoded,
          stepped,
        ),
      );
      _queueMicros = 0;
      batches.add(events);
      switch (reply) {
        case EngineWorkerOutput(:final output):
          _outputs.add(output);
          _alarm.schedule(output.nextDueMs);
        case EngineWorkerFailure(:final reason):
          _fail(reason);
        case EngineWorkerReady():
          _fail(EngineFallbackReason.staleResponse);
      }
    }
  }

  EngineBridgeFailure _fail(EngineFallbackReason reason) {
    if (_failure case final failure?) return failure;
    final failure = EngineBridgeFailure(reason, undelivered: _queue.drain());
    _failure = failure;
    _state = EngineBridgeState.failed;
    _alarm.cancel();
    _failures.add(failure);
    return failure;
  }

  @override
  Future<void> shutdown() async {
    if (_state == EngineBridgeState.ready) {
      _queue.add(const ShutdownEvent());
      pump();
    }
    _alarm.cancel();
    _core.stop();
    _state = EngineBridgeState.closed;
    await _outputs.close();
    await _failures.close();
  }
}

enum OpenMode { ok, error, hang }

enum FrameMode { ok, hang }

final class ParityCamera {
  ParityCamera(this.key, {this.hasSub = true});

  final String key;
  final bool hasSub;
  OpenMode open = OpenMode.ok;
  String errorMessage = 'connection refused sintético';
  String? decodeBeforeTimeout;
  FrameMode frame = FrameMode.ok;
  int width = 1280;
  int height = 720;
  double buffered = 0.2;
  bool closeHangs = false;
  Object? prepareFailure;

  CameraDevice get device => CameraDevice(
    id: key,
    name: 'Câmera $key',
    host: '192.0.2.10',
    mainPath: '/main',
    subPath: hasSub ? '/sub' : '',
  );
}

final class EffectLog {
  final entries = <String, List<String>>{};
  final open = <String, int>{};
  final maxOpen = <String, int>{};
  int screenshots = 0;

  void add(String key, String effect) => (entries[key] ??= []).add(effect);

  void opened(String key) {
    final count = (open[key] ?? 0) + 1;
    open[key] = count;
    if (count > (maxOpen[key] ?? 0)) maxOpen[key] = count;
  }

  void released(String key) => open[key] = (open[key] ?? 1) - 1;
}

class ParityBackend extends Fake implements NativePlayer {
  ParityBackend(this._player);

  final ParityPlayer _player;

  @override
  PlayerConfiguration get configuration => const PlayerConfiguration();

  @override
  Future<String> getProperty(
    String property, {
    bool waitForInitialization = true,
  }) async {
    final camera = _player.camera;
    return switch (property) {
      'video-pts' => '${_player.pts}',
      'cache-speed' => '200000',
      'demuxer-cache-duration' => '${camera.buffered}',
      'hwdec-current' => 'vaapi',
      _ => '0',
    };
  }

  @override
  Future<void> setProperty(
    String property,
    String value, {
    bool waitForInitialization = true,
  }) async {
    if (property == 'vd-lavc-skipframe') {
      _player.log.add(_player.camera.key, 'budget $value');
      return;
    }
    final failure = _player.camera.prepareFailure;
    if (failure != null) throw failure;
  }
}

class ParityStreams extends Fake implements PlayerStream {
  final playingEvents = StreamController<bool>(
    sync: true,
    onCancel: () async {},
  );
  final errors = StreamController<String>(sync: true, onCancel: () async {});
  final positions = StreamController<Duration>(
    sync: true,
    onCancel: () async {},
  );
  final widths = StreamController<int?>(sync: true, onCancel: () async {});
  final heights = StreamController<int?>(sync: true, onCancel: () async {});
  final params = StreamController<VideoParams>(
    sync: true,
    onCancel: () async {},
  );

  @override
  Stream<bool> get playing => playingEvents.stream;
  @override
  Stream<String> get error => errors.stream;
  @override
  Stream<Duration> get position => positions.stream;
  @override
  Stream<PlayerLog> get log => const Stream.empty();
  @override
  Stream<int?> get width => widths.stream;
  @override
  Stream<int?> get height => heights.stream;
  @override
  Stream<VideoParams> get videoParams => params.stream;

  void close() {
    for (final controller in [
      playingEvents,
      errors,
      positions,
      widths,
      heights,
      params,
    ]) {
      unawaited(controller.close());
    }
  }
}

class ParityPlayer extends Fake implements Player {
  ParityPlayer(this.camera, this.log);

  final ParityCamera camera;
  final EffectLog log;
  late final ParityBackend backend = ParityBackend(this);
  @override
  late PlatformPlayer? platform = backend;
  @override
  final ParityStreams stream = ParityStreams();
  bool _playing = false;
  bool buffering = false;
  bool completed = false;
  double pts = 0;
  bool _opened = false;
  bool _disposed = false;
  final frame = Completer<void>();

  @override
  PlayerState get state => PlayerState(
    playing: _playing,
    buffering: buffering,
    completed: completed,
    width: _opened ? camera.width : null,
    height: _opened ? camera.height : null,
  );

  @override
  Future<void> open(Playable playable, {bool play = true}) async {
    log.add(camera.key, 'open');
    log.opened(camera.key);
    _opened = true;
    switch (camera.open) {
      case OpenMode.hang:
        final decode = camera.decodeBeforeTimeout;
        if (decode != null) stream.errors.add(decode);
        await Completer<void>().future;
      case OpenMode.error:
        stream.errors.add(camera.errorMessage);
      case OpenMode.ok:
        _playing = true;
        stream.playingEvents.add(true);
        if (camera.frame == FrameMode.ok && !frame.isCompleted) {
          frame.complete();
        }
        final decode = camera.decodeBeforeTimeout;
        if (decode != null) stream.errors.add(decode);
    }
  }

  void advance() {
    if (_disposed || !_playing) return;
    pts += 1;
    stream.positions.add(Duration(milliseconds: (pts * 1000).round()));
  }

  void endOfStream() {
    if (_disposed) return;
    completed = true;
    _playing = false;
  }

  void emitError(String message) {
    if (!_disposed) stream.errors.add(message);
  }

  @override
  Future<void> setAudioTrack(AudioTrack track) async {}

  @override
  Future<Uint8List?> screenshot({
    String? format = 'image/jpeg',
    bool includeLibassSubtitles = false,
  }) async {
    log.add(camera.key, 'screenshot');
    log.screenshots++;
    return Uint8List(0);
  }

  @override
  Future<void> stop() async {
    log.add(camera.key, 'stop');
    if (camera.closeHangs) await Completer<void>().future;
  }

  @override
  Future<void> dispose() async {
    log.add(camera.key, 'dispose');
    if (!_disposed && _opened) log.released(camera.key);
    _disposed = true;
    _playing = false;
    stream.close();
  }
}

class _Controller extends Fake implements VideoController {
  _Controller(this.player);

  @override
  final ParityPlayer player;
  @override
  final notifier = ValueNotifier<PlatformVideoController?>(null);
  @override
  late final rect = ValueNotifier<Rect?>(
    Rect.fromLTWH(
      0,
      0,
      player.camera.width.toDouble(),
      player.camera.height.toDouble(),
    ),
  );

  @override
  Future<void> get waitUntilFirstFrameRendered => player.frame.future;

  @override
  Future<void> setSize({int? width, int? height}) async {
    player.log.add(
      player.camera.key,
      width == null ? 'size native' : 'size ${width}x$height',
    );
  }
}

final class ParityFactory extends LegacyPlayerFactory {
  ParityFactory(this.camera, this.log, this.players);

  final ParityCamera camera;
  final EffectLog log;
  final List<ParityPlayer> players;

  @override
  Player createPlayer(PlayerConfiguration configuration) {
    log.add(camera.key, 'create');
    final player = ParityPlayer(camera, log);
    players.add(player);
    return player;
  }

  @override
  VideoController createController(
    Player player,
    VideoControllerConfiguration configuration,
  ) => _Controller(player as ParityPlayer);
}

final class ParityMonitor {
  ParityMonitor({
    required this.cameras,
    this.shadows,
    this.resourceMode = 'other',
    this.defaultStreamMode = 'auto',
    this.simpleMode = false,
    this.desktop = true,
    this.television = false,
    EngineAdmissionProfile? profile,
    this.pageSize = 4,
    this.bufferMs = 400,
  }) : profile =
           profile ??
           (television
               ? EngineAdmissionProfile.television
               : resourceMode == 'light'
               ? EngineAdmissionProfile.light
               : EngineAdmissionProfile.standard);

  final Map<String, ParityCamera> cameras;
  final ShadowMonitors? shadows;
  final String resourceMode;
  final String defaultStreamMode;
  bool simpleMode;
  final bool desktop;
  final bool television;
  final EngineAdmissionProfile profile;
  final int pageSize;
  final int bufferMs;
  final coordinator = RtspConnectionCoordinator(spacing: Duration.zero);
  final log = EffectLog();
  final sessions = <String, RtspSession>{};
  final players = <String, List<ParityPlayer>>{};
  final boxes = <String, Size>{};
  List<String> page = const [];
  String? focus;
  bool? manualMain;
  bool active = true;

  ShadowMonitor? get shadow => shadows?.monitorOf(coordinator);

  List<String> get order => cameras.keys.toList(growable: false);

  ParityPlayer? player(String key) => players[key]?.lastOrNull;

  ShadowLayoutSpec get _layoutSpec => ShadowLayoutSpec(
    profile: profile,
    resourceMode: ShadowLayoutSpec.parseResourceMode(resourceMode),
    defaultStreamMode: ShadowLayoutSpec.parseDefaultStreamMode(
      defaultStreamMode,
    ),
    simpleMode: simpleMode,
    desktop: desktop,
    manualStream: manualMain == null
        ? null
        : (manualMain! ? EngineStreamKind.main : EngineStreamKind.sub),
    focusedKey: focus,
  );

  bool _mainFor(String key) => StreamSelectionPolicy.useMainStream(
    resourceMode: resourceMode,
    defaultStreamMode: simpleMode ? 'sub' : defaultStreamMode,
    focused: simpleMode && focus == key,
    manualChoice: simpleMode ? null : manualMain,
    hasSubStream: cameras[key]!.hasSub,
    upgradeFocusedStream: StreamSelectionPolicy.upgradesFocusedStream(
      resourceMode: resourceMode,
      desktop: desktop,
    ),
  );

  void showPage(int index) {
    final keys = order;
    final start = (index * pageSize).clamp(0, keys.length);
    final end = (start + pageSize).clamp(0, keys.length);
    page = keys.sublist(start, end);
    if (focus != null && !page.contains(focus)) focus = null;
    sync();
  }

  void sync() {
    if (!active) return;
    final layout = _layoutSpec;
    shadows?.configureLayout(coordinator, layout);
    _background();
    for (final key in sessions.keys.toList()) {
      if (!page.contains(key)) _release(key);
    }
    for (final key in page) {
      final main = _mainFor(key);
      final existing = sessions[key];
      if (existing != null && existing.useMainStream == main) continue;
      if (existing != null) _release(key);
      final camera = cameras[key]!;
      final session = RtspSession(
        camera: camera.device,
        password: null,
        defaultPort: 554,
        bufferMs: bufferMs,
        useMainStream: main,
        connectionCoordinator: coordinator,
        connectionPriority: focus == key ? 10 : 0,
        playerFactory: ParityFactory(
          camera,
          log,
          players.putIfAbsent(key, () => []),
        ),
        shadowMonitors: shadows,
        shadowLayout: layout,
      );
      sessions[key] = session;
      final box = boxes[key];
      if (box != null) session.updateRenderBox(box);
      unawaited(session.setBackground(focus != null && focus != key));
      unawaited(session.start());
    }
  }

  void _background() {
    for (final entry in sessions.entries) {
      unawaited(entry.value.setBackground(focus != null && entry.key != focus));
    }
  }

  void _release(String key) {
    final session = sessions.remove(key);
    if (session != null) unawaited(session.disposeSession());
  }

  void setFocus(String? key) {
    focus = key;
    shadows?.configureLayout(coordinator, _layoutSpec);
    _background();
    if (simpleMode) sync();
  }

  void setManual(bool? main) {
    manualMain = main;
    sync();
  }

  void resize(String key, Size size) {
    boxes[key] = size;
    sessions[key]?.updateRenderBox(size);
  }

  void retry(String key) {
    final session = sessions[key];
    if (session != null && session.status.value == CameraPlaybackStatus.error) {
      unawaited(session.start());
    }
  }

  void lifecycle(bool resumed) {
    if (resumed == active) return;
    active = resumed;
    shadow?.lifecycle(resumed);
    if (!resumed) {
      for (final key in sessions.keys.toList()) {
        _release(key);
      }
    } else {
      sync();
    }
  }

  void pauseInPlace() {
    shadow?.lifecycle(false);
    for (final session in sessions.values) {
      unawaited(session.pause());
    }
  }

  void resumeInPlace() {
    shadow?.lifecycle(true);
    for (final session in sessions.values) {
      unawaited(session.resume());
    }
  }

  void disposeAll() {
    for (final key in sessions.keys.toList()) {
      _release(key);
    }
  }

  void tickPlayers() {
    for (final list in players.values) {
      final current = list.lastOrNull;
      current?.advance();
    }
  }
}

ShadowMonitors parityShadows({
  required EngineClock clock,
  required ShadowDiagnostics diagnostics,
  int jitterSeed = 0,
  List<SyncEngineBridge>? bridges,
  ShadowTraceObserver? onTrace,
  bool observeLifecycle = false,
}) => ShadowMonitors(
  bridgeFactory: (clock) {
    final bridge = SyncEngineBridge(clock: clock);
    bridges?.add(bridge);
    return bridge;
  },
  clock: clock,
  diagnostics: diagnostics,
  jitterSeed: jitterSeed,
  sizedTextures: EngineFlags.current.sizesTextures,
  onTrace: onTrace,
  observeLifecycle: observeLifecycle,
);
