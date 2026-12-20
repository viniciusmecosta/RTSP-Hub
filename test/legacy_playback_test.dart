import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:rtsp_hub/app/data/app_configuration.dart';
import 'package:rtsp_hub/app/state/app_store.dart';
import 'package:rtsp_hub/features/camera_catalog/domain/camera_device.dart';
import 'package:rtsp_hub/features/monitor/application/diagnostics/session_metrics.dart';
import 'package:rtsp_hub/features/monitor/application/engine/engine_flags.dart';
import 'package:rtsp_hub/features/monitor/application/engine/legacy_player_factory.dart';
import 'package:rtsp_hub/features/monitor/application/rtsp_connection_coordinator.dart';
import 'package:rtsp_hub/features/monitor/application/rtsp_session.dart';
import 'package:rtsp_hub/features/monitor/presentation/monitor_page.dart';
import 'package:rtsp_hub/features/monitor/presentation/widgets/monitor_camera_tile.dart';

import 'global_connection_backup_test.dart'
    show MemoryCredentials, MemoryRepository;

final _sizedTextures = EngineFlags.current.sizesTextures;

class _NonNativeBackend extends Fake implements PlatformPlayer {}

class _Backend extends Fake implements NativePlayer {
  _Backend(this.effects);
  final tuningStarted = Completer<void>();
  Completer<void>? holdTuning;
  final List<String> effects;
  @override
  PlayerConfiguration get configuration =>
      const PlayerConfiguration(libass: true);
  int decodeDrops = 2;
  int renderDrops = 3;

  @override
  Future<String> getProperty(
    String property, {
    bool waitForInitialization = true,
  }) async {
    effects.add('probe $property');
    return switch (property) {
      'hwdec-current' => 'test',
      'decoder-frame-drop-count' => '$decodeDrops',
      'frame-drop-count' => '$renderDrops',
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
      effects.add('budget $value');
      return;
    }
    final gate = holdTuning;
    if (gate == null) return;
    effects.add('set $property');
    if (!tuningStarted.isCompleted) {
      tuningStarted.complete();
      await gate.future;
    }
  }
}

class _Streams extends Fake implements PlayerStream {
  final playingEvents = StreamController<bool>(
    sync: true,
    onCancel: () async {},
  );
  final errors = StreamController<String>(sync: true, onCancel: () async {});
  final positions = StreamController<Duration>(
    sync: true,
    onCancel: () async {},
  );
  final videoParamsEvents = StreamController<VideoParams>(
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
  Stream<int?> get width => const Stream.empty();
  @override
  Stream<int?> get height => const Stream.empty();
  @override
  Stream<VideoParams> get videoParams => videoParamsEvents.stream;
}

class _Player extends Fake implements Player {
  _Player(this.effects, this.coordinator);
  final List<String> effects;
  final RtspConnectionCoordinator coordinator;
  late final backend = _Backend(effects);
  @override
  late PlatformPlayer? platform = backend;
  @override
  final _Streams stream = _Streams();
  @override
  PlayerState state = const PlayerState(width: 1280, height: 720);

  void changeDimensions(int width, int height) {
    state = state.copyWith(width: width, height: height);
    stream.videoParamsEvents.add(VideoParams(dw: width, dh: height));
  }

  @override
  Future<void> open(Playable playable, {bool play = true}) async {
    effects.add('open $play leases=${coordinator.activeConnections}');
    stream.playingEvents.add(true);
  }

  @override
  Future<void> setAudioTrack(AudioTrack track) async {
    effects.add('audio ${track.id}');
  }

  @override
  Future<Uint8List?> screenshot({
    String? format = 'image/jpeg',
    bool includeLibassSubtitles = false,
  }) async {
    effects.add('screenshot');
    return Uint8List(0);
  }

  @override
  Future<void> stop() async => effects.add('stop');

  Completer<void>? holdDispose;

  @override
  Future<void> dispose() async {
    effects.add('dispose');
    await holdDispose?.future;
    unawaited(stream.playingEvents.close());
    unawaited(stream.errors.close());
    unawaited(stream.positions.close());
    unawaited(stream.videoParamsEvents.close());
  }
}

class _Controller extends Fake implements VideoController {
  _Controller(this.effects, this.player);
  @override
  final Player player;
  @override
  final notifier = ValueNotifier<PlatformVideoController?>(null);
  final List<String> effects;
  @override
  final rect = ValueNotifier<Rect?>(const Rect.fromLTWH(0, 0, 1280, 720));
  final waiting = Completer<void>();
  final signal = Completer<void>();
  Future<void>? resizeResult;

  @override
  Future<void> get waitUntilFirstFrameRendered {
    waiting.complete();
    return signal.future;
  }

  @override
  Future<void> setSize({int? width, int? height}) async {
    effects.add('size ${width}x$height');
    await resizeResult;
  }
}

class _Factory extends LegacyPlayerFactory {
  final effects = <String>[];
  Iterable<String> get sizeEffects =>
      effects.where((e) => e.startsWith('size '));
  _Factory([RtspConnectionCoordinator? coordinator])
    : coordinator =
          coordinator ?? RtspConnectionCoordinator(spacing: Duration.zero);
  final RtspConnectionCoordinator coordinator;
  late final controller = _Controller(effects, player);
  late final player = _Player(effects, coordinator);

  @override
  Player createPlayer(PlayerConfiguration configuration) {
    effects.add('create leases=${coordinator.activeConnections}');
    return player;
  }

  @override
  VideoController createController(
    Player player,
    VideoControllerConfiguration configuration,
  ) {
    effects.add('surface');
    return controller;
  }

  RtspSession session() {
    addTearDown(coordinator.dispose);
    return RtspSession(
      camera: CameraDevice(
        id: '1',
        name: '1',
        host: 'example.invalid',
        mainPath: '/main',
      ),
      password: null,
      defaultPort: 554,
      bufferMs: 300,
      useMainStream: true,
      connectionCoordinator: coordinator,
      playerFactory: this,
    );
  }
}

class _TileSession extends RtspSession {
  _TileSession(this.videoController)
    : super(
        camera: const CameraDevice(
          id: 'tile',
          name: 'Teste',
          host: 'example.invalid',
          mainPath: '/main',
        ),
        password: null,
        defaultPort: 554,
        bufferMs: 300,
        useMainStream: true,
      );

  @override
  VideoController? videoController;
  @override
  int generation = 0;
  final boxes = <Size>[];

  @override
  void updateRenderBox(Size physicalSize) => boxes.add(physicalSize);
}

void main() {
  test('probe cancelled during prepare returns while the dispose is stuck', () {
    fakeAsync((time) {
      final factory = _Factory();
      final tuningGate = Completer<void>();
      final disposeGate = Completer<void>();
      factory.player.backend.holdTuning = tuningGate;
      factory.player.holdDispose = disposeGate;
      final session = factory.session();

      var startDone = false;
      var probeFlowDone = false;
      unawaited(() async {
        await session.start();
        startDone = true;
        await session.disposeProbe();
        probeFlowDone = true;
      }());

      time.flushMicrotasks();
      expect(factory.player.backend.tuningStarted.isCompleted, isTrue);

      unawaited(session.disposeSession());
      time.flushMicrotasks();

      tuningGate.complete();
      time.elapse(const Duration(minutes: 2));

      final finishedBeforeDispose = startDone && probeFlowDone;
      disposeGate.complete();
      time.flushMicrotasks();

      expect(
        finishedBeforeDispose,
        isTrue,
        reason: 'cancelling probe during prepare must not hang awaiting stuck dispose past 3.6s',
      );
    });
  });

  test('probe disposal stops waiting while the player dispose is stuck', () {
    fakeAsync((time) {
      final factory = _Factory();
      final hold = Completer<void>();
      factory.player.holdDispose = hold;
      final session = factory.session();
      unawaited(session.start());
      time.elapse(const Duration(seconds: 1));
      var probeDone = false;
      var released = false;
      session.disposeProbe().then((_) => probeDone = true);
      session.disposeSession().then((_) => released = true);
      time.elapse(const Duration(milliseconds: 3599));
      expect(factory.effects, contains('dispose'));
      expect(probeDone, isFalse);
      time.elapse(const Duration(milliseconds: 1));
      expect(probeDone, isTrue);
      expect(released, isFalse);
      hold.complete();
      time.flushMicrotasks();
      expect(released, isTrue);
    });
  });

  test('R1 pause during tuning stops configuration and closes once', () async {
    final factory = _Factory();
    final session = factory.session();
    final backend = factory.player.backend;
    final gate = Completer<void>();
    backend.holdTuning = gate;
    final starting = session.start();
    await backend.tuningStarted.future;
    await session.pause();
    gate.complete();
    await starting;
    expect(session.status.value, CameraPlaybackStatus.paused);
    await session.disposeSession();
    expect(factory.effects, [
      'create leases=1',
      RtspSession.liveTuningEnabled ? 'set cache' : 'set cache-on-disk',
      'stop',
      'dispose',
    ]);
  });

  test('R2 pause on surface notification closes the player once', () async {
    final factory = _Factory();
    final session = factory.session();
    var subscribed = false;
    factory.player.stream.errors.onListen = () => subscribed = true;
    late Future<void> pausing;
    session.addListener(() {
      if (session.videoController != null) pausing = session.pause();
    });
    await session.start();
    await pausing;
    expect(session.status.value, CameraPlaybackStatus.paused);
    await session.disposeSession();
    expect(factory.effects, ['create leases=1', 'surface', 'stop', 'dispose']);
    expect(subscribed, isFalse);
  });

  test('non-native diagnostics retain the last native values', () async {
    final factory = _Factory();
    final session = factory.session();
    factory.controller.signal.complete();
    await session.start();
    await session.refreshDiagnostics();
    expect(session.hardwareDecoder, 'test');
    expect(session.droppedFrames, 5);
    factory.player.platform = _NonNativeBackend();
    await session.refreshDiagnostics();
    expect(session.hardwareDecoder, 'test');
    expect(session.droppedFrames, 5);
    await session.disposeSession();
  });

  test(
    'B2 intentionally applies the pending size at first frame without layout',
    () async {
      final factory = _Factory();
      final session = factory.session();
      final phases = <Object?>[];
      final metrics = SessionMetrics(
        enabled: true,
        sink: (record) {
          if (record['kind'] == 'phase') phases.add(record['phase']);
        },
        addTimings: (_) {},
        removeTimings: (_) {},
      );
      addTearDown(metrics.dispose);
      session.attachMetrics(metrics.track());
      const box = Size(320, 180);
      session.updateRenderBox(box);
      await session.setBackground(true);
      final starting = session.start();
      await factory.controller.waiting.future;
      factory.controller.rect.value = Rect.zero;
      expect(session.firstFrameRendered.value, isFalse);
      expect(session.status.value, CameraPlaybackStatus.playing);
      expect(session.videoController, same(factory.controller));
      factory.controller.signal.complete();
      await Future<void>.delayed(Duration.zero);
      expect(session.firstFrameRendered.value, isFalse);
      expect(factory.sizeEffects, isEmpty);
      factory.controller.rect.value = const Rect.fromLTWH(0, 0, 1280, 720);
      await starting;
      expect(session.firstFrameRendered.value, isTrue);
      expect(factory.effects, [
        'create leases=1',
        'surface',
        'open true leases=0',
        'audio no',
        if (_sizedTextures) 'size 320x180',
        'budget nonref',
      ]);
      await session.start();
      session.updateRenderBox(box);
      session.updateRenderBox(box);
      await session.setBackground(false);
      await session.setBackground(false);
      await session.pause();
      expect(session.videoController, isNull);
      expect(session.player, isNull);
      expect(session.status.value, CameraPlaybackStatus.paused);
      await session.disposeSession();
      expect(factory.effects.skip(_sizedTextures ? 6 : 5), [
        'budget default',
        'stop',
        'dispose',
      ]);
      expect(phases, [
        'request',
        'admit',
        'open',
        'playing',
        'frame_signal',
        'ready',
        if (_sizedTextures) 'texture',
        'ended',
      ]);
    },
  );

  test(
    'applies a box after readiness and restores the natural texture',
    () async {
      final factory = _Factory();
      final session = factory.session();
      addTearDown(session.disposeSession);
      factory.controller.signal.complete();
      await session.start();
      expect(factory.sizeEffects, isEmpty);
      session.updateRenderBox(const Size(320, 180));
      await Future<void>.delayed(Duration.zero);
      session.updateRenderBox(const Size(1280, 720));
      await Future<void>.delayed(Duration.zero);
      expect(factory.sizeEffects, ['size 320x180', 'size nullxnull']);
    },
    skip: !_sizedTextures,
  );

  test('a failed resize leaves metrics unchanged and permits retry', () async {
    final factory = _Factory();
    final session = factory.session();
    final textures = <Object?>[];
    final metrics = SessionMetrics(
      enabled: true,
      sink: (record) {
        if (record['phase'] == 'texture') {
          textures.add((
            record['texture_w'],
            record['texture_h'],
            record['texture_basis'],
          ));
        }
      },
      addTimings: (_) {},
      removeTimings: (_) {},
    );
    addTearDown(metrics.dispose);
    addTearDown(session.disposeSession);
    session.attachMetrics(metrics.track());
    final resize = Completer<void>();
    factory.controller.resizeResult = resize.future;
    session.updateRenderBox(const Size(320, 180));
    factory.controller.signal.complete();
    await session.start();
    expect(factory.sizeEffects, ['size 320x180']);
    expect(textures, isEmpty);
    resize.completeError(StateError('test resize failure'));
    await Future<void>.delayed(Duration.zero);
    expect(textures, isEmpty);
    expect(session.firstFrameRendered.value, isTrue);
    factory.controller.resizeResult = null;
    session.updateRenderBox(const Size(320, 180));
    await Future<void>.delayed(Duration.zero);
    expect(factory.sizeEffects, ['size 320x180', 'size 320x180']);
    expect(textures, [(320, 180, 'requested')]);
  }, skip: !_sizedTextures);

  test(
    'serializes resize calls and retains only the latest pending box',
    () async {
      final factory = _Factory();
      final session = factory.session();
      addTearDown(session.disposeSession);
      final resize = Completer<void>();
      factory.controller.resizeResult = resize.future;
      session.updateRenderBox(const Size(320, 180));
      factory.controller.signal.complete();
      await session.start();
      session.updateRenderBox(const Size(400, 225));
      session.updateRenderBox(const Size(640, 360));
      expect(factory.sizeEffects, ['size 320x180']);
      resize.complete();
      await Future<void>.delayed(Duration.zero);
      expect(factory.sizeEffects, ['size 320x180', 'size 640x360']);
    },
    skip: !_sizedTextures,
  );

  test(
    'disposing during resize drops its completion and the next box',
    () async {
      final factory = _Factory();
      final session = factory.session();
      final phases = <Object?>[];
      final metrics = SessionMetrics(
        enabled: true,
        sink: (record) {
          if (record['kind'] == 'phase') phases.add(record['phase']);
        },
        addTimings: (_) {},
        removeTimings: (_) {},
      );
      addTearDown(metrics.dispose);
      session.attachMetrics(metrics.track());
      final resize = Completer<void>();
      factory.controller.resizeResult = resize.future;
      session.updateRenderBox(const Size(320, 180));
      factory.controller.signal.complete();
      await session.start();
      session.updateRenderBox(const Size(640, 360));
      await session.disposeSession();
      resize.complete();
      await Future<void>.delayed(Duration.zero);
      expect(factory.sizeEffects, ['size 320x180']);
      expect(phases, isNot(contains('texture')));
      expect(phases.last, 'ended');
    },
    skip: !_sizedTextures,
  );

  test(
    'refits changed stream dimensions and leaves tiny video natural',
    () async {
      final factory = _Factory();
      final session = factory.session();
      addTearDown(session.disposeSession);
      factory.player.changeDimensions(32, 48);
      session.updateRenderBox(const Size(16, 9));
      factory.controller.signal.complete();
      await session.start();
      expect(factory.sizeEffects, isEmpty);
      session.updateRenderBox(const Size(320, 180));
      factory.player.changeDimensions(1280, 720);
      await Future<void>.delayed(Duration.zero);
      factory.player.changeDimensions(720, 1280);
      await Future<void>.delayed(Duration.zero);
      expect(factory.sizeEffects, ['size 320x180', 'size 320x570']);
      factory.player.changeDimensions(32, 48);
      await Future<void>.delayed(Duration.zero);
      expect(factory.sizeEffects, [
        'size 320x180',
        'size 320x570',
        'size nullxnull',
      ]);
    },
    skip: !_sizedTextures,
  );

  group('cell textures', skip: !_sizedTextures, () {
    Future<(_Factory, RtspSession)> started(int width, int height) async {
      final factory = _Factory();
      final session = factory.session();
      addTearDown(session.disposeSession);
      factory.player.changeDimensions(width, height);
      factory.controller.signal.complete();
      await session.start();
      return (factory, session);
    }

    Future<void> settle() => Future<void>.delayed(Duration.zero);

    void expectUndistorted(_Factory factory, int width, int height) {
      for (final effect in factory.sizeEffects) {
        final match = RegExp(r'^size (\d+)x(\d+)$').firstMatch(effect);
        if (match == null) continue;
        final w = int.parse(match[1]!);
        final h = int.parse(match[2]!);
        expect(w.isEven && h.isEven, isTrue, reason: effect);
        expect(w <= width && h <= height, isTrue, reason: effect);
        expect(w / h, closeTo(width / height, 0.01), reason: effect);
      }
    }

    for (final ratio in [1.0, 2.0]) {
      test('a 2x2 cell at device ratio $ratio shrinks 1080p', () async {
        final (factory, session) = await started(1920, 1080);
        session.updateRenderBox(const Size(480, 270) * ratio);
        await settle();
        final side = (480 * ratio).toInt();
        expect(factory.sizeEffects, ['size ${side}x${side * 9 ~/ 16}']);
        expectUndistorted(factory, 1920, 1080);
      });
    }

    test('4K and vertical streams keep their aspect ratio', () async {
      final (uhd, uhdSession) = await started(3840, 2160);
      uhdSession.updateRenderBox(const Size(960, 540));
      await settle();
      expect(uhd.sizeEffects, ['size 960x540']);
      expectUndistorted(uhd, 3840, 2160);
      final (vertical, verticalSession) = await started(1080, 1920);
      verticalSession.updateRenderBox(const Size(480, 270));
      await settle();
      expect(vertical.sizeEffects, ['size 480x854']);
      expectUndistorted(vertical, 1080, 1920);
    });

    test('HD and SD switches restore the original texture', () async {
      final (factory, session) = await started(1920, 1080);
      session.updateRenderBox(const Size(960, 540));
      await settle();
      factory.player.changeDimensions(640, 360);
      await settle();
      factory.player.changeDimensions(1920, 1080);
      await settle();
      session.updateRenderBox(const Size(1920, 1080));
      await settle();
      expect(factory.sizeEffects, [
        'size 960x540',
        'size nullxnull',
        'size 960x540',
        'size nullxnull',
      ]);
      expectUndistorted(factory, 1920, 1080);
    });

    test('rapid resizing applies only the settled cell', () async {
      final (factory, session) = await started(1920, 1080);
      final resize = Completer<void>();
      factory.controller.resizeResult = resize.future;
      session.updateRenderBox(const Size(320, 180));
      for (var width = 340.0; width <= 700; width += 40) {
        session.updateRenderBox(Size(width, width * 9 / 16));
      }
      session.updateRenderBox(const Size(960, 540));
      expect(factory.sizeEffects, ['size 320x180']);
      factory.controller.resizeResult = null;
      resize.complete();
      await settle();
      expect(factory.sizeEffects, ['size 320x180', 'size 960x540']);
      expectUndistorted(factory, 1920, 1080);
    });
  });

  test(
    'pause invalidates a late frame without applying pending effects',
    () async {
      final factory = _Factory();
      final session = factory.session();
      session.updateRenderBox(const Size(320, 180));
      final starting = session.start();
      await factory.controller.waiting.future;
      await session.pause();
      factory.controller.signal.complete();
      await starting;
      await session.disposeSession();
      expect(session.firstFrameRendered.value, isFalse);
      expect(factory.effects.skip(4), ['stop', 'dispose']);
    },
  );

  test('authentication failure closes once and ignores a late frame', () async {
    final factory = _Factory();
    final session = factory.session();
    final starting = session.start();
    await factory.controller.waiting.future;
    factory.player.stream.errors.add('401');
    factory.controller.signal.complete();
    await starting;
    expect(session.status.value, CameraPlaybackStatus.error);
    expect(session.authenticationFailed, isTrue);
    expect(session.error.value, isNotEmpty);
    expect(session.firstFrameRendered.value, isFalse);
    expect(session.nextRetryDelay, isNull);
    await session.disposeSession();
    expect(factory.effects.skip(4), ['stop', 'dispose']);
  });

  test('legacy diagnostics and health probes keep the same player', () {
    fakeAsync((clock) {
      final factory = _Factory();
      final session = factory.session();
      factory.controller.signal.complete();
      session.start();
      clock.flushMicrotasks();
      session.refreshDiagnostics();
      clock.flushMicrotasks();
      expect(session.hardwareDecoder, 'test');
      expect(session.droppedFrames, 5);
      clock.elapse(const Duration(seconds: 5));
      expect(factory.effects.skip(5), [
        'probe hwdec-current',
        'probe frame-drop-count',
        'probe decoder-frame-drop-count',
        'probe video-pts',
        'probe cache-speed',
        if (RtspSession.liveTuningEnabled) 'probe demuxer-cache-duration',
      ]);
      expect(session.player, same(factory.player));
      session.disposeSession();
      clock.flushMicrotasks();
      expect(clock.pendingTimers, isEmpty);
    });
  });

  test('the facade forwards snapshots and logs only while attached', () async {
    final factory = _Factory();
    final session = factory.session();
    expect(await session.screenshot(), isNull);
    expect(session.logs, isNull);
    factory.controller.signal.complete();
    await session.start();
    expect(session.logs, same(factory.player.stream.log));
    expect(await session.screenshot(), isEmpty);
    await session.pause();
    expect(await session.screenshot(), isNull);
    expect(session.logs, isNull);
    await session.disposeSession();
    expect(factory.effects.skip(5), ['screenshot', 'stop', 'dispose']);
  });

  test('periodic samples distinguish decoder and renderer losses', () {
    fakeAsync((clock) {
      final factory = _Factory();
      final session = factory.session();
      final samples = <Map<String, Object>>[];
      final metrics = SessionMetrics(
        enabled: true,
        sink: (record) {
          if (record['kind'] == 'session') samples.add(record);
        },
        clock: () => clock.elapsed.inMilliseconds,
        addTimings: (_) {},
        removeTimings: (_) {},
      );
      session.attachMetrics(metrics.track());
      factory.controller.signal.complete();
      session.start();
      clock.flushMicrotasks();
      clock.elapse(metrics.minInterval);
      factory.player.backend.decodeDrops += 4;
      factory.player.backend.renderDrops += 1;
      clock.elapse(metrics.minInterval);
      expect(samples, hasLength(2));
      expect(samples.last['decoder'], 'test');
      expect(samples.last['input_w'], 1280);
      expect(samples.last['input_h'], 720);
      expect(samples.last['drops_decode'], 4);
      expect(samples.last['drops_render'], 1);
      session.disposeSession();
      clock.flushMicrotasks();
      metrics.dispose();
      expect(clock.pendingTimers, isEmpty);
    });
  });

  testWidgets('tile reports physical changes and drops stale generations', (
    tester,
  ) async {
    final factory = _Factory();
    final session = _TileSession(factory.controller);
    addTearDown(factory.coordinator.dispose);
    addTearDown(session.disposeSession);

    Future<void> pumpTile({
      double width = 320,
      double height = 180,
      double ratio = 1,
    }) => tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MediaQuery(
            data: MediaQueryData(devicePixelRatio: ratio),
            child: SizedBox(
              width: width,
              height: height,
              child: MonitorCameraTile(
                camera: session.camera,
                session: session,
                onTap: () {},
                onRetry: null,
              ),
            ),
          ),
        ),
      ),
    );

    await pumpTile();
    await pumpTile();
    expect(session.boxes, [const Size(320, 180)]);
    await pumpTile(ratio: 2);
    expect(session.boxes.last, const Size(640, 360));
    tester.binding.addPostFrameCallback((_) => session.generation++);
    await pumpTile(width: 180, height: 320, ratio: 2);
    expect(session.boxes, hasLength(2));
    await pumpTile(width: 180, height: 320, ratio: 2);
    await pumpTile(width: 180, height: 320, ratio: 2);
    expect(session.boxes, [
      const Size(320, 180),
      const Size(640, 360),
      const Size(360, 640),
    ]);

    session.videoController = _Controller(factory.effects, factory.player);
    await pumpTile(width: 180, height: 320, ratio: 2);
    expect(session.boxes, hasLength(4));
    expect(session.boxes.last, const Size(360, 640));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('focus and Back retain one video and one open per camera', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.reset);
    final cameras = List.generate(
      4,
      (index) => CameraDevice(
        id: '$index',
        name: '$index',
        host: 'example.invalid',
        mainPath: '/$index',
        subPath: '/sub/$index',
        thumbnailCapturedAt: DateTime.utc(2026),
      ),
    );
    final repository = MemoryRepository()
      ..value = AppConfiguration(
        cameras: cameras,
        slotCameraIds: cameras.map((camera) => camera.id).toList(),
        layoutId: 'GRID_4',
        simpleMode: false,
        tutorialCompleted: true,
      );
    final store = AppStore(
      repository: repository,
      credentials: MemoryCredentials(),
    );
    addTearDown(store.dispose);
    await store.load();
    final factories = <_Factory>[];
    await tester.pumpWidget(
      AppScope(
        store: store,
        child: MaterialApp(
          home: MonitorPage(
            onExit: () {},
            onConfigure: () {},
            now: tester.binding.clock.now,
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
                  final factory = _Factory(connectionCoordinator);
                  factories.add(factory);
                  factory.controller.signal.complete();
                  connectionCoordinator.configure(
                    maxConcurrent: 2,
                    spacing: Duration.zero,
                  );
                  return RtspSession(
                    camera: camera,
                    password: password,
                    defaultPort: defaultPort,
                    bufferMs: bufferMs,
                    useMainStream: useMainStream,
                    connectionCoordinator: connectionCoordinator,
                    connectionPriority: connectionPriority,
                    playerFactory: factory,
                  );
                },
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    final videos = find.byType(Video, skipOffstage: false);
    final surfaces = videos.evaluate().toList();
    expect(surfaces, hasLength(4));
    final gridSizes = factories.first.sizeEffects.toList();
    if (_sizedTextures) {
      expect(
        gridSizes,
        hasLength(1),
        reason: factories.first.effects.join(', '),
      );
    }
    final focus = Focus.of(surfaces.first);
    focus.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(Video), findsOneWidget);
    expect(videos.evaluate(), orderedEquals(surfaces));
    if (_sizedTextures) {
      expect(factories.first.sizeEffects.last, 'size nullxnull');
    }
    await tester.binding.handlePopRoute();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(Video), findsNWidgets(4));
    expect(videos.evaluate(), orderedEquals(surfaces));
    expect(focus.hasPrimaryFocus, isTrue);
    if (_sizedTextures) {
      expect(factories.first.sizeEffects.last, gridSizes.single);
    }
    expect(factories, hasLength(4));
    for (final factory in factories) {
      expect(factory.effects.where((e) => e == 'surface'), hasLength(1));
      expect(factory.effects.where((e) => e.startsWith('open ')), hasLength(1));
    }
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    for (final factory in factories) {
      expect(factory.effects.last, 'dispose');
    }
  });
}
