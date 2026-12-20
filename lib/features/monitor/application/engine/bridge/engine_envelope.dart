import 'dart:convert';
import 'dart:typed_data';

import 'engine_abi.dart';

extension type const EngineId._(String decimal) {
  factory EngineId.of(int value) {
    if (value < 0) throw ArgumentError.value(value, 'value');
    return EngineId._(value.toString());
  }

  static final BigInt _max = (BigInt.one << 64) - BigInt.one;
  static final RegExp _canonical = RegExp(r'^(0|[1-9][0-9]{0,19})$');

  static EngineId? tryParse(String value) {
    if (!_canonical.hasMatch(value)) return null;
    if (BigInt.parse(value) > _max) return null;
    return EngineId._(value);
  }

  bool get isZero => decimal == '0';

  int compareTo(EngineId other) {
    final byLength = decimal.length.compareTo(other.decimal.length);
    return byLength != 0 ? byLength : decimal.compareTo(other.decimal);
  }
}

abstract interface class _WireEnum {
  String get wire;
}

enum EngineAdmissionProfile implements _WireEnum {
  television('television'),
  light('light'),
  standard('standard');

  const EngineAdmissionProfile(this.wire);
  @override
  final String wire;
}

enum EngineResourceMode implements _WireEnum {
  quality('quality'),
  light('light'),
  other('other');

  const EngineResourceMode(this.wire);
  @override
  final String wire;
}

enum EngineDefaultStreamMode implements _WireEnum {
  auto('auto'),
  main('main'),
  sub('sub');

  const EngineDefaultStreamMode(this.wire);
  @override
  final String wire;
}

enum EngineStreamKind implements _WireEnum {
  main('main'),
  sub('sub');

  const EngineStreamKind(this.wire);
  @override
  final String wire;
}

enum EngineFailureKind implements _WireEnum {
  timeout('timeout'),
  authentication('authentication'),
  connectionRefused('connection_refused'),
  unreachable('unreachable'),
  notFound('not_found'),
  invalidAddress('invalid_address'),
  unsupportedCodec('unsupported_codec'),
  codecFailure('codec_failure'),
  malformedStream('malformed_stream'),
  unknown('unknown');

  const EngineFailureKind(this.wire);
  @override
  final String wire;
}

enum EngineEffectOutcome implements _WireEnum {
  applied('applied'),
  missingSecret('missing_secret'),
  missingConfig('missing_config'),
  rejected('rejected');

  const EngineEffectOutcome(this.wire);
  @override
  final String wire;
}

enum EngineSkipFrame implements _WireEnum {
  nonRef('nonref'),
  nonKey('nonkey'),
  normal('default');

  const EngineSkipFrame(this.wire);
  @override
  final String wire;
}

enum EngineAdaptiveStep implements _WireEnum {
  none('none'),
  deferAndSpace('defer_and_space'),
  reduceHidden('reduce_hidden'),
  preferSubStream('prefer_sub_stream'),
  suggestSmallerPage('suggest_smaller_page');

  const EngineAdaptiveStep(this.wire);
  @override
  final String wire;
}

enum EngineAdaptiveReason implements _WireEnum {
  none('none'),
  frameDrops('frame_drops'),
  renderQueue('render_queue'),
  frameDropsAndRenderQueue('frame_drops_and_render_queue');

  const EngineAdaptiveReason(this.wire);
  @override
  final String wire;
}

final class EngineAdaptiveState {
  const EngineAdaptiveState({
    this.enabled = false,
    this.step = EngineAdaptiveStep.none,
    this.reason = EngineAdaptiveReason.none,
    this.suggestedPageSize,
  });

  static const EngineAdaptiveState disabled = EngineAdaptiveState();

  factory EngineAdaptiveState._read(_Reader reader) {
    final state = EngineAdaptiveState(
      enabled: reader.flag('enabled'),
      step: reader.choice('step', EngineAdaptiveStep.values),
      reason: reader.choice('reason', EngineAdaptiveReason.values),
      suggestedPageSize: reader.optionalInteger(
        'suggested_page_size',
        1,
        EngineLimits.maxSlots,
      ),
    );
    reader.finish();
    return state;
  }

  final bool enabled;
  final EngineAdaptiveStep step;
  final EngineAdaptiveReason reason;
  final int? suggestedPageSize;

  bool get isDefault =>
      !enabled &&
      step == EngineAdaptiveStep.none &&
      reason == EngineAdaptiveReason.none &&
      suggestedPageSize == null;

  Map<String, Object?> toJson() => {
    'enabled': enabled,
    'step': step.wire,
    'reason': reason.wire,
    'suggested_page_size': suggestedPageSize,
  };

  @override
  bool operator ==(Object other) =>
      other is EngineAdaptiveState &&
      other.enabled == enabled &&
      other.step == step &&
      other.reason == reason &&
      other.suggestedPageSize == suggestedPageSize;

  @override
  int get hashCode => Object.hash(enabled, step, reason, suggestedPageSize);
}

enum EngineSessionStatus implements _WireEnum {
  idle('idle'),
  paused('paused'),
  connecting('connecting'),
  reconnecting('reconnecting'),
  playing('playing'),
  error('error');

  const EngineSessionStatus(this.wire);
  @override
  final String wire;
}

enum EngineFailureCause implements _WireEnum {
  timeout('timeout'),
  authentication('authentication'),
  connectionRefused('connection_refused'),
  unreachable('unreachable'),
  notFound('not_found'),
  invalidAddress('invalid_address'),
  unsupportedCodec('unsupported_codec'),
  codecFailure('codec_failure'),
  malformedStream('malformed_stream'),
  unknown('unknown'),
  openTimeout('open_timeout'),
  firstFrameTimeout('first_frame_timeout'),
  stalled('stalled'),
  latencyResync('latency_resync'),
  missingSecret('missing_secret'),
  missingConfig('missing_config'),
  effectRejected('effect_rejected'),
  generationExhausted('generation_exhausted'),
  closeTimeout('close_timeout');

  const EngineFailureCause(this.wire);
  @override
  final String wire;
}

final class EngineConfig {
  const EngineConfig({
    required this.epoch,
    this.firstFrameTimeoutMs = 8000,
    this.openTimeoutMs = 8000,
    this.closeTimeoutMs = 10000,
    this.retryEnabled = true,
    this.liveTuning = false,
    this.sizedTextures = false,
    this.openCap = false,
    this.adaptive = false,
    this.jitterSeed = const EngineId._('0'),
  });

  factory EngineConfig.fromJson(Map<String, Object?> json) {
    final reader = _Reader(json, 'config');
    reader.version();
    final config = EngineConfig(
      epoch: reader.id('epoch'),
      firstFrameTimeoutMs: reader.integer('first_frame_timeout_ms', 1),
      openTimeoutMs: reader.integer('open_timeout_ms', 1),
      closeTimeoutMs: reader.integer('close_timeout_ms', 1),
      retryEnabled: reader.flag('retry_enabled'),
      liveTuning: reader.flag('live_tuning'),
      sizedTextures: reader.flag('sized_textures'),
      openCap: reader.flag('open_cap'),
      adaptive: reader.optionalFlagIfPresent('adaptive') ?? false,
      jitterSeed: reader.id('jitter_seed'),
    );
    reader.finish();
    return config;
  }

  static EngineConfig decode(Uint8List bytes) =>
      EngineConfig.fromJson(_decodeObject(bytes));

  final EngineId epoch;
  final int firstFrameTimeoutMs;
  final int openTimeoutMs;
  final int closeTimeoutMs;
  final bool retryEnabled;
  final bool liveTuning;
  final bool sizedTextures;
  final bool openCap;
  final bool adaptive;
  final EngineId jitterSeed;

  Map<String, Object?> toJson() => {
    'version': engineEnvelopeVersion,
    'epoch': epoch.decimal,
    'first_frame_timeout_ms': firstFrameTimeoutMs,
    'open_timeout_ms': openTimeoutMs,
    'close_timeout_ms': closeTimeoutMs,
    'retry_enabled': retryEnabled,
    'live_tuning': liveTuning,
    'sized_textures': sizedTextures,
    'open_cap': openCap,
    if (adaptive) 'adaptive': true,
    'jitter_seed': jitterSeed.decimal,
  };

  Uint8List encode() => _encodeValidated(toJson(), EngineConfig.fromJson);
}

final class EngineTarget {
  const EngineTarget({
    required this.session,
    required this.generation,
    required this.op,
  });

  factory EngineTarget._read(_Reader reader) => EngineTarget(
    session: reader.id('session_id', nonZero: true),
    generation: reader.id('generation'),
    op: reader.id('op_id'),
  );

  final EngineId session;
  final EngineId generation;
  final EngineId op;

  Map<String, Object?> _fields() => {
    'session_id': session.decimal,
    'generation': generation.decimal,
    'op_id': op.decimal,
  };

  @override
  bool operator ==(Object other) =>
      other is EngineTarget &&
      other.session == session &&
      other.generation == generation &&
      other.op == op;

  @override
  int get hashCode => Object.hash(session, generation, op);
}

final class EngineLayoutSettings {
  const EngineLayoutSettings({
    this.profile = EngineAdmissionProfile.standard,
    this.resourceMode = EngineResourceMode.other,
    this.defaultStreamMode = EngineDefaultStreamMode.auto,
    this.simpleMode = false,
    this.desktop = true,
    this.manualStream,
    this.bufferMs = 400,
  });

  factory EngineLayoutSettings._read(_Reader reader) {
    final settings = EngineLayoutSettings(
      profile: reader.choice('profile', EngineAdmissionProfile.values),
      resourceMode: reader.choice('resource_mode', EngineResourceMode.values),
      defaultStreamMode: reader.choice(
        'default_stream_mode',
        EngineDefaultStreamMode.values,
      ),
      simpleMode: reader.flag('simple_mode'),
      desktop: reader.flag('desktop'),
      manualStream: reader.optionalChoice(
        'manual_stream',
        EngineStreamKind.values,
      ),
      bufferMs: reader.integer('buffer_ms', 0),
    );
    reader.finish();
    return settings;
  }

  final EngineAdmissionProfile profile;
  final EngineResourceMode resourceMode;
  final EngineDefaultStreamMode defaultStreamMode;
  final bool simpleMode;
  final bool desktop;
  final EngineStreamKind? manualStream;
  final int bufferMs;

  Map<String, Object?> toJson() => {
    'profile': profile.wire,
    'resource_mode': resourceMode.wire,
    'default_stream_mode': defaultStreamMode.wire,
    'simple_mode': simpleMode,
    'desktop': desktop,
    'manual_stream': manualStream?.wire,
    'buffer_ms': bufferMs,
  };
}

final class EngineSlot {
  const EngineSlot({
    required this.source,
    required this.visible,
    required this.hasSubStream,
    required this.revision,
  });

  factory EngineSlot._read(_Reader reader) {
    final slot = EngineSlot(
      source: reader.id('source'),
      visible: reader.flag('visible'),
      hasSubStream: reader.flag('has_sub_stream'),
      revision: reader.id('revision'),
    );
    reader.finish();
    return slot;
  }

  final EngineId source;
  final bool visible;
  final bool hasSubStream;
  final EngineId revision;

  Map<String, Object?> toJson() => {
    'source': source.decimal,
    'visible': visible,
    'has_sub_stream': hasSubStream,
    'revision': revision.decimal,
  };
}

sealed class EngineEvent {
  const EngineEvent();

  factory EngineEvent.fromJson(Map<String, Object?> json) {
    final reader = _Reader(json, 'event');
    final type = reader.text('type');
    final EngineEvent event = switch (type) {
      'replace_layout' => ReplaceLayoutEvent._read(reader),
      'lifecycle' => LifecycleEvent(active: reader.flag('active')),
      'resize' => ResizeEvent(
        slot: reader.integer('slot', 0, EngineLimits.maxSlots - 1),
        width: reader.integer('width', 0, EngineLimits.maxDimension),
        height: reader.integer('height', 0, EngineLimits.maxDimension),
      ),
      'opened' => OpenedEvent(EngineTarget._read(reader)),
      'first_frame' => FirstFrameEvent._read(reader),
      'sample' => SampleEvent._read(reader),
      'metrics' => MetricsEvent._read(reader),
      'set_adaptive' => SetAdaptiveEvent(enabled: reader.flag('enabled')),
      'failure' => FailureEvent(
        EngineTarget._read(reader),
        reader.choice('kind', EngineFailureKind.values),
      ),
      'effect_result' => EffectResultEvent(
        EngineTarget._read(reader),
        reader.choice('outcome', EngineEffectOutcome.values),
      ),
      'closed' => ClosedEvent(EngineTarget._read(reader)),
      'tick' => const TickEvent(),
      'shutdown' => const ShutdownEvent(),
      _ => throw const EngineFormatException(EngineStatus.format, 'event.type'),
    };
    reader.finish();
    return event;
  }

  bool get isControl => false;

  bool get isDroppable => false;

  bool get isValid {
    try {
      EngineEvent.fromJson(toJson());
      return true;
    } on EngineFormatException {
      return false;
    }
  }

  Object? get coalesceKey => null;

  Map<String, Object?> toJson();
}

final class ReplaceLayoutEvent extends EngineEvent {
  const ReplaceLayoutEvent({
    required this.pageRevision,
    this.settings = const EngineLayoutSettings(),
    this.focus,
    this.slots = const [],
  });

  factory ReplaceLayoutEvent._read(_Reader reader) => ReplaceLayoutEvent(
    pageRevision: reader.id('page_revision'),
    settings: EngineLayoutSettings._read(reader.object('settings')),
    focus: reader.optionalId('focus'),
    slots: [
      for (final slot in reader.objects('slots', EngineLimits.maxSlots))
        EngineSlot._read(slot),
    ],
  );

  final EngineId pageRevision;
  final EngineLayoutSettings settings;
  final EngineId? focus;
  final List<EngineSlot> slots;

  @override
  Object? get coalesceKey => ReplaceLayoutEvent;

  @override
  Map<String, Object?> toJson() => {
    'type': 'replace_layout',
    'page_revision': pageRevision.decimal,
    'settings': settings.toJson(),
    'focus': focus?.decimal,
    'slots': [for (final slot in slots) slot.toJson()],
  };
}

final class LifecycleEvent extends EngineEvent {
  const LifecycleEvent({required this.active});

  final bool active;

  @override
  bool get isControl => true;

  @override
  Object? get coalesceKey => LifecycleEvent;

  @override
  Map<String, Object?> toJson() => {'type': 'lifecycle', 'active': active};
}

final class ResizeEvent extends EngineEvent {
  const ResizeEvent({
    required this.slot,
    required this.width,
    required this.height,
  });

  final int slot;
  final int width;
  final int height;

  @override
  Object? get coalesceKey => (ResizeEvent, slot);

  @override
  Map<String, Object?> toJson() => {
    'type': 'resize',
    'slot': slot,
    'width': width,
    'height': height,
  };
}

final class OpenedEvent extends EngineEvent {
  const OpenedEvent(this.target);

  final EngineTarget target;

  @override
  Map<String, Object?> toJson() => {'type': 'opened', ...target._fields()};
}

final class FirstFrameEvent extends EngineEvent {
  const FirstFrameEvent(
    this.target, {
    required this.width,
    required this.height,
    required this.rectWidth,
    required this.rectHeight,
  });

  factory FirstFrameEvent._read(_Reader reader) => FirstFrameEvent(
    EngineTarget._read(reader),
    width: reader.integer('width', 0, EngineLimits.maxDimension),
    height: reader.integer('height', 0, EngineLimits.maxDimension),
    rectWidth: reader.integer('rect_width', 0, EngineLimits.maxDimension),
    rectHeight: reader.integer('rect_height', 0, EngineLimits.maxDimension),
  );

  final EngineTarget target;
  final int width;
  final int height;
  final int rectWidth;
  final int rectHeight;

  @override
  Map<String, Object?> toJson() => {
    'type': 'first_frame',
    ...target._fields(),
    'width': width,
    'height': height,
    'rect_width': rectWidth,
    'rect_height': rectHeight,
  };
}

final class SampleEvent extends EngineEvent {
  const SampleEvent(
    this.target, {
    this.positionMs,
    this.playing = false,
    this.buffering = false,
    this.videoPtsMs,
    this.inputBytesPerSecond,
    this.endOfStream = false,
    this.bufferedMs,
  });

  factory SampleEvent._read(_Reader reader) => SampleEvent(
    EngineTarget._read(reader),
    positionMs: reader.optionalInteger('position_ms', -_safe),
    playing: reader.flag('playing'),
    buffering: reader.flag('buffering'),
    videoPtsMs: reader.optionalInteger('video_pts_ms', -_safe),
    inputBytesPerSecond: reader.optionalInteger('input_bytes_per_second', 0),
    endOfStream: reader.flag('end_of_stream'),
    bufferedMs: reader.optionalInteger('buffered_ms', 0),
  );

  final EngineTarget target;
  final int? positionMs;
  final bool playing;
  final bool buffering;
  final int? videoPtsMs;
  final int? inputBytesPerSecond;
  final bool endOfStream;
  final int? bufferedMs;

  @override
  bool get isControl => endOfStream;

  @override
  bool get isDroppable => !endOfStream;

  @override
  Object? get coalesceKey => endOfStream
      ? (SampleEvent, target.session, target.generation, target.op)
      : (SampleEvent, target.session, target.generation);

  @override
  Map<String, Object?> toJson() => {
    'type': 'sample',
    ...target._fields(),
    'position_ms': positionMs,
    'playing': playing,
    'buffering': buffering,
    'video_pts_ms': videoPtsMs,
    'input_bytes_per_second': inputBytesPerSecond,
    'end_of_stream': endOfStream,
    'buffered_ms': bufferedMs,
  };
}

final class MetricsEvent extends EngineEvent {
  const MetricsEvent({
    this.session,
    this.generation,
    this.droppedFrames,
    this.totalFrames,
    this.intentionalDrops = false,
    this.renderQueueP95Us,
    this.frameIntervalUs,
    this.networkIssue = false,
  });

  factory MetricsEvent._read(_Reader reader) {
    final session = reader.optionalId('session_id', nonZero: true);
    final generation = reader.optionalId('generation');
    if ((session == null) != (generation == null)) {
      throw const EngineFormatException(
        EngineStatus.format,
        'event.session_id',
      );
    }
    return MetricsEvent(
      session: session,
      generation: generation,
      droppedFrames: reader.optionalInteger(
        'dropped_frames',
        0,
        EngineLimits.maxCount,
      ),
      totalFrames: reader.optionalInteger(
        'total_frames',
        0,
        EngineLimits.maxCount,
      ),
      intentionalDrops: reader.flag('intentional_drops'),
      renderQueueP95Us: reader.optionalInteger('render_queue_p95_us', 0),
      frameIntervalUs: reader.optionalInteger('frame_interval_us', 0),
      networkIssue: reader.flag('network_issue'),
    );
  }

  final EngineId? session;
  final EngineId? generation;
  final int? droppedFrames;
  final int? totalFrames;
  final bool intentionalDrops;
  final int? renderQueueP95Us;
  final int? frameIntervalUs;
  final bool networkIssue;

  @override
  bool get isDroppable => true;

  @override
  Object? get coalesceKey => session == null ? (MetricsEvent, null) : null;

  @override
  Map<String, Object?> toJson() => {
    'type': 'metrics',
    'session_id': session?.decimal,
    'generation': generation?.decimal,
    'dropped_frames': droppedFrames,
    'total_frames': totalFrames,
    'intentional_drops': intentionalDrops,
    'render_queue_p95_us': renderQueueP95Us,
    'frame_interval_us': frameIntervalUs,
    'network_issue': networkIssue,
  };
}

final class SetAdaptiveEvent extends EngineEvent {
  const SetAdaptiveEvent({required this.enabled});

  final bool enabled;

  @override
  bool get isControl => true;

  @override
  Object? get coalesceKey => SetAdaptiveEvent;

  @override
  Map<String, Object?> toJson() => {'type': 'set_adaptive', 'enabled': enabled};
}

final class FailureEvent extends EngineEvent {
  const FailureEvent(this.target, this.kind);

  final EngineTarget target;
  final EngineFailureKind kind;

  @override
  bool get isControl => true;

  @override
  Map<String, Object?> toJson() => {
    'type': 'failure',
    ...target._fields(),
    'kind': kind.wire,
  };
}

final class EffectResultEvent extends EngineEvent {
  const EffectResultEvent(this.target, this.outcome);

  final EngineTarget target;
  final EngineEffectOutcome outcome;

  @override
  bool get isControl => true;

  @override
  Map<String, Object?> toJson() => {
    'type': 'effect_result',
    ...target._fields(),
    'outcome': outcome.wire,
  };
}

final class ClosedEvent extends EngineEvent {
  const ClosedEvent(this.target);

  final EngineTarget target;

  @override
  bool get isControl => true;

  @override
  Map<String, Object?> toJson() => {'type': 'closed', ...target._fields()};
}

final class TickEvent extends EngineEvent {
  const TickEvent();

  @override
  bool get isDroppable => true;

  @override
  Object? get coalesceKey => TickEvent;

  @override
  Map<String, Object?> toJson() => {'type': 'tick'};
}

final class ShutdownEvent extends EngineEvent {
  const ShutdownEvent();

  @override
  bool get isControl => true;

  @override
  Object? get coalesceKey => ShutdownEvent;

  @override
  Map<String, Object?> toJson() => {'type': 'shutdown'};
}

final class EngineBatch {
  const EngineBatch({
    required this.epoch,
    required this.seq,
    required this.nowMs,
    required this.events,
  });

  factory EngineBatch.fromJson(Map<String, Object?> json) {
    final reader = _Reader(json, 'batch');
    reader.version();
    final batch = EngineBatch(
      epoch: reader.id('epoch'),
      seq: reader.id('seq'),
      nowMs: reader.integer('now_ms', 0),
      events: [
        for (final event in reader.objects(
          'events',
          EngineLimits.maxEventsPerBatch,
          minLength: 1,
        ))
          EngineEvent.fromJson(event.json),
      ],
    );
    reader.finish();
    return batch;
  }

  static EngineBatch decode(Uint8List bytes) =>
      EngineBatch.fromJson(_decodeObject(bytes));

  final EngineId epoch;
  final EngineId seq;
  final int nowMs;
  final List<EngineEvent> events;

  Map<String, Object?> toJson() => {
    'version': engineEnvelopeVersion,
    'epoch': epoch.decimal,
    'seq': seq.decimal,
    'now_ms': nowMs,
    'events': [for (final event in events) event.toJson()],
  };

  Uint8List encode() => _encodeValidated(toJson(), EngineBatch.fromJson);
}

final class EngineOpenOptions {
  const EngineOpenOptions({
    required this.bufferBytes,
    required this.liveTuning,
  });

  final int bufferBytes;
  final bool liveTuning;

  Map<String, Object?> toJson() => {
    'buffer_bytes': bufferBytes,
    'live_tuning': liveTuning,
  };
}

final class EngineTextureSize {
  const EngineTextureSize(this.width, this.height);

  final int width;
  final int height;

  Map<String, Object?> toJson() => {'width': width, 'height': height};
}

final class EngineSessionView {
  const EngineSessionView({
    required this.session,
    required this.source,
    required this.generation,
    required this.status,
    required this.ready,
    required this.frameSignal,
    required this.stream,
    this.failure,
    this.failures = 0,
    this.reconnects = 0,
    this.retryAtMs,
  });

  factory EngineSessionView._read(_Reader reader) {
    final view = EngineSessionView(
      session: reader.id('session_id', nonZero: true),
      source: reader.id('source'),
      generation: reader.id('generation'),
      status: reader.choice('status', EngineSessionStatus.values),
      ready: reader.flag('ready'),
      frameSignal: reader.flag('frame_signal'),
      stream: reader.choice('stream', EngineStreamKind.values),
      failure: reader.optionalChoice('failure', EngineFailureCause.values),
      failures: reader.integer('failures', 0, EngineLimits.maxCount),
      reconnects: reader.integer('reconnects', 0, EngineLimits.maxCount),
      retryAtMs: reader.optionalInteger('retry_at_ms', 0),
    );
    reader.finish();
    return view;
  }

  final EngineId session;
  final EngineId source;
  final EngineId generation;
  final EngineSessionStatus status;
  final bool ready;
  final bool frameSignal;
  final EngineStreamKind stream;
  final EngineFailureCause? failure;
  final int failures;
  final int reconnects;
  final int? retryAtMs;

  Map<String, Object?> toJson() => {
    'session_id': session.decimal,
    'source': source.decimal,
    'generation': generation.decimal,
    'status': status.wire,
    'ready': ready,
    'frame_signal': frameSignal,
    'stream': stream.wire,
    'failure': failure?.wire,
    'failures': failures,
    'reconnects': reconnects,
    'retry_at_ms': retryAtMs,
  };
}

sealed class EngineEffect {
  const EngineEffect();

  factory EngineEffect.fromJson(Map<String, Object?> json) {
    final reader = _Reader(json, 'effect');
    final type = reader.text('type');
    final EngineEffect effect = switch (type) {
      'open' => OpenEffect._read(reader),
      'close' => CloseEffect(EngineTarget._read(reader)),
      'set_decode_budget' => SetDecodeBudgetEffect(
        EngineTarget._read(reader),
        reader.choice('skip_frame', EngineSkipFrame.values),
      ),
      'set_texture_size' => SetTextureSizeEffect._read(reader),
      'probe_health' => ProbeHealthEffect(EngineTarget._read(reader)),
      'publish_state' => PublishStateEffect._read(reader),
      _ => throw const EngineFormatException(
        EngineStatus.format,
        'effect.type',
      ),
    };
    reader.finish();
    return effect;
  }

  Map<String, Object?> toJson();
}

final class OpenEffect extends EngineEffect {
  const OpenEffect(
    this.target, {
    required this.source,
    required this.revision,
    required this.stream,
    required this.options,
    required this.deadlineMs,
  });

  factory OpenEffect._read(_Reader reader) {
    final target = EngineTarget._read(reader);
    final source = reader.id('source');
    final revision = reader.id('revision');
    final stream = reader.choice('stream', EngineStreamKind.values);
    final options = reader.object('options');
    final parsed = EngineOpenOptions(
      bufferBytes: options.integer('buffer_bytes', 0),
      liveTuning: options.flag('live_tuning'),
    );
    options.finish();
    return OpenEffect(
      target,
      source: source,
      revision: revision,
      stream: stream,
      options: parsed,
      deadlineMs: reader.optionalInteger('deadline_ms', 0),
    );
  }

  final EngineTarget target;
  final EngineId source;
  final EngineId revision;
  final EngineStreamKind stream;
  final EngineOpenOptions options;
  final int? deadlineMs;

  @override
  Map<String, Object?> toJson() => {
    'type': 'open',
    ...target._fields(),
    'source': source.decimal,
    'revision': revision.decimal,
    'stream': stream.wire,
    'options': options.toJson(),
    'deadline_ms': deadlineMs,
  };
}

final class CloseEffect extends EngineEffect {
  const CloseEffect(this.target);

  final EngineTarget target;

  @override
  Map<String, Object?> toJson() => {'type': 'close', ...target._fields()};
}

final class SetDecodeBudgetEffect extends EngineEffect {
  const SetDecodeBudgetEffect(this.target, this.skipFrame);

  final EngineTarget target;
  final EngineSkipFrame skipFrame;

  @override
  Map<String, Object?> toJson() => {
    'type': 'set_decode_budget',
    ...target._fields(),
    'skip_frame': skipFrame.wire,
  };
}

final class SetTextureSizeEffect extends EngineEffect {
  const SetTextureSizeEffect(this.target, this.size);

  factory SetTextureSizeEffect._read(_Reader reader) {
    final target = EngineTarget._read(reader);
    final size = reader.optionalObject('size');
    if (size == null) return SetTextureSizeEffect(target, null);
    final parsed = EngineTextureSize(
      size.integer('width', 1, EngineLimits.maxDimension),
      size.integer('height', 1, EngineLimits.maxDimension),
    );
    size.finish();
    return SetTextureSizeEffect(target, parsed);
  }

  final EngineTarget target;
  final EngineTextureSize? size;

  @override
  Map<String, Object?> toJson() => {
    'type': 'set_texture_size',
    ...target._fields(),
    'size': size?.toJson(),
  };
}

final class ProbeHealthEffect extends EngineEffect {
  const ProbeHealthEffect(this.target);

  final EngineTarget target;

  @override
  Map<String, Object?> toJson() => {
    'type': 'probe_health',
    ...target._fields(),
  };
}

final class PublishStateEffect extends EngineEffect {
  const PublishStateEffect({
    required this.pendingOpens,
    required this.sessions,
    this.recovery = false,
    this.adaptive = EngineAdaptiveState.disabled,
  });

  factory PublishStateEffect._read(_Reader reader) {
    final pendingOpens = reader.integer(
      'pending_opens',
      0,
      EngineLimits.maxCount,
    );
    final recovery = reader.flag('recovery');
    final adaptiveReader = reader.optionalObjectIfPresent('adaptive');
    final adaptive = adaptiveReader == null
        ? EngineAdaptiveState.disabled
        : EngineAdaptiveState._read(adaptiveReader);
    final sessions = [
      for (final view in reader.objects('sessions', EngineLimits.maxSessions))
        EngineSessionView._read(view),
    ];
    return PublishStateEffect(
      pendingOpens: pendingOpens,
      recovery: recovery,
      adaptive: adaptive,
      sessions: sessions,
    );
  }

  final int pendingOpens;
  final List<EngineSessionView> sessions;
  final bool recovery;
  final EngineAdaptiveState adaptive;

  @override
  Map<String, Object?> toJson() => {
    'type': 'publish_state',
    'pending_opens': pendingOpens,
    'recovery': recovery,
    if (!adaptive.isDefault) 'adaptive': adaptive.toJson(),
    'sessions': [for (final view in sessions) view.toJson()],
  };
}

final class EngineStepOutput {
  const EngineStepOutput({
    required this.seq,
    this.effects = const [],
    this.nextDueMs,
  });

  factory EngineStepOutput.fromJson(Map<String, Object?> json) {
    final reader = _Reader(json, 'output');
    reader.version();
    final output = EngineStepOutput(
      seq: reader.id('seq'),
      effects: [
        for (final effect in reader.objects('effects', EngineLimits.maxEffects))
          EngineEffect.fromJson(effect.json),
      ],
      nextDueMs: reader.optionalInteger('next_due_ms', 0),
    );
    reader.finish();
    return output;
  }

  static EngineStepOutput decode(Uint8List bytes) =>
      EngineStepOutput.fromJson(_decodeObject(bytes));

  final EngineId seq;
  final List<EngineEffect> effects;
  final int? nextDueMs;

  Map<String, Object?> toJson() => {
    'version': engineEnvelopeVersion,
    'seq': seq.decimal,
    'effects': [for (final effect in effects) effect.toJson()],
    'next_due_ms': nextDueMs,
  };

  Uint8List encode() => _encodeValidated(toJson(), EngineStepOutput.fromJson);
}

const int _safe = EngineLimits.maxSafeInteger;

Uint8List _encodeValidated(
  Map<String, Object?> json,
  Object Function(Map<String, Object?> json) validate,
) {
  validate(json);
  final bytes = utf8.encode(jsonEncode(json));
  if (bytes.length > EngineLimits.maxBatchBytes) {
    throw const EngineFormatException(EngineStatus.limit, 'bytes');
  }
  return bytes;
}

Map<String, Object?> _decodeObject(Uint8List bytes) {
  if (bytes.length > EngineLimits.maxBatchBytes) {
    throw const EngineFormatException(EngineStatus.limit, 'bytes');
  }
  final Object? decoded;
  final String text;
  try {
    text = utf8.decode(bytes);
    decoded = jsonDecode(text);
  } on FormatException {
    throw const EngineFormatException(EngineStatus.format, 'json');
  }
  if (decoded is! Map<String, Object?>) {
    throw const EngineFormatException(EngineStatus.format, 'root');
  }
  _rejectDuplicateKeys(text);
  return decoded;
}

void _rejectDuplicateKeys(String text) {
  const quote = 0x22, backslash = 0x5C, comma = 0x2C, colon = 0x3A;
  const openObject = 0x7B,
      closeObject = 0x7D,
      openList = 0x5B,
      closeList = 0x5D;
  final scopes = <Set<String>?>[];
  var expectKey = false;
  var index = 0;
  while (index < text.length) {
    final unit = text.codeUnitAt(index);
    if (unit == quote) {
      final start = index++;
      var escaped = false;
      while (text.codeUnitAt(index) != quote) {
        if (text.codeUnitAt(index) == backslash) {
          escaped = true;
          index++;
        }
        index++;
      }
      index++;
      if (expectKey) {
        final raw = text.substring(start, index);
        final key = escaped
            ? jsonDecode(raw) as String
            : raw.substring(1, raw.length - 1);
        if (!scopes.last!.add(key)) {
          throw const EngineFormatException(EngineStatus.format, 'duplicate');
        }
        expectKey = false;
      }
      continue;
    }
    switch (unit) {
      case openObject:
        scopes.add(<String>{});
        expectKey = true;
      case openList:
        scopes.add(null);
        expectKey = false;
      case closeObject || closeList:
        scopes.removeLast();
        expectKey = false;
      case comma:
        expectKey = scopes.isNotEmpty && scopes.last != null;
      case colon:
        expectKey = false;
    }
    index++;
  }
}

final class _Reader {
  _Reader(this.json, this._path);

  final Map<String, Object?> json;
  final String _path;
  final Set<String> _seen = {};

  EngineFormatException _error(String key, [EngineStatus? status]) =>
      EngineFormatException(status ?? EngineStatus.format, '$_path.$key');

  Object? _take(String key) {
    if (!json.containsKey(key)) throw _error(key);
    _seen.add(key);
    return json[key];
  }

  void version() {
    final value = _take('version');
    if (value is! int) throw _error('version');
    if (value != engineEnvelopeVersion) {
      throw _error('version', EngineStatus.version);
    }
  }

  void finish() {
    if (json.length != _seen.length) throw _error('unknown_field');
  }

  String text(String key) {
    final value = _take(key);
    if (value is! String) throw _error(key);
    return value;
  }

  EngineId id(String key, {bool nonZero = false}) {
    final value = _take(key);
    final id = value is String ? EngineId.tryParse(value) : null;
    if (id == null || (nonZero && id.isZero)) throw _error(key);
    return id;
  }

  EngineId? optionalId(String key, {bool nonZero = false}) {
    final value = _take(key);
    if (value == null) return null;
    final parsed = value is String ? EngineId.tryParse(value) : null;
    if (parsed == null || (nonZero && parsed.isZero)) throw _error(key);
    return parsed;
  }

  int integer(String key, int min, [int max = _safe]) {
    final value = _take(key);
    if (value is! int) throw _error(key);
    if (value < min || value > max) throw _error(key, EngineStatus.limit);
    return value;
  }

  int? optionalInteger(String key, int min, [int max = _safe]) {
    if (_take(key) == null) return null;
    return integer(key, min, max);
  }

  bool flag(String key) {
    final value = _take(key);
    if (value is! bool) throw _error(key);
    return value;
  }

  bool? optionalFlagIfPresent(String key) {
    if (!json.containsKey(key)) return null;
    _seen.add(key);
    final value = json[key];
    if (value is! bool) throw _error(key);
    return value;
  }

  T choice<T extends _WireEnum>(String key, List<T> values) {
    final value = _take(key);
    for (final candidate in values) {
      if (candidate.wire == value) return candidate;
    }
    throw _error(key);
  }

  T? optionalChoice<T extends _WireEnum>(String key, List<T> values) {
    if (_take(key) == null) return null;
    return choice(key, values);
  }

  _Reader object(String key) {
    final value = _take(key);
    if (value is! Map<String, Object?>) throw _error(key);
    return _Reader(value, '$_path.$key');
  }

  _Reader? optionalObject(String key) {
    if (_take(key) == null) return null;
    return object(key);
  }

  _Reader? optionalObjectIfPresent(String key) {
    if (!json.containsKey(key)) return null;
    _seen.add(key);
    final value = json[key];
    if (value is! Map<String, Object?>) throw _error(key);
    return _Reader(value, '$_path.$key');
  }

  List<_Reader> objects(String key, int maxLength, {int minLength = 0}) {
    final value = _take(key);
    if (value is! List<Object?>) throw _error(key);
    if (value.length > maxLength) throw _error(key, EngineStatus.limit);
    if (value.length < minLength) throw _error(key);
    return [
      for (final item in value)
        if (item is Map<String, Object?>)
          _Reader(item, '$_path.$key')
        else
          throw _error(key),
    ];
  }
}
