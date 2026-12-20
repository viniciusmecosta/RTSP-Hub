import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rtsp_hub/app/data/app_configuration.dart';
import 'package:rtsp_hub/app/state/app_store.dart';
import 'package:rtsp_hub/features/camera_catalog/data/camera_snapshot_store.dart';
import 'package:rtsp_hub/features/camera_catalog/domain/camera_device.dart';
import 'package:rtsp_hub/features/monitor/application/engine/engine_flags.dart';
import 'package:rtsp_hub/features/monitor/application/rtsp_session.dart';
import 'package:rtsp_hub/features/monitor/presentation/monitor_page.dart';

import 'global_connection_backup_test.dart'
    show MemoryRepository, MemoryCredentials;

final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==',
);

class _Snapshots extends CameraSnapshotStore {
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

class _Session extends RtspSession {
  _Session({
    required super.camera,
    required super.password,
    required super.defaultPort,
    required super.bufferMs,
    required super.useMainStream,
    required this.shots,
  });

  final List<(_Session, Completer<Uint8List?>)> shots;

  @override
  Future<void> start() async {}

  @override
  Future<Uint8List?> screenshot() {
    final shot = Completer<Uint8List?>();
    shots.add((this, shot));
    return shot.future;
  }

  void render() => firstFrameRendered.value = true;
}

class _Monitor {
  _Monitor(this.store, this.snapshots, this.sessions, this.shots);

  final AppStore store;
  final _Snapshots snapshots;
  final List<_Session> sessions;
  final List<(_Session, Completer<Uint8List?>)> shots;

  _Session current(String id) =>
      sessions.lastWhere((session) => session.camera.id == id);

  List<String> get shotIds => [for (final shot in shots) shot.$1.camera.id];

  DateTime? capturedAt(String id) =>
      store.cameras.firstWhere((camera) => camera.id == id).thumbnailCapturedAt;
}

Future<_Monitor> _openMonitor(WidgetTester tester, {bool defer = true}) async {
  final cameras = List.generate(
    4,
    (index) => CameraDevice(
      id: 'cam-$index',
      name: 'Câmera $index',
      host: '10.0.0.${index + 1}',
      mainPath: '/main',
      subPath: '/sub',
    ),
  );
  final repo = MemoryRepository()
    ..value = AppConfiguration(
      simpleMode: false,
      resourceMode: 'balanced',
      cameras: cameras,
      layoutId: 'GRID_4',
      slotCameraIds: cameras.map((camera) => camera.id).toList(),
      tutorialCompleted: true,
    );
  final snapshots = _Snapshots();
  final store = AppStore(
    repository: repo,
    credentials: MemoryCredentials(),
    snapshotStore: snapshots,
  );
  addTearDown(store.dispose);
  await store.load();
  final sessions = <_Session>[];
  final shots = <(_Session, Completer<Uint8List?>)>[];
  await tester.pumpWidget(
    AppScope(
      store: store,
      child: MaterialApp(
        home: MonitorPage(
          now: tester.binding.clock.now,
          onExit: () {},
          onConfigure: () {},
          engineFlags: EngineFlags(
            engine: EngineMode.legacy,
            deferThumbnails: defer,
          ),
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
                final session = _Session(
                  camera: camera,
                  password: password,
                  defaultPort: defaultPort,
                  bufferMs: bufferMs,
                  useMainStream: useMainStream,
                  shots: shots,
                );
                sessions.add(session);
                return session;
              },
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(seconds: 3));
  await tester.pump();
  return _Monitor(store, snapshots, sessions, shots);
}

Future<void> _close(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 3));
}

Future<void> _settleDecode(WidgetTester tester) async {
  for (var i = 0; i < 5; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump();
  }
}

void main() {
  testWidgets('waits 600 ms of grid stability before the first capture', (
    tester,
  ) async {
    final monitor = await _openMonitor(tester);
    expect(monitor.sessions, hasLength(4));
    monitor.current('cam-0').render();
    await tester.pump(const Duration(milliseconds: 400));
    monitor.current('cam-1').render();
    await tester.pump(const Duration(milliseconds: 599));
    expect(monitor.shots, isEmpty);
    await tester.pump(const Duration(milliseconds: 1));
    expect(monitor.shotIds, ['cam-0']);
    await _close(tester);
  });

  testWidgets('captures one camera at a time', (tester) async {
    final monitor = await _openMonitor(tester);
    for (final id in ['cam-0', 'cam-1', 'cam-2', 'cam-3']) {
      monitor.current(id).render();
    }
    await tester.pump(const Duration(milliseconds: 600));
    expect(monitor.shotIds, ['cam-0']);
    await tester.pump(const Duration(seconds: 2));
    expect(monitor.shotIds, ['cam-0']);
    monitor.shots.last.$2.complete(null);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 599));
    expect(monitor.shotIds, ['cam-0']);
    await tester.pump(const Duration(milliseconds: 1));
    expect(monitor.shotIds, ['cam-0', 'cam-1']);
    monitor.shots.last.$2.complete(null);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(monitor.shotIds, ['cam-0', 'cam-1', 'cam-2']);
    await _close(tester);
  });

  testWidgets('a grid change never starts a second concurrent capture', (
    tester,
  ) async {
    final monitor = await _openMonitor(tester);
    monitor.current('cam-0').render();
    await tester.pump(const Duration(milliseconds: 600));
    expect(monitor.shotIds, ['cam-0']);
    monitor.current('cam-1').render();
    await tester.pump(const Duration(seconds: 2));
    expect(monitor.shotIds, ['cam-0']);
    monitor.shots.first.$2.complete(null);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(monitor.shotIds, ['cam-0', 'cam-1']);
    await _close(tester);
  });

  testWidgets('a grid change restarts the wait and discards the capture', (
    tester,
  ) async {
    final monitor = await _openMonitor(tester);
    monitor.current('cam-0').render();
    await tester.pump(const Duration(milliseconds: 600));
    expect(monitor.shotIds, ['cam-0']);
    monitor.current('cam-1').render();
    monitor.shots.first.$2.complete(Uint8List.fromList(_png));
    await _settleDecode(tester);
    expect(monitor.capturedAt('cam-0'), isNull);
    expect(monitor.snapshots.saved, isEmpty);
    await tester.pump(const Duration(milliseconds: 600));
    expect(monitor.shotIds, ['cam-0', 'cam-1']);
    await _close(tester);
  });

  testWidgets('a replaced session never stores the stale frame', (
    tester,
  ) async {
    final monitor = await _openMonitor(tester);
    final stale = monitor.current('cam-0')..render();
    await tester.pump(const Duration(milliseconds: 600));
    expect(monitor.shots.single.$1, same(stale));
    await tester.tap(find.byKey(const ValueKey('monitor-camera-slot-0')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byKey(const ValueKey('monitor-stream-hd')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final fresh = monitor.current('cam-0');
    expect(fresh, isNot(same(stale)));
    monitor.shots.single.$2.complete(Uint8List.fromList(_png));
    await _settleDecode(tester);
    expect(monitor.snapshots.saved, isEmpty);
    expect(monitor.capturedAt('cam-0'), isNull);
    await tester.pump(const Duration(seconds: 2));
    expect(monitor.shots, hasLength(1));

    fresh.render();
    await tester.pump(const Duration(milliseconds: 600));
    expect(monitor.shots, hasLength(2));
    expect(monitor.shots.last.$1, same(fresh));
    monitor.shots.last.$2.complete(Uint8List.fromList(_png));
    await _settleDecode(tester);
    expect(monitor.snapshots.saved.keys, ['cam-0']);
    expect(monitor.capturedAt('cam-0'), isNotNull);
    await _close(tester);
  });

  testWidgets('pausing the app cancels the pending capture', (tester) async {
    final monitor = await _openMonitor(tester);
    monitor.current('cam-0').render();
    await tester.pump(const Duration(milliseconds: 300));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pump(const Duration(seconds: 2));
    expect(monitor.shots, isEmpty);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump(const Duration(seconds: 3));
    expect(monitor.shots, isEmpty);
    await _close(tester);
  });

  testWidgets('disabled deferral keeps the per-camera capture', (tester) async {
    final monitor = await _openMonitor(tester, defer: false);
    for (final id in ['cam-0', 'cam-1', 'cam-2']) {
      monitor.current(id).render();
    }
    await tester.pump(const Duration(milliseconds: 600));
    expect(monitor.shotIds, ['cam-0', 'cam-1', 'cam-2']);
    await _close(tester);
  });

  testWidgets('a screenshot timeout does not cancel the underlying capture', (
    tester,
  ) async {
    final monitor = await _openMonitor(tester);
    monitor.current('cam-0').render();
    monitor.current('cam-1').render();
    await tester.pump(const Duration(milliseconds: 600));
    expect(monitor.shots, hasLength(1));
    await tester.pump(const Duration(milliseconds: 3601));
    final parallel = monitor.shots.where((shot) => !shot.$2.isCompleted).length;
    for (final shot in monitor.shots) {
      shot.$2.complete(null);
    }
    await _close(tester);
    expect(parallel, 1);
  });

  testWidgets('a frame invalidated during PNG conversion is discarded', (
    tester,
  ) async {
    final monitor = await _openMonitor(tester);
    monitor.current('cam-0').render();
    await tester.pump(const Duration(milliseconds: 600));
    monitor.shots.single.$2.complete(Uint8List.fromList(_png));
    await tester.idle();
    expect(monitor.snapshots.saved, isEmpty);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await _settleDecode(tester);
    final saved = monitor.snapshots.saved.length;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await _close(tester);
    expect(saved, 0);
  });

  testWidgets(
    'a session swapped during PNG conversion cannot persist its old frame',
    (tester) async {
      final monitor = await _openMonitor(tester);
      final stale = monitor.current('cam-0')..render();
      await tester.pump(const Duration(milliseconds: 600));
      await tester.tap(find.byKey(const ValueKey('monitor-camera-slot-0')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(monitor.current('cam-0'), same(stale));
      monitor.shots.single.$2.complete(Uint8List.fromList(_png));
      await tester.idle();
      expect(monitor.snapshots.saved, isEmpty);
      await tester.tap(find.byKey(const ValueKey('monitor-stream-hd')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(monitor.current('cam-0'), isNot(same(stale)));
      await _settleDecode(tester);
      final saved = monitor.snapshots.saved.length;
      await _close(tester);
      expect(saved, 0);
    },
  );

  testWidgets(
    'after replacing a session with a stuck screenshot the queue must make progress',
    (tester) async {
      final monitor = await _openMonitor(tester);
      final stale = monitor.current('cam-0')..render();
      monitor.current('cam-1').render();
      await tester.pump(const Duration(milliseconds: 600));
      expect(monitor.shots.single.$1, same(stale));
      await tester.tap(find.byKey(const ValueKey('monitor-camera-slot-0')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.byKey(const ValueKey('monitor-stream-hd')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final fresh = monitor.current('cam-0');
      expect(fresh, isNot(same(stale)));
      fresh.render();
      await tester.pump(const Duration(minutes: 2));
      final blocked = monitor.shots.length;
      monitor.shots.first.$2.complete(null);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      expect(monitor.shots.length, greaterThan(1));
      for (final shot in monitor.shots.skip(1)) {
        if (!shot.$2.isCompleted) shot.$2.complete(null);
      }
      await _close(tester);
      expect(blocked, greaterThan(1));
    },
  );
}
