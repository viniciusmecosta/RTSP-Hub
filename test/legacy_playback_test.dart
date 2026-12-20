import 'dart:async';
import 'dart:io' show Platform;
import 'dart:ui';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:rtsp_hub/features/camera_catalog/domain/camera_device.dart';
import 'package:rtsp_hub/features/monitor/application/diagnostics/session_metrics.dart';
import 'package:rtsp_hub/features/monitor/application/engine/legacy_player_factory.dart';
import 'package:rtsp_hub/features/monitor/application/rtsp_connection_coordinator.dart';
import 'package:rtsp_hub/features/monitor/application/rtsp_session.dart';

class _NonNativeBackend extends Fake implements PlatformPlayer {}

class _Backend extends Fake implements NativePlayer {
  _Backend(this.effects);
  final tuningStarted = Completer<void>();
  Completer<void>? holdTuning;
  final List<String> effects;

  @override
  Future<String> getProperty(
    String property, {
    bool waitForInitialization = true,
  }) async {
    effects.add('probe $property');
    return switch (property) {
      'hwdec-current' => 'test',
      'decoder-frame-drop-count' => '2',
      'frame-drop-count' => '3',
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
  final playingEvents = StreamController<bool>.broadcast(sync: true);
  final errors = StreamController<String>.broadcast(sync: true);
  @override
  Stream<bool> get playing => playingEvents.stream;
  @override
  Stream<String> get error => errors.stream;
  @override
  Stream<Duration> get position => const Stream.empty();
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
  PlayerState get state => const PlayerState(width: 1280, height: 720);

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
  Future<void> stop() async => effects.add('stop');

  @override
  Future<void> dispose() async {
    effects.add('dispose');
    await stream.playingEvents.close();
    await stream.errors.close();
  }
}

class _Controller extends Fake implements VideoController {
  _Controller(this.effects);
  final List<String> effects;
  @override
  final rect = ValueNotifier<Rect?>(const Rect.fromLTWH(0, 0, 1280, 720));
  final waiting = Completer<void>();
  final signal = Completer<void>();

  @override
  Future<void> get waitUntilFirstFrameRendered {
    waiting.complete();
    return signal.future;
  }

  @override
  Future<void> setSize({int? width, int? height}) async {
    effects.add('size ${width}x$height');
  }
}

class _Factory extends LegacyPlayerFactory {
  final effects = <String>[];
  final coordinator = RtspConnectionCoordinator(spacing: Duration.zero);
  late final controller = _Controller(effects);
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

void main() {
  test('R1 pause during tuning repeats configuration and close', () async {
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
      if (RtspSession.liveTuningEnabled) ...[
        'set cache-on-disk',
        'set cache-pause',
        'set untimed',
        'set framedrop',
        'set vd-lavc-fast',
        'set vd-lavc-skiploopfilter',
        'set video-latency-hacks',
        'set rtsp-transport',
        'set demuxer-lavf-analyzeduration',
        'set demuxer-readahead-secs',
        'set demuxer-lavf-o',
      ],
      'set aid',
      'stop',
      'dispose',
    ]);
  });

  test('R2 pause on surface notification closes the player twice', () async {
    final factory = _Factory();
    final session = factory.session();
    late Future<void> pausing;
    session.addListener(() {
      if (session.videoController != null) pausing = session.pause();
    });
    await session.start();
    await pausing;
    expect(session.status.value, CameraPlaybackStatus.paused);
    await session.disposeSession();
    expect(factory.effects, [
      'create leases=1',
      'surface',
      'stop',
      'dispose',
      'stop',
      'dispose',
    ]);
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
    'legacy preserves admission, frame, budget, resize and close order',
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
      expect(session.firstFrameRendered.value, isFalse);
      expect(session.status.value, CameraPlaybackStatus.playing);
      expect(session.videoController, same(factory.controller));
      factory.controller.signal.complete();
      await starting;
      expect(session.firstFrameRendered.value, isTrue);
      expect(factory.effects, [
        'create leases=1',
        'surface',
        'open true leases=0',
        'audio no',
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
      expect(factory.effects.skip(5), [
        if (Platform.isLinux) 'size 320x180',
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
        if (Platform.isLinux) 'texture',
        'ended',
      ]);
    },
  );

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
}
