import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:rtsp_hub/features/monitor/application/diagnostics/session_metrics.dart';
import 'package:rtsp_hub/features/monitor/application/engine/engine_flags.dart';
import 'package:rtsp_hub/features/monitor/application/engine/legacy_player_factory.dart';
import 'package:rtsp_hub/features/monitor/application/engine/playback_adapter.dart';
import 'package:rtsp_hub/shared/infrastructure/preferences/engine_recovery_preference.dart';

final _limits = [
  for (var us = 250; us <= 8000; us += 250) us,
  for (var us = 9000; us <= 128000; us += 1000) us,
  256000,
  512000,
  1000000,
];

Map<String, Object?> _timing() => {
  'count': 0,
  'sum_us': 0,
  'max_us': 0,
  'p95_us': 0,
  'buckets': List<int>.filled(_limits.length + 1, 0),
};

Map<String, Object?> _manager() => {
  'scope': 'manager',
  'enable_epoch': 1,
  'limits_us': _limits,
  'populate_batch_us': _timing(),
};

Map<String, Object?> _output({
  int id = 1,
  int texture = 111,
  String renderer = 'gl',
  int populates = 0,
  int renders = 0,
  int renderedNew = 0,
}) => {
  'output_id': id,
  'texture_id': texture,
  'renderer': renderer,
  'thread_id': 4242,
  'update_callbacks': populates,
  'populates': populates,
  'renders': renders,
  'resizes': 1,
  'size_queries_populate': 0,
  'size_queries_notify': 0,
  'size_queries': 0,
  'context_switch_pairs': renderer == 'gl' ? populates : 0,
  'updates_frame': renderer == 'gl' ? renders : 0,
  'updates_empty': 0,
  'renders_new': renderedNew,
  'renders_redraw': 0,
  'renders_repeat': 0,
  'renders_no_frame': 0,
  'frame_info_unavailable': 0,
  'populate': _timing(),
  'render': _timing(),
  'make_current': _timing(),
  'present_interval': _timing(),
};

class _FakePlayer extends Fake implements Player {}

class _FakeController extends Fake implements VideoController {
  @override
  final ValueNotifier<int?> id = ValueNotifier<int?>(777);
}

class _FakeFactory extends LegacyPlayerFactory {
  const _FakeFactory();

  @override
  Player createPlayer(PlayerConfiguration configuration) => _FakePlayer();

  @override
  VideoController createController(
    Player player,
    VideoControllerConfiguration configuration,
  ) => _FakeController();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.alexmercerind/media_kit_video');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final records = <Map<String, Object>>[];
  var now = 0;
  late Future<Object?> Function() read;

  SessionMetrics start() => SessionMetrics(
    enabled: true,
    diagnostics: true,
    clock: () => now,
    sink: records.add,
    engineFlags: const EngineFlags(),
    engineRecovery: EngineRecovery(),
  );

  Future<void> tick(WidgetTester tester) async {
    now += 1000;
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
  }

  void linuxTest(
    String description,
    Future<void> Function(WidgetTester tester) body,
  ) {
    testWidgets(description, (tester) async {
      try {
        await body(tester);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }

  Iterable<Map<String, Object>> kind(String name) =>
      records.where((record) => record['kind'] == name);

  setUp(() {
    records.clear();
    now = 0;
    SessionMetrics.debugResetProcessRecords();
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    read = () async => [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'VideoOutputManager.ReadDiagnostics') return read();
      return null;
    });
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(channel, null);
  });

  linuxTest(
    'ended() clears texture association so recycled pointer does not bind to idle session',
    (tester) async {
      var step = 0;
      read = () async => [
        _manager(),
        _output(
          id: 2,
          texture: 111,
          populates: step == 0 ? 10 : 35,
          renders: step == 0 ? 10 : 35,
          renderedNew: step == 0 ? 10 : 35,
        ),
      ];
      final metrics = start();
      final first = metrics.track() as dynamic;
      final second = metrics.track() as dynamic;
      second.requested(1);
      second.sample(
        const SessionProbe(
          generation: 1,
          active: true,
          reconnects: 0,
          textureId: MetricKnown(111),
        ),
      );
      second.ended(SessionEndReason.pause);

      first.requested(1);
      first.sample(
        const SessionProbe(
          generation: 1,
          active: true,
          reconnects: 0,
          textureId: MetricKnown(111),
        ),
      );

      await tick(tester);
      step = 1;
      await tick(tester);

      final linuxRow = kind('linux_video').last;
      expect(linuxRow['session_id'], first.sessionId);

      now += 1000;
      second.sample(
        const SessionProbe(generation: 1, active: false, reconnects: 0),
      );
      expect(kind('session').last['render_new_fps'], 'unavailable');
      metrics.dispose();
    },
  );

  linuxTest(
    'stale generation probe does not borrow render_new_fps from newer generation',
    (tester) async {
      var step = 0;
      read = () async => [
        _manager(),
        _output(
          id: 1,
          texture: 222,
          populates: step == 0 ? 10 : 35,
          renders: step == 0 ? 10 : 35,
          renderedNew: step == 0 ? 10 : 35,
        ),
      ];
      final metrics = start();
      final track = metrics.track() as dynamic;
      track.requested(2);
      track.sample(
        const SessionProbe(
          generation: 2,
          active: true,
          reconnects: 0,
          textureId: MetricKnown(222),
        ),
      );
      await tick(tester);
      step = 1;
      await tick(tester);
      now += 1000;
      track.sample(
        const SessionProbe(
          generation: 1,
          active: true,
          reconnects: 0,
          textureId: MetricKnown(111),
        ),
      );
      expect(kind('session').last['render_new_fps'], 'unavailable');
      metrics.dispose();
    },
  );

  linuxTest(
    'mpv_options is not lost when adaptive probeMetrics runs before SessionMetrics sampler',
    (tester) async {
      final adapter = LegacyPlaybackAdapter(
        factory: const _FakeFactory(),
        resolveStream: () => Uri.parse('rtsp://127.0.0.1/synthetic'),
        bufferSize: 1024,
        diagnostics: true,
        propertyReader: (name) async => switch (name) {
          'scale' => 'bilinear',
          'mpv-version' => 'mpv 0.37.0',
          _ => '1',
        },
      )..attachSurface();

      final metrics = start();
      final track = metrics.track() as dynamic;
      track.requested(1);

      await adapter.probeMetrics();

      final fromSampler = await adapter.probeMetrics();
      track.sample(
        SessionProbe(
          generation: 1,
          active: true,
          reconnects: 0,
          textureId: fromSampler.textureId,
          mpvOptions: fromSampler.mpvOptions,
        ),
      );

      expect(kind('mpv_options'), hasLength(1));
      metrics.dispose();
    },
  );

  linuxTest(
    'sw renderer without FrameInfo does not emit render_new_valid=true with 0 fps',
    (tester) async {
      var step = 0;
      read = () async => [
        _manager(),
        _output(
          renderer: 'sw',
          populates: step == 0 ? 10 : 35,
          renders: step == 0 ? 10 : 35,
          renderedNew: 0,
        ),
      ];
      final metrics = start();
      metrics.track();
      await tick(tester);
      step = 1;
      await tick(tester);
      final row = kind('linux_video').last;
      expect(row['render_new_valid'], false);
      expect(row['render_new_fps'], 'unavailable');
      metrics.dispose();
    },
  );

  linuxTest(
    'non-finite nominalFps does not crash or emit 0 frame_interval_us',
    (tester) async {
      final metrics = start();
      final track = metrics.track() as dynamic;
      track.requested(1);
      track.sample(
        const SessionProbe(
          generation: 1,
          active: true,
          reconnects: 0,
          nominalFps: MetricKnown(double.nan),
        ),
      );
      expect(kind('session').last['frame_interval_us'], 'unavailable');
      now += 1000;
      track.sample(
        const SessionProbe(
          generation: 1,
          active: true,
          reconnects: 0,
          nominalFps: MetricKnown(double.infinity),
        ),
      );
      expect(kind('session').last['frame_interval_us'], 'unavailable');
      metrics.dispose();
    },
  );

  linuxTest(
    'returning from background resets C4 baseline like MonitorController',
    (tester) async {
      final metrics = start();
      final track = metrics.track() as dynamic;
      track.requested(1);
      track.sample(
        const SessionProbe(
          generation: 1,
          active: true,
          reconnects: 0,
          nominalFps: MetricKnown(25),
          decodeDrops: MetricKnown(0),
          renderDrops: MetricKnown(0),
          networkIssue: false,
          background: false,
        ),
      );
      now += 1000;
      track.sample(
        const SessionProbe(
          generation: 1,
          active: true,
          reconnects: 0,
          nominalFps: MetricKnown(25),
          decodeDrops: MetricKnown(0),
          renderDrops: MetricKnown(0),
          networkIssue: false,
          background: true,
        ),
      );
      now += 1000;
      track.sample(
        const SessionProbe(
          generation: 1,
          active: true,
          reconnects: 0,
          nominalFps: MetricKnown(25),
          decodeDrops: MetricKnown(5),
          renderDrops: MetricKnown(0),
          networkIssue: false,
          background: false,
        ),
      );
      expect(kind('session').last['c4_state'], 'baseline');
      metrics.dispose();
    },
  );

  linuxTest('sw renderer with zero renders in a window is not valid', (
    tester,
  ) async {
    read = () async => [
      _manager(),
      _output(renderer: 'sw', populates: 10, renders: 0, renderedNew: 0),
    ];
    final metrics = start();
    metrics.track();
    await tick(tester);
    await tick(tester);
    final row = kind('linux_video').last;
    expect(row['render_new_valid'], false);
    expect(row['render_new_fps'], 'unavailable');
    metrics.dispose();
  });

  linuxTest('a one frame snapshot tear does not invalidate windows', (
    tester,
  ) async {
    var step = 0;
    read = () async => [
      _manager(),
      switch (step) {
        0 => _output(populates: 10, renders: 10, renderedNew: 10),
        1 => _output(populates: 35, renders: 35, renderedNew: 34),
        _ => _output(populates: 60, renders: 60, renderedNew: 60),
      },
    ];
    final metrics = start();
    metrics.track();
    await tick(tester);
    step = 1;
    await tick(tester);
    final torn = kind('linux_video').last;
    step = 2;
    await tick(tester);
    final next = kind('linux_video').last;
    expect(torn['render_new_valid'], true);
    expect(next['render_new_valid'], true);
    metrics.dispose();
  });

  linuxTest('a two frame gap still invalidates the window', (tester) async {
    var step = 0;
    read = () async => [
      _manager(),
      step == 0
          ? _output(populates: 10, renders: 10, renderedNew: 10)
          : _output(populates: 35, renders: 35, renderedNew: 33),
    ];
    final metrics = start();
    metrics.track();
    await tick(tester);
    step = 1;
    await tick(tester);
    expect(kind('linux_video').last['render_new_valid'], false);
    metrics.dispose();
  });
}
