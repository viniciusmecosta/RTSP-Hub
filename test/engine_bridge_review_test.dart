import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_abi.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_bridge.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_envelope.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_event_queue.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_native.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/isolate_engine_bridge.dart';

final class Native implements EngineNative {
  Native(this.log, this.slow);
  final SendPort log;
  final bool slow;
  int closed = 0;
  bool shutdown = false;

  @override
  int abiVersion() => 1;
  @override
  EngineCreateResult create(Uint8List config) => (status: 0, handle: 1);
  @override
  EngineStepResult step(int handle, Uint8List input, int capacity) {
    final batch = EngineBatch.decode(input);
    closed += batch.events.whereType<ClosedEvent>().length;
    shutdown |= batch.events.any((e) => e is ShutdownEvent);
    if (slow) sleep(const Duration(milliseconds: 250));
    final output = EngineStepOutput(seq: batch.seq).encode();
    return (status: 0, written: output.length, output: output);
  }

  @override
  int destroy(int handle) {
    log.send((closed, shutdown));
    return 0;
  }
}

EngineTarget target(int i) => EngineTarget(
  session: EngineId.of(i),
  generation: EngineId.of(1),
  op: EngineId.of(i),
);
EngineSlot slot(int i) => EngineSlot(
  source: EngineId.of(i),
  visible: true,
  hasSubStream: false,
  revision: EngineId.of(1),
);
ReplaceLayoutEvent layout(int revision, int source) => ReplaceLayoutEvent(
  pageRevision: EngineId.of(revision),
  slots: [slot(source)],
);
final config = EngineConfig(epoch: EngineId.of(1));

IsolateEngineBridge makeBridge(SendPort port, {bool slow = false}) =>
    IsolateEngineBridge(
      nativeFactory: () => Native(port, slow),
      clock: () => 0,
      latch: EngineFallbackLatch(),
      timeouts: EngineBridgeTimeouts(
        shutdown: Duration(milliseconds: slow ? 30 : 1000),
        step: const Duration(milliseconds: 500),
      ),
    );

void main() {
  test(
    'shutdown at exact capacity accounts for all acknowledged closes',
    () async {
      final port = ReceivePort();
      addTearDown(port.close);
      final destroyed = port.first;
      final bridge = makeBridge(port.sendPort);
      expect(await bridge.start(config), isNull);
      for (var i = 1; i <= 160; i++) {
        expect(bridge.submit(ClosedEvent(target(i))), EngineAdmission.accepted);
      }
      await bridge.shutdown();
      final (int delivered, bool stopped) = await destroyed;
      final returned =
          bridge.failure?.undelivered.whereType<ClosedEvent>().length ?? 0;
      expect(
        (
          delivered + returned,
          stopped || bridge.failure != null,
          bridge.pending,
        ),
        (160, true, 0),
      );
    },
  );

  test(
    'concurrent shutdown callers both complete despite a slow step',
    () async {
      final port = ReceivePort();
      addTearDown(port.close);
      final destroyed = port.first;
      final bridge = makeBridge(port.sendPort, slow: true);
      expect(await bridge.start(config), isNull);
      final first = bridge.shutdown();
      final second = bridge.shutdown();
      await first;
      await destroyed;
      await second.timeout(const Duration(milliseconds: 150));
    },
  );

  test('older layout cannot erase newer slots before dispatch', () {
    final queue = EngineEventQueue()
      ..add(layout(2, 2))
      ..add(layout(1, 1));
    expect(
      (queue.drain().single as ReplaceLayoutEvent).pageRevision,
      EngineId.of(2),
    );
  });

  test('same-source resize remains after the layout creating the slot', () {
    final queue = EngineEventQueue()
      ..add(layout(1, 1))
      ..add(const ResizeEvent(slot: 0, width: 200, height: 100))
      ..add(layout(2, 1));
    expect(queue.drain().map((event) => event.runtimeType), [
      ReplaceLayoutEvent,
      ResizeEvent,
    ]);
  });

  test('terminal sample is preserved', () {
    final queue = EngineEventQueue()
      ..add(SampleEvent(target(1), endOfStream: true))
      ..add(SampleEvent(target(1)));
    expect(
      queue.drain().whereType<SampleEvent>().any((s) => s.endOfStream),
      isTrue,
    );
  });

  for (final variant in ['close_timeout', 'recovery', 'null_deadline']) {
    test('Rust output variant $variant', () {
      final vectors = jsonDecode(
        File('test/fixtures/engine/abi/output.json').readAsStringSync(),
      );
      final doc = vectors['valid'][0]['document'];
      final state = doc['effects'].last;
      switch (variant) {
        case 'close_timeout':
          state['sessions'].last['failure'] = 'close_timeout';
        case 'recovery':
          state['recovery'] = true;
        case 'null_deadline':
          doc['effects'].first['deadline_ms'] = null;
      }
      expect(
        EngineStepOutput.decode(utf8.encode(jsonEncode(doc))).toJson(),
        doc,
      );
    });
  }

  test('encoder refuses invalid slot count before transmission', () {
    final event = ReplaceLayoutEvent(
      pageRevision: EngineId.of(1),
      slots: List.filled(257, slot(1)),
    );
    final batch = EngineBatch(
      epoch: config.epoch,
      seq: EngineId.of(1),
      nowMs: 0,
      events: [event],
    );
    expect(batch.encode, throwsA(isA<EngineFormatException>()));
  });
  test('encoder refuses a nondecimal ID from dynamic data', () {
    final dynamic id = 'synthetic';
    final batch = EngineBatch(
      epoch: id,
      seq: EngineId.of(1),
      nowMs: 0,
      events: const [TickEvent()],
    );
    expect(batch.encode, throwsA(isA<EngineFormatException>()));
  });
  test('parser refuses shadowed nondecimal seq', () {
    final payload = utf8.encode(
      '{"version":1,"seq":"synthetic","seq":"1","effects":[],"next_due_ms":null}',
    );
    expect(
      () => EngineStepOutput.decode(payload),
      throwsA(isA<EngineFormatException>()),
    );
  });
}
