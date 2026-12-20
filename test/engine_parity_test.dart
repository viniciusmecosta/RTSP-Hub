import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:ui' show Rect, Size;

import 'package:fake_async/fake_async.dart';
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
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_native_ffi.dart';
import 'package:rtsp_hub/features/monitor/application/engine/legacy_player_factory.dart';
import 'package:rtsp_hub/features/monitor/application/engine/monitor_engine.dart';
import 'package:rtsp_hub/features/monitor/application/engine/playback_adapter.dart';
import 'package:rtsp_hub/features/monitor/application/engine/shadow_diagnostics.dart';
import 'package:rtsp_hub/features/monitor/application/engine/shadow_engine.dart';
import 'package:rtsp_hub/features/monitor/application/engine/shadow_monitor.dart';
import 'package:rtsp_hub/features/monitor/application/engine/shadow_trace.dart';
import 'package:rtsp_hub/features/monitor/application/rtsp_connection_coordinator.dart';
import 'package:rtsp_hub/features/monitor/application/rtsp_session.dart';

import 'engine_parity_support.dart';

final class ParityRun {
  ParityRun({
    required this.monitor,
    required this.diagnostics,
    required this.bridges,
    required this.traces,
  });

  final ParityMonitor monitor;
  final ShadowDiagnostics diagnostics;
  final List<SyncEngineBridge> bridges;
  final Map<int, List<ShadowAttemptTrace>> traces;

  List<ShadowDivergence> get divergences => diagnostics.recent;
  List<ShadowDivergence> get unexpected =>
      divergences.where((d) => !d.kind.classified).toList();
  Set<ShadowDivergenceKind> get kinds => divergences.map((d) => d.kind).toSet();

  List<ShadowDecision> side(ShadowSide side) => [
    for (final attempts in traces.values)
      for (final trace in attempts)
        ...(side == ShadowSide.legacy ? trace.legacy : trace.rust),
  ];

  int count(ShadowSide on, ShadowAction action, [ShadowCause? cause]) =>
      side(on)
          .where(
            (d) => d.action == action && (cause == null || d.cause == cause),
          )
          .length;
}

Map<String, ParityCamera> cameras(int count, {bool hasSub = true}) => {
  for (var index = 1; index <= count; index++)
    'cam-$index': ParityCamera('cam-$index', hasSub: hasSub),
};

ParityRun runParity({
  required Map<String, ParityCamera> cameras,
  required void Function(ParityMonitor monitor, FakeAsync async) script,
  bool shadow = true,
  int jitterSeed = 0,
  int pageSize = 4,
  bool simpleMode = false,
  String resourceMode = 'other',
  String defaultStreamMode = 'auto',
  bool desktop = true,
  EngineAdmissionProfile? profile,
  int bufferMs = 400,
}) {
  late ParityRun run;
  fakeAsync((async) {
    final diagnostics = ShadowDiagnostics(capacity: 1 << 20);
    final bridges = <SyncEngineBridge>[];
    final recorded = <int, Map<int, ShadowAttemptTrace>>{};
    final shadows = shadow
        ? parityShadows(
            clock: () => async.elapsed.inMilliseconds,
            diagnostics: diagnostics,
            jitterSeed: jitterSeed,
            bridges: bridges,
            onTrace: (session, attempt, trace) =>
                (recorded[session] ??= {})[attempt] = trace,
          )
        : null;
    final monitor = ParityMonitor(
      cameras: cameras,
      shadows: shadows,
      pageSize: pageSize,
      simpleMode: simpleMode,
      resourceMode: resourceMode,
      defaultStreamMode: defaultStreamMode,
      desktop: desktop,
      profile: profile,
      bufferMs: bufferMs,
    );
    final ticker = Timer.periodic(
      const Duration(seconds: 1),
      (_) => monitor.tickPlayers(),
    );
    script(monitor, async);
    final hub = monitor.shadow;
    monitor.disposeAll();
    async.elapse(const Duration(seconds: 12));
    ticker.cancel();
    hub?.flush();
    async.elapse(const Duration(seconds: 10));
    final traces = <int, List<ShadowAttemptTrace>>{
      for (final entry in recorded.entries)
        entry.key: [
          for (final id in (entry.value.keys.toList()..sort()))
            entry.value[id]!,
        ],
    };
    run = ParityRun(
      monitor: monitor,
      diagnostics: diagnostics,
      bridges: bridges,
      traces: traces,
    );
  });
  if (shadow) {
    expect(run.bridges, isNotEmpty, reason: 'o espelho Rust não foi criado');
    for (final bridge in run.bridges) {
      expect(
        bridge.failure,
        isNull,
        reason: 'ponte Rust falhou: ${bridge.failure?.reason}',
      );
    }
    expect(run.diagnostics.fallback, isNull);
  }
  return run;
}

void expectNoUnexpected(ParityRun run, [String label = '']) {
  expect(
    run.diagnostics.ignoredFacts,
    0,
    reason: '$label ignored_facts=${run.diagnostics.ignoredFacts}',
  );
  expect(
    run.unexpected,
    isEmpty,
    reason:
        '$label ${run.unexpected.map((d) => jsonEncode(d.toJson())).join('\n')}',
  );
}

void expectSingleConnection(ParityRun run) {
  for (final entry in run.monitor.log.maxOpen.entries) {
    expect(entry.value, lessThanOrEqualTo(1), reason: entry.key);
  }
}

void main() {
  test('loads the real Rust library without fallback', () {
    final native = loadParityNative();
    expect(native.abiVersion(), engineAbiVersion);
  });

  test('fails explicitly when the Rust library is missing', () {
    expect(
      () => FfiEngineNative.load(
        EngineLibraryLoader(
          platform: EngineHostPlatform.linux,
          candidates: const ['/nonexistent/librtsp_ffi.so'],
        ),
      ),
      throwsA(
        isA<EngineUnavailableException>().having(
          (e) => e.reason,
          'reason',
          EngineFallbackReason.libraryMissing,
        ),
      ),
    );
  });

  test('grid, focus, resize and paging produce matching decisions', () {
    final run = runParity(
      cameras: cameras(6),
      script: (monitor, async) {
        monitor.resize('cam-1', const Size(320, 180));
        monitor.showPage(0);
        async.elapse(const Duration(seconds: 3));
        monitor.setFocus('cam-2');
        async.elapse(const Duration(seconds: 2));
        monitor.resize('cam-2', const Size(400, 225));
        async.elapse(const Duration(seconds: 2));
        monitor.setFocus(null);
        async.elapse(const Duration(seconds: 2));
        monitor.showPage(1);
        async.elapse(const Duration(seconds: 3));
      },
    );
    expectNoUnexpected(run);
    expectSingleConnection(run);
    expect(run.count(ShadowSide.rust, ShadowAction.open), 6);
    expect(run.count(ShadowSide.legacy, ShadowAction.open), 6);
    expect(run.count(ShadowSide.rust, ShadowAction.ready), 6);
  });

  test('timeout, transient failure and recovery keep the same causes', () {
    final cams = cameras(2);
    final run = runParity(
      cameras: cams,
      script: (monitor, async) {
        cams['cam-1']!.open = OpenMode.hang;
        cams['cam-2']!.open = OpenMode.error;
        monitor.showPage(0);
        async.elapse(const Duration(seconds: 9));
        cams['cam-1']!.open = OpenMode.ok;
        cams['cam-2']!.open = OpenMode.ok;
        async.elapse(const Duration(seconds: 12));
      },
    );
    expectNoUnexpected(run);
    expectSingleConnection(run);
    expect(
      run.count(ShadowSide.rust, ShadowAction.retry, ShadowCause.timeout),
      1,
    );
    expect(
      run.count(ShadowSide.legacy, ShadowAction.retry, ShadowCause.timeout),
      1,
    );
    expect(
      run.count(ShadowSide.rust, ShadowAction.retry, ShadowCause.refused),
      greaterThan(0),
    );
    expect(run.count(ShadowSide.rust, ShadowAction.ready), 2);
  });

  test('decode errors before the first frame only label the timeout', () {
    final cams = cameras(1);
    final run = runParity(
      cameras: cams,
      script: (monitor, async) {
        cams['cam-1']!
          ..open = OpenMode.hang
          ..decodeBeforeTimeout = 'invalid data found sintético';
        monitor.showPage(0);
        async.elapse(const Duration(seconds: 9));
        cams['cam-1']!
          ..open = OpenMode.ok
          ..decodeBeforeTimeout = null;
        async.elapse(const Duration(seconds: 6));
      },
    );
    expectNoUnexpected(run);
    expect(
      run.count(ShadowSide.legacy, ShadowAction.retry, ShadowCause.codec),
      1,
    );
    expect(
      run.count(ShadowSide.rust, ShadowAction.retry, ShadowCause.codec),
      1,
    );
  });

  test('transient decode errors at stream start do not close a session', () {
    final cams = cameras(1);
    final run = runParity(
      cameras: cams,
      script: (monitor, async) {
        cams['cam-1']!.decodeBeforeTimeout = 'non-existing PPS invalid data';
        monitor.showPage(0);
        async.elapse(const Duration(seconds: 6));
      },
    );
    expectNoUnexpected(run);
    expect(run.count(ShadowSide.legacy, ShadowAction.ready), 1);
    expect(run.count(ShadowSide.rust, ShadowAction.ready), 1);
    expect(run.count(ShadowSide.rust, ShadowAction.retry), 0);
  });

  test('end of stream and latency resync close with the same cause', () {
    final cams = cameras(2);
    final run = runParity(
      cameras: cams,
      script: (monitor, async) {
        monitor.showPage(0);
        async.elapse(const Duration(seconds: 3));
        monitor.player('cam-1')!.endOfStream();
        cams['cam-2']!.buffered = 3.5;
        async.elapse(const Duration(seconds: 12));
        cams['cam-2']!.buffered = 0.2;
        async.elapse(const Duration(seconds: 10));
      },
    );
    expectNoUnexpected(run);
    expect(
      run.count(ShadowSide.legacy, ShadowAction.close, ShadowCause.stalled),
      1,
    );
    expect(
      run.count(ShadowSide.rust, ShadowAction.close, ShadowCause.stalled),
      1,
    );
    expect(
      run.count(ShadowSide.legacy, ShadowAction.close, ShadowCause.latency),
      1,
    );
    expect(
      run.count(ShadowSide.rust, ShadowAction.close, ShadowCause.latency),
      1,
    );
  });

  test('HD/SD switch and simple-mode focus close before reopening', () {
    final run = runParity(
      cameras: cameras(4),
      script: (monitor, async) {
        monitor.showPage(0);
        async.elapse(const Duration(seconds: 3));
        monitor.setManual(true);
        async.elapse(const Duration(seconds: 3));
        monitor.setManual(null);
        async.elapse(const Duration(seconds: 3));
        monitor.simpleMode = true;
        monitor.sync();
        async.elapse(const Duration(seconds: 2));
        monitor.setFocus('cam-3');
        async.elapse(const Duration(seconds: 3));
        monitor.setFocus(null);
        async.elapse(const Duration(seconds: 3));
      },
    );
    expectNoUnexpected(run);
    expectSingleConnection(run);
    expect(run.count(ShadowSide.rust, ShadowAction.open, ShadowCause.main), 5);
    expect(
      run.count(ShadowSide.legacy, ShadowAction.open, ShadowCause.main),
      5,
    );
  });

  test('page lifecycle releases and recreates sessions identically', () {
    final run = runParity(
      cameras: cameras(4),
      script: (monitor, async) {
        monitor.showPage(0);
        async.elapse(const Duration(seconds: 3));
        monitor.lifecycle(false);
        async.elapse(const Duration(seconds: 4));
        monitor.lifecycle(true);
        async.elapse(const Duration(seconds: 4));
      },
    );
    expectNoUnexpected(run);
    expectSingleConnection(run);
    expect(run.count(ShadowSide.rust, ShadowAction.open), 8);
  });

  group('failure vectors through both engines', () {
    final doc = jsonDecode(
      File('test/fixtures/engine/rtsp_failure_message.json').readAsStringSync(),
    ) as Map<String, Object?>;
    for (final raw in doc['cases']! as List<Object?>) {
      final vector = raw! as Map<String, Object?>;
      test(vector['id']! as String, () {
        final message = vector['message']! as String;
        final cams = cameras(1);
        final camera = cams['cam-1']!;
        if (vector['failure_kind'] == 'format') {
          camera.prepareFailure = FormatException(message);
        } else {
          camera
            ..open = OpenMode.error
            ..errorMessage = message;
        }
        final run = runParity(
          cameras: cams,
          script: (monitor, async) {
            monitor.showPage(0);
            async.elapse(const Duration(seconds: 9));
          },
        );
        expectNoUnexpected(run, vector['id']! as String);
        final retry = vector['expected_retry_eligible']! as bool;
        final action = retry ? ShadowAction.retry : ShadowAction.fail;
        expect(run.count(ShadowSide.legacy, action), greaterThan(0));
        expect(run.count(ShadowSide.rust, action), greaterThan(0));
        final failure = vector['failure_kind'] == 'format'
            ? FormatException(message)
            : message;
        expect(
          ShadowTrace.isDecodeKind(ShadowTrace.failureKind(failure)),
          vector['failure_kind'] != 'format' &&
              (vector['expected_decode']! as bool),
        );
      });
    }
  });

  group('known divergences are classified as expected', () {
    test('permanent error stays stable after resume in the core', () {
      final cams = cameras(1);
      cams['cam-1']!
        ..open = OpenMode.error
        ..errorMessage = '401 sintético';
      final run = runParity(
        cameras: cams,
        script: (monitor, async) {
          monitor.showPage(0);
          async.elapse(const Duration(seconds: 2));
          monitor.pauseInPlace();
          async.elapse(const Duration(seconds: 2));
          monitor.resumeInPlace();
          async.elapse(const Duration(seconds: 2));
        },
      );
      expectNoUnexpected(run);
      expect(
        run.kinds,
        contains(ShadowDivergenceKind.permanentErrorAfterResume),
      );
      expect(run.count(ShadowSide.legacy, ShadowAction.open), 2);
      expect(run.count(ShadowSide.rust, ShadowAction.open), 1);
    });

    test('health is probed on every sample in the core', () {
      final run = runParity(
        cameras: cameras(1),
        script: (monitor, async) {
          monitor.showPage(0);
          async.elapse(const Duration(seconds: 31));
        },
      );
      expectNoUnexpected(run);
      expect(run.kinds, contains(ShadowDivergenceKind.healthEverySample));
      expect(
        run.count(ShadowSide.rust, ShadowAction.probe),
        greaterThanOrEqualTo(6),
      );
    });

    test('unconfirmed close becomes stuck in the core', () {
      late ShadowDiagnostics diagnostics;
      late Map<int, List<ShadowAttemptTrace>> traces;
      final adapters = <HangingCloseAdapter>[];
      fakeAsync((async) {
        diagnostics = ShadowDiagnostics(capacity: 1024);
        final shadows = parityShadows(
          clock: () => async.elapsed.inMilliseconds,
          diagnostics: diagnostics,
        );
        final owner = Object();
        final engine = createMonitorEngine(
          shadows: shadows,
          shadow: ShadowSessionSpec(
            owner: owner,
            key: 'cam-1',
            mainStream: false,
            bufferMs: 400,
          ),
          legacy: (tap, notify) => LegacyMonitorEngine(
            createPlayback: () {
              final adapter = HangingCloseAdapter();
              adapters.add(adapter);
              return tap(adapter);
            },
            notifyListeners: notify,
            liveTuningEnabled: () => false,
            firstFrameTimeout: const Duration(seconds: 8),
            retryEnabled: true,
            connectionCoordinator: RtspConnectionCoordinator(
              spacing: Duration.zero,
            ),
            connectionPriority: 0,
          ),
          notifyListeners: () {},
        );
        unawaited(engine.start());
        async.elapse(const Duration(seconds: 14));
        final hub = shadows.monitorOf(owner)!;
        hub.flush();
        traces = hub.traces;
      });
      expect(adapters, hasLength(1));
      final kinds = diagnostics.recent.map((d) => d.kind).toSet();
      expect(diagnostics.unexpected, 0, reason: '${diagnostics.recent}');
      expect(kinds, contains(ShadowDivergenceKind.closeWithoutConfirmation));
      expect(
        traces[1]!.first.rust.map((d) => d.action),
        containsAllInOrder([
          ShadowAction.open,
          ShadowAction.close,
          ShadowAction.retry,
          ShadowAction.stuck,
        ]),
      );
    });

    test('aging, queue cap and typed fit errors map to their classes', () {
      const open = ShadowDecision(
        session: 1,
        attempt: 0,
        action: ShadowAction.open,
        cause: ShadowCause.sub,
      );
      const native = ShadowDecision(
        session: 1,
        attempt: 0,
        action: ShadowAction.texture,
        cause: ShadowCause.native,
      );
      expect(
        ShadowTrace.classify(
          action: ShadowAction.open,
          legacy: open,
          rust: open,
          hints: const ShadowHints(agedAdmission: true),
        ),
        ShadowDivergenceKind.queueAging,
      );
      expect(
        ShadowTrace.classify(
          action: ShadowAction.open,
          legacy: open,
          rust: null,
          hints: const ShadowHints(queueSaturated: true),
        ),
        ShadowDivergenceKind.queueCap,
      );
      expect(
        ShadowTrace.classify(
          action: ShadowAction.texture,
          legacy: null,
          rust: native,
          hints: const ShadowHints(fitError: true),
        ),
        ShadowDivergenceKind.fitTypedError,
      );
      expect(
        ShadowTrace.classify(
          action: ShadowAction.open,
          legacy: open,
          rust: null,
        ),
        ShadowDivergenceKind.unexpected,
      );
      for (final kind in ShadowDivergenceKind.values) {
        expect(kind.reason, isNotEmpty);
        expect(kind.classified, kind != ShadowDivergenceKind.unexpected);
        expect(kind.expected && kind.registered, isFalse);
      }
    });

    test('explicit retry after a permanent error is a registered finding', () {
      final cams = cameras(1);
      cams['cam-1']!
        ..open = OpenMode.error
        ..errorMessage = '401 sintético';
      final run = runParity(
        cameras: cams,
        script: (monitor, async) {
          monitor.showPage(0);
          async.elapse(const Duration(seconds: 2));
          cams['cam-1']!.errorMessage = 'connection refused sintético';
          monitor.retry('cam-1');
          async.elapse(const Duration(seconds: 1));
        },
      );
      expectNoUnexpected(run);
      final finding = run.divergences.singleWhere(
        (d) => d.kind == ShadowDivergenceKind.failureCountAfterExplicitRetry,
      );
      expect(
        finding.legacy!.deadlineMs,
        greaterThan(finding.rust!.deadlineMs!),
      );
      expect(finding.kind.registered, isTrue);
      expect(finding.kind.expected, isFalse);
    });

    test('tiny video resolves to native texture on both sides', () {
      final cams = cameras(1);
      cams['cam-1']!
        ..width = 32
        ..height = 32;
      final run = runParity(
        cameras: cams,
        script: (monitor, async) {
          monitor.resize('cam-1', const Size(16, 16));
          monitor.showPage(0);
          async.elapse(const Duration(seconds: 2));
          monitor.resize('cam-1', const Size(24, 20));
          async.elapse(const Duration(seconds: 2));
        },
      );
      expectNoUnexpected(run);
      expect(
        run.count(ShadowSide.legacy, ShadowAction.texture, ShadowCause.sized),
        0,
      );
      expect(
        run.count(ShadowSide.rust, ShadowAction.texture, ShadowCause.sized),
        0,
      );
    });

    test('largest grid stays below the core queue cap', () {
      final run = runParity(
        cameras: cameras(EngineLimits.maxSlots),
        pageSize: EngineLimits.maxSlots,
        script: (monitor, async) {
          monitor.showPage(0);
          async.elapse(const Duration(seconds: 60));
        },
      );
      expectNoUnexpected(run);
      expectSingleConnection(run);
      expect(
        run.count(ShadowSide.rust, ShadowAction.ready),
        EngineLimits.maxSlots,
      );
      expect(run.kinds, isNot(contains(ShadowDivergenceKind.queueCap)));
    });

    test('timer phase skew is strictly bounded and never hides real bugs', () {
      ShadowAttemptTrace attempt({
        required List<ShadowDecision> legacy,
        required List<ShadowDecision> rust,
      }) => ShadowAttemptTrace()
        ..legacy.addAll(legacy)
        ..rust.addAll(rust);

      final timeoutSkew = ShadowTrace.compareAttempt(
        session: 1,
        attempt: 0,
        trace: attempt(
          legacy: const [
            ShadowDecision(
              session: 1,
              attempt: 0,
              action: ShadowAction.open,
              cause: ShadowCause.sub,
              atMs: 1000,
            ),
            ShadowDecision(
              session: 1,
              attempt: 0,
              action: ShadowAction.close,
              cause: ShadowCause.timeout,
              atMs: 9000,
            ),
            ShadowDecision(
              session: 1,
              attempt: 0,
              action: ShadowAction.retry,
              cause: ShadowCause.timeout,
              deadlineMs: 2000,
              atMs: 9000,
            ),
          ],
          rust: const [
            ShadowDecision(
              session: 1,
              attempt: 0,
              action: ShadowAction.open,
              cause: ShadowCause.sub,
              atMs: 1360,
            ),
            ShadowDecision(
              session: 1,
              attempt: 0,
              action: ShadowAction.close,
              cause: ShadowCause.intent,
              atMs: 9200,
            ),
          ],
        ),
      );
      expect(timeoutSkew.map((d) => d.kind).toSet(), {
        ShadowDivergenceKind.timerPhaseSkew,
      });

      final sameOpenTime = ShadowTrace.compareAttempt(
        session: 1,
        attempt: 0,
        trace: attempt(
          legacy: const [
            ShadowDecision(
              session: 1,
              attempt: 0,
              action: ShadowAction.open,
              cause: ShadowCause.sub,
              atMs: 1000,
            ),
            ShadowDecision(
              session: 1,
              attempt: 0,
              action: ShadowAction.close,
              cause: ShadowCause.timeout,
              atMs: 9000,
            ),
          ],
          rust: const [
            ShadowDecision(
              session: 1,
              attempt: 0,
              action: ShadowAction.open,
              cause: ShadowCause.sub,
              atMs: 1000,
            ),
            ShadowDecision(
              session: 1,
              attempt: 0,
              action: ShadowAction.close,
              cause: ShadowCause.intent,
              atMs: 9200,
            ),
          ],
        ),
      );
      expect(sameOpenTime.single.kind, ShadowDivergenceKind.unexpected);

      final refusedNotTimer = ShadowTrace.compareAttempt(
        session: 1,
        attempt: 0,
        trace: attempt(
          legacy: const [
            ShadowDecision(
              session: 1,
              attempt: 0,
              action: ShadowAction.open,
              cause: ShadowCause.sub,
              atMs: 1000,
            ),
            ShadowDecision(
              session: 1,
              attempt: 0,
              action: ShadowAction.close,
              cause: ShadowCause.refused,
              atMs: 1100,
            ),
          ],
          rust: const [
            ShadowDecision(
              session: 1,
              attempt: 0,
              action: ShadowAction.open,
              cause: ShadowCause.sub,
              atMs: 1360,
            ),
            ShadowDecision(
              session: 1,
              attempt: 0,
              action: ShadowAction.close,
              cause: ShadowCause.intent,
              atMs: 1400,
            ),
          ],
        ),
      );
      expect(refusedNotTimer.single.kind, ShadowDivergenceKind.unexpected);

      final outOfWindow = ShadowTrace.compareAttempt(
        session: 1,
        attempt: 0,
        trace: attempt(
          legacy: const [
            ShadowDecision(
              session: 1,
              attempt: 0,
              action: ShadowAction.open,
              cause: ShadowCause.sub,
              atMs: 1000,
            ),
            ShadowDecision(
              session: 1,
              attempt: 0,
              action: ShadowAction.close,
              cause: ShadowCause.stalled,
              atMs: 10000,
            ),
          ],
          rust: const [
            ShadowDecision(
              session: 1,
              attempt: 0,
              action: ShadowAction.open,
              cause: ShadowCause.sub,
              atMs: 1360,
            ),
            ShadowDecision(
              session: 1,
              attempt: 0,
              action: ShadowAction.close,
              cause: ShadowCause.intent,
              atMs: 16000,
            ),
          ],
        ),
      );
      expect(outOfWindow.single.kind, ShadowDivergenceKind.unexpected);
    });
  });

  group('buffer policy vectors through both engines', () {
    final doc = jsonDecode(
      File('test/fixtures/engine/rtsp_buffer_policy.json').readAsStringSync(),
    ) as Map<String, Object?>;
    for (final raw in doc['cases']! as List<Object?>) {
      final vector = raw! as Map<String, Object?>;
      test(vector['id']! as String, () {
        final targetMs = vector['target_ms']! as int;
        final mainStream = vector['main_stream']! as bool;
        final expectedBytes = vector['expected_bytes']! as int;
        final run = runParity(
          cameras: cameras(1, hasSub: !mainStream),
          bufferMs: targetMs,
          script: (monitor, async) {
            monitor.showPage(0);
            async.elapse(const Duration(seconds: 2));
          },
        );
        expectNoUnexpected(run, vector['id']! as String);
        final rustOpen = run
            .side(ShadowSide.rust)
            .firstWhere((d) => d.action == ShadowAction.open);
        final legacyOpen = run
            .side(ShadowSide.legacy)
            .firstWhere((d) => d.action == ShadowAction.open);
        expect(rustOpen.value, expectedBytes);
        expect(legacyOpen.value, expectedBytes);
      });
    }
  });

  group('render size vectors through both engines', () {
    final doc = jsonDecode(
      File('test/fixtures/engine/rtsp_render_size.json').readAsStringSync(),
    ) as Map<String, Object?>;
    for (final raw in doc['cases']! as List<Object?>) {
      final vector = raw! as Map<String, Object?>;
      if (vector['op'] != 'fit') continue;
      final videoWidth = vector['video_width']! as int;
      final videoHeight = vector['video_height']! as int;
      final boxWidth = (vector['box_width']! as num).toDouble();
      final boxHeight = (vector['box_height']! as num).toDouble();
      if (videoWidth <= 0 ||
          videoHeight <= 0 ||
          boxWidth <= 0 ||
          boxHeight <= 0) {
        continue;
      }
      test(vector['id']! as String, () {
        final cams = cameras(1);
        cams['cam-1']!
          ..width = videoWidth
          ..height = videoHeight;
        final run = runParity(
          cameras: cams,
          script: (monitor, async) {
            monitor.resize('cam-1', Size(boxWidth, boxHeight));
            monitor.showPage(0);
            async.elapse(const Duration(seconds: 2));
          },
        );
        expectNoUnexpected(run, vector['id']! as String);
        final expected = vector['expected'] as Map<String, Object?>?;
        final rustTextures = run
            .side(ShadowSide.rust)
            .where((d) => d.action == ShadowAction.texture)
            .toList();
        if (expected == null) {
          expect(
            rustTextures.where((d) => d.cause == ShadowCause.sized),
            isEmpty,
          );
        } else {
          expect(rustTextures, isNotEmpty);
          expect(rustTextures.last.width, expected['width']);
          expect(rustTextures.last.height, expected['height']);
        }
      });
    }
  });

  test('the mirror adds no player effect', () {
    void script(ParityMonitor monitor, FakeAsync async) {
      monitor.resize('cam-2', const Size(320, 180));
      monitor.showPage(0);
      async.elapse(const Duration(seconds: 3));
      monitor.setFocus('cam-1');
      async.elapse(const Duration(seconds: 2));
      monitor.setManual(true);
      async.elapse(const Duration(seconds: 3));
      monitor.showPage(1);
      async.elapse(const Duration(seconds: 3));
    }

    final legacy = runParity(
      cameras: cameras(6),
      shadow: false,
      script: script,
    );
    final shadow = runParity(cameras: cameras(6), script: script);
    expect(shadow.monitor.log.entries, legacy.monitor.log.entries);
    expect(shadow.monitor.log.screenshots, 0);
    expect(
      shadow.count(ShadowSide.legacy, ShadowAction.open),
      shadow.monitor.players.values.fold<int>(
        0,
        (sum, list) => sum + list.length,
      ),
    );
    expectNoUnexpected(shadow);
  });

  test('100 random cycles keep one connection per camera', () {
    final seed =
        int.tryParse(Platform.environment['RTSP_PARITY_SEED'] ?? '') ??
        20261220;
    final random = Random(seed);
    final summary = <String, int>{};
    var unexpected = <ShadowDivergence>[];
    var legacyOpens = 0;
    var rustOpens = 0;
    for (var cycle = 0; cycle < 100; cycle++) {
      final cycleSeed = random.nextInt(1 << 30);
      final run = runParity(
        cameras: cameras(6, hasSub: cycle.isEven),
        jitterSeed: cycleSeed,
        script: (monitor, async) =>
            randomCycle(monitor, async, Random(cycleSeed)),
      );
      expectSingleConnection(run);
      expect(run.monitor.log.screenshots, 0);
      expect(
        run.diagnostics.ignoredFacts,
        0,
        reason: 'seed $seed cycle $cycle',
      );
      expect(
        run.count(ShadowSide.legacy, ShadowAction.open),
        run.monitor.players.values.fold<int>(
          0,
          (sum, list) => sum + list.length,
        ),
      );
      legacyOpens += run.count(ShadowSide.legacy, ShadowAction.open);
      rustOpens += run.count(ShadowSide.rust, ShadowAction.open);
      for (final d in run.divergences) {
        summary.update(d.kind.name, (v) => v + 1, ifAbsent: () => 1);
      }
      unexpected = [...unexpected, for (final d in run.unexpected) d];
      if (run.unexpected.isNotEmpty) {
        writeEvidence('ciclo-$cycle-seed-$cycleSeed.json', {
          'seed': seed,
          'cycle_seed': cycleSeed,
          'divergences': [for (final d in run.unexpected) d.toJson()],
          'traces': {
            for (final e in run.traces.entries)
              '${e.key}': [
                for (final t in e.value)
                  {
                    'legacy': [for (final d in t.legacy) d.toJson()],
                    'rust': [for (final d in t.rust) d.toJson()],
                  },
              ],
          },
        });
      }
    }
    writeEvidence('ciclos.json', {
      'seed': seed,
      'cycles': 100,
      'legacy_opens': legacyOpens,
      'rust_opens': rustOpens,
      'divergences': summary,
      'unexpected': unexpected.length,
    });
    expect(
      unexpected,
      isEmpty,
      reason:
          'seed $seed: ${unexpected.take(5).map((d) => jsonEncode(d.toJson())).join('\n')}',
    );
  });

  test('measures serialization and queue cost for 1, 4, 9 and 16 sessions', () {
    const gridSizes = [1, 4, 9, 16];
    const measuredRuns = 5;
    final report = <String, Object?>{};

    void workload(ParityMonitor monitor, FakeAsync async, int count) {
      monitor.showPage(0);
      async.elapse(const Duration(seconds: 6));
      for (var index = 1; index <= count; index++) {
        monitor.resize('cam-$index', const Size(320, 180));
      }
      async.elapse(const Duration(seconds: 6));
      monitor.setFocus('cam-1');
      async.elapse(const Duration(seconds: 12));
      monitor.resize('cam-1', const Size(640, 360));
      async.elapse(const Duration(seconds: 12));
      monitor.setFocus(null);
      async.elapse(const Duration(seconds: 12));
      monitor.lifecycle(false);
      async.elapse(const Duration(seconds: 3));
      monitor.lifecycle(true);
      async.elapse(const Duration(seconds: 12));
    }

    int percentile(List<int> sorted, double fraction) {
      if (sorted.isEmpty) return 0;
      final index = ((sorted.length - 1) * fraction).ceil().clamp(
        0,
        sorted.length - 1,
      );
      return sorted[index];
    }

    for (final count in gridSizes) {
      runParity(
        cameras: cameras(count),
        pageSize: count,
        script: (monitor, async) => workload(monitor, async, count),
      );
      final queueUs = <int>[];
      final encodeUs = <int>[];
      final ffiUs = <int>[];
      final totalUs = <int>[];
      var batches = 0;
      var events = 0;
      var maxQueueDepth = 0;
      var maxBatchBytes = 0;
      for (var round = 0; round < measuredRuns; round++) {
        final run = runParity(
          cameras: cameras(count),
          pageSize: count,
          script: (monitor, async) => workload(monitor, async, count),
        );
        expectNoUnexpected(run, 'sessions=$count round=$round');
        expectSingleConnection(run);
        expect(run.monitor.log.screenshots, 0);
        for (final bridge in run.bridges) {
          if (bridge.maxQueueDepth > maxQueueDepth) {
            maxQueueDepth = bridge.maxQueueDepth;
          }
          for (final cost in bridge.costs) {
            batches++;
            events += cost.events;
            if (cost.payloadBytes > maxBatchBytes) {
              maxBatchBytes = cost.payloadBytes;
            }
            queueUs.add(cost.queueMicros);
            encodeUs.add(cost.encodeMicros);
            ffiUs.add(cost.ffiMicros);
            totalUs.add(cost.totalMicros);
          }
        }
      }
      queueUs.sort();
      encodeUs.sort();
      ffiUs.sort();
      totalUs.sort();
      expect(batches, greaterThan(0));
      expect(maxBatchBytes, lessThanOrEqualTo(EngineLimits.maxBatchBytes));
      expect(maxQueueDepth, lessThanOrEqualTo(EngineLimits.pendingEvents));
      report['$count'] = {
        'sessions': count,
        'runs': measuredRuns,
        'batches_per_run': (batches / measuredRuns).round(),
        'events_per_run': (events / measuredRuns).round(),
        'max_queue_depth': maxQueueDepth,
        'max_batch_bytes': maxBatchBytes,
        'queue_us_p50': percentile(queueUs, 0.50),
        'queue_us_p95': percentile(queueUs, 0.95),
        'queue_us_max': queueUs.last,
        'encode_us_p50': percentile(encodeUs, 0.50),
        'encode_us_p95': percentile(encodeUs, 0.95),
        'encode_us_max': encodeUs.last,
        'ffi_us_p50': percentile(ffiUs, 0.50),
        'ffi_us_p95': percentile(ffiUs, 0.95),
        'ffi_us_max': ffiUs.last,
        'total_us_p50': percentile(totalUs, 0.50),
        'total_us_p95': percentile(totalUs, 0.95),
        'total_us_max': totalUs.last,
      };
    }
    writeEvidence('custos.json', report);
  });

  group('counterproof regressions stay prevented permanently', () {
    test('bounds attempts, targets, logicals and drops sources while another camera stays active', () {
      fakeAsync((async) {
        final diagnostics = ShadowDiagnostics(capacity: 1024);
        final shadows = parityShadows(
          clock: () => async.elapsed.inMilliseconds,
          diagnostics: diagnostics,
        );
        final cams = {
          'cam-1': ParityCamera('cam-1'),
          'cam-2': ParityCamera('cam-2')
            ..open = OpenMode.error
            ..errorMessage = 'connection refused sintético',
          for (var index = 3; index <= 12; index++)
            'cam-$index': ParityCamera('cam-$index'),
        };
        final monitor = ParityMonitor(
          cameras: cams,
          shadows: shadows,
          pageSize: 4,
        );
        monitor.page = ['cam-1', 'cam-3', 'cam-4', 'cam-5'];
        monitor.sync();
        async.elapse(const Duration(seconds: 3));
        monitor.page = ['cam-1', 'cam-6', 'cam-7', 'cam-8'];
        monitor.sync();
        async.elapse(const Duration(seconds: 3));
        monitor.page = ['cam-1', 'cam-9', 'cam-10', 'cam-11'];
        monitor.sync();
        async.elapse(const Duration(seconds: 3));
        monitor.page = ['cam-1', 'cam-2'];
        monitor.sync();
        for (var i = 0; i < 10; i++) {
          async.elapse(const Duration(seconds: 15));
        }
        final hub = monitor.shadow!;
        expect(hub.running, isTrue);
        expect(monitor.players['cam-2']!.length, greaterThanOrEqualTo(6));
        expect(
          hub.traces.values.every(
            (list) => list.length <= ShadowMonitor.maxRetainedAttempts,
          ),
          isTrue,
        );
        expect(
          hub.retainedAttempts,
          lessThanOrEqualTo(ShadowMonitor.maxRetainedAttempts * 2),
        );
        expect(
          hub.retainedTargets,
          lessThanOrEqualTo(ShadowMonitor.maxRetainedAttempts * 2),
        );
        expect(hub.retainedLogicals, 2);
        expect(hub.retainedSources, lessThanOrEqualTo(1));
        expect(hub.retainedPendingFacts, 0);
        expect(diagnostics.unexpected, 0);
        expect(diagnostics.ignoredFacts, 0);
        monitor.disposeAll();
        async.elapse(const Duration(seconds: 20));
        expect(hub.retainedAttempts, 0);
        expect(hub.retainedTargets, 0);
        expect(hub.retainedLogicals, 0);
        expect(hub.retainedSources, 0);
        expect(hub.retainedPendingFacts, 0);
        expect(diagnostics.unexpected, 0);
      });
    });

    test('bridge fallback tears down completely and records zero unexpected divergences', () {
      fakeAsync((async) {
        final diagnostics = ShadowDiagnostics(capacity: 1024);
        final shadows = ShadowMonitors(
          bridgeFactory: (_) =>
              UnavailableEngineBridge(EngineFallbackReason.libraryMissing),
          clock: () => async.elapsed.inMilliseconds,
          diagnostics: diagnostics,
        );
        final cams = {'cam-1': ParityCamera('cam-1')};
        final monitor = ParityMonitor(cameras: cams, shadows: shadows);
        monitor.showPage(0);
        async.elapse(const Duration(seconds: 3));
        final hub = monitor.shadow!;
        expect(hub.running, isFalse);
        expect(diagnostics.fallback, EngineFallbackReason.libraryMissing);
        expect(hub.traces, isEmpty);
        expect(hub.retainedAttempts, 0);
        expect(hub.retainedTargets, 0);
        expect(hub.retainedLogicals, 0);
        expect(hub.retainedSources, 0);
        expect(hub.retainedPendingFacts, 0);
        monitor.disposeAll();
        async.elapse(const Duration(seconds: 1));
        expect(diagnostics.unexpected, 0);
        expect(hub.traces, isEmpty);
        unawaited(hub.shutdown());
        async.elapse(const Duration(seconds: 10));
        expect(diagnostics.unexpected, 0);
      });
    });

    testWidgets('bridge fallback removes lifecycle observer idempotently', (
      tester,
    ) async {
      final diagnostics = ShadowDiagnostics(capacity: 1024);
      final shadows = ShadowMonitors(
        bridgeFactory: (_) =>
            UnavailableEngineBridge(EngineFallbackReason.libraryMissing),
        clock: () => 0,
        diagnostics: diagnostics,
        observeLifecycle: true,
      );
      final owner = Object();
      final link = shadows.link(
        ShadowSessionSpec(
          owner: owner,
          key: 'cam-1',
          mainStream: false,
          bufferMs: 400,
        ),
      );
      final hub = shadows.monitorOf(owner)!;
      await tester.pump();
      expect(hub.running, isFalse);
      expect(hub.observingLifecycle, isFalse);
      expect(diagnostics.fallback, EngineFallbackReason.libraryMissing);
      link.desire(true);
      link.release();
      await hub.shutdown();
      expect(diagnostics.unexpected, 0);
    });

    test('reused generation across reopens is reported as unexpected', () {
      fakeAsync((async) {
        final diagnostics = ShadowDiagnostics(capacity: 1024);
        var openCount = 0;
        final realGenByOp = <EngineId, EngineId>{};
        EngineTarget restore(EngineTarget t) => EngineTarget(
          session: t.session,
          generation: realGenByOp[t.op] ?? t.generation,
          op: t.op,
        );
        final shadows = ShadowMonitors(
          bridgeFactory: (clock) {
            final raw = SyncEngineBridge(clock: clock);
            return _InterceptingBridge(
              raw,
              (output) {
                final rewritten = <EngineEffect>[];
                for (final fx in output.effects) {
                  if (fx is OpenEffect) {
                    openCount++;
                    realGenByOp[fx.target.op] = fx.target.generation;
                    rewritten.add(
                      OpenEffect(
                        EngineTarget(
                          session: fx.target.session,
                          generation: EngineId.of(1),
                          op: fx.target.op,
                        ),
                        source: fx.source,
                        revision: fx.revision,
                        stream: fx.stream,
                        options: fx.options,
                        deadlineMs: fx.deadlineMs,
                      ),
                    );
                  } else if (fx is CloseEffect) {
                    realGenByOp[fx.target.op] = fx.target.generation;
                    rewritten.add(
                      CloseEffect(
                        EngineTarget(
                          session: fx.target.session,
                          generation: EngineId.of(1),
                          op: fx.target.op,
                        ),
                      ),
                    );
                  } else if (fx is SetDecodeBudgetEffect) {
                    realGenByOp[fx.target.op] = fx.target.generation;
                    rewritten.add(
                      SetDecodeBudgetEffect(
                        EngineTarget(
                          session: fx.target.session,
                          generation: EngineId.of(1),
                          op: fx.target.op,
                        ),
                        fx.skipFrame,
                      ),
                    );
                  } else if (fx is SetTextureSizeEffect) {
                    realGenByOp[fx.target.op] = fx.target.generation;
                    rewritten.add(
                      SetTextureSizeEffect(
                        EngineTarget(
                          session: fx.target.session,
                          generation: EngineId.of(1),
                          op: fx.target.op,
                        ),
                        fx.size,
                      ),
                    );
                  } else if (fx is ProbeHealthEffect) {
                    realGenByOp[fx.target.op] = fx.target.generation;
                    rewritten.add(
                      ProbeHealthEffect(
                        EngineTarget(
                          session: fx.target.session,
                          generation: EngineId.of(1),
                          op: fx.target.op,
                        ),
                      ),
                    );
                  } else if (fx is PublishStateEffect) {
                    rewritten.add(
                      PublishStateEffect(
                        sessions: [
                          for (final s in fx.sessions)
                            EngineSessionView(
                              session: s.session,
                              source: s.source,
                              generation: EngineId.of(1),
                              status: s.status,
                              ready: s.ready,
                              frameSignal: s.frameSignal,
                              stream: s.stream,
                              failure: s.failure,
                              failures: s.failures,
                              reconnects: s.reconnects,
                              retryAtMs: s.retryAtMs,
                            ),
                        ],
                        pendingOpens: fx.pendingOpens,
                        recovery: fx.recovery,
                      ),
                    );
                  } else {
                    rewritten.add(fx);
                  }
                }
                return EngineStepOutput(
                  seq: output.seq,
                  effects: rewritten,
                  nextDueMs: output.nextDueMs,
                );
              },
              transformInput: (ev) => switch (ev) {
                OpenedEvent(:final target) => OpenedEvent(restore(target)),
                FirstFrameEvent(
                  :final target,
                  :final width,
                  :final height,
                  :final rectWidth,
                  :final rectHeight,
                ) =>
                  FirstFrameEvent(
                    restore(target),
                    width: width,
                    height: height,
                    rectWidth: rectWidth,
                    rectHeight: rectHeight,
                  ),
                SampleEvent(
                  :final target,
                  :final positionMs,
                  :final playing,
                  :final buffering,
                  :final videoPtsMs,
                  :final inputBytesPerSecond,
                  :final endOfStream,
                  :final bufferedMs,
                ) =>
                  SampleEvent(
                    restore(target),
                    positionMs: positionMs,
                    playing: playing,
                    buffering: buffering,
                    videoPtsMs: videoPtsMs,
                    inputBytesPerSecond: inputBytesPerSecond,
                    endOfStream: endOfStream,
                    bufferedMs: bufferedMs,
                  ),
                FailureEvent(:final target, :final kind) => FailureEvent(
                  restore(target),
                  kind,
                ),
                EffectResultEvent(:final target, :final outcome) =>
                  EffectResultEvent(restore(target), outcome),
                ClosedEvent(:final target) => ClosedEvent(restore(target)),
                _ => ev,
              },
            );
          },
          clock: () => async.elapsed.inMilliseconds,
          diagnostics: diagnostics,
        );
        final cams = {'cam-1': ParityCamera('cam-1')};
        final monitor = ParityMonitor(cameras: cams, shadows: shadows);
        monitor.showPage(0);
        async.elapse(const Duration(seconds: 2));
        monitor.setManual(true);
        async.elapse(const Duration(seconds: 2));
        monitor.disposeAll();
        async.elapse(const Duration(seconds: 10));
        expect(openCount, 2);
        expect(diagnostics.unexpected, greaterThan(0));
      });
    });

    test('duplicate CloseEffect is reported as unexpected', () {
      fakeAsync((async) {
        final diagnostics = ShadowDiagnostics(capacity: 1024);
        var duplicatedClose = false;
        final shadows = ShadowMonitors(
          bridgeFactory: (clock) {
            final raw = SyncEngineBridge(clock: clock);
            return _InterceptingBridge(raw, (output) {
              final rewritten = <EngineEffect>[];
              for (final fx in output.effects) {
                rewritten.add(fx);
                if (fx is CloseEffect && !duplicatedClose) {
                  duplicatedClose = true;
                  rewritten.add(fx);
                }
              }
              return EngineStepOutput(
                seq: output.seq,
                effects: rewritten,
                nextDueMs: output.nextDueMs,
              );
            });
          },
          clock: () => async.elapsed.inMilliseconds,
          diagnostics: diagnostics,
        );
        final cams = {'cam-1': ParityCamera('cam-1')};
        final monitor = ParityMonitor(cameras: cams, shadows: shadows);
        monitor.showPage(0);
        async.elapse(const Duration(seconds: 2));
        monitor.disposeAll();
        async.elapse(const Duration(seconds: 10));
        expect(duplicatedClose, isTrue);
        expect(diagnostics.unexpected, greaterThan(0));
        expect(
          diagnostics.recent.any(
            (d) =>
                d.kind == ShadowDivergenceKind.unexpected &&
                d.action == ShadowAction.close &&
                d.rustCount == 2,
          ),
          isTrue,
        );
      });
    });

    test('unknown-generation effect is reported as unexpected', () {
      fakeAsync((async) {
        final diagnostics = ShadowDiagnostics(capacity: 1024);
        var injectedWrongGen = false;
        final shadows = ShadowMonitors(
          bridgeFactory: (clock) {
            final raw = SyncEngineBridge(clock: clock);
            return _InterceptingBridge(raw, (output) {
              final rewritten = <EngineEffect>[];
              for (final fx in output.effects) {
                rewritten.add(fx);
                if (fx is OpenEffect && !injectedWrongGen) {
                  injectedWrongGen = true;
                  rewritten.add(
                    SetTextureSizeEffect(
                      EngineTarget(
                        session: fx.target.session,
                        generation: EngineId.of(999),
                        op: EngineId.of(999),
                      ),
                      const EngineTextureSize(640, 360),
                    ),
                  );
                }
              }
              return EngineStepOutput(
                seq: output.seq,
                effects: rewritten,
                nextDueMs: output.nextDueMs,
              );
            });
          },
          clock: () => async.elapsed.inMilliseconds,
          diagnostics: diagnostics,
        );
        final cams = {'cam-1': ParityCamera('cam-1')};
        final monitor = ParityMonitor(cameras: cams, shadows: shadows);
        monitor.showPage(0);
        async.elapse(const Duration(seconds: 2));
        monitor.disposeAll();
        async.elapse(const Duration(seconds: 10));
        expect(injectedWrongGen, isTrue);
        expect(diagnostics.ignoredFacts, greaterThanOrEqualTo(1));
        expect(diagnostics.unexpected, greaterThan(0));
      });
    });

    test('dropped retry over 60 seconds is reported as unexpected', () {
      final previous = ShadowAttemptTrace()
        ..legacy.addAll(const [
          ShadowDecision(
            session: 1,
            attempt: 0,
            action: ShadowAction.open,
            cause: ShadowCause.sub,
            atMs: 0,
          ),
          ShadowDecision(
            session: 1,
            attempt: 0,
            action: ShadowAction.close,
            cause: ShadowCause.refused,
            atMs: 1000,
          ),
          ShadowDecision(
            session: 1,
            attempt: 0,
            action: ShadowAction.retry,
            cause: ShadowCause.refused,
            deadlineMs: 2000,
            atMs: 1000,
          ),
        ])
        ..rust.addAll(const [
          ShadowDecision(
            session: 1,
            attempt: 0,
            action: ShadowAction.open,
            cause: ShadowCause.sub,
            atMs: 0,
          ),
          ShadowDecision(
            session: 1,
            attempt: 0,
            action: ShadowAction.close,
            cause: ShadowCause.refused,
            atMs: 1000,
          ),
          ShadowDecision(
            session: 1,
            attempt: 0,
            action: ShadowAction.retry,
            cause: ShadowCause.refused,
            deadlineMs: 2000,
            atMs: 1000,
          ),
        ]);
      final missingRust60s = ShadowAttemptTrace()
        ..legacy.addAll(const [
          ShadowDecision(
            session: 1,
            attempt: 1,
            action: ShadowAction.open,
            cause: ShadowCause.sub,
            atMs: 3100,
          ),
          ShadowDecision(
            session: 1,
            attempt: 1,
            action: ShadowAction.ready,
            atMs: 3200,
          ),
          ShadowDecision(
            session: 1,
            attempt: 1,
            action: ShadowAction.close,
            cause: ShadowCause.intent,
            atMs: 63200,
          ),
        ]);
      final divs = ShadowTrace.compareAttempt(
        session: 1,
        attempt: 1,
        trace: missingRust60s,
        history: [previous],
      );
      expect(divs, isNotEmpty);
      expect(divs.where((d) => !d.kind.classified), isNotEmpty);
      expect(divs.map((d) => d.kind).toSet(), {
        ShadowDivergenceKind.unexpected,
      });
    });

    test('duplicate OpenEffect on retry is reported as unexpected', () {
      fakeAsync((async) {
        final diagnostics = ShadowDiagnostics(capacity: 1024);
        var opensSeen = 0;
        var duplicated = false;
        final shadows = ShadowMonitors(
          bridgeFactory: (clock) {
            final raw = SyncEngineBridge(clock: clock);
            return _InterceptingBridge(raw, (output) {
              final rewritten = <EngineEffect>[];
              for (final fx in output.effects) {
                if (fx is OpenEffect) {
                  opensSeen++;
                  if (opensSeen == 2 && !duplicated) {
                    duplicated = true;
                    rewritten.add(
                      OpenEffect(
                        EngineTarget(
                          session: fx.target.session,
                          generation: EngineId.of(99),
                          op: EngineId.of(99),
                        ),
                        source: fx.source,
                        revision: fx.revision,
                        stream: fx.stream,
                        options: fx.options,
                        deadlineMs: fx.deadlineMs,
                      ),
                    );
                  }
                }
                rewritten.add(fx);
              }
              return EngineStepOutput(
                seq: output.seq,
                effects: rewritten,
                nextDueMs: output.nextDueMs,
              );
            });
          },
          clock: () => async.elapsed.inMilliseconds,
          diagnostics: diagnostics,
        );
        final cams = {
          'cam-1': ParityCamera('cam-1')
            ..open = OpenMode.error
            ..errorMessage = 'connection refused sintético',
        };
        final monitor = ParityMonitor(cameras: cams, shadows: shadows);
        monitor.showPage(0);
        async.elapse(const Duration(milliseconds: 500));
        cams['cam-1']!.open = OpenMode.ok;
        async.elapse(const Duration(seconds: 6));
        monitor.disposeAll();
        async.elapse(const Duration(seconds: 10));
        expect(duplicated, isTrue);
        expect(diagnostics.unexpected, greaterThan(0));
      });
    });

    test('queueAging, failureCountAfterExplicitRetry and timerPhaseSkew reject injected bugs', () {
      final openWrong = ShadowTrace.compareAttempt(
        session: 1,
        attempt: 0,
        trace: ShadowAttemptTrace()
          ..hints = const ShadowHints(agedAdmission: true)
          ..legacy.add(
            const ShadowDecision(
              session: 1,
              attempt: 0,
              action: ShadowAction.open,
              cause: ShadowCause.main,
              deadlineMs: 8000,
              value: 4000000,
            ),
          )
          ..rust.add(
            const ShadowDecision(
              session: 1,
              attempt: 0,
              action: ShadowAction.open,
              cause: ShadowCause.sub,
              deadlineMs: 100,
              value: 0,
            ),
          ),
      );
      expect(openWrong.single.kind, ShadowDivergenceKind.unexpected);

      final prevFail = ShadowAttemptTrace()
        ..legacy.add(
          const ShadowDecision(
            session: 1,
            attempt: 0,
            action: ShadowAction.fail,
            cause: ShadowCause.authentication,
          ),
        )
        ..rust.add(
          const ShadowDecision(
            session: 1,
            attempt: 0,
            action: ShadowAction.fail,
            cause: ShadowCause.authentication,
          ),
        );
      final retryWrong = ShadowTrace.compareAttempt(
        session: 1,
        attempt: 1,
        history: [prevFail],
        trace: ShadowAttemptTrace()
          ..legacy.add(
            const ShadowDecision(
              session: 1,
              attempt: 1,
              action: ShadowAction.retry,
              cause: ShadowCause.refused,
              deadlineMs: 3400,
            ),
          )
          ..rust.add(
            const ShadowDecision(
              session: 1,
              attempt: 1,
              action: ShadowAction.retry,
              cause: ShadowCause.refused,
              deadlineMs: 30000,
            ),
          ),
      );
      expect(retryWrong.single.kind, ShadowDivergenceKind.unexpected);

      final retryWithoutExplicit = ShadowTrace.compareAttempt(
        session: 1,
        attempt: 1,
        trace: ShadowAttemptTrace()
          ..legacy.add(
            const ShadowDecision(
              session: 1,
              attempt: 1,
              action: ShadowAction.retry,
              cause: ShadowCause.refused,
              deadlineMs: 3400,
            ),
          )
          ..rust.add(
            const ShadowDecision(
              session: 1,
              attempt: 1,
              action: ShadowAction.retry,
              cause: ShadowCause.refused,
              deadlineMs: 2000,
            ),
          ),
      );
      expect(retryWithoutExplicit.single.kind, ShadowDivergenceKind.unexpected);

      final bogusStall = ShadowTrace.compareAttempt(
        session: 1,
        attempt: 0,
        trace: ShadowAttemptTrace()
          ..legacy.addAll(const [
            ShadowDecision(
              session: 1,
              attempt: 0,
              action: ShadowAction.open,
              cause: ShadowCause.sub,
              atMs: 1000,
            ),
            ShadowDecision(
              session: 1,
              attempt: 0,
              action: ShadowAction.close,
              cause: ShadowCause.intent,
              atMs: 10000,
            ),
          ])
          ..rust.addAll(const [
            ShadowDecision(
              session: 1,
              attempt: 0,
              action: ShadowAction.open,
              cause: ShadowCause.sub,
              atMs: 1001,
            ),
            ShadowDecision(
              session: 1,
              attempt: 0,
              action: ShadowAction.close,
              cause: ShadowCause.stalled,
              atMs: 5001,
            ),
            ShadowDecision(
              session: 1,
              attempt: 0,
              action: ShadowAction.retry,
              cause: ShadowCause.stalled,
              deadlineMs: 999999,
              atMs: 5001,
            ),
          ]),
      );
      expect(bogusStall.map((d) => d.kind).toSet(), {
        ShadowDivergenceKind.unexpected,
      });
    });

    test('publishes real layout metadata and exercises Rust stream policy and admission profiles', () {
      fakeAsync((async) {
        final diagnostics = ShadowDiagnostics(capacity: 1024);
        final bridges = <SyncEngineBridge>[];
        final shadows = parityShadows(
          clock: () => async.elapsed.inMilliseconds,
          diagnostics: diagnostics,
          bridges: bridges,
        );
        final cams = {'cam-1': ParityCamera('cam-1', hasSub: true)};
        final monitor = ParityMonitor(
          cameras: cams,
          shadows: shadows,
          resourceMode: 'quality',
          simpleMode: true,
        );
        monitor.showPage(0);
        async.elapse(const Duration(seconds: 2));
        monitor.setFocus('cam-1');
        async.elapse(const Duration(seconds: 2));
        final layouts = [
          for (final b in bridges)
            for (final batch in b.batches)
              for (final ev in batch)
                if (ev is ReplaceLayoutEvent && ev.slots.isNotEmpty) ev,
        ];
        expect(layouts, isNotEmpty);
        for (final layout in layouts) {
          expect(layout.settings.manualStream, isNull);
          expect(layout.settings.simpleMode, isTrue);
          expect(layout.settings.resourceMode, EngineResourceMode.quality);
          expect(layout.settings.profile, EngineAdmissionProfile.standard);
          expect(layout.slots.single.hasSubStream, isTrue);
        }
        expect(layouts.last.focus, EngineId.of(1));
        monitor.disposeAll();
        async.elapse(const Duration(seconds: 10));
        expect(diagnostics.unexpected, 0);
        expect(diagnostics.ignoredFacts, 0);
      });

      for (final entry in [
        (EngineAdmissionProfile.standard, 'other', 180),
        (EngineAdmissionProfile.light, 'light', 300),
        (EngineAdmissionProfile.television, 'other', 400),
      ]) {
        final run = runParity(
          cameras: cameras(3, hasSub: true),
          profile: entry.$1,
          resourceMode: entry.$2,
          script: (monitor, async) {
            monitor.showPage(0);
            async.elapse(const Duration(seconds: 3));
          },
        );
        expectNoUnexpected(run, entry.$1.name);
        final layouts = [
          for (final b in run.bridges)
            for (final batch in b.batches)
              for (final ev in batch)
                if (ev is ReplaceLayoutEvent && ev.slots.isNotEmpty) ev,
        ];
        expect(layouts.last.settings.profile, entry.$1);
        final openTimes =
            run
                .side(ShadowSide.rust)
                .where((d) => d.action == ShadowAction.open)
                .map((d) => d.atMs!)
                .toList()
              ..sort();
        expect(openTimes, hasLength(3));
        expect(openTimes[1] - openTimes[0], greaterThanOrEqualTo(entry.$3));
        expect(openTimes[2] - openTimes[1], greaterThanOrEqualTo(entry.$3));
      }

      final qualityAuto = runParity(
        cameras: cameras(2, hasSub: true),
        resourceMode: 'quality',
        defaultStreamMode: 'auto',
        simpleMode: false,
        script: (monitor, async) {
          monitor.showPage(0);
          async.elapse(const Duration(seconds: 3));
        },
      );
      expectNoUnexpected(qualityAuto, 'quality-auto');
      expect(
        qualityAuto.count(ShadowSide.rust, ShadowAction.open, ShadowCause.main),
        2,
      );

      final lightDesktopFocus = runParity(
        cameras: cameras(2, hasSub: true),
        resourceMode: 'light',
        simpleMode: true,
        desktop: true,
        script: (monitor, async) {
          monitor.showPage(0);
          async.elapse(const Duration(seconds: 2));
          monitor.setFocus('cam-1');
          async.elapse(const Duration(seconds: 2));
        },
      );
      expectNoUnexpected(lightDesktopFocus, 'light-desktop-focus');
      expect(
        lightDesktopFocus.count(
          ShadowSide.rust,
          ShadowAction.open,
          ShadowCause.main,
        ),
        0,
      );

      final lightMobileFocus = runParity(
        cameras: cameras(2, hasSub: true),
        resourceMode: 'light',
        simpleMode: true,
        desktop: false,
        script: (monitor, async) {
          monitor.showPage(0);
          async.elapse(const Duration(seconds: 2));
          monitor.setFocus('cam-1');
          async.elapse(const Duration(seconds: 2));
        },
      );
      expectNoUnexpected(lightMobileFocus, 'light-mobile-focus');
      expect(
        lightMobileFocus.count(
          ShadowSide.rust,
          ShadowAction.open,
          ShadowCause.main,
        ),
        1,
      );
    });

    test('unsupported codec followed by open timeout fails permanently on both sides', () {
      fakeAsync((async) {
        final diagnostics = ShadowDiagnostics(capacity: 1024);
        final shadows = parityShadows(
          clock: () => async.elapsed.inMilliseconds,
          diagnostics: diagnostics,
        );
        final coordinator = RtspConnectionCoordinator(spacing: Duration.zero);
        final session = RtspSession(
          camera: const CameraDevice(
            id: 'cam-1',
            name: 'Câmera cam-1',
            host: '192.0.2.10',
            mainPath: '/main',
            subPath: '/sub',
          ),
          password: null,
          defaultPort: 554,
          bufferMs: 400,
          useMainStream: false,
          connectionCoordinator: coordinator,
          playerFactory: _TimeoutAfterDecodeFactory(
            'unsupported codec sintético',
          ),
          shadowMonitors: shadows,
        );
        unawaited(session.start());
        async.elapse(const Duration(seconds: 1));
        expect(session.status.value, CameraPlaybackStatus.error);
        unawaited(session.disposeSession());
        async.elapse(const Duration(seconds: 10));
        expect(diagnostics.unexpected, 0);
        expect(diagnostics.ignoredFacts, 0);
      });
    });

    test('explicit retry during transient reconnecting classifies failure count reset strictly', () {
      fakeAsync((async) {
        final diagnostics = ShadowDiagnostics(capacity: 1024);
        final shadows = parityShadows(
          clock: () => async.elapsed.inMilliseconds,
          diagnostics: diagnostics,
        );
        final coordinator = RtspConnectionCoordinator(spacing: Duration.zero);
        final cam = ParityCamera('cam-1')
          ..open = OpenMode.error
          ..errorMessage = 'connection refused sintético';
        final log = EffectLog();
        final players = <ParityPlayer>[];
        final session = RtspSession(
          camera: cam.device,
          password: null,
          defaultPort: 554,
          bufferMs: 400,
          useMainStream: false,
          connectionCoordinator: coordinator,
          playerFactory: ParityFactory(cam, log, players),
          shadowMonitors: shadows,
        );
        unawaited(session.start());
        async.elapse(const Duration(milliseconds: 500));
        expect(session.status.value, CameraPlaybackStatus.reconnecting);
        unawaited(session.start());
        async.elapse(const Duration(milliseconds: 500));
        unawaited(session.disposeSession());
        async.elapse(const Duration(seconds: 10));
        expect(diagnostics.unexpected, 0);
        expect(diagnostics.ignoredFacts, 0);
        final retryDiv = diagnostics.recent.singleWhere(
          (d) =>
              d.kind == ShadowDivergenceKind.failureCountAfterExplicitRetry &&
              d.action == ShadowAction.retry,
        );
        expect(retryDiv.legacy!.deadlineMs, 3400);
        expect(retryDiv.rust!.deadlineMs, 2000);
      });
    });
  });
}

void randomCycle(ParityMonitor monitor, FakeAsync async, Random random) {
  final keys = monitor.order;
  String pick() => keys[random.nextInt(keys.length)];
  const messages = [
    'connection refused sintético',
    'network is unreachable sintético',
    'timed out sintético',
    '401 sintético',
    '404 sintético',
  ];
  const sizes = [
    Size(160, 90),
    Size(320, 180),
    Size(640, 360),
    Size(1280, 720),
  ];
  monitor.showPage(0);
  for (var step = 0; step < 12; step++) {
    async.elapse(Duration(milliseconds: 1500 + random.nextInt(4500)));
    switch (random.nextInt(11)) {
      case 0:
        monitor.showPage(random.nextInt(2));
      case 1:
        final visible = monitor.page;
        monitor.setFocus(
          random.nextBool() || visible.isEmpty
              ? null
              : visible[random.nextInt(visible.length)],
        );
      case 2:
        monitor.resize(pick(), sizes[random.nextInt(sizes.length)]);
      case 3:
        monitor.setManual(const [true, false, null][random.nextInt(3)]);
      case 4:
        monitor.cameras[pick()]!
          ..open = OpenMode.error
          ..errorMessage = messages[random.nextInt(messages.length)];
      case 5:
        monitor.cameras[pick()]!.open = OpenMode.hang;
      case 6:
        monitor.cameras[pick()]!
          ..open = OpenMode.ok
          ..decodeBeforeTimeout = null;
      case 7:
        monitor.player(pick())?.endOfStream();
      case 8:
        monitor.lifecycle(false);
        async.elapse(Duration(milliseconds: 1500 + random.nextInt(3000)));
        monitor.lifecycle(true);
      case 9:
        monitor.retry(pick());
      case 10:
        monitor.cameras[pick()]!.decodeBeforeTimeout = 'invalid data sintético';
    }
  }
  for (final camera in monitor.cameras.values) {
    camera
      ..open = OpenMode.ok
      ..decodeBeforeTimeout = null;
  }
  async.elapse(const Duration(seconds: 35));
}

void writeEvidence(String name, Object content) {
  final directory = Platform.environment['RTSP_I1_EVIDENCE'];
  if (directory == null || directory.isEmpty) return;
  final file = File('$directory/$name')..createSync(recursive: true);
  file.writeAsStringSync(const JsonEncoder.withIndent('  ').convert(content));
}

final class HangingCloseAdapter extends Fake implements PlaybackAdapter {
  final _errors = StreamController<String>(sync: true, onCancel: () async {});
  final _positions = StreamController<Duration>(
    sync: true,
    onCancel: () async {},
  );
  final _playing = StreamController<bool>(sync: true, onCancel: () async {});

  @override
  VideoController? get videoController => null;
  @override
  Stream<String> get errors => _errors.stream;
  @override
  Stream<Duration> get positions => _positions.stream;
  @override
  Stream<bool> get playingEvents => _playing.stream;
  @override
  Stream<void> get videoSizeChanges => const Stream.empty();
  @override
  bool get playing => false;
  @override
  bool get buffering => false;
  @override
  bool get completed => false;
  @override
  int? get width => null;
  @override
  int? get height => null;
  @override
  Future<void> prepare({required bool liveTuning}) async {}
  @override
  void attachSurface() {}
  @override
  Future<void> open() async => _errors.add('connection refused sintético');
  @override
  Future<void> disableAudio() async {}
  @override
  Future<void> waitForFirstFrame({
    required bool Function() isCurrent,
    required VoidCallback onSignal,
  }) => Completer<void>().future;
  @override
  void releaseDecodeBudget() {}
  @override
  Future<void> close() => Completer<void>().future;
}

final class _TimeoutAfterDecodePlayer extends Fake implements Player {
  _TimeoutAfterDecodePlayer(this.decodeMessage);

  final String decodeMessage;
  @override
  final ParityStreams stream = ParityStreams();
  @override
  PlatformPlayer? platform;

  @override
  PlayerState get state => const PlayerState();

  @override
  Future<void> open(Playable playable, {bool play = true}) async {
    stream.errors.add(decodeMessage);
    throw TimeoutException('open timed out');
  }

  @override
  Future<void> setAudioTrack(AudioTrack track) async {}

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {
    stream.close();
  }
}

final class _TimeoutController extends Fake implements VideoController {
  _TimeoutController(this.player);

  @override
  final Player player;
  @override
  final notifier = ValueNotifier<PlatformVideoController?>(null);
  @override
  final rect = ValueNotifier<Rect?>(null);
  @override
  Future<void> get waitUntilFirstFrameRendered => Completer<void>().future;
  @override
  Future<void> setSize({int? width, int? height}) async {}
}

final class _TimeoutAfterDecodeFactory extends LegacyPlayerFactory {
  _TimeoutAfterDecodeFactory(this.decodeMessage);

  final String decodeMessage;

  @override
  Player createPlayer(PlayerConfiguration configuration) =>
      _TimeoutAfterDecodePlayer(decodeMessage);

  @override
  VideoController createController(
    Player player,
    VideoControllerConfiguration configuration,
  ) => _TimeoutController(player);
}

final class _InterceptingBridge implements EngineBridge {
  _InterceptingBridge(this.inner, this.transformOutput, {this.transformInput});

  final EngineBridge inner;
  final EngineStepOutput Function(EngineStepOutput output) transformOutput;
  final EngineEvent Function(EngineEvent event)? transformInput;
  late final Stream<EngineStepOutput> _outputs = inner.outputs.map(
    transformOutput,
  );

  @override
  EngineBridgeState get state => inner.state;
  @override
  EngineBridgeFailure? get failure => inner.failure;
  @override
  Stream<EngineStepOutput> get outputs => _outputs;
  @override
  Stream<EngineBridgeFailure> get failures => inner.failures;
  @override
  Future<EngineBridgeFailure?> start(EngineConfig config) =>
      inner.start(config);
  @override
  EngineAdmission submit(EngineEvent event) =>
      inner.submit(transformInput?.call(event) ?? event);
  @override
  Future<void> shutdown() => inner.shutdown();
}
