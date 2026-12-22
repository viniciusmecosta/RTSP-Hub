import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:rtsp_hub/features/monitor/application/diagnostics/drop_window.dart';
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

Map<String, Object?> _timing({
  int count = 0,
  int sum = 0,
  int max = 0,
  int p95 = 0,
  Map<int, int> buckets = const {},
}) => {
  'count': count,
  'sum_us': sum,
  'max_us': max,
  'p95_us': p95,
  'buckets': [for (var i = 0; i <= _limits.length; ++i) buckets[i] ?? 0],
};

Map<String, Object?> _manager({
  Map<int, int> batch = const {},
  int epoch = 1,
}) => {
  'scope': 'manager',
  'enable_epoch': epoch,
  'limits_us': _limits,
  'populate_batch_us': _timing(
    count: batch.values.fold(0, (a, b) => a + b),
    buckets: batch,
  ),
};

Map<String, Object?> _output({
  int id = 1,
  int texture = 111,
  String renderer = 'gl',
  int populates = 0,
  int renders = 0,
  int renderedNew = 0,
  int unavailable = 0,
  int callbacks = 0,
  Map<int, int> populateBuckets = const {},
  int populateMax = 0,
}) => {
  'output_id': id,
  'texture_id': texture,
  'renderer': renderer,
  'thread_id': 4242,
  'update_callbacks': callbacks,
  'populates': populates,
  'renders': renders,
  'resizes': 1,
  'size_queries_populate': 0,
  'size_queries_notify': 2,
  'size_queries': 2,
  'context_switch_pairs': populates,
  'updates_frame': renders,
  'updates_empty': 0,
  'renders_new': renderedNew,
  'renders_redraw': 0,
  'renders_repeat': 0,
  'renders_no_frame': 0,
  'frame_info_unavailable': unavailable,
  'populate': _timing(
    count: populateBuckets.values.fold(0, (a, b) => a + b),
    sum: populateBuckets.values.fold(0, (a, b) => a + b) * 1000,
    max: populateMax,
    p95: populateMax,
    buckets: populateBuckets,
  ),
  'render': _timing(),
  'make_current': _timing(),
  'present_interval': _timing(),
  'handle': 'private',
  'name': 'private',
};

SessionProbe _probe({
  int generation = 1,
  int? texture = 111,
  double? nominal = 25,
  int decode = 0,
  int render = 0,
  bool? networkIssue = false,
  bool? background = false,
  Map<String, MetricValue<String>>? options,
}) => SessionProbe(
  generation: generation,
  active: true,
  reconnects: 0,
  decodeDrops: MetricKnown(decode),
  renderDrops: MetricKnown(render),
  textureId: texture == null ? const MetricUnavailable() : MetricKnown(texture),
  nominalFps: nominal == null
      ? const MetricUnavailable()
      : MetricKnown(nominal),
  estimatedVfFps: const MetricKnown(24.5),
  networkIssue: networkIssue,
  background: background,
  mpvOptions: options,
);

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
  final calls = <MethodCall>[];
  final records = <Map<String, Object>>[];
  var now = 0;
  late Future<Object?> Function() read;

  SessionMetrics start({
    bool diagnostics = true,
    EngineFlags? flags,
    EngineRecovery? recovery,
  }) => SessionMetrics(
    enabled: true,
    diagnostics: diagnostics,
    clock: () => now,
    sink: records.add,
    engineFlags: flags ?? const EngineFlags(),
    engineRecovery: recovery ?? EngineRecovery(),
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
    calls.clear();
    records.clear();
    now = 0;
    SessionMetrics.debugResetProcessRecords();
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    read = () async => [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'VideoOutputManager.ReadDiagnostics') return read();
      return null;
    });
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(channel, null);
  });

  linuxTest('does not touch the native channel with diagnostics off', (
    tester,
  ) async {
    final metrics = start(diagnostics: false);
    metrics.track();
    await tick(tester);
    metrics.dispose();
    expect(calls, isEmpty);
    expect(kind('engine_flags'), isEmpty);
    expect(kind('linux_video'), isEmpty);
  });

  linuxTest('enables, polls once per tick and disables on dispose', (
    tester,
  ) async {
    final metrics = start();
    metrics.track();
    metrics.track();
    await tick(tester);
    await tick(tester);
    metrics.dispose();
    expect(calls.map((call) => call.method), [
      'VideoOutputManager.SetDiagnostics',
      'VideoOutputManager.ReadDiagnostics',
      'VideoOutputManager.ReadDiagnostics',
      'VideoOutputManager.SetDiagnostics',
    ]);
    expect(calls.first.arguments, true);
    expect(calls.last.arguments, false);
  });

  linuxTest('emits linux_video per output with counters and timings', (
    tester,
  ) async {
    read = () async => [
      _manager(),
      _output(
        populates: 10,
        renders: 10,
        renderedNew: 8,
        callbacks: 12,
        populateBuckets: {3: 10},
        populateMax: 900,
      ),
      {'output_id': 'private'},
      'private',
    ];
    final metrics = start();
    metrics.track();
    await tick(tester);
    final rows = kind('linux_video').toList();
    expect(rows, hasLength(1));
    final row = rows.single;
    expect(row['output_id'], 1);
    expect(row['texture_id'], 111);
    expect(row['renderer'], 'gl');
    expect(row['thread_id'], 4242);
    expect(row['populates'], 10);
    expect(row['renders'], 10);
    expect(row['renders_new'], 8);
    expect(row['update_callbacks'], 12);
    expect(row['size_queries_notify'], 2);
    expect(row['populate_count'], 10);
    expect(row['populate_p95_us'], 900);
    expect(row['render_new_fps'], 'unavailable');
    expect(row['render_new_valid'], false);
    expect(row['populate_win_p95_us'], 'unavailable');
    expect(jsonEncode(records), isNot(contains('private')));
    metrics.dispose();
  });

  linuxTest('derives window deltas, render_new_fps and bucket deltas', (
    tester,
  ) async {
    var step = 0;
    read = () async => [
      _manager(),
      if (step == 0)
        _output(
          populates: 10,
          renders: 10,
          renderedNew: 10,
          populateBuckets: {3: 10},
          populateMax: 900,
        )
      else
        _output(
          populates: 40,
          renders: 40,
          renderedNew: 40,
          populateBuckets: {3: 30, 7: 10},
          populateMax: 2000,
        ),
    ];
    final metrics = start();
    metrics.track();
    await tick(tester);
    step = 1;
    await tick(tester);
    final row = kind('linux_video').last;
    expect(row['window_ms'], 1000);
    expect(row['render_new_fps'], 30);
    expect(row['render_new_valid'], true);
    expect(row['populate_bucket_delta'], {'1000': 20, '2000': 10});
    expect(row['populate_win_p95_us'], 2000);
    metrics.dispose();
  });

  linuxTest('invalidates the estimate above 1% frame_info_unavailable', (
    tester,
  ) async {
    var step = 0;
    read = () async => [
      _manager(),
      _output(
        renders: step == 0 ? 10 : 110,
        renderedNew: step == 0 ? 10 : 105,
        unavailable: step == 0 ? 0 : 5,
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
  });

  linuxTest('restarts the window after a counter regression', (tester) async {
    var step = 0;
    read = () async => [
      _manager(),
      _output(
        renders: step == 0 ? 100 : 5,
        renderedNew: step == 0 ? 100 : 5,
        populates: step == 0 ? 100 : 5,
      ),
    ];
    final metrics = start();
    metrics.track();
    await tick(tester);
    step = 1;
    await tick(tester);
    final row = kind('linux_video').last;
    expect(row['render_new_fps'], 'unavailable');
    expect(row['populate_bucket_delta'], 'unavailable');
    metrics.dispose();
  });

  linuxTest('restarts the window when diagnostics are re-enabled', (
    tester,
  ) async {
    var step = 0;
    read = () async => [
      _manager(epoch: step < 2 ? 1 : 2),
      _output(
        renders: step == 0 ? 10 : 20 + step,
        renderedNew: step == 0 ? 10 : 20 + step,
      ),
    ];
    final metrics = start();
    metrics.track();
    await tick(tester);
    step = 1;
    await tick(tester);
    expect(kind('linux_video').last['render_new_valid'], true);
    step = 2;
    await tick(tester);
    expect(kind('linux_video').last['render_new_fps'], 'unavailable');
    expect(kind('linux_video').last['render_new_valid'], false);
    step = 3;
    await tick(tester);
    expect(kind('linux_video').last['render_new_valid'], true);
    metrics.dispose();
  });

  linuxTest('emits the manager histogram on its own line', (tester) async {
    read = () async => [
      _manager(batch: {5: 4}),
      _output(),
    ];
    final metrics = start();
    metrics.track();
    await tick(tester);
    final manager = kind('linux_video_manager').single;
    expect(manager['populate_batch_count'], 4);
    expect(kind('linux_video'), hasLength(1));
    metrics.dispose();
  });

  linuxTest('associates outputs to the session by texture id', (tester) async {
    read = () async => [
      _manager(),
      _output(id: 1, texture: 111),
      _output(id: 2, texture: 222),
      _output(id: 3, texture: 0),
    ];
    final metrics = start();
    final first = metrics.track() as dynamic;
    final second = metrics.track() as dynamic;
    first.requested(1);
    second.requested(1);
    first.sample(_probe(texture: 111));
    second.sample(_probe(texture: 333));
    await tick(tester);
    final rows = {
      for (final row in kind('linux_video')) row['output_id'] as int: row,
    };
    expect(rows[1]!['associated'], true);
    expect(rows[1]!['session_id'], first.sessionId);
    expect(rows[1]!['generation'], 1);
    expect(rows[2]!['associated'], false);
    expect(rows[2]!['session_id'], 'unknown');
    expect(rows[3]!['associated'], false);
    expect(rows[3]!['texture_id'], 'unavailable');
    metrics.dispose();
  });

  linuxTest('a new generation clears the association', (tester) async {
    read = () async => [_manager(), _output(texture: 111)];
    final metrics = start();
    final track = metrics.track() as dynamic;
    track.requested(1);
    track.sample(_probe(texture: 111));
    await tick(tester);
    expect(kind('linux_video').last['associated'], true);
    track.requested(2);
    await tick(tester);
    expect(kind('linux_video').last['associated'], false);
    now += 1000;
    track.sample(_probe(generation: 2, texture: 111));
    await tick(tester);
    expect(kind('linux_video').last['associated'], true);
    expect(kind('linux_video').last['generation'], 2);
    metrics.dispose();
  });

  linuxTest('session lines carry texture id, C4 inputs and render_new_fps', (
    tester,
  ) async {
    var step = 0;
    read = () async => [
      _manager(),
      _output(renders: step == 0 ? 10 : 35, renderedNew: step == 0 ? 10 : 35),
    ];
    final metrics = start();
    final track = metrics.track() as dynamic;
    track.requested(1);
    track.sample(_probe(decode: 0, render: 0));
    await tick(tester);
    step = 1;
    await tick(tester);
    track.sample(_probe(decode: 2, render: 3));
    final sessions = kind('session').toList();
    expect(sessions, hasLength(2));
    final first = sessions.first;
    expect(first['texture_id'], 111);
    expect(first['nominal_fps'], 25.0);
    expect(first['frame_interval_us'], 40000);
    expect(first['dropped_frames'], 'unavailable');
    expect(first['c4_state'], 'baseline');
    expect(first['fps_presented'], 'unavailable');
    expect(first['estimated_vf_fps'], 24.5);
    final last = sessions.last;
    expect(last['dropped_frames'], 5);
    expect(last['total_frames'], 50);
    expect(last['network_issue'], false);
    expect(last['background'], false);
    expect(last['c4_state'], 'ok');
    expect(last['render_new_fps'], 25);
    expect(last['fps_presented'], 'unavailable');
    metrics.dispose();
  });

  linuxTest('C4 state reflects background and network issues', (tester) async {
    final metrics = start();
    final track = metrics.track() as dynamic;
    track.requested(1);
    track.sample(_probe());
    now += 2000;
    track.sample(_probe(background: true, decode: 1));
    now += 2000;
    track.sample(_probe(networkIssue: true, decode: 2));
    now += 2000;
    track.sample(
      _probe(networkIssue: null, background: null, nominal: null, decode: 3),
    );
    final states = kind('session').map((r) => r['c4_state']).toList();
    expect(states, ['baseline', 'background', 'network_issue', 'noNominalFps']);
    final unknown = kind('session').last;
    expect(unknown['network_issue'], 'unavailable');
    expect(unknown['background'], 'unavailable');
    expect(unknown['frame_interval_us'], 'unavailable');
    metrics.dispose();
  });

  linuxTest('C4 inputs do not depend on the adaptive flag', (tester) async {
    for (final adaptive in [true, false]) {
      records.clear();
      SessionMetrics.debugResetProcessRecords();
      final metrics = start(flags: EngineFlags(adaptive: adaptive));
      final track = metrics.track() as dynamic;
      track.requested(1);
      track.sample(_probe());
      now += 1000;
      track.sample(_probe(decode: 1, render: 1));
      final last = kind('session').last;
      expect(last['dropped_frames'], 2);
      expect(last['total_frames'], 25);
      metrics.dispose();
    }
  });

  linuxTest('mpv_options is emitted once per generation', (tester) async {
    final metrics = start();
    final track = metrics.track() as dynamic;
    track.requested(1);
    final options = <String, MetricValue<String>>{
      'scale': const MetricKnown('bilinear'),
      'cscale': const MetricUnavailable(),
      'dscale': const MetricKnown('bilinear'),
      'dither': const MetricKnown('no'),
      'hwdec_current': const MetricKnown('vaapi'),
      'hwdec_interop': const MetricKnown('vaapi-egl'),
      'video_out_w': const MetricKnown('1920'),
      'video_out_h': const MetricKnown('1080'),
      'mpv_version': const MetricKnown('mpv 0.37.0'),
      'vd_lavc_threads': const MetricKnown('1'),
      'hwdec_extra_frames': const MetricKnown('3'),
    };
    track.sample(_probe(options: options));
    now += 1000;
    track.sample(_probe(options: options));
    final emitted = kind('mpv_options').toList();
    expect(emitted, hasLength(1));
    expect(emitted.single['scale'], 'bilinear');
    expect(emitted.single['cscale'], 'unavailable');
    expect(emitted.single['video_out_w'], '1920');
    expect(emitted.single['mpv_version'], 'mpv 0.37.0');
    expect(emitted.single['vd_lavc_threads'], '1');
    expect(emitted.single['hwdec_extra_frames'], '3');
    expect(emitted.single['generation'], 1);
    track.requested(2);
    now += 1000;
    track.sample(_probe(generation: 2, options: options));
    expect(kind('mpv_options'), hasLength(2));
    metrics.dispose();
  });

  linuxTest('engine_flags is emitted once per process without sessions', (
    tester,
  ) async {
    final recovery = EngineRecovery(
      appliedAtLaunch: false,
      adaptiveAtLaunch: false,
    );
    final metrics = start(
      flags: const EngineFlags(adaptive: false),
      recovery: recovery,
    );
    final flags = kind('engine_flags').single;
    expect(flags['engine'], 'rust');
    expect(flags['adaptive'], false);
    expect(flags['recovery_applied'], false);
    expect(flags['adaptive_override'], false);
    expect(flags['frame_pacing'], true);
    metrics.dispose();
    final again = start();
    expect(kind('engine_flags'), hasLength(1));
    again.dispose();
    SessionMetrics.debugResetProcessRecords();
    final legacy = start(
      flags: EngineFlags.emergencyLegacy,
      recovery: EngineRecovery(appliedAtLaunch: true),
    );
    final emergency = kind('engine_flags').last;
    expect(emergency['engine'], 'legacy');
    expect(emergency['adaptive'], false);
    expect(emergency['recovery_applied'], true);
    expect(emergency['adaptive_override'], 'unavailable');
    expect(emergency['frame_pacing'], false);
    legacy.dispose();
  });

  linuxTest('unavailable native channel keeps the process ticker alive', (
    tester,
  ) async {
    read = () async => throw PlatformException(code: 'unavailable');
    final metrics = start();
    metrics.track();
    await tick(tester);
    await tick(tester);
    expect(kind('process'), hasLength(2));
    metrics.dispose();
  });

  linuxTest('discards late responses after dispose', (tester) async {
    final pending = Completer<Object?>();
    read = () => pending.future;
    final metrics = start();
    metrics.track();
    await tick(tester);
    metrics.dispose();
    pending.complete([_manager(), _output()]);
    await tester.pump();
    expect(kind('linux_video'), isEmpty);
  });

  group('drop window', () {
    DropWindowStep step(
      DropWindowState state,
      int at, {
      int decode = 0,
      int render = 0,
      double? fps = 25,
    }) => advanceDropWindow(
      state,
      nowMs: at,
      decodeDrops: MetricKnown(decode),
      renderDrops: MetricKnown(render),
      nominalFps: fps,
    );

    test('first sample is a baseline and never mutates its input', () {
      const state = DropWindowState.initial;
      final first = step(state, 0);
      expect(first.discard, DropWindowDiscard.baseline);
      expect(first.sample, isNull);
      expect(state.atMs, isNull);
      expect(first.next.atMs, 0);
    });

    test('reports drops and expected frames per window', () {
      var state = step(DropWindowState.initial, 0).next;
      final second = step(state, 2000, decode: 4, render: 6);
      expect(second.sample, (droppedFrames: 10, totalFrames: 50));
      expect(second.discard, isNull);
      state = second.next;
      expect(state.decodeDrops, 4);
      expect(state.renderDrops, 6);
    });

    test('discards short windows, missing deltas and missing fps', () {
      final base = step(DropWindowState.initial, 0).next;
      expect(step(base, 999).discard, DropWindowDiscard.shortWindow);
      expect(
        step(base, 1000, fps: null).discard,
        DropWindowDiscard.noNominalFps,
      );
      expect(step(base, 1000, fps: 0).discard, DropWindowDiscard.noNominalFps);
      final regressed = step(
        step(DropWindowState.initial, 0, decode: 9, render: 9).next,
        2000,
      );
      expect(regressed.discard, DropWindowDiscard.noDelta);
      final unknown = advanceDropWindow(
        base,
        nowMs: 2000,
        decodeDrops: const MetricUnavailable(),
        renderDrops: const MetricUnavailable(),
        nominalFps: 25,
      );
      expect(unknown.discard, DropWindowDiscard.noDelta);
    });
  });

  group('adapter', () {
    LegacyPlaybackAdapter adapter({
      required bool diagnostics,
      required List<String> reads,
    }) => LegacyPlaybackAdapter(
      factory: const _FakeFactory(),
      resolveStream: () => Uri.parse('rtsp://127.0.0.1/synthetic'),
      bufferSize: 1024,
      diagnostics: diagnostics,
      propertyReader: (name) async {
        reads.add(name);
        return switch (name) {
          'estimated-vf-fps' => '24.5',
          'cscale' => '',
          'video-out-params/dw' => '1920',
          'mpv-version' => 'mpv 0.37.0',
          'vd-lavc-threads' => '1',
          'hwdec-extra-frames' => '3',
          _ => '3',
        };
      },
    );

    test('reads estimated-vf-fps, texture id and options once', () async {
      final reads = <String>[];
      final playback = adapter(diagnostics: true, reads: reads)
        ..attachSurface();
      final first = await playback.probeMetrics();
      expect(first.estimatedVfFps, const MetricKnown(24.5));
      expect(first.textureId, const MetricKnown(777));
      final options = first.mpvOptions!;
      expect(options['cscale'], const MetricUnavailable<String>());
      expect(options['video_out_w'], const MetricKnown('1920'));
      expect(options['mpv_version'], const MetricKnown('mpv 0.37.0'));
      expect(options['vd_lavc_threads'], const MetricKnown('1'));
      expect(options['hwdec_extra_frames'], const MetricKnown('3'));
      expect(
        options.keys,
        containsAll([
          'scale',
          'dscale',
          'dither',
          'vd_lavc_threads',
          'hwdec_extra_frames',
        ]),
      );
      final second = await playback.probeMetrics();
      expect(second.mpvOptions, same(options));
      expect(second.estimatedVfFps, const MetricKnown(24.5));
      expect(reads.where((name) => name == 'scale'), hasLength(1));
      expect(reads.where((name) => name == 'vd-lavc-threads'), hasLength(1));
      expect(reads.where((name) => name == 'hwdec-extra-frames'), hasLength(1));
    });

    test('keeps the old probe cost with diagnostics off', () async {
      final reads = <String>[];
      final playback = adapter(diagnostics: false, reads: reads)
        ..attachSurface();
      final metrics = await playback.probeMetrics();
      expect(reads, [
        'hwdec-current',
        'decoder-frame-drop-count',
        'frame-drop-count',
      ]);
      expect(metrics.mpvOptions, isNull);
      expect(metrics.estimatedVfFps, const MetricUnavailable<double>());
      expect(metrics.decodeDrops, const MetricKnown(3));
    });

    test('texture id is unavailable before the surface exists', () async {
      final playback = adapter(diagnostics: true, reads: []);
      final metrics = await playback.probeMetrics();
      expect(metrics.textureId, const MetricUnavailable<int>());
    });
  });
}
