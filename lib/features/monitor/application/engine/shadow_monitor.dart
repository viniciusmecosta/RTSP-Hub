import 'dart:async';
import 'dart:collection';
import 'dart:math';

import 'package:flutter/widgets.dart';

import '../../domain/rtsp_buffer_policy.dart';
import '../../domain/rtsp_render_size.dart';
import 'bridge/engine_abi.dart';
import 'bridge/engine_bridge.dart';
import 'bridge/engine_bridge_factory.dart';
import 'bridge/engine_envelope.dart';
import 'bridge/engine_event_queue.dart';
import 'engine_flags.dart';
import 'shadow_diagnostics.dart';
import 'shadow_trace.dart';

typedef ShadowBridgeFactory = EngineBridge Function(EngineClock clock);

abstract interface class ShadowSampleSource {
  bool get playing;
  bool get buffering;
  bool get completed;
}

@immutable
final class ShadowSessionSpec {
  const ShadowSessionSpec({
    required this.owner,
    required this.key,
    required this.mainStream,
    required this.bufferMs,
    this.firstFrameTimeout = const Duration(seconds: 8),
    this.retryEnabled = true,
    this.liveTuning = false,
  });

  final Object owner;
  final String key;
  final bool mainStream;
  final int bufferMs;
  final Duration firstFrameTimeout;
  final bool retryEnabled;
  final bool liveTuning;
}

final class ShadowMonitors {
  ShadowMonitors({
    required this.bridgeFactory,
    EngineClock? clock,
    ShadowDiagnostics? diagnostics,
    this.jitterSeed = 0,
    this.sizedTextures = false,
    this.idleShutdown = const Duration(seconds: 5),
    this.observeLifecycle = false,
  }) : clock = clock ?? monotonicEngineClock(),
       diagnostics = diagnostics ?? ShadowDiagnostics.process;

  static final EngineFallbackLatch latch = EngineFallbackLatch();

  static final ShadowMonitors? platform =
      EngineFlags.current.engine == EngineMode.shadow
      ? ShadowMonitors(
          bridgeFactory: (clock) =>
              createEngineBridge(latch: latch, clock: clock),
          jitterSeed: Random().nextInt(1 << 31),
          sizedTextures: EngineFlags.current.sizesTextures,
          observeLifecycle: true,
        )
      : null;

  final ShadowBridgeFactory bridgeFactory;
  final EngineClock clock;
  final ShadowDiagnostics diagnostics;
  final int jitterSeed;
  final bool sizedTextures;
  final Duration idleShutdown;
  final bool observeLifecycle;
  final Expando<ShadowMonitor> _monitors = Expando('shadow-monitor');
  int _epochs = 0;

  ShadowMonitor? monitorOf(Object owner) => _monitors[owner];

  ShadowLink link(ShadowSessionSpec spec) {
    final monitor = _monitors[spec.owner] ??= ShadowMonitor._(
      this,
      spec,
      ++_epochs,
    );
    return monitor._register(spec);
  }

  void _release(ShadowMonitor monitor) {
    if (identical(_monitors[monitor._owner], monitor)) {
      _monitors[monitor._owner] = null;
    }
  }
}

final class ShadowLink {
  ShadowLink._(this._monitor, this._slot, this._logical);

  final ShadowMonitor _monitor;
  final _Slot _slot;
  final _Logical _logical;
  bool _released = false;

  int get session => _logical.id;
  bool get sizedTextures => _monitor._parent.sizedTextures;
  ShadowMonitor get monitor => _monitor;

  void desire(bool desired) {
    if (_released || _slot.desired == desired) return;
    _slot.desired = desired;
    _monitor._publishLayout();
  }

  void pause() {
    if (_monitor._active) desire(false);
  }

  void explicitRetry() {
    if (_released) return;
    _slot.revision = _monitor._nextRevision++;
    _slot.desired = true;
    _monitor._publishLayout();
  }

  void background(bool background) {
    if (_released || _slot.background == background) return;
    _slot.background = background;
    _monitor._publishLayout();
  }

  void resize(int width, int height) {
    if (_released) return;
    final box = (
      width.clamp(0, EngineLimits.maxDimension),
      height.clamp(0, EngineLimits.maxDimension),
    );
    if (_slot.box == box) return;
    _slot.box = box;
    _monitor._resize(_slot);
  }

  void release() {
    if (_released) return;
    _released = true;
    _monitor._unregister(_slot);
  }

  int beginAttempt(ShadowSampleSource source) =>
      _monitor._legacyBegin(_logical, _slot, source);

  void opened(int attempt) =>
      _monitor._fact(_logical, attempt, (target) => OpenedEvent(target));

  void ready(
    int attempt,
    int width,
    int height,
    int rectWidth,
    int rectHeight,
  ) => _monitor._legacyReady(
    _logical,
    attempt,
    width,
    height,
    rectWidth,
    rectHeight,
  );

  void failure(int attempt, EngineFailureKind kind) =>
      _monitor._fact(_logical, attempt, (target) => FailureEvent(target, kind));

  void decided(int attempt, List<ShadowDecision> decisions) =>
      _monitor._legacyDecisions(_logical, attempt, decisions);

  void closed(int attempt) => _monitor._legacyClosed(_logical, attempt);

  void budget(int attempt, bool background) =>
      _monitor._legacyDecisions(_logical, attempt, [
        ShadowDecision(
          session: _logical.id,
          attempt: attempt,
          action: ShadowAction.budget,
          cause: background ? ShadowCause.nonRef : ShadowCause.normal,
        ),
      ]);

  void budgetApplied(int attempt, bool background) =>
      _monitor._legacyBudgetApplied(_logical, attempt, background);

  void texture(int attempt, RtspRenderSize? size) =>
      _monitor._legacyDecisions(_logical, attempt, [
        ShadowDecision(
          session: _logical.id,
          attempt: attempt,
          action: ShadowAction.texture,
          cause: size == null ? ShadowCause.native : ShadowCause.sized,
          width: size?.width,
          height: size?.height,
        ),
      ]);

  void probe(int attempt, {double? videoPts, double? inputBytesPerSecond}) =>
      _monitor._legacyProbe(_logical, attempt, videoPts, inputBytesPerSecond);

  void latency(int attempt, double? bufferedSeconds) =>
      _monitor._legacyLatency(_logical, attempt, bufferedSeconds);

  void position(int attempt, Duration position) =>
      _monitor._attempt(_logical, attempt).positionMs = position.inMilliseconds;

  void freeze(int attempt) => _monitor._attempt(_logical, attempt).freeze();
}

final class _Slot {
  _Slot(this.key, this.logical, this.revision);

  final String key;
  final int logical;
  int refs = 0;
  int revision;
  bool desired = false;
  bool background = false;
  bool mainStream = false;
  int bufferMs = 400;
  (int, int)? box;
}

final class _Logical {
  _Logical(this.id);

  final int id;
  int next = 0;
  final attempts = SplayTreeMap<int, _Attempt>();
  _Attempt? waitingForLegacy;
  _Attempt? waitingForRust;
  _Attempt? latestRust;
  EngineSessionView? view;

  bool orphaned(_Attempt entry) =>
      (!entry.hasRust && !identical(waitingForRust, entry)) ||
      (!entry.hasLegacy && !identical(waitingForLegacy, entry));
}

typedef _FactBuilder = EngineEvent Function(EngineTarget target);

final class _Attempt {
  _Attempt(this.id);

  final int id;
  final trace = ShadowAttemptTrace();
  bool? mainStream;
  int? revision;
  bool hasLegacy = false;
  bool hasRust = false;
  final pending = <_FactBuilder>[];
  final emitted = <String>{};
  EngineTarget? open;
  EngineTarget? close;
  ShadowSampleSource? source;
  bool legacyClosed = false;
  bool closedSent = false;
  bool rustReady = false;
  bool rustStuck = false;
  bool compared = false;
  bool? legacyApplied;
  (EngineTarget, bool)? budget;
  int? positionMs;
  int? videoPtsMs;
  int? inputBytesPerSecond;
  int? bufferedMs;
  ({bool playing, bool buffering, bool completed})? frozen;

  bool matchesIntent(bool stream, int? rev) =>
      mainStream == stream &&
      (revision == null || rev == null || revision == rev);

  void freeze() {
    final source = this.source;
    if (frozen != null || source == null) return;
    frozen = (
      playing: source.playing,
      buffering: source.buffering,
      completed: source.completed,
    );
  }
}

final class ShadowMonitor with WidgetsBindingObserver {
  ShadowMonitor._(this._parent, ShadowSessionSpec spec, int epoch)
    : _owner = spec.owner,
      _openTimeoutMs = spec.firstFrameTimeout.inMilliseconds,
      _bridge = _parent.bridgeFactory(_parent.clock) {
    _outputs = _bridge.outputs.listen(_onOutput);
    _failures = _bridge.failures.listen((failure) => _stop(failure.reason));
    if (_parent.observeLifecycle) WidgetsBinding.instance.addObserver(this);
    unawaited(
      _bridge
          .start(
            EngineConfig(
              epoch: EngineId.of(epoch),
              firstFrameTimeoutMs: spec.firstFrameTimeout.inMilliseconds,
              openTimeoutMs: spec.firstFrameTimeout.inMilliseconds,
              retryEnabled: spec.retryEnabled,
              liveTuning: spec.liveTuning,
              sizedTextures: _parent.sizedTextures,
              jitterSeed: EngineId.of(_parent.jitterSeed),
            ),
          )
          .then((failure) {
            if (failure != null) _stop(failure.reason);
          }),
    );
  }

  final ShadowMonitors _parent;
  final Object _owner;
  final int _openTimeoutMs;
  final EngineBridge _bridge;
  late final StreamSubscription<EngineStepOutput> _outputs;
  late final StreamSubscription<EngineBridgeFailure> _failures;
  final _slots = <String, _Slot>{};
  final _logicals = <String, _Logical>{};
  final _byId = <int, _Logical>{};
  final _targets = <(EngineId, EngineId), (int, int)>{};
  final _outbox = ListQueue<EngineEvent>();
  int _released = 0;
  int _nextLogical = 1;
  int _nextRevision = 1;
  int _pageRevision = 0;
  bool _active = true;
  bool _stopped = false;
  bool _closing = false;
  Timer? _idle;

  ShadowDiagnostics get diagnostics => _parent.diagnostics;
  EngineBridge get bridge => _bridge;
  bool get running => !_stopped;

  Map<int, List<ShadowAttemptTrace>> get traces => {
    for (final logical in _byId.values)
      logical.id: [for (final entry in logical.attempts.values) entry.trace],
  };

  void lifecycle(bool active) {
    if (_stopped || _active == active) return;
    _active = active;
    _submit(LifecycleEvent(active: active));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        lifecycle(true);
      case AppLifecycleState.paused ||
          AppLifecycleState.hidden ||
          AppLifecycleState.detached:
        lifecycle(false);
      case AppLifecycleState.inactive:
        break;
    }
  }

  void flush() {
    for (final logical in _byId.values) {
      for (final attempt in logical.attempts.keys.toList()) {
        _compare(logical, attempt, force: true);
      }
    }
  }

  Future<void> shutdown() async {
    if (_closing) return;
    _closing = true;
    _idle?.cancel();
    flush();
    _parent._release(this);
    if (_parent.observeLifecycle) {
      WidgetsBinding.instance.removeObserver(this);
    }
    final closing = _bridge.shutdown();
    _stopped = true;
    unawaited(_outputs.cancel());
    unawaited(_failures.cancel());
    await closing;
  }

  ShadowLink _register(ShadowSessionSpec spec) {
    _idle?.cancel();
    _idle = null;
    final logical = _logicals[spec.key] ??= _newLogical();
    final slot = _slots[spec.key] ??= _Slot(
      spec.key,
      logical.id,
      _nextRevision++,
    );
    if (slot.refs > 0) slot.revision = _nextRevision++;
    slot.refs++;
    slot.mainStream = spec.mainStream;
    slot.bufferMs = spec.bufferMs;
    slot.desired = false;
    _publishLayout();
    return ShadowLink._(this, slot, logical);
  }

  _Logical _newLogical() {
    final logical = _Logical(_nextLogical++);
    _byId[logical.id] = logical;
    return logical;
  }

  void _unregister(_Slot slot) {
    slot.refs--;
    if (slot.refs <= 0) _slots.remove(slot.key);
    _publishLayout();
    if (_slots.isEmpty && !_closing) {
      _idle?.cancel();
      _idle = Timer(_parent.idleShutdown, () => unawaited(shutdown()));
    }
  }

  void _publishLayout() {
    if (_stopped) return;
    final slots = _slots.values.toList(growable: false);
    final settled = slots.where((slot) => slot.desired);
    int? focus;
    if (settled.any((slot) => slot.background)) {
      final foreground = settled.where((slot) => !slot.background).toList();
      if (foreground.length == 1) focus = foreground.single.logical;
    }
    _submit(
      ReplaceLayoutEvent(
        pageRevision: EngineId.of(++_pageRevision),
        settings: EngineLayoutSettings(
          manualStream: EngineStreamKind.sub,
          bufferMs: slots.isEmpty ? 400 : max(0, slots.first.bufferMs),
        ),
        focus: focus == null ? null : EngineId.of(focus),
        slots: [
          for (final slot in slots)
            EngineSlot(
              source: EngineId.of(slot.logical),
              visible: slot.desired,
              hasSubStream: !slot.mainStream,
              revision: EngineId.of(slot.revision),
            ),
        ],
      ),
    );
    for (final (index, slot) in slots.indexed) {
      final box = slot.box;
      if (box != null) {
        _submit(ResizeEvent(slot: index, width: box.$1, height: box.$2));
      }
    }
  }

  void _resize(_Slot slot) {
    final index = _slots.values.toList(growable: false).indexOf(slot);
    final box = slot.box;
    if (index < 0 || box == null) return;
    _submit(ResizeEvent(slot: index, width: box.$1, height: box.$2));
  }

  void _submit(EngineEvent event) {
    if (_stopped) return;
    final admission = _bridge.submit(event);
    if (admission == EngineAdmission.invalid ||
        admission == EngineAdmission.dropped) {
      diagnostics.factIgnored();
    }
  }

  static const int factsPerBatch = EngineLimits.maxEventsPerBatch;

  void _send(EngineEvent event) {
    if (_stopped) return;
    _outbox.addLast(event);
    _drain();
  }

  void _drain() {
    while (_outbox.isNotEmpty && _released < factsPerBatch && !_stopped) {
      _released++;
      _submit(_outbox.removeFirst());
    }
  }

  void _stop(EngineFallbackReason reason) {
    if (_stopped) return;
    _stopped = true;
    diagnostics.unavailable(reason);
  }

  _Attempt _attempt(_Logical logical, int attempt) =>
      logical.attempts.putIfAbsent(attempt, () => _Attempt(attempt));

  _Attempt _pair(
    _Logical logical,
    ShadowSide side, {
    required bool mainStream,
    required int? revision,
  }) {
    final legacy = side == ShadowSide.legacy;
    final waiting = legacy ? logical.waitingForLegacy : logical.waitingForRust;
    if (waiting != null && waiting.matchesIntent(mainStream, revision)) {
      if (legacy) {
        logical.waitingForLegacy = null;
      } else {
        logical.waitingForRust = null;
      }
      return waiting;
    }
    if (waiting != null) {
      if (legacy) {
        logical.waitingForLegacy = null;
      } else {
        logical.waitingForRust = null;
      }
      _compare(logical, waiting.id);
    }
    final entry = _attempt(logical, logical.next++)
      ..mainStream = mainStream
      ..revision = revision;
    final previous = legacy ? logical.waitingForRust : logical.waitingForLegacy;
    if (legacy) {
      logical.waitingForRust = entry;
    } else {
      logical.waitingForLegacy = entry;
    }
    if (previous != null) _compare(logical, previous.id);
    return entry;
  }

  void _orphan(_Logical logical, _Attempt entry, ShadowSide side) {
    if (side == ShadowSide.legacy && identical(logical.waitingForRust, entry)) {
      logical.waitingForRust = null;
    } else if (side == ShadowSide.rust &&
        identical(logical.waitingForLegacy, entry)) {
      logical.waitingForLegacy = null;
    }
  }

  int _legacyBegin(_Logical logical, _Slot slot, ShadowSampleSource source) {
    final entry = _pair(
      logical,
      ShadowSide.legacy,
      mainStream: slot.mainStream,
      revision: slot.revision,
    );
    final attempt = entry.id;
    entry.hasLegacy = true;
    entry.source = source;
    _legacyDecisions(logical, attempt, [
      ShadowDecision(
        session: logical.id,
        attempt: attempt,
        action: ShadowAction.open,
        cause: slot.mainStream ? ShadowCause.main : ShadowCause.sub,
        deadlineMs: ShadowTrace.roundDeadline(_openTimeoutMs),
        value: RtspBufferPolicy.bytesFor(
          targetMilliseconds: slot.bufferMs,
          mainStream: slot.mainStream,
        ),
      ),
    ]);
    return attempt;
  }

  void _legacyReady(
    _Logical logical,
    int attempt,
    int width,
    int height,
    int rectWidth,
    int rectHeight,
  ) {
    final entry = _attempt(logical, attempt);
    if (width < 64 || height < 64) {
      entry.trace.hints = entry.trace.hints.merge(
        const ShadowHints(fitError: true),
      );
    }
    _legacyDecisions(logical, attempt, [
      ShadowDecision(
        session: logical.id,
        attempt: attempt,
        action: ShadowAction.ready,
      ),
    ]);
    int clamp(int value) => value.clamp(0, EngineLimits.maxDimension);
    _fact(
      logical,
      attempt,
      (target) => FirstFrameEvent(
        target,
        width: clamp(width),
        height: clamp(height),
        rectWidth: clamp(rectWidth),
        rectHeight: clamp(rectHeight),
      ),
    );
  }

  void _legacyDecisions(
    _Logical logical,
    int attempt,
    List<ShadowDecision> decisions,
  ) {
    if (decisions.isEmpty) return;
    final entry = _attempt(logical, attempt);
    final now = _parent.clock();
    entry.trace.legacy.addAll([for (final d in decisions) d.at(now)]);
    if (decisions.any(
      (d) => d.action == ShadowAction.close && d.cause == ShadowCause.intent,
    )) {
      _orphan(logical, entry, ShadowSide.legacy);
    }
    _compare(logical, attempt);
  }

  void _legacyClosed(_Logical logical, int attempt) {
    final entry = _attempt(logical, attempt);
    entry.freeze();
    entry.legacyClosed = true;
    _confirmClose(logical, entry);
  }

  void _legacyBudgetApplied(_Logical logical, int attempt, bool background) {
    final entry = _attempt(logical, attempt);
    entry.legacyApplied = background;
    _acknowledgeBudget(entry);
  }

  void _legacyProbe(
    _Logical logical,
    int attempt,
    double? videoPts,
    double? inputBytesPerSecond,
  ) {
    final entry = _attempt(logical, attempt);
    if (videoPts != null && videoPts.isFinite) {
      entry.videoPtsMs = (videoPts * 1000).round();
    }
    if (inputBytesPerSecond != null && inputBytesPerSecond.isFinite) {
      entry.inputBytesPerSecond = max(0, inputBytesPerSecond.round());
    }
    _legacyDecisions(logical, attempt, [
      ShadowDecision(
        session: logical.id,
        attempt: attempt,
        action: ShadowAction.probe,
      ),
    ]);
  }

  void _legacyLatency(_Logical logical, int attempt, double? buffered) {
    if (buffered == null || !buffered.isFinite) return;
    _attempt(logical, attempt).bufferedMs = max(0, (buffered * 1000).round());
  }

  void _fact(_Logical logical, int attempt, _FactBuilder build) {
    final entry = _attempt(logical, attempt);
    final target = entry.open;
    if (target == null) {
      entry.pending.add(build);
      return;
    }
    _send(build(target));
  }

  void _confirmClose(_Logical logical, _Attempt entry) {
    final close = entry.close;
    if (close == null || entry.closedSent) return;
    final synthetic = !entry.hasLegacy && logical.orphaned(entry);
    if (!entry.legacyClosed && !synthetic) return;
    entry.closedSent = true;
    _send(ClosedEvent(close));
  }

  void _acknowledgeBudget(_Attempt entry) {
    final pending = entry.budget;
    if (pending == null || entry.legacyApplied != pending.$2) return;
    entry.budget = null;
    _send(EffectResultEvent(pending.$1, EngineEffectOutcome.applied));
  }

  void _onOutput(EngineStepOutput output) {
    if (_stopped) return;
    _released = 0;
    final now = _parent.clock();
    final state = output.effects.whereType<PublishStateEffect>().firstOrNull;
    if (state != null) {
      for (final view in state.sessions) {
        final logical = _byId[int.tryParse(view.source.decimal) ?? -1];
        if (logical != null) logical.view = view;
      }
    }
    for (final effect in output.effects) {
      switch (effect) {
        case OpenEffect():
          _rustOpen(effect, now);
        case CloseEffect(:final target):
          _rustClose(target, now);
        case SetDecodeBudgetEffect(:final target, :final skipFrame):
          _rustBudget(target, skipFrame);
        case SetTextureSizeEffect(:final target, :final size):
          _rustRecord(
            target,
            (logical, attempt) => ShadowDecision(
              session: logical,
              attempt: attempt,
              action: ShadowAction.texture,
              cause: size == null ? ShadowCause.native : ShadowCause.sized,
              width: size?.width,
              height: size?.height,
            ),
          );
        case ProbeHealthEffect(:final target):
          _rustProbe(target);
        case PublishStateEffect():
          break;
      }
    }
    if (state != null) _rustState(state);
    _drain();
  }

  void _rustOpen(OpenEffect effect, int now) {
    final logical = _byId[int.tryParse(effect.source.decimal) ?? -1];
    if (logical == null) {
      diagnostics.factIgnored();
      return;
    }
    final entry = _pair(
      logical,
      ShadowSide.rust,
      mainStream: effect.stream == EngineStreamKind.main,
      revision: int.tryParse(effect.revision.decimal),
    );
    final attempt = entry.id;
    entry.hasRust = true;
    logical.latestRust = entry;
    entry.open = effect.target;
    _targets[(effect.target.session, effect.target.generation)] = (
      logical.id,
      attempt,
    );
    final deadline = effect.deadlineMs;
    if (_agedAdmission(logical)) {
      entry.trace.hints = entry.trace.hints.merge(
        const ShadowHints(agedAdmission: true),
      );
    }
    _addRust(
      entry,
      ShadowDecision(
        session: logical.id,
        attempt: attempt,
        action: ShadowAction.open,
        cause: effect.stream == EngineStreamKind.main
            ? ShadowCause.main
            : ShadowCause.sub,
        deadlineMs: deadline == null
            ? null
            : ShadowTrace.roundDeadline(deadline - now),
        value: effect.options.bufferBytes,
      ),
    );
    final pending = List.of(entry.pending);
    entry.pending.clear();
    for (final build in pending) {
      _send(build(effect.target));
    }
    _compare(logical, attempt);
  }

  bool _agedAdmission(_Logical opened) {
    final slot = _slots.values.where((s) => s.logical == opened.id).firstOrNull;
    if (slot == null || !slot.background) return false;
    for (final other in _slots.values) {
      if (other.logical == opened.id || !other.desired || other.background) {
        continue;
      }
      final view = _byId[other.logical]?.view;
      final queued =
          view != null &&
          !view.ready &&
          view.retryAtMs == null &&
          (view.status == EngineSessionStatus.connecting ||
              view.status == EngineSessionStatus.reconnecting);
      final openAttempt = _byId[other.logical]?.latestRust;
      final opening = openAttempt != null && openAttempt.close == null;
      if (queued && !opening) return true;
    }
    return false;
  }

  void _rustClose(EngineTarget target, int now) {
    final located = _targets[(target.session, target.generation)];
    if (located == null) {
      diagnostics.factIgnored();
      return;
    }
    final logical = _byId[located.$1]!;
    final attempt = located.$2;
    final entry = _attempt(logical, attempt);
    entry.close = target;
    final view = logical.view;
    final current = view != null && view.generation == target.generation;
    final decisions = <ShadowDecision>[];
    ShadowDecision decision(
      ShadowAction action,
      ShadowCause cause, [
      int? at,
    ]) => ShadowDecision(
      session: logical.id,
      attempt: attempt,
      action: action,
      cause: cause,
      deadlineMs: at,
    );
    final retryAt = view?.retryAtMs;
    if (current &&
        view.status == EngineSessionStatus.reconnecting &&
        retryAt != null) {
      final cause = ShadowTrace.causeOfEngine(view.failure);
      decisions
        ..add(decision(ShadowAction.close, cause))
        ..add(
          decision(
            ShadowAction.retry,
            cause,
            ShadowTrace.retryBand(retryAt - now),
          ),
        );
    } else if (current &&
        view.status == EngineSessionStatus.error &&
        view.failure != EngineFailureCause.closeTimeout) {
      final cause = ShadowTrace.causeOfEngine(view.failure);
      decisions
        ..add(decision(ShadowAction.close, cause))
        ..add(decision(ShadowAction.fail, cause));
    } else {
      decisions.add(decision(ShadowAction.close, ShadowCause.intent));
      _orphan(logical, entry, ShadowSide.rust);
    }
    if (!entry.hasLegacy) {
      _orphan(logical, entry, ShadowSide.rust);
    }
    for (final d in decisions) {
      _addRust(entry, d);
    }
    _confirmClose(logical, entry);
    _compare(logical, attempt);
  }

  void _rustBudget(EngineTarget target, EngineSkipFrame skipFrame) {
    final background = skipFrame == EngineSkipFrame.nonRef;
    _rustRecord(target, (logical, attempt) {
      final entry = _attempt(_byId[logical]!, attempt);
      entry.budget = (target, background);
      _acknowledgeBudget(entry);
      return ShadowDecision(
        session: logical,
        attempt: attempt,
        action: ShadowAction.budget,
        cause: background ? ShadowCause.nonRef : ShadowCause.normal,
      );
    });
  }

  void _rustProbe(EngineTarget target) {
    _rustRecord(target, (logical, attempt) {
      final entry = _attempt(_byId[logical]!, attempt);
      final source = entry.source;
      final frozen = entry.frozen;
      if (source != null || frozen != null) {
        _send(
          SampleEvent(
            target,
            positionMs: entry.positionMs,
            playing: frozen?.playing ?? source!.playing,
            buffering: frozen?.buffering ?? source!.buffering,
            videoPtsMs: entry.videoPtsMs,
            inputBytesPerSecond: entry.inputBytesPerSecond,
            endOfStream: frozen?.completed ?? source!.completed,
            bufferedMs: entry.bufferedMs,
          ),
        );
        entry
          ..videoPtsMs = null
          ..inputBytesPerSecond = null
          ..bufferedMs = null;
      }
      return ShadowDecision(
        session: logical,
        attempt: attempt,
        action: ShadowAction.probe,
      );
    });
  }

  void _rustRecord(
    EngineTarget target,
    ShadowDecision Function(int logical, int attempt) build,
  ) {
    final located = _targets[(target.session, target.generation)];
    if (located == null) {
      diagnostics.factIgnored();
      return;
    }
    final logical = _byId[located.$1]!;
    final decision = build(located.$1, located.$2);
    _addRust(_attempt(logical, located.$2), decision);
    _compare(logical, located.$2);
  }

  void _rustState(PublishStateEffect state) {
    for (final view in state.sessions) {
      final located = _targets[(view.session, view.generation)];
      if (located == null) continue;
      final logical = _byId[located.$1]!;
      final entry = _attempt(logical, located.$2);
      if (view.ready && !entry.rustReady) {
        entry.rustReady = true;
        _addRust(
          entry,
          ShadowDecision(
            session: logical.id,
            attempt: located.$2,
            action: ShadowAction.ready,
          ),
        );
        _compare(logical, located.$2);
      }
      if (view.status == EngineSessionStatus.error &&
          view.failure == EngineFailureCause.closeTimeout &&
          !entry.rustStuck) {
        entry.rustStuck = true;
        _addRust(
          entry,
          ShadowDecision(
            session: logical.id,
            attempt: located.$2,
            action: ShadowAction.stuck,
          ),
        );
        _compare(logical, located.$2);
      }
    }
  }

  void _addRust(_Attempt entry, ShadowDecision decision) =>
      entry.trace.rust.add(decision.at(_parent.clock()));

  void _compare(_Logical logical, int attempt, {bool force = false}) {
    final entry = logical.attempts[attempt];
    if (entry == null) return;
    if (!entry.compared) {
      final legacy = entry.trace.settled(ShadowSide.legacy);
      final rust = entry.trace.settled(ShadowSide.rust);
      final settled =
          (legacy && rust) ||
          (logical.orphaned(entry) &&
              (entry.hasLegacy ? legacy : true) &&
              (entry.hasRust ? rust : true));
      if (!force && !settled) return;
      entry.compared = true;
      diagnostics.attemptCompared();
    }
    final found = ShadowTrace.compareAttempt(
      session: logical.id,
      attempt: attempt,
      trace: entry.trace,
      history: [
        for (final entry in logical.attempts.values)
          if (entry.id < attempt) entry.trace,
      ],
    );
    for (final divergence in found) {
      if (entry.emitted.add(divergence.action.name)) {
        diagnostics.record(divergence);
      }
    }
  }
}
