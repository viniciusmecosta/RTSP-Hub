use crate::clock::Millis;

pub const APPLY_TIMEOUT: Millis = Millis::new(750);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SkipFrame {
    NonRef,
    NonKey,
    Default,
}

impl SkipFrame {
    pub const fn as_property_value(self) -> &'static str {
        match self {
            Self::NonRef => "nonref",
            Self::NonKey => "nonkey",
            Self::Default => "default",
        }
    }

    const fn for_background(background: bool) -> Self {
        if background {
            Self::NonRef
        } else {
            Self::Default
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct ApplyToken(u64);

impl ApplyToken {
    pub const fn get(self) -> u64 {
        self.0
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ApplyRequest {
    pub token: ApplyToken,
    pub value: SkipFrame,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ApplyOutcome {
    Applied,
    Failed,
}

#[derive(Debug, Clone, Copy)]
struct InFlight {
    token: ApplyToken,
    target: SkipFrame,
    deadline: Millis,
}

#[derive(Debug, Clone)]
pub struct DecodeBudget {
    target: SkipFrame,
    applied: Option<SkipFrame>,
    disposed: bool,
    latest: Millis,
    next_token: u64,
    in_flight: Option<InFlight>,
    waiting: Option<SkipFrame>,
}

impl Default for DecodeBudget {
    fn default() -> Self {
        Self::new()
    }
}

impl DecodeBudget {
    pub const fn new() -> Self {
        Self {
            target: SkipFrame::Default,
            applied: None,
            disposed: false,
            latest: Millis::ZERO,
            next_token: 1,
            in_flight: None,
            waiting: None,
        }
    }

    pub fn applied_background(&self) -> Option<bool> {
        self.applied.map(|value| value != SkipFrame::Default)
    }

    pub fn applied_skip_frame(&self) -> Option<SkipFrame> {
        self.applied
    }

    pub const fn target_skip_frame(&self) -> SkipFrame {
        self.target
    }

    pub fn is_pending(&self) -> bool {
        self.in_flight.is_some() || self.waiting.is_some()
    }

    pub fn next_deadline(&self) -> Option<Millis> {
        self.in_flight.map(|flight| flight.deadline)
    }

    pub fn set_background(&mut self, now: Millis, background: bool) -> Option<ApplyRequest> {
        self.set_skip_frame(now, SkipFrame::for_background(background))
    }

    pub fn set_skip_frame(&mut self, now: Millis, target: SkipFrame) -> Option<ApplyRequest> {
        if self.disposed {
            return None;
        }
        let now = self.observe(now);
        let started = self.expire(now);
        if self.target == target && (self.is_pending() || self.applied == Some(target)) {
            return started;
        }
        self.target = target;
        self.waiting = Some(target);
        if self.in_flight.is_some() {
            return started;
        }
        self.start_waiting(now)
    }

    pub fn tick(&mut self, now: Millis) -> Option<ApplyRequest> {
        let now = self.observe(now);
        self.expire(now)
    }

    pub fn complete(
        &mut self,
        now: Millis,
        token: ApplyToken,
        outcome: ApplyOutcome,
    ) -> Option<ApplyRequest> {
        let now = self.observe(now);
        let started = self.expire(now);
        let Some(flight) = self.in_flight.filter(|flight| flight.token == token) else {
            return started;
        };
        self.in_flight = None;
        if outcome == ApplyOutcome::Applied && !self.disposed {
            self.applied = Some(flight.target);
        }
        self.start_waiting(now)
    }

    pub fn note_late_applied(&mut self, now: Millis, value: SkipFrame) -> Option<ApplyRequest> {
        if self.disposed {
            return None;
        }
        let now = self.observe(now);
        let started = self.expire(now);
        self.applied = Some(value);
        if self.target == value && self.waiting.is_none() {
            if self.in_flight.is_some_and(|flight| flight.target == value) {
                self.in_flight = None;
            }
            return started;
        }
        if self.in_flight.is_none() && self.waiting.is_none() && self.target != value {
            self.waiting = Some(self.target);
            return self.start_waiting(now);
        }
        started
    }

    pub fn dispose(&mut self) {
        self.disposed = true;
        self.waiting = None;
    }

    fn observe(&mut self, now: Millis) -> Millis {
        self.latest = self.latest.max(now);
        self.latest
    }

    fn expire(&mut self, now: Millis) -> Option<ApplyRequest> {
        let flight = self.in_flight?;
        if now < flight.deadline {
            return None;
        }
        self.in_flight = None;
        self.start_waiting(now)
    }

    fn start_waiting(&mut self, now: Millis) -> Option<ApplyRequest> {
        let target = self.waiting.take()?;
        if self.disposed || self.applied == Some(target) {
            return None;
        }
        let token = ApplyToken(self.next_token);
        self.next_token = self.next_token.wrapping_add(1).max(1);
        self.in_flight = Some(InFlight {
            token,
            target,
            deadline: now.saturating_add(APPLY_TIMEOUT),
        });
        Some(ApplyRequest {
            token,
            value: target,
        })
    }
}
