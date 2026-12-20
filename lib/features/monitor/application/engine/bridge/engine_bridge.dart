import 'dart:async';

import 'engine_abi.dart';
import 'engine_envelope.dart';
import 'engine_event_queue.dart';

typedef EngineClock = int Function();
typedef EngineTimerFactory = Timer Function(
  Duration delay,
  void Function() callback,
);

enum EngineBridgeState { idle, starting, ready, failed, closing, closed }

final class EngineBridgeFailure {
  const EngineBridgeFailure(
    this.reason, {
    this.status,
    this.undelivered = const [],
  });

  final EngineFallbackReason reason;
  final EngineStatus? status;
  final List<EngineEvent> undelivered;
}

final class EngineBridgeTimeouts {
  const EngineBridgeTimeouts({
    this.start = const Duration(seconds: 2),
    this.step = const Duration(seconds: 2),
    this.shutdown = const Duration(seconds: 2),
  });

  final Duration start;
  final Duration step;
  final Duration shutdown;
}

abstract interface class EngineBridge {
  EngineBridgeState get state;
  EngineBridgeFailure? get failure;
  Stream<EngineStepOutput> get outputs;
  Stream<EngineBridgeFailure> get failures;

  Future<EngineBridgeFailure?> start(EngineConfig config);
  EngineAdmission submit(EngineEvent event);
  Future<void> shutdown();
}

final class EngineFallbackLatch {
  EngineFallbackLatch();

  static final EngineFallbackLatch process = EngineFallbackLatch();

  EngineFallbackReason? _reason;

  bool get tripped => _reason != null;
  EngineFallbackReason? get reason => _reason;

  bool trip(EngineFallbackReason reason) {
    if (_reason != null) return false;
    _reason = reason;
    return true;
  }
}

final class EngineAlarm {
  EngineAlarm({
    required this._clock,
    required this._onDue,
    EngineTimerFactory? timerFactory,
  }) : _timerFactory = timerFactory ?? Timer.new;

  final EngineClock _clock;
  final void Function() _onDue;
  final EngineTimerFactory _timerFactory;
  Timer? _timer;
  int? _dueMs;

  int? get dueMs => _dueMs;

  void schedule(int? dueMs) {
    if (dueMs == _dueMs && _timer != null) return;
    cancel();
    if (dueMs == null) return;
    _dueMs = dueMs;
    final delay = dueMs - _clock();
    _timer = _timerFactory(
      Duration(milliseconds: delay < 0 ? 0 : delay),
      _fire,
    );
  }

  void cancel() {
    _timer?.cancel();
    _timer = null;
    _dueMs = null;
  }

  void _fire() {
    _timer = null;
    _dueMs = null;
    _onDue();
  }
}

EngineClock monotonicEngineClock() {
  final stopwatch = Stopwatch()..start();
  return () => stopwatch.elapsedMilliseconds;
}

final class UnavailableEngineBridge implements EngineBridge {
  UnavailableEngineBridge(this._reason, {EngineFallbackLatch? latch})
    : _latch = latch ?? EngineFallbackLatch.process;

  final EngineFallbackReason _reason;
  final EngineFallbackLatch _latch;
  final StreamController<EngineBridgeFailure> _failures =
      StreamController.broadcast();
  EngineBridgeFailure? _failure;
  EngineBridgeState _state = EngineBridgeState.idle;

  @override
  EngineBridgeState get state => _state;

  @override
  EngineBridgeFailure? get failure => _failure;

  @override
  Stream<EngineStepOutput> get outputs => const Stream.empty();

  @override
  Stream<EngineBridgeFailure> get failures => _failures.stream;

  @override
  Future<EngineBridgeFailure?> start(EngineConfig config) async {
    if (_failure case final failure?) return failure;
    _latch.trip(_reason);
    final failure = EngineBridgeFailure(_latch.reason ?? _reason);
    _failure = failure;
    _state = EngineBridgeState.failed;
    if (!_failures.isClosed) _failures.add(failure);
    return failure;
  }

  @override
  EngineAdmission submit(EngineEvent event) => EngineAdmission.rejected;

  @override
  Future<void> shutdown() async {
    _state = EngineBridgeState.closed;
    await _failures.close();
  }
}

final class FakeEngineBridge implements EngineBridge {
  FakeEngineBridge({
    this.startFailure,
    EngineFallbackLatch? latch,
    EngineEventQueue? queue,
  }) : _latch = latch ?? EngineFallbackLatch(),
       _queue = queue ?? EngineEventQueue();

  final EngineFallbackReason? startFailure;
  final EngineFallbackLatch _latch;
  final EngineEventQueue _queue;
  final StreamController<EngineStepOutput> _outputs =
      StreamController.broadcast(sync: true);
  final StreamController<EngineBridgeFailure> _failures =
      StreamController.broadcast(sync: true);
  final List<List<EngineEvent>> sentBatches = [];
  EngineConfig? config;
  EngineBridgeFailure? _failure;
  EngineBridgeState _state = EngineBridgeState.idle;
  int _seq = 0;

  @override
  EngineBridgeState get state => _state;

  @override
  EngineBridgeFailure? get failure => _failure;

  @override
  Stream<EngineStepOutput> get outputs => _outputs.stream;

  @override
  Stream<EngineBridgeFailure> get failures => _failures.stream;

  int get pending => _queue.length;

  @override
  Future<EngineBridgeFailure?> start(EngineConfig config) async {
    this.config = config;
    if (_latch.tripped) {
      return fail(_latch.reason ?? EngineFallbackReason.createFailed);
    }
    if (startFailure case final reason?) return fail(reason);
    _state = EngineBridgeState.ready;
    return null;
  }

  @override
  EngineAdmission submit(EngineEvent event) {
    if (_state != EngineBridgeState.ready && _state != EngineBridgeState.idle) {
      return EngineAdmission.rejected;
    }
    final admission = _queue.add(event);
    if (admission == EngineAdmission.rejected) {
      fail(EngineFallbackReason.queueOverflow);
    }
    return admission;
  }

  List<EngineEvent> flush() {
    final events = _queue.peek(EngineLimits.maxEventsPerBatch);
    _queue.removeFirst(events.length);
    if (events.isNotEmpty) sentBatches.add(events);
    return events;
  }

  EngineId nextSeq() => EngineId.of(++_seq);

  void emit(EngineStepOutput output) {
    if (!_outputs.isClosed) _outputs.add(output);
  }

  EngineBridgeFailure fail(
    EngineFallbackReason reason, {
    EngineStatus? status,
  }) {
    if (_failure case final failure?) return failure;
    _latch.trip(reason);
    _queue.freeze();
    final failure = EngineBridgeFailure(
      reason,
      status: status,
      undelivered: _queue.drain(),
    );
    _failure = failure;
    _state = EngineBridgeState.failed;
    if (!_failures.isClosed) _failures.add(failure);
    return failure;
  }

  @override
  Future<void> shutdown() async {
    if (_state == EngineBridgeState.ready) {
      while (flush().isNotEmpty) {}
      sentBatches.add(const [ShutdownEvent()]);
    }
    _queue.freeze();
    _state = EngineBridgeState.closed;
    await _outputs.close();
    await _failures.close();
  }
}
