use crate::adaptive::{AdaptiveReason, AdaptiveSample, AdaptiveState, AdaptiveStep};
use crate::clock::Millis;
use crate::ids::{Generation, SessionId};
use crate::policy::{
    AdmissionProfile, Bytes, DefaultStreamMode, FailureKind, HealthSignals, RenderSize,
    ResourceMode, SkipFrame, StreamKind,
};
use crate::session::{OpId, SessionView, SourceId};

pub const ENGINE_VERSION: u32 = 1;
pub const MAX_EVENTS: usize = 64;
pub const MAX_SLOTS: usize = 256;
pub const MAX_PUBLISHED: usize = MAX_SLOTS;
pub const DEFAULT_FIRST_FRAME_TIMEOUT: Millis = Millis::new(8_000);
pub const DEFAULT_OPEN_TIMEOUT: Millis = Millis::new(8_000);
pub const DEFAULT_CLOSE_TIMEOUT: Millis = Millis::new(10_000);
pub const MAX_STUCK: usize = 64;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct EngineConfig {
    pub epoch: u64,
    pub first_frame_timeout: Millis,
    pub open_timeout: Millis,
    pub close_timeout: Millis,
    pub retry_enabled: bool,
    pub live_tuning: bool,
    pub sized_textures: bool,
    pub open_cap: bool,
    pub adaptive: bool,
    pub jitter_seed: u64,
}

impl EngineConfig {
    pub const fn new(epoch: u64) -> Self {
        Self {
            epoch,
            first_frame_timeout: DEFAULT_FIRST_FRAME_TIMEOUT,
            open_timeout: DEFAULT_OPEN_TIMEOUT,
            close_timeout: DEFAULT_CLOSE_TIMEOUT,
            retry_enabled: true,
            live_tuning: false,
            sized_textures: false,
            open_cap: false,
            adaptive: false,
            jitter_seed: 0,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LayoutSettings {
    pub profile: AdmissionProfile,
    pub resource_mode: ResourceMode,
    pub default_stream_mode: DefaultStreamMode,
    pub simple_mode: bool,
    pub desktop: bool,
    pub manual_stream: Option<StreamKind>,
    pub buffer: Millis,
}

impl Default for LayoutSettings {
    fn default() -> Self {
        Self {
            profile: AdmissionProfile::Standard,
            resource_mode: ResourceMode::Other,
            default_stream_mode: DefaultStreamMode::Auto,
            simple_mode: false,
            desktop: true,
            manual_stream: None,
            buffer: Millis::new(400),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SlotSpec {
    pub source: SourceId,
    pub visible: bool,
    pub has_sub_stream: bool,
    pub revision: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Layout {
    pub page_revision: u64,
    pub settings: LayoutSettings,
    pub focus: Option<SourceId>,
    pub slots: Vec<SlotSpec>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Target {
    pub session: SessionId,
    pub generation: Generation,
    pub op: OpId,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FrameInfo {
    pub width: u32,
    pub height: u32,
    pub rect_width: u32,
    pub rect_height: u32,
}

impl FrameInfo {
    pub const fn is_renderable(self) -> bool {
        self.width > 0 && self.height > 0 && self.rect_width > 1 && self.rect_height > 1
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Sample {
    pub position_ms: Option<i64>,
    pub signals: HealthSignals,
    pub buffered_seconds: Option<f64>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct MetricsSample {
    pub session: Option<(SessionId, Generation)>,
    pub sample: AdaptiveSample,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum EffectError {
    MissingSecret,
    MissingConfig,
    Rejected,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum EffectOutcome {
    Applied,
    Failed(EffectError),
}

#[derive(Debug, Clone, PartialEq)]
pub enum Input {
    ReplaceLayout(Layout),
    Lifecycle { active: bool },
    Resize { slot: u16, width: u32, height: u32 },
    Opened(Target),
    FirstFrame(Target, FrameInfo),
    Sample(Target, Sample),
    Metrics(MetricsSample),
    SetAdaptive { enabled: bool },
    Failure(Target, FailureKind),
    EffectResult(Target, EffectOutcome),
    Closed(Target),
    Tick,
    Shutdown,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Batch {
    pub version: u32,
    pub epoch: u64,
    pub sequence: u64,
    pub now: Millis,
    pub events: Vec<Input>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OpenOptions {
    pub buffer: Bytes,
    pub live_tuning: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OpenCommand {
    pub target: Target,
    pub source: SourceId,
    pub revision: u64,
    pub stream: StreamKind,
    pub options: OpenOptions,
    pub deadline: Option<Millis>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Effect {
    Open(OpenCommand),
    Close(Target),
    SetDecodeBudget(Target, SkipFrame),
    SetTextureSize(Target, Option<RenderSize>),
    ProbeHealth(Target),
}

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct EngineState {
    pub sessions: Vec<SessionView>,
    pub pending_opens: u32,
    pub recovery: bool,
    pub adaptive: AdaptiveState,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StepOutput {
    pub effects: Vec<Effect>,
    pub state: Option<EngineState>,
    pub next_due: Option<Millis>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct EngineStats {
    pub sessions: usize,
    pub indexed_sources: usize,
    pub queued: usize,
    pub coordinator_queued: usize,
    pub coordinator_active: usize,
    pub pending_opens: u32,
    pub opens_in_flight: usize,
    pub stuck: usize,
    pub recovery: bool,
    pub opens: u64,
    pub closes: u64,
    pub ignored_events: u64,
    pub adaptive_step: AdaptiveStep,
    pub adaptive_reason: AdaptiveReason,
}
