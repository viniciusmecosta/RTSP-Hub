use crate::clock::Millis;
use crate::policy::{
    AdmissionProfile, ConnectionCoordinator, CoordinatorConfig, CoordinatorEvent, Jitter, TicketId,
};

pub const HEALTH_INTERVAL: Millis = Millis::new(5_000);

pub const MIN_AGING_LIMIT: Millis = Millis::new(2_000);

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub(crate) struct PriorityKey {
    fresh: bool,
    fresh_retry: bool,
    unfocused: bool,
    requested_at: Millis,
    slot: u16,
}

impl PriorityKey {
    pub fn new(
        focused: bool,
        retrying: bool,
        requested_at: Millis,
        slot: u16,
        now: Millis,
        aging_limit: Millis,
    ) -> Self {
        let fresh = now.saturating_elapsed_since(requested_at) < aging_limit;
        Self {
            fresh,
            fresh_retry: fresh && retrying,
            unfocused: !focused,
            requested_at,
            slot,
        }
    }
}

pub(crate) const fn open_cap(profile: AdmissionProfile) -> usize {
    match profile {
        AdmissionProfile::Television | AdmissionProfile::Light => 2,
        AdmissionProfile::Standard => 3,
    }
}

pub(crate) fn aging_limit(spacing: Millis, visible_sources: usize) -> Millis {
    let sources = u64::try_from(visible_sources).unwrap_or(u64::MAX);
    Millis::new(spacing.get().saturating_mul(sources)).max(MIN_AGING_LIMIT)
}

#[derive(Debug, Clone)]
pub(crate) struct Admissions {
    coordinator: ConnectionCoordinator,
    profile: AdmissionProfile,
    spaced: bool,
    last_dispatch: Option<Millis>,
    waiting: Option<TicketId>,
}

impl Admissions {
    pub fn new(profile: AdmissionProfile) -> Self {
        Self {
            coordinator: ConnectionCoordinator::new(CoordinatorConfig::for_profile(profile)),
            profile,
            spaced: false,
            last_dispatch: None,
            waiting: None,
        }
    }

    pub fn configure_adaptive(&mut self, now: Millis, profile: AdmissionProfile, spaced: bool) {
        if self.profile == profile && self.spaced == spaced {
            return;
        }
        self.withdraw(now);
        self.profile = profile;
        self.spaced = spaced;
        self.coordinator
            .configure(now, coordinator_config(profile, spaced));
    }

    pub fn admit(&mut self, now: Millis) -> Option<TicketId> {
        if self.ready_at().is_some_and(|ready| ready > now) {
            return None;
        }
        let events = match self.waiting {
            Some(_) => self.coordinator.advance(now),
            None => {
                let admission = self.coordinator.request(now, 0);
                self.waiting = Some(admission.ticket.ok()?);
                admission.events
            }
        };
        let waiting = self.waiting?;
        let granted = events.contains(&CoordinatorEvent::Granted(waiting));
        if !granted {
            return None;
        }
        self.waiting = None;
        self.coordinator.release(now, waiting);
        self.last_dispatch = Some(now);
        Some(waiting)
    }

    pub fn withdraw(&mut self, now: Millis) {
        if let Some(ticket) = self.waiting.take() {
            self.coordinator.cancel(now, ticket);
        }
    }

    pub fn dispose(&mut self, now: Millis) {
        self.waiting = None;
        self.coordinator.dispose(now);
    }

    pub fn next_wakeup(&self, demand: bool) -> Option<Millis> {
        if !demand {
            return None;
        }
        let coordinator = self.waiting.and_then(|_| self.coordinator.next_wakeup());
        match (self.ready_at(), coordinator) {
            (Some(a), Some(b)) => Some(a.max(b)),
            (a, b) => a.or(b),
        }
    }

    pub fn queued(&self) -> usize {
        self.coordinator.queued_connections()
    }

    pub fn active(&self) -> usize {
        self.coordinator.active_connections()
    }

    pub fn profile(&self) -> AdmissionProfile {
        self.profile
    }

    pub fn spacing(&self) -> Millis {
        coordinator_config(self.profile, self.spaced).spacing()
    }

    fn ready_at(&self) -> Option<Millis> {
        let spacing = self.spacing();
        self.last_dispatch.map(|last| last.saturating_add(spacing))
    }
}

#[derive(Debug, Clone)]
pub(crate) struct JitterSource(u64);

impl JitterSource {
    pub const fn new(seed: u64) -> Self {
        Self(seed)
    }

    pub fn next(&mut self) -> Jitter {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut mixed = self.0;
        mixed = (mixed ^ (mixed >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        mixed = (mixed ^ (mixed >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        mixed ^= mixed >> 31;
        Jitter::from_permille((mixed % 1001) as i32)
    }
}

fn coordinator_config(profile: AdmissionProfile, spaced: bool) -> CoordinatorConfig {
    let base = CoordinatorConfig::for_profile(profile);
    if !spaced {
        return base;
    }
    CoordinatorConfig::new(
        1,
        Millis::new(base.spacing().get().saturating_mul(2)),
        base.preparation_timeout(),
    )
    .unwrap_or(base)
}

pub(crate) fn earliest(current: Option<Millis>, candidate: Option<Millis>) -> Option<Millis> {
    match (current, candidate) {
        (Some(a), Some(b)) => Some(a.min(b)),
        (a, b) => a.or(b),
    }
}
