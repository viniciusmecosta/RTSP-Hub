import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rtsp_hub/app/data/app_configuration.dart';
import 'package:rtsp_hub/app/state/app_store.dart';
import 'package:rtsp_hub/features/camera_catalog/domain/camera_device.dart';
import 'package:rtsp_hub/features/monitor/application/diagnostics/session_metrics.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_bridge.dart';
import 'package:rtsp_hub/features/monitor/application/engine/engine_diagnostics.dart';
import 'package:rtsp_hub/features/monitor/application/engine/engine_flags.dart';
import 'package:rtsp_hub/features/monitor/application/rtsp_connection_coordinator.dart';
import 'package:rtsp_hub/features/monitor/application/rtsp_session.dart';
import 'package:rtsp_hub/features/monitor/presentation/monitor_page.dart';
import 'package:rtsp_hub/features/settings/application/engine_diagnostics_source.dart';
import 'package:rtsp_hub/shared/platform/device_environment.dart';

import 'global_connection_backup_test.dart'
    show MemoryRepository, MemoryCredentials;

class _FakeSession extends RtspSession {
  _FakeSession({
    required super.camera,
    required super.password,
    required super.defaultPort,
    required super.bufferMs,
    required super.useMainStream,
    required RtspConnectionCoordinator connectionCoordinator,
    required int connectionPriority,
  });

  @override
  Future<void> start() async {}
}

Future<AppStore> _store() async {
  const cameras = [
    CameraDevice(
      id: 'cam-0',
      name: 'Entrada',
      host: '10.0.0.1',
      mainPath: '/main',
      subPath: '/sub',
    ),
    CameraDevice(
      id: 'cam-1',
      name: 'Garagem',
      host: '10.0.0.2',
      mainPath: '/main',
      subPath: '/sub',
    ),
  ];
  final store = AppStore(
    repository: MemoryRepository()
      ..value = const AppConfiguration(
        simpleMode: false,
        cameras: cameras,
        layoutId: 'GRID_4',
        slotCameraIds: ['cam-0', 'cam-1', null, null],
        tutorialCompleted: true,
      ),
    credentials: MemoryCredentials(),
  );
  await store.load();
  return store;
}

Widget _monitor(
  AppStore store, {
  required EngineFlags flags,
  required EngineFallbackLatch latch,
  required List<MonitorEngineDiagnostics> reports,
  required List<int> bridgeCalls,
}) => DeviceEnvironmentScope(
  environment: const DeviceEnvironment(),
  child: AppScope(
    store: store,
    child: MaterialApp(
      home: MonitorPage(
        onExit: () {},
        onConfigure: () {},
        engineFlags: flags,
        fallbackLatch: latch,
        bridgeFactory: ({required clock, required latch}) {
          bridgeCalls.add(1);
          throw StateError('bridge must not be created');
        },
        onDiagnostics: reports.add,
        sessionFactory:
            ({
              required camera,
              required password,
              required defaultPort,
              required bufferMs,
              required useMainStream,
              required connectionCoordinator,
              required connectionPriority,
            }) => _FakeSession(
              camera: camera,
              password: password,
              defaultPort: defaultPort,
              bufferMs: bufferMs,
              useMainStream: useMainStream,
              connectionCoordinator: connectionCoordinator,
              connectionPriority: connectionPriority,
            ),
      ),
    ),
  ),
);

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(seconds: 3));
  await tester.pump();
}

void main() {
  testWidgets('with the emergency flags the monitor opens without Rust', (
    tester,
  ) async {
    final store = await _store();
    addTearDown(store.dispose);
    final latch = EngineFallbackLatch();
    final reports = <MonitorEngineDiagnostics>[];
    final bridgeCalls = <int>[];
    await tester.pumpWidget(
      _monitor(
        store,
        flags: EngineFlags.emergencyLegacy,
        latch: latch,
        reports: reports,
        bridgeCalls: bridgeCalls,
      ),
    );
    await _settle(tester);
    expect(bridgeCalls, isEmpty);
    expect(latch.tripped, isFalse);
    expect(reports, isNotEmpty);
    expect(reports.last.requestedMode, EngineMode.legacy);
    expect(reports.last.effectiveMode, EngineMode.legacy);
    expect(reports.last.fallbackReason, isNull);
    await tester.pumpWidget(const SizedBox());
    await _settle(tester);
    expect(bridgeCalls, isEmpty);
    expect(latch.tripped, isFalse);
  });

  testWidgets('without the emergency flags the library lookup does happen', (
    tester,
  ) async {
    final store = await _store();
    addTearDown(store.dispose);
    final latch = EngineFallbackLatch();
    final reports = <MonitorEngineDiagnostics>[];
    await tester.pumpWidget(
      DeviceEnvironmentScope(
        environment: const DeviceEnvironment(),
        child: AppScope(
          store: store,
          child: MaterialApp(
            home: MonitorPage(
              onExit: () {},
              onConfigure: () {},
              engineFlags: const EngineFlags(),
              fallbackLatch: latch,
              onDiagnostics: reports.add,
              sessionFactory:
                  ({
                    required camera,
                    required password,
                    required defaultPort,
                    required bufferMs,
                    required useMainStream,
                    required connectionCoordinator,
                    required connectionPriority,
                  }) => _FakeSession(
                    camera: camera,
                    password: password,
                    defaultPort: defaultPort,
                    bufferMs: bufferMs,
                    useMainStream: useMainStream,
                    connectionCoordinator: connectionCoordinator,
                    connectionPriority: connectionPriority,
                  ),
            ),
          ),
        ),
      ),
    );
    await _settle(tester);
    expect(
      latch.tripped || reports.last.effectiveMode == EngineMode.rust,
      isTrue,
    );
    await tester.pumpWidget(const SizedBox());
    await _settle(tester);
  });

  testWidgets('the monitor feeds the settings diagnostics while mounted', (
    tester,
  ) async {
    final store = await _store();
    addTearDown(store.dispose);
    final feed = EngineDiagnosticsFeed.instance;
    await tester.pumpWidget(
      _monitor(
        store,
        flags: EngineFlags.emergencyLegacy,
        latch: EngineFallbackLatch(),
        reports: [],
        bridgeCalls: [],
      ),
    );
    await _settle(tester);
    expect(feed.attached, isTrue);
    final live = (await tester.runAsync(feed.read))!;
    expect(live.$2, isTrue);
    expect(live.$1!.engine!.effectiveMode, EngineMode.legacy);
    expect(live.$1!.sessions, const MetricKnown(2));
    expect(live.$1!.fpsObserved, isA<MetricUnavailable<double>>());
    expect(live.$1!.adaptation, isA<MetricUnavailable<String>>());
    await tester.pumpWidget(const SizedBox());
    await _settle(tester);
    expect(feed.attached, isFalse);
    final last = (await tester.runAsync(feed.read))!;
    expect(last.$2, isFalse);
    expect(last.$1!.sessions, const MetricKnown(2));
  });
}
