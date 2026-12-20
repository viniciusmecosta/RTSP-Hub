#![forbid(unsafe_code)]

mod adaptive;
mod clock;
mod engine;
mod error;
mod ids;
mod policy;
mod scheduler;
mod session;
mod version;

pub use adaptive::{
    AdaptiveController, AdaptiveReason, AdaptiveSample, AdaptiveState, AdaptiveStep,
    MAX_QUEUE_SAMPLES_PER_WINDOW, MIN_CHANGE_INTERVAL, PRESSURE_WINDOWS, RECOVERY_STABLE_DURATION,
    RECOVERY_WINDOWS, RESTORE_SPACING, WARMUP_DURATION, WINDOW_DURATION, suggested_page_size,
};
pub use clock::{Clock, Millis};
pub use engine::{
    Batch, DEFAULT_CLOSE_TIMEOUT, DEFAULT_FIRST_FRAME_TIMEOUT, DEFAULT_OPEN_TIMEOUT,
    ENGINE_VERSION, Effect, EffectError, EffectOutcome, Engine, EngineConfig, EngineError,
    EngineState, EngineStats, FrameInfo, Input, Layout, LayoutSettings, MAX_EVENTS, MAX_PUBLISHED,
    MAX_SLOTS, MAX_STUCK, MetricsSample, OpenCommand, OpenOptions, Sample, SlotSpec, StepOutput,
    Target,
};
pub use error::CoreError;
pub use ids::{Generation, SessionId};
pub use policy::{
    Admission, AdmissionProfile, ApplyOutcome, ApplyRequest, ApplyToken, Bytes,
    ConnectionCoordinator, CoordinatorConfig, CoordinatorEvent, DecodeBudget, DefaultStreamMode,
    FailureKind, HealthSignals, Jitter, LatencyGuard, PagePreference, PlaybackHealth, PolicyError,
    RenderSize, ResourceMode, SkipFrame, StreamKind, TicketId, bytes_for, delay_for,
    hwdec_override, page_size, properties, software_video, upgrades_focused_stream,
    use_main_stream,
};
pub use scheduler::HEALTH_INTERVAL;
pub use session::{FailureCause, OpId, SessionStatus, SessionView, SourceId};
pub use version::{ABI_VERSION, AbiVersion};
