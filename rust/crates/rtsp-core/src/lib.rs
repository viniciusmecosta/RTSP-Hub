#![forbid(unsafe_code)]

mod clock;
mod error;
mod ids;
mod policy;
mod version;

pub use clock::{Clock, Millis};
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
pub use version::{ABI_VERSION, AbiVersion};
