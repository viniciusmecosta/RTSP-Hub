mod error;
mod types;

use std::collections::{BTreeMap, BTreeSet};

pub use error::EngineError;
pub use types::{
    Batch, DEFAULT_CLOSE_TIMEOUT, DEFAULT_FIRST_FRAME_TIMEOUT, DEFAULT_OPEN_TIMEOUT,
    ENGINE_VERSION, Effect, EffectError, EffectOutcome, EngineConfig, EngineState, EngineStats,
    FrameInfo, Input, Layout, LayoutSettings, MAX_EVENTS, MAX_PUBLISHED, MAX_SLOTS, MAX_STUCK,
    MetricsSample, OpenCommand, OpenOptions, Sample, SlotSpec, StepOutput, Target,
};

use crate::adaptive::{AdaptiveController, RESTORE_SPACING, WARMUP_DURATION};
use crate::clock::Millis;
use crate::ids::{Generation, SessionId};
use crate::policy::{
    AdmissionProfile, ApplyOutcome, ApplyRequest, DecodeBudget, DefaultStreamMode, FailureKind,
    LatencyGuard, PlaybackHealth, RenderSize, SkipFrame, StreamKind, bytes_for, delay_for,
    upgrades_focused_stream, use_main_stream,
};
use crate::scheduler::{
    Admissions, HEALTH_INTERVAL, JitterSource, PriorityKey, aging_limit, earliest, open_cap,
};
use crate::session::{
    AfterClose, Attempt, FailureCause, Intent, Live, OpId, Opening, Phase, Session, SourceId,
};

const HIDDEN_TEXTURE_SIDE: u32 = 64;
const BUDGET_BACKOFF_BASE: Millis = Millis::new(1_000);
const BUDGET_BACKOFF_CAP: Millis = Millis::new(8_000);
const MAX_EXPIRED_BUDGET_OPS: usize = 8;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Reconcile {
    Nothing,
    Enqueue,
    Rest,
    Refresh,
    Withdraw,
    Close,
    Adjust,
    Remove,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Pass {
    BeforeEvents,
    AfterEvents,
}

impl Pass {
    fn reached(self, deadline: Millis, now: Millis) -> bool {
        match self {
            Self::BeforeEvents => deadline < now,
            Self::AfterEvents => deadline <= now,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Prominence {
    Referenced,
    Stuck,
    Retiring,
}

impl Prominence {
    fn of(session: &Session) -> Self {
        if session.intent.referenced {
            Self::Referenced
        } else if matches!(session.phase, Phase::Stuck { .. }) {
            Self::Stuck
        } else {
            Self::Retiring
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Due {
    Nothing,
    Retry,
    Timeout(FailureCause),
    Live,
    Strand,
}

#[derive(Debug, Clone)]
pub struct Engine {
    config: EngineConfig,
    last_sequence: Option<u64>,
    last_reply: Option<(Batch, StepOutput)>,
    now: Millis,
    active: bool,
    shutdown: bool,
    recovery: bool,
    layout: Option<Layout>,
    boxes: Vec<Option<(u32, u32)>>,
    sessions: BTreeMap<SessionId, Session>,
    by_source: BTreeMap<SourceId, SessionId>,
    next_session: u64,
    next_op: u64,
    admissions: Admissions,
    jitter: JitterSource,
    adaptive: AdaptiveController,
    adaptive_downgraded: BTreeSet<SourceId>,
    restoring_source: Option<SourceId>,
    next_restore_at: Option<Millis>,
    published: EngineState,
    opens: u64,
    closes: u64,
    ignored: u64,
}

impl Engine {
    pub fn new(config: EngineConfig) -> Result<Self, EngineError> {
        if config.first_frame_timeout == Millis::ZERO
            || config.open_timeout == Millis::ZERO
            || config.close_timeout == Millis::ZERO
        {
            return Err(EngineError::ZeroTimeout);
        }
        Ok(Self {
            config,
            last_sequence: None,
            last_reply: None,
            now: Millis::ZERO,
            active: true,
            shutdown: false,
            recovery: false,
            layout: None,
            boxes: Vec::new(),
            sessions: BTreeMap::new(),
            by_source: BTreeMap::new(),
            next_session: 1,
            next_op: 1,
            admissions: Admissions::new(AdmissionProfile::Standard),
            jitter: JitterSource::new(config.jitter_seed),
            adaptive: AdaptiveController::new(config.adaptive),
            adaptive_downgraded: BTreeSet::new(),
            restoring_source: None,
            next_restore_at: None,
            published: EngineState::default(),
            opens: 0,
            closes: 0,
            ignored: 0,
        })
    }

    pub fn step(&mut self, batch: Batch) -> Result<StepOutput, EngineError> {
        if let Some((previous, reply)) = &self.last_reply
            && *previous == batch
        {
            return Ok(reply.clone());
        }
        self.validate(&batch)?;
        let record = batch.clone();
        self.last_sequence = Some(batch.sequence);
        self.now = batch.now;
        let mut effects = Vec::new();
        self.run_due(Pass::BeforeEvents, &mut effects);
        for event in batch.events {
            self.apply(event, &mut effects);
        }
        self.run_due(Pass::AfterEvents, &mut effects);
        self.advance_adaptive(&mut effects);
        self.refresh_recovery();
        self.admit(&mut effects);
        discard_superseded(&mut effects);
        let state = self.publish();
        let reply = StepOutput {
            effects,
            state,
            next_due: self.next_due(),
        };
        self.last_reply = Some((record, reply.clone()));
        Ok(reply)
    }

    pub fn next_due(&self) -> Option<Millis> {
        let base = earliest(
            self.admissions
                .next_wakeup(self.admitting() && self.admissible().is_some()),
            earliest(self.adaptive.next_due(), self.restore_due()),
        );
        self.sessions
            .values()
            .map(Session::deadline)
            .fold(base, earliest)
    }

    pub fn state(&self) -> EngineState {
        let mut published: Vec<&Session> = self.sessions.values().collect();
        if published.len() > MAX_PUBLISHED {
            published.sort_by_key(|session| (Prominence::of(session), session.id));
            published.truncate(MAX_PUBLISHED);
            published.sort_by_key(|session| session.id);
        }
        let visible = u32::try_from(
            self.sessions
                .values()
                .filter(|session| session.intent.referenced)
                .count(),
        )
        .unwrap_or(u32::MAX);
        let sessions = published
            .into_iter()
            .map(|session| session.view(self.desired(session), self.active))
            .collect();
        EngineState {
            sessions,
            pending_opens: self.pending_opens(),
            recovery: self.recovery,
            adaptive: self.adaptive.state(visible),
        }
    }

    pub fn stats(&self) -> EngineStats {
        EngineStats {
            sessions: self.sessions.len(),
            indexed_sources: self.by_source.len(),
            queued: self
                .sessions
                .values()
                .filter(|session| matches!(session.phase, Phase::Queued { .. }))
                .count(),
            coordinator_queued: self.admissions.queued(),
            coordinator_active: self.admissions.active(),
            pending_opens: self.pending_opens(),
            opens_in_flight: self.opens_in_flight(),
            stuck: self.stuck(),
            recovery: self.recovery,
            opens: self.opens,
            closes: self.closes,
            ignored_events: self.ignored,
            adaptive_step: self.adaptive.step(),
            adaptive_reason: self.adaptive.reason(),
        }
    }

    fn validate(&self, batch: &Batch) -> Result<(), EngineError> {
        if batch.version != ENGINE_VERSION {
            return Err(EngineError::UnsupportedVersion {
                expected: ENGINE_VERSION,
                found: batch.version,
            });
        }
        if batch.epoch != self.config.epoch {
            return Err(EngineError::EpochMismatch {
                expected: self.config.epoch,
                found: batch.epoch,
            });
        }
        if let Some(last) = self.last_sequence
            && batch.sequence <= last
        {
            return Err(EngineError::StaleSequence {
                last,
                found: batch.sequence,
            });
        }
        if batch.now < self.now {
            return Err(EngineError::ClockRegression {
                last: self.now,
                found: batch.now,
            });
        }
        if batch.events.len() > MAX_EVENTS {
            return Err(EngineError::TooManyEvents {
                limit: MAX_EVENTS,
                found: batch.events.len(),
            });
        }
        for event in &batch.events {
            match event {
                Input::ReplaceLayout(layout) if layout.slots.len() > MAX_SLOTS => {
                    return Err(EngineError::TooManySlots {
                        limit: MAX_SLOTS,
                        found: layout.slots.len(),
                    });
                }
                Input::Resize { slot, .. } if usize::from(*slot) >= MAX_SLOTS => {
                    return Err(EngineError::InvalidSlot {
                        limit: MAX_SLOTS,
                        found: *slot,
                    });
                }
                _ => {}
            }
        }
        Ok(())
    }

    fn apply(&mut self, event: Input, fx: &mut Vec<Effect>) {
        match event {
            Input::ReplaceLayout(layout) => self.replace_layout(layout, fx),
            Input::Lifecycle { active } => {
                if self.shutdown {
                    self.ignored += 1;
                    return;
                }
                self.active = active;
                self.adaptive.set_paused(!active, self.now);
                if !active {
                    if let Some(source) = self.restoring_source.take() {
                        let restored = self
                            .by_source
                            .get(&source)
                            .and_then(|id| self.sessions.get(id))
                            .is_some_and(|session| {
                                matches!(
                                    &session.phase,
                                    Phase::Live(live) if live.attempt.stream == StreamKind::Main
                                )
                            });
                        if !restored {
                            self.adaptive_downgraded.insert(source);
                        }
                    }
                    self.next_restore_at = None;
                    self.reconcile_all(fx);
                } else {
                    self.refresh_intents();
                    self.reconcile_all(fx);
                    if !self.adaptive.prefers_sub_stream()
                        && !self.adaptive_downgraded.is_empty()
                        && self.restoring_source.is_none()
                    {
                        self.restoring_source = self
                            .sessions
                            .values()
                            .filter(|session| {
                                !self.adaptive_downgraded.contains(&session.source)
                                    && session.is_restoring_stream()
                            })
                            .max_by_key(|session| (session.intent.first_slot, session.source))
                            .map(|session| session.source);
                    }
                }
            }
            Input::Resize {
                slot,
                width,
                height,
            } => self.resize(slot, width, height, fx),
            Input::Opened(target) => self.opened(target),
            Input::FirstFrame(target, frame) => self.first_frame(target, frame, fx),
            Input::Sample(target, sample) => self.sample(target, sample, fx),
            Input::Metrics(metrics) => self.record_metrics(metrics, fx),
            Input::SetAdaptive { enabled } => {
                if self.shutdown {
                    self.ignored += 1;
                    return;
                }
                if self.adaptive.set_enabled(enabled, self.now) {
                    self.sync_adaptive_effects(fx);
                }
            }
            Input::Failure(target, kind) => {
                if !self.attempt_matches(target) {
                    self.ignored += 1;
                } else if kind.is_decode() {
                    self.note_decode(target.session, kind);
                } else {
                    let effective = self.effective_failure(target.session, kind);
                    self.fail(target.session, FailureCause::Reported(effective), fx);
                }
            }
            Input::EffectResult(target, outcome) => self.effect_result(target, outcome, fx),
            Input::Closed(target) => self.closed(target, fx),
            Input::Tick => {}
            Input::Shutdown => self.begin_shutdown(fx),
        }
    }

    fn replace_layout(&mut self, layout: Layout, fx: &mut Vec<Effect>) {
        if self.shutdown
            || self
                .layout
                .as_ref()
                .is_some_and(|current| layout.page_revision < current.page_revision)
        {
            self.ignored += 1;
            return;
        }
        let needs_warmup = layout_needs_warmup(self.layout.as_ref(), &layout);
        let profile = layout.settings.profile;
        let boxes = layout
            .slots
            .iter()
            .enumerate()
            .map(|(index, slot)| {
                let same_source = self
                    .layout
                    .as_ref()
                    .and_then(|previous| previous.slots.get(index))
                    .is_some_and(|previous| previous.source == slot.source);
                if same_source {
                    self.boxes.get(index).copied().flatten()
                } else {
                    None
                }
            })
            .collect();
        self.boxes = boxes;
        self.layout = Some(layout);
        if needs_warmup {
            self.adaptive.begin_warmup(self.now);
        }
        self.refresh_intents();
        self.reconcile_all(fx);
        self.admissions
            .configure_adaptive(self.now, profile, self.adaptive.spaces_opens());
    }

    fn resize(&mut self, slot: u16, width: u32, height: u32, fx: &mut Vec<Effect>) {
        let Some(entry) = self.boxes.get_mut(usize::from(slot)) else {
            self.ignored += 1;
            return;
        };
        *entry = (width > 0 && height > 0).then_some((width, height));
        self.refresh_intents();
        self.reconcile_all(fx);
    }

    fn refresh_intents(&mut self) {
        let prefer_sub = self.adaptive.prefers_sub_stream();
        if prefer_sub {
            self.restoring_source = None;
            self.next_restore_at = None;
        }
        let mut wanted: BTreeMap<SourceId, Intent> = BTreeMap::new();
        if let Some(layout) = &self.layout {
            let settings = layout.settings;
            let upgrade = upgrades_focused_stream(settings.resource_mode, settings.desktop);
            let default_mode = if settings.simple_mode {
                DefaultStreamMode::Sub
            } else {
                settings.default_stream_mode
            };
            let manual = if settings.simple_mode {
                None
            } else {
                settings.manual_stream
            };
            let focus = layout.focus.filter(|focus| {
                layout
                    .slots
                    .iter()
                    .any(|slot| slot.visible && slot.source == *focus)
            });
            for (index, slot) in layout.slots.iter().enumerate() {
                if !slot.visible {
                    continue;
                }
                let render_box = self.boxes.get(index).copied().flatten();
                if let Some(intent) = wanted.get_mut(&slot.source) {
                    intent.render_box = larger(intent.render_box, render_box);
                    continue;
                }
                let focused = focus == Some(slot.source);
                let base_stream = use_main_stream(
                    settings.resource_mode,
                    default_mode,
                    manual,
                    settings.simple_mode && focused,
                    slot.has_sub_stream,
                    upgrade,
                );
                let eligible_for_sub = slot.has_sub_stream
                    && manual.is_none()
                    && !focused
                    && default_mode == DefaultStreamMode::Auto
                    && base_stream == StreamKind::Main;
                let stream = if prefer_sub {
                    if eligible_for_sub {
                        self.adaptive_downgraded.insert(slot.source);
                        StreamKind::Sub
                    } else {
                        self.adaptive_downgraded.remove(&slot.source);
                        base_stream
                    }
                } else if !eligible_for_sub {
                    self.adaptive_downgraded.remove(&slot.source);
                    base_stream
                } else if self.adaptive_downgraded.contains(&slot.source) {
                    let existing = self
                        .by_source
                        .get(&slot.source)
                        .and_then(|id| self.sessions.get(id));
                    if existing.is_some_and(Session::is_active_sub) {
                        StreamKind::Sub
                    } else {
                        let already_base = existing.is_some_and(|session| {
                            matches!(
                                &session.phase,
                                Phase::Opening(opening) if opening.attempt.stream == base_stream
                            ) || matches!(
                                &session.phase,
                                Phase::Live(live) if live.attempt.stream == base_stream
                            )
                        });
                        if already_base {
                            self.adaptive_downgraded.remove(&slot.source);
                        }
                        base_stream
                    }
                } else {
                    base_stream
                };
                wanted.insert(
                    slot.source,
                    Intent {
                        referenced: true,
                        focused,
                        background: focus.is_some() && !focused,
                        stream,
                        revision: slot.revision,
                        first_slot: u16::try_from(index).unwrap_or(u16::MAX),
                        render_box,
                    },
                );
            }
        }
        self.adaptive_downgraded
            .retain(|source| wanted.contains_key(source));
        if self
            .restoring_source
            .is_some_and(|source| !wanted.contains_key(&source))
        {
            self.restoring_source = None;
        }
        for session in self.sessions.values_mut() {
            match wanted.remove(&session.source) {
                Some(intent) => session.intent = intent,
                None => {
                    session.intent.referenced = false;
                    session.intent.focused = false;
                }
            }
        }
        if self.shutdown {
            return;
        }
        for (source, intent) in wanted {
            let Ok(id) = SessionId::new(self.next_session) else {
                continue;
            };
            self.next_session = self.next_session.saturating_add(1);
            self.sessions.insert(id, Session::new(id, source, intent));
            self.by_source.insert(source, id);
        }
    }

    fn desired(&self, session: &Session) -> bool {
        self.retained(session) && self.active
    }

    fn retained(&self, session: &Session) -> bool {
        !self.shutdown && session.intent.referenced
    }

    fn reconcile_all(&mut self, fx: &mut Vec<Effect>) {
        let ids: Vec<SessionId> = self.sessions.keys().copied().collect();
        for id in ids {
            self.reconcile(id, fx);
        }
    }

    fn reconcile(&mut self, id: SessionId, fx: &mut Vec<Effect>) {
        let Some(session) = self.sessions.get(&id) else {
            return;
        };
        let retained = self.retained(session);
        let desired = retained && self.active;
        let deferred_restore = !self.adaptive.prefers_sub_stream()
            && self.adaptive_downgraded.contains(&session.source);
        let intent = session.intent;
        let step = match &session.phase {
            Phase::Idle if desired && deferred_restore => Reconcile::Nothing,
            Phase::Idle if desired => Reconcile::Enqueue,
            Phase::Idle if retained => Reconcile::Nothing,
            Phase::Idle => Reconcile::Remove,
            Phase::Waiting { .. } if !desired => Reconcile::Rest,
            Phase::Waiting {
                stream, revision, ..
            } if *stream != intent.stream || *revision != intent.revision => Reconcile::Refresh,
            Phase::Waiting { .. } => Reconcile::Nothing,
            Phase::Queued { .. } if !desired => Reconcile::Withdraw,
            Phase::Queued { .. } => Reconcile::Nothing,
            Phase::Opening(opening) if !desired || !opening.attempt.serves(&intent) => {
                Reconcile::Close
            }
            Phase::Opening(_) => Reconcile::Nothing,
            Phase::Live(live) if !desired || !live.attempt.serves(&intent) => Reconcile::Close,
            Phase::Live(_) => Reconcile::Adjust,
            Phase::Closing { .. } | Phase::Stuck { .. } => Reconcile::Nothing,
            Phase::Failed { .. } if !retained => Reconcile::Remove,
            Phase::Failed {
                stream, revision, ..
            } if *stream != intent.stream || *revision != intent.revision => Reconcile::Refresh,
            Phase::Failed { .. } => Reconcile::Nothing,
        };
        match step {
            Reconcile::Nothing => {}
            Reconcile::Enqueue => self.enqueue(id),
            Reconcile::Rest => {
                self.set_phase(id, Phase::Idle);
                if !retained {
                    self.remove(id);
                }
            }
            Reconcile::Refresh => {
                if let Some(session) = self.sessions.get_mut(&id) {
                    session.failures = 0;
                    session.last_cause = None;
                    session.phase = Phase::Idle;
                }
                if desired && !deferred_restore {
                    self.enqueue(id);
                }
            }
            Reconcile::Withdraw => {
                self.set_phase(id, Phase::Idle);
                if !retained {
                    self.remove(id);
                }
            }
            Reconcile::Close => self.begin_close(id, AfterClose::Reconcile, fx),
            Reconcile::Adjust => self.adjust_live(id, fx),
            Reconcile::Remove => self.remove(id),
        }
    }

    fn set_phase(&mut self, id: SessionId, phase: Phase) {
        if let Some(session) = self.sessions.get_mut(&id) {
            session.phase = phase;
        }
    }

    fn remove(&mut self, id: SessionId) {
        if let Some(session) = self.sessions.remove(&id) {
            self.by_source.remove(&session.source);
        }
    }

    fn enqueue(&mut self, id: SessionId) {
        let now = self.now;
        self.set_phase(id, Phase::Queued { requested_at: now });
    }

    fn admitting(&self) -> bool {
        self.active && !self.shutdown && !self.recovery
    }

    fn opens_in_flight(&self) -> usize {
        self.sessions
            .values()
            .filter(|session| session.holds_open_slot())
            .count()
    }

    fn effective_open_cap(&self) -> Option<usize> {
        let base = self
            .config
            .open_cap
            .then(|| open_cap(self.admissions.profile()));
        let adaptive = self.adaptive.spaces_opens().then_some(1);
        match (base, adaptive) {
            (Some(a), Some(b)) => Some(a.min(b)),
            (a, b) => a.or(b),
        }
    }

    fn admissible(&self) -> Option<SessionId> {
        let Some(cap) = self.effective_open_cap() else {
            return self.best_queued(|_| true, false);
        };
        let (in_flight, retrying) = self
            .sessions
            .values()
            .filter(|session| session.holds_open_slot())
            .fold((0, 0), |(all, retrying), session| {
                (all + 1, retrying + usize::from(session.is_retrying()))
            });
        if in_flight >= cap {
            return None;
        }
        if cap == 1 {
            return self.best_queued(|_| true, true);
        }
        let retry_room = retrying + 1 < cap;
        self.best_queued(|session| retry_room || !session.is_retrying(), false)
    }

    fn best_queued(
        &self,
        eligible: impl Fn(&Session) -> bool,
        prefer_fresh_healthy: bool,
    ) -> Option<SessionId> {
        let now = self.now;
        let visible = self
            .sessions
            .values()
            .filter(|session| session.intent.referenced)
            .count();
        let limit = aging_limit(self.admissions.spacing(), visible);
        self.sessions
            .values()
            .filter(|session| eligible(session))
            .filter_map(|session| match session.phase {
                Phase::Queued { requested_at } => Some((
                    PriorityKey::new(
                        session.intent.focused,
                        prefer_fresh_healthy && session.is_retrying(),
                        requested_at,
                        session.intent.first_slot,
                        now,
                        limit,
                    ),
                    session.id,
                )),
                _ => None,
            })
            .min_by_key(|(key, _)| *key)
            .map(|(_, id)| id)
    }

    fn admit(&mut self, fx: &mut Vec<Effect>) {
        if !self.admitting() {
            self.admissions.withdraw(self.now);
            return;
        }
        loop {
            let Some(id) = self.admissible() else {
                self.admissions.withdraw(self.now);
                return;
            };
            if self.admissions.admit(self.now).is_none() {
                return;
            }
            self.open(id, fx);
        }
    }

    fn open(&mut self, id: SessionId, fx: &mut Vec<Effect>) {
        let now = self.now;
        let buffer = self
            .layout
            .as_ref()
            .map_or(LayoutSettings::default().buffer, |layout| {
                layout.settings.buffer
            });
        let Some(session) = self.sessions.get_mut(&id) else {
            return;
        };
        let intent = session.intent;
        let Ok(generation) = session.generation.next() else {
            session.last_cause = Some(FailureCause::GenerationExhausted);
            session.phase = Phase::Failed {
                cause: FailureCause::GenerationExhausted,
                stream: intent.stream,
                revision: intent.revision,
            };
            return;
        };
        session.generation = generation;
        let op = issue(&mut self.next_op);
        let deadline = later(now, self.config.open_timeout);
        session.phase = Phase::Opening(Opening {
            attempt: Attempt {
                generation,
                op,
                stream: intent.stream,
                revision: intent.revision,
            },
            opened: false,
            frame_signal: false,
            deadline,
            decode: None,
        });
        self.opens += 1;
        fx.push(Effect::Open(OpenCommand {
            target: Target {
                session: id,
                generation,
                op,
            },
            source: session.source,
            revision: intent.revision,
            stream: intent.stream,
            options: OpenOptions {
                buffer: bytes_for(buffer, intent.stream),
                live_tuning: self.config.live_tuning,
            },
            deadline,
        }));
    }

    fn attempt_matches(&self, target: Target) -> bool {
        self.sessions
            .get(&target.session)
            .and_then(Session::current_attempt)
            .is_some_and(|attempt| attempt.matches(target.generation, target.op))
    }

    fn opened(&mut self, target: Target) {
        let deadline = later(self.now, self.config.first_frame_timeout);
        match self
            .sessions
            .get_mut(&target.session)
            .map(|session| &mut session.phase)
        {
            Some(Phase::Opening(opening))
                if opening.attempt.matches(target.generation, target.op) =>
            {
                if !opening.opened {
                    opening.opened = true;
                    opening.deadline = deadline;
                }
            }
            _ => self.ignored += 1,
        }
    }

    fn first_frame(&mut self, target: Target, frame: FrameInfo, fx: &mut Vec<Effect>) {
        let now = self.now;
        let Some(session) = self.sessions.get_mut(&target.session) else {
            self.ignored += 1;
            return;
        };
        let Phase::Opening(opening) = &mut session.phase else {
            self.ignored += 1;
            return;
        };
        if !opening.attempt.matches(target.generation, target.op) {
            self.ignored += 1;
            return;
        }
        if !frame.is_renderable() {
            opening.frame_signal = true;
            return;
        }
        let attempt = opening.attempt;
        let mut health = PlaybackHealth::standard();
        health.begin(now);
        session.phase = Phase::Live(Box::new(Live {
            attempt,
            video: (frame.width, frame.height),
            live_since: now,
            network_degraded: false,
            health_due: later(now, HEALTH_INTERVAL),
            probe: None,
            health,
            latency: LatencyGuard::standard(),
            budget: DecodeBudget::new(),
            budget_op: None,
            budget_retry_due: None,
            budget_backoff: 0,
            budget_expired_ops: Vec::new(),
            texture: None,
            hidden_texture_reduced: false,
        }));
        session.failures = 0;
        session.last_cause = None;
        self.adjust_live(target.session, fx);
    }

    fn reconciles_budget(&self) -> bool {
        self.config.adaptive || self.adaptive.enabled()
    }

    fn adjust_live(&mut self, id: SessionId, fx: &mut Vec<Effect>) {
        let now = self.now;
        let sized = self.config.sized_textures;
        let reduce_hidden = self.adaptive.reduces_hidden();
        let reconcile = self.reconciles_budget();
        let Some(session) = self.sessions.get_mut(&id) else {
            return;
        };
        let intent = session.intent;
        let Phase::Live(live) = &mut session.phase else {
            return;
        };
        let generation = live.attempt.generation;
        let skip_frame = if !intent.background {
            SkipFrame::Default
        } else if reduce_hidden {
            SkipFrame::NonKey
        } else {
            SkipFrame::NonRef
        };
        expire_budget_if_due(&mut self.next_op, id, generation, live, now, reconcile, fx);
        let target_changed = live.budget.target_skip_frame() != skip_frame;
        if target_changed {
            live.budget_backoff = 0;
        }
        if live.budget.applied_skip_frame() == Some(skip_frame) && !live.budget.is_pending() {
            live.budget.defer_target(skip_frame);
            live.budget_backoff = 0;
        } else if let Some(due) = live.budget_retry_due
            && now < due
        {
            live.budget.defer_target(skip_frame);
            if target_changed && let Some(capped) = later(now, BUDGET_BACKOFF_BASE) {
                live.budget_retry_due = Some(due.min(capped));
            }
        } else if let Some(request) = live.budget.set_skip_frame(now, skip_frame) {
            emit_budget_request(&mut self.next_op, id, generation, live, request, fx);
        }
        let hidden_reduced = intent.background && reduce_hidden;
        let effective_box = if hidden_reduced {
            Some((HIDDEN_TEXTURE_SIDE, HIDDEN_TEXTURE_SIDE))
        } else {
            intent.render_box
        };
        if sized && let Some(size) = texture_change(live, effective_box, hidden_reduced) {
            let op = issue(&mut self.next_op);
            fx.push(Effect::SetTextureSize(
                Target {
                    session: id,
                    generation,
                    op,
                },
                size,
            ));
        }
    }

    fn effective_failure(&self, id: SessionId, kind: FailureKind) -> FailureKind {
        if kind == FailureKind::Timeout
            && let Some(Phase::Opening(opening)) =
                self.sessions.get(&id).map(|session| &session.phase)
            && let Some(decode) = opening.decode
        {
            return decode;
        }
        kind
    }

    fn note_decode(&mut self, id: SessionId, kind: FailureKind) {
        match self.sessions.get_mut(&id).map(|session| &mut session.phase) {
            Some(Phase::Opening(opening)) => {
                let preserve = opening.decode.is_some_and(|existing| {
                    !existing.is_retry_eligible() && kind.is_retry_eligible()
                });
                if !preserve {
                    opening.decode = Some(kind);
                }
            }
            _ => self.ignored += 1,
        }
    }

    fn sample(&mut self, target: Target, sample: Sample, fx: &mut Vec<Effect>) {
        let now = self.now;
        let live_tuning = self.config.live_tuning;
        let Some(session) = self.sessions.get_mut(&target.session) else {
            self.ignored += 1;
            return;
        };
        let Phase::Live(live) = &mut session.phase else {
            self.ignored += 1;
            return;
        };
        if !live.attempt.generation.is_current(target.generation) || live.probe != Some(target.op) {
            self.ignored += 1;
            return;
        }
        live.probe = None;
        live.network_degraded =
            sample.signals.buffering || !sample.signals.playing || sample.signals.end_of_stream;
        if let Some(position) = sample.position_ms {
            live.health.position_changed(position, now);
        }
        let cause = if live.health.is_stalled(now, sample.signals) {
            Some(FailureCause::Stalled)
        } else if live_tuning && live.latency.should_resync(sample.buffered_seconds) {
            Some(FailureCause::LatencyResync)
        } else {
            None
        };
        if let Some(cause) = cause {
            self.fail(target.session, cause, fx);
        }
    }

    fn effect_result(&mut self, target: Target, outcome: EffectOutcome, fx: &mut Vec<Effect>) {
        let now = self.now;
        let reconcile = self.reconciles_budget();
        let Some(session) = self.sessions.get_mut(&target.session) else {
            self.ignored += 1;
            return;
        };
        let failure = match &mut session.phase {
            Phase::Opening(opening) if opening.attempt.matches(target.generation, target.op) => {
                match outcome {
                    EffectOutcome::Applied => None,
                    EffectOutcome::Failed(EffectError::MissingSecret) => {
                        Some(FailureCause::MissingSecret)
                    }
                    EffectOutcome::Failed(EffectError::MissingConfig) => {
                        Some(FailureCause::MissingConfig)
                    }
                    EffectOutcome::Failed(EffectError::Rejected) => {
                        Some(FailureCause::EffectRejected)
                    }
                }
            }
            Phase::Live(live) if live.attempt.generation.is_current(target.generation) => {
                expire_budget_if_due(
                    &mut self.next_op,
                    target.session,
                    target.generation,
                    live,
                    now,
                    reconcile,
                    fx,
                );
                if let Some((op, token, _)) = live.budget_op
                    && op == target.op
                {
                    live.budget_op = None;
                    let result = match outcome {
                        EffectOutcome::Applied => ApplyOutcome::Applied,
                        EffectOutcome::Failed(_) => ApplyOutcome::Failed,
                    };
                    if result == ApplyOutcome::Applied {
                        live.budget_backoff = 0;
                        live.budget_retry_due = None;
                    }
                    if let Some(request) = live.budget.complete(now, token, result) {
                        emit_budget_request(
                            &mut self.next_op,
                            target.session,
                            target.generation,
                            live,
                            request,
                            fx,
                        );
                    } else if reconcile
                        && result == ApplyOutcome::Failed
                        && !live.budget.is_pending()
                        && live.budget.applied_skip_frame() != Some(live.budget.target_skip_frame())
                    {
                        schedule_budget_retry(live, now);
                    }
                } else if let Some(pos) = live
                    .budget_expired_ops
                    .iter()
                    .position(|(op, _)| *op == target.op)
                {
                    let (_, expired_value) = live.budget_expired_ops.remove(pos);
                    if outcome == EffectOutcome::Applied {
                        live.budget.record_late_applied(expired_value);
                        if !live.budget.is_pending() {
                            live.budget_op = None;
                        }
                        let target_skip = live.budget.target_skip_frame();
                        if live.budget.applied_skip_frame() == Some(target_skip) {
                            live.budget_backoff = 0;
                            live.budget_retry_due = None;
                        } else if reconcile
                            && !live.budget.is_pending()
                            && live.budget_retry_due.is_none()
                            && let Some(request) = live.budget.set_skip_frame(now, target_skip)
                        {
                            emit_budget_request(
                                &mut self.next_op,
                                target.session,
                                target.generation,
                                live,
                                request,
                                fx,
                            );
                        }
                    }
                }
                None
            }
            _ => {
                self.ignored += 1;
                None
            }
        };
        if let Some(cause) = failure {
            self.fail(target.session, cause, fx);
        }
    }

    fn closed(&mut self, target: Target, fx: &mut Vec<Effect>) {
        let Some(session) = self.sessions.get_mut(&target.session) else {
            self.ignored += 1;
            return;
        };
        let (retired, after) = match &session.phase {
            Phase::Closing {
                retired, op, after, ..
            }
            | Phase::Stuck { retired, op, after }
                if retired.generation.is_current(target.generation) && *op == target.op =>
            {
                (*retired, *after)
            }
            _ => {
                self.ignored += 1;
                return;
            }
        };
        session.phase = if retired.serves(&session.intent) {
            match after {
                AfterClose::Reconcile => Phase::Idle,
                AfterClose::Retry { due } => Phase::Waiting {
                    due,
                    stream: retired.stream,
                    revision: retired.revision,
                },
                AfterClose::Fail(cause) => Phase::Failed {
                    cause,
                    stream: retired.stream,
                    revision: retired.revision,
                },
            }
        } else {
            session.failures = 0;
            session.last_cause = None;
            Phase::Idle
        };
        self.reconcile(target.session, fx);
    }

    fn fail(&mut self, id: SessionId, cause: FailureCause, fx: &mut Vec<Effect>) {
        let now = self.now;
        let retry_enabled = self.config.retry_enabled;
        let Some(session) = self.sessions.get_mut(&id) else {
            return;
        };
        if session.current_attempt().is_none() {
            return;
        }
        session.failures = session.failures.saturating_add(1);
        session.last_cause = Some(cause);
        let after = if retry_enabled && cause.is_retry_eligible() {
            AfterClose::Retry {
                due: now.saturating_add(delay_for(session.failures, self.jitter.next())),
            }
        } else {
            AfterClose::Fail(cause)
        };
        self.begin_close(id, after, fx);
    }

    fn begin_close(&mut self, id: SessionId, after: AfterClose, fx: &mut Vec<Effect>) {
        let Some(session) = self.sessions.get_mut(&id) else {
            return;
        };
        let Some(retired) = session.current_attempt().copied() else {
            return;
        };
        let holds_open = matches!(session.phase, Phase::Opening(_));
        let op = issue(&mut self.next_op);
        session.phase = Phase::Closing {
            retired,
            op,
            after,
            deadline: later(self.now, self.config.close_timeout),
            holds_open,
        };
        self.closes += 1;
        fx.push(Effect::Close(Target {
            session: id,
            generation: retired.generation,
            op,
        }));
    }

    fn begin_shutdown(&mut self, fx: &mut Vec<Effect>) {
        if self.shutdown {
            return;
        }
        self.shutdown = true;
        self.adaptive.set_paused(true, self.now);
        self.adaptive_downgraded.clear();
        self.restoring_source = None;
        self.next_restore_at = None;
        self.reconcile_all(fx);
        self.admissions.dispose(self.now);
    }

    fn record_metrics(&mut self, metrics: MetricsSample, fx: &mut Vec<Effect>) {
        if self.shutdown || !self.active || self.recovery || !self.adaptive.enabled() {
            return;
        }
        let mut sample = metrics.sample;
        if let Some((session_id, generation)) = metrics.session {
            let Some(session) = self.sessions.get(&session_id) else {
                self.ignored += 1;
                return;
            };
            let Phase::Live(live) = &session.phase else {
                self.ignored += 1;
                return;
            };
            if !live.attempt.generation.is_current(generation) {
                self.ignored += 1;
                return;
            }
            if self.now.saturating_elapsed_since(live.live_since) < WARMUP_DURATION {
                return;
            }
            if live.network_degraded {
                sample.network_issue = true;
            }
            if session.intent.background
                || live.budget.applied_background() == Some(true)
                || live.budget.is_pending()
            {
                sample.intentional_drops = true;
            }
        } else if !self.has_healthy_live_session() {
            return;
        }
        if self.adaptive.record(self.now, sample) {
            self.sync_adaptive_effects(fx);
        }
    }

    fn has_healthy_live_session(&self) -> bool {
        self.sessions.values().any(|session| {
            matches!(
                &session.phase,
                Phase::Live(live)
                    if !live.network_degraded
                        && self.now.saturating_elapsed_since(live.live_since) >= WARMUP_DURATION
            )
        })
    }

    fn advance_adaptive(&mut self, fx: &mut Vec<Effect>) {
        if self.shutdown || !self.active {
            return;
        }
        if self.adaptive.advance(self.now) {
            self.sync_adaptive_effects(fx);
        }
        self.advance_restore(fx);
    }

    fn sync_adaptive_effects(&mut self, fx: &mut Vec<Effect>) {
        let profile = self
            .layout
            .as_ref()
            .map_or(AdmissionProfile::Standard, |layout| layout.settings.profile);
        self.admissions
            .configure_adaptive(self.now, profile, self.adaptive.spaces_opens());
        self.refresh_intents();
        self.reconcile_all(fx);
        self.advance_restore(fx);
    }

    fn restore_due(&self) -> Option<Millis> {
        if !self.active
            || self.shutdown
            || self.adaptive.prefers_sub_stream()
            || self.restoring_source.is_some()
            || self.adaptive_downgraded.is_empty()
        {
            return None;
        }
        self.next_restore_at
    }

    fn advance_restore(&mut self, fx: &mut Vec<Effect>) {
        if !self.active || self.shutdown || self.adaptive.prefers_sub_stream() {
            return;
        }
        if let Some(source) = self.restoring_source {
            let still_restoring = self
                .by_source
                .get(&source)
                .and_then(|id| self.sessions.get(id))
                .is_some_and(Session::is_restoring_stream);
            if still_restoring {
                return;
            }
            self.restoring_source = None;
            if !self.adaptive_downgraded.is_empty() {
                self.next_restore_at = later(self.now, RESTORE_SPACING);
            } else {
                self.next_restore_at = None;
            }
        }
        if self.adaptive_downgraded.is_empty() {
            self.next_restore_at = None;
            return;
        }
        if let Some(due) = self.next_restore_at
            && self.now < due
        {
            return;
        }
        let next = self
            .adaptive_downgraded
            .iter()
            .copied()
            .min_by_key(|source| {
                let slot = self
                    .by_source
                    .get(source)
                    .and_then(|id| self.sessions.get(id))
                    .map_or(u16::MAX, |session| session.intent.first_slot);
                (slot, *source)
            });
        let Some(source) = next else {
            return;
        };
        self.adaptive_downgraded.remove(&source);
        self.restoring_source = Some(source);
        self.next_restore_at = None;
        self.refresh_intents();
        self.reconcile_all(fx);
    }

    fn run_due(&mut self, pass: Pass, fx: &mut Vec<Effect>) {
        let now = self.now;
        let ids: Vec<SessionId> = self.sessions.keys().copied().collect();
        for id in ids {
            let Some(session) = self.sessions.get(&id) else {
                continue;
            };
            let due = match &session.phase {
                Phase::Waiting { due, .. } if pass.reached(*due, now) => Due::Retry,
                Phase::Opening(opening)
                    if opening
                        .deadline
                        .is_some_and(|deadline| pass.reached(deadline, now)) =>
                {
                    Due::Timeout(match opening.decode {
                        Some(kind) => FailureCause::Reported(kind),
                        None if opening.opened => FailureCause::FirstFrameTimeout,
                        None => FailureCause::OpenTimeout,
                    })
                }
                Phase::Live(_) if pass == Pass::AfterEvents => Due::Live,
                Phase::Closing {
                    deadline: Some(deadline),
                    ..
                } if pass.reached(*deadline, now) => Due::Strand,
                _ => Due::Nothing,
            };
            match due {
                Due::Nothing => {}
                Due::Retry => {
                    if let Some(session) = self.sessions.get_mut(&id) {
                        session.reconnects = session.reconnects.saturating_add(1);
                    }
                    self.enqueue(id);
                }
                Due::Timeout(cause) => self.fail(id, cause, fx),
                Due::Live => self.tick_live(id, pass, fx),
                Due::Strand => self.strand(id),
            }
        }
    }

    fn strand(&mut self, id: SessionId) {
        let Some(session) = self.sessions.get_mut(&id) else {
            return;
        };
        if let Phase::Closing {
            retired, op, after, ..
        } = session.phase
        {
            session.phase = Phase::Stuck { retired, op, after };
        }
    }

    fn refresh_recovery(&mut self) {
        let stuck = self.stuck();
        if stuck >= MAX_STUCK {
            self.recovery = true;
        } else if stuck < MAX_STUCK / 2 {
            self.recovery = false;
        }
    }

    fn stuck(&self) -> usize {
        self.sessions
            .values()
            .filter(|session| matches!(session.phase, Phase::Stuck { .. }))
            .count()
    }

    fn tick_live(&mut self, id: SessionId, pass: Pass, fx: &mut Vec<Effect>) {
        let now = self.now;
        let reconcile = self.reconciles_budget();
        let Some(session) = self.sessions.get_mut(&id) else {
            return;
        };
        let Phase::Live(live) = &mut session.phase else {
            return;
        };
        let generation = live.attempt.generation;
        if live
            .health_due
            .is_some_and(|deadline| pass.reached(deadline, now))
        {
            let op = issue(&mut self.next_op);
            live.probe = Some(op);
            live.health_due = later(now, HEALTH_INTERVAL);
            fx.push(Effect::ProbeHealth(Target {
                session: id,
                generation,
                op,
            }));
        }
        expire_budget_if_due(&mut self.next_op, id, generation, live, now, reconcile, fx);
        if reconcile
            && live
                .budget_retry_due
                .is_some_and(|deadline| pass.reached(deadline, now))
        {
            live.budget_retry_due = None;
            let target_skip = live.budget.target_skip_frame();
            if !live.budget.is_pending()
                && live.budget.applied_skip_frame() != Some(target_skip)
                && let Some(request) = live.budget.set_skip_frame(now, target_skip)
            {
                emit_budget_request(&mut self.next_op, id, generation, live, request, fx);
            }
        }
    }

    fn pending_opens(&self) -> u32 {
        let count = self
            .sessions
            .values()
            .filter(|session| session.is_pending_open())
            .count();
        u32::try_from(count).unwrap_or(u32::MAX)
    }

    fn publish(&mut self) -> Option<EngineState> {
        let state = self.state();
        if state == self.published {
            return None;
        }
        self.published = state.clone();
        Some(state)
    }
}

fn later(now: Millis, delay: Millis) -> Option<Millis> {
    now.get().checked_add(delay.get()).map(Millis::new)
}

fn budget_retry_delay(step: u8) -> Millis {
    let shift = u32::from(step.min(3));
    Millis::new(BUDGET_BACKOFF_BASE.get().saturating_mul(1u64 << shift)).min(BUDGET_BACKOFF_CAP)
}

fn schedule_budget_retry(live: &mut Live, now: Millis) {
    let delay = budget_retry_delay(live.budget_backoff);
    live.budget_backoff = live.budget_backoff.saturating_add(1).min(3);
    live.budget_retry_due = later(now, delay);
}

fn emit_budget_request(
    next_op: &mut u64,
    id: SessionId,
    generation: Generation,
    live: &mut Live,
    request: ApplyRequest,
    fx: &mut Vec<Effect>,
) {
    live.budget_retry_due = None;
    let op = issue(next_op);
    live.budget_op = Some((op, request.token, request.value));
    fx.push(Effect::SetDecodeBudget(
        Target {
            session: id,
            generation,
            op,
        },
        request.value,
    ));
}

fn expire_budget_if_due(
    next_op: &mut u64,
    id: SessionId,
    generation: Generation,
    live: &mut Live,
    now: Millis,
    reconcile: bool,
    fx: &mut Vec<Effect>,
) {
    if !live
        .budget
        .next_deadline()
        .is_some_and(|deadline| deadline <= now)
    {
        return;
    }
    if let Some((old_op, _, old_value)) = live.budget_op.take() {
        record_expired_budget_op(&mut live.budget_expired_ops, old_op, old_value);
    }
    if let Some(request) = live.budget.tick(now) {
        emit_budget_request(next_op, id, generation, live, request, fx);
    } else if reconcile && live.budget.applied_skip_frame() != Some(live.budget.target_skip_frame())
    {
        schedule_budget_retry(live, now);
    }
}

fn record_expired_budget_op(expired: &mut Vec<(OpId, SkipFrame)>, op: OpId, value: SkipFrame) {
    if expired.len() >= MAX_EXPIRED_BUDGET_OPS {
        expired.remove(0);
    }
    expired.push((op, value));
}

fn discard_superseded(effects: &mut Vec<Effect>) {
    let closing: Vec<(SessionId, Generation)> = effects
        .iter()
        .filter_map(|effect| match effect {
            Effect::Close(target) => Some((target.session, target.generation)),
            _ => None,
        })
        .collect();
    if closing.is_empty() {
        return;
    }
    effects.retain(|effect| match effect {
        Effect::SetDecodeBudget(target, _)
        | Effect::SetTextureSize(target, _)
        | Effect::ProbeHealth(target) => !closing.contains(&(target.session, target.generation)),
        Effect::Open(_) | Effect::Close(_) => true,
    });
}

fn issue(counter: &mut u64) -> OpId {
    let op = OpId::new(*counter);
    *counter = counter.saturating_add(1);
    op
}

fn larger(current: Option<(u32, u32)>, candidate: Option<(u32, u32)>) -> Option<(u32, u32)> {
    match (current, candidate) {
        (Some((w1, h1)), Some((w2, h2))) => Some((w1.max(w2), h1.max(h2))),
        (a, b) => a.or(b),
    }
}

fn layout_needs_warmup(previous: Option<&Layout>, next: &Layout) -> bool {
    let Some(previous) = previous else {
        return true;
    };
    if previous.settings.resource_mode != next.settings.resource_mode
        || previous.settings.default_stream_mode != next.settings.default_stream_mode
        || previous.settings.simple_mode != next.settings.simple_mode
        || previous.settings.manual_stream != next.settings.manual_stream
    {
        return true;
    }
    let visible = |layout: &Layout| -> BTreeSet<SourceId> {
        layout
            .slots
            .iter()
            .filter(|slot| slot.visible)
            .map(|slot| slot.source)
            .collect()
    };
    visible(previous) != visible(next)
}

fn texture_change(
    live: &mut Live,
    render_box: Option<(u32, u32)>,
    hidden_reduced: bool,
) -> Option<Option<RenderSize>> {
    let Some((box_width, box_height)) = render_box else {
        if live.hidden_texture_reduced && live.texture.is_some() {
            live.texture = None;
            live.hidden_texture_reduced = false;
            return Some(None);
        }
        return None;
    };
    let (video_width, video_height) = live.video;
    let target = RenderSize::fit(
        video_width,
        video_height,
        f64::from(box_width),
        f64::from(box_height),
    )
    .unwrap_or(None);
    if target == live.texture {
        if !hidden_reduced {
            live.hidden_texture_reduced = false;
        }
        return None;
    }
    if let Some(size) = target
        && size.close_to(live.texture)
    {
        if !hidden_reduced {
            live.hidden_texture_reduced = false;
        }
        return None;
    }
    live.texture = target;
    live.hidden_texture_reduced = hidden_reduced && target.is_some();
    Some(target)
}
