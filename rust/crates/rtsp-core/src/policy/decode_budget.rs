use crate::clock::Millis;

pub const APPLY_TIMEOUT: Millis = Millis::new(750);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SkipFrame {
    NonRef,
    Default,
}

impl SkipFrame {
    pub const fn as_property_value(self) -> &'static str {
        match self {
            Self::NonRef => "nonref",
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
    background: bool,
    deadline: Millis,
}

#[derive(Debug, Clone)]
pub struct DecodeBudget {
    background: bool,
    applied: Option<bool>,
    disposed: bool,
    latest: Millis,
    next_token: u64,
    in_flight: Option<InFlight>,
    waiting: Option<bool>,
}

impl Default for DecodeBudget {
    fn default() -> Self {
        Self::new()
    }
}

impl DecodeBudget {
    pub const fn new() -> Self {
        Self {
            background: false,
            applied: None,
            disposed: false,
            latest: Millis::ZERO,
            next_token: 1,
            in_flight: None,
            waiting: None,
        }
    }

    pub fn applied_background(&self) -> Option<bool> {
        self.applied
    }

    pub fn is_pending(&self) -> bool {
        self.in_flight.is_some() || self.waiting.is_some()
    }

    pub fn next_deadline(&self) -> Option<Millis> {
        self.in_flight.map(|flight| flight.deadline)
    }

    pub fn set_background(&mut self, now: Millis, background: bool) -> Option<ApplyRequest> {
        if self.disposed {
            return None;
        }
        let now = self.observe(now);
        let started = self.expire(now);
        if self.background == background && (self.is_pending() || self.applied == Some(background))
        {
            return started;
        }
        self.background = background;
        self.waiting = Some(background);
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
            self.applied = Some(flight.background);
        }
        self.start_waiting(now)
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
        let background = self.waiting.take()?;
        if self.disposed || self.applied == Some(background) {
            return None;
        }
        let token = ApplyToken(self.next_token);
        self.next_token = self.next_token.wrapping_add(1).max(1);
        self.in_flight = Some(InFlight {
            token,
            background,
            deadline: now.saturating_add(APPLY_TIMEOUT),
        });
        Some(ApplyRequest {
            token,
            value: SkipFrame::for_background(background),
        })
    }
}
