import 'package:flutter_test/flutter_test.dart';
import 'package:fake_async/fake_async.dart';
import 'package:rtsp_hub/features/camera_catalog/domain/camera_device.dart';
import 'package:rtsp_hub/features/monitor/application/rtsp_session.dart';
import 'package:rtsp_hub/features/monitor/application/rtsp_connection_coordinator.dart';

void main() {
  group('open gate', () {
    test('grants every open immediately without a cap', () {
      fakeAsync((clock) {
        final coordinator = RtspConnectionCoordinator(spacing: Duration.zero);
        final leases = <RtspConnectionLease?>[];
        for (var i = 0; i < 5; i++) {
          coordinator
              .requestOpen(timeout: const Duration(seconds: 16))
              .ready
              .then(leases.add);
        }
        clock.flushMicrotasks();
        expect(coordinator.capsOpens, isFalse);
        expect(leases.whereType<RtspConnectionLease>(), hasLength(5));
        coordinator.dispose();
        expect(clock.pendingTimers, isEmpty);
      });
    });

    test('caps opens, prefers priority and frees on release or timeout', () {
      fakeAsync((clock) {
        final coordinator = RtspConnectionCoordinator(spacing: Duration.zero)
          ..configure(maxConcurrent: 1, spacing: Duration.zero, maxOpens: 2);
        final granted = <String, RtspConnectionLease?>{};
        void open(String name, {int priority = 0}) => coordinator
            .requestOpen(
              priority: priority,
              timeout: const Duration(seconds: 16),
            )
            .ready
            .then((lease) => granted[name] = lease);
        open('a');
        open('b');
        open('c');
        open('focus', priority: 10);
        clock.flushMicrotasks();
        expect(granted.keys, ['a', 'b']);
        expect(coordinator.openingConnections, 2);
        expect(coordinator.queuedOpens, 2);
        granted['a']!.release();
        clock.flushMicrotasks();
        expect(granted.keys, ['a', 'b', 'focus']);
        clock.elapse(const Duration(seconds: 16));
        expect(granted.keys, ['a', 'b', 'focus', 'c']);
        coordinator.dispose();
        expect(coordinator.openingConnections, 0);
        expect(clock.pendingTimers, isEmpty);
      });
    });

    test('cancel and dispose resolve queued opens with null', () {
      fakeAsync((clock) {
        final coordinator = RtspConnectionCoordinator(spacing: Duration.zero)
          ..configure(maxConcurrent: 1, spacing: Duration.zero, maxOpens: 1);
        final results = <RtspConnectionLease?>[];
        coordinator
            .requestOpen(timeout: const Duration(seconds: 16))
            .ready
            .then(results.add);
        final cancelled = coordinator.requestOpen(
          timeout: const Duration(seconds: 16),
        );
        cancelled.ready.then(results.add);
        coordinator
            .requestOpen(timeout: const Duration(seconds: 16))
            .ready
            .then(results.add);
        clock.flushMicrotasks();
        cancelled.cancel();
        clock.flushMicrotasks();
        expect(results, hasLength(2));
        expect(results.last, isNull);
        expect(coordinator.queuedOpens, 1);
        coordinator.dispose();
        clock.flushMicrotasks();
        expect(results, hasLength(3));
        expect(results.last, isNull);
        expect(clock.pendingTimers, isEmpty);
      });
    });

    test('lifting the cap drains waiting opens', () {
      fakeAsync((clock) {
        final coordinator = RtspConnectionCoordinator(spacing: Duration.zero)
          ..configure(maxConcurrent: 1, spacing: Duration.zero, maxOpens: 1);
        var granted = 0;
        for (var i = 0; i < 3; i++) {
          coordinator
              .requestOpen(timeout: const Duration(seconds: 16))
              .ready
              .then((_) => granted++);
        }
        clock.flushMicrotasks();
        expect(granted, 1);
        coordinator.configure(maxConcurrent: 1, spacing: Duration.zero);
        clock.flushMicrotasks();
        expect(granted, 3);
        coordinator.dispose();
      });
    });
  });

  test('disposing cancels deadlines for active preparations', () {
    fakeAsync((clock) {
      final coordinator = RtspConnectionCoordinator(spacing: Duration.zero);
      coordinator.request();
      clock.flushMicrotasks();
      expect(coordinator.activeConnections, 1);
      expect(clock.pendingTimers, hasLength(1));
      coordinator.dispose();
      expect(coordinator.activeConnections, 0);
      expect(clock.pendingTimers, isEmpty);
    });
  });

  test('a stalled preparation cannot retain the connection queue', () {
    fakeAsync((clock) {
      final coordinator = RtspConnectionCoordinator(
        maxConcurrent: 1,
        spacing: Duration.zero,
      );
      RtspConnectionLease? first;
      RtspConnectionLease? healthy;
      coordinator.request().ready.then((lease) => first = lease);
      coordinator.request().ready.then((lease) => healthy = lease);
      clock.flushMicrotasks();
      expect(first, isNotNull);
      expect(healthy, isNull);
      clock.elapse(const Duration(seconds: 2));
      expect(healthy, isNotNull);
      expect(coordinator.queuedConnections, 0);
      first!.release();
      expect(coordinator.activeConnections, 1);
      healthy!.release();
      expect(coordinator.activeConnections, 0);
      coordinator.dispose();
      expect(clock.pendingTimers, isEmpty);
    });
  });
  for (final dispose in [false, true]) {
    test(
      'cancels a queued native session when ${dispose ? 'disposed' : 'paused'}',
      () async {
        final coordinator = RtspConnectionCoordinator(
          maxConcurrent: 1,
          spacing: Duration.zero,
        );
        addTearDown(coordinator.dispose);
        final active = await coordinator.request().ready;
        addTearDown(active!.release);
        final session = RtspSession(
          camera: const CameraDevice(
            id: 'a',
            name: 'Entrada',
            host: '10.0.0.2',
            mainPath: '/main',
          ),
          password: null,
          defaultPort: 554,
          bufferMs: 180,
          useMainStream: false,
          connectionCoordinator: coordinator,
        );
        addTearDown(session.disposeSession);
        final starting = session.start();
        expect(coordinator.queuedConnections, 1);
        if (dispose) {
          await session.disposeSession();
        } else {
          await session.pause();
        }
        await starting;
        expect(coordinator.queuedConnections, 0);
        expect(session.player, isNull);
        if (!dispose) expect(session.status.value, CameraPlaybackStatus.paused);
      },
    );
  }

  test(
    'limits handshakes while permitting unlimited running streams',
    () async {
      final coordinator = RtspConnectionCoordinator(
        maxConcurrent: 1,
        spacing: Duration.zero,
      );
      addTearDown(coordinator.dispose);
      final first = await coordinator.request().ready;
      final second = coordinator.request();
      expect(coordinator.activeConnections, 1);
      expect(coordinator.queuedConnections, 1);
      first!.release();
      final next = await second.ready;
      expect(coordinator.activeConnections, 1);
      first.release();
      expect(coordinator.activeConnections, 1);
      next!.release();
      expect(coordinator.activeConnections, 0);
      for (var i = 0; i < 32; i++) {
        final lease = await coordinator.request().ready;
        lease!.release();
      }
    },
  );

  test('focus is prioritized and cancelled requests never open', () async {
    final coordinator = RtspConnectionCoordinator(
      maxConcurrent: 1,
      spacing: Duration.zero,
    );
    addTearDown(coordinator.dispose);
    final active = await coordinator.request().ready;
    final normal = coordinator.request();
    final cancelled = coordinator.request();
    final focus = coordinator.request(priority: 10);
    cancelled.cancel();
    expect(await cancelled.ready, isNull);
    active!.release();
    final focused = await focus.ready;
    expect(coordinator.queuedConnections, 1);
    focused!.release();
    (await normal.ready)!.release();
    expect(coordinator.activeConnections, 0);
  });

  test(
    'disposing releases pending requests without starting new players',
    () async {
      final coordinator = RtspConnectionCoordinator(
        maxConcurrent: 1,
        spacing: Duration.zero,
      );
      final active = await coordinator.request().ready;
      final waiting = coordinator.request();
      coordinator.dispose();
      expect(await waiting.ready, isNull);
      expect(await coordinator.request().ready, isNull);
      active!.release();
      expect(coordinator.activeConnections, 0);
    },
  );

  test('spaces the starts of simultaneous reconnections', () async {
    final coordinator = RtspConnectionCoordinator(
      maxConcurrent: 2,
      spacing: const Duration(milliseconds: 40),
    );
    addTearDown(coordinator.dispose);
    final first = await coordinator.request().ready;
    final clock = Stopwatch()..start();
    final second = await coordinator.request().ready;
    expect(clock.elapsedMilliseconds, greaterThanOrEqualTo(30));
    first!.release();
    second!.release();
  });
}
