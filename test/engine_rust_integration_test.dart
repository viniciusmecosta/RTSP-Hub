import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:rtsp_hub/app/data/app_configuration.dart';
import 'package:rtsp_hub/app/state/app_store.dart';
import 'package:rtsp_hub/features/camera_catalog/domain/camera_device.dart';
import 'package:rtsp_hub/features/layouts/domain/freeform_slot.dart';
import 'package:rtsp_hub/features/monitor/application/diagnostics/session_metrics.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_abi.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_bridge.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_envelope.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/isolate_engine_bridge.dart';
import 'package:rtsp_hub/features/monitor/application/engine/engine_diagnostics.dart';
import 'package:rtsp_hub/features/monitor/application/engine/engine_flags.dart';
import 'package:rtsp_hub/features/monitor/application/engine/legacy_player_factory.dart';
import 'package:rtsp_hub/features/monitor/application/engine/monitor_controller.dart';
import 'package:rtsp_hub/features/monitor/application/engine/shadow_diagnostics.dart';
import 'package:rtsp_hub/features/monitor/application/engine/shadow_monitor.dart';
import 'package:rtsp_hub/features/monitor/application/rtsp_session.dart';
import 'package:rtsp_hub/features/monitor/presentation/monitor_page.dart';

import 'engine_parity_support.dart';
import 'global_connection_backup_test.dart'
    show MemoryCredentials, MemoryRepository;

final class _CameraBehavior {
  _CameraBehavior(
    this.id, {
    this.hasSub = true,
    this.useGlobalCredentials = false,
  });

  final String id;
  final bool hasSub;
  final bool useGlobalCredentials;
  String? password = 'segredo-sintetico-nao-vazar';
  EngineEffectOutcome? resolveFailure;
  Completer<ResolvedCameraOpen>? holdResolve;
  bool autoFrame = true;
  bool holdOpen = false;
  String? openError;
  String? Function(Uri uri)? openErrorForUri;
  Object? openException;
  Rect initialRect = const Rect.fromLTWH(0, 0, 1280, 720);
  int width = 1280;
  int height = 720;
  double videoPts = 1.0;
  double cacheSpeed = 200000;
  double bufferedSeconds = 0.2;
  bool completed = false;
  Completer<void>? closeGate;
  bool failBudget = false;
  int resolveCalls = 0;
  bool failDispose = false;
  Completer<void>? audioGate;
  Completer<Uint8List?>? heldShot;
  DateTime? thumbnailCapturedAt = DateTime.utc(2026);

  CameraDevice device({String? hostOverride}) => CameraDevice(
    id: id,
    name: 'Camera Privada $id',
    host: hostOverride ?? '192.0.2.${(id.hashCode.abs() % 200) + 10}',
    username: useGlobalCredentials ? '' : 'operador-privado',
    useGlobalCredentials: useGlobalCredentials,
    mainPath: '/privado/$id/main',
    subPath: hasSub ? '/privado/$id/sub' : '',
    thumbnailCapturedAt: thumbnailCapturedAt,
  );
}

final class _FleetLog {
  final events = <String>[];
  final openCounts = <String, int>{};
  final maxOpenCounts = <String, int>{};
  final openedUris = <String, List<Uri>>{};
  final sizesByCamera = <String, List<String>>{};
  final playersByCamera = <String, List<_MockPlayer>>{};
  final controllersByCamera = <String, List<_MockController>>{};
  final deferredPlayers = <_DeferredCameraPlayer>[];
  final shots = <String>[];

  void record(String cameraId, String event) => events.add('$cameraId:$event');

  void opened(String cameraId, Uri uri) {
    final next = (openCounts[cameraId] ?? 0) + 1;
    openCounts[cameraId] = next;
    if (next > (maxOpenCounts[cameraId] ?? 0)) {
      maxOpenCounts[cameraId] = next;
    }
    (openedUris[cameraId] ??= []).add(uri);
    record(cameraId, 'open:${uri.path}');
  }

  void closed(String cameraId) {
    openCounts[cameraId] = (openCounts[cameraId] ?? 1) - 1;
    record(cameraId, 'dispose');
  }

  int get totalCreated =>
      playersByCamera.values.fold(0, (sum, list) => sum + list.length);
}

class _MockBackend extends Fake implements NativePlayer {
  _MockBackend(this._player);

  final _MockPlayer _player;

  @override
  PlayerConfiguration get configuration => const PlayerConfiguration();

  @override
  Future<String> getProperty(
    String property, {
    bool waitForInitialization = true,
  }) async {
    final b = _player.behavior;
    _player.log.record(b.id, 'probe:$property');
    return switch (property) {
      'video-pts' => '${b.videoPts}',
      'cache-speed' => '${b.cacheSpeed}',
      'demuxer-cache-duration' => '${b.bufferedSeconds}',
      'hwdec-current' => 'vaapi',
      'frame-drop-count' => '2',
      'decoder-frame-drop-count' => '1',
      _ => '0',
    };
  }

  @override
  Future<void> setProperty(
    String property,
    String value, {
    bool waitForInitialization = true,
  }) async {
    final b = _player.behavior;
    if (property == 'vd-lavc-skipframe') {
      _player.log.record(b.id, 'budget:$value');
      if (b.failBudget) throw StateError('budget-failed');
      return;
    }
  }
}

class _ZoneBroadcast<T> {
  _ZoneBroadcast({this.onCancel})
    : _controller = StreamController<T>.broadcast(sync: true);

  final StreamController<T> _controller;
  final void Function()? onCancel;
  int _listeners = 0;

  bool get isClosed => _controller.isClosed;

  void add(T value) => _controller.add(value);

  Future<void> close() => _controller.close();

  Stream<T> get stream => Stream<T>.multi((multi) {
    _listeners++;
    final sub = _controller.stream.listen(
      multi.addSync,
      onError: multi.addErrorSync,
      onDone: multi.closeSync,
    );
    multi.onCancel = () async {
      unawaited(sub.cancel());
      if (--_listeners == 0) onCancel?.call();
    };
  }, isBroadcast: true);
}

class _MockStreams extends Fake implements PlayerStream {
  _MockStreams() {
    widths = _ZoneBroadcast<int?>(onCancel: () => widthCancelled = true);
    heights = _ZoneBroadcast<int?>(onCancel: () => heightCancelled = true);
  }

  final playingEvents = _ZoneBroadcast<bool>();
  final errors = _ZoneBroadcast<String>();
  final positions = _ZoneBroadcast<Duration>();
  late final _ZoneBroadcast<int?> widths;
  late final _ZoneBroadcast<int?> heights;
  final params = _ZoneBroadcast<VideoParams>();
  bool widthCancelled = false;
  bool heightCancelled = false;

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
  @override
  Stream<List<String>> get subtitle => const Stream.empty();

  void close() {
    for (final c in <Object>[
      playingEvents,
      errors,
      positions,
      widths,
      heights,
      params,
    ]) {
      final broadcast = c as _ZoneBroadcast;
      if (!broadcast.isClosed) unawaited(broadcast.close());
    }
  }
}

class _MockPlayer extends Fake implements Player {
  _MockPlayer(this.behavior, this.log, this.onAttach)
    : _width = behavior.width,
      _height = behavior.height;

  final _CameraBehavior behavior;
  final _FleetLog log;
  final void Function(_MockPlayer player) onAttach;
  late final _MockBackend backend = _MockBackend(this);
  @override
  late PlatformPlayer? platform = backend;
  @override
  final _MockStreams stream = _MockStreams();
  final firstFrame = Completer<void>();
  _MockController? controller;
  bool _playing = false;
  final bool _buffering = false;
  bool _opened = false;
  bool _disposed = false;
  int? _width;
  int? _height;

  bool get isDisposed => _disposed;

  @override
  PlayerState get state => PlayerState(
    playing: _playing,
    buffering: _buffering,
    completed: behavior.completed,
    width: _opened ? _width : null,
    height: _opened ? _height : null,
  );

  void emitFrameSignal({Rect? rect, int? width, int? height}) {
    if (width != null) {
      _width = width;
      if (!stream.widths.isClosed) stream.widths.add(width);
    }
    if (height != null) {
      _height = height;
      if (!stream.heights.isClosed) stream.heights.add(height);
    }
    if (rect != null && controller != null) {
      controller!.rect.value = rect;
    }
    if (!firstFrame.isCompleted) firstFrame.complete();
  }

  void updateRenderable({
    required Rect rect,
    required int width,
    required int height,
  }) {
    _width = width;
    _height = height;
    if (!stream.widths.isClosed) stream.widths.add(width);
    if (!stream.heights.isClosed) stream.heights.add(height);
    if (controller != null) controller!.rect.value = rect;
  }

  void emitError(String message) {
    if (!_disposed && !stream.errors.isClosed) stream.errors.add(message);
  }

  void emitPosition(Duration position) {
    if (!_disposed && !stream.positions.isClosed) {
      stream.positions.add(position);
    }
  }

  @override
  Future<void> open(Playable playable, {bool play = true}) async {
    final media = playable as Media;
    final uri = Uri.parse(media.uri);
    _opened = true;
    log.opened(behavior.id, uri);
    if (behavior.openException case final error?) throw error;
    if (behavior.holdOpen) {
      await Completer<void>().future;
    }
    if (behavior.openError case final message?) {
      if (!stream.errors.isClosed) stream.errors.add(message);
      return;
    }
    _playing = true;
    if (!stream.playingEvents.isClosed) stream.playingEvents.add(true);
    if (behavior.autoFrame && !firstFrame.isCompleted) {
      firstFrame.complete();
    }
  }

  @override
  Future<void> setAudioTrack(AudioTrack track) async {}

  @override
  Future<Uint8List?> screenshot({
    String? format = 'image/jpeg',
    bool includeLibassSubtitles = false,
  }) async {
    log.record(behavior.id, 'screenshot');
    return Uint8List(0);
  }

  @override
  Future<void> stop() async {
    log.record(behavior.id, 'stop');
    final gate = behavior.closeGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _playing = false;
    if (_opened) {
      log.closed(behavior.id);
    } else {
      log.record(behavior.id, 'dispose-unopened');
    }
    stream.close();
  }
}

class _MockController extends Fake implements VideoController {
  _MockController(this.player)
    : rect = ValueNotifier<Rect?>(player.behavior.initialRect);

  @override
  final _MockPlayer player;
  @override
  final notifier = ValueNotifier<PlatformVideoController?>(null);
  @override
  final ValueNotifier<Rect?> rect;

  @override
  Future<void> get waitUntilFirstFrameRendered => player.firstFrame.future;

  @override
  Future<void> setSize({int? width, int? height}) async {
    player.log.record(
      player.behavior.id,
      width == null ? 'size:native' : 'size:${width}x$height',
    );
  }
}

final class _FleetPlayerFactory extends LegacyPlayerFactory {
  _FleetPlayerFactory(this.behaviors, this.log);

  final Map<String, _CameraBehavior> behaviors;
  final _FleetLog log;
  final _pendingCameraIds = <String>[];

  void expectCamera(String cameraId) => _pendingCameraIds.add(cameraId);

  @override
  Player createPlayer(PlayerConfiguration configuration) {
    final cameraId = _pendingCameraIds.isNotEmpty
        ? _pendingCameraIds.removeAt(0)
        : behaviors.keys.first;
    final behavior = behaviors[cameraId]!;
    final player = _MockPlayer(behavior, log, (_) {});
    (log.playersByCamera[cameraId] ??= []).add(player);
    log.record(cameraId, 'create');
    return player;
  }

  @override
  VideoController createController(
    Player player,
    VideoControllerConfiguration configuration,
  ) {
    final mock = player as _MockPlayer;
    final controller = _MockController(mock);
    mock.controller = controller;
    (log.controllersByCamera[mock.behavior.id] ??= []).add(controller);
    log.record(mock.behavior.id, 'surface');
    return controller;
  }
}

final class _UriAwarePlayerFactory extends LegacyPlayerFactory {
  _UriAwarePlayerFactory(this.behaviors, this.log);

  final Map<String, _CameraBehavior> behaviors;
  final _FleetLog log;

  @override
  Player createPlayer(PlayerConfiguration configuration) {
    final player = _DeferredCameraPlayer(behaviors, log);
    log.deferredPlayers.add(player);
    return player;
  }

  @override
  VideoController createController(
    Player player,
    VideoControllerConfiguration configuration,
  ) {
    final deferred = player as _DeferredCameraPlayer;
    final controller = _DeferredController(deferred);
    deferred.controller = controller;
    return controller;
  }
}

class _DeferredCameraPlayer extends Fake implements Player {
  _DeferredCameraPlayer(this.behaviors, this.log);

  final Map<String, _CameraBehavior> behaviors;
  final _FleetLog log;
  _CameraBehavior? _behavior;
  _DeferredController? controller;
  @override
  late PlatformPlayer? platform = _DeferredBackend(this);
  @override
  final _MockStreams stream = _MockStreams();
  final firstFrame = Completer<void>();
  bool _playing = false;
  bool _opened = false;
  bool _disposed = false;

  bool get isDisposed => _disposed;
  _CameraBehavior get behavior => _behavior ?? behaviors.values.first;

  @override
  PlayerState get state => PlayerState(
    playing: _playing,
    completed: behavior.completed,
    width: _opened ? behavior.width : null,
    height: _opened ? behavior.height : null,
  );

  @override
  Future<void> open(Playable playable, {bool play = true}) async {
    final uri = Uri.parse((playable as Media).uri);
    for (final candidate in behaviors.values) {
      if (uri.path.contains('/${candidate.id}/')) {
        _behavior = candidate;
        break;
      }
    }
    _behavior ??= behaviors.values.first;
    _opened = true;
    log.opened(behavior.id, uri);
    if (behavior.openException case final error?) throw error;
    if (behavior.holdOpen) await Completer<void>().future;
    final errorMessage =
        behavior.openErrorForUri?.call(uri) ?? behavior.openError;
    if (errorMessage != null) {
      if (!stream.errors.isClosed) stream.errors.add(errorMessage);
      return;
    }
    _playing = true;
    if (!stream.playingEvents.isClosed) stream.playingEvents.add(true);
    if (controller != null) controller!.rect.value = behavior.initialRect;
    if (behavior.autoFrame && !firstFrame.isCompleted) firstFrame.complete();
  }

  @override
  Future<void> setAudioTrack(AudioTrack track) async {
    await _behavior?.audioGate?.future;
  }

  @override
  Future<Uint8List?> screenshot({
    String? format = 'image/jpeg',
    bool includeLibassSubtitles = false,
  }) async {
    log.shots.add(behavior.id);
    final held = behavior.heldShot;
    return held == null ? Uint8List(0) : await held.future;
  }

  @override
  Future<void> stop() async {
    final gate = _behavior?.closeGate;
    if (gate != null && !gate.isCompleted) await gate.future;
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    if (_behavior?.failDispose == true) throw StateError('dispose');
    if (_behavior?.holdOpen == true) await _behavior?.closeGate?.future;
    _disposed = true;
    _playing = false;
    if (_opened && _behavior != null) log.closed(_behavior!.id);
    stream.close();
  }
}

class _DeferredBackend extends Fake implements NativePlayer {
  _DeferredBackend(this._player);

  final _DeferredCameraPlayer _player;

  @override
  PlayerConfiguration get configuration => const PlayerConfiguration();

  @override
  Future<String> getProperty(
    String property, {
    bool waitForInitialization = true,
  }) async => switch (property) {
    'video-pts' => '${_player.behavior.videoPts}',
    'cache-speed' => '${_player.behavior.cacheSpeed}',
    'demuxer-cache-duration' => '${_player.behavior.bufferedSeconds}',
    'hwdec-current' => 'vaapi',
    _ => '0',
  };

  @override
  Future<void> setProperty(
    String property,
    String value, {
    bool waitForInitialization = true,
  }) async {
    if (property == 'vd-lavc-skipframe' && _player._behavior != null) {
      _player.log.record(_player.behavior.id, 'budget:$value');
    }
  }
}

class _TrackedRectNotifier extends ValueNotifier<Rect?> {
  _TrackedRectNotifier(super.value);

  int listenerCount = 0;

  @override
  void addListener(VoidCallback listener) {
    listenerCount++;
    super.addListener(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    listenerCount--;
    super.removeListener(listener);
  }
}

class _DeferredController extends Fake implements VideoController {
  _DeferredController(this.player)
    : rect = _TrackedRectNotifier(player.behavior.initialRect);

  @override
  final _DeferredCameraPlayer player;
  @override
  final notifier = ValueNotifier<PlatformVideoController?>(null);
  @override
  final _TrackedRectNotifier rect;

  @override
  Future<void> get waitUntilFirstFrameRendered => player.firstFrame.future;

  @override
  Future<void> setSize({int? width, int? height}) async {
    if (player._behavior != null) {
      final label = width == null ? 'native' : '${width}x$height';
      (player.log.sizesByCamera[player.behavior.id] ??= []).add(label);
      player.log.record(player.behavior.id, 'size:$label');
    }
  }
}

class _CustomInjectedSession extends RtspSession {
  _CustomInjectedSession({
    required super.camera,
    required super.password,
    required super.defaultPort,
    required super.bufferMs,
    required super.useMainStream,
  });

  int starts = 0;

  @override
  Future<void> start() async {
    starts++;
  }
}

MonitorLayoutIntent _intent(
  Map<String, _CameraBehavior> behaviors, {
  List<String>? slotIds,
  Set<int>? hiddenSlots,
  String? focusedCameraId,
  bool simpleMode = false,
  String resourceMode = 'balanced',
  String defaultStreamMode = 'auto',
  bool? manualMainStream,
  int bufferMs = 400,
  int defaultPort = 554,
  bool television = false,
  bool desktop = true,
  bool liveTuning = false,
  bool active = true,
  Map<String, int>? revisionOverrides,
}) {
  final ids = slotIds ?? behaviors.keys.toList(growable: false);
  return MonitorLayoutIntent(
    slots: [
      for (var i = 0; i < ids.length; i++)
        () {
          final behavior = behaviors[ids[i]]!;
          final device = behavior.device();
          return MonitorSlotIntent(
            camera: device,
            rawCamera: device,
            visible: !(hiddenSlots?.contains(i) ?? false),
            hasSubStream: behavior.hasSub,
            revisionOverride: revisionOverrides?[ids[i]],
          );
        }(),
    ],
    focusedCameraId: focusedCameraId,
    simpleMode: simpleMode,
    resourceMode: resourceMode,
    defaultStreamMode: defaultStreamMode,
    manualMainStream: manualMainStream,
    bufferMs: bufferMs,
    defaultPort: defaultPort,
    television: television,
    desktop: desktop,
    liveTuning: liveTuning,
    active: active,
    resolveOpen: (cameraId) async {
      final behavior = behaviors[cameraId];
      if (behavior == null) {
        return const ResolvedCameraFailed(EngineEffectOutcome.missingConfig);
      }
      behavior.resolveCalls++;
      final held = behavior.holdResolve;
      if (held != null) return held.future;
      if (behavior.resolveFailure case final outcome?) {
        return ResolvedCameraFailed(outcome);
      }
      return ResolvedCameraReady(
        camera: behavior.device(),
        password: behavior.password,
        defaultPort: defaultPort,
      );
    },
  );
}

void main() {
  test(
    'real Rust library loads explicitly for native I2 integration tests',
    () {
      expect(
        File(parityLibrary).existsSync(),
        isTrue,
        reason: 'librtsp_ffi.so ausente; rode cargo build --release --locked -p rtsp-ffi',
      );
      final native = loadParityNative();
      expect(native.abiVersion(), engineAbiVersion);
    },
  );

  group('stuck closes and captures', () {
    MonitorController create(
      FakeAsync time,
      Map<String, _CameraBehavior> fleet,
      _FleetLog log, {
      EngineMode mode = EngineMode.legacy,
      bool cap = true,
    }) => MonitorController(
      flags: EngineFlags(engine: mode, openCap: cap, adaptive: false),
      bridgeFactory: ({required clock, required latch}) =>
          SyncEngineBridge(clock: clock),
      clock: () => time.elapsed.inMilliseconds,
      fallbackLatch: EngineFallbackLatch(),
      playerFactory: _UriAwarePlayerFactory(fleet, log),
      legacyConnectionSpacing: Duration.zero,
    );

    for (final cap in [true, false]) {
      test('legacy resume is not delayed by another camera, cap=$cap', () {
        fakeAsync((t) {
          final gate = Completer<void>();
          final fleet = {
            'a': _CameraBehavior('a')
              ..holdOpen = true
              ..closeGate = gate,
            'b': _CameraBehavior('b'),
          };
          final log = _FleetLog();
          final c = create(t, fleet, log, cap: cap);
          c.syncLayout(_intent(fleet));
          t.elapse(const Duration(seconds: 1));
          expect(c.sessionFor('b')!.firstFrameRendered.value, true);
          c.setLifecycleActive(false);
          t.elapse(const Duration(seconds: 1));
          expect(log.openCounts['b'], 0);
          c.setLifecycleActive(true);
          t.elapse(const Duration(minutes: 2));
          expect(c.sessionFor('b')!.firstFrameRendered.value, true);
          expect(log.openedUris['b']!.length, 2);
          expect(c.sessionFor('a'), isNull);
          expect(log.openedUris['a']!.length, 1);
          expect(log.openCounts['a'], 1);
          gate.complete();
          t.elapse(const Duration(milliseconds: 100));
          expect(log.openCounts['a'], 1);
          expect(log.openedUris['a']!.length, 2);
          c.dispose();
          t.elapse(const Duration(seconds: 20));
        });
      });
    }

    test('legacy replacement and shutdown wait only for their own camera', () {
      fakeAsync((t) {
        final gate = Completer<void>();
        final fleet = {
          'a': _CameraBehavior('a')
            ..holdOpen = true
            ..closeGate = gate,
          'b': _CameraBehavior('b'),
          'c': _CameraBehavior('c'),
        };
        final log = _FleetLog();
        final c = create(t, fleet, log);
        c.syncLayout(_intent(fleet, slotIds: ['a', 'b']));
        t.elapse(const Duration(seconds: 1));
        expect(c.sessionFor('b')!.firstFrameRendered.value, true);
        c.syncLayout(_intent(fleet, slotIds: ['b', 'c']));
        t.elapse(const Duration(seconds: 2));
        expect(fleet['c']!.resolveCalls, 1);
        expect(c.sessionFor('c')!.firstFrameRendered.value, true);
        expect(c.sessionFor('b')!.firstFrameRendered.value, true);
        var done = false;
        c.dispose().then((_) => done = true);
        t.elapse(const Duration(minutes: 2));
        expect(done, false);
        expect(log.openCounts['b'], 0);
        expect(log.openCounts['c'], 0);
        expect(log.openCounts['a'], 1);
        gate.complete();
        t.elapse(const Duration(milliseconds: 100));
        expect(done, true);
        expect(log.openCounts['a'], 0);
      });
    });

    test('legacy freezes admissions with 64 stuck closes', () {
      fakeAsync((t) {
        final gate = Completer<void>();
        final fleet = {
          for (var i = 1; i <= 65; i++)
            'c$i': _CameraBehavior('c$i')
              ..holdOpen = true
              ..closeGate = gate,
          'last': _CameraBehavior('last'),
        };
        final log = _FleetLog();
        final c = create(t, fleet, log);
        c.syncLayout(_intent(fleet, resourceMode: 'light'));
        t.elapse(const Duration(seconds: 700));
        expect(log.openedUris.length, 65);
        expect(log.openedUris['last'], isNull);
        expect(c.connectionCoordinator.stuckCloses, 65);
        expect(c.connectionCoordinator.recovering, true);
        expect(c.connectionCoordinator.openingConnections, 0);
        gate.complete();
        t.elapse(const Duration(seconds: 1));
        expect(c.connectionCoordinator.stuckCloses, 0);
        expect(c.connectionCoordinator.recovering, false);
        expect(c.sessionFor('last')!.firstFrameRendered.value, true);
        c.dispose();
        t.elapse(const Duration(seconds: 30));
      });
    });

    test(
      'Rust removed camera keeps its capture until the player is released',
      () {
        fakeAsync((t) {
          final gate = Completer<void>();
          final fleet = {'a': _CameraBehavior('a'), 'b': _CameraBehavior('b')};
          final log = _FleetLog();
          final c = create(t, fleet, log, mode: EngineMode.rust);
          c.syncLayout(_intent(fleet));
          t.elapse(const Duration(seconds: 1));
          final a = c.sessionFor('a')!;
          expect(a.firstFrameRendered.value, true);
          final held = Completer<Uint8List?>();
          fleet['a']!.heldShot = held;
          var shotDone = false;
          a.screenshot().then((_) => shotDone = true);
          fleet['a']!
            ..holdOpen = true
            ..closeGate = gate;
          c.syncLayout(_intent(fleet, slotIds: ['b']));
          t.elapse(const Duration(seconds: 5));
          expect(shotDone, false);
          expect(log.openCounts['a'], 1);
          var ended = false;
          c.dispose().then((_) => ended = true);
          t.elapse(const Duration(minutes: 2));
          expect(ended, false);
          expect(shotDone, false);
          expect(log.openCounts['b'], 0);
          gate.complete();
          t.elapse(const Duration(seconds: 1));
          expect(log.openCounts['a'], 0);
          expect(shotDone, true);
          held.complete(null);
        });
      },
    );

    for (final mode in [EngineMode.legacy, EngineMode.rust]) {
      test('${mode.name} failed dispose keeps the camera stuck', () {
        fakeAsync((t) {
          final fleet = {'a': _CameraBehavior('a')};
          final log = _FleetLog();
          final c = create(t, fleet, log, mode: mode);
          c.syncLayout(_intent(fleet));
          t.elapse(const Duration(seconds: 1));
          expect(c.sessionFor('a')!.firstFrameRendered.value, true);
          fleet['a']!.failDispose = true;
          c.setLifecycleActive(false);
          t.elapse(const Duration(seconds: 1));
          fleet['a']!.failDispose = false;
          c.setLifecycleActive(true);
          t.elapse(const Duration(seconds: 20));
          expect(log.openCounts['a'], 1);
          expect(log.openedUris['a']!.length, 1);
          c.dispose();
          t.elapse(const Duration(seconds: 30));
        });
      });
    }

    test('legacy audio setup never pushes opens past the cap', () {
      fakeAsync((t) {
        final audio = Completer<void>();
        final fleet = {
          for (var i = 0; i < 4; i++)
            'p$i': _CameraBehavior('p$i')
              ..autoFrame = false
              ..audioGate = audio,
        };
        final log = _FleetLog();
        final c = create(t, fleet, log);
        c.syncLayout(_intent(fleet, resourceMode: 'light'));
        var peak = 0;
        for (var i = 0; i < 300; i++) {
          t.elapse(const Duration(milliseconds: 100));
          final opening = log.deferredPlayers
              .where(
                (p) => p._opened && !p.isDisposed && !p.firstFrame.isCompleted,
              )
              .length;
          if (opening > peak) peak = opening;
          expect(
            c.connectionCoordinator.openingConnections,
            lessThanOrEqualTo(2),
          );
        }
        expect(peak, 2);
        expect(log.openedUris.length, 4);
        audio.complete();
        c.dispose();
        t.elapse(const Duration(seconds: 30));
      });
    });

    test('Rust shutdown waits for the real disposal', () async {
      final fleet = {'l': _CameraBehavior('l')};
      final gate = Completer<void>();
      final log = _FleetLog();
      final time = Stopwatch()..start();
      final c = MonitorController(
        flags: const EngineFlags(engine: EngineMode.rust, adaptive: false),
        bridgeFactory: ({required clock, required latch}) =>
            SyncEngineBridge(clock: clock),
        clock: () => time.elapsedMilliseconds,
        fallbackLatch: EngineFallbackLatch(),
        playerFactory: _UriAwarePlayerFactory(fleet, log),
      );
      await c.syncLayout(_intent(fleet));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(c.sessionFor('l')!.firstFrameRendered.value, true);
      fleet['l']!
        ..holdOpen = true
        ..closeGate = gate;
      await c.syncLayout(_intent(fleet, slotIds: []));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      var done = false;
      final pending = c.dispose().then((_) => done = true);
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(done, false);
      expect(log.openCounts['l'], 1);
      gate.complete();
      await pending.timeout(const Duration(seconds: 1));
      expect(log.openCounts['l'], 0);
    });

    Future<AppStore> makeStore(Map<String, _CameraBehavior> behaviors) async {
      final cameras = [for (final b in behaviors.values) b.device()];
      final repo = MemoryRepository()
        ..value = AppConfiguration(
          cameras: cameras,
          slotCameraIds: cameras.map((c) => c.id).toList(),
          layoutId: 'GRID_4',
          simpleMode: false,
          tutorialCompleted: true,
        );
      final creds = MemoryCredentials();
      for (final b in behaviors.values) {
        if (b.password case final secret?) await creds.write(b.id, secret);
      }
      final store = AppStore(repository: repo, credentials: creds);
      await store.load();
      return store;
    }

    for (final remove in [true, false]) {
      testWidgets(
        'Rust thumbnail capture follows its own player, remove=$remove',
        (tester) async {
          tester.view.devicePixelRatio = 1;
          tester.view.physicalSize = const Size(1280, 800);
          addTearDown(tester.view.reset);
          final held = Completer<Uint8List?>();
          final fleet = {
            for (var i = 0; i < 4; i++)
              'cam-$i': _CameraBehavior('cam-$i')
                ..thumbnailCapturedAt = null
                ..heldShot = held,
          };
          final store = await makeStore(fleet);
          addTearDown(store.dispose);
          final gate = Completer<void>();
          final log = _FleetLog();
          await tester.pumpWidget(
            AppScope(
              store: store,
              child: MaterialApp(
                home: MonitorPage(
                  onExit: () {},
                  onConfigure: () {},
                  now: tester.binding.clock.now,
                  engineFlags: const EngineFlags(
                    engine: EngineMode.rust,
                    adaptive: false,
                  ),
                  fallbackLatch: EngineFallbackLatch(),
                  engineClock: () =>
                      tester.binding.clock.now().millisecondsSinceEpoch,
                  bridgeFactory: ({required clock, required latch}) =>
                      SyncEngineBridge(clock: clock),
                  playerFactory: _UriAwarePlayerFactory(fleet, log),
                ),
              ),
            ),
          );
          await tester.pump();
          for (var i = 0; i < 20; i++) {
            await tester.pump(const Duration(milliseconds: 100));
          }
          final first = log.shots.single;
          final p = log.deferredPlayers.singleWhere(
            (p) => p.behavior.id == first,
          );
          if (remove) {
            fleet[first]!
              ..holdOpen = true
              ..closeGate = gate;
            await tester.runAsync(
              () => store.setSlot(fleet.keys.toList().indexOf(first), null),
            );
            await tester.pump();
          } else {
            await tester.tap(
              find.byKey(const ValueKey('monitor-camera-slot-0')),
            );
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 300));
            await tester.tap(find.byKey(const ValueKey('monitor-stream-hd')));
            await tester.pump();
          }
          for (var i = 0; i < 65; i++) {
            await tester.pump(const Duration(milliseconds: 100));
          }
          expect(held.isCompleted, false);
          if (remove) {
            expect(p.isDisposed, false);
            await tester.pump(const Duration(minutes: 2));
            expect(log.shots, [first]);
          } else {
            expect(p.isDisposed, true);
            expect(log.openedUris[first]!.length, 2);
            await tester.pump(const Duration(seconds: 5));
            expect(log.shots.length, greaterThan(1));
          }
          await tester.pumpWidget(const SizedBox());
          await tester.pump();
          gate.complete();
          held.complete(null);
          await tester.pump();
          expect(tester.takeException(), isNull);
        },
      );
    }

    testWidgets(
      'legacy HD switch reopens healthy cameras while another dispose is stuck',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);
        final gate = Completer<void>();
        final fleet = {
          'stuck': _CameraBehavior('stuck')
            ..holdOpen = true
            ..closeGate = gate,
          'healthy': _CameraBehavior('healthy'),
        };
        final store = await makeStore(fleet);
        addTearDown(store.dispose);
        final log = _FleetLog();
        Future<void> advance(Duration step, int times) async {
          for (var i = 0; i < times; i++) {
            await tester.pump(step);
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)),
            );
          }
        }

        await tester.pumpWidget(
          AppScope(
            store: store,
            child: MaterialApp(
              home: MonitorPage(
                onExit: () {},
                onConfigure: () {},
                now: tester.binding.clock.now,
                engineFlags: const EngineFlags(
                  engine: EngineMode.legacy,
                  adaptive: false,
                ),
                fallbackLatch: EngineFallbackLatch(),
                engineClock: () =>
                    tester.binding.clock.now().millisecondsSinceEpoch,
                playerFactory: _UriAwarePlayerFactory(fleet, log),
              ),
            ),
          ),
        );
        await tester.pump();
        await advance(const Duration(milliseconds: 100), 20);
        expect(log.openedUris['healthy']!.length, 1);
        expect(log.openCounts['healthy'], 1);

        await tester.tap(find.byKey(const ValueKey('monitor-camera-slot-0')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.byKey(const ValueKey('monitor-stream-hd')));
        await tester.pump();
        await advance(const Duration(seconds: 1), 120);

        final healthyReopened = log.openedUris['healthy']!.length;
        final healthyOpenCount = log.openCounts['healthy'];
        final stuckOpened = log.openedUris['stuck']!.length;
        final stuckOpenCount = log.openCounts['stuck'];
        await tester.pumpWidget(const SizedBox());
        await tester.pump();
        gate.complete();
        await tester.pump(const Duration(seconds: 20));

        expect(
          healthyReopened,
          2,
          reason: 'healthy camera should reopen in HD instead of hanging on stuck camera teardown',
        );
        expect(healthyOpenCount, 1);
        expect(stuckOpened, 1);
        expect(stuckOpenCount, 1);
      },
    );

    testWidgets(
      'legacy failure with a stuck capture and close keeps a single capture',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);
        final held = Completer<Uint8List?>();
        final gate = Completer<void>();
        final fleet = {
          for (var i = 0; i < 4; i++)
            'cam-$i': _CameraBehavior('cam-$i')
              ..thumbnailCapturedAt = null
              ..heldShot = held,
        };
        final store = await makeStore(fleet);
        addTearDown(store.dispose);
        final log = _FleetLog();
        await tester.pumpWidget(
          AppScope(
            store: store,
            child: MaterialApp(
              home: MonitorPage(
                onExit: () {},
                onConfigure: () {},
                now: tester.binding.clock.now,
                engineFlags: const EngineFlags(
                  engine: EngineMode.legacy,
                  adaptive: false,
                  deferThumbnails: true,
                ),
                fallbackLatch: EngineFallbackLatch(),
                engineClock: () =>
                    tester.binding.clock.now().millisecondsSinceEpoch,
                playerFactory: _UriAwarePlayerFactory(fleet, log),
              ),
            ),
          ),
        );
        await tester.pump();
        for (var i = 0; i < 25; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(log.shots, hasLength(1));
        final first = log.shots.single;
        final player = log.deferredPlayers.singleWhere(
          (p) => p.behavior.id == first,
        );
        fleet[first]!
          ..holdOpen = true
          ..closeGate = gate
          ..completed = true;

        for (var i = 0; i < 120; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }

        final shotsWhileAlive = List<String>.from(log.shots);
        final firstDisposed = player.isDisposed;
        final shotCompleted = held.isCompleted;

        await tester.pumpWidget(const SizedBox());
        await tester.pump();
        gate.complete();
        held.complete(null);
        await tester.pump(const Duration(seconds: 20));

        expect(firstDisposed, isFalse);
        expect(shotCompleted, isFalse);
        expect(
          shotsWhileAlive,
          [first],
          reason: 'must not start a second screenshot while first player is still alive with capture in flight',
        );
      },
    );
  });

  group('open cap', () {
    for (final (mode, openCap, expected) in [
      (EngineMode.rust, true, 3),
      (EngineMode.rust, false, 5),
      (EngineMode.legacy, true, 3),
      (EngineMode.legacy, false, 5),
    ]) {
      test(
        '${mode.name} with openCap=$openCap opens $expected silent cameras',
        () {
          fakeAsync((async) {
            final behaviors = {
              for (var i = 1; i <= 5; i++)
                'cam-$i': _CameraBehavior('cam-$i')..autoFrame = false,
            };
            final log = _FleetLog();
            final controller = MonitorController(
              flags: EngineFlags(engine: mode, openCap: openCap),
              bridgeFactory: ({required clock, required latch}) =>
                  SyncEngineBridge(clock: clock),
              clock: () => async.elapsed.inMilliseconds,
              fallbackLatch: EngineFallbackLatch(),
              playerFactory: _UriAwarePlayerFactory(behaviors, log),
              legacyConnectionSpacing: Duration.zero,
            );
            controller.syncLayout(_intent(behaviors));
            async.elapse(const Duration(seconds: 3));
            expect(log.openedUris.keys, hasLength(expected));

            behaviors['cam-1']!.autoFrame = true;
            async.elapse(const Duration(seconds: 7));
            expect(log.openedUris.keys, hasLength(5));

            controller.dispose();
            async.elapse(const Duration(seconds: 20));
          });
        },
      );
    }

    for (final mode in [EngineMode.rust, EngineMode.legacy]) {
      test(
        '${mode.name} keeps the cap while timed-out opens still await stop',
        () {
          fakeAsync((async) {
            final gate = Completer<void>();
            final behaviors = {
              for (var i = 1; i <= 4; i++)
                'cam-$i': _CameraBehavior('cam-$i')
                  ..holdOpen = true
                  ..closeGate = gate,
            };
            final log = _FleetLog();
            final controller = MonitorController(
              flags: EngineFlags(engine: mode),
              bridgeFactory: ({required clock, required latch}) =>
                  SyncEngineBridge(clock: clock),
              clock: () => async.elapsed.inMilliseconds,
              fallbackLatch: EngineFallbackLatch(),
              playerFactory: _UriAwarePlayerFactory(behaviors, log),
              legacyConnectionSpacing: Duration.zero,
            );
            controller.syncLayout(_intent(behaviors, resourceMode: 'light'));
            async.elapse(const Duration(seconds: 7));
            expect(log.openedUris.keys, hasLength(2));
            async.elapse(const Duration(milliseconds: 1400));
            final opening = log.deferredPlayers
                .where((p) => p._opened && !p.isDisposed && p.behavior.holdOpen)
                .length;
            gate.complete();
            controller.dispose();
            async.elapse(const Duration(seconds: 20));
            expect(opening, lessThanOrEqualTo(2));
          });
        },
      );
    }

    test('legacy cancelling wait for first frame must not release slot during stop', () {
      fakeAsync((async) {
        final gate = Completer<void>();
        final behaviors = {
          for (var i = 1; i <= 4; i++)
            'cam-$i': _CameraBehavior('cam-$i', hasSub: false)
              ..autoFrame = false
              ..closeGate = gate,
        };
        final log = _FleetLog();
        final controller = MonitorController(
          flags: const EngineFlags(engine: EngineMode.legacy, openCap: true),
          clock: () => async.elapsed.inMilliseconds,
          fallbackLatch: EngineFallbackLatch(),
          playerFactory: _UriAwarePlayerFactory(behaviors, log),
          legacyConnectionSpacing: Duration.zero,
        );
        controller.syncLayout(_intent(behaviors, resourceMode: 'light'));
        async.elapse(const Duration(seconds: 1));
        expect(controller.connectionCoordinator.queuedOpens, 2);
        for (final p in log.deferredPlayers.where((p) => p._opened).toList()) {
          p.stream.errors.add('Connection refused');
        }
        async.elapse(const Duration(milliseconds: 100));
        final pending = log.deferredPlayers
            .where(
              (p) => p._opened && !p.isDisposed && !p.firstFrame.isCompleted,
            )
            .length;
        gate.complete();
        controller.dispose();
        async.elapse(const Duration(seconds: 20));
        expect(pending, 2);
      });
    });

    for (final mode in [EngineMode.rust, EngineMode.legacy]) {
      test('${mode.name} hung stop and dispose before close deadline', () {
        fakeAsync((async) {
          final gate = Completer<void>();
          final behaviors = {
            for (var i = 1; i <= 4; i++)
              'cam-$i': _CameraBehavior('cam-$i')
                ..holdOpen = true
                ..closeGate = gate,
          };
          final log = _FleetLog();
          final controller = MonitorController(
            flags: EngineFlags(engine: mode, openCap: true),
            bridgeFactory: ({required clock, required latch}) =>
                SyncEngineBridge(clock: clock),
            clock: () => async.elapsed.inMilliseconds,
            fallbackLatch: EngineFallbackLatch(),
            playerFactory: _UriAwarePlayerFactory(behaviors, log),
            legacyConnectionSpacing: Duration.zero,
          );
          controller.syncLayout(_intent(behaviors, resourceMode: 'light'));
          async.elapse(const Duration(milliseconds: 12100));
          final pending = log.deferredPlayers
              .where((p) => p._opened && !p.isDisposed && p.behavior.holdOpen)
              .length;
          expect(log.openedUris.keys, hasLength(2));
          async.elapse(const Duration(milliseconds: 6500));
          final stuck = log.deferredPlayers
              .where((p) => p._opened && !p.isDisposed)
              .length;
          final entered = log.openedUris.keys.toList();
          final reopened = [
            for (final id in ['cam-1', 'cam-2']) log.openedUris[id]!.length,
          ];
          gate.complete();
          controller.dispose();
          async.elapse(const Duration(seconds: 30));
          expect(pending, 2);
          expect(stuck, 4);
          expect(entered, ['cam-1', 'cam-2', 'cam-3', 'cam-4']);
          expect(reopened, [1, 1]);
        });
      });
    }

    test(
      'disabled cap preserves legacy preparation FIFO across focus change',
      () {
        fakeAsync((async) {
          final behaviors = {
            for (var i = 1; i <= 4; i++)
              'cam-$i': _CameraBehavior('cam-$i', hasSub: false)
                ..autoFrame = false,
          };
          final log = _FleetLog();
          final controller = MonitorController(
            flags: const EngineFlags(
              engine: EngineMode.legacy,
              openCap: false,
              deferThumbnails: false,
            ),
            clock: () => async.elapsed.inMilliseconds,
            fallbackLatch: EngineFallbackLatch(),
            playerFactory: _UriAwarePlayerFactory(behaviors, log),
            legacyConnectionSpacing: Duration.zero,
          );
          final blocker = controller.connectionCoordinator.request();
          controller.syncLayout(_intent(behaviors, resourceMode: 'light'));
          async.flushMicrotasks();
          expect(controller.connectionCoordinator.queuedConnections, 4);
          controller.syncLayout(
            _intent(behaviors, resourceMode: 'light', focusedCameraId: 'cam-4'),
          );
          async.flushMicrotasks();
          blocker.ready.then((lease) => lease!.release());
          async.flushMicrotasks();
          final order = log.openedUris.keys.toList();
          controller.dispose();
          async.elapse(const Duration(seconds: 20));
          expect(order, ['cam-1', 'cam-2', 'cam-3', 'cam-4']);
        });
      },
    );

    test(
      'legacy adopted after Rust failure updates focus on queued tickets',
      () {
        fakeAsync((async) {
          final behaviors = {
            for (var i = 1; i <= 4; i++)
              'cam-$i': _CameraBehavior('cam-$i', hasSub: false)
                ..autoFrame = false,
          };
          final log = _FleetLog();
          late FakeEngineBridge bridge;
          final controller = MonitorController(
            flags: const EngineFlags(engine: EngineMode.rust, openCap: true),
            bridgeFactory: ({required clock, required latch}) =>
                bridge = FakeEngineBridge(latch: latch),
            clock: () => async.elapsed.inMilliseconds,
            fallbackLatch: EngineFallbackLatch(),
            playerFactory: _UriAwarePlayerFactory(behaviors, log),
            legacyConnectionSpacing: Duration.zero,
          );
          controller.syncLayout(_intent(behaviors, resourceMode: 'light'));
          async.flushMicrotasks();
          bridge.fail(EngineFallbackReason.stepFailed);
          async.elapse(const Duration(seconds: 1));
          expect(controller.connectionCoordinator.queuedOpens, 2);
          controller.syncLayout(
            _intent(behaviors, resourceMode: 'light', focusedCameraId: 'cam-4'),
          );
          async.elapse(const Duration(seconds: 1));
          log.deferredPlayers.first.firstFrame.complete();
          async.elapse(const Duration(milliseconds: 300));
          final order = log.openedUris.keys.toList();
          controller.dispose();
          async.elapse(const Duration(seconds: 20));
          expect(order, ['cam-1', 'cam-2', 'cam-4']);
        });
      },
    );

    test('legacy frees confirmed closes during layout replacement', () {
      fakeAsync((async) {
        final behaviors = {
          for (var i = 1; i <= 4; i++)
            'cam-$i': _CameraBehavior('cam-$i')..holdOpen = i <= 2,
        };
        final log = _FleetLog();
        final controller = MonitorController(
          flags: const EngineFlags(engine: EngineMode.legacy),
          clock: () => async.elapsed.inMilliseconds,
          fallbackLatch: EngineFallbackLatch(),
          playerFactory: _UriAwarePlayerFactory(behaviors, log),
          legacyConnectionSpacing: Duration.zero,
        );
        controller.syncLayout(
          _intent(
            behaviors,
            slotIds: ['cam-1', 'cam-2'],
            resourceMode: 'light',
          ),
        );
        async.elapse(const Duration(seconds: 1));
        expect(log.openedUris.keys, hasLength(2));
        controller.syncLayout(
          _intent(
            behaviors,
            slotIds: ['cam-3', 'cam-4'],
            resourceMode: 'light',
          ),
        );
        async.elapse(const Duration(seconds: 1));
        expect(log.openCounts['cam-1'], 0);
        expect(log.openCounts['cam-2'], 0);
        final blocked = controller.connectionCoordinator.queuedOpens;
        controller.dispose();
        async.elapse(const Duration(seconds: 20));
        expect(blocked, 0);
      });
    });

    test(
      'legacy updates priority when an already queued camera gains focus',
      () {
        fakeAsync((async) {
          final behaviors = {
            for (var i = 1; i <= 4; i++)
              'cam-$i': _CameraBehavior('cam-$i', hasSub: false)
                ..autoFrame = false,
          };
          final log = _FleetLog();
          final controller = MonitorController(
            flags: const EngineFlags(engine: EngineMode.legacy),
            clock: () => async.elapsed.inMilliseconds,
            fallbackLatch: EngineFallbackLatch(),
            playerFactory: _UriAwarePlayerFactory(behaviors, log),
            legacyConnectionSpacing: Duration.zero,
          );
          controller.syncLayout(_intent(behaviors, resourceMode: 'light'));
          async.elapse(const Duration(seconds: 1));
          expect(controller.connectionCoordinator.queuedOpens, 2);
          controller.syncLayout(
            _intent(behaviors, resourceMode: 'light', focusedCameraId: 'cam-4'),
          );
          async.elapse(const Duration(seconds: 1));
          log.deferredPlayers.first.firstFrame.complete();
          async.elapse(const Duration(milliseconds: 300));
          final order = log.openedUris.keys.toList();
          controller.dispose();
          async.elapse(const Duration(seconds: 20));
          expect(order, ['cam-1', 'cam-2', 'cam-4']);
        });
      },
    );

    test('legacy cap holds the slot until the first frame or failure', () {
      fakeAsync((async) {
        final behaviors = {
          for (var i = 1; i <= 4; i++)
            'cam-$i': _CameraBehavior('cam-$i')..autoFrame = false,
        };
        final log = _FleetLog();
        final controller = MonitorController(
          flags: const EngineFlags(engine: EngineMode.legacy),
          clock: () => async.elapsed.inMilliseconds,
          fallbackLatch: EngineFallbackLatch(),
          playerFactory: _UriAwarePlayerFactory(behaviors, log),
          legacyConnectionSpacing: Duration.zero,
        );
        controller.syncLayout(_intent(behaviors, resourceMode: 'light'));
        async.elapse(const Duration(seconds: 3));
        expect(log.openedUris.keys, hasLength(2));
        expect(controller.connectionCoordinator.openingConnections, 2);
        expect(controller.connectionCoordinator.queuedOpens, 2);

        async.elapse(const Duration(seconds: 6));
        expect(log.openedUris.keys, hasLength(4));

        controller.dispose();
        async.elapse(const Duration(seconds: 20));
        expect(controller.connectionCoordinator.openingConnections, 0);
      });
    });
  });

  group('mode matrix and single Rust engine per monitor', () {
    test('legacy mode runs without creating any Rust bridge', () {
      fakeAsync((async) {
        final behaviors = {
          'cam-1': _CameraBehavior('cam-1'),
          'cam-2': _CameraBehavior('cam-2'),
        };
        final log = _FleetLog();
        var bridgeCalls = 0;
        final controller = MonitorController(
          flags: const EngineFlags(engine: EngineMode.legacy),
          bridgeFactory: ({required clock, required latch}) {
            bridgeCalls++;
            return SyncEngineBridge(clock: clock);
          },
          clock: () => async.elapsed.inMilliseconds,
          fallbackLatch: EngineFallbackLatch(),
          playerFactory: _UriAwarePlayerFactory(behaviors, log),
          legacyConnectionSpacing: Duration.zero,
        );
        expect(controller.diagnostics.value.requestedMode, EngineMode.legacy);
        expect(controller.diagnostics.value.effectiveMode, EngineMode.legacy);
        expect(controller.diagnostics.value.fellBack, isFalse);

        controller.syncLayout(_intent(behaviors));
        async.flushMicrotasks();

        expect(bridgeCalls, 0);
        expect(controller.sessions.keys, {'cam-1', 'cam-2'});
        expect(
          controller.sessions.values.every((s) => s.firstFrameRendered.value),
          isTrue,
        );
        expect(log.maxOpenCounts['cam-1'], 1);
        expect(log.maxOpenCounts['cam-2'], 1);

        controller.dispose();
        async.flushMicrotasks();
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('shadow mode connects real layout and mirrors real Rust without duplicate players', () {
      fakeAsync((async) {
        final behaviors = {
          'cam-1': _CameraBehavior('cam-1'),
          'cam-2': _CameraBehavior('cam-2'),
        };
        final log = _FleetLog();
        final shadowDiag = ShadowDiagnostics(capacity: 256);
        final bridges = <SyncEngineBridge>[];
        final shadows = ShadowMonitors(
          bridgeFactory: (clock) {
            final b = SyncEngineBridge(clock: clock);
            bridges.add(b);
            return b;
          },
          clock: () => async.elapsed.inMilliseconds,
          diagnostics: shadowDiag,
          sizedTextures: false,
          observeLifecycle: false,
        );
        final controller = MonitorController(
          flags: const EngineFlags(engine: EngineMode.shadow),
          clock: () => async.elapsed.inMilliseconds,
          fallbackLatch: EngineFallbackLatch(),
          playerFactory: _UriAwarePlayerFactory(behaviors, log),
          shadowMonitors: shadows,
          legacyConnectionSpacing: Duration.zero,
        );
        expect(controller.diagnostics.value.requestedMode, EngineMode.shadow);
        expect(controller.diagnostics.value.effectiveMode, EngineMode.shadow);

        controller.syncLayout(
          _intent(behaviors, resourceMode: 'light', focusedCameraId: 'cam-1'),
        );
        async.flushMicrotasks();
        async.elapse(const Duration(seconds: 1));

        expect(bridges, hasLength(1));
        expect(log.maxOpenCounts['cam-1'], 1);
        expect(log.maxOpenCounts['cam-2'], 1);
        final layouts = bridges.single.batches
            .expand((batch) => batch)
            .whereType<ReplaceLayoutEvent>()
            .toList();
        expect(layouts, isNotEmpty);
        expect(layouts.last.settings.profile, EngineAdmissionProfile.light);
        expect(layouts.last.focus, isNotNull);

        controller.dispose();
        async.flushMicrotasks();
        expect(shadowDiag.unexpected, 0);
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('rust mode uses one real Rust instance for 4 cameras with zero legacy timers', () {
      fakeAsync((async) {
        final behaviors = {
          for (var i = 1; i <= 4; i++) 'cam-$i': _CameraBehavior('cam-$i'),
        };
        final log = _FleetLog();
        final bridges = <SyncEngineBridge>[];
        final controller = MonitorController(
          flags: const EngineFlags(engine: EngineMode.rust),
          bridgeFactory: ({required clock, required latch}) {
            final bridge = SyncEngineBridge(clock: clock);
            bridges.add(bridge);
            return bridge;
          },
          clock: () => async.elapsed.inMilliseconds,
          fallbackLatch: EngineFallbackLatch(),
          playerFactory: _UriAwarePlayerFactory(behaviors, log),
          sizedTextures: true,
        );
        expect(controller.diagnostics.value.requestedMode, EngineMode.rust);
        expect(controller.diagnostics.value.effectiveMode, EngineMode.rust);
        expect(controller.isRustActive, isTrue);

        controller.syncLayout(_intent(behaviors));
        async.flushMicrotasks();

        expect(bridges, hasLength(1));
        expect(async.pendingTimers.length, lessThanOrEqualTo(1));
        expect(controller.connectionCoordinator.activeConnections, 0);
        expect(controller.connectionCoordinator.queuedConnections, 0);

        async.elapse(const Duration(seconds: 2));
        expect(async.pendingTimers.length, lessThanOrEqualTo(1));
        for (final id in behaviors.keys) {
          final session = controller.sessionFor(id)!;
          expect(session.status.value, CameraPlaybackStatus.playing);
          expect(session.firstFrameRendered.value, isTrue);
          expect(log.maxOpenCounts[id], 1);
          expect(log.openCounts[id], 1);
        }

        controller.dispose();
        async.flushMicrotasks();
        for (final id in behaviors.keys) {
          expect(log.openCounts[id], 0);
        }
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('rust mode works end-to-end over a dedicated IsolateEngineBridge with real librtsp_ffi.so', () async {
      final behaviors = {
        'cam-1': _CameraBehavior('cam-1'),
        'cam-2': _CameraBehavior('cam-2'),
      };
      final log = _FleetLog();
      var bridgeCount = 0;
      final controller = MonitorController(
        flags: const EngineFlags(engine: EngineMode.rust),
        bridgeFactory: ({required clock, required latch}) {
          bridgeCount++;
          return IsolateEngineBridge(
            nativeFactory: loadParityNative,
            clock: clock,
            latch: latch,
          );
        },
        fallbackLatch: EngineFallbackLatch(),
        playerFactory: _UriAwarePlayerFactory(behaviors, log),
      );

      await controller.syncLayout(_intent(behaviors));
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (controller.sessions.values.any(
        (s) => !s.firstFrameRendered.value,
      )) {
        if (DateTime.now().isAfter(deadline)) {
          fail('isolate rust sessions did not become ready');
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      expect(bridgeCount, 1);
      expect(controller.diagnostics.value.effectiveMode, EngineMode.rust);
      expect(controller.diagnostics.value.fellBack, isFalse);
      expect(log.maxOpenCounts['cam-1'], 1);
      expect(log.maxOpenCounts['cam-2'], 1);

      await controller.syncLayout(_intent(behaviors, manualMainStream: true));
      final hdDeadline = DateTime.now().add(const Duration(seconds: 5));
      while (controller.sessions.values.any(
        (s) => !s.useMainStream || !s.firstFrameRendered.value,
      )) {
        if (DateTime.now().isAfter(hdDeadline)) {
          fail('isolate rust HD switch did not settle');
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(log.maxOpenCounts['cam-1'], 1);
      expect(log.maxOpenCounts['cam-2'], 1);
      expect(log.openedUris['cam-1']!.last.path, '/privado/cam-1/main');

      await controller.dispose();
      expect(log.openCounts['cam-1'], 0);
      expect(log.openCounts['cam-2'], 0);
    });
  });

  group('rollback and failure recovery (C5)', () {
    test(
      'missing library falls back immediately to legacy with typed reason',
      () {
        fakeAsync((async) {
          final behaviors = {'cam-1': _CameraBehavior('cam-1')};
          final log = _FleetLog();
          final latch = EngineFallbackLatch();
          final recordedDiag = <MonitorEngineDiagnostics>[];
          final controller = MonitorController(
            flags: const EngineFlags(engine: EngineMode.rust),
            clock: () => async.elapsed.inMilliseconds,
            fallbackLatch: latch,
            playerFactory: _UriAwarePlayerFactory(behaviors, log),
            onDiagnosticsChanged: recordedDiag.add,
            legacyConnectionSpacing: Duration.zero,
          );

          expect(controller.diagnostics.value.requestedMode, EngineMode.rust);
          expect(controller.diagnostics.value.effectiveMode, EngineMode.legacy);
          expect(
            controller.diagnostics.value.fallbackReason,
            EngineFallbackReason.libraryMissing,
          );
          expect(controller.diagnostics.value.fellBack, isTrue);
          expect(latch.reason, EngineFallbackReason.libraryMissing);
          expect(recordedDiag.last, controller.diagnostics.value);

          controller.syncLayout(_intent(behaviors));
          async.flushMicrotasks();
          expect(
            controller.sessionFor('cam-1')!.firstFrameRendered.value,
            isTrue,
          );
          expect(log.maxOpenCounts['cam-1'], 1);

          controller.dispose();
          async.flushMicrotasks();
          expect(async.pendingTimers, isEmpty);
        });
      },
    );

    test('start failure with ABI mismatch rolls back to legacy and latches per process', () {
      fakeAsync((async) {
        final behaviors = {'cam-1': _CameraBehavior('cam-1')};
        final log = _FleetLog();
        final latch = EngineFallbackLatch();
        var bridgesCreated = 0;
        final controller = MonitorController(
          flags: const EngineFlags(engine: EngineMode.rust),
          bridgeFactory: ({required clock, required latch}) {
            bridgesCreated++;
            return FakeEngineBridge(
              startFailure: EngineFallbackReason.abiMismatch,
              latch: latch,
            );
          },
          clock: () => async.elapsed.inMilliseconds,
          fallbackLatch: latch,
          playerFactory: _UriAwarePlayerFactory(behaviors, log),
          legacyConnectionSpacing: Duration.zero,
        );

        controller.syncLayout(_intent(behaviors));
        async.flushMicrotasks();

        expect(bridgesCreated, 1);
        expect(controller.diagnostics.value.effectiveMode, EngineMode.legacy);
        expect(
          controller.diagnostics.value.fallbackReason,
          EngineFallbackReason.abiMismatch,
        );
        expect(controller.diagnostics.value.fellBack, isTrue);
        expect(
          controller.sessionFor('cam-1')!.firstFrameRendered.value,
          isTrue,
        );
        expect(log.maxOpenCounts['cam-1'], 1);

        final second = MonitorController(
          flags: const EngineFlags(engine: EngineMode.rust),
          bridgeFactory: ({required clock, required latch}) {
            bridgesCreated++;
            return SyncEngineBridge(clock: clock);
          },
          clock: () => async.elapsed.inMilliseconds,
          fallbackLatch: latch,
          playerFactory: _UriAwarePlayerFactory(behaviors, log),
          legacyConnectionSpacing: Duration.zero,
        );
        expect(second.diagnostics.value.effectiveMode, EngineMode.legacy);
        expect(
          second.diagnostics.value.fallbackReason,
          EngineFallbackReason.abiMismatch,
        );
        expect(bridgesCreated, 1);

        controller.dispose();
        second.dispose();
        async.flushMicrotasks();
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('bridge failure during opening closes in-flight players before legacy reopen without duplicates', () {
      fakeAsync((async) {
        final behaviors = {
          'cam-1': _CameraBehavior('cam-1')..autoFrame = false,
          'cam-2': _CameraBehavior('cam-2')..autoFrame = false,
        };
        final log = _FleetLog();
        late FakeEngineBridge bridge;
        final latch = EngineFallbackLatch();
        final controller = MonitorController(
          flags: const EngineFlags(engine: EngineMode.rust),
          bridgeFactory: ({required clock, required latch}) =>
              bridge = FakeEngineBridge(latch: latch),
          clock: () => async.elapsed.inMilliseconds,
          fallbackLatch: latch,
          playerFactory: _UriAwarePlayerFactory(behaviors, log),
          legacyConnectionSpacing: Duration.zero,
        );

        controller.syncLayout(_intent(behaviors));
        async.flushMicrotasks();
        final sent = bridge.flush();
        final layout = sent.whereType<ReplaceLayoutEvent>().single;

        bridge.emit(
          EngineStepOutput(
            seq: bridge.nextSeq(),
            effects: [
              OpenEffect(
                EngineTarget(
                  session: EngineId.of(1),
                  generation: EngineId.of(1),
                  op: EngineId.of(1),
                ),
                source: layout.slots[0].source,
                revision: layout.slots[0].revision,
                stream: EngineStreamKind.sub,
                options: const EngineOpenOptions(
                  bufferBytes: 512 * 1024,
                  liveTuning: false,
                ),
                deadlineMs: 8000,
              ),
              OpenEffect(
                EngineTarget(
                  session: EngineId.of(2),
                  generation: EngineId.of(1),
                  op: EngineId.of(2),
                ),
                source: layout.slots[1].source,
                revision: layout.slots[1].revision,
                stream: EngineStreamKind.sub,
                options: const EngineOpenOptions(
                  bufferBytes: 512 * 1024,
                  liveTuning: false,
                ),
                deadlineMs: 8000,
              ),
            ],
          ),
        );
        async.flushMicrotasks();

        final session1 = controller.sessionFor('cam-1')!;
        final session2 = controller.sessionFor('cam-2')!;
        expect(session1.firstFrameRendered.value, isFalse);
        expect(log.openCounts['cam-1'], 1);
        expect(log.openCounts['cam-2'], 1);

        behaviors['cam-1']!.autoFrame = true;
        behaviors['cam-2']!.autoFrame = true;

        bridge.fail(
          EngineFallbackReason.stepFailed,
          status: EngineStatus.internal,
        );
        async.flushMicrotasks();

        expect(controller.diagnostics.value.effectiveMode, EngineMode.legacy);
        expect(
          controller.diagnostics.value.fallbackReason,
          EngineFallbackReason.stepFailed,
        );
        expect(
          controller.diagnostics.value.fallbackStatus,
          EngineStatus.internal,
        );
        expect(controller.sessionFor('cam-1'), same(session1));
        expect(controller.sessionFor('cam-2'), same(session2));
        expect(session1.firstFrameRendered.value, isTrue);
        expect(session2.firstFrameRendered.value, isTrue);
        expect(log.maxOpenCounts['cam-1'], 1);
        expect(log.maxOpenCounts['cam-2'], 1);
        expect(log.openCounts['cam-1'], 1);
        expect(log.openCounts['cam-2'], 1);

        controller.dispose();
        async.flushMicrotasks();
        expect(log.openCounts['cam-1'], 0);
        expect(log.openCounts['cam-2'], 0);
        expect(async.pendingTimers, isEmpty);
      });
    });

    test(
      'stuck close isolates cam-1 while cam-2 migrates immediately on rollback',
      () {
        fakeAsync((async) {
          final gate = Completer<void>();
          final behaviors = {
            'cam-1': _CameraBehavior('cam-1')..closeGate = gate,
            'cam-2': _CameraBehavior('cam-2'),
          };
          final log = _FleetLog();
          late FakeEngineBridge bridge;
          final controller = MonitorController(
            flags: const EngineFlags(engine: EngineMode.rust),
            bridgeFactory: ({required clock, required latch}) =>
                bridge = FakeEngineBridge(latch: latch),
            clock: () => async.elapsed.inMilliseconds,
            fallbackLatch: EngineFallbackLatch(),
            playerFactory: _UriAwarePlayerFactory(behaviors, log),
            legacyConnectionSpacing: Duration.zero,
          );

          controller.syncLayout(_intent(behaviors));
          async.flushMicrotasks();
          final layout = bridge.flush().whereType<ReplaceLayoutEvent>().single;
          bridge.emit(
            EngineStepOutput(
              seq: bridge.nextSeq(),
              effects: [
                for (var i = 0; i < 2; i++)
                  OpenEffect(
                    EngineTarget(
                      session: EngineId.of(i + 1),
                      generation: EngineId.of(1),
                      op: EngineId.of(i + 1),
                    ),
                    source: layout.slots[i].source,
                    revision: layout.slots[i].revision,
                    stream: EngineStreamKind.sub,
                    options: const EngineOpenOptions(
                      bufferBytes: 512 * 1024,
                      liveTuning: false,
                    ),
                    deadlineMs: 8000,
                  ),
              ],
            ),
          );
          async.flushMicrotasks();
          expect(log.openCounts['cam-1'], 1);
          expect(log.openCounts['cam-2'], 1);

          bridge.fail(EngineFallbackReason.isolateLost);
          async.flushMicrotasks();

          expect(controller.diagnostics.value.effectiveMode, EngineMode.legacy);
          expect(
            controller.diagnostics.value.fallbackReason,
            EngineFallbackReason.isolateLost,
          );
          expect(
            controller.sessionFor('cam-2')!.firstFrameRendered.value,
            isTrue,
          );
          expect(
            controller.sessionFor('cam-1')!.firstFrameRendered.value,
            isFalse,
          );
          expect(log.maxOpenCounts['cam-1'], 1);
          expect(log.maxOpenCounts['cam-2'], 1);
          expect(log.openedUris['cam-1']!.length, 1);
          expect(log.openedUris['cam-2']!.length, 2);

          behaviors['cam-1']!.closeGate = null;
          gate.complete();
          async.flushMicrotasks();

          expect(
            controller.sessionFor('cam-1')!.firstFrameRendered.value,
            isTrue,
          );
          expect(log.maxOpenCounts['cam-1'], 1);
          expect(log.openedUris['cam-1']!.length, 2);

          controller.dispose();
          async.flushMicrotasks();
          expect(log.openCounts['cam-1'], 0);
          expect(log.openCounts['cam-2'], 0);
          expect(async.pendingTimers, isEmpty);
        });
      },
    );

    test('queue overflow triggers automatic rollback to legacy without leaking players', () {
      fakeAsync((async) {
        final behaviors = {'cam-1': _CameraBehavior('cam-1')};
        final log = _FleetLog();
        late FakeEngineBridge bridge;
        final controller = MonitorController(
          flags: const EngineFlags(engine: EngineMode.rust),
          bridgeFactory: ({required clock, required latch}) =>
              bridge = FakeEngineBridge(latch: latch),
          clock: () => async.elapsed.inMilliseconds,
          fallbackLatch: EngineFallbackLatch(),
          playerFactory: _UriAwarePlayerFactory(behaviors, log),
          legacyConnectionSpacing: Duration.zero,
        );

        controller.syncLayout(_intent(behaviors));
        async.flushMicrotasks();
        bridge.fail(EngineFallbackReason.queueOverflow);
        async.flushMicrotasks();

        expect(controller.diagnostics.value.effectiveMode, EngineMode.legacy);
        expect(
          controller.diagnostics.value.fallbackReason,
          EngineFallbackReason.queueOverflow,
        );
        expect(
          controller.sessionFor('cam-1')!.firstFrameRendered.value,
          isTrue,
        );
        expect(log.maxOpenCounts['cam-1'], 1);

        controller.dispose();
        async.flushMicrotasks();
        expect(log.openCounts['cam-1'], 0);
        expect(async.pendingTimers, isEmpty);
      });
    });
  });

  group(
    'closing semantics, profiles, HD/SD, focus and duplicate slots (C2)',
    () {
      test('delayed Closed references close_op_id and retired generation before reopening replacement', () {
        fakeAsync((async) {
          final closeGate = Completer<void>();
          final behaviors = {
            'cam-1': _CameraBehavior('cam-1')..closeGate = closeGate,
          };
          final log = _FleetLog();
          late SyncEngineBridge bridge;
          final controller = MonitorController(
            flags: const EngineFlags(engine: EngineMode.rust),
            bridgeFactory: ({required clock, required latch}) =>
                bridge = SyncEngineBridge(clock: clock),
            clock: () => async.elapsed.inMilliseconds,
            fallbackLatch: EngineFallbackLatch(),
            playerFactory: _UriAwarePlayerFactory(behaviors, log),
            closeTimeout: const Duration(milliseconds: 500),
          );

          controller.syncLayout(_intent(behaviors));
          async.flushMicrotasks();
          expect(
            controller.sessionFor('cam-1')!.firstFrameRendered.value,
            isTrue,
          );
          expect(controller.sessionFor('cam-1')!.useMainStream, isFalse);

          controller.syncLayout(_intent(behaviors, manualMainStream: true));
          async.flushMicrotasks();

          expect(log.maxOpenCounts['cam-1'], 1);
          expect(log.openedUris['cam-1']!.length, 1);

          async.elapse(const Duration(milliseconds: 700));
          expect(
            controller.sessionFor('cam-1')!.status.value,
            CameraPlaybackStatus.error,
          );
          expect(
            controller.sessionFor('cam-1')!.error.value,
            contains('excedeu o prazo'),
          );
          expect(log.openedUris['cam-1']!.length, 1);

          behaviors['cam-1']!.closeGate = null;
          closeGate.complete();
          async.flushMicrotasks();
          async.elapse(const Duration(milliseconds: 500));

          final closedEvents = bridge.batches
              .expand((batch) => batch)
              .whereType<ClosedEvent>()
              .toList();
          expect(closedEvents, hasLength(1));
          expect(closedEvents.single.target.generation, EngineId.of(1));
          expect(closedEvents.single.target.op.isZero, isFalse);

          expect(
            controller.sessionFor('cam-1')!.firstFrameRendered.value,
            isTrue,
          );
          expect(controller.sessionFor('cam-1')!.useMainStream, isTrue);
          expect(controller.sessionFor('cam-1')!.generation, 2);
          expect(log.maxOpenCounts['cam-1'], 1);
          expect(log.openedUris['cam-1']!.last.path, '/privado/cam-1/main');

          controller.dispose();
          async.flushMicrotasks();
          expect(async.pendingTimers, isEmpty);
        });
      });

      test('profile change, manual HD/SD and focus without stream change preserve surfaces', () {
        fakeAsync((async) {
          final behaviors = {
            'cam-sub': _CameraBehavior('cam-sub', hasSub: true),
            'cam-main-only': _CameraBehavior('cam-main-only', hasSub: false),
          };
          final log = _FleetLog();
          late SyncEngineBridge bridge;
          final controller = MonitorController(
            flags: const EngineFlags(engine: EngineMode.rust),
            bridgeFactory: ({required clock, required latch}) =>
                bridge = SyncEngineBridge(clock: clock),
            clock: () => async.elapsed.inMilliseconds,
            fallbackLatch: EngineFallbackLatch(),
            playerFactory: _UriAwarePlayerFactory(behaviors, log),
            sizedTextures: true,
          );

          controller.syncLayout(_intent(behaviors, resourceMode: 'balanced'));
          async.flushMicrotasks();
          async.elapse(const Duration(seconds: 1));
          expect(
            log.openedUris['cam-sub']!.single.path,
            '/privado/cam-sub/sub',
          );
          expect(
            log.openedUris['cam-main-only']!.single.path,
            '/privado/cam-main-only/main',
          );

          controller.updateFocus('cam-sub');
          async.flushMicrotasks();
          expect(log.openedUris['cam-sub']!.length, 1);
          expect(log.openedUris['cam-main-only']!.length, 1);
          expect(controller.sessionFor('cam-sub')!.isBackground, isFalse);
          expect(controller.sessionFor('cam-main-only')!.isBackground, isTrue);
          expect(log.events, contains('cam-main-only:budget:nonref'));

          controller.syncLayout(
            _intent(
              behaviors,
              resourceMode: 'light',
              television: true,
              focusedCameraId: 'cam-sub',
            ),
          );
          async.flushMicrotasks();
          final layouts = bridge.batches
              .expand((batch) => batch)
              .whereType<ReplaceLayoutEvent>()
              .toList();
          expect(
            layouts.last.settings.profile,
            EngineAdmissionProfile.television,
          );
          expect(layouts.last.settings.resourceMode, EngineResourceMode.light);

          controller.syncLayout(
            _intent(
              behaviors,
              resourceMode: 'balanced',
              manualMainStream: true,
              focusedCameraId: 'cam-sub',
            ),
          );
          async.flushMicrotasks();
          async.elapse(const Duration(seconds: 1));

          expect(log.openedUris['cam-sub']!.length, 2);
          expect(log.openedUris['cam-sub']!.last.path, '/privado/cam-sub/main');
          expect(log.openedUris['cam-main-only']!.length, 1);
          expect(log.maxOpenCounts['cam-sub'], 1);

          controller.dispose();
          async.flushMicrotasks();
          expect(async.pendingTimers, isEmpty);
        });
      });

      test('simple mode focus upgrades focused camera to main stream after closing sub', () {
        fakeAsync((async) {
          final behaviors = {
            'cam-1': _CameraBehavior('cam-1'),
            'cam-2': _CameraBehavior('cam-2'),
          };
          final log = _FleetLog();
          final controller = MonitorController(
            flags: const EngineFlags(engine: EngineMode.rust),
            bridgeFactory: ({required clock, required latch}) =>
                SyncEngineBridge(clock: clock),
            clock: () => async.elapsed.inMilliseconds,
            fallbackLatch: EngineFallbackLatch(),
            playerFactory: _UriAwarePlayerFactory(behaviors, log),
          );

          controller.syncLayout(_intent(behaviors, simpleMode: true));
          async.flushMicrotasks();
          async.elapse(const Duration(seconds: 1));
          expect(log.openedUris['cam-1']!.single.path, '/privado/cam-1/sub');
          expect(log.openedUris['cam-2']!.single.path, '/privado/cam-2/sub');

          controller.syncLayout(
            _intent(
              behaviors,
              simpleMode: true,
              focusedCameraId: 'cam-1',
              hiddenSlots: const {1},
            ),
          );
          async.flushMicrotasks();
          async.elapse(const Duration(seconds: 1));
          expect(log.openedUris['cam-1']!.last.path, '/privado/cam-1/main');
          expect(log.maxOpenCounts['cam-1'], 1);
          expect(log.openCounts['cam-2'], 0);
          expect(controller.sessionFor('cam-2'), isNull);

          controller.syncLayout(_intent(behaviors, simpleMode: true));
          async.flushMicrotasks();
          async.elapse(const Duration(seconds: 1));
          expect(log.openedUris['cam-1']!.last.path, '/privado/cam-1/sub');
          expect(log.openCounts['cam-2'], 1);
          expect(log.maxOpenCounts['cam-1'], 1);

          controller.dispose();
          async.flushMicrotasks();
          expect(async.pendingTimers, isEmpty);
        });
      });

      test('camera occupying two slots uses one session and the larger render box wins', () {
        fakeAsync((async) {
          final behaviors = {'cam-dup': _CameraBehavior('cam-dup')};
          final log = _FleetLog();
          final controller = MonitorController(
            flags: const EngineFlags(engine: EngineMode.rust),
            bridgeFactory: ({required clock, required latch}) =>
                SyncEngineBridge(clock: clock),
            clock: () => async.elapsed.inMilliseconds,
            fallbackLatch: EngineFallbackLatch(),
            playerFactory: _UriAwarePlayerFactory(behaviors, log),
            sizedTextures: true,
          );

          controller.syncLayout(
            _intent(behaviors, slotIds: const ['cam-dup', 'cam-dup']),
          );
          controller.resizeSlot(0, const Size(320, 180));
          controller.resizeSlot(1, const Size(640, 360));
          async.flushMicrotasks();
          async.elapse(const Duration(seconds: 1));

          expect(controller.sessions.length, 1);
          expect(log.maxOpenCounts['cam-dup'], 1);
          expect(log.openedUris['cam-dup']!.length, 1);
          expect(log.events, contains('cam-dup:size:640x360'));

          controller.dispose();
          async.flushMicrotasks();
          expect(async.pendingTimers, isEmpty);
        });
      });
    },
  );

  group('Rust-only scheduling, backoff, health probes and latency resync', () {
    test('transient failure reconnects strictly on Rust next_due_ms with zero legacy timers', () {
      fakeAsync((async) {
        final behaviors = {
          'cam-1': _CameraBehavior('cam-1')
            ..openError = 'connection refused sintético',
        };
        final log = _FleetLog();
        final controller = MonitorController(
          flags: const EngineFlags(engine: EngineMode.rust),
          bridgeFactory: ({required clock, required latch}) =>
              SyncEngineBridge(clock: clock),
          clock: () => async.elapsed.inMilliseconds,
          fallbackLatch: EngineFallbackLatch(),
          playerFactory: _UriAwarePlayerFactory(behaviors, log),
          jitterSeed: 7,
        );

        controller.syncLayout(_intent(behaviors));
        async.flushMicrotasks();

        final session = controller.sessionFor('cam-1')!;
        expect(session.status.value, CameraPlaybackStatus.reconnecting);
        expect(session.nextRetryDelay, isNotNull);
        expect(session.firstFrameRendered.value, isFalse);
        expect(async.pendingTimers, hasLength(1));

        behaviors['cam-1']!.openError = null;
        async.elapse(const Duration(seconds: 3));

        expect(session.status.value, CameraPlaybackStatus.playing);
        expect(session.firstFrameRendered.value, isTrue);
        expect(session.reconnectAttempts, 1);
        expect(session.generation, 2);
        expect(session.error.value, isNull);
        expect(log.maxOpenCounts['cam-1'], 1);
        expect(async.pendingTimers.length, lessThanOrEqualTo(1));

        controller.dispose();
        async.flushMicrotasks();
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('on-demand ProbeHealth detects stall and latency resync driven solely by Rust', () {
      fakeAsync((async) {
        final behaviors = {'cam-1': _CameraBehavior('cam-1')};
        final log = _FleetLog();
        final controller = MonitorController(
          flags: const EngineFlags(engine: EngineMode.rust),
          bridgeFactory: ({required clock, required latch}) =>
              SyncEngineBridge(clock: clock),
          clock: () => async.elapsed.inMilliseconds,
          fallbackLatch: EngineFallbackLatch(),
          playerFactory: _UriAwarePlayerFactory(behaviors, log),
          jitterSeed: 3,
        );

        controller.syncLayout(_intent(behaviors, liveTuning: true));
        async.flushMicrotasks();
        final session = controller.sessionFor('cam-1')!;
        expect(session.firstFrameRendered.value, isTrue);
        expect(session.generation, 1);

        behaviors['cam-1']!.bufferedSeconds = 6.0;
        async.elapse(const Duration(seconds: 5));
        expect(log.events, contains('cam-1:open:/privado/cam-1/sub'));
        expect(session.generation, 1);

        async.elapse(const Duration(seconds: 5));
        expect(session.status.value, CameraPlaybackStatus.reconnecting);
        expect(session.error.value, 'Atualizando a imagem para o ao vivo.');

        behaviors['cam-1']!.bufferedSeconds = 0.2;
        async.elapse(const Duration(seconds: 3));
        expect(session.status.value, CameraPlaybackStatus.playing);
        expect(session.firstFrameRendered.value, isTrue);
        expect(session.generation, 2);

        behaviors['cam-1']!.completed = true;
        async.elapse(const Duration(seconds: 5));
        expect(session.status.value, CameraPlaybackStatus.reconnecting);
        expect(session.error.value, contains('parou de responder'));

        controller.dispose();
        async.flushMicrotasks();
        expect(async.pendingTimers, isEmpty);
      });
    });
  });

  group('late credential resolution, denied auth and privacy (C2)', () {
    test('credentials resolve lazily only at OpenEffect, 401/missingSecret stay stable without leaking secrets', () {
      fakeAsync((async) {
        final behaviors = {
          'cam-auth': _CameraBehavior('cam-auth')
            ..openError = '401 Unauthorized',
          'cam-vault': _CameraBehavior('cam-vault')
            ..resolveFailure = EngineEffectOutcome.missingSecret,
        };
        final log = _FleetLog();
        late SyncEngineBridge bridge;
        final controller = MonitorController(
          flags: const EngineFlags(engine: EngineMode.rust),
          bridgeFactory: ({required clock, required latch}) =>
              bridge = SyncEngineBridge(clock: clock),
          clock: () => async.elapsed.inMilliseconds,
          fallbackLatch: EngineFallbackLatch(),
          playerFactory: _UriAwarePlayerFactory(behaviors, log),
        );

        controller.syncLayout(_intent(behaviors, active: false));
        async.flushMicrotasks();
        expect(behaviors['cam-auth']!.resolveCalls, 0);
        expect(behaviors['cam-vault']!.resolveCalls, 0);

        controller.setLifecycleActive(true);
        async.flushMicrotasks();
        async.elapse(const Duration(seconds: 1));

        expect(behaviors['cam-auth']!.resolveCalls, 1);
        expect(behaviors['cam-vault']!.resolveCalls, 1);
        expect(log.openedUris['cam-vault'], isNull);

        final authSession = controller.sessionFor('cam-auth')!;
        final vaultSession = controller.sessionFor('cam-vault')!;
        expect(authSession.status.value, CameraPlaybackStatus.error);
        expect(authSession.authenticationFailed, isTrue);
        expect(authSession.nextRetryDelay, isNull);
        expect(vaultSession.status.value, CameraPlaybackStatus.error);
        expect(vaultSession.authenticationFailed, isTrue);
        expect(vaultSession.nextRetryDelay, isNull);

        final serializedBridge = jsonEncode([
          for (final batch in bridge.batches)
            [for (final event in batch) event.toJson()],
        ]);
        final serializedDiag = jsonEncode(
          controller.diagnostics.value.toJson(),
        );
        final allOutputs = [
          serializedBridge,
          serializedDiag,
          authSession.error.value ?? '',
          vaultSession.error.value ?? '',
        ].join(' ');
        for (final secret in const [
          'segredo-sintetico-nao-vazar',
          'operador-privado',
          '192.0.2.',
          '/privado/',
          'Camera Privada',
          'cam-auth',
          'cam-vault',
        ]) {
          expect(allOutputs.contains(secret), isFalse, reason: secret);
        }

        async.elapse(const Duration(seconds: 30));
        expect(behaviors['cam-auth']!.resolveCalls, 1);
        expect(behaviors['cam-vault']!.resolveCalls, 1);

        behaviors['cam-vault']!.resolveFailure = null;
        vaultSession.start();
        async.flushMicrotasks();
        async.elapse(const Duration(seconds: 1));
        expect(vaultSession.status.value, CameraPlaybackStatus.playing);
        expect(vaultSession.firstFrameRendered.value, isTrue);
        expect(vaultSession.authenticationFailed, isFalse);

        controller.dispose();
        async.flushMicrotasks();
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('new revision invalidates in-flight credential resolution before player creation', () {
      fakeAsync((async) {
        final hold = Completer<ResolvedCameraOpen>();
        final behaviors = {
          'cam-1': _CameraBehavior('cam-1')..holdResolve = hold,
        };
        final log = _FleetLog();
        final controller = MonitorController(
          flags: const EngineFlags(engine: EngineMode.rust),
          bridgeFactory: ({required clock, required latch}) =>
              SyncEngineBridge(clock: clock),
          clock: () => async.elapsed.inMilliseconds,
          fallbackLatch: EngineFallbackLatch(),
          playerFactory: _UriAwarePlayerFactory(behaviors, log),
        );

        controller.syncLayout(
          _intent(behaviors, revisionOverrides: const {'cam-1': 1}),
        );
        async.flushMicrotasks();
        expect(behaviors['cam-1']!.resolveCalls, 1);
        expect(log.openedUris['cam-1'], isNull);

        behaviors['cam-1']!.holdResolve = null;
        behaviors['cam-1']!.password = 'nova-senha-sintetica';
        controller.syncLayout(
          _intent(behaviors, revisionOverrides: const {'cam-1': 2}),
        );
        async.flushMicrotasks();

        hold.complete(
          ResolvedCameraReady(
            camera: behaviors['cam-1']!.device(),
            password: 'senha-obsoleta',
            defaultPort: 554,
          ),
        );
        async.flushMicrotasks();
        async.elapse(const Duration(seconds: 1));

        expect(
          controller.sessionFor('cam-1')!.firstFrameRendered.value,
          isTrue,
        );
        expect(log.openedUris['cam-1'], hasLength(1));
        expect(
          log.openedUris['cam-1']!.single.userInfo,
          contains('nova-senha-sintetica'),
        );
        expect(
          log.openedUris['cam-1']!.single.userInfo.contains('senha-obsoleta'),
          isFalse,
        );

        controller.dispose();
        async.flushMicrotasks();
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('404 not found and unsupported codec timeout stay stable without retry loops', () {
      fakeAsync((async) {
        final behaviors = {
          'cam-404': _CameraBehavior('cam-404')..openError = '404 Not Found',
          'cam-codec': _CameraBehavior('cam-codec')
            ..autoFrame = false
            ..openError = 'unsupported codec h265',
        };
        final log = _FleetLog();
        final controller = MonitorController(
          flags: const EngineFlags(engine: EngineMode.rust),
          bridgeFactory: ({required clock, required latch}) =>
              SyncEngineBridge(clock: clock),
          clock: () => async.elapsed.inMilliseconds,
          fallbackLatch: EngineFallbackLatch(),
          playerFactory: _UriAwarePlayerFactory(behaviors, log),
          firstFrameTimeout: const Duration(seconds: 2),
        );

        controller.syncLayout(_intent(behaviors));
        async.flushMicrotasks();
        async.elapse(const Duration(seconds: 1));

        final notFound = controller.sessionFor('cam-404')!;
        final codec = controller.sessionFor('cam-codec')!;
        expect(notFound.status.value, CameraPlaybackStatus.error);
        expect(notFound.authenticationFailed, isFalse);
        expect(notFound.nextRetryDelay, isNull);
        expect(codec.firstFrameRendered.value, isFalse);

        async.elapse(const Duration(seconds: 3));
        expect(codec.status.value, CameraPlaybackStatus.error);
        expect(codec.nextRetryDelay, isNull);
        expect(log.openedUris['cam-404']!.length, 1);
        expect(log.openedUris['cam-codec']!.length, 1);
        expect(async.pendingTimers, isEmpty);

        controller.dispose();
        async.flushMicrotasks();
        expect(async.pendingTimers, isEmpty);
      });
    });
  });

  group('no premature ready and retired generation / op_id filtering (C2)', () {
    test('playing and non-renderable frame signal never announce ready prematurely', () {
      fakeAsync((async) {
        final behaviors = {
          'cam-1': _CameraBehavior('cam-1')
            ..autoFrame = false
            ..initialRect = Rect.zero,
        };
        final log = _FleetLog();
        final factory = _FleetPlayerFactory(behaviors, log)
          ..expectCamera('cam-1');
        final controller = MonitorController(
          flags: const EngineFlags(engine: EngineMode.rust),
          bridgeFactory: ({required clock, required latch}) =>
              SyncEngineBridge(clock: clock),
          clock: () => async.elapsed.inMilliseconds,
          fallbackLatch: EngineFallbackLatch(),
          playerFactory: factory,
        );

        controller.syncLayout(_intent(behaviors));
        async.flushMicrotasks();

        final session = controller.sessionFor('cam-1')!;
        final player = log.playersByCamera['cam-1']!.single;
        expect(session.status.value, CameraPlaybackStatus.playing);
        expect(session.firstFrameRendered.value, isFalse);

        player.emitFrameSignal(rect: Rect.zero, width: 1280, height: 720);
        async.flushMicrotasks();
        expect(session.firstFrameRendered.value, isFalse);

        player.updateRenderable(
          rect: const Rect.fromLTWH(0, 0, 1280, 720),
          width: 0,
          height: 720,
        );
        async.flushMicrotasks();
        expect(session.firstFrameRendered.value, isFalse);

        player.updateRenderable(
          rect: const Rect.fromLTWH(0, 0, 1280, 720),
          width: 1280,
          height: 720,
        );
        async.flushMicrotasks();
        expect(session.firstFrameRendered.value, isTrue);
        expect(session.status.value, CameraPlaybackStatus.playing);

        controller.dispose();
        async.flushMicrotasks();
        expect(async.pendingTimers, isEmpty);
      });
    });

    test(
      'late events and duplicate op_id from retired generation are ignored',
      () {
        fakeAsync((async) {
          final behaviors = {
            'cam-1': _CameraBehavior('cam-1')..autoFrame = false,
          };
          final log = _FleetLog();
          final factory = _FleetPlayerFactory(behaviors, log)
            ..expectCamera('cam-1')
            ..expectCamera('cam-1');
          late FakeEngineBridge bridge;
          final controller = MonitorController(
            flags: const EngineFlags(engine: EngineMode.rust),
            bridgeFactory: ({required clock, required latch}) =>
                bridge = FakeEngineBridge(latch: latch),
            clock: () => async.elapsed.inMilliseconds,
            fallbackLatch: EngineFallbackLatch(),
            playerFactory: factory,
          );

          controller.syncLayout(_intent(behaviors));
          async.flushMicrotasks();
          final layout = bridge.flush().whereType<ReplaceLayoutEvent>().single;

          final openGen1 = OpenEffect(
            EngineTarget(
              session: EngineId.of(1),
              generation: EngineId.of(1),
              op: EngineId.of(1),
            ),
            source: layout.slots.single.source,
            revision: layout.slots.single.revision,
            stream: EngineStreamKind.sub,
            options: const EngineOpenOptions(
              bufferBytes: 512 * 1024,
              liveTuning: false,
            ),
            deadlineMs: 8000,
          );
          bridge.emit(
            EngineStepOutput(seq: bridge.nextSeq(), effects: [openGen1]),
          );
          bridge.emit(
            EngineStepOutput(seq: bridge.nextSeq(), effects: [openGen1]),
          );
          async.flushMicrotasks();
          expect(log.playersByCamera['cam-1'], hasLength(1));
          final gen1Player = log.playersByCamera['cam-1']!.single;

          bridge.emit(
            EngineStepOutput(
              seq: bridge.nextSeq(),
              effects: [
                CloseEffect(
                  EngineTarget(
                    session: EngineId.of(1),
                    generation: EngineId.of(1),
                    op: EngineId.of(2),
                  ),
                ),
              ],
            ),
          );
          async.flushMicrotasks();
          expect(gen1Player.isDisposed, isTrue);

          behaviors['cam-1']!.autoFrame = true;
          bridge.emit(
            EngineStepOutput(
              seq: bridge.nextSeq(),
              effects: [
                OpenEffect(
                  EngineTarget(
                    session: EngineId.of(1),
                    generation: EngineId.of(2),
                    op: EngineId.of(3),
                  ),
                  source: layout.slots.single.source,
                  revision: layout.slots.single.revision,
                  stream: EngineStreamKind.sub,
                  options: const EngineOpenOptions(
                    bufferBytes: 512 * 1024,
                    liveTuning: false,
                  ),
                  deadlineMs: 16000,
                ),
                PublishStateEffect(
                  pendingOpens: 0,
                  sessions: [
                    EngineSessionView(
                      session: EngineId.of(1),
                      source: layout.slots.single.source,
                      generation: EngineId.of(2),
                      status: EngineSessionStatus.playing,
                      ready: true,
                      frameSignal: true,
                      stream: EngineStreamKind.sub,
                    ),
                  ],
                ),
              ],
            ),
          );
          async.flushMicrotasks();
          bridge.emit(
            EngineStepOutput(
              seq: bridge.nextSeq(),
              effects: [
                PublishStateEffect(
                  pendingOpens: 0,
                  sessions: [
                    EngineSessionView(
                      session: EngineId.of(1),
                      source: layout.slots.single.source,
                      generation: EngineId.of(2),
                      status: EngineSessionStatus.playing,
                      ready: true,
                      frameSignal: true,
                      stream: EngineStreamKind.sub,
                    ),
                  ],
                ),
              ],
            ),
          );
          async.flushMicrotasks();

          final session = controller.sessionFor('cam-1')!;
          expect(session.generation, 2);
          expect(session.firstFrameRendered.value, isTrue);
          bridge.flush();

          gen1Player.emitFrameSignal(
            rect: const Rect.fromLTWH(0, 0, 1280, 720),
            width: 1280,
            height: 720,
          );
          bridge.emit(
            EngineStepOutput(
              seq: bridge.nextSeq(),
              effects: [
                SetDecodeBudgetEffect(
                  EngineTarget(
                    session: EngineId.of(1),
                    generation: EngineId.of(1),
                    op: EngineId.of(4),
                  ),
                  EngineSkipFrame.nonRef,
                ),
                ProbeHealthEffect(
                  EngineTarget(
                    session: EngineId.of(1),
                    generation: EngineId.of(1),
                    op: EngineId.of(5),
                  ),
                ),
                PublishStateEffect(
                  pendingOpens: 0,
                  sessions: [
                    EngineSessionView(
                      session: EngineId.of(1),
                      source: layout.slots.single.source,
                      generation: EngineId.of(1),
                      status: EngineSessionStatus.error,
                      ready: false,
                      frameSignal: false,
                      stream: EngineStreamKind.sub,
                      failure: EngineFailureCause.authentication,
                    ),
                  ],
                ),
              ],
            ),
          );
          async.flushMicrotasks();

          expect(bridge.flush(), isEmpty);
          expect(session.generation, 2);
          expect(session.status.value, CameraPlaybackStatus.playing);
          expect(session.firstFrameRendered.value, isTrue);
          expect(session.error.value, isNull);
          expect(session.isBackground, isFalse);

          controller.dispose();
          async.flushMicrotasks();
          expect(async.pendingTimers, isEmpty);
        });
      },
    );
  });

  group('lifecycle pause/resume and clean shutdown', () {
    test('pause closes active players and resume reopens healthy cameras while keeping permanent errors', () {
      fakeAsync((async) {
        final behaviors = {
          'cam-ok': _CameraBehavior('cam-ok'),
          'cam-auth': _CameraBehavior('cam-auth')..openError = '401',
        };
        final log = _FleetLog();
        final controller = MonitorController(
          flags: const EngineFlags(engine: EngineMode.rust),
          bridgeFactory: ({required clock, required latch}) =>
              SyncEngineBridge(clock: clock),
          clock: () => async.elapsed.inMilliseconds,
          fallbackLatch: EngineFallbackLatch(),
          playerFactory: _UriAwarePlayerFactory(behaviors, log),
        );

        controller.syncLayout(_intent(behaviors));
        async.flushMicrotasks();
        async.elapse(const Duration(seconds: 1));
        expect(
          controller.sessionFor('cam-ok')!.firstFrameRendered.value,
          isTrue,
        );
        expect(
          controller.sessionFor('cam-auth')!.status.value,
          CameraPlaybackStatus.error,
        );
        expect(log.openedUris['cam-auth']!.length, 1);

        controller.setLifecycleActive(false);
        async.flushMicrotasks();
        expect(log.openCounts['cam-ok'], 0);
        expect(
          controller.sessionFor('cam-ok')!.status.value,
          CameraPlaybackStatus.paused,
        );
        expect(
          controller.sessionFor('cam-ok')!.firstFrameRendered.value,
          isFalse,
        );
        expect(async.pendingTimers, isEmpty);

        controller.setLifecycleActive(true);
        async.flushMicrotasks();
        async.elapse(const Duration(seconds: 1));
        expect(
          controller.sessionFor('cam-ok')!.firstFrameRendered.value,
          isTrue,
        );
        expect(log.openCounts['cam-ok'], 1);
        expect(log.openedUris['cam-auth']!.length, 1);
        expect(
          controller.sessionFor('cam-auth')!.status.value,
          CameraPlaybackStatus.error,
        );

        controller.dispose();
        async.flushMicrotasks();
        expect(log.openCounts['cam-ok'], 0);
        expect(async.pendingTimers, isEmpty);
      });
    });
  });

  group('MonitorPage widget integration across legacy, shadow and rust', () {
    Future<AppStore> makeStore(Map<String, _CameraBehavior> behaviors) async {
      final cameras = [for (final b in behaviors.values) b.device()];
      final repo = MemoryRepository()
        ..value = AppConfiguration(
          cameras: cameras,
          slotCameraIds: cameras.map((c) => c.id).toList(),
          layoutId: 'GRID_4',
          simpleMode: false,
          tutorialCompleted: true,
        );
      final creds = MemoryCredentials();
      for (final b in behaviors.values) {
        if (b.password case final secret?) {
          await creds.write(b.id, secret);
        }
      }
      final store = AppStore(repository: repo, credentials: creds);
      await store.load();
      return store;
    }

    testWidgets(
      'MonitorPage in rust mode runs one real Rust engine, supports focus and HD/SD and rolls back cleanly on bridge failure',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final behaviors = {
          for (var i = 0; i < 4; i++) 'cam-$i': _CameraBehavior('cam-$i'),
        };
        final store = await makeStore(behaviors);
        addTearDown(store.dispose);
        final log = _FleetLog();
        final diagHistory = <MonitorEngineDiagnostics>[];
        var bridgeCount = 0;
        late SyncEngineBridge bridge;
        final latch = EngineFallbackLatch();

        await tester.pumpWidget(
          AppScope(
            store: store,
            child: MaterialApp(
              home: MonitorPage(
                onExit: () {},
                onConfigure: () {},
                now: tester.binding.clock.now,
                engineFlags: const EngineFlags(engine: EngineMode.rust),
                fallbackLatch: latch,
                engineClock: () =>
                    tester.binding.clock.now().millisecondsSinceEpoch,
                bridgeFactory: ({required clock, required latch}) {
                  bridgeCount++;
                  return bridge = SyncEngineBridge(clock: clock);
                },
                playerFactory: _UriAwarePlayerFactory(behaviors, log),
                onDiagnostics: diagHistory.add,
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        await tester.pump();

        expect(bridgeCount, 1);
        expect(diagHistory.last.requestedMode, EngineMode.rust);
        expect(diagHistory.last.effectiveMode, EngineMode.rust);
        expect(find.byType(Video, skipOffstage: false), findsNWidgets(4));
        for (final id in behaviors.keys) {
          expect(log.maxOpenCounts[id], 1);
          expect(log.openedUris[id]!.single.path, '/privado/$id/sub');
        }

        await tester.tap(find.byKey(const ValueKey('monitor-camera-slot-0')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.byType(Video), findsOneWidget);
        for (final id in behaviors.keys) {
          expect(log.openedUris[id]!.length, 1);
        }

        await tester.tap(find.byKey(const ValueKey('monitor-stream-hd')));
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        await tester.pump();
        for (final id in behaviors.keys) {
          expect(log.openedUris[id]!.last.path, '/privado/$id/main');
          expect(log.maxOpenCounts[id], 1);
        }

        await tester.binding.handlePopRoute();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.byType(Video), findsNWidgets(4));
        expect(bridge.state, EngineBridgeState.ready);

        await tester.pumpWidget(const SizedBox());
        await tester.pump();
        for (final id in behaviors.keys) {
          expect(log.openCounts[id], 0);
        }
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'MonitorPage in rust mode rolls back automatically when bridge fails mid-session',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final behaviors = {
          'cam-0': _CameraBehavior('cam-0'),
          'cam-1': _CameraBehavior('cam-1'),
        };
        final store = await makeStore(behaviors);
        addTearDown(store.dispose);
        final log = _FleetLog();
        final diagHistory = <MonitorEngineDiagnostics>[];
        late FakeEngineBridge bridge;
        final latch = EngineFallbackLatch();

        await tester.pumpWidget(
          AppScope(
            store: store,
            child: MaterialApp(
              home: MonitorPage(
                onExit: () {},
                onConfigure: () {},
                now: tester.binding.clock.now,
                engineFlags: const EngineFlags(engine: EngineMode.rust),
                fallbackLatch: latch,
                engineClock: () =>
                    tester.binding.clock.now().millisecondsSinceEpoch,
                bridgeFactory: ({required clock, required latch}) =>
                    bridge = FakeEngineBridge(latch: latch),
                playerFactory: _UriAwarePlayerFactory(behaviors, log),
                onDiagnostics: diagHistory.add,
              ),
            ),
          ),
        );
        await tester.pump();
        final layout = bridge.flush().whereType<ReplaceLayoutEvent>().single;
        bridge.emit(
          EngineStepOutput(
            seq: bridge.nextSeq(),
            effects: [
              for (var i = 0; i < 2; i++)
                OpenEffect(
                  EngineTarget(
                    session: EngineId.of(i + 1),
                    generation: EngineId.of(1),
                    op: EngineId.of(i + 1),
                  ),
                  source: layout.slots[i].source,
                  revision: layout.slots[i].revision,
                  stream: EngineStreamKind.sub,
                  options: const EngineOpenOptions(
                    bufferBytes: 512 * 1024,
                    liveTuning: false,
                  ),
                  deadlineMs: 8000,
                ),
            ],
          ),
        );
        await tester.pump();
        expect(log.openCounts['cam-0'], 1);
        expect(log.openCounts['cam-1'], 1);

        bridge.fail(
          EngineFallbackReason.stepFailed,
          status: EngineStatus.internal,
        );
        await _settleUntil(
          tester,
          () => find.byType(Video, skipOffstage: false).evaluate().length == 2,
        );

        expect(diagHistory.last.requestedMode, EngineMode.rust);
        expect(diagHistory.last.effectiveMode, EngineMode.legacy);
        expect(
          diagHistory.last.fallbackReason,
          EngineFallbackReason.stepFailed,
        );
        expect(diagHistory.last.fellBack, isTrue);
        expect(find.byType(Video, skipOffstage: false), findsNWidgets(2));
        expect(log.maxOpenCounts['cam-0'], 1);
        expect(log.maxOpenCounts['cam-1'], 1);

        await tester.pumpWidget(const SizedBox());
        await tester.pump();
        expect(log.openCounts['cam-0'], 0);
        expect(log.openCounts['cam-1'], 0);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'MonitorPage in shadow mode connects real configureLayout and never duplicates players',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final behaviors = {
          'cam-0': _CameraBehavior('cam-0'),
          'cam-1': _CameraBehavior('cam-1'),
        };
        final store = await makeStore(behaviors);
        addTearDown(store.dispose);
        final log = _FleetLog();
        final bridges = <SyncEngineBridge>[];
        final diagHistory = <MonitorEngineDiagnostics>[];

        await tester.pumpWidget(
          AppScope(
            store: store,
            child: MaterialApp(
              home: MonitorPage(
                onExit: () {},
                onConfigure: () {},
                now: tester.binding.clock.now,
                engineFlags: const EngineFlags(engine: EngineMode.shadow),
                fallbackLatch: EngineFallbackLatch(),
                engineClock: () =>
                    tester.binding.clock.now().millisecondsSinceEpoch,
                bridgeFactory: ({required clock, required latch}) {
                  final b = SyncEngineBridge(clock: clock);
                  bridges.add(b);
                  return b;
                },
                playerFactory: _UriAwarePlayerFactory(behaviors, log),
                onDiagnostics: diagHistory.add,
              ),
            ),
          ),
        );
        await _settleUntil(
          tester,
          () =>
              log.maxOpenCounts['cam-0'] == 1 &&
              log.maxOpenCounts['cam-1'] == 1,
        );

        expect(diagHistory.last.requestedMode, EngineMode.shadow);
        expect(diagHistory.last.effectiveMode, EngineMode.shadow);
        expect(bridges, hasLength(1));
        expect(log.maxOpenCounts['cam-0'], 1);
        expect(log.maxOpenCounts['cam-1'], 1);

        await tester.tap(find.byKey(const ValueKey('monitor-camera-slot-0')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        final layouts = bridges.single.batches
            .expand((batch) => batch)
            .whereType<ReplaceLayoutEvent>()
            .toList();
        expect(layouts, isNotEmpty);
        expect(layouts.last.focus, isNotNull);

        await tester.pumpWidget(const SizedBox());
        await tester.pump();
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('MonitorPage in legacy mode never touches bridge factory', (
      tester,
    ) async {
      final behaviors = {'cam-0': _CameraBehavior('cam-0')};
      final store = await makeStore(behaviors);
      addTearDown(store.dispose);
      final log = _FleetLog();
      var bridgeCalls = 0;
      final diagHistory = <MonitorEngineDiagnostics>[];

      await tester.pumpWidget(
        AppScope(
          store: store,
          child: MaterialApp(
            home: MonitorPage(
              onExit: () {},
              onConfigure: () {},
              now: tester.binding.clock.now,
              engineFlags: const EngineFlags(engine: EngineMode.legacy),
              bridgeFactory: ({required clock, required latch}) {
                bridgeCalls++;
                return SyncEngineBridge(clock: clock);
              },
              playerFactory: _UriAwarePlayerFactory(behaviors, log),
              onDiagnostics: diagHistory.add,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(bridgeCalls, 0);
      expect(diagHistory.single.requestedMode, EngineMode.legacy);
      expect(diagHistory.single.effectiveMode, EngineMode.legacy);
      expect(log.maxOpenCounts['cam-0'], 1);

      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(log.openCounts['cam-0'], 0);
      expect(tester.takeException(), isNull);
    });

    test('standalone RtspSession for previews and probes stays legacy without second owner', () async {
      expect(EngineFlags.current.engine, EngineMode.rust);
      final behaviors = {'preview-1': _CameraBehavior('preview-1')};
      final log = _FleetLog();
      final session = RtspSession(
        camera: behaviors['preview-1']!.device(),
        password: null,
        defaultPort: 554,
        bufferMs: 250,
        useMainStream: true,
        retryEnabled: false,
        playerFactory: _UriAwarePlayerFactory(behaviors, log),
      );
      final metrics = SessionMetrics(
        enabled: false,
        addTimings: (_) {},
        removeTimings: (_) {},
      );
      session.attachMetrics(metrics.track());
      await session.start();
      expect(session.firstFrameRendered.value, isTrue);
      expect(log.maxOpenCounts['preview-1'], 1);
      expect(log.openCounts['preview-1'], 1);
      await session.disposeSession();
      metrics.dispose();
      expect(log.openCounts['preview-1'], 0);
    });
  });

  group('I2 review findings regression tests', () {
    test('rapid leave and return coalescing ReplaceLayout reattaches live attempt without duplicate players or blank screen', () {
      fakeAsync((async) {
        final behaviors = {
          'cam-1': _CameraBehavior('cam-1'),
          'cam-2': _CameraBehavior('cam-2'),
        };
        final log = _FleetLog();
        final controller = MonitorController(
          flags: const EngineFlags(engine: EngineMode.rust),
          bridgeFactory: ({required clock, required latch}) =>
              SyncEngineBridge(clock: clock),
          clock: () => async.elapsed.inMilliseconds,
          fallbackLatch: EngineFallbackLatch(),
          playerFactory: _UriAwarePlayerFactory(behaviors, log),
        );

        controller.syncLayout(_intent(behaviors, slotIds: const ['cam-1']));
        async.flushMicrotasks();
        final initialSession = controller.sessionFor('cam-1')!;
        final initialVideo = initialSession.videoController;
        expect(initialSession.firstFrameRendered.value, isTrue);
        expect(initialVideo, isNotNull);
        expect(log.openCounts['cam-1'], 1);

        controller.syncLayout(_intent(behaviors, slotIds: const ['cam-2']));
        controller.syncLayout(_intent(behaviors, slotIds: const ['cam-1']));
        async.flushMicrotasks();
        async.elapse(const Duration(seconds: 10));

        final restored = controller.sessionFor('cam-1')!;
        expect(log.openCounts['cam-1'], 1);
        expect(log.maxOpenCounts['cam-1'], 1);
        expect(restored.videoController, same(initialVideo));
        expect(restored.firstFrameRendered.value, isTrue);
        expect(restored.status.value, CameraPlaybackStatus.playing);

        controller.dispose();
        async.flushMicrotasks();
        expect(log.openCounts['cam-1'], 0);
      });
    });

    test('rapid leave and return coalescing ReplaceLayout preserves Phase::Failed error state', () {
      fakeAsync((async) {
        final behaviors = {
          'cam-1': _CameraBehavior('cam-1')..openError = '401 Unauthorized',
          'cam-2': _CameraBehavior('cam-2'),
        };
        final log = _FleetLog();
        final controller = MonitorController(
          flags: const EngineFlags(engine: EngineMode.rust),
          bridgeFactory: ({required clock, required latch}) =>
              SyncEngineBridge(clock: clock),
          clock: () => async.elapsed.inMilliseconds,
          fallbackLatch: EngineFallbackLatch(),
          playerFactory: _UriAwarePlayerFactory(behaviors, log),
        );

        controller.syncLayout(_intent(behaviors, slotIds: const ['cam-1']));
        async.flushMicrotasks();
        expect(
          controller.sessionFor('cam-1')!.status.value,
          CameraPlaybackStatus.error,
        );
        expect(controller.sessionFor('cam-1')!.authenticationFailed, isTrue);

        controller.syncLayout(_intent(behaviors, slotIds: const ['cam-2']));
        controller.syncLayout(_intent(behaviors, slotIds: const ['cam-1']));
        async.flushMicrotasks();
        async.elapse(const Duration(seconds: 5));

        final restored = controller.sessionFor('cam-1')!;
        expect(restored.status.value, CameraPlaybackStatus.error);
        expect(restored.authenticationFailed, isTrue);
        expect(restored.error.value, isNotNull);
        expect(log.openedUris['cam-1'], hasLength(1));

        controller.dispose();
        async.flushMicrotasks();
      });
    });

    test('rapid leave and return over real IsolateEngineBridge keeps live camera attached without duplicate players', () async {
      final behaviors = {
        'cam-1': _CameraBehavior('cam-1'),
        'cam-2': _CameraBehavior('cam-2'),
      };
      final log = _FleetLog();
      final controller = MonitorController(
        flags: const EngineFlags(engine: EngineMode.rust),
        bridgeFactory: ({required clock, required latch}) =>
            IsolateEngineBridge(
              nativeFactory: loadParityNative,
              clock: clock,
              latch: latch,
            ),
        fallbackLatch: EngineFallbackLatch(),
        playerFactory: _UriAwarePlayerFactory(behaviors, log),
      );

      await controller.syncLayout(_intent(behaviors, slotIds: const ['cam-1']));
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (!(controller.sessionFor('cam-1')?.firstFrameRendered.value ??
          false)) {
        if (DateTime.now().isAfter(deadline)) {
          fail('cam-1 did not become ready on IsolateEngineBridge');
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      unawaited(
        controller.syncLayout(_intent(behaviors, slotIds: const ['cam-2'])),
      );
      unawaited(
        controller.syncLayout(_intent(behaviors, slotIds: const ['cam-1'])),
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));

      final restored = controller.sessionFor('cam-1')!;
      expect(log.openCounts['cam-1'], 1);
      expect(log.maxOpenCounts['cam-1'], 1);
      expect(restored.videoController, isNotNull);
      expect(restored.firstFrameRendered.value, isTrue);
      expect(restored.status.value, CameraPlaybackStatus.playing);

      await controller.dispose();
      expect(log.openCounts['cam-1'], 0);
    });

    testWidgets(
      'MonitorPage in rust mode bumps revision and recovers from 401 when only camera password changes in AppStore',
      (tester) async {
        final behavior = _CameraBehavior('cam-1')
          ..openErrorForUri = (uri) =>
              uri.userInfo.contains('wrong') ? '401 Unauthorized' : null;
        final repo = MemoryRepository()
          ..value = AppConfiguration(
            cameras: [behavior.device()],
            slotCameraIds: const ['cam-1'],
            layoutId: 'SINGLE',
            simpleMode: false,
            tutorialCompleted: true,
          );
        final creds = MemoryCredentials()..values['cam-1'] = 'wrong';
        final store = AppStore(repository: repo, credentials: creds);
        await store.load();
        addTearDown(store.dispose);
        final log = _FleetLog();

        await tester.pumpWidget(
          AppScope(
            store: store,
            child: MaterialApp(
              home: MonitorPage(
                onExit: () {},
                onConfigure: () {},
                now: tester.binding.clock.now,
                engineFlags: const EngineFlags(engine: EngineMode.rust),
                fallbackLatch: EngineFallbackLatch(),
                engineClock: () =>
                    tester.binding.clock.now().millisecondsSinceEpoch,
                bridgeFactory: ({required clock, required latch}) =>
                    SyncEngineBridge(clock: clock),
                playerFactory: _UriAwarePlayerFactory({'cam-1': behavior}, log),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(log.openedUris['cam-1'], hasLength(1));
        expect(find.text('Câmera indisponível'), findsOneWidget);

        final saved = await tester.runAsync(
          () => store.saveCamera(
            id: 'cam-1',
            name: behavior.device().name,
            host: behavior.device().host,
            port: '554',
            username: behavior.device().username,
            password: 'correct-password',
            mainPath: behavior.device().mainPath,
            subPath: behavior.device().subPath,
          ),
        );
        expect(saved, isTrue);
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        await tester.pump();

        expect(log.openedUris['cam-1'], hasLength(2));
        expect(
          log.openedUris['cam-1']!.last.userInfo,
          contains('correct-password'),
        );
        expect(log.maxOpenCounts['cam-1'], 1);
        expect(find.text('Câmera indisponível'), findsNothing);
        expect(find.byType(Video), findsOneWidget);

        await tester.pumpWidget(const SizedBox());
        await tester.pump();
        expect(log.openCounts['cam-1'], 0);
      },
    );

    testWidgets(
      'MonitorPage in rust mode bumps revision and recovers from 401 when only global password changes in AppStore',
      (tester) async {
        final behavior = _CameraBehavior('cam-g', useGlobalCredentials: true)
          ..openErrorForUri = (uri) =>
              uri.userInfo.contains('bad-global') ? '401 Unauthorized' : null;
        final repo = MemoryRepository()
          ..value = AppConfiguration(
            defaultUser: 'global-user',
            cameras: [behavior.device()],
            slotCameraIds: const ['cam-g'],
            layoutId: 'SINGLE',
            simpleMode: false,
            tutorialCompleted: true,
          );
        final creds = MemoryCredentials()
          ..values['__network_discovery__'] = 'bad-global';
        final store = AppStore(repository: repo, credentials: creds);
        await store.load();
        addTearDown(store.dispose);
        final log = _FleetLog();

        await tester.pumpWidget(
          AppScope(
            store: store,
            child: MaterialApp(
              home: MonitorPage(
                onExit: () {},
                onConfigure: () {},
                now: tester.binding.clock.now,
                engineFlags: const EngineFlags(engine: EngineMode.rust),
                fallbackLatch: EngineFallbackLatch(),
                engineClock: () =>
                    tester.binding.clock.now().millisecondsSinceEpoch,
                bridgeFactory: ({required clock, required latch}) =>
                    SyncEngineBridge(clock: clock),
                playerFactory: _UriAwarePlayerFactory({'cam-g': behavior}, log),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(log.openedUris['cam-g'], hasLength(1));
        expect(find.text('Câmera indisponível'), findsOneWidget);

        final saved = await tester.runAsync(
          () => store.saveGlobalConnection(
            username: store.config.defaultUser,
            password: 'good-global',
            port: '${store.config.defaultPort}',
            mainPath: store.config.defaultPath,
            subPath: store.config.defaultSubPath,
          ),
        );
        expect(saved, isTrue);
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        await tester.pump();

        expect(log.openedUris['cam-g'], hasLength(2));
        expect(log.openedUris['cam-g']!.last.userInfo, contains('good-global'));
        expect(find.text('Câmera indisponível'), findsNothing);
        expect(find.byType(Video), findsOneWidget);

        await tester.pumpWidget(const SizedBox());
        await tester.pump();
        expect(log.openCounts['cam-g'], 0);
      },
    );

    test('switching HD/SD recovers camera from Phase::Failed on sub stream and reports effective useMainStream', () {
      fakeAsync((async) {
        final behaviors = {
          'cam-1': _CameraBehavior('cam-1')
            ..openErrorForUri = (uri) =>
                uri.path.endsWith('/sub') ? '404 Not Found' : null,
          'cam-main-only': _CameraBehavior('cam-main-only', hasSub: false)
            ..openError = '404 Not Found',
        };
        final log = _FleetLog();
        final controller = MonitorController(
          flags: const EngineFlags(engine: EngineMode.rust),
          bridgeFactory: ({required clock, required latch}) =>
              SyncEngineBridge(clock: clock),
          clock: () => async.elapsed.inMilliseconds,
          fallbackLatch: EngineFallbackLatch(),
          playerFactory: _UriAwarePlayerFactory(behaviors, log),
        );

        controller.syncLayout(
          _intent(behaviors, slotIds: const ['cam-1', 'cam-main-only']),
        );
        async.flushMicrotasks();
        async.elapse(const Duration(milliseconds: 300));
        expect(
          controller.sessionFor('cam-1')!.status.value,
          CameraPlaybackStatus.error,
        );
        expect(controller.sessionFor('cam-1')!.useMainStream, isFalse);
        expect(log.openedUris['cam-1']!.single.path, '/privado/cam-1/sub');
        expect(
          controller.sessionFor('cam-main-only')!.status.value,
          CameraPlaybackStatus.error,
        );
        expect(controller.sessionFor('cam-main-only')!.useMainStream, isTrue);

        controller.syncLayout(
          _intent(
            behaviors,
            slotIds: const ['cam-1', 'cam-main-only'],
            manualMainStream: true,
          ),
        );
        async.flushMicrotasks();
        async.elapse(const Duration(seconds: 2));

        final recovered = controller.sessionFor('cam-1')!;
        expect(log.openedUris['cam-1'], hasLength(2));
        expect(log.openedUris['cam-1']!.last.path, '/privado/cam-1/main');
        expect(log.maxOpenCounts['cam-1'], 1);
        expect(recovered.status.value, CameraPlaybackStatus.playing);
        expect(recovered.firstFrameRendered.value, isTrue);
        expect(recovered.error.value, isNull);
        expect(recovered.useMainStream, isTrue);

        controller.syncLayout(
          _intent(
            behaviors,
            slotIds: const ['cam-1', 'cam-main-only'],
            manualMainStream: false,
          ),
        );
        async.flushMicrotasks();
        async.elapse(const Duration(milliseconds: 500));
        expect(log.openedUris['cam-main-only'], hasLength(1));
        expect(
          controller.sessionFor('cam-main-only')!.status.value,
          CameraPlaybackStatus.error,
        );
        expect(controller.sessionFor('cam-main-only')!.useMainStream, isTrue);

        controller.dispose();
        async.flushMicrotasks();
      });
    });

    testWidgets(
      'MonitorPage with two slots for the same camera preserves larger slot dimensions and adapts when larger slot is removed',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.reset);

        final behavior = _CameraBehavior('cam-dup');
        final repo = MemoryRepository()
          ..value = AppConfiguration(
            cameras: [behavior.device()],
            layoutId: 'FREEFORM',
            slotCameraIds: const ['cam-dup', 'cam-dup'],
            freeformSlots: const [
              FreeformSlot(
                cameraId: 'cam-dup',
                x: 0,
                y: 0,
                width: 0.75,
                height: 0.675,
              ),
              FreeformSlot(
                cameraId: 'cam-dup',
                x: 0,
                y: 0.7,
                width: 0.25,
                height: 0.225,
              ),
            ],
            simpleMode: false,
            tutorialCompleted: true,
          );
        final store = AppStore(
          repository: repo,
          credentials: MemoryCredentials(),
        );
        await store.load();
        addTearDown(store.dispose);
        final log = _FleetLog();

        await tester.pumpWidget(
          AppScope(
            store: store,
            child: MaterialApp(
              home: MonitorPage(
                onExit: () {},
                onConfigure: () {},
                now: tester.binding.clock.now,
                engineFlags: const EngineFlags(
                  engine: EngineMode.rust,
                  texture: TextureMode.cell,
                ),
                fallbackLatch: EngineFallbackLatch(),
                engineClock: () =>
                    tester.binding.clock.now().millisecondsSinceEpoch,
                bridgeFactory: ({required clock, required latch}) =>
                    SyncEngineBridge(clock: clock),
                playerFactory: _UriAwarePlayerFactory({
                  'cam-dup': behavior,
                }, log),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pump();

        expect(log.maxOpenCounts['cam-dup'], 1);
        expect(find.byType(Video), findsNWidgets(2));
        final sizes = log.sizesByCamera['cam-dup']!;
        expect(sizes, isNotEmpty);
        final initialWidth = int.parse(sizes.last.split('x').first);
        expect(initialWidth, greaterThanOrEqualTo(900));

        await tester.runAsync(() => store.removeFreeformSlot(0));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pump();

        final shrunkWidth = int.parse(
          log.sizesByCamera['cam-dup']!.last.split('x').first,
        );
        expect(shrunkWidth, lessThanOrEqualTo(340));

        await tester.pumpWidget(const SizedBox());
        await tester.pump();
        expect(log.openCounts['cam-dup'], 0);
      },
    );

    test('duplicate slots via resizeSlot keep larger dimension and ignore hidden larger slot in Rust', () {
      fakeAsync((async) {
        final behaviors = {'cam-dup': _CameraBehavior('cam-dup')};
        final log = _FleetLog();
        final controller = MonitorController(
          flags: const EngineFlags(engine: EngineMode.rust),
          bridgeFactory: ({required clock, required latch}) =>
              SyncEngineBridge(clock: clock),
          clock: () => async.elapsed.inMilliseconds,
          fallbackLatch: EngineFallbackLatch(),
          playerFactory: _UriAwarePlayerFactory(behaviors, log),
          sizedTextures: true,
        );

        controller.syncLayout(
          _intent(behaviors, slotIds: const ['cam-dup', 'cam-dup']),
        );
        async.flushMicrotasks();
        expect(
          controller.sessionFor('cam-dup')!.firstFrameRendered.value,
          isTrue,
        );

        controller.resizeSlot(0, const Size(960, 540));
        async.flushMicrotasks();
        controller.resizeSlot(1, const Size(320, 180));
        async.flushMicrotasks();
        expect(log.sizesByCamera['cam-dup']!.last, '960x540');

        controller.syncLayout(
          _intent(
            behaviors,
            slotIds: const ['cam-dup', 'cam-dup'],
            hiddenSlots: const {0},
          ),
        );
        async.flushMicrotasks();
        expect(log.sizesByCamera['cam-dup']!.last, '320x180');

        controller.dispose();
        async.flushMicrotasks();
      });
    });

    testWidgets(
      'MonitorPage uses legacy mode for custom sessionFactory when engineFlags is omitted even with Rust bridge available',
      (tester) async {
        expect(EngineFlags.current.engine, EngineMode.rust);
        expect(const EngineFlags().engine, EngineMode.rust);

        final behavior = _CameraBehavior('cam-1');
        final repo = MemoryRepository()
          ..value = AppConfiguration(
            cameras: [behavior.device()],
            slotCameraIds: const ['cam-1'],
            layoutId: 'SINGLE',
            simpleMode: false,
            tutorialCompleted: true,
          );
        final store = AppStore(
          repository: repo,
          credentials: MemoryCredentials(),
        );
        await store.load();
        addTearDown(store.dispose);
        final log = _FleetLog();
        final customCreated = <_CustomInjectedSession>[];
        final diagHistory = <MonitorEngineDiagnostics>[];
        var bridgeCalls = 0;

        await tester.pumpWidget(
          AppScope(
            store: store,
            child: MaterialApp(
              home: MonitorPage(
                onExit: () {},
                onConfigure: () {},
                now: tester.binding.clock.now,
                fallbackLatch: EngineFallbackLatch(),
                engineClock: () =>
                    tester.binding.clock.now().millisecondsSinceEpoch,
                bridgeFactory: ({required clock, required latch}) {
                  bridgeCalls++;
                  return SyncEngineBridge(clock: clock);
                },
                playerFactory: _UriAwarePlayerFactory({'cam-1': behavior}, log),
                onDiagnostics: diagHistory.add,
                sessionFactory:
                    ({
                      required camera,
                      required password,
                      required defaultPort,
                      required bufferMs,
                      required useMainStream,
                      required connectionCoordinator,
                      required connectionPriority,
                    }) {
                      final session = _CustomInjectedSession(
                        camera: camera,
                        password: password,
                        defaultPort: defaultPort,
                        bufferMs: bufferMs,
                        useMainStream: useMainStream,
                      );
                      customCreated.add(session);
                      return session;
                    },
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));

        expect(bridgeCalls, 0);
        expect(diagHistory.single.effectiveMode, EngineMode.legacy);
        expect(customCreated, hasLength(1));
        expect(customCreated.single.starts, 1);
        expect(log.openedUris['cam-1'], isNull);

        await tester.pumpWidget(const SizedBox());
        await tester.pump();
      },
    );

    test('manual retry recovers after rollback resolveOpen failure and dispose awaits camera drains', () {
      fakeAsync((async) {
        final closeGate = Completer<void>();
        final behaviors = {
          'cam-1': _CameraBehavior('cam-1')..closeGate = closeGate,
          'cam-2': _CameraBehavior('cam-2'),
        };
        final log = _FleetLog();
        late FakeEngineBridge bridge;
        final controller = MonitorController(
          flags: const EngineFlags(engine: EngineMode.rust),
          bridgeFactory: ({required clock, required latch}) =>
              bridge = FakeEngineBridge(latch: latch),
          clock: () => async.elapsed.inMilliseconds,
          fallbackLatch: EngineFallbackLatch(),
          playerFactory: _UriAwarePlayerFactory(behaviors, log),
          legacyConnectionSpacing: Duration.zero,
        );

        controller.syncLayout(
          _intent(behaviors, slotIds: const ['cam-1', 'cam-2']),
        );
        async.flushMicrotasks();
        final layout = bridge.flush().whereType<ReplaceLayoutEvent>().single;
        bridge.emit(
          EngineStepOutput(
            seq: bridge.nextSeq(),
            effects: [
              OpenEffect(
                EngineTarget(
                  session: EngineId.of(1),
                  generation: EngineId.of(1),
                  op: EngineId.of(1),
                ),
                source: layout.slots[0].source,
                revision: layout.slots[0].revision,
                stream: EngineStreamKind.sub,
                options: const EngineOpenOptions(
                  bufferBytes: 512 * 1024,
                  liveTuning: false,
                ),
                deadlineMs: 8000,
              ),
            ],
          ),
        );
        async.flushMicrotasks();

        behaviors['cam-2']!.resolveFailure = EngineEffectOutcome.missingSecret;
        bridge.fail(EngineFallbackReason.stepFailed);
        async.flushMicrotasks();

        final cam2 = controller.sessionFor('cam-2')!;
        expect(cam2.status.value, CameraPlaybackStatus.error);
        expect(log.openedUris['cam-2'], isNull);

        behaviors['cam-2']!.resolveFailure = null;
        unawaited(cam2.start());
        async.flushMicrotasks();
        expect(log.openedUris['cam-2'], hasLength(1));
        expect(cam2.status.value, CameraPlaybackStatus.playing);
        expect(cam2.firstFrameRendered.value, isTrue);

        var disposeCompleted = false;
        unawaited(controller.dispose().then((_) => disposeCompleted = true));
        async.flushMicrotasks();
        expect(disposeCompleted, isFalse);
        expect(log.openCounts['cam-1'], 1);

        behaviors['cam-1']!.closeGate = null;
        closeGate.complete();
        async.flushMicrotasks();
        expect(log.openCounts['cam-1'], 0);
        expect(disposeCompleted, isTrue);
      });
    });

    test('waitForFirstFrame cleans up rect listener and stream subscriptions when Rust closes unrenderable player', () {
      fakeAsync((async) {
        final behaviors = {
          'cam-1': _CameraBehavior('cam-1')
            ..autoFrame = true
            ..initialRect = Rect.zero,
        };
        final log = _FleetLog();
        final controller = MonitorController(
          flags: const EngineFlags(engine: EngineMode.rust),
          bridgeFactory: ({required clock, required latch}) =>
              SyncEngineBridge(clock: clock),
          clock: () => async.elapsed.inMilliseconds,
          fallbackLatch: EngineFallbackLatch(),
          playerFactory: _UriAwarePlayerFactory(behaviors, log),
          firstFrameTimeout: const Duration(seconds: 2),
        );

        controller.syncLayout(_intent(behaviors, slotIds: const ['cam-1']));
        async.flushMicrotasks();
        final firstPlayer = log.deferredPlayers.single;
        final firstRect = firstPlayer.controller!.rect;
        expect(firstRect.listenerCount, 1);

        async.elapse(const Duration(seconds: 3));
        expect(firstPlayer.isDisposed, isTrue);
        expect(firstRect.listenerCount, 0);
        expect(firstPlayer.stream.widthCancelled, isTrue);
        expect(firstPlayer.stream.heightCancelled, isTrue);

        controller.dispose();
        async.flushMicrotasks();
      });
    });

    test('waitForFirstFrame completes cleanly when adapter closes before first frame signal', () {
      fakeAsync((async) {
        final behaviors = {
          'cam-1': _CameraBehavior('cam-1')..autoFrame = false,
        };
        final log = _FleetLog();
        final controller = MonitorController(
          flags: const EngineFlags(engine: EngineMode.rust),
          bridgeFactory: ({required clock, required latch}) =>
              SyncEngineBridge(clock: clock),
          clock: () => async.elapsed.inMilliseconds,
          fallbackLatch: EngineFallbackLatch(),
          playerFactory: _UriAwarePlayerFactory(behaviors, log),
          firstFrameTimeout: const Duration(seconds: 2),
        );

        controller.syncLayout(_intent(behaviors, slotIds: const ['cam-1']));
        async.flushMicrotasks();
        final firstPlayer = log.deferredPlayers.single;
        expect(firstPlayer.firstFrame.isCompleted, isFalse);

        async.elapse(const Duration(seconds: 3));
        expect(firstPlayer.isDisposed, isTrue);
        expect(firstPlayer.controller!.rect.listenerCount, 0);

        controller.dispose();
        async.flushMicrotasks();
      });
    });
  });
}

Future<void> _settleUntil(
  WidgetTester tester,
  bool Function() predicate,
) async {
  for (var attempt = 0; attempt < 25; attempt++) {
    await tester.pump();
    if (predicate()) return;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 40)),
    );
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump();
    if (predicate()) return;
  }
}
