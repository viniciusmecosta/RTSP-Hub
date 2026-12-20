use std::fmt;

use rtsp_core::{
    AdaptiveReason, AdaptiveSample, AdaptiveState, AdaptiveStep, AdmissionProfile, Batch,
    DefaultStreamMode, ENGINE_VERSION, Effect, EffectError, EffectOutcome, EngineConfig,
    EngineState, FailureCause, FailureKind, FrameInfo, Generation, HealthSignals, Input, Layout,
    LayoutSettings, MAX_EVENTS, MAX_SLOTS, MetricsSample, Millis, OpId, ResourceMode, Sample,
    SessionId, SessionStatus, SessionView, SkipFrame, SlotSpec, SourceId, StepOutput, StreamKind,
    Target,
};
use serde::ser::{Serialize, Serializer};

use crate::json::{Json, MAX_SAFE_INTEGER, Reader, Wire, WireError};

pub(crate) const ENVELOPE_VERSION: u32 = 1;
pub(crate) const MAX_BYTES: usize = 256 * 1024;
pub(crate) const MAX_EFFECTS: usize = 1024;
pub(crate) const MAX_SESSIONS: usize = 256;
pub(crate) const MAX_DIMENSION: i64 = 65_535;
const MAX_SAFE: u64 = MAX_SAFE_INTEGER as u64;

pub(crate) const PROFILES: [(&str, AdmissionProfile); 3] = [
    ("television", AdmissionProfile::Television),
    ("light", AdmissionProfile::Light),
    ("standard", AdmissionProfile::Standard),
];

pub(crate) const RESOURCE_MODES: [(&str, ResourceMode); 3] = [
    ("quality", ResourceMode::Quality),
    ("light", ResourceMode::Light),
    ("other", ResourceMode::Other),
];

pub(crate) const STREAM_MODES: [(&str, DefaultStreamMode); 3] = [
    ("auto", DefaultStreamMode::Auto),
    ("main", DefaultStreamMode::Main),
    ("sub", DefaultStreamMode::Sub),
];

pub(crate) const STREAMS: [(&str, StreamKind); 2] =
    [("main", StreamKind::Main), ("sub", StreamKind::Sub)];

pub(crate) const FAILURE_KINDS: [(&str, FailureKind); 10] = [
    ("timeout", FailureKind::Timeout),
    ("authentication", FailureKind::Authentication),
    ("connection_refused", FailureKind::ConnectionRefused),
    ("unreachable", FailureKind::Unreachable),
    ("not_found", FailureKind::NotFound),
    ("invalid_address", FailureKind::InvalidAddress),
    ("unsupported_codec", FailureKind::UnsupportedCodec),
    ("codec_failure", FailureKind::CodecFailure),
    ("malformed_stream", FailureKind::MalformedStream),
    ("unknown", FailureKind::Unknown),
];

pub(crate) const OUTCOMES: [(&str, EffectOutcome); 4] = [
    ("applied", EffectOutcome::Applied),
    (
        "missing_secret",
        EffectOutcome::Failed(EffectError::MissingSecret),
    ),
    (
        "missing_config",
        EffectOutcome::Failed(EffectError::MissingConfig),
    ),
    ("rejected", EffectOutcome::Failed(EffectError::Rejected)),
];

pub(crate) const SKIP_FRAMES: [(&str, SkipFrame); 3] = [
    ("nonref", SkipFrame::NonRef),
    ("nonkey", SkipFrame::NonKey),
    ("default", SkipFrame::Default),
];

pub(crate) const ADAPTIVE_STEPS: [(&str, AdaptiveStep); 5] = [
    ("none", AdaptiveStep::None),
    ("defer_and_space", AdaptiveStep::DeferAndSpace),
    ("reduce_hidden", AdaptiveStep::ReduceHidden),
    ("prefer_sub_stream", AdaptiveStep::PreferSubStream),
    ("suggest_smaller_page", AdaptiveStep::SuggestSmallerPage),
];

pub(crate) const ADAPTIVE_REASONS: [(&str, AdaptiveReason); 4] = [
    ("none", AdaptiveReason::None),
    ("frame_drops", AdaptiveReason::FrameDrops),
    ("render_queue", AdaptiveReason::RenderQueue),
    (
        "frame_drops_and_render_queue",
        AdaptiveReason::FrameDropsAndRenderQueue,
    ),
];

pub(crate) const STATUSES: [(&str, SessionStatus); 6] = [
    ("idle", SessionStatus::Idle),
    ("paused", SessionStatus::Paused),
    ("connecting", SessionStatus::Connecting),
    ("reconnecting", SessionStatus::Reconnecting),
    ("playing", SessionStatus::Playing),
    ("error", SessionStatus::Error),
];

pub(crate) const CAUSES: [(&str, FailureCause); 19] = [
    ("timeout", FailureCause::Reported(FailureKind::Timeout)),
    (
        "authentication",
        FailureCause::Reported(FailureKind::Authentication),
    ),
    (
        "connection_refused",
        FailureCause::Reported(FailureKind::ConnectionRefused),
    ),
    (
        "unreachable",
        FailureCause::Reported(FailureKind::Unreachable),
    ),
    ("not_found", FailureCause::Reported(FailureKind::NotFound)),
    (
        "invalid_address",
        FailureCause::Reported(FailureKind::InvalidAddress),
    ),
    (
        "unsupported_codec",
        FailureCause::Reported(FailureKind::UnsupportedCodec),
    ),
    (
        "codec_failure",
        FailureCause::Reported(FailureKind::CodecFailure),
    ),
    (
        "malformed_stream",
        FailureCause::Reported(FailureKind::MalformedStream),
    ),
    ("unknown", FailureCause::Reported(FailureKind::Unknown)),
    ("open_timeout", FailureCause::OpenTimeout),
    ("first_frame_timeout", FailureCause::FirstFrameTimeout),
    ("stalled", FailureCause::Stalled),
    ("latency_resync", FailureCause::LatencyResync),
    ("missing_secret", FailureCause::MissingSecret),
    ("missing_config", FailureCause::MissingConfig),
    ("effect_rejected", FailureCause::EffectRejected),
    ("generation_exhausted", FailureCause::GenerationExhausted),
    ("close_timeout", FailureCause::CloseTimeout),
];

fn wire_of<T: Copy + PartialEq>(table: &[(&'static str, T)], value: T) -> Wire<&'static str> {
    table
        .iter()
        .find(|(_, item)| *item == value)
        .map(|(wire, _)| *wire)
        .ok_or(WireError::Limit)
}

fn parse_root(bytes: &[u8]) -> Wire<Json> {
    if bytes.len() > MAX_BYTES {
        return Err(WireError::Limit);
    }
    Json::parse(bytes)
}

fn millis(value: i64) -> Millis {
    Millis::new(value.unsigned_abs())
}

fn ms(reader: &mut Reader<'_>, key: &str, min: i64) -> Wire<Millis> {
    reader.integer(key, min, MAX_SAFE_INTEGER).map(millis)
}

fn dimension(reader: &mut Reader<'_>, key: &str) -> Wire<u32> {
    reader
        .integer(key, 0, MAX_DIMENSION)
        .map(|value| value.unsigned_abs() as u32)
}

pub(crate) fn decode_config(bytes: &[u8]) -> Wire<EngineConfig> {
    let json = parse_root(bytes)?;
    let mut reader = Reader::root(&json)?;
    reader.version(ENVELOPE_VERSION)?;
    let config = EngineConfig {
        epoch: reader.id("epoch")?,
        first_frame_timeout: ms(&mut reader, "first_frame_timeout_ms", 1)?,
        open_timeout: ms(&mut reader, "open_timeout_ms", 1)?,
        close_timeout: ms(&mut reader, "close_timeout_ms", 1)?,
        retry_enabled: reader.flag("retry_enabled")?,
        live_tuning: reader.flag("live_tuning")?,
        sized_textures: reader.flag("sized_textures")?,
        open_cap: reader.flag("open_cap")?,
        adaptive: reader
            .optional_flag_if_present("adaptive")?
            .unwrap_or(false),
        jitter_seed: reader.id("jitter_seed")?,
    };
    reader.finish()?;
    Ok(config)
}

pub(crate) fn decode_batch(bytes: &[u8]) -> Wire<Batch> {
    let json = parse_root(bytes)?;
    let mut reader = Reader::root(&json)?;
    reader.version(ENVELOPE_VERSION)?;
    let epoch = reader.id("epoch")?;
    let sequence = reader.id("seq")?;
    let now = ms(&mut reader, "now_ms", 0)?;
    let events = reader
        .objects("events", MAX_EVENTS, 1)?
        .into_iter()
        .map(decode_event)
        .collect::<Wire<Vec<_>>>()?;
    reader.finish()?;
    Ok(Batch {
        version: ENGINE_VERSION,
        epoch,
        sequence,
        now,
        events,
    })
}

fn decode_target(reader: &mut Reader<'_>) -> Wire<Target> {
    let session =
        SessionId::new(reader.non_zero_id("session_id")?).map_err(|_| WireError::Format)?;
    Ok(Target {
        session,
        generation: Generation::new(reader.id("generation")?),
        op: OpId::new(reader.id("op_id")?),
    })
}

fn decode_event(mut reader: Reader<'_>) -> Wire<Input> {
    let event = match reader.text("type")? {
        "replace_layout" => Input::ReplaceLayout(decode_layout(&mut reader)?),
        "lifecycle" => Input::Lifecycle {
            active: reader.flag("active")?,
        },
        "resize" => Input::Resize {
            slot: reader
                .integer("slot", 0, MAX_SLOTS as i64 - 1)?
                .unsigned_abs() as u16,
            width: dimension(&mut reader, "width")?,
            height: dimension(&mut reader, "height")?,
        },
        "opened" => Input::Opened(decode_target(&mut reader)?),
        "first_frame" => {
            let target = decode_target(&mut reader)?;
            Input::FirstFrame(
                target,
                FrameInfo {
                    width: dimension(&mut reader, "width")?,
                    height: dimension(&mut reader, "height")?,
                    rect_width: dimension(&mut reader, "rect_width")?,
                    rect_height: dimension(&mut reader, "rect_height")?,
                },
            )
        }
        "sample" => decode_sample(&mut reader)?,
        "metrics" => decode_metrics(&mut reader)?,
        "set_adaptive" => Input::SetAdaptive {
            enabled: reader.flag("enabled")?,
        },
        "failure" => {
            let target = decode_target(&mut reader)?;
            Input::Failure(target, reader.choice("kind", &FAILURE_KINDS)?)
        }
        "effect_result" => {
            let target = decode_target(&mut reader)?;
            Input::EffectResult(target, reader.choice("outcome", &OUTCOMES)?)
        }
        "closed" => Input::Closed(decode_target(&mut reader)?),
        "tick" => Input::Tick,
        "shutdown" => Input::Shutdown,
        _ => return Err(WireError::Format),
    };
    reader.finish()?;
    Ok(event)
}

fn decode_layout(reader: &mut Reader<'_>) -> Wire<Layout> {
    let page_revision = reader.id("page_revision")?;
    let mut settings = reader.object("settings")?;
    let parsed = LayoutSettings {
        profile: settings.choice("profile", &PROFILES)?,
        resource_mode: settings.choice("resource_mode", &RESOURCE_MODES)?,
        default_stream_mode: settings.choice("default_stream_mode", &STREAM_MODES)?,
        simple_mode: settings.flag("simple_mode")?,
        desktop: settings.flag("desktop")?,
        manual_stream: settings.optional_choice("manual_stream", &STREAMS)?,
        buffer: ms(&mut settings, "buffer_ms", 0)?,
    };
    settings.finish()?;
    let focus = reader.optional_id("focus")?.map(SourceId::new);
    let slots = reader
        .objects("slots", MAX_SLOTS, 0)?
        .into_iter()
        .map(decode_slot)
        .collect::<Wire<Vec<_>>>()?;
    Ok(Layout {
        page_revision,
        settings: parsed,
        focus,
        slots,
    })
}

fn decode_slot(mut reader: Reader<'_>) -> Wire<SlotSpec> {
    let slot = SlotSpec {
        source: SourceId::new(reader.id("source")?),
        visible: reader.flag("visible")?,
        has_sub_stream: reader.flag("has_sub_stream")?,
        revision: reader.id("revision")?,
    };
    reader.finish()?;
    Ok(slot)
}

fn decode_sample(reader: &mut Reader<'_>) -> Wire<Input> {
    let target = decode_target(reader)?;
    let position_ms =
        reader.optional_integer("position_ms", -MAX_SAFE_INTEGER, MAX_SAFE_INTEGER)?;
    let playing = reader.flag("playing")?;
    let buffering = reader.flag("buffering")?;
    let video_pts = reader.optional_integer("video_pts_ms", -MAX_SAFE_INTEGER, MAX_SAFE_INTEGER)?;
    let input_rate = reader.optional_integer("input_bytes_per_second", 0, MAX_SAFE_INTEGER)?;
    let end_of_stream = reader.flag("end_of_stream")?;
    let buffered_ms = reader.optional_integer("buffered_ms", 0, MAX_SAFE_INTEGER)?;
    Ok(Input::Sample(
        target,
        Sample {
            position_ms,
            signals: HealthSignals {
                playing,
                buffering,
                video_pts: video_pts.map(exact),
                input_bytes_per_second: input_rate.map(exact),
                end_of_stream,
            },
            buffered_seconds: buffered_ms.map(|value| exact(value) / 1000.0),
        },
    ))
}

fn decode_metrics(reader: &mut Reader<'_>) -> Wire<Input> {
    let session_id = reader.optional_non_zero_id("session_id")?;
    let generation = reader.optional_id("generation")?;
    let session = match (session_id, generation) {
        (Some(id), Some(gen_id)) => {
            let session = SessionId::new(id).map_err(|_| WireError::Format)?;
            Some((session, Generation::new(gen_id)))
        }
        (None, None) => None,
        _ => return Err(WireError::Format),
    };
    let dropped_frames = reader
        .optional_integer("dropped_frames", 0, i64::from(u32::MAX))?
        .map(|value| value.unsigned_abs() as u32);
    let total_frames = reader
        .optional_integer("total_frames", 0, i64::from(u32::MAX))?
        .map(|value| value.unsigned_abs() as u32);
    let intentional_drops = reader.flag("intentional_drops")?;
    let render_queue_p95_us = reader
        .optional_integer("render_queue_p95_us", 0, MAX_SAFE_INTEGER)?
        .map(i64::unsigned_abs);
    let frame_interval_us = reader
        .optional_integer("frame_interval_us", 0, MAX_SAFE_INTEGER)?
        .map(i64::unsigned_abs);
    let network_issue = reader.flag("network_issue")?;
    Ok(Input::Metrics(MetricsSample {
        session,
        sample: AdaptiveSample {
            dropped_frames,
            total_frames,
            intentional_drops,
            render_queue_p95_us,
            frame_interval_us,
            network_issue,
        },
    }))
}

fn exact(value: i64) -> f64 {
    value as f64
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Decimal(u64);

impl Serialize for Decimal {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.collect_str(&self.0)
    }
}

impl fmt::Display for Decimal {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Display::fmt(&self.0, f)
    }
}

#[derive(serde::Serialize)]
struct TargetDto {
    session_id: Decimal,
    generation: Decimal,
    op_id: Decimal,
}

impl From<Target> for TargetDto {
    fn from(target: Target) -> Self {
        Self {
            session_id: Decimal(target.session.get()),
            generation: Decimal(target.generation.get()),
            op_id: Decimal(target.op.get()),
        }
    }
}

#[derive(serde::Serialize)]
struct OptionsDto {
    buffer_bytes: u64,
    live_tuning: bool,
}

#[derive(serde::Serialize)]
struct SizeDto {
    width: u32,
    height: u32,
}

#[derive(serde::Serialize)]
struct SessionDto {
    session_id: Decimal,
    source: Decimal,
    generation: Decimal,
    status: &'static str,
    ready: bool,
    frame_signal: bool,
    stream: &'static str,
    failure: Option<&'static str>,
    failures: u32,
    reconnects: u32,
    retry_at_ms: Option<u64>,
}

#[derive(serde::Serialize)]
struct AdaptiveDto {
    enabled: bool,
    step: &'static str,
    reason: &'static str,
    suggested_page_size: Option<u32>,
}

#[derive(serde::Serialize)]
#[serde(tag = "type", rename_all = "snake_case")]
enum EffectDto {
    Open {
        #[serde(flatten)]
        target: TargetDto,
        source: Decimal,
        revision: Decimal,
        stream: &'static str,
        options: OptionsDto,
        deadline_ms: Option<u64>,
    },
    Close {
        #[serde(flatten)]
        target: TargetDto,
    },
    SetDecodeBudget {
        #[serde(flatten)]
        target: TargetDto,
        skip_frame: &'static str,
    },
    SetTextureSize {
        #[serde(flatten)]
        target: TargetDto,
        size: Option<SizeDto>,
    },
    ProbeHealth {
        #[serde(flatten)]
        target: TargetDto,
    },
    PublishState {
        pending_opens: u32,
        recovery: bool,
        #[serde(skip_serializing_if = "Option::is_none")]
        adaptive: Option<AdaptiveDto>,
        sessions: Vec<SessionDto>,
    },
}

#[derive(serde::Serialize)]
struct OutputDto {
    version: u32,
    seq: Decimal,
    effects: Vec<EffectDto>,
    next_due_ms: Option<u64>,
}

fn time(value: Millis) -> u64 {
    value.get().min(MAX_SAFE)
}

fn safe_count(value: u64) -> Wire<u64> {
    if value <= MAX_SAFE {
        Ok(value)
    } else {
        Err(WireError::Limit)
    }
}

fn effect_dto(effect: &Effect) -> Wire<EffectDto> {
    Ok(match *effect {
        Effect::Open(command) => EffectDto::Open {
            target: command.target.into(),
            source: Decimal(command.source.get()),
            revision: Decimal(command.revision),
            stream: wire_of(&STREAMS, command.stream)?,
            options: OptionsDto {
                buffer_bytes: safe_count(command.options.buffer.get())?,
                live_tuning: command.options.live_tuning,
            },
            deadline_ms: command.deadline.map(time),
        },
        Effect::Close(target) => EffectDto::Close {
            target: target.into(),
        },
        Effect::SetDecodeBudget(target, skip) => EffectDto::SetDecodeBudget {
            target: target.into(),
            skip_frame: wire_of(&SKIP_FRAMES, skip)?,
        },
        Effect::SetTextureSize(target, size) => EffectDto::SetTextureSize {
            target: target.into(),
            size: match size {
                Some(size) => {
                    let valid = 1..=MAX_DIMENSION.unsigned_abs() as u32;
                    if !valid.contains(&size.width()) || !valid.contains(&size.height()) {
                        return Err(WireError::Limit);
                    }
                    Some(SizeDto {
                        width: size.width(),
                        height: size.height(),
                    })
                }
                None => None,
            },
        },
        Effect::ProbeHealth(target) => EffectDto::ProbeHealth {
            target: target.into(),
        },
    })
}

fn session_dto(view: &SessionView) -> Wire<SessionDto> {
    Ok(SessionDto {
        session_id: Decimal(view.session.get()),
        source: Decimal(view.source.get()),
        generation: Decimal(view.generation.get()),
        status: wire_of(&STATUSES, view.status)?,
        ready: view.ready,
        frame_signal: view.frame_signal,
        stream: wire_of(&STREAMS, view.stream)?,
        failure: view
            .failure
            .map(|cause| wire_of(&CAUSES, cause))
            .transpose()?,
        failures: view.failures,
        reconnects: view.reconnects,
        retry_at_ms: view.retry_at.map(time),
    })
}

fn adaptive_dto(adaptive: AdaptiveState) -> Wire<Option<AdaptiveDto>> {
    if adaptive.is_default() {
        return Ok(None);
    }
    if let Some(size) = adaptive.suggested_page_size
        && (size == 0 || usize::try_from(size).is_err() || size as usize > MAX_SLOTS)
    {
        return Err(WireError::Limit);
    }
    Ok(Some(AdaptiveDto {
        enabled: adaptive.enabled,
        step: wire_of(&ADAPTIVE_STEPS, adaptive.step)?,
        reason: wire_of(&ADAPTIVE_REASONS, adaptive.reason)?,
        suggested_page_size: adaptive.suggested_page_size,
    }))
}

fn state_dto(state: &EngineState) -> Wire<EffectDto> {
    if state.sessions.len() > MAX_SESSIONS {
        return Err(WireError::Limit);
    }
    Ok(EffectDto::PublishState {
        pending_opens: state.pending_opens,
        recovery: state.recovery,
        adaptive: adaptive_dto(state.adaptive)?,
        sessions: state
            .sessions
            .iter()
            .map(session_dto)
            .collect::<Wire<Vec<_>>>()?,
    })
}

pub(crate) fn encode_output(sequence: u64, output: &StepOutput) -> Wire<Vec<u8>> {
    let total = output.effects.len() + usize::from(output.state.is_some());
    if total > MAX_EFFECTS {
        return Err(WireError::Limit);
    }
    let mut effects = Vec::with_capacity(total);
    for effect in &output.effects {
        effects.push(effect_dto(effect)?);
    }
    if let Some(state) = &output.state {
        effects.push(state_dto(state)?);
    }
    let document = OutputDto {
        version: ENVELOPE_VERSION,
        seq: Decimal(sequence),
        effects,
        next_due_ms: output.next_due.map(time),
    };
    let bytes = serde_json::to_vec(&document).map_err(|_| WireError::Limit)?;
    if bytes.len() > MAX_BYTES {
        return Err(WireError::Limit);
    }
    Ok(bytes)
}
