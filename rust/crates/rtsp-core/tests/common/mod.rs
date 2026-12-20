#![allow(dead_code, unused_imports)]

pub use std::collections::{BTreeMap, BTreeSet};

pub use rtsp_core::{
    AdaptiveController, AdaptiveReason, AdaptiveSample, AdaptiveState, AdaptiveStep,
    AdmissionProfile, Batch, Clock, DEFAULT_CLOSE_TIMEOUT, DefaultStreamMode, ENGINE_VERSION,
    Effect, EffectError, EffectOutcome, Engine, EngineConfig, EngineError, EngineState,
    FailureCause, FailureKind, FrameInfo, Generation, HEALTH_INTERVAL, HealthSignals, Input,
    Layout, LayoutSettings, MAX_PUBLISHED, MAX_STUCK, MIN_CHANGE_INTERVAL, MetricsSample, Millis,
    OpId, OpenCommand, RECOVERY_STABLE_DURATION, RESTORE_SPACING, RenderSize, ResourceMode, Sample,
    SessionId, SessionStatus, SessionView, SkipFrame, SlotSpec, SourceId, StreamKind, Target,
    WARMUP_DURATION, WINDOW_DURATION, suggested_page_size,
};

pub const EPOCH: u64 = 7;

#[derive(Clone, Copy)]
pub enum Reply {
    Live,
    Fail(FailureKind),
    Silent,
}

pub struct Harness {
    pub engine: Engine,
    pub sequence: u64,
    pub now: u64,
    pub log: Vec<(u64, Effect)>,
    pub last: Vec<Effect>,
    pub peak_in_flight: usize,
}

impl Harness {
    pub fn new(config: EngineConfig) -> Self {
        Self {
            engine: Engine::new(config).expect("valid config"),
            sequence: 0,
            now: 0,
            log: Vec::new(),
            last: Vec::new(),
            peak_in_flight: 0,
        }
    }

    pub fn standard() -> Self {
        Self::new(EngineConfig::new(EPOCH))
    }

    pub fn batch(&self, now: u64, events: Vec<Input>) -> Batch {
        Batch {
            version: ENGINE_VERSION,
            epoch: EPOCH,
            sequence: self.sequence + 1,
            now: Millis::new(now),
            events,
        }
    }

    pub fn send(&mut self, now: u64, events: Vec<Input>) -> Vec<Effect> {
        let batch = self.batch(now, events);
        let output = self.engine.step(batch).expect("valid batch");
        self.sequence += 1;
        self.now = now;
        self.peak_in_flight = self.peak_in_flight.max(self.engine.stats().opens_in_flight);
        self.log
            .extend(output.effects.iter().map(|effect| (now, *effect)));
        self.last.clone_from(&output.effects);
        output.effects
    }

    pub fn now(&mut self, events: Vec<Input>) -> Vec<Effect> {
        self.send(self.now, events)
    }

    pub fn advance_to(&mut self, target: u64) -> Vec<Effect> {
        let mut effects = Vec::new();
        for _ in 0..10_000 {
            match self.engine.next_due() {
                Some(due) if due.get() <= target => {
                    assert!(due.get() > self.now, "deadline must be in the future");
                    effects.extend(self.send(due.get(), vec![Input::Tick]));
                }
                _ => break,
            }
        }
        if self.now < target {
            effects.extend(self.send(target, vec![Input::Tick]));
        }
        effects
    }

    pub fn pump(
        &mut self,
        until: u64,
        reply: impl Fn(&OpenCommand) -> Reply,
    ) -> Vec<(u64, Effect)> {
        let start = self.log.len();
        let mut pending: Vec<Effect> = self.last.clone();
        for _ in 0..100_000 {
            let events: Vec<Input> = pending
                .drain(..)
                .flat_map(|effect| respond(effect, self.now, &reply))
                .collect();
            if !events.is_empty() {
                for chunk in events.chunks(32) {
                    pending.extend(self.now(chunk.to_vec()));
                }
                continue;
            }
            match self.engine.next_due() {
                Some(due) if due.get() <= until => {
                    pending.extend(self.send(due.get(), vec![Input::Tick]));
                }
                _ if self.now < until => pending.extend(self.send(until, vec![Input::Tick])),
                _ => break,
            }
        }
        self.log[start..].to_vec()
    }

    pub fn state(&self) -> EngineState {
        self.engine.state()
    }

    pub fn view(&self, raw: u64) -> SessionView {
        self.state()
            .sessions
            .into_iter()
            .find(|view| view.source == source(raw))
            .expect("session for source")
    }
}

pub fn respond(effect: Effect, now: u64, reply: &impl Fn(&OpenCommand) -> Reply) -> Vec<Input> {
    match effect {
        Effect::Open(open) => match reply(&open) {
            Reply::Live => vec![
                Input::Opened(open.target),
                Input::FirstFrame(open.target, frame()),
            ],
            Reply::Fail(kind) => vec![Input::Failure(open.target, kind)],
            Reply::Silent => Vec::new(),
        },
        Effect::Close(target) => vec![Input::Closed(target)],
        Effect::SetDecodeBudget(target, _) => {
            vec![Input::EffectResult(target, EffectOutcome::Applied)]
        }
        Effect::ProbeHealth(target) => vec![Input::Sample(target, healthy(now))],
        Effect::SetTextureSize(_, _) => Vec::new(),
    }
}

pub fn healthy(now: u64) -> Sample {
    Sample {
        position_ms: Some(now as i64),
        signals: HealthSignals {
            playing: true,
            buffering: false,
            video_pts: Some(now as f64 / 1000.0),
            input_bytes_per_second: Some(10_000.0),
            end_of_stream: false,
        },
        buffered_seconds: Some(0.2),
    }
}

pub fn frozen() -> Sample {
    Sample {
        position_ms: Some(0),
        signals: HealthSignals {
            playing: false,
            buffering: false,
            video_pts: None,
            input_bytes_per_second: None,
            end_of_stream: false,
        },
        buffered_seconds: None,
    }
}

pub fn source(raw: u64) -> SourceId {
    SourceId::new(raw)
}

pub fn slot(raw: u64) -> SlotSpec {
    SlotSpec {
        source: source(raw),
        visible: true,
        has_sub_stream: true,
        revision: 1,
    }
}

pub fn settings(profile: AdmissionProfile) -> LayoutSettings {
    LayoutSettings {
        profile,
        ..LayoutSettings::default()
    }
}

pub fn layout_with(
    page_revision: u64,
    settings: LayoutSettings,
    slots: Vec<SlotSpec>,
    focus: Option<u64>,
) -> Input {
    Input::ReplaceLayout(Layout {
        page_revision,
        settings,
        focus: focus.map(source),
        slots,
    })
}

pub fn layout(page_revision: u64, sources: &[u64], focus: Option<u64>) -> Input {
    layout_with(
        page_revision,
        LayoutSettings::default(),
        sources.iter().copied().map(slot).collect(),
        focus,
    )
}

pub fn frame() -> FrameInfo {
    FrameInfo {
        width: 1920,
        height: 1080,
        rect_width: 640,
        rect_height: 360,
    }
}

pub fn opens(effects: &[Effect]) -> Vec<OpenCommand> {
    effects
        .iter()
        .filter_map(|effect| match effect {
            Effect::Open(open) => Some(*open),
            _ => None,
        })
        .collect()
}

pub fn closes(effects: &[Effect]) -> Vec<Target> {
    effects
        .iter()
        .filter_map(|effect| match effect {
            Effect::Close(target) => Some(*target),
            _ => None,
        })
        .collect()
}

pub fn open_for(effects: &[Effect], raw: u64) -> OpenCommand {
    opens(effects)
        .into_iter()
        .find(|open| open.source == source(raw))
        .expect("open for source")
}

pub fn live(h: &mut Harness, open: &OpenCommand) -> Vec<Effect> {
    h.now(vec![
        Input::Opened(open.target),
        Input::FirstFrame(open.target, frame()),
    ])
}

pub fn ack_budgets(h: &mut Harness, effects: &[Effect]) -> Vec<Effect> {
    let events: Vec<Input> = effects
        .iter()
        .filter_map(|effect| match effect {
            Effect::SetDecodeBudget(target, _) => {
                Some(Input::EffectResult(*target, EffectOutcome::Applied))
            }
            _ => None,
        })
        .collect();
    if events.is_empty() {
        Vec::new()
    } else {
        h.now(events)
    }
}

pub fn started_live(raw: u64) -> (Harness, OpenCommand) {
    let mut h = Harness::standard();
    let effects = h.send(0, vec![layout(1, &[raw], None)]);
    let open = open_for(&effects, raw);
    let effects = live(&mut h, &open);
    ack_budgets(&mut h, &effects);
    (h, open)
}
