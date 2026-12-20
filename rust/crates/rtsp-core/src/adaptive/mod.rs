use crate::clock::{Clock, Millis};

pub const WINDOW_DURATION: Millis = Millis::new(5_000);
pub const WARMUP_DURATION: Millis = Millis::new(5_000);
pub const MIN_CHANGE_INTERVAL: Millis = Millis::new(30_000);
pub const RECOVERY_STABLE_DURATION: Millis = Millis::new(60_000);
pub const RESTORE_SPACING: Millis = Millis::new(2_000);
pub const PRESSURE_WINDOWS: u32 = 3;
pub const RECOVERY_WINDOWS: u32 = 12;
pub const MAX_QUEUE_SAMPLES_PER_WINDOW: usize = 256;

const DROP_HIGH_PERCENT: u128 = 3;
const DROP_LOW_PERCENT: u128 = 1;
const QUEUE_HIGH_FACTOR: u128 = 2;
const QUEUE_LOW_FACTOR: u128 = 1;

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Default)]
pub enum AdaptiveStep {
    #[default]
    None,
    DeferAndSpace,
    ReduceHidden,
    PreferSubStream,
    SuggestSmallerPage,
}

impl AdaptiveStep {
    pub const fn level(self) -> u8 {
        match self {
            Self::None => 0,
            Self::DeferAndSpace => 1,
            Self::ReduceHidden => 2,
            Self::PreferSubStream => 3,
            Self::SuggestSmallerPage => 4,
        }
    }

    pub const fn next(self) -> Self {
        match self {
            Self::None => Self::DeferAndSpace,
            Self::DeferAndSpace => Self::ReduceHidden,
            Self::ReduceHidden => Self::PreferSubStream,
            Self::PreferSubStream => Self::SuggestSmallerPage,
            Self::SuggestSmallerPage => Self::SuggestSmallerPage,
        }
    }

    pub const fn prev(self) -> Self {
        match self {
            Self::None => Self::None,
            Self::DeferAndSpace => Self::None,
            Self::ReduceHidden => Self::DeferAndSpace,
            Self::PreferSubStream => Self::ReduceHidden,
            Self::SuggestSmallerPage => Self::PreferSubStream,
        }
    }

    pub const fn defers_thumbnails(self) -> bool {
        self.level() >= Self::DeferAndSpace.level()
    }

    pub const fn spaces_opens(self) -> bool {
        self.level() >= Self::DeferAndSpace.level()
    }

    pub const fn reduces_hidden(self) -> bool {
        self.level() >= Self::ReduceHidden.level()
    }

    pub const fn prefers_sub_stream(self) -> bool {
        self.level() >= Self::PreferSubStream.level()
    }

    pub const fn suggests_smaller_page(self) -> bool {
        self.level() >= Self::SuggestSmallerPage.level()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub enum AdaptiveReason {
    #[default]
    None,
    FrameDrops,
    RenderQueue,
    FrameDropsAndRenderQueue,
}

impl AdaptiveReason {
    const fn from_flags(drops: bool, queue: bool) -> Self {
        match (drops, queue) {
            (true, true) => Self::FrameDropsAndRenderQueue,
            (true, false) => Self::FrameDrops,
            (false, true) => Self::RenderQueue,
            (false, false) => Self::None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct AdaptiveState {
    pub enabled: bool,
    pub step: AdaptiveStep,
    pub reason: AdaptiveReason,
    pub suggested_page_size: Option<u32>,
}

impl AdaptiveState {
    pub const fn disabled() -> Self {
        Self {
            enabled: false,
            step: AdaptiveStep::None,
            reason: AdaptiveReason::None,
            suggested_page_size: None,
        }
    }

    pub const fn is_default(self) -> bool {
        !self.enabled
            && matches!(self.step, AdaptiveStep::None)
            && matches!(self.reason, AdaptiveReason::None)
            && self.suggested_page_size.is_none()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct AdaptiveSample {
    pub dropped_frames: Option<u32>,
    pub total_frames: Option<u32>,
    pub intentional_drops: bool,
    pub render_queue_p95_us: Option<u64>,
    pub frame_interval_us: Option<u64>,
    pub network_issue: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum SignalBand {
    Unavailable,
    Low,
    Mid,
    High,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum WindowAssessment {
    NoData,
    Stable,
    Neutral,
    Pressure { drops: bool, queue: bool },
}

#[derive(Debug, Clone, Default)]
struct WindowAccumulator {
    dropped_frames: u64,
    total_frames: u64,
    queue_readings: Vec<(u64, u64)>,
}

impl WindowAccumulator {
    fn is_empty(&self) -> bool {
        self.total_frames == 0 && self.queue_readings.is_empty()
    }

    fn clear(&mut self) {
        self.dropped_frames = 0;
        self.total_frames = 0;
        self.queue_readings.clear();
    }

    fn record(&mut self, sample: AdaptiveSample) {
        if sample.network_issue {
            return;
        }
        if !sample.intentional_drops
            && let (Some(dropped), Some(total)) = (sample.dropped_frames, sample.total_frames)
            && total > 0
        {
            self.dropped_frames = self.dropped_frames.saturating_add(u64::from(dropped));
            self.total_frames = self.total_frames.saturating_add(u64::from(total));
        }
        if let (Some(queue_us), Some(interval_us)) =
            (sample.render_queue_p95_us, sample.frame_interval_us)
            && interval_us > 0
            && self.queue_readings.len() < MAX_QUEUE_SAMPLES_PER_WINDOW
        {
            self.queue_readings.push((queue_us, interval_us));
        }
    }

    fn assess(&mut self) -> WindowAssessment {
        let drops_band = if self.total_frames == 0 {
            SignalBand::Unavailable
        } else {
            let dropped = u128::from(self.dropped_frames);
            let total = u128::from(self.total_frames);
            if dropped * 100 > total * DROP_HIGH_PERCENT {
                SignalBand::High
            } else if dropped * 100 < total * DROP_LOW_PERCENT {
                SignalBand::Low
            } else {
                SignalBand::Mid
            }
        };

        let queue_band = if self.queue_readings.is_empty() {
            SignalBand::Unavailable
        } else {
            self.queue_readings.sort_by(|left, right| {
                let lhs = u128::from(left.0) * u128::from(right.1);
                let rhs = u128::from(right.0) * u128::from(left.1);
                lhs.cmp(&rhs)
                    .then_with(|| left.0.cmp(&right.0))
                    .then_with(|| left.1.cmp(&right.1))
            });
            let len = self.queue_readings.len();
            let index = (95 * len).div_ceil(100).saturating_sub(1).min(len - 1);
            let (queue_us, interval_us) = self.queue_readings[index];
            let queue = u128::from(queue_us);
            let interval = u128::from(interval_us);
            if queue > interval * QUEUE_HIGH_FACTOR {
                SignalBand::High
            } else if queue < interval * QUEUE_LOW_FACTOR {
                SignalBand::Low
            } else {
                SignalBand::Mid
            }
        };

        self.clear();

        let high_drops = drops_band == SignalBand::High;
        let high_queue = queue_band == SignalBand::High;
        if high_drops || high_queue {
            return WindowAssessment::Pressure {
                drops: high_drops,
                queue: high_queue,
            };
        }
        if drops_band == SignalBand::Unavailable && queue_band == SignalBand::Unavailable {
            return WindowAssessment::NoData;
        }
        let drops_ok = matches!(drops_band, SignalBand::Low | SignalBand::Unavailable);
        let queue_ok = matches!(queue_band, SignalBand::Low | SignalBand::Unavailable);
        if drops_ok && queue_ok {
            WindowAssessment::Stable
        } else {
            WindowAssessment::Neutral
        }
    }
}

pub const fn suggested_page_size(visible_cameras: u32) -> Option<u32> {
    match visible_cameras {
        0..=1 => None,
        2 => Some(1),
        3..=4 => Some(2),
        5..=6 => Some(4),
        7..=9 => Some(6),
        10..=16 => Some(9),
        _ => Some(16),
    }
}

#[derive(Debug, Clone)]
pub struct AdaptiveController {
    enabled: bool,
    paused: bool,
    step: AdaptiveStep,
    reason: AdaptiveReason,
    latest: Millis,
    warmup_until: Option<Millis>,
    window_start: Option<Millis>,
    window: WindowAccumulator,
    pressure_streak: u32,
    streak_drops: bool,
    streak_queue: bool,
    stable_windows: u32,
    last_change: Option<Millis>,
}

impl AdaptiveController {
    pub fn new(enabled: bool) -> Self {
        Self {
            enabled,
            paused: false,
            step: AdaptiveStep::None,
            reason: AdaptiveReason::None,
            latest: Millis::ZERO,
            warmup_until: None,
            window_start: None,
            window: WindowAccumulator::default(),
            pressure_streak: 0,
            streak_drops: false,
            streak_queue: false,
            stable_windows: 0,
            last_change: None,
        }
    }

    pub fn started_at(enabled: bool, now: Millis) -> Self {
        let mut controller = Self::new(enabled);
        if enabled {
            controller.begin_warmup(now);
        }
        controller
    }

    pub const fn enabled(&self) -> bool {
        self.enabled
    }

    pub const fn step(&self) -> AdaptiveStep {
        self.step
    }

    pub const fn reason(&self) -> AdaptiveReason {
        self.reason
    }

    pub const fn defers_thumbnails(&self) -> bool {
        self.enabled && self.step.defers_thumbnails()
    }

    pub const fn spaces_opens(&self) -> bool {
        self.enabled && self.step.spaces_opens()
    }

    pub const fn reduces_hidden(&self) -> bool {
        self.enabled && self.step.reduces_hidden()
    }

    pub const fn prefers_sub_stream(&self) -> bool {
        self.enabled && self.step.prefers_sub_stream()
    }

    pub const fn state(&self, visible_cameras: u32) -> AdaptiveState {
        if !self.enabled {
            return AdaptiveState::disabled();
        }
        AdaptiveState {
            enabled: true,
            step: self.step,
            reason: self.reason,
            suggested_page_size: if self.step.suggests_smaller_page() {
                suggested_page_size(visible_cameras)
            } else {
                None
            },
        }
    }

    pub fn next_due(&self) -> Option<Millis> {
        if !self.enabled || self.paused || self.window.is_empty() {
            return None;
        }
        self.window_start
            .and_then(|start| start.get().checked_add(WINDOW_DURATION.get()))
            .map(Millis::new)
    }

    pub fn set_enabled(&mut self, enabled: bool, now: Millis) -> bool {
        let now = self.observe(now);
        if self.enabled == enabled {
            return false;
        }
        self.enabled = enabled;
        self.reset_tracking();
        if enabled {
            self.begin_warmup(now);
        } else {
            self.step = AdaptiveStep::None;
            self.reason = AdaptiveReason::None;
            self.warmup_until = None;
            self.window_start = None;
            self.last_change = None;
        }
        true
    }

    pub fn set_paused(&mut self, paused: bool, now: Millis) {
        let now = self.observe(now);
        if self.paused == paused {
            return;
        }
        self.paused = paused;
        self.reset_tracking();
        if paused {
            self.warmup_until = None;
            self.window_start = None;
        } else if self.enabled {
            self.begin_warmup(now);
        }
    }

    pub fn begin_warmup(&mut self, now: Millis) {
        let now = self.observe(now);
        if !self.enabled || self.paused {
            return;
        }
        self.reset_tracking();
        let until = now.saturating_add(WARMUP_DURATION);
        self.warmup_until = Some(until);
        self.window_start = Some(until);
    }

    pub fn record_with_clock(&mut self, clock: &impl Clock, sample: AdaptiveSample) -> bool {
        self.record(clock.now(), sample)
    }

    pub fn advance_with_clock(&mut self, clock: &impl Clock) -> bool {
        self.advance(clock.now())
    }

    pub fn record(&mut self, now: Millis, sample: AdaptiveSample) -> bool {
        let now = self.observe(now);
        if !self.enabled || self.paused {
            return false;
        }
        if self.warmup_until.is_none() {
            self.begin_warmup(now);
            return false;
        }
        if self.in_warmup(now) {
            return false;
        }
        let changed = self.catch_up_before_record(now);
        self.window.record(sample);
        changed
    }

    pub fn advance(&mut self, now: Millis) -> bool {
        let now = self.observe(now);
        if !self.enabled || self.paused || self.in_warmup(now) {
            return false;
        }
        let Some(start) = self.window_start else {
            return false;
        };
        let window_ms = WINDOW_DURATION.get();
        let end = start.saturating_add(WINDOW_DURATION);
        if now < end {
            return false;
        }
        let mut changed = false;
        if !self.window.is_empty() {
            let assessment = self.window.assess();
            changed = self.apply_assessment(end, assessment);
        } else {
            self.reset_streaks();
        }
        let remaining = now.get().saturating_sub(end.get());
        if remaining >= window_ms {
            self.reset_streaks();
            let extra_windows = remaining / window_ms;
            self.window_start = Some(Millis::new(
                end.get()
                    .saturating_add(extra_windows.saturating_mul(window_ms)),
            ));
        } else {
            self.window_start = Some(end);
        }
        changed
    }

    fn catch_up_before_record(&mut self, now: Millis) -> bool {
        let Some(start) = self.window_start else {
            self.window_start = Some(now);
            return false;
        };
        let window_ms = WINDOW_DURATION.get();
        let end = start.saturating_add(WINDOW_DURATION);
        if now <= end {
            return false;
        }
        let mut changed = false;
        if !self.window.is_empty() {
            let assessment = self.window.assess();
            changed = self.apply_assessment(end, assessment);
        } else {
            self.reset_streaks();
        }
        let past_end = now.get().saturating_sub(end.get());
        let skipped_empty = past_end.saturating_sub(1) / window_ms;
        if skipped_empty > 0 {
            self.reset_streaks();
        }
        self.window_start = Some(Millis::new(
            end.get()
                .saturating_add(skipped_empty.saturating_mul(window_ms)),
        ));
        changed
    }

    fn apply_assessment(&mut self, at: Millis, assessment: WindowAssessment) -> bool {
        match assessment {
            WindowAssessment::NoData | WindowAssessment::Neutral => {
                self.reset_streaks();
                false
            }
            WindowAssessment::Pressure { drops, queue } => {
                self.stable_windows = 0;
                self.pressure_streak = self.pressure_streak.saturating_add(1);
                self.streak_drops |= drops;
                self.streak_queue |= queue;
                if self.pressure_streak >= PRESSURE_WINDOWS
                    && self.cooldown_elapsed(at)
                    && self.step < AdaptiveStep::SuggestSmallerPage
                {
                    self.step = self.step.next();
                    self.reason = AdaptiveReason::from_flags(self.streak_drops, self.streak_queue);
                    self.last_change = Some(at);
                    self.reset_streaks();
                    return true;
                }
                false
            }
            WindowAssessment::Stable => {
                self.pressure_streak = 0;
                self.streak_drops = false;
                self.streak_queue = false;
                if self.step == AdaptiveStep::None {
                    self.stable_windows = 0;
                    return false;
                }
                self.stable_windows = self.stable_windows.saturating_add(1);
                if self.stable_windows >= RECOVERY_WINDOWS && self.cooldown_elapsed(at) {
                    self.step = self.step.prev();
                    if self.step == AdaptiveStep::None {
                        self.reason = AdaptiveReason::None;
                    }
                    self.last_change = Some(at);
                    self.stable_windows = 0;
                    return true;
                }
                false
            }
        }
    }

    fn cooldown_elapsed(&self, now: Millis) -> bool {
        self.last_change
            .is_none_or(|last| now.saturating_elapsed_since(last) >= MIN_CHANGE_INTERVAL)
    }

    fn in_warmup(&self, now: Millis) -> bool {
        self.warmup_until.is_some_and(|until| now < until)
    }

    fn observe(&mut self, now: Millis) -> Millis {
        self.latest = self.latest.max(now);
        self.latest
    }

    fn reset_tracking(&mut self) {
        self.window.clear();
        self.reset_streaks();
    }

    fn reset_streaks(&mut self) {
        self.pressure_streak = 0;
        self.streak_drops = false;
        self.streak_queue = false;
        self.stable_windows = 0;
    }
}
