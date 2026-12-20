mod error;
mod types;

use std::collections::BTreeMap;

pub use error::EngineError;
pub use types::{
    Batch, DEFAULT_CLOSE_TIMEOUT, DEFAULT_FIRST_FRAME_TIMEOUT, DEFAULT_OPEN_TIMEOUT,
    ENGINE_VERSION, Effect, EffectError, EffectOutcome, EngineConfig, EngineState, EngineStats,
    FrameInfo, Input, Layout, LayoutSettings, MAX_EVENTS, MAX_PUBLISHED, MAX_SLOTS, MAX_STUCK,
    OpenCommand, OpenOptions, Sample, SlotSpec, StepOutput, Target,
};

use crate::clock::Millis;
use crate::ids::{Generation, SessionId};
use crate::policy::{
    AdmissionProfile, ApplyOutcome, DecodeBudget, DefaultStreamMode, FailureKind, LatencyGuard,
    PlaybackHealth, RenderSize, bytes_for, delay_for, upgrades_focused_stream, use_main_stream,
};
use crate::scheduler::{
    Admissions, HEALTH_INTERVAL, JitterSource, PriorityKey, aging_limit, earliest, open_cap,
};
use crate::session::{
    AfterClose, Attempt, FailureCause, Intent, Live, OpId, Opening, Phase, Session, SourceId,
};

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
        self.sessions.values().map(Session::deadline).fold(
            self.admissions
                .next_wakeup(self.admitting() && self.admissible().is_some()),
            earliest,
        )
    }

    pub fn state(&self) -> EngineState {
        let mut published: Vec<&Session> = self.sessions.values().collect();
        if published.len() > MAX_PUBLISHED {
            published.sort_by_key(|session| (Prominence::of(session), session.id));
            published.truncate(MAX_PUBLISHED);
            published.sort_by_key(|session| session.id);
        }
        let sessions = published
            .into_iter()
            .map(|session| session.view(self.desired(session), self.active))
            .collect();
        EngineState {
            sessions,
            pending_opens: self.pending_opens(),
            recovery: self.recovery,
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
                self.reconcile_all(fx);
            }
            Input::Resize {
                slot,
                width,
                height,
            } => self.resize(slot, width, height, fx),
            Input::Opened(target) => self.opened(target),
            Input::FirstFrame(target, frame) => self.first_frame(target, frame, fx),
            Input::Sample(target, sample) => self.sample(target, sample, fx),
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
        self.refresh_intents();
        self.reconcile_all(fx);
        self.admissions.configure(self.now, profile);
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
                let stream = use_main_stream(
                    settings.resource_mode,
                    default_mode,
                    manual,
                    settings.simple_mode && focused,
                    slot.has_sub_stream,
                    upgrade,
                );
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
        let intent = session.intent;
        let step = match &session.phase {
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
                if desired {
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

    fn admissible(&self) -> Option<SessionId> {
        if !self.config.open_cap {
            return self.best_queued(|_| true);
        }
        let cap = open_cap(self.admissions.profile());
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
        let retry_room = retrying + 1 < cap;
        self.best_queued(|session| retry_room || !session.is_retrying())
    }

    fn best_queued(&self, eligible: impl Fn(&Session) -> bool) -> Option<SessionId> {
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
            health_due: later(now, HEALTH_INTERVAL),
            probe: None,
            health,
            latency: LatencyGuard::standard(),
            budget: DecodeBudget::new(),
            budget_op: None,
            texture: None,
        }));
        session.failures = 0;
        session.last_cause = None;
        self.adjust_live(target.session, fx);
    }

    fn adjust_live(&mut self, id: SessionId, fx: &mut Vec<Effect>) {
        let now = self.now;
        let sized = self.config.sized_textures;
        let Some(session) = self.sessions.get_mut(&id) else {
            return;
        };
        let intent = session.intent;
        let Phase::Live(live) = &mut session.phase else {
            return;
        };
        let generation = live.attempt.generation;
        if let Some(request) = live.budget.set_background(now, intent.background) {
            let op = issue(&mut self.next_op);
            live.budget_op = Some((op, request.token));
            fx.push(Effect::SetDecodeBudget(
                Target {
                    session: id,
                    generation,
                    op,
                },
                request.value,
            ));
        }
        if sized && let Some(size) = texture_change(live, intent.render_box) {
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
                match live.budget_op {
                    Some((op, token)) if op == target.op => {
                        live.budget_op = None;
                        let result = match outcome {
                            EffectOutcome::Applied => ApplyOutcome::Applied,
                            EffectOutcome::Failed(_) => ApplyOutcome::Failed,
                        };
                        if let Some(request) = live.budget.complete(now, token, result) {
                            let op = issue(&mut self.next_op);
                            live.budget_op = Some((op, request.token));
                            fx.push(Effect::SetDecodeBudget(
                                Target {
                                    session: target.session,
                                    generation: target.generation,
                                    op,
                                },
                                request.value,
                            ));
                        }
                    }
                    _ => {}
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
        let holds_open =
            after == AfterClose::Reconcile && matches!(session.phase, Phase::Opening(_));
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
        self.reconcile_all(fx);
        self.admissions.dispose(self.now);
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
        let budget_due = live
            .budget
            .next_deadline()
            .is_some_and(|deadline| pass.reached(deadline, now));
        if budget_due && let Some(request) = live.budget.tick(now) {
            let op = issue(&mut self.next_op);
            live.budget_op = Some((op, request.token));
            fx.push(Effect::SetDecodeBudget(
                Target {
                    session: id,
                    generation,
                    op,
                },
                request.value,
            ));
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

fn texture_change(live: &mut Live, render_box: Option<(u32, u32)>) -> Option<Option<RenderSize>> {
    let (box_width, box_height) = render_box?;
    let (video_width, video_height) = live.video;
    let target = RenderSize::fit(
        video_width,
        video_height,
        f64::from(box_width),
        f64::from(box_height),
    )
    .unwrap_or(None);
    if target == live.texture {
        return None;
    }
    if let Some(size) = target
        && size.close_to(live.texture)
    {
        return None;
    }
    live.texture = target;
    Some(target)
}
