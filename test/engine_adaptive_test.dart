import 'dart:async';
import 'dart:convert';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:rtsp_hub/app/data/app_configuration.dart';
import 'package:rtsp_hub/app/state/app_store.dart';
import 'package:rtsp_hub/features/camera_catalog/data/camera_snapshot_store.dart';
import 'package:rtsp_hub/features/camera_catalog/domain/camera_device.dart';
import 'package:rtsp_hub/features/monitor/application/diagnostics/session_metrics.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_bridge.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_envelope.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_event_queue.dart';
import 'package:rtsp_hub/features/monitor/application/engine/engine_diagnostics.dart';
import 'package:rtsp_hub/features/monitor/application/engine/engine_flags.dart';
import 'package:rtsp_hub/features/monitor/application/engine/legacy_player_factory.dart';
import 'package:rtsp_hub/features/monitor/application/engine/monitor_controller.dart';
import 'package:rtsp_hub/features/monitor/application/engine/playback_adapter.dart';
import 'package:rtsp_hub/features/monitor/domain/rtsp_render_size.dart';
import 'package:rtsp_hub/features/monitor/presentation/monitor_page.dart';
import 'package:rtsp_hub/features/settings/application/engine_diagnostics_source.dart';
import 'package:rtsp_hub/features/settings/presentation/engine_diagnostics_panel.dart';
import 'package:rtsp_hub/shared/infrastructure/preferences/engine_recovery_preference.dart';

import 'engine_parity_support.dart';
import 'global_connection_backup_test.dart'
    show MemoryCredentials, MemoryRepository;

final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==',
);

final class _FakeVideoController implements VideoController {
  _FakeVideoController({Rect rect = const Rect.fromLTWH(0, 0, 640, 360)})
    : rect = ValueNotifier<Rect?>(rect);

  @override
  final ValueNotifier<Rect?> rect;

  final List<({int? width, int? height})> sizes = [];

  @override
  Future<void> get waitUntilFirstFrameRendered => Future<void>.value();

  @override
  Future<void> setSize({int? width, int? height}) async {
    sizes.add((width: width, height: height));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _CameraSpec {
  _CameraSpec(this.id, {this.hasSub = true});

  final String id;
  final bool hasSub;
  bool supportsDiagnostics = true;
  double? fps = 25.0;
  int decodeDrops = 0;
  int renderDrops = 0;
  bool buffering = false;
  bool playing = true;
  bool completed = false;
  bool failOpen = false;
  int probeMetricsCalls = 0;
  int screenshotCalls = 0;
  Completer<void>? probeMetricsGate;
  Completer<bool>? applyBudgetGate;
  bool keepApplyBudgetGate = false;
  final List<Completer<bool>> gates = [];
  final List<({int atMs, String path})> opens = [];
  final List<String> skipFrames = [];
  final List<RtspRenderSize?> textureSizes = [];

  CameraDevice toCamera() => CameraDevice(
    id: id,
    name: 'Cam $id',
    host: '10.0.0.10',
    mainPath: '/cam/$id/main',
    subPath: hasSub ? '/cam/$id/sub' : '',
  );
}

final class _FakePlaybackAdapter implements PlaybackAdapter {
  _FakePlaybackAdapter({
    required this.spec,
    required this.uri,
    required this.clock,
  });

  final _CameraSpec spec;
  final Uri uri;
  final EngineClock clock;
  final _errorController = StreamController<String>.broadcast();
  final _positionController = StreamController<Duration>.broadcast();
  final _playingController = StreamController<bool>.broadcast();
  final _sizeController = StreamController<void>.broadcast();
  _FakeVideoController? _controller;
  bool _closed = false;

  @override
  Player get player => throw UnimplementedError();

  @override
  VideoController? get videoController => _controller;

  @override
  Stream<PlayerLog> get logs => const Stream.empty();

  @override
  Stream<String> get errors => _errorController.stream;

  @override
  Stream<Duration> get positions => _positionController.stream;

  @override
  Stream<bool> get playingEvents => _playingController.stream;

  @override
  Stream<void> get videoSizeChanges => _sizeController.stream;

  @override
  bool get playing => spec.playing;

  @override
  bool get buffering => spec.buffering;

  @override
  bool get completed => spec.completed;

  @override
  int? get width => 1920;

  @override
  int? get height => 1080;

  @override
  String? get currentResolution => '1920×1080';

  @override
  double? get currentFramesPerSecond => spec.fps;

  @override
  int? get currentBitrate => 1500000;

  @override
  bool get supportsDiagnostics => spec.supportsDiagnostics;

  @override
  Future<void> prepare({required bool liveTuning}) async {}

  @override
  void attachSurface() {
    _controller = _FakeVideoController();
  }

  @override
  Future<void> open() async {
    spec.opens.add((atMs: clock(), path: uri.path));
    if (spec.failOpen) {
      throw TimeoutException('network timeout');
    }
  }

  @override
  Future<void> disableAudio() async {}

  @override
  Future<void> waitForFirstFrame({
    required bool Function() isCurrent,
    required VoidCallback onSignal,
  }) async {
    if (_closed || !isCurrent()) return;
    onSignal();
  }

  @override
  Future<void> setDecodeBudget(bool background) async {}

  @override
  Future<bool> applyDecodeBudget(String skipFrame) async {
    spec.skipFrames.add(skipFrame);
    final gate = spec.applyBudgetGate;
    if (gate != null) {
      spec.gates.add(gate);
      if (spec.keepApplyBudgetGate) {
        spec.applyBudgetGate = Completer<bool>();
      } else {
        spec.applyBudgetGate = null;
      }
      return gate.future;
    }
    return true;
  }

  @override
  void releaseDecodeBudget() {}

  @override
  Future<void> setTextureSize(RtspRenderSize? size) async {
    spec.textureSizes.add(size);
    await _controller?.setSize(width: size?.width, height: size?.height);
  }

  @override
  Future<HealthSample> probeHealth() async => (
    videoPts: clock() / 1000.0,
    inputBytesPerSecond: spec.buffering ? 0.0 : 250000.0,
  );

  @override
  Future<double?> probeLatency() async => 0.2;

  @override
  Future<String?> readHardwareDecoder() async => 'vaapi';

  @override
  Future<int?> readDroppedFrames() async => spec.decodeDrops + spec.renderDrops;

  @override
  Future<PlaybackMetrics> probeMetrics() async {
    spec.probeMetricsCalls++;
    final gate = spec.probeMetricsGate;
    if (gate != null) {
      spec.probeMetricsGate = null;
      await gate.future;
    }
    return PlaybackMetrics(
      decoder: const MetricKnown('vaapi'),
      decodeDrops: MetricKnown(spec.decodeDrops),
      renderDrops: MetricKnown(spec.renderDrops),
    );
  }

  @override
  Future<Uint8List?> screenshot() async {
    spec.screenshotCalls++;
    return Uint8List.fromList(_png);
  }

  @override
  Future<void> close() async {
    _closed = true;
    await _errorController.close();
    await _positionController.close();
    await _playingController.close();
    await _sizeController.close();
  }
}

final class _MemorySnapshots extends CameraSnapshotStore {
  final saved = <String, Uint8List>{};

  @override
  Future<Uint8List?> read(String id) async => saved[id];

  @override
  Future<bool> save(String id, Uint8List bytes) async {
    saved[id] = bytes;
    return true;
  }

  @override
  Future<bool> remove(String id) async => saved.remove(id) != null;
}

MonitorLayoutIntent _layoutIntent(
  Map<String, _CameraSpec> specs, {
  String resourceMode = 'quality',
  String defaultStreamMode = 'auto',
  bool? manualMainStream,
  String? focusedCameraId,
  bool simpleMode = false,
  bool active = true,
}) {
  final cameras = {
    for (final entry in specs.entries) entry.key: entry.value.toCamera(),
  };
  return MonitorLayoutIntent(
    slots: [
      for (final entry in specs.entries)
        MonitorSlotIntent(
          camera: cameras[entry.key]!,
          rawCamera: cameras[entry.key]!,
          visible: true,
          hasSubStream: entry.value.hasSub,
        ),
    ],
    focusedCameraId: focusedCameraId,
    simpleMode: simpleMode,
    resourceMode: resourceMode,
    defaultStreamMode: defaultStreamMode,
    manualMainStream: manualMainStream,
    bufferMs: 400,
    defaultPort: 554,
    television: false,
    desktop: true,
    liveTuning: false,
    active: active,
    resolveOpen: (id) async => ResolvedCameraReady(
      camera: cameras[id]!,
      password: null,
      defaultPort: 554,
    ),
  );
}

MonitorController _controller(
  FakeAsync async,
  Map<String, _CameraSpec> specs, {
  bool adaptive = true,
  bool sizedTextures = true,
  bool openCap = true,
}) {
  int clock() => async.elapsed.inMilliseconds;
  return MonitorController(
    flags: EngineFlags(
      engine: EngineMode.rust,
      adaptive: adaptive,
      openCap: openCap,
    ),
    sizedTextures: sizedTextures,
    clock: clock,
    fallbackLatch: EngineFallbackLatch(),
    bridgeFactory: ({required clock, required latch}) =>
        SyncEngineBridge(clock: clock),
    playbackBuilder:
        ({required resolveStream, required bufferSize, required timeout}) {
          final uri = resolveStream();
          final id = uri.pathSegments[1];
          return _FakePlaybackAdapter(spec: specs[id]!, uri: uri, clock: clock);
        },
  );
}

void _feedWindows(
  FakeAsync async,
  MonitorController controller,
  int windows, {
  int? droppedFrames,
  int? totalFrames,
  int? renderQueueP95Us,
  int? frameIntervalUs,
  bool networkIssue = false,
  bool intentionalDrops = false,
}) {
  for (var i = 0; i < windows; i++) {
    async.elapse(const Duration(seconds: 4));
    controller.reportAdaptiveMetrics(
      droppedFrames: droppedFrames,
      totalFrames: totalFrames,
      renderQueueP95Us: renderQueueP95Us,
      frameIntervalUs: frameIntervalUs,
      networkIssue: networkIssue,
      intentionalDrops: intentionalDrops,
    );
    async.flushMicrotasks();
    async.elapse(const Duration(seconds: 1));
  }
}

void main() {
  test('absence of sensors keeps adaptation idle', () {
    fakeAsync((async) {
      final specs = {
        for (var i = 1; i <= 4; i++)
          'c$i': _CameraSpec('c$i')..supportsDiagnostics = false,
      };
      final controller = _controller(async, specs);
      controller.syncLayout(_layoutIntent(specs));
      async.elapse(const Duration(seconds: 60));

      expect(controller.adaptiveEnabled, isTrue);
      expect(controller.adaptiveStep, EngineAdaptiveStep.none);
      expect(controller.adaptiveReason, EngineAdaptiveReason.none);
      expect(controller.suggestedPageSize, isNull);
      for (final spec in specs.values) {
        expect(spec.opens.last.path, endsWith('/main'));
      }
      controller.dispose();
      async.flushMicrotasks();
    });
  });

  test('probeMetrics drop deltas drive all 4 relief steps in order and respect non-sub camera', () {
    fakeAsync((async) {
      final specs = {
        'c1': _CameraSpec('c1'),
        'c2': _CameraSpec('c2'),
        'c3': _CameraSpec('c3'),
        'c4': _CameraSpec('c4', hasSub: false),
      };
      final controller = _controller(async, specs);
      controller.syncLayout(_layoutIntent(specs, focusedCameraId: 'c1'));
      async.elapse(const Duration(seconds: 6));
      for (var i = 0; i < 4; i++) {
        controller.resizeSlot(i, const Size(640, 360));
      }
      async.flushMicrotasks();

      void advanceDrops(int windows) {
        for (var w = 0; w < windows; w++) {
          specs['c1']!.decodeDrops += 10;
          async.elapse(const Duration(seconds: 5));
        }
      }

      advanceDrops(4);
      expect(controller.adaptiveStep, EngineAdaptiveStep.deferAndSpace);
      expect(controller.adaptiveReason, EngineAdaptiveReason.frameDrops);
      expect(controller.defersThumbnails, isTrue);

      advanceDrops(6);
      expect(controller.adaptiveStep, EngineAdaptiveStep.reduceHidden);
      expect(specs['c2']!.skipFrames, contains('nonkey'));
      expect(specs['c1']!.skipFrames, isNot(contains('nonkey')));
      expect(
        specs['c2']!.textureSizes.any(
          (size) => size != null && size.width == 114 && size.height == 64,
        ),
        isTrue,
      );

      advanceDrops(6);
      expect(controller.adaptiveStep, EngineAdaptiveStep.preferSubStream);
      expect(specs['c1']!.opens.last.path, endsWith('/main'));
      expect(specs['c2']!.opens.last.path, endsWith('/sub'));
      expect(specs['c3']!.opens.last.path, endsWith('/sub'));
      expect(specs['c4']!.opens.last.path, endsWith('/main'));
      expect(controller.sessions.length, 4);

      advanceDrops(6);
      expect(controller.adaptiveStep, EngineAdaptiveStep.suggestSmallerPage);
      expect(controller.suggestedPageSize, 2);
      expect(controller.sessions.length, 4);

      controller.dispose();
      async.flushMicrotasks();
    });
  });

  test('bad network and oscillation do not trigger adaptation or flapping', () {
    fakeAsync((async) {
      final specs = {
        'c1': _CameraSpec('c1')..buffering = true,
        'c2': _CameraSpec('c2')..failOpen = true,
      };
      final controller = _controller(async, specs);
      controller.syncLayout(_layoutIntent(specs));
      async.elapse(const Duration(seconds: 6));

      for (var i = 0; i < 8; i++) {
        specs['c1']!.decodeDrops += 30;
        controller.reportAdaptiveMetrics(
          renderQueueP95Us: 80000,
          frameIntervalUs: 16667,
        );
        async.elapse(const Duration(seconds: 5));
      }
      expect(controller.adaptiveStep, EngineAdaptiveStep.none);

      specs['c1']!.buffering = false;
      specs['c2']!.failOpen = false;
      async.elapse(const Duration(seconds: 12));

      for (var cycle = 0; cycle < 10; cycle++) {
        _feedWindows(
          async,
          controller,
          2,
          renderQueueP95Us: 40000,
          frameIntervalUs: 16667,
        );
        _feedWindows(
          async,
          controller,
          1,
          renderQueueP95Us: 20000,
          frameIntervalUs: 16667,
        );
        expect(controller.adaptiveStep, EngineAdaptiveStep.none);
      }

      controller.dispose();
      async.flushMicrotasks();
    });
  });

  test('exact thresholds, manual overrides and gradual spaced recovery work end-to-end', () {
    fakeAsync((async) {
      final specs = {
        for (var i = 1; i <= 4; i++)
          'c$i': _CameraSpec('c$i')..supportsDiagnostics = false,
      };
      final controller = _controller(async, specs);
      controller.syncLayout(_layoutIntent(specs));
      async.elapse(const Duration(seconds: 5));

      _feedWindows(
        async,
        controller,
        4,
        droppedFrames: 3,
        totalFrames: 100,
        renderQueueP95Us: 33334,
        frameIntervalUs: 16667,
      );
      expect(controller.adaptiveStep, EngineAdaptiveStep.none);

      _feedWindows(
        async,
        controller,
        3,
        renderQueueP95Us: 33335,
        frameIntervalUs: 16667,
      );
      expect(controller.adaptiveStep, EngineAdaptiveStep.deferAndSpace);
      expect(controller.adaptiveReason, EngineAdaptiveReason.renderQueue);

      _feedWindows(async, controller, 6, droppedFrames: 31, totalFrames: 1000);
      expect(controller.adaptiveStep, EngineAdaptiveStep.reduceHidden);
      expect(controller.adaptiveReason, EngineAdaptiveReason.frameDrops);

      _feedWindows(async, controller, 6, droppedFrames: 31, totalFrames: 1000);
      expect(controller.adaptiveStep, EngineAdaptiveStep.preferSubStream);
      async.elapse(const Duration(seconds: 3));
      for (final spec in specs.values) {
        expect(spec.opens.last.path, endsWith('/sub'));
      }

      controller.updateFocus('c2');
      async.elapse(const Duration(seconds: 1));
      expect(specs['c2']!.opens.last.path, endsWith('/main'));
      expect(specs['c1']!.opens.last.path, endsWith('/sub'));
      expect(specs['c3']!.opens.last.path, endsWith('/sub'));

      controller.updateFocus(null);
      async.elapse(const Duration(seconds: 2));
      expect(specs['c2']!.opens.last.path, endsWith('/sub'));

      controller.syncLayout(_layoutIntent(specs, manualMainStream: true));
      async.elapse(const Duration(seconds: 3));
      for (final spec in specs.values) {
        expect(spec.opens.last.path, endsWith('/main'));
      }

      controller.syncLayout(_layoutIntent(specs));
      async.elapse(const Duration(seconds: 5));
      for (final spec in specs.values) {
        expect(spec.opens.last.path, endsWith('/sub'));
      }

      final mainOpenCountBefore = {
        for (final entry in specs.entries)
          entry.key: entry.value.opens
              .where((open) => open.path.endsWith('/main'))
              .length,
      };
      _feedWindows(async, controller, 12, droppedFrames: 9, totalFrames: 1000);
      expect(controller.adaptiveStep, EngineAdaptiveStep.reduceHidden);

      async.elapse(const Duration(seconds: 12));
      final restoredTimes = <int>[];
      for (final entry in specs.entries) {
        final newMains = entry.value.opens
            .where((open) => open.path.endsWith('/main'))
            .skip(mainOpenCountBefore[entry.key]!)
            .toList();
        expect(newMains, hasLength(1), reason: entry.key);
        restoredTimes.add(newMains.single.atMs);
      }
      restoredTimes.sort();
      for (var i = 1; i < restoredTimes.length; i++) {
        expect(
          restoredTimes[i] - restoredTimes[i - 1],
          greaterThanOrEqualTo(2000),
        );
      }

      controller.dispose();
      async.flushMicrotasks();
    });
  });

  test(
    'adaptive false flag keeps behavior identical and skips probeMetrics',
    () {
      fakeAsync((async) {
        final specs = {'c1': _CameraSpec('c1'), 'c2': _CameraSpec('c2')};
        final controller = _controller(async, specs, adaptive: false);
        controller.syncLayout(_layoutIntent(specs));
        async.elapse(const Duration(seconds: 6));

        for (var i = 0; i < 6; i++) {
          specs['c1']!.decodeDrops += 50;
          controller.reportAdaptiveMetrics(
            droppedFrames: 50,
            totalFrames: 100,
            renderQueueP95Us: 90000,
            frameIntervalUs: 16667,
          );
          async.elapse(const Duration(seconds: 5));
        }

        expect(controller.adaptiveEnabled, isFalse);
        expect(controller.adaptiveStep, EngineAdaptiveStep.none);
        expect(controller.diagnostics.value.adaptiveEnabled, isFalse);
        expect(specs['c1']!.probeMetricsCalls, 0);
        expect(specs['c2']!.probeMetricsCalls, 0);
        expect(specs['c1']!.opens.last.path, endsWith('/main'));
        expect(specs['c2']!.opens.last.path, endsWith('/main'));

        controller.dispose();
        async.flushMicrotasks();
      });
    },
  );

  testWidgets(
    'MonitorPage defers thumbnails under adaptive pressure and exposes toggle without altering config',
    (tester) async {
      final cameras = List.generate(
        4,
        (index) => CameraDevice(
          id: 'cam-$index',
          name: 'Câmera $index',
          host: '10.0.0.${index + 1}',
          mainPath: '/cam-$index/main',
          subPath: '/cam-$index/sub',
        ),
      );
      final repo = MemoryRepository()
        ..value = AppConfiguration(
          simpleMode: false,
          resourceMode: 'quality',
          defaultStreamMode: 'auto',
          monitorPageSize: 4,
          cameras: cameras,
          layoutId: 'GRID_4',
          slotCameraIds: cameras.map((c) => c.id).toList(),
          tutorialCompleted: true,
        );
      final snapshots = _MemorySnapshots();
      final store = AppStore(
        repository: repo,
        credentials: MemoryCredentials(),
        snapshotStore: snapshots,
      );
      addTearDown(store.dispose);
      await store.load();

      late FakeEngineBridge bridge;
      final diagHistory = <MonitorEngineDiagnostics>[];
      await tester.pumpWidget(
        AppScope(
          store: store,
          child: MaterialApp(
            home: MonitorPage(
              now: tester.binding.clock.now,
              onExit: () {},
              onConfigure: () {},
              engineFlags: const EngineFlags(
                engine: EngineMode.rust,
                adaptive: true,
                deferThumbnails: true,
              ),
              fallbackLatch: EngineFallbackLatch(),
              bridgeFactory: ({required clock, required latch}) =>
                  bridge = FakeEngineBridge(latch: latch),
              onDiagnostics: diagHistory.add,
            ),
          ),
        ),
      );
      await tester.pump();
      bridge.flush();

      bridge.emit(
        EngineStepOutput(
          seq: bridge.nextSeq(),
          effects: const [
            PublishStateEffect(
              pendingOpens: 0,
              adaptive: EngineAdaptiveState(
                enabled: true,
                step: EngineAdaptiveStep.suggestSmallerPage,
                reason: EngineAdaptiveReason.frameDrops,
                suggestedPageSize: 2,
              ),
              sessions: [],
            ),
          ],
        ),
      );
      await tester.pump();

      expect(diagHistory.last.adaptiveEnabled, isTrue);
      expect(
        diagHistory.last.adaptiveStep,
        EngineAdaptiveStep.suggestSmallerPage,
      );
      expect(diagHistory.last.adaptiveReason, EngineAdaptiveReason.frameDrops);
      expect(diagHistory.last.suggestedPageSize, 2);
      expect(diagHistory.last.defersThumbnails, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.f3);
      await tester.pump();
      expect(
        find.byKey(const ValueKey('monitor-adaptive-status')),
        findsOneWidget,
      );
      expect(
        find.textContaining('Perdas de quadros acima de 3%'),
        findsOneWidget,
      );
      expect(
        find.textContaining('Sugestão: 2 câmeras por página'),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const ValueKey('monitor-adaptive-toggle')));
      await tester.pump();
      final sent = bridge.flush();
      expect(sent.whereType<SetAdaptiveEvent>().single.enabled, isFalse);
      expect(diagHistory.last.adaptiveEnabled, isFalse);
      expect(diagHistory.last.adaptiveStep, EngineAdaptiveStep.none);
      expect(store.config.resourceMode, 'quality');
      expect(store.config.defaultStreamMode, 'auto');
      expect(store.config.monitorPageSize, 4);

      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );

  testWidgets(
    'MonitorPage pauses thumbnail capture during adaptive deferAndSpace and resumes on recovery',
    (tester) async {
      final cameras = [
        CameraDevice(
          id: 'cam-0',
          name: 'Câmera 0',
          host: '10.0.0.1',
          mainPath: '/cam-0/main',
          subPath: '/cam-0/sub',
        ),
      ];
      final repo = MemoryRepository()
        ..value = AppConfiguration(
          simpleMode: false,
          resourceMode: 'quality',
          defaultStreamMode: 'auto',
          cameras: cameras,
          layoutId: 'SINGLE',
          slotCameraIds: const ['cam-0'],
          tutorialCompleted: true,
        );
      final snapshots = _MemorySnapshots();
      final store = AppStore(
        repository: repo,
        credentials: MemoryCredentials(),
        snapshotStore: snapshots,
      );
      addTearDown(store.dispose);
      await store.load();

      final shotLog = <String>[];
      late FakeEngineBridge bridge;
      await tester.pumpWidget(
        AppScope(
          store: store,
          child: MaterialApp(
            home: MonitorPage(
              now: tester.binding.clock.now,
              onExit: () {},
              onConfigure: () {},
              engineFlags: const EngineFlags(
                engine: EngineMode.rust,
                adaptive: true,
                deferThumbnails: true,
              ),
              fallbackLatch: EngineFallbackLatch(),
              bridgeFactory: ({required clock, required latch}) =>
                  bridge = FakeEngineBridge(latch: latch),
              playerFactory: _ScreenshotPlayerFactory(shotLog),
            ),
          ),
        ),
      );
      await tester.pump();
      final layout = bridge.flush().whereType<ReplaceLayoutEvent>().single;
      final target = EngineTarget(
        session: EngineId.of(1),
        generation: EngineId.of(1),
        op: EngineId.of(1),
      );
      bridge.emit(
        EngineStepOutput(
          seq: bridge.nextSeq(),
          effects: [
            OpenEffect(
              target,
              source: layout.slots.single.source,
              revision: layout.slots.single.revision,
              stream: EngineStreamKind.main,
              options: const EngineOpenOptions(
                bufferBytes: 512 * 1024,
                liveTuning: false,
              ),
              deadlineMs: 8000,
            ),
            PublishStateEffect(
              pendingOpens: 0,
              adaptive: const EngineAdaptiveState(
                enabled: true,
                step: EngineAdaptiveStep.deferAndSpace,
                reason: EngineAdaptiveReason.frameDrops,
              ),
              sessions: [
                EngineSessionView(
                  session: target.session,
                  source: layout.slots.single.source,
                  generation: target.generation,
                  status: EngineSessionStatus.playing,
                  ready: true,
                  frameSignal: true,
                  stream: EngineStreamKind.main,
                ),
              ],
            ),
          ],
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      expect(shotLog, isEmpty);

      bridge.emit(
        EngineStepOutput(
          seq: bridge.nextSeq(),
          effects: [
            PublishStateEffect(
              pendingOpens: 0,
              adaptive: const EngineAdaptiveState(
                enabled: true,
                step: EngineAdaptiveStep.none,
                reason: EngineAdaptiveReason.none,
              ),
              sessions: [
                EngineSessionView(
                  session: target.session,
                  source: layout.slots.single.source,
                  generation: target.generation,
                  status: EngineSessionStatus.playing,
                  ready: true,
                  frameSignal: true,
                  stream: EngineStreamKind.main,
                ),
              ],
            ),
          ],
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 700));
      expect(shotLog, hasLength(1));

      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );

  for (final nonkey in [false, true]) {
    test('skip loss before leaving focus is intentional nonkey=$nonkey', () {
      fakeAsync((async) {
        final specs = {'c1': _CameraSpec('c1'), 'c2': _CameraSpec('c2')};
        final controller = _controller(async, specs);
        controller.syncLayout(_layoutIntent(specs));
        async.elapse(const Duration(seconds: 6));
        if (nonkey) {
          for (var i = 0; i < 10; i++) {
            specs['c1']!.decodeDrops += 20;
            async.elapse(const Duration(seconds: 5));
          }
          expect(controller.adaptiveStep, EngineAdaptiveStep.reduceHidden);
        }
        final before = controller.adaptiveStep;
        for (var i = 0; i < (nonkey ? 6 : 4); i++) {
          controller.updateFocus('c1');
          async.elapse(const Duration(seconds: 2));
          expect(specs['c2']!.skipFrames.last, nonkey ? 'nonkey' : 'nonref');
          specs['c2']!.decodeDrops += 25;
          async.elapse(const Duration(seconds: 1));
          controller.updateFocus(null);
          async.elapse(const Duration(seconds: 2));
          if (controller.adaptiveStep != before) break;
        }
        expect(controller.adaptiveStep, before);
        controller.dispose();
        async.flushMicrotasks();
      });
    });
  }

  test('async probe started before budget transition is discarded and foreground sampling resumes after default confirmation', () {
    fakeAsync((async) {
      final specs = {'c1': _CameraSpec('c1'), 'c2': _CameraSpec('c2')};
      final controller = _controller(async, specs);
      controller.syncLayout(_layoutIntent(specs));
      async.elapse(const Duration(seconds: 6));

      for (var cycle = 0; cycle < 4; cycle++) {
        final probeGate = Completer<void>();
        specs['c2']!.probeMetricsGate = probeGate;
        specs['c2']!.decodeDrops += 30;
        async.elapse(const Duration(seconds: 4));

        controller.updateFocus('c1');
        async.flushMicrotasks();
        specs['c2']!.decodeDrops += 30;

        final defaultGate = Completer<bool>();
        specs['c2']!.applyBudgetGate = defaultGate;
        controller.updateFocus(null);
        async.flushMicrotasks();

        probeGate.complete();
        async.flushMicrotasks();
        defaultGate.complete(true);
        async.elapse(const Duration(seconds: 1));
      }
      expect(controller.adaptiveStep, EngineAdaptiveStep.none);

      for (var i = 0; i < 4; i++) {
        specs['c2']!.decodeDrops += 20;
        async.elapse(const Duration(seconds: 5));
      }
      expect(controller.adaptiveStep, EngineAdaptiveStep.deferAndSpace);
      expect(controller.adaptiveReason, EngineAdaptiveReason.frameDrops);

      controller.dispose();
      async.flushMicrotasks();
    });
  });

  testWidgets(
    'MonitorPage publishes adaptation step, typed reason and page suggestion to U1 diagnostics feed',
    (tester) async {
      final cameras = List.generate(
        4,
        (index) => CameraDevice(
          id: 'cam-$index',
          name: 'Câmera $index',
          host: '10.0.0.${index + 1}',
          mainPath: '/cam-$index/main',
          subPath: '/cam-$index/sub',
        ),
      );
      final repo = MemoryRepository()
        ..value = AppConfiguration(
          simpleMode: false,
          resourceMode: 'quality',
          defaultStreamMode: 'auto',
          monitorPageSize: 4,
          cameras: cameras,
          layoutId: 'GRID_4',
          slotCameraIds: cameras.map((c) => c.id).toList(),
          tutorialCompleted: true,
        );
      final snapshots = _MemorySnapshots();
      final store = AppStore(
        repository: repo,
        credentials: MemoryCredentials(),
        snapshotStore: snapshots,
      );
      addTearDown(store.dispose);
      await store.load();

      late FakeEngineBridge bridge;
      await tester.pumpWidget(
        AppScope(
          store: store,
          child: MaterialApp(
            home: MonitorPage(
              now: tester.binding.clock.now,
              onExit: () {},
              onConfigure: () {},
              engineFlags: const EngineFlags(
                engine: EngineMode.rust,
                adaptive: true,
                deferThumbnails: true,
              ),
              fallbackLatch: EngineFallbackLatch(),
              bridgeFactory: ({required clock, required latch}) =>
                  bridge = FakeEngineBridge(latch: latch),
            ),
          ),
        ),
      );
      await tester.pump();
      bridge.flush();

      bridge.emit(
        EngineStepOutput(
          seq: bridge.nextSeq(),
          effects: const [
            PublishStateEffect(
              pendingOpens: 0,
              adaptive: EngineAdaptiveState(
                enabled: true,
                step: EngineAdaptiveStep.suggestSmallerPage,
                reason: EngineAdaptiveReason.frameDrops,
                suggestedPageSize: 2,
              ),
              sessions: [],
            ),
          ],
        ),
      );
      await tester.pump();

      final sample = (await tester.runAsync(
        EngineDiagnosticsFeed.instance.read,
      ))!;
      expect(sample.$2, isTrue);
      expect(
        sample.$1!.engine!.adaptiveStep,
        EngineAdaptiveStep.suggestSmallerPage,
      );
      expect(sample.$1!.adaptation, isA<MetricKnown<String>>());
      final adaptationText =
          (sample.$1!.adaptation as MetricKnown<String>).value;
      expect(adaptationText, contains('Degrau 4'));
      expect(adaptationText, contains('Perdas de quadros acima de 3%'));
      expect(adaptationText, contains('Sugestão: 2 câmeras por página'));

      final groups = EngineDiagnosticsRows.from(
        EngineDiagnosticsSnapshot(
          requestedMode: EngineMode.rust,
          effectiveMode: const MetricKnown(EngineMode.rust),
          fallbackReason: null,
          flags: const EngineFlags(),
          live: true,
          sample: sample.$1!,
        ),
        operatingSystem: 'linux',
      );
      final adaptationRow = groups
          .expand((group) => group.rows)
          .firstWhere((row) => row.label == 'Adaptação');
      expect(adaptationRow.value, adaptationText);

      await tester.sendKeyEvent(LogicalKeyboardKey.f3);
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('monitor-adaptive-toggle')));
      await tester.pump();

      final afterDisable = (await tester.runAsync(
        EngineDiagnosticsFeed.instance.read,
      ))!;
      expect(
        afterDisable.$1!.adaptation,
        const MetricKnown('Desligada pelo operador'),
      );

      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );

  for (final delay in [0, 1000, -1, -2]) {
    test(
      'default budget confirmation delay=$delay gates only unconfirmed loss sampling without retries',
      () {
        fakeAsync((async) {
          final specs = {
            'c1': _CameraSpec('c1')..supportsDiagnostics = false,
            'c2': _CameraSpec('c2'),
          };
          final controller = _controller(async, specs);
          controller.syncLayout(_layoutIntent(specs));
          async.elapse(const Duration(seconds: 6));
          final spec = specs['c2']!;
          controller.updateFocus('c1');
          async.elapse(const Duration(seconds: 1));
          expect(spec.skipFrames.last, 'nonref');
          final gate = Completer<bool>();
          spec.applyBudgetGate = gate;
          controller.updateFocus(null);
          async.flushMicrotasks();
          expect(spec.skipFrames.last, 'default');
          expect(controller.sessionFor('c2')!.isBackground, isFalse);
          if (delay >= 0) {
            async.elapse(Duration(milliseconds: delay));
            gate.complete(true);
          }
          if (delay == -2) gate.complete(false);
          async.flushMicrotasks();
          for (var i = 0; i < 12; i++) {
            spec.decodeDrops += 25;
            async.elapse(const Duration(seconds: 5));
          }
          expect(spec.skipFrames, ['default', 'nonref', 'default']);
          if (delay >= 0) {
            expect(controller.adaptiveStep, isNot(EngineAdaptiveStep.none));
          } else {
            expect(controller.adaptiveStep, EngineAdaptiveStep.none);
            _feedWindows(
              async,
              controller,
              4,
              renderQueueP95Us: 40000,
              frameIntervalUs: 16667,
            );
            expect(controller.adaptiveStep, EngineAdaptiveStep.deferAndSpace);
            expect(controller.adaptiveReason, EngineAdaptiveReason.renderQueue);
          }
          controller.dispose();
          async.flushMicrotasks();
        });
      },
    );
  }

  testWidgets('disabled flag reports Desativada in U1 diagnostics feed', (
    tester,
  ) async {
    final cameras = List.generate(
      4,
      (index) => CameraDevice(
        id: 'cam-$index',
        name: 'Câmera $index',
        host: '10.0.0.${index + 1}',
        mainPath: '/cam-$index/main',
        subPath: '/cam-$index/sub',
      ),
    );
    final repo = MemoryRepository()
      ..value = AppConfiguration(
        simpleMode: false,
        resourceMode: 'quality',
        defaultStreamMode: 'auto',
        monitorPageSize: 4,
        cameras: cameras,
        layoutId: 'GRID_4',
        slotCameraIds: cameras.map((c) => c.id).toList(),
        tutorialCompleted: true,
      );
    final snapshots = _MemorySnapshots();
    final store = AppStore(
      repository: repo,
      credentials: MemoryCredentials(),
      snapshotStore: snapshots,
    );
    addTearDown(store.dispose);
    await store.load();

    late FakeEngineBridge bridge;
    await tester.pumpWidget(
      AppScope(
        store: store,
        child: MaterialApp(
          home: MonitorPage(
            now: tester.binding.clock.now,
            onExit: () {},
            onConfigure: () {},
            engineFlags: const EngineFlags(
              engine: EngineMode.rust,
              adaptive: false,
              deferThumbnails: true,
            ),
            fallbackLatch: EngineFallbackLatch(),
            bridgeFactory: ({required clock, required latch}) =>
                bridge = FakeEngineBridge(latch: latch),
          ),
        ),
      ),
    );
    await tester.pump();
    bridge.flush();

    bridge.emit(
      EngineStepOutput(
        seq: bridge.nextSeq(),
        effects: const [
          PublishStateEffect(
            pendingOpens: 0,
            adaptive: EngineAdaptiveState.disabled,
            sessions: [],
          ),
        ],
      ),
    );
    await tester.pump();

    final sample = (await tester.runAsync(
      EngineDiagnosticsFeed.instance.read,
    ))!;
    expect(sample.$2, isTrue);
    expect(sample.$1!.engine!.adaptiveEnabled, isFalse);
    expect(sample.$1!.adaptation, const MetricKnown('Desativada'));
    final groups = EngineDiagnosticsRows.from(
      EngineDiagnosticsSnapshot(
        requestedMode: EngineMode.rust,
        effectiveMode: const MetricKnown(EngineMode.rust),
        fallbackReason: null,
        flags: const EngineFlags(adaptive: false),
        live: true,
        sample: sample.$1!,
      ),
      operatingSystem: 'linux',
    );
    final adaptationRow = groups
        .expand((group) => group.rows)
        .firstWhere((row) => row.label == 'Adaptação');
    expect(adaptationRow.value, 'Desativada');

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  for (final delay in [-1, -2]) {
    test(
      'unconfirmed default delay=$delay recovers via eligible peer or self confirmation without retries',
      () {
        fakeAsync((async) {
          final specs = {
            'c1': _CameraSpec('c1')..supportsDiagnostics = false,
            'c2': _CameraSpec('c2'),
            'c3': _CameraSpec('c3'),
          };
          final controller = _controller(async, specs);
          controller.syncLayout(_layoutIntent(specs));
          async.elapse(const Duration(seconds: 6));
          final spec2 = specs['c2']!;
          final spec3 = specs['c3']!;
          controller.updateFocus('c1');
          async.elapse(const Duration(seconds: 1));
          expect(spec2.skipFrames.last, 'nonref');
          final gate = Completer<bool>();
          spec2.keepApplyBudgetGate = true;
          spec2.applyBudgetGate = gate;
          controller.updateFocus(null);
          async.flushMicrotasks();
          expect(spec2.skipFrames.last, 'default');
          expect(spec3.skipFrames.last, 'default');
          if (delay == -2) gate.complete(false);
          async.flushMicrotasks();
          async.elapse(const Duration(seconds: 8));
          expect(spec2.skipFrames, ['default', 'nonref', 'default']);
          for (var i = 0; i < 8; i++) {
            spec3.decodeDrops += 25;
            async.elapse(const Duration(seconds: 5));
          }
          expect(controller.adaptiveStep, isNot(EngineAdaptiveStep.none));
          controller.dispose();
          async.flushMicrotasks();
        });

        fakeAsync((async) {
          final specs = {
            'c1': _CameraSpec('c1')..supportsDiagnostics = false,
            'c2': _CameraSpec('c2'),
          };
          final controller = _controller(async, specs);
          controller.syncLayout(_layoutIntent(specs));
          async.elapse(const Duration(seconds: 6));
          final spec = specs['c2']!;
          controller.updateFocus('c1');
          async.elapse(const Duration(seconds: 1));
          expect(spec.skipFrames.last, 'nonref');
          final gate = Completer<bool>();
          spec.keepApplyBudgetGate = true;
          spec.applyBudgetGate = gate;
          controller.updateFocus(null);
          async.flushMicrotasks();
          expect(spec.skipFrames.last, 'default');
          if (delay == -2) gate.complete(false);
          async.flushMicrotasks();
          async.elapse(const Duration(seconds: 8));
          for (var i = 0; i < 6; i++) {
            spec.decodeDrops += 25;
            async.elapse(const Duration(seconds: 5));
          }
          expect(controller.adaptiveStep, EngineAdaptiveStep.none);
          expect(spec.skipFrames, ['default', 'nonref', 'default']);

          spec.applyBudgetGate = null;
          spec.keepApplyBudgetGate = false;
          if (delay == -1) {
            gate.complete(true);
            async.flushMicrotasks();
          } else {
            controller.updateFocus('c1');
            async.flushMicrotasks();
            controller.updateFocus(null);
            async.flushMicrotasks();
          }
          for (var i = 0; i < 12; i++) {
            spec.decodeDrops += 25;
            async.elapse(const Duration(seconds: 5));
          }
          expect(controller.adaptiveStep, isNot(EngineAdaptiveStep.none));
          controller.dispose();
          async.flushMicrotasks();
        });
      },
    );
  }

  for (final delay in [0, -1, -2]) {
    test(
      'step one recovers cleanly via eligible peer or self default confirmation for delay=$delay',
      () {
        fakeAsync((async) {
          final specs = {
            'c1': _CameraSpec('c1')..supportsDiagnostics = false,
            'c2': _CameraSpec('c2'),
            if (delay != 0) 'c3': _CameraSpec('c3'),
          };
          final controller = _controller(async, specs);
          controller.syncLayout(_layoutIntent(specs));
          async.elapse(const Duration(seconds: 6));
          final spec = specs['c2']!;
          _feedWindows(
            async,
            controller,
            4,
            droppedFrames: 20,
            totalFrames: 100,
          );
          expect(controller.adaptiveStep, EngineAdaptiveStep.deferAndSpace);
          controller.updateFocus('c1');
          async.elapse(const Duration(seconds: 1));
          expect(spec.skipFrames.last, 'nonref');
          final gate = Completer<bool>();
          spec.keepApplyBudgetGate = true;
          spec.applyBudgetGate = gate;
          controller.updateFocus(null);
          async.flushMicrotasks();
          expect(spec.skipFrames.last, 'default');
          if (delay == 0) gate.complete(true);
          if (delay == -2) gate.complete(false);
          async.flushMicrotasks();
          async.elapse(const Duration(seconds: 8));
          for (var i = 0; i < 24; i++) {
            if (delay != 0) {
              spec.decodeDrops += 25;
            }
            async.elapse(const Duration(seconds: 5));
          }
          expect(controller.adaptiveStep, EngineAdaptiveStep.none);
          controller.dispose();
          async.flushMicrotasks();
        });

        if (delay != 0) {
          fakeAsync((async) {
            final specs = {
              'c1': _CameraSpec('c1')..supportsDiagnostics = false,
              'c2': _CameraSpec('c2'),
            };
            final controller = _controller(async, specs);
            controller.syncLayout(_layoutIntent(specs));
            async.elapse(const Duration(seconds: 6));
            final spec = specs['c2']!;
            _feedWindows(
              async,
              controller,
              4,
              droppedFrames: 20,
              totalFrames: 100,
            );
            expect(controller.adaptiveStep, EngineAdaptiveStep.deferAndSpace);
            controller.updateFocus('c1');
            async.elapse(const Duration(seconds: 1));
            final gate = Completer<bool>();
            spec.keepApplyBudgetGate = true;
            spec.applyBudgetGate = gate;
            controller.updateFocus(null);
            async.flushMicrotasks();
            if (delay == -2) gate.complete(false);
            async.elapse(const Duration(seconds: 65));
            expect(controller.adaptiveStep, EngineAdaptiveStep.deferAndSpace);
            spec.applyBudgetGate = null;
            spec.keepApplyBudgetGate = false;
            if (delay == -1) {
              gate.complete(true);
              async.flushMicrotasks();
            } else {
              controller.updateFocus('c1');
              async.flushMicrotasks();
              controller.updateFocus(null);
              async.flushMicrotasks();
            }
            for (var i = 0; i < 24; i++) {
              async.elapse(const Duration(seconds: 5));
            }
            expect(controller.adaptiveStep, EngineAdaptiveStep.none);
            controller.dispose();
            async.flushMicrotasks();
          });
        }
      },
    );
  }

  for (final mode in ['ok', 'never', 'rejected', 'late', 'longPending']) {
    test('focus returns after nonref $mode without stuck background', () {
      fakeAsync((async) {
        final specs = {
          'c1': _CameraSpec('c1')..supportsDiagnostics = false,
          'c2': _CameraSpec('c2'),
        };
        final controller = _controller(async, specs);
        controller.syncLayout(_layoutIntent(specs));
        async.elapse(const Duration(seconds: 6));
        final spec = specs['c2']!;
        final gate = Completer<bool>();
        spec.applyBudgetGate = gate;
        controller.updateFocus('c1');
        async.flushMicrotasks();
        expect(spec.skipFrames.last, 'nonref');
        expect(controller.sessionFor('c2')!.isBackground, isTrue);
        if (mode == 'ok' || mode == 'rejected') gate.complete(mode == 'ok');
        async.elapse(
          Duration(milliseconds: mode == 'longPending' ? 1000 : 200),
        );
        controller.updateFocus(null);
        async.flushMicrotasks();
        expect(controller.sessionFor('c2')!.isBackground, isFalse);
        async.elapse(const Duration(seconds: 2));
        if (mode == 'late') gate.complete(true);
        for (var i = 0; i < 24; i++) {
          spec.decodeDrops += 25;
          async.elapse(const Duration(seconds: 5));
        }
        if (mode == 'ok' || mode == 'rejected') {
          expect(controller.adaptiveStep, isNot(EngineAdaptiveStep.none));
        } else {
          expect(controller.adaptiveStep, EngineAdaptiveStep.none);
          if (mode == 'never' || mode == 'longPending') {
            gate.complete(false);
            async.flushMicrotasks();
          } else {
            controller.updateFocus('c1');
            async.flushMicrotasks();
            controller.updateFocus(null);
            async.flushMicrotasks();
          }
          for (var i = 0; i < 12; i++) {
            spec.decodeDrops += 25;
            async.elapse(const Duration(seconds: 5));
          }
          expect(controller.adaptiveStep, isNot(EngineAdaptiveStep.none));
        }
        controller.dispose();
        async.flushMicrotasks();
      });
    });
  }

  for (final recover in [false, true]) {
    test('pending nonref writes do not accumulate recover=$recover', () {
      fakeAsync((async) {
        final specs = {
          'c1': _CameraSpec('c1')..supportsDiagnostics = false,
          'c2': _CameraSpec('c2'),
        };
        final controller = _controller(async, specs);
        controller.syncLayout(_layoutIntent(specs));
        async.elapse(const Duration(seconds: 6));
        final spec = specs['c2']!;
        final gate = Completer<bool>();
        spec.keepApplyBudgetGate = true;
        spec.applyBudgetGate = gate;
        controller.updateFocus('c1');
        async.elapse(const Duration(seconds: 120));
        final pending = spec.gates.where((g) => !g.isCompleted).length;
        expect(pending, 1);
        expect(spec.gates.toSet().length, 1);
        if (recover) {
          spec.keepApplyBudgetGate = false;
          spec.applyBudgetGate = null;
          spec.gates.last.complete(true);
          async.flushMicrotasks();
          controller.updateFocus(null);
          async.elapse(const Duration(seconds: 12));
          expect(spec.skipFrames.last, 'default');
          expect(controller.sessionFor('c2')!.isBackground, isFalse);
          if (!gate.isCompleted) gate.complete(true);
          async.elapse(const Duration(seconds: 10));
          for (var i = 0; i < 24; i++) {
            spec.decodeDrops += 25;
            async.elapse(const Duration(seconds: 5));
          }
          expect(controller.adaptiveStep, isNot(EngineAdaptiveStep.none));
        }
        controller.dispose();
        async.flushMicrotasks();
      });
    });
  }

  testWidgets(
    'monitor syncs adaptive toggle with local recovery and preserves it across remount',
    (tester) async {
      final recovery = EngineRecovery(
        preference: _InMemoryRecoveryPreference(),
      );
      const cameras = [
        CameraDevice(
          id: 'c1',
          name: 'Cam 1',
          host: '10.0.0.10',
          mainPath: '/cam/c1/main',
          subPath: '/cam/c1/sub',
        ),
      ];
      final repo = MemoryRepository()
        ..value = const AppConfiguration(
          simpleMode: false,
          resourceMode: 'quality',
          defaultStreamMode: 'auto',
          monitorPageSize: 4,
          cameras: cameras,
          layoutId: 'SINGLE',
          slotCameraIds: ['c1'],
          tutorialCompleted: true,
        );
      final store = AppStore(
        repository: repo,
        credentials: MemoryCredentials(),
        snapshotStore: _MemorySnapshots(),
      );
      addTearDown(store.dispose);
      await store.load();

      late FakeEngineBridge bridge;
      Widget buildMonitor() => AppScope(
        store: store,
        child: MaterialApp(
          home: MonitorPage(
            now: tester.binding.clock.now,
            onExit: () {},
            onConfigure: () {},
            engineFlags: const EngineFlags(
              engine: EngineMode.rust,
              adaptive: true,
              deferThumbnails: true,
            ),
            engineRecovery: recovery,
            fallbackLatch: EngineFallbackLatch(),
            bridgeFactory: ({required clock, required latch}) =>
                bridge = FakeEngineBridge(latch: latch),
          ),
        ),
      );

      await tester.pumpWidget(buildMonitor());
      await tester.pump();
      bridge.flush();
      await tester.sendKeyEvent(LogicalKeyboardKey.f3);
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('monitor-adaptive-toggle')));
      await tester.pump();
      expect(recovery.adaptiveOverride.value, isFalse);

      await tester.pumpWidget(const SizedBox());
      await tester.pump();

      await tester.pumpWidget(buildMonitor());
      await tester.pump();
      bridge.flush();
      final sample = (await tester.runAsync(
        EngineDiagnosticsFeed.instance.read,
      ))!;
      expect(sample.$1!.engine!.adaptiveEnabled, isFalse);

      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );

  testWidgets(
    'rust mode reports real openingConnections and queuedOpens through diagnostics feed',
    (tester) async {
      final cameras = [
        for (var i = 1; i <= 4; i++)
          CameraDevice(
            id: 'c$i',
            name: 'Cam $i',
            host: '10.0.0.10',
            mainPath: '/cam/c$i/main',
            subPath: '/cam/c$i/sub',
          ),
      ];
      final repo = MemoryRepository()
        ..value = AppConfiguration(
          simpleMode: false,
          resourceMode: 'quality',
          defaultStreamMode: 'auto',
          monitorPageSize: 4,
          cameras: cameras,
          layoutId: 'GRID_4',
          slotCameraIds: cameras.map((c) => c.id).toList(),
          tutorialCompleted: true,
        );
      final store = AppStore(
        repository: repo,
        credentials: MemoryCredentials(),
        snapshotStore: _MemorySnapshots(),
      );
      addTearDown(store.dispose);
      await store.load();

      late FakeEngineBridge bridge;
      await tester.pumpWidget(
        AppScope(
          store: store,
          child: MaterialApp(
            home: MonitorPage(
              now: tester.binding.clock.now,
              onExit: () {},
              onConfigure: () {},
              playerFactory: const _ScreenshotPlayerFactory([]),
              engineFlags: const EngineFlags(
                engine: EngineMode.rust,
                adaptive: true,
                deferThumbnails: true,
              ),
              fallbackLatch: EngineFallbackLatch(),
              bridgeFactory: ({required clock, required latch}) =>
                  bridge = FakeEngineBridge(latch: latch),
            ),
          ),
        ),
      );
      await tester.pump();
      bridge.flush();

      final layout = bridge.sentBatches
          .expand((batch) => batch)
          .whereType<ReplaceLayoutEvent>()
          .last;
      EngineId sourceAt(int index) => layout.slots[index].source;

      bridge.emit(
        EngineStepOutput(
          seq: bridge.nextSeq(),
          effects: [
            OpenEffect(
              EngineTarget(
                op: EngineId.of(1),
                session: EngineId.of(1),
                generation: EngineId.of(1),
              ),
              source: sourceAt(0),
              revision: EngineId.of(1),
              stream: EngineStreamKind.sub,
              options: const EngineOpenOptions(
                bufferBytes: 512000,
                liveTuning: false,
              ),
              deadlineMs: 10000,
            ),
            OpenEffect(
              EngineTarget(
                op: EngineId.of(2),
                session: EngineId.of(2),
                generation: EngineId.of(1),
              ),
              source: sourceAt(1),
              revision: EngineId.of(1),
              stream: EngineStreamKind.sub,
              options: const EngineOpenOptions(
                bufferBytes: 512000,
                liveTuning: false,
              ),
              deadlineMs: 10000,
            ),
            PublishStateEffect(
              pendingOpens: 2,
              adaptive: EngineAdaptiveState.disabled,
              sessions: [
                EngineSessionView(
                  session: EngineId.of(1),
                  source: sourceAt(0),
                  generation: EngineId.of(1),
                  status: EngineSessionStatus.connecting,
                  ready: false,
                  frameSignal: false,
                  stream: EngineStreamKind.sub,
                ),
                EngineSessionView(
                  session: EngineId.of(2),
                  source: sourceAt(1),
                  generation: EngineId.of(1),
                  status: EngineSessionStatus.connecting,
                  ready: false,
                  frameSignal: false,
                  stream: EngineStreamKind.sub,
                ),
                EngineSessionView(
                  session: EngineId.of(3),
                  source: sourceAt(2),
                  generation: EngineId.of(1),
                  status: EngineSessionStatus.connecting,
                  ready: false,
                  frameSignal: false,
                  stream: EngineStreamKind.sub,
                ),
                EngineSessionView(
                  session: EngineId.of(4),
                  source: sourceAt(3),
                  generation: EngineId.of(1),
                  status: EngineSessionStatus.reconnecting,
                  ready: false,
                  frameSignal: false,
                  stream: EngineStreamKind.sub,
                  retryAtMs: 5000,
                ),
              ],
            ),
          ],
        ),
      );
      await tester.pump();

      final sample = (await tester.runAsync(
        EngineDiagnosticsFeed.instance.read,
      ))!;
      expect(sample.$1!.openingConnections, const MetricKnown(2));
      expect(sample.$1!.queuedOpens, const MetricKnown(1));

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 10));
    },
  );

  test(
    'first adaptive probe populates decoder and droppedFrames without F3',
    () {
      fakeAsync((async) {
        final specs = {
          'c1': _CameraSpec('c1')
            ..decodeDrops = 2
            ..renderDrops = 1,
        };
        final controller = _controller(async, specs);
        controller.syncLayout(_layoutIntent(specs));
        async.elapse(const Duration(seconds: 6));
        expect(specs['c1']!.probeMetricsCalls, greaterThanOrEqualTo(1));
        final session = controller.sessionFor('c1')!;
        expect(session.hardwareDecoder, 'vaapi');
        expect(session.droppedFrames, 3);

        controller.dispose();
        async.flushMicrotasks();
      });
    },
  );

  test(
    'delayed default budget effect does not clear background after refocus',
    () {
      fakeAsync((async) {
        final specs = {
          'c1': _CameraSpec('c1')..supportsDiagnostics = false,
          'c2': _CameraSpec('c2'),
        };
        int clock() => async.elapsed.inMilliseconds;
        late _DelayedOutputBridge delayedBridge;
        final controller = MonitorController(
          flags: const EngineFlags(
            engine: EngineMode.rust,
            adaptive: true,
            openCap: true,
          ),
          sizedTextures: true,
          clock: clock,
          fallbackLatch: EngineFallbackLatch(),
          bridgeFactory: ({required clock, required latch}) => delayedBridge =
              _DelayedOutputBridge(SyncEngineBridge(clock: clock)),
          playbackBuilder:
              ({
                required resolveStream,
                required bufferSize,
                required timeout,
              }) {
                final uri = resolveStream();
                final id = uri.pathSegments[1];
                return _FakePlaybackAdapter(
                  spec: specs[id]!,
                  uri: uri,
                  clock: clock,
                );
              },
        );
        controller.syncLayout(_layoutIntent(specs));
        async.elapse(const Duration(seconds: 6));

        final spec2 = specs['c2']!;
        controller.updateFocus('c1');
        async.flushMicrotasks();
        expect(spec2.skipFrames.last, 'nonref');
        expect(controller.sessionFor('c2')!.isBackground, isTrue);

        delayedBridge.holdNextNormalBudget = true;
        controller.updateFocus(null);
        async.flushMicrotasks();
        expect(delayedBridge.held.length, 1);

        controller.updateFocus('c1');
        expect(controller.sessionFor('c2')!.isBackground, isTrue);

        delayedBridge.releaseHeld();
        expect(controller.sessionFor('c2')!.isBackground, isTrue);

        async.flushMicrotasks();
        expect(controller.sessionFor('c2')!.isBackground, isTrue);
        expect(spec2.skipFrames.last, 'nonref');

        final probesBefore = spec2.probeMetricsCalls;
        for (var i = 0; i < 6; i++) {
          spec2.decodeDrops += 25;
          async.elapse(const Duration(seconds: 5));
        }
        expect(spec2.probeMetricsCalls, probesBefore);
        expect(controller.adaptiveStep, EngineAdaptiveStep.none);

        controller.updateFocus(null);
        async.flushMicrotasks();
        expect(controller.sessionFor('c2')!.isBackground, isFalse);
        expect(spec2.skipFrames.last, 'default');

        for (var i = 0; i < 8; i++) {
          spec2.decodeDrops += 25;
          async.elapse(const Duration(seconds: 5));
        }
        expect(controller.adaptiveStep, isNot(EngineAdaptiveStep.none));

        controller.dispose();
        async.flushMicrotasks();
      });
    },
  );
}

final class _DelayedOutputBridge implements EngineBridge {
  _DelayedOutputBridge(this._inner) {
    _sub = _inner.outputs.listen((output) {
      if (holdNextNormalBudget &&
          output.effects.any(
            (effect) =>
                effect is SetDecodeBudgetEffect &&
                effect.skipFrame == EngineSkipFrame.normal,
          )) {
        holdNextNormalBudget = false;
        held.add(output);
      } else {
        _outputs.add(output);
      }
    });
  }

  final SyncEngineBridge _inner;
  late final StreamSubscription<EngineStepOutput> _sub;
  final _outputs = StreamController<EngineStepOutput>.broadcast(sync: true);
  final held = <EngineStepOutput>[];
  bool holdNextNormalBudget = false;

  void releaseHeld() {
    final pending = List<EngineStepOutput>.of(held);
    held.clear();
    for (final output in pending) {
      _outputs.add(output);
    }
  }

  @override
  EngineBridgeState get state => _inner.state;

  @override
  EngineBridgeFailure? get failure => _inner.failure;

  @override
  Stream<EngineStepOutput> get outputs => _outputs.stream;

  @override
  Stream<EngineBridgeFailure> get failures => _inner.failures;

  @override
  Future<EngineBridgeFailure?> start(EngineConfig config) =>
      _inner.start(config);

  @override
  EngineAdmission submit(EngineEvent event) => _inner.submit(event);

  @override
  Future<void> shutdown() async {
    await _sub.cancel();
    await _outputs.close();
    await _inner.shutdown();
  }
}

final class _ScreenshotPlayerStream extends Fake implements PlayerStream {
  final _error = StreamController<String>.broadcast();
  final _position = StreamController<Duration>.broadcast();
  final _playing = StreamController<bool>.broadcast();
  final _videoParams = StreamController<VideoParams>.broadcast();
  final _width = StreamController<int?>.broadcast();
  final _height = StreamController<int?>.broadcast();

  @override
  Stream<PlayerLog> get log => const Stream.empty();
  @override
  Stream<String> get error => _error.stream;
  @override
  Stream<Duration> get position => _position.stream;
  @override
  Stream<bool> get playing => _playing.stream;
  @override
  Stream<VideoParams> get videoParams => _videoParams.stream;
  @override
  Stream<int?> get width => _width.stream;
  @override
  Stream<int?> get height => _height.stream;
  @override
  Stream<List<String>> get subtitle => const Stream.empty();

  Future<void> close() async {
    await _error.close();
    await _position.close();
    await _playing.close();
    await _videoParams.close();
    await _width.close();
    await _height.close();
  }
}

final class _ScreenshotPlayerState extends Fake implements PlayerState {
  @override
  bool get playing => true;
  @override
  bool get buffering => false;
  @override
  bool get completed => false;
  @override
  int? get width => 1920;
  @override
  int? get height => 1080;
  @override
  Tracks get tracks => const Tracks();
  @override
  Track get track => const Track();
  @override
  VideoParams get videoParams => const VideoParams(w: 1920, h: 1080);
  @override
  List<String> get subtitle => const ['', ''];
}

final class _ScreenshotPlayer extends Fake implements Player {
  _ScreenshotPlayer(this.shotLog);

  final List<String> shotLog;
  final _stream = _ScreenshotPlayerStream();
  final _state = _ScreenshotPlayerState();

  @override
  PlatformPlayer? get platform => null;
  @override
  PlayerStream get stream => _stream;
  @override
  PlayerState get state => _state;

  @override
  Future<void> open(Playable playable, {bool play = true}) async {}

  @override
  Future<void> setAudioTrack(AudioTrack track) async {}

  @override
  Future<Uint8List?> screenshot({
    String? format = 'image/jpeg',
    bool includeLibassSubtitles = false,
  }) async {
    shotLog.add('shot');
    return null;
  }

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() => _stream.close();
}

final class _ScreenshotController extends Fake implements VideoController {
  _ScreenshotController(this.player);

  @override
  final Player player;
  @override
  final notifier = ValueNotifier<PlatformVideoController?>(null);
  @override
  final ValueNotifier<Rect?> rect = ValueNotifier(
    const Rect.fromLTWH(0, 0, 640, 360),
  );
  @override
  final ValueNotifier<int?> id = ValueNotifier(1);

  @override
  Future<void> get waitUntilFirstFrameRendered => Future<void>.value();

  @override
  Future<void> setSize({int? width, int? height}) async {}
}

final class _ScreenshotPlayerFactory extends LegacyPlayerFactory {
  const _ScreenshotPlayerFactory(this.shotLog);

  final List<String> shotLog;

  @override
  Player createPlayer(PlayerConfiguration configuration) =>
      _ScreenshotPlayer(shotLog);

  @override
  VideoController createController(
    Player player,
    VideoControllerConfiguration configuration,
  ) => _ScreenshotController(player);
}

class _InMemoryRecoveryPreference extends EngineRecoveryPreference {
  bool legacyStored = false;
  bool? adaptiveStored;

  @override
  Future<LocalEnginePreferences> readAll() async => LocalEnginePreferences(
    legacyEngine: legacyStored,
    adaptiveEnabled: adaptiveStored,
  );

  @override
  Future<bool> read() async => legacyStored;

  @override
  Future<bool?> readAdaptive() async => adaptiveStored;

  @override
  Future<bool> write(bool legacyEngine) async {
    legacyStored = legacyEngine;
    return true;
  }

  @override
  Future<bool> writeAdaptive(bool? enabled) async {
    adaptiveStored = enabled;
    return true;
  }
}
