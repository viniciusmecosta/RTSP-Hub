import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_abi.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_bridge.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_envelope.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_event_queue.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_library_locator.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_native.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_native_ffi.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/isolate_engine_bridge.dart';

enum _Script {
  normal,
  wrongAbi,
  createFails,
  staleSeq,
  unexpectedStatus,
  slow,
  exitIsolate,
  capacityOnce,
}

final class _ScriptedNative implements EngineNative {
  _ScriptedNative(this.script, this.log, [this.delayMs = 0]);

  final _Script script;
  final SendPort log;
  final int delayMs;

  @override
  int abiVersion() => script == _Script.wrongAbi ? 2 : engineAbiVersion;

  @override
  EngineCreateResult create(Uint8List config) {
    final parsed = EngineConfig.decode(config);
    log.send(['create', parsed.epoch.decimal]);
    if (script == _Script.createFails) return (status: 6, handle: 0);
    return (status: 0, handle: 7);
  }

  @override
  EngineStepResult step(int handle, Uint8List input, int capacity) {
    final batch = EngineBatch.decode(input);
    log.send([
      'step',
      batch.seq.decimal,
      capacity,
      for (final event in batch.events) event.toJson()['type'],
    ]);
    switch (script) {
      case _Script.slow:
        sleep(Duration(milliseconds: delayMs));
      case _Script.exitIsolate:
        Isolate.exit();
      case _Script.unexpectedStatus:
        return (status: 42, written: 0, output: null);
      case _Script.capacityOnce
          when capacity == EngineLimits.initialOutputCapacity:
        return (status: 5, written: 20000, output: null);
      default:
        break;
    }
    final seq = script == _Script.staleSeq
        ? EngineId.of(int.parse(batch.seq.decimal) + 100)
        : batch.seq;
    final output = EngineStepOutput(
      seq: seq,
      effects: [
        for (final event in batch.events)
          if (event is ClosedEvent) ProbeHealthEffect(event.target),
      ],
    ).encode();
    return (status: 0, written: output.length, output: output);
  }

  @override
  int destroy(int handle) {
    log.send(['destroy', handle]);
    return 0;
  }
}

final class _Log {
  _Log() {
    _port.listen(messages.add);
  }

  final ReceivePort _port = ReceivePort();
  final List<Object?> messages = [];

  SendPort get sendPort => _port.sendPort;

  Iterable<List<Object?>> named(String name) =>
      messages.cast<List<Object?>>().where((message) => message.first == name);

  Future<void> waitFor(bool Function() condition) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('condition not reached: $messages');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  void close() => _port.close();
}

EngineTarget _target(int session) => EngineTarget(
  session: EngineId.of(session),
  generation: EngineId.of(1),
  op: EngineId.of(session),
);

final EngineConfig _config = EngineConfig(epoch: EngineId.of(3));

IsolateEngineBridge _bridge(
  _Log log,
  EngineFallbackLatch latch,
  _Script script, {
  int delayMs = 0,
  Duration step = const Duration(seconds: 2),
}) {
  final port = log.sendPort;
  return IsolateEngineBridge(
    nativeFactory: () => _ScriptedNative(script, port, delayMs),
    latch: latch,
    clock: () => 1000,
    timeouts: EngineBridgeTimeouts(step: step),
  );
}

void main() {
  late _Log log;
  late EngineFallbackLatch latch;

  setUp(() {
    log = _Log();
    latch = EngineFallbackLatch();
  });

  tearDown(() => log.close());

  test(
    'negotiates before the first batch and aggregates queued events',
    () async {
      final bridge = _bridge(log, latch, _Script.normal);
      final outputs = <EngineStepOutput>[];
      bridge.outputs.listen(outputs.add);
      for (var position = 0; position < 10; position++) {
        expect(
          bridge.submit(SampleEvent(_target(1), positionMs: position)),
          position == 0 ? EngineAdmission.accepted : EngineAdmission.coalesced,
        );
      }
      bridge.submit(ClosedEvent(_target(2)));

      expect(await bridge.start(_config), isNull);
      await log.waitFor(() => outputs.isNotEmpty);

      expect(log.messages.first, ['create', '3']);
      expect(log.named('step').single, [
        'step',
        '1',
        EngineLimits.initialOutputCapacity,
        'sample',
        'closed',
      ]);
      expect(outputs.single.seq, EngineId.of(1));
      expect(outputs.single.effects.single, isA<ProbeHealthEffect>());
      expect(bridge.state, EngineBridgeState.ready);

      await bridge.shutdown();
      expect(log.named('step').last.skip(3), ['shutdown']);
      expect(log.named('destroy').single, ['destroy', 7]);
      expect(bridge.state, EngineBridgeState.closed);
      expect(bridge.submit(const TickEvent()), EngineAdmission.rejected);
      expect(latch.tripped, isFalse);
    },
  );

  test('version mismatch selects legacy before creating an instance', () async {
    final bridge = _bridge(log, latch, _Script.wrongAbi);
    final failure = await bridge.start(_config);
    expect(failure?.reason, EngineFallbackReason.abiMismatch);
    expect(failure?.status, EngineStatus.version);
    expect(latch.reason, EngineFallbackReason.abiMismatch);
    await bridge.shutdown();
    expect(log.named('create'), isEmpty);
    expect(log.named('destroy'), isEmpty);
  });

  test(
    'creation failure selects legacy and never destroys a null id',
    () async {
      final bridge = _bridge(log, latch, _Script.createFails);
      final failure = await bridge.start(_config);
      expect(failure?.reason, EngineFallbackReason.createFailed);
      expect(failure?.status, EngineStatus.internal);
      await bridge.shutdown();
      expect(log.named('destroy'), isEmpty);
    },
  );

  test('missing library from the injected loader selects legacy', () async {
    final bridge = IsolateEngineBridge(
      nativeFactory: () => FfiEngineNative.load(
        EngineLibraryLoader(
          platform: EngineHostPlatform.linux,
          candidates: EngineLibraryLocator.candidates(
            EngineHostPlatform.linux,
            '/opt/rtsp_hub_missing/rtsp_hub',
          ),
          exists: (_) => false,
        ),
      ),
      latch: latch,
    );
    final failure = await bridge.start(_config);
    expect(failure?.reason, EngineFallbackReason.libraryMissing);
    expect(latch.reason, EngineFallbackReason.libraryMissing);
    await bridge.shutdown();
    expect(bridge.state, EngineBridgeState.closed);
  });

  test('fallback happens once per process and blocks new bridges', () async {
    latch.trip(EngineFallbackReason.isolateLost);
    final bridge = _bridge(log, latch, _Script.normal);
    final failure = await bridge.start(_config);
    expect(failure?.reason, EngineFallbackReason.isolateLost);
    expect(bridge.submit(const TickEvent()), EngineAdmission.rejected);
    await bridge.shutdown();
    expect(log.messages, isEmpty);
  });

  test(
    'timeout falls back, keeps undelivered events and frees only later',
    () async {
      final bridge = _bridge(
        log,
        latch,
        _Script.slow,
        delayMs: 600,
        step: const Duration(milliseconds: 100),
      );
      expect(await bridge.start(_config), isNull);
      final failure = bridge.failures.first;
      bridge.submit(ClosedEvent(_target(1)));
      final result = await failure;
      expect(result.reason, EngineFallbackReason.timeout);
      expect(result.undelivered.single, isA<ClosedEvent>());
      expect(latch.reason, EngineFallbackReason.timeout);
      expect(log.named('destroy'), isEmpty);
      expect(bridge.submit(ClosedEvent(_target(2))), EngineAdmission.rejected);

      await log.waitFor(() => log.named('destroy').isNotEmpty);
      await bridge.shutdown();
      expect(log.named('destroy'), hasLength(1));
      expect(log.named('step'), hasLength(1));
    },
  );

  test('a response for another sequence is stale and falls back', () async {
    final bridge = _bridge(log, latch, _Script.staleSeq);
    expect(await bridge.start(_config), isNull);
    final failure = bridge.failures.first;
    bridge.submit(OpenedEvent(_target(1)));
    final result = await failure;
    expect(result.reason, EngineFallbackReason.staleResponse);
    expect(result.undelivered.single, isA<OpenedEvent>());
    await bridge.shutdown();
    expect(log.named('destroy'), hasLength(1));
  });

  test('unexpected native status maps to unavailable', () async {
    final bridge = _bridge(log, latch, _Script.unexpectedStatus);
    expect(await bridge.start(_config), isNull);
    final failure = bridge.failures.first;
    bridge.submit(const TickEvent());
    final result = await failure;
    expect(result.reason, EngineFallbackReason.stepFailed);
    expect(result.status, EngineStatus.unavailable);
    await bridge.shutdown();
  });

  test('losing the worker isolate falls back with in-flight events', () async {
    final bridge = _bridge(log, latch, _Script.exitIsolate);
    expect(await bridge.start(_config), isNull);
    final failure = bridge.failures.first;
    bridge.submit(ClosedEvent(_target(1)));
    final result = await failure;
    expect(result.reason, EngineFallbackReason.isolateLost);
    expect(result.undelivered.single, isA<ClosedEvent>());
    await bridge.shutdown();
    expect(bridge.state, EngineBridgeState.closed);
  });

  test(
    'queue overflow freezes admissions without losing close events',
    () async {
      final bridge = _bridge(log, latch, _Script.slow, delayMs: 300);
      expect(await bridge.start(_config), isNull);
      final failure = bridge.failures.first;
      bridge.submit(ClosedEvent(_target(1)));
      await log.waitFor(() => log.named('step').isNotEmpty);
      const capacity = EngineLimits.pendingEvents + EngineLimits.controlReserve;
      final admissions = [
        for (var session = 2; session <= capacity + 2; session++)
          bridge.submit(ClosedEvent(_target(session))),
      ];
      expect(admissions.take(capacity), everyElement(EngineAdmission.accepted));
      expect(admissions.last, EngineAdmission.rejected);

      final result = await failure;
      expect(result.reason, EngineFallbackReason.queueOverflow);
      final sessions = result.undelivered.cast<ClosedEvent>().map(
        (event) => int.parse(event.target.session.decimal),
      );
      expect(sessions, [for (var s = 1; s <= capacity + 2; s++) s]);
      expect(bridge.submit(const TickEvent()), EngineAdmission.rejected);
      await bridge.shutdown();
      expect(log.named('destroy'), hasLength(1));
    },
  );

  test('insufficient capacity retries the same sequence once', () async {
    final bridge = _bridge(log, latch, _Script.capacityOnce);
    final outputs = <EngineStepOutput>[];
    bridge.outputs.listen(outputs.add);
    expect(await bridge.start(_config), isNull);
    bridge.submit(const TickEvent());
    await log.waitFor(() => outputs.isNotEmpty);
    final steps = log.named('step').toList();
    expect(steps.map((step) => step[1]), ['1', '1']);
    expect(steps.map((step) => step[2]), [
      EngineLimits.initialOutputCapacity,
      20000,
    ]);
    await bridge.shutdown();
    expect(latch.tripped, isFalse);
  });

  test('worker core rejects steps after a failure and destroys once', () {
    final core = EngineWorkerCore(
      () => _ScriptedNative(_Script.unexpectedStatus, log.sendPort),
    );
    expect(core.start(_config.encode()), isA<EngineWorkerReady>());
    final input = EngineBatch(
      epoch: _config.epoch,
      seq: EngineId.of(1),
      nowMs: 0,
      events: const [TickEvent()],
    ).encode();
    expect(core.step(input), isA<EngineWorkerFailure>());
    final second = core.step(input) as EngineWorkerFailure;
    expect(second.status, EngineStatus.invalidId);
    core
      ..stop()
      ..stop();
    expect(core.live, isFalse);
  });
}
