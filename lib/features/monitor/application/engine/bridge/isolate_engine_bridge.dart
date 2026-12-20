import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'engine_abi.dart';
import 'engine_bridge.dart';
import 'engine_envelope.dart';
import 'engine_event_queue.dart';
import 'engine_native.dart';

final class IsolateEngineBridge implements EngineBridge {
  IsolateEngineBridge({
    required this._nativeFactory,
    EngineFallbackLatch? latch,
    EngineClock? clock,
    this._timeouts = const EngineBridgeTimeouts(),
    EngineEventQueue? queue,
    EngineTimerFactory? timerFactory,
  }) : _latch = latch ?? EngineFallbackLatch.process,
       _clock = clock ?? monotonicEngineClock(),
       _queue = queue ?? EngineEventQueue(),
       _timerFactory = timerFactory ?? Timer.new {
    _alarm = EngineAlarm(
      clock: _clock,
      onDue: () => submit(const TickEvent()),
      timerFactory: _timerFactory,
    );
  }

  final EngineNativeFactory _nativeFactory;
  final EngineFallbackLatch _latch;
  final EngineClock _clock;
  final EngineBridgeTimeouts _timeouts;
  final EngineEventQueue _queue;
  final EngineTimerFactory _timerFactory;
  late final EngineAlarm _alarm;
  final StreamController<EngineStepOutput> _outputs =
      StreamController.broadcast();
  final StreamController<EngineBridgeFailure> _failures =
      StreamController.broadcast();
  final Completer<EngineBridgeFailure?> _started = Completer();
  final Completer<void> _exited = Completer();
  Completer<void>? _drained;
  Future<void>? _closing;
  bool _shutdownSent = false;

  EngineBridgeState _state = EngineBridgeState.idle;
  EngineBridgeFailure? _failure;
  EngineConfig? _config;
  ReceivePort? _replies;
  ReceivePort? _exits;
  ReceivePort? _errors;
  SendPort? _worker;
  bool _stopSent = false;
  _InFlight? _inFlight;
  int _seq = 0;
  bool _pumpScheduled = false;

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
  Future<EngineBridgeFailure?> start(EngineConfig config) {
    if (_state != EngineBridgeState.idle) return _started.future;
    if (_latch.reason case final reason?) {
      _fail(reason);
      return _started.future;
    }
    _state = EngineBridgeState.starting;
    _config = config;
    unawaited(_spawn(config.encode()));
    return _started.future;
  }

  @override
  EngineAdmission submit(EngineEvent event) {
    if (_state != EngineBridgeState.idle &&
        _state != EngineBridgeState.starting &&
        _state != EngineBridgeState.ready) {
      return EngineAdmission.rejected;
    }
    final admission = _queue.add(event);
    switch (admission) {
      case EngineAdmission.rejected:
        _fail(EngineFallbackReason.queueOverflow, rejected: event);
      case EngineAdmission.accepted || EngineAdmission.coalesced:
        _schedulePump();
      case EngineAdmission.dropped || EngineAdmission.invalid:
        break;
    }
    return admission;
  }

  @override
  Future<void> shutdown() => _closing ??= _close();

  Future<void> _close() async {
    if (_state == EngineBridgeState.starting) await _started.future;
    if (_state == EngineBridgeState.ready) {
      _state = EngineBridgeState.closing;
      _alarm.cancel();
      final drained = _drained = Completer<void>();
      _schedulePump();
      await drained.future.timeout(
        _timeouts.shutdown,
        onTimeout: () {
          _fail(EngineFallbackReason.timeout);
        },
      );
    }
    _state = EngineBridgeState.closing;
    _queue.freeze();
    _stopWorker();
    if (_isolateStarted && !_exited.isCompleted) {
      await _exited.future.timeout(_timeouts.shutdown, onTimeout: () {});
    }
    _closePorts();
    _state = EngineBridgeState.closed;
    await _closeStreams();
  }

  bool get _isolateStarted => _replies != null;

  Future<void> _spawn(Uint8List config) async {
    final replies = _replies = ReceivePort();
    final exits = _exits = ReceivePort();
    final errors = _errors = ReceivePort();
    replies.listen(_onReply);
    exits.listen((_) => _onExit());
    errors.listen((_) => _fail(EngineFallbackReason.isolateLost));
    _inFlight = _InFlight(
      0,
      const [],
      _timerFactory(_timeouts.start, () => _fail(EngineFallbackReason.timeout)),
      config,
    );
    try {
      await Isolate.spawn(
        _engineWorkerMain,
        _WorkerBoot(replies.sendPort, _nativeFactory),
        onExit: exits.sendPort,
        onError: errors.sendPort,
        errorsAreFatal: true,
        debugName: 'rtsp-engine',
      );
    } on Object {
      _fail(EngineFallbackReason.isolateLost);
      _closePorts();
      if (!_exited.isCompleted) _exited.complete();
    }
  }

  void _onReply(Object? message) {
    if (_failure != null || _state == EngineBridgeState.closed) return;
    if (message is SendPort) {
      _worker = message;
      final inFlight = _inFlight;
      final config = inFlight?.config;
      if (inFlight == null || config == null) {
        _fail(EngineFallbackReason.staleResponse);
        return;
      }
      message.send(_StartCommand(inFlight.token, config));
      return;
    }
    final inFlight = _inFlight;
    if (message is! _Reply || inFlight == null) {
      _fail(EngineFallbackReason.staleResponse);
      return;
    }
    if (message.token != inFlight.token) {
      _fail(EngineFallbackReason.staleResponse);
      return;
    }
    inFlight.timer.cancel();
    switch (message.reply) {
      case EngineWorkerReady():
        _inFlight = null;
        if (_state != EngineBridgeState.starting) {
          _fail(EngineFallbackReason.staleResponse);
          return;
        }
        _state = EngineBridgeState.ready;
        _started.complete(null);
        _schedulePump();
      case EngineWorkerOutput(:final output):
        if (output.seq != EngineId.of(inFlight.token)) {
          _fail(EngineFallbackReason.staleResponse);
          return;
        }
        _inFlight = null;
        if (!_outputs.isClosed) _outputs.add(output);
        if (_state == EngineBridgeState.ready) {
          _alarm.schedule(output.nextDueMs);
        }
        _pump();
      case EngineWorkerFailure(:final reason, :final status):
        _fail(reason, status: status);
    }
  }

  void _onExit() {
    if (!_stopSent) _fail(EngineFallbackReason.isolateLost);
    _closePorts();
    if (!_exited.isCompleted) _exited.complete();
  }

  void _schedulePump() {
    if (_pumpScheduled) return;
    _pumpScheduled = true;
    scheduleMicrotask(() {
      _pumpScheduled = false;
      _pump();
    });
  }

  void _pump() {
    final worker = _worker;
    final config = _config;
    final admitting =
        _state == EngineBridgeState.ready ||
        _state == EngineBridgeState.closing;
    if (!admitting ||
        _stopSent ||
        _inFlight != null ||
        worker == null ||
        config == null) {
      return;
    }
    final closingBatch = _queue.isEmpty;
    if (closingBatch &&
        (_state != EngineBridgeState.closing || _shutdownSent)) {
      _drained?.complete();
      _drained = null;
      return;
    }
    final token = _seq + 1;
    var events = closingBatch
        ? const <EngineEvent>[ShutdownEvent()]
        : _queue.peek(EngineLimits.maxEventsPerBatch);
    Uint8List bytes;
    while (true) {
      try {
        bytes = EngineBatch(
          epoch: config.epoch,
          seq: EngineId.of(token),
          nowMs: _clock(),
          events: events,
        ).encode();
        break;
      } on EngineFormatException {
        if (events.length == 1) {
          _fail(EngineFallbackReason.batchTooLarge);
          return;
        }
        events = events.sublist(0, events.length ~/ 2);
      }
    }
    if (closingBatch) {
      _shutdownSent = true;
    } else {
      _queue.removeFirst(events.length);
    }
    _seq = token;
    _inFlight = _InFlight(
      token,
      events,
      _timerFactory(_timeouts.step, () => _fail(EngineFallbackReason.timeout)),
    );
    worker.send(_StepCommand(token, bytes));
  }

  EngineBridgeFailure _fail(
    EngineFallbackReason reason, {
    EngineStatus? status,
    EngineEvent? rejected,
  }) {
    if (_failure case final failure?) return failure;
    _latch.trip(reason);
    _queue.freeze();
    _alarm.cancel();
    final inFlight = _inFlight;
    _inFlight = null;
    inFlight?.timer.cancel();
    final failure = EngineBridgeFailure(
      reason,
      status: status,
      undelivered: [...?inFlight?.events, ..._queue.drain(), ?rejected],
    );
    _failure = failure;
    if (_state != EngineBridgeState.closing) _state = EngineBridgeState.failed;
    if (!_failures.isClosed) _failures.add(failure);
    if (!_started.isCompleted) _started.complete(failure);
    _drained?.complete();
    _drained = null;
    _stopWorker();
    return failure;
  }

  void _stopWorker() {
    final worker = _worker;
    if (worker == null || _stopSent) return;
    _stopSent = true;
    worker.send(const _StopCommand());
  }

  void _closePorts() {
    _replies?.close();
    _exits?.close();
    _errors?.close();
  }

  Future<void> _closeStreams() async {
    await _outputs.close();
    await _failures.close();
  }
}

final class _InFlight {
  _InFlight(this.token, this.events, this.timer, [this.config]);

  final int token;
  final List<EngineEvent> events;
  final Timer timer;
  final Uint8List? config;
}

final class _WorkerBoot {
  const _WorkerBoot(this.replies, this.factory);

  final SendPort replies;
  final EngineNativeFactory factory;
}

final class _StartCommand {
  const _StartCommand(this.token, this.config);

  final int token;
  final Uint8List config;
}

final class _StepCommand {
  const _StepCommand(this.token, this.input);

  final int token;
  final Uint8List input;
}

final class _StopCommand {
  const _StopCommand();
}

final class _Reply {
  const _Reply(this.token, this.reply);

  final int token;
  final EngineWorkerReply reply;
}

void _engineWorkerMain(_WorkerBoot boot) {
  final commands = ReceivePort();
  final core = EngineWorkerCore(boot.factory);
  boot.replies.send(commands.sendPort);
  commands.listen((message) {
    switch (message) {
      case _StartCommand(:final token, :final config):
        boot.replies.send(_Reply(token, core.start(config)));
      case _StepCommand(:final token, :final input):
        boot.replies.send(_Reply(token, core.step(input)));
      case _StopCommand():
        core.stop();
        commands.close();
    }
  });
}
