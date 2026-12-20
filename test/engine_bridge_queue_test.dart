import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_abi.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_bridge.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_envelope.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_event_queue.dart';

EngineTarget _target(int session, [int generation = 1, int op = 1]) =>
    EngineTarget(
      session: EngineId.of(session),
      generation: EngineId.of(generation),
      op: EngineId.of(op),
    );

ReplaceLayoutEvent _layout(int revision) =>
    ReplaceLayoutEvent(pageRevision: EngineId.of(revision));

void main() {
  test('resize and sample aggregate by key and keep the latest value', () {
    final queue = EngineEventQueue();
    expect(
      queue.add(const ResizeEvent(slot: 0, width: 100, height: 100)),
      EngineAdmission.accepted,
    );
    expect(
      queue.add(const ResizeEvent(slot: 1, width: 50, height: 50)),
      EngineAdmission.accepted,
    );
    expect(
      queue.add(const ResizeEvent(slot: 0, width: 200, height: 120)),
      EngineAdmission.coalesced,
    );
    expect(
      queue.add(SampleEvent(_target(1), positionMs: 1)),
      EngineAdmission.accepted,
    );
    expect(
      queue.add(SampleEvent(_target(1), positionMs: 2)),
      EngineAdmission.coalesced,
    );
    expect(
      queue.add(SampleEvent(_target(1, 2), positionMs: 3)),
      EngineAdmission.accepted,
    );

    final events = queue.drain();
    expect(events, hasLength(4));
    expect(events.whereType<ResizeEvent>().map((e) => (e.slot, e.width)), [
      (1, 50),
      (0, 200),
    ]);
    expect(events.whereType<SampleEvent>().map((e) => e.positionMs), [2, 3]);
  });

  test('only the latest layout revision is kept', () {
    final queue = EngineEventQueue()
      ..add(_layout(1))
      ..add(ClosedEvent(_target(1)))
      ..add(_layout(2))
      ..add(_layout(3));
    final events = queue.drain();
    expect(events, hasLength(2));
    expect(events.first, isA<ClosedEvent>());
    expect((events.last as ReplaceLayoutEvent).pageRevision, EngineId.of(3));
  });

  test('pause cancels pending samples and ticks but keeps facts', () {
    final queue = EngineEventQueue()
      ..add(SampleEvent(_target(1)))
      ..add(const TickEvent())
      ..add(OpenedEvent(_target(1)))
      ..add(const ResizeEvent(slot: 0, width: 1, height: 1))
      ..add(const LifecycleEvent(active: false));
    expect(queue.drain().map((e) => e.runtimeType), [
      OpenedEvent,
      ResizeEvent,
      LifecycleEvent,
    ]);
  });

  test('control events use the reserve after the normal capacity fills', () {
    final queue = EngineEventQueue();
    for (var i = 0; i < EngineLimits.pendingEvents; i++) {
      expect(queue.add(OpenedEvent(_target(i + 1))), EngineAdmission.accepted);
    }
    for (var i = 0; i < EngineLimits.controlReserve; i++) {
      expect(queue.add(ClosedEvent(_target(i + 1))), EngineAdmission.accepted);
    }
    expect(
      queue.length,
      EngineLimits.pendingEvents + EngineLimits.controlReserve,
    );
    expect(queue.frozen, isFalse);
  });

  test('droppable samples are dropped and evicted when the queue is full', () {
    final queue = EngineEventQueue(pendingCapacity: 2, controlReserve: 1)
      ..add(SampleEvent(_target(1)))
      ..add(OpenedEvent(_target(2)));
    expect(queue.add(SampleEvent(_target(3))), EngineAdmission.dropped);
    expect(queue.add(OpenedEvent(_target(4))), EngineAdmission.accepted);
    expect(queue.add(ClosedEvent(_target(5))), EngineAdmission.accepted);
    expect(queue.drain().map((e) => e.runtimeType), [
      OpenedEvent,
      OpenedEvent,
      ClosedEvent,
    ]);
  });

  test('an obligatory event that does not fit freezes admissions', () {
    final queue = EngineEventQueue(pendingCapacity: 1, controlReserve: 1)
      ..add(OpenedEvent(_target(1)));
    expect(queue.add(OpenedEvent(_target(2))), EngineAdmission.rejected);
    expect(queue.frozen, isTrue);
    expect(queue.add(ClosedEvent(_target(1))), EngineAdmission.rejected);
  });

  test(
    'a close that does not fit in the reserve freezes instead of vanishing',
    () {
      final queue = EngineEventQueue(pendingCapacity: 1, controlReserve: 1)
        ..add(OpenedEvent(_target(1)))
        ..add(ClosedEvent(_target(2)));
      expect(queue.add(ClosedEvent(_target(3))), EngineAdmission.rejected);
      expect(queue.frozen, isTrue);
      expect(queue.drain(), hasLength(2));
    },
  );

  test('alarm keeps a single timer for the latest deadline', () {
    fakeAsync((async) {
      var ticks = 0;
      final alarm = EngineAlarm(
        clock: () => async.elapsed.inMilliseconds,
        onDue: () => ticks++,
      );
      alarm.schedule(100);
      alarm.schedule(50);
      async.elapse(const Duration(milliseconds: 60));
      expect(ticks, 1);
      alarm.schedule(200);
      alarm.cancel();
      async.elapse(const Duration(milliseconds: 500));
      expect(ticks, 1);
      alarm.schedule(10);
      async.flushTimers();
      expect(ticks, 2);
      expect(async.pendingTimers, isEmpty);
    });
  });

  test('fake bridge aggregates, flushes and records fallback once', () async {
    final latch = EngineFallbackLatch();
    final bridge = FakeEngineBridge(latch: latch);
    final failures = <EngineBridgeFailure>[];
    bridge.failures.listen(failures.add);
    expect(await bridge.start(EngineConfig(epoch: EngineId.of(1))), isNull);
    bridge
      ..submit(SampleEvent(_target(1), positionMs: 1))
      ..submit(SampleEvent(_target(1), positionMs: 2))
      ..submit(ClosedEvent(_target(2)));
    expect(bridge.flush(), hasLength(2));
    bridge.submit(ClosedEvent(_target(3)));
    bridge.fail(EngineFallbackReason.timeout);
    bridge.fail(EngineFallbackReason.isolateLost);
    expect(latch.reason, EngineFallbackReason.timeout);
    expect(failures.single.undelivered.single, isA<ClosedEvent>());
    expect(bridge.submit(const TickEvent()), EngineAdmission.rejected);
    final second = FakeEngineBridge(latch: latch);
    final failure = await second.start(EngineConfig(epoch: EngineId.of(2)));
    expect(failure?.reason, EngineFallbackReason.timeout);
    await bridge.shutdown();
    await second.shutdown();
  });

  test(
    'a replaced layout keeps same-source sizes after it and drops others',
    () {
      ReplaceLayoutEvent sources(int revision, List<int> ids) =>
          ReplaceLayoutEvent(
            pageRevision: EngineId.of(revision),
            slots: [
              for (final id in ids)
                EngineSlot(
                  source: EngineId.of(id),
                  visible: true,
                  hasSubStream: false,
                  revision: EngineId.of(1),
                ),
            ],
          );
      final queue = EngineEventQueue()
        ..add(const ResizeEvent(slot: 2, width: 9, height: 9))
        ..add(sources(1, [1, 2]))
        ..add(ClosedEvent(_target(7)))
        ..add(const ResizeEvent(slot: 0, width: 200, height: 100))
        ..add(const ResizeEvent(slot: 1, width: 300, height: 100));
      expect(queue.add(sources(2, [1, 5])), EngineAdmission.coalesced);
      expect(queue.add(sources(1, [9])), EngineAdmission.coalesced);
      final events = queue.drain();
      expect(events.map((e) => e.runtimeType), [
        ResizeEvent,
        ClosedEvent,
        ReplaceLayoutEvent,
        ResizeEvent,
      ]);
      expect((events[2] as ReplaceLayoutEvent).pageRevision, EngineId.of(2));
      expect((events.last as ResizeEvent).slot, 0);
    },
  );

  test('a terminal sample keeps control priority across pause', () {
    final queue = EngineEventQueue()
      ..add(SampleEvent(_target(1), endOfStream: true))
      ..add(SampleEvent(_target(1), positionMs: 5))
      ..add(const LifecycleEvent(active: false));
    final events = queue.drain();
    expect(events, hasLength(2));
    expect((events.first as SampleEvent).endOfStream, isTrue);
    expect(events.first.isControl, isTrue);
  });

  test('invalid events are refused at admission without freezing', () {
    final queue = EngineEventQueue();
    expect(
      queue.add(const ResizeEvent(slot: 256, width: 1, height: 1)),
      EngineAdmission.invalid,
    );
    expect(
      queue.add(const ResizeEvent(slot: 0, width: 70000, height: 1)),
      EngineAdmission.invalid,
    );
    expect(queue.frozen, isFalse);
    expect(queue.isEmpty, isTrue);
  });

  test('fake bridge drains every pending batch before shutdown', () async {
    final bridge = FakeEngineBridge();
    await bridge.start(EngineConfig(epoch: EngineId.of(1)));
    for (var i = 1; i <= 160; i++) {
      bridge.submit(ClosedEvent(_target(i)));
    }
    await Future.wait([bridge.shutdown(), bridge.shutdown()]);
    final sent = bridge.sentBatches.expand((batch) => batch).toList();
    expect(sent.whereType<ClosedEvent>(), hasLength(160));
    expect(sent.last, isA<ShutdownEvent>());
    expect(bridge.sentBatches.every((b) => b.length <= 64), isTrue);
  });

  test('session metrics cannot evict control', () {
    final queue = EngineEventQueue(pendingCapacity: 2, controlReserve: 1);
    MetricsEvent metric(int i) =>
        MetricsEvent(session: EngineId.of(i), generation: EngineId.of(1));
    expect(queue.add(metric(1)), EngineAdmission.accepted);
    expect(queue.add(metric(2)), EngineAdmission.accepted);
    expect(queue.add(metric(3)), EngineAdmission.dropped);
    expect(
      queue.add(const SetAdaptiveEvent(enabled: false)),
      EngineAdmission.accepted,
    );
    expect(queue.add(const ShutdownEvent()), EngineAdmission.accepted);
    for (var i = 1; i <= 1000; i++) {
      expect(queue.add(metric(i)), EngineAdmission.dropped);
    }
    expect(queue.frozen, isFalse);
    final events = queue.drain();
    expect(events.whereType<SetAdaptiveEvent>(), hasLength(1));
    expect(events.whereType<ShutdownEvent>(), hasLength(1));
  });
}
