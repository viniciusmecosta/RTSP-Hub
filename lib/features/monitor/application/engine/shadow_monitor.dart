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
typedef ShadowTraceObserver = void Function(
  int session,
  int attempt,
  ShadowAttemptTrace trace,
);

abstract interface class ShadowSampleSource {
  bool get playing;
  bool get buffering;
  bool get completed;
}

@immutable
final class ShadowLayoutSpec {
  const ShadowLayoutSpec({
    this.profile = EngineAdmissionProfile.standard,
    this.resourceMode = EngineResourceMode.other,
    this.defaultStreamMode = EngineDefaultStreamMode.auto,
    this.simpleMode = false,
    this.desktop = true,
    this.manualStream,
    this.focusedKey,
  });

  static EngineResourceMode parseResourceMode(String value) => switch (value) {
    'quality' => EngineResourceMode.quality,
    'light' => EngineResourceMode.light,
    _ => EngineResourceMode.other,
  };

  static EngineDefaultStreamMode parseDefaultStreamMode(String value) =>
      switch (value) {
        'main' => EngineDefaultStreamMode.main,
        'sub' => EngineDefaultStreamMode.sub,
        _ => EngineDefaultStreamMode.auto,
      };

  final EngineAdmissionProfile profile;
  final EngineResourceMode resourceMode;
  final EngineDefaultStreamMode defaultStreamMode;
  final bool simpleMode;
  final bool desktop;
  final EngineStreamKind? manualStream;
  final String? focusedKey;

  @override
  bool operator ==(Object other) =>
      other is ShadowLayoutSpec &&
      other.profile == profile &&
      other.resourceMode == resourceMode &&
      other.defaultStreamMode == defaultStreamMode &&
      other.simpleMode == simpleMode &&
      other.desktop == desktop &&
      other.manualStream == manualStream &&
      other.focusedKey == focusedKey;

  @override
  int get hashCode => Object.hash(
    profile,
    resourceMode,
    defaultStreamMode,
    simpleMode,
    desktop,
    manualStream,
    focusedKey,
  );
}

@immutable
final class ShadowSessionSpec {
  const ShadowSessionSpec({
    required this.owner,
    required this.key,
    required this.mainStream,
    required this.bufferMs,
    this.hasSubStream,
    this.desktop = true,
    this.profile,
    this.focused = false,
    this.layout,
    this.firstFrameTimeout = const Duration(seconds: 8),
    this.retryEnabled = true,
    this.liveTuning = false,
  });

  final Object owner;
  final String key;
  final bool mainStream;
  final int bufferMs;
  final bool? hasSubStream;
  final bool desktop;
  final EngineAdmissionProfile? profile;
  final bool focused;
  final ShadowLayoutSpec? layout;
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
    this.onTrace,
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
  final ShadowTraceObserver? onTrace;
  final Expando<ShadowMonitor> _monitors = Expando('shadow-monitor');
  final Expando<ShadowLayoutSpec> _layouts = Expando('shadow-layout');
  int _epochs = 0;

  ShadowMonitor? monitorOf(Object owner) => _monitors[owner];

  void configureLayout(Object owner, ShadowLayoutSpec layout) {
    _layouts[owner] = layout;
    _monitors[owner]?.configureLayout(layout);
  }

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
    if (_released || _monitor._stopped || _slot.desired == desired) return;
    _slot.desired = desired;
    _monitor._publishLayout();
  }

  void pause() {
    if (_monitor._active) desire(false);
  }

  void explicitRetry() {
    if (_released || _monitor._stopped) return;
    _monitor._explicitRetry(_slot);
  }

  void background(bool background) {
    if (_released || _monitor._stopped || _slot.background == background) {
      return;
    }
    _slot.background = background;
    _monitor._publishLayout();
  }

  void resize(int width, int height) {
    if (_released || _monitor._stopped) return;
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
      _monitor._fact(_logical, attempt, const _PendingOpened());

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
      _monitor._fact(_logical, attempt, _PendingFailure(kind));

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
      _monitor._legacyPosition(_logical, attempt, position);

  void freeze(int attempt) => _monitor._legacyFreeze(_logical, attempt);
}

final class _Slot {
  _Slot(this.key, this.logical, this.revision);

  final String key;
  final int logical;
  int refs = 0;
  int revision;
  int? explicitRetryRevision;
  bool desired = false;
  bool background = false;
  bool mainStream = false;
  bool hasSubStream = true;
  bool desktop = true;
  bool focused = false;
  EngineAdmissionProfile profile = EngineAdmissionProfile.standard;
  int bufferMs = 400;
  (int, int)? box;
}

final class _Logical {
  _Logical(this.id, this.key);

  final int id;
  final String key;
  int next = 0;
  final attempts = SplayTreeMap<int, _Attempt>();
  final rustSessions = <EngineId>{};
  _Attempt? waitingForLegacy;
  _Attempt? waitingForRust;
  _Attempt? latestRust;
  EngineSessionView? view;
  bool inRustState = false;
  bool failedBeforeWindow = false;

  bool orphaned(_Attempt entry) =>
      (!entry.hasRust && !identical(waitingForRust, entry)) ||
      (!entry.hasLegacy && !identical(waitingForLegacy, entry));
}

sealed class _PendingFact {
  const _PendingFact();

  EngineEvent build(EngineTarget target);
}

final class _PendingOpened extends _PendingFact {
  const _PendingOpened();

  @override
  EngineEvent build(EngineTarget target) => OpenedEvent(target);
}

final class _PendingFirstFrame extends _PendingFact {
  const _PendingFirstFrame(
    this.width,
    this.height,
    this.rectWidth,
    this.rectHeight,
  );

  final int width;
  final int height;
  final int rectWidth;
  final int rectHeight;

  @override
  EngineEvent build(EngineTarget target) => FirstFrameEvent(
    target,
    width: width,
    height: height,
    rectWidth: rectWidth,
    rectHeight: rectHeight,
  );
}

final class _PendingFailure extends _PendingFact {
  const _PendingFailure(this.kind);

  final EngineFailureKind kind;

  @override
  EngineEvent build(EngineTarget target) => FailureEvent(target, kind);
}

final class _Attempt {
  _Attempt(this.id);

  final int id;
  final trace = ShadowAttemptTrace();
  bool? mainStream;
  int? revision;
  bool hasLegacy = false;
  bool hasRust = false;
  final pending = <_PendingFact>[];
  final emitted = <(ShadowAction, ShadowDivergenceKind)>{};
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

  void freeze({bool clearPending = false}) {
    final source = this.source;
    if (frozen == null && source != null) {
      frozen = (
        playing: source.playing,
        buffering: source.buffering,
        completed: source.completed,
      );
    }
    this.source = null;
    if (clearPending) pending.clear();
  }
}

final class ShadowMonitor with WidgetsBindingObserver {
  ShadowMonitor._(this._parent, ShadowSessionSpec spec, int epoch)
    : _owner = spec.owner,
      _openTimeoutMs = spec.firstFrameTimeout.inMilliseconds,
      _bridge = _parent.bridgeFactory(_parent.clock),
      _layout = _parent._layouts[spec.owner] ?? spec.layout {
    _outputs = _bridge.outputs.listen(_onOutput);
    _failures = _bridge.failures.listen((failure) => _stop(failure.reason));
    if (_parent.observeLifecycle) {
      WidgetsBinding.instance.addObserver(this);
      _observingLifecycle = true;
    }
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

  static const int maxRetainedAttempts = 4;

  final ShadowMonitors _parent;
  final Object _owner;
  final int _openTimeoutMs;
  final EngineBridge _bridge;
  StreamSubscription<EngineStepOutput>? _outputs;
  StreamSubscription<EngineBridgeFailure>? _failures;
  final _slots = <String, _Slot>{};
  final _logicals = <String, _Logical>{};
  final _byId = <int, _Logical>{};
  final _targets = <(EngineId, EngineId), (int, int)>{};
  final _lastGeneration = <EngineId, EngineId>{};
  final _outbox = ListQueue<EngineEvent>();
  ShadowLayoutSpec? _layout;
  int _released = 0;
  int _nextLogical = 1;
  int _nextRevision = 1;
  int _pageRevision = 0;
  bool _active = true;
  bool _stopped = false;
  bool _closing = false;
  bool _observingLifecycle = false;
  bool _bridgeClosed = false;
  Timer? _idle;

  ShadowDiagnostics get diagnostics => _parent.diagnostics;
  EngineBridge get bridge => _bridge;
  bool get running => !_stopped;
  bool get observingLifecycle => _observingLifecycle;
  int get retainedAttempts =>
      _byId.values.fold(0, (sum, logical) => sum + logical.attempts.length);
  int get retainedTargets => _targets.length;
  int get retainedLogicals => _logicals.length;
  int get retainedSources => _byId.values.fold(
    0,
    (sum, logical) =>
        sum + logical.attempts.values.where((a) => a.source != null).length,
  );
  int get retainedPendingFacts => _byId.values.fold(
    0,
    (sum, logical) =>
        sum +
        logical.attempts.values.fold(0, (acc, a) => acc + a.pending.length),
  );

  Map<int, List<ShadowAttemptTrace>> get traces => {
    for (final logical in _byId.values)
      logical.id: [for (final entry in logical.attempts.values) entry.trace],
  };

  void configureLayout(ShadowLayoutSpec layout) {
    if (_stopped || _layout == layout) return;
    _layout = layout;
    _publishLayout();
  }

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
    if (_stopped) return;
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
    _idle = null;
    if (!_stopped) flush();
    _stopped = true;
    _parent._release(this);
    _cleanup();
    await _closeBridge();
  }

  Future<void> _closeBridge() {
    if (_bridgeClosed) return Future.value();
    _bridgeClosed = true;
    return _bridge.shutdown();
  }

  void _cleanup() {
    _idle?.cancel();
    _idle = null;
    if (_observingLifecycle) {
      _observingLifecycle = false;
      WidgetsBinding.instance.removeObserver(this);
    }
    unawaited(_outputs?.cancel());
    _outputs = null;
    unawaited(_failures?.cancel());
    _failures = null;
    _outbox.clear();
    _slots.clear();
    _targets.clear();
    _lastGeneration.clear();
    for (final logical in _byId.values) {
      for (final entry in logical.attempts.values) {
        entry.source = null;
        entry.pending.clear();
      }
      logical.attempts.clear();
      logical.rustSessions.clear();
      logical.waitingForLegacy = null;
      logical.waitingForRust = null;
      logical.latestRust = null;
      logical.view = null;
      logical.inRustState = false;
    }
    _logicals.clear();
    _byId.clear();
  }

  ShadowLink _register(ShadowSessionSpec spec) {
    if (_stopped) {
      return ShadowLink._(this, _Slot(spec.key, 0, 0), _Logical(0, spec.key));
    }
    _idle?.cancel();
    _idle = null;
    if (spec.layout case final layout?) _layout = layout;
    final logical = _logicals[spec.key] ??= _newLogical(spec.key);
    final slot = _slots[spec.key] ??= _Slot(
      spec.key,
      logical.id,
      _nextRevision++,
    );
    if (slot.refs > 0) {
      slot.revision = _nextRevision++;
      slot.explicitRetryRevision = null;
    }
    slot.refs++;
    slot.mainStream = spec.mainStream;
    slot.hasSubStream = spec.hasSubStream ?? !spec.mainStream;
    slot.desktop = spec.desktop;
    if (spec.profile case final profile?) slot.profile = profile;
    slot.focused = spec.focused;
    slot.bufferMs = spec.bufferMs;
    slot.desired = false;
    _publishLayout();
    return ShadowLink._(this, slot, logical);
  }

  _Logical _newLogical(String key) {
    final logical = _Logical(_nextLogical++, key);
    _byId[logical.id] = logical;
    return logical;
  }

  void _explicitRetry(_Slot slot) {
    if (_stopped) return;
    slot.revision = _nextRevision++;
    slot.explicitRetryRevision = slot.revision;
    slot.desired = true;
    _publishLayout();
  }

  void _unregister(_Slot slot) {
    if (_stopped) return;
    slot.refs--;
    if (slot.refs <= 0) _slots.remove(slot.key);
    _publishLayout();
    _prune();
    if (_slots.isEmpty && !_closing) {
      _idle?.cancel();
      _idle = Timer(_parent.idleShutdown, () => unawaited(shutdown()));
    }
  }

  void _publishLayout() {
    if (_stopped) return;
    final slots = _slots.values.toList(growable: false);
    final layout = _layout;
    final EngineLayoutSettings settings;
    int? focus;
    if (layout != null) {
      final focusedKey = layout.focusedKey;
      if (focusedKey != null) {
        final focusedSlot = _slots[focusedKey];
        if (focusedSlot != null && focusedSlot.desired) {
          focus = focusedSlot.logical;
        }
      }
      settings = EngineLayoutSettings(
        profile: layout.profile,
        resourceMode: layout.resourceMode,
        defaultStreamMode: layout.defaultStreamMode,
        simpleMode: layout.simpleMode,
        desktop: layout.desktop,
        manualStream: layout.manualStream,
        bufferMs: slots.isEmpty ? 400 : max(0, slots.first.bufferMs),
      );
    } else {
      final settled = slots.where((slot) => slot.desired).toList();
      final explicitFocus = settled.where((slot) => slot.focused).toList();
      if (explicitFocus.length == 1) {
        focus = explicitFocus.single.logical;
      } else if (settled.any((slot) => slot.background)) {
        final foreground = settled.where((slot) => !slot.background).toList();
        if (foreground.length == 1) focus = foreground.single.logical;
      }
      final subCapable = settled.where((slot) => slot.hasSubStream).toList();
      final wantsMain = subCapable.where((slot) => slot.mainStream).toList();
      final wantsSub = subCapable.where((slot) => !slot.mainStream).toList();
      final simpleMixed = wantsMain.length == 1 && wantsSub.isNotEmpty;
      if (simpleMixed) focus = wantsMain.single.logical;
      final EngineStreamKind? manualStream = simpleMixed
          ? null
          : (wantsMain.isNotEmpty && wantsSub.isEmpty)
          ? EngineStreamKind.main
          : null;
      settings = EngineLayoutSettings(
        profile: slots.isEmpty
            ? EngineAdmissionProfile.standard
            : slots.first.profile,
        simpleMode: simpleMixed,
        desktop: slots.isEmpty ? true : slots.first.desktop,
        manualStream: manualStream,
        bufferMs: slots.isEmpty ? 400 : max(0, slots.first.bufferMs),
      );
    }
    _submit(
      ReplaceLayoutEvent(
        pageRevision: EngineId.of(++_pageRevision),
        settings: settings,
        focus: focus == null ? null : EngineId.of(focus),
        slots: [
          for (final slot in slots)
            EngineSlot(
              source: EngineId.of(slot.logical),
              visible: slot.desired,
              hasSubStream: slot.hasSubStream,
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
    if (_stopped) return;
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
    _cleanup();
    unawaited(_closeBridge());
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
        waiting.pending.clear();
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
    if (previous != null) {
      if (legacy) previous.pending.clear();
      _compare(logical, previous.id);
    }
    return entry;
  }

  void _orphan(_Logical logical, _Attempt entry, ShadowSide side) {
    if (side == ShadowSide.legacy && identical(logical.waitingForRust, entry)) {
      logical.waitingForRust = null;
      entry.pending.clear();
    } else if (side == ShadowSide.rust &&
        identical(logical.waitingForLegacy, entry)) {
      logical.waitingForLegacy = null;
    }
  }

  int _legacyBegin(_Logical logical, _Slot slot, ShadowSampleSource source) {
    if (_stopped) return -1;
    final entry = _pair(
      logical,
      ShadowSide.legacy,
      mainStream: slot.mainStream,
      revision: slot.revision,
    );
    final attempt = entry.id;
    entry.hasLegacy = true;
    entry.source = source;
    if (slot.explicitRetryRevision != null &&
        slot.revision == slot.explicitRetryRevision) {
      entry.trace.hints = entry.trace.hints.merge(
        const ShadowHints(explicitRetryReset: true),
      );
    }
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
    if (_stopped) return;
    final entry = logical.attempts[attempt];
    if (entry == null) return;
    final slot = _slots[logical.key];
    if (slot != null && entry.revision == slot.explicitRetryRevision) {
      slot.explicitRetryRevision = null;
    }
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
    _fact(
      logical,
      attempt,
      _PendingFirstFrame(
        width.clamp(0, EngineLimits.maxDimension),
        height.clamp(0, EngineLimits.maxDimension),
        rectWidth.clamp(0, EngineLimits.maxDimension),
        rectHeight.clamp(0, EngineLimits.maxDimension),
      ),
    );
  }

  void _legacyDecisions(
    _Logical logical,
    int attempt,
    List<ShadowDecision> decisions,
  ) {
    if (_stopped || decisions.isEmpty) return;
    final entry = logical.attempts[attempt];
    if (entry == null) return;
    final now = _parent.clock();
    entry.trace.legacy.addAll([for (final d in decisions) d.at(now)]);
    if (decisions.any(
      (d) => d.action == ShadowAction.close && d.cause == ShadowCause.intent,
    )) {
      _orphan(logical, entry, ShadowSide.legacy);
    }
    _compare(logical, attempt);
    _prune();
  }

  void _legacyClosed(_Logical logical, int attempt) {
    if (_stopped) return;
    final entry = logical.attempts[attempt];
    if (entry == null) return;
    entry.freeze(clearPending: entry.hasRust || logical.orphaned(entry));
    entry.legacyClosed = true;
    _confirmClose(logical, entry);
    _compare(logical, attempt);
    _prune();
  }

  void _legacyBudgetApplied(_Logical logical, int attempt, bool background) {
    if (_stopped) return;
    final entry = logical.attempts[attempt];
    if (entry == null) return;
    entry.legacyApplied = background;
    _acknowledgeBudget(entry);
  }

  void _legacyProbe(
    _Logical logical,
    int attempt,
    double? videoPts,
    double? inputBytesPerSecond,
  ) {
    if (_stopped) return;
    final entry = logical.attempts[attempt];
    if (entry == null) return;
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
    if (_stopped || buffered == null || !buffered.isFinite) return;
    final entry = logical.attempts[attempt];
    if (entry == null) return;
    entry.bufferedMs = max(0, (buffered * 1000).round());
  }

  void _legacyPosition(_Logical logical, int attempt, Duration position) {
    if (_stopped) return;
    final entry = logical.attempts[attempt];
    if (entry == null) return;
    entry.positionMs = position.inMilliseconds;
  }

  void _legacyFreeze(_Logical logical, int attempt) {
    if (_stopped) return;
    final entry = logical.attempts[attempt];
    if (entry == null) return;
    entry.freeze(clearPending: entry.hasRust || logical.orphaned(entry));
  }

  void _fact(_Logical logical, int attempt, _PendingFact fact) {
    if (_stopped) return;
    final entry = logical.attempts[attempt];
    if (entry == null) return;
    final target = entry.open;
    if (target == null) {
      if (!logical.orphaned(entry) &&
          entry.pending.length < EngineLimits.maxEventsPerBatch) {
        entry.pending.add(fact);
      }
      return;
    }
    _send(fact.build(target));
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

  void _unexpectedEffect({
    required ShadowAction action,
    ShadowCause cause = ShadowCause.none,
    int? atMs,
  }) {
    diagnostics.factIgnored();
    diagnostics.record(
      ShadowDivergence(
        session: 0,
        attempt: -1,
        action: action,
        kind: ShadowDivergenceKind.unexpected,
        rust: ShadowDecision(
          session: 0,
          attempt: -1,
          action: action,
          cause: cause,
          atMs: atMs ?? _parent.clock(),
        ),
      ),
    );
  }

  void _onOutput(EngineStepOutput output) {
    if (_stopped) return;
    _released = 0;
    final now = _parent.clock();
    final state = output.effects.whereType<PublishStateEffect>().firstOrNull;
    if (state != null) {
      for (final logical in _byId.values) {
        logical.inRustState = false;
      }
      for (final view in state.sessions) {
        final logical = _byId[int.tryParse(view.source.decimal) ?? -1];
        if (logical != null) {
          logical.view = view;
          logical.inRustState = true;
        }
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
            ShadowAction.texture,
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
    _prune();
    _drain();
  }

  void _rustOpen(OpenEffect effect, int now) {
    final logical = _byId[int.tryParse(effect.source.decimal) ?? -1];
    if (logical == null) {
      _unexpectedEffect(
        action: ShadowAction.open,
        cause: effect.stream == EngineStreamKind.main
            ? ShadowCause.main
            : ShadowCause.sub,
        atMs: now,
      );
      return;
    }
    final previousGen = _lastGeneration[effect.target.session];
    final nonMonotonic =
        effect.target.generation.isZero ||
        (previousGen != null &&
            effect.target.generation.compareTo(previousGen) <= 0);
    final overlappingOpen =
        logical.latestRust != null && logical.latestRust!.close == null;
    final entry = _pair(
      logical,
      ShadowSide.rust,
      mainStream: effect.stream == EngineStreamKind.main,
      revision: int.tryParse(effect.revision.decimal),
    );
    final attempt = entry.id;
    entry.hasRust = true;
    logical.latestRust = entry;
    logical.rustSessions.add(effect.target.session);
    entry.open = effect.target;
    final key = (effect.target.session, effect.target.generation);
    final duplicateTarget = _targets.containsKey(key);
    final deadline = effect.deadlineMs;
    final openDecision = ShadowDecision(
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
    );
    if (nonMonotonic || duplicateTarget || overlappingOpen) {
      diagnostics.record(
        ShadowDivergence(
          session: logical.id,
          attempt: attempt,
          action: ShadowAction.open,
          kind: ShadowDivergenceKind.unexpected,
          rust: openDecision.at(now),
        ),
      );
    }
    if (!nonMonotonic && !duplicateTarget) {
      _lastGeneration[effect.target.session] = effect.target.generation;
      _targets[key] = (logical.id, attempt);
    }
    if (_agedAdmission(logical)) {
      entry.trace.hints = entry.trace.hints.merge(
        const ShadowHints(agedAdmission: true),
      );
    }
    final slot = _slots[logical.key];
    if (slot != null &&
        slot.explicitRetryRevision != null &&
        entry.revision == slot.explicitRetryRevision) {
      entry.trace.hints = entry.trace.hints.merge(
        const ShadowHints(explicitRetryReset: true),
      );
    }
    _addRust(entry, openDecision);
    final pending = List.of(entry.pending);
    entry.pending.clear();
    for (final fact in pending) {
      _send(fact.build(effect.target));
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
      _unexpectedEffect(action: ShadowAction.close, atMs: now);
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
    _rustRecord(target, ShadowAction.budget, (logical, attempt) {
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
    _rustRecord(target, ShadowAction.probe, (logical, attempt) {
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
    ShadowAction action,
    ShadowDecision Function(int logical, int attempt) build,
  ) {
    final located = _targets[(target.session, target.generation)];
    if (located == null) {
      _unexpectedEffect(action: action);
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
        final slot = _slots[logical.key];
        if (slot != null && entry.revision == slot.explicitRetryRevision) {
          slot.explicitRetryRevision = null;
        }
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

  bool _failedSinceReady(_Logical logical, List<ShadowAttemptTrace> history) {
    bool has(List<ShadowDecision> decisions, ShadowAction action) =>
        decisions.any((d) => d.action == action);
    for (final trace in history.reversed) {
      if (has(trace.legacy, ShadowAction.ready) ||
          has(trace.rust, ShadowAction.ready)) {
        return false;
      }
      if (has(trace.legacy, ShadowAction.fail) &&
          has(trace.rust, ShadowAction.fail)) {
        return true;
      }
    }
    return logical.failedBeforeWindow;
  }

  void _compare(_Logical logical, int attempt, {bool force = false}) {
    if (_stopped) return;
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
    if (entry.hasRust || logical.orphaned(entry)) {
      entry.pending.clear();
    }
    final history = [
      for (final previous in logical.attempts.values)
        if (previous.id < attempt) previous.trace,
    ];
    final found = ShadowTrace.compareAttempt(
      session: logical.id,
      attempt: attempt,
      trace: entry.trace,
      history: history,
      failedSinceReady: _failedSinceReady(logical, history),
    );
    for (final divergence in found) {
      if (entry.emitted.add((divergence.action, divergence.kind))) {
        diagnostics.record(divergence);
      }
    }
    _parent.onTrace?.call(logical.id, entry.id, entry.trace);
  }

  bool _reclaimableAttempt(_Logical logical, _Attempt entry) =>
      entry.compared &&
      (!entry.hasLegacy || entry.legacyClosed) &&
      (!entry.hasRust || entry.closedSent) &&
      !identical(logical.waitingForLegacy, entry) &&
      !identical(logical.waitingForRust, entry);

  void _evictAttempt(_Logical logical, _Attempt entry) {
    bool has(List<ShadowDecision> decisions, ShadowAction action) =>
        decisions.any((d) => d.action == action);
    if (has(entry.trace.legacy, ShadowAction.ready) ||
        has(entry.trace.rust, ShadowAction.ready)) {
      logical.failedBeforeWindow = false;
    } else if (has(entry.trace.legacy, ShadowAction.fail) &&
        has(entry.trace.rust, ShadowAction.fail)) {
      logical.failedBeforeWindow = true;
    }
    entry.source = null;
    entry.pending.clear();
    if (entry.open case final open?) {
      _targets.remove((open.session, open.generation));
    }
    if (entry.close case final close?) {
      _targets.remove((close.session, close.generation));
    }
    if (identical(logical.latestRust, entry)) logical.latestRust = null;
    logical.attempts.remove(entry.id);
  }

  void _prune() {
    if (_stopped) return;
    final removableLogicals = <_Logical>[];
    for (final logical in _byId.values) {
      if (!_slots.containsKey(logical.key) && !logical.inRustState) {
        if (logical.waitingForRust case final waiting?
            when waiting.trace.settled(ShadowSide.legacy)) {
          _orphan(logical, waiting, ShadowSide.legacy);
          _compare(logical, waiting.id);
        }
        if (logical.waitingForLegacy case final waiting?
            when waiting.trace.settled(ShadowSide.rust) && waiting.closedSent) {
          _orphan(logical, waiting, ShadowSide.rust);
          _compare(logical, waiting.id);
        }
      }
      if (logical.attempts.length > maxRetainedAttempts) {
        final candidates = [
          for (final entry in logical.attempts.values)
            if (_reclaimableAttempt(logical, entry)) entry,
        ];
        var excess = logical.attempts.length - maxRetainedAttempts;
        for (final entry in candidates) {
          if (excess <= 0) break;
          _evictAttempt(logical, entry);
          excess--;
        }
      }
      if (!_slots.containsKey(logical.key) &&
          !logical.inRustState &&
          logical.waitingForLegacy == null &&
          logical.waitingForRust == null &&
          logical.attempts.values.every(
            (entry) => _reclaimableAttempt(logical, entry),
          )) {
        removableLogicals.add(logical);
      }
    }
    for (final logical in removableLogicals) {
      for (final entry in logical.attempts.values.toList()) {
        _evictAttempt(logical, entry);
      }
      for (final session in logical.rustSessions) {
        _lastGeneration.remove(session);
      }
      logical.rustSessions.clear();
      logical.view = null;
      _logicals.remove(logical.key);
      _byId.remove(logical.id);
    }
  }
}
