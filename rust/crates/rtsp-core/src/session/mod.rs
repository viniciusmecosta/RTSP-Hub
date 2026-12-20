use crate::clock::Millis;
use crate::ids::{Generation, SessionId};
use crate::policy::{
    ApplyToken, DecodeBudget, FailureKind, LatencyGuard, PlaybackHealth, RenderSize, SkipFrame,
    StreamKind,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct SourceId(u64);

impl SourceId {
    pub const fn new(raw: u64) -> Self {
        Self(raw)
    }

    pub const fn get(self) -> u64 {
        self.0
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct OpId(u64);

impl OpId {
    pub const fn new(raw: u64) -> Self {
        Self(raw)
    }

    pub const fn get(self) -> u64 {
        self.0
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum FailureCause {
    Reported(FailureKind),
    OpenTimeout,
    FirstFrameTimeout,
    Stalled,
    LatencyResync,
    MissingSecret,
    MissingConfig,
    EffectRejected,
    GenerationExhausted,
    CloseTimeout,
}

impl FailureCause {
    pub const fn is_retry_eligible(self) -> bool {
        match self {
            Self::Reported(kind) => kind.is_retry_eligible(),
            Self::OpenTimeout
            | Self::FirstFrameTimeout
            | Self::Stalled
            | Self::LatencyResync
            | Self::EffectRejected => true,
            Self::MissingSecret
            | Self::MissingConfig
            | Self::GenerationExhausted
            | Self::CloseTimeout => false,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum SessionStatus {
    Idle,
    Paused,
    Connecting,
    Reconnecting,
    Playing,
    Error,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SessionView {
    pub session: SessionId,
    pub source: SourceId,
    pub generation: Generation,
    pub status: SessionStatus,
    pub ready: bool,
    pub frame_signal: bool,
    pub stream: StreamKind,
    pub failure: Option<FailureCause>,
    pub failures: u32,
    pub reconnects: u32,
    pub retry_at: Option<Millis>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Intent {
    pub referenced: bool,
    pub focused: bool,
    pub background: bool,
    pub stream: StreamKind,
    pub revision: u64,
    pub first_slot: u16,
    pub render_box: Option<(u32, u32)>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Attempt {
    pub generation: Generation,
    pub op: OpId,
    pub stream: StreamKind,
    pub revision: u64,
}

impl Attempt {
    pub fn matches(&self, generation: Generation, op: OpId) -> bool {
        self.generation.is_current(generation) && self.op == op
    }

    pub fn serves(&self, intent: &Intent) -> bool {
        self.stream == intent.stream && self.revision == intent.revision
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Opening {
    pub attempt: Attempt,
    pub opened: bool,
    pub frame_signal: bool,
    pub deadline: Option<Millis>,
    pub decode: Option<FailureKind>,
}

const MAX_PENDING_NON_DEFAULT_OPS: usize = 16;

#[derive(Debug, Clone)]
pub(crate) struct Live {
    pub attempt: Attempt,
    pub video: (u32, u32),
    pub live_since: Millis,
    pub network_degraded: bool,
    pub health_due: Option<Millis>,
    pub probe: Option<OpId>,
    pub health: PlaybackHealth,
    pub latency: LatencyGuard,
    pub budget: DecodeBudget,
    pub budget_op: Option<(OpId, ApplyToken, SkipFrame)>,
    pub pending_non_default_ops: Vec<(OpId, SkipFrame)>,
    pub dirty_non_default: Option<(OpId, SkipFrame)>,
    pub last_default_applied_op: Option<OpId>,
    pub desired_skip: Option<SkipFrame>,
    pub confirmed_skip: Option<SkipFrame>,
    pub budget_changed_at: Millis,
    pub texture: Option<RenderSize>,
    pub hidden_texture_reduced: bool,
}

impl Live {
    pub fn push_pending_non_default(&mut self, op: OpId, skip: SkipFrame) {
        if self.pending_non_default_ops.len() >= MAX_PENDING_NON_DEFAULT_OPS {
            let (evicted_op, evicted_skip) = self.pending_non_default_ops.remove(0);
            if self
                .last_default_applied_op
                .is_none_or(|default_op| evicted_op > default_op)
            {
                self.note_dirty_non_default(evicted_op, evicted_skip);
            }
        }
        self.pending_non_default_ops.push((op, skip));
    }

    pub fn take_pending_non_default(&mut self, op: OpId) -> Option<(OpId, SkipFrame)> {
        self.pending_non_default_ops
            .iter()
            .position(|(pending_op, _)| *pending_op == op)
            .map(|index| self.pending_non_default_ops.remove(index))
    }

    pub fn has_superseded_non_default(&self) -> bool {
        let active_op = self.budget_op.map(|(op, _, _)| op);
        self.pending_non_default_ops
            .iter()
            .any(|(op, _)| Some(*op) != active_op)
    }

    pub fn record_budget_applied(&mut self, op: OpId, skip: SkipFrame) -> bool {
        if skip == SkipFrame::Default {
            let latest = self
                .last_default_applied_op
                .map_or(op, |previous| previous.max(op));
            self.last_default_applied_op = Some(latest);
            self.pending_non_default_ops
                .retain(|(pending_op, _)| *pending_op > latest);
            if self
                .dirty_non_default
                .is_some_and(|(dirty_op, _)| latest > dirty_op)
            {
                self.dirty_non_default = None;
            }
            return true;
        }
        if self
            .last_default_applied_op
            .is_some_and(|default_op| op <= default_op)
        {
            return false;
        }
        self.note_dirty_non_default(op, skip);
        true
    }

    fn note_dirty_non_default(&mut self, op: OpId, skip: SkipFrame) {
        if self
            .dirty_non_default
            .is_none_or(|(previous, _)| op >= previous)
        {
            self.dirty_non_default = Some((op, skip));
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum AfterClose {
    Reconcile,
    Retry { due: Millis },
    Fail(FailureCause),
}

#[derive(Debug, Clone)]
pub(crate) enum Phase {
    Idle,
    Waiting {
        due: Millis,
        stream: StreamKind,
        revision: u64,
    },
    Queued {
        requested_at: Millis,
    },
    Opening(Opening),
    Live(Box<Live>),
    Closing {
        retired: Attempt,
        op: OpId,
        after: AfterClose,
        deadline: Option<Millis>,
        holds_open: bool,
    },
    Stuck {
        retired: Attempt,
        op: OpId,
        after: AfterClose,
    },
    Failed {
        cause: FailureCause,
        stream: StreamKind,
        revision: u64,
    },
}

#[derive(Debug, Clone)]
pub(crate) struct Session {
    pub id: SessionId,
    pub source: SourceId,
    pub generation: Generation,
    pub phase: Phase,
    pub intent: Intent,
    pub failures: u32,
    pub reconnects: u32,
    pub last_cause: Option<FailureCause>,
}

impl Session {
    pub fn new(id: SessionId, source: SourceId, intent: Intent) -> Self {
        Self {
            id,
            source,
            generation: Generation::default(),
            phase: Phase::Idle,
            intent,
            failures: 0,
            reconnects: 0,
            last_cause: None,
        }
    }

    pub fn current_attempt(&self) -> Option<&Attempt> {
        match &self.phase {
            Phase::Opening(opening) => Some(&opening.attempt),
            Phase::Live(live) => Some(&live.attempt),
            _ => None,
        }
    }

    pub fn holds_open_slot(&self) -> bool {
        matches!(
            &self.phase,
            Phase::Opening(_)
                | Phase::Closing {
                    holds_open: true,
                    ..
                }
        )
    }

    pub fn is_retrying(&self) -> bool {
        self.failures > 0
    }

    pub fn is_active_sub(&self) -> bool {
        match &self.phase {
            Phase::Opening(opening) => opening.attempt.stream == StreamKind::Sub,
            Phase::Live(live) => live.attempt.stream == StreamKind::Sub,
            _ => false,
        }
    }

    pub fn is_restoring_stream(&self) -> bool {
        matches!(
            &self.phase,
            Phase::Closing {
                after: AfterClose::Reconcile,
                ..
            } | Phase::Queued { .. }
                | Phase::Opening(_)
        )
    }

    pub fn can_restore_now(&self) -> bool {
        match &self.phase {
            Phase::Idle
            | Phase::Queued { .. }
            | Phase::Closing {
                after: AfterClose::Reconcile,
                ..
            } => true,
            Phase::Opening(opening) => opening.attempt.stream == StreamKind::Sub,
            Phase::Live(live) => live.attempt.stream == StreamKind::Sub,
            Phase::Waiting {
                stream, revision, ..
            }
            | Phase::Failed {
                stream, revision, ..
            } => *stream != self.intent.stream || *revision != self.intent.revision,
            Phase::Closing { .. } | Phase::Stuck { .. } => false,
        }
    }

    pub fn is_pending_open(&self) -> bool {
        matches!(&self.phase, Phase::Opening(opening) if !opening.opened)
    }

    pub fn deadline(&self) -> Option<Millis> {
        match &self.phase {
            Phase::Waiting { due, .. } => Some(*due),
            Phase::Opening(opening) => opening.deadline,
            Phase::Closing { deadline, .. } => *deadline,
            Phase::Live(live) => match (live.budget.next_deadline(), live.health_due) {
                (Some(budget), Some(health)) => Some(budget.min(health)),
                (budget, health) => budget.or(health),
            },
            _ => None,
        }
    }

    pub fn view(&self, desired: bool, active: bool) -> SessionView {
        let connecting = if self.failures == 0 {
            SessionStatus::Connecting
        } else {
            SessionStatus::Reconnecting
        };
        let resting = if self.intent.referenced && !active {
            SessionStatus::Paused
        } else {
            SessionStatus::Idle
        };
        let (status, retry_at) = match &self.phase {
            Phase::Idle if desired => (connecting, None),
            Phase::Idle => (resting, None),
            Phase::Waiting { due, .. } => (SessionStatus::Reconnecting, Some(*due)),
            Phase::Queued { .. } => (connecting, None),
            Phase::Opening(opening) if opening.opened => (SessionStatus::Playing, None),
            Phase::Opening(_) => (connecting, None),
            Phase::Live(_) => (SessionStatus::Playing, None),
            Phase::Closing { after, .. } => match after {
                AfterClose::Retry { due } => (SessionStatus::Reconnecting, Some(*due)),
                AfterClose::Fail(_) => (SessionStatus::Error, None),
                AfterClose::Reconcile if desired => (connecting, None),
                AfterClose::Reconcile => (resting, None),
            },
            Phase::Failed { .. } | Phase::Stuck { .. } => (SessionStatus::Error, None),
        };
        SessionView {
            session: self.id,
            source: self.source,
            generation: self.generation,
            status,
            ready: matches!(self.phase, Phase::Live(_)),
            frame_signal: match &self.phase {
                Phase::Opening(opening) => opening.frame_signal,
                Phase::Live(_) => true,
                _ => false,
            },
            stream: match &self.phase {
                Phase::Opening(opening) => opening.attempt.stream,
                Phase::Live(live) => live.attempt.stream,
                Phase::Waiting { stream, .. } | Phase::Failed { stream, .. } => *stream,
                Phase::Closing { retired, .. } | Phase::Stuck { retired, .. } => retired.stream,
                Phase::Idle | Phase::Queued { .. } => self.intent.stream,
            },
            failure: match self.phase {
                Phase::Failed { cause, .. } => Some(cause),
                Phase::Stuck { .. } => Some(FailureCause::CloseTimeout),
                _ => self.last_cause,
            },
            failures: self.failures,
            reconnects: self.reconnects,
            retry_at,
        }
    }
}
