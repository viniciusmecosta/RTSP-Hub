use crate::clock::Millis;
use crate::policy::{
    AdmissionProfile, ConnectionCoordinator, CoordinatorConfig, CoordinatorEvent, Jitter,
    PolicyError, TicketId,
};

pub const HEALTH_INTERVAL: Millis = Millis::new(5_000);

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub(crate) struct PriorityKey {
    unfocused: bool,
    requested_at: Millis,
    slot: u16,
}

impl PriorityKey {
    pub const fn new(focused: bool, requested_at: Millis, slot: u16) -> Self {
        Self {
            unfocused: !focused,
            requested_at,
            slot,
        }
    }
}

#[derive(Debug, Clone)]
pub(crate) struct Admissions {
    coordinator: ConnectionCoordinator,
    profile: AdmissionProfile,
    pending: Vec<TicketId>,
}

impl Admissions {
    pub fn new(profile: AdmissionProfile) -> Self {
        Self {
            coordinator: ConnectionCoordinator::new(CoordinatorConfig::for_profile(profile)),
            profile,
            pending: Vec::new(),
        }
    }

    pub fn configure(&mut self, now: Millis, profile: AdmissionProfile) -> Vec<CoordinatorEvent> {
        if self.profile == profile {
            return self.coordinator.advance(now);
        }
        self.profile = profile;
        self.coordinator
            .configure(now, CoordinatorConfig::for_profile(profile))
    }

    pub fn request(&mut self, now: Millis) -> Result<Vec<CoordinatorEvent>, PolicyError> {
        let admission = self.coordinator.request(now, 0);
        let ticket = admission.ticket?;
        self.pending.push(ticket);
        Ok(admission.events)
    }

    pub fn withdraw(&mut self, now: Millis) -> Vec<CoordinatorEvent> {
        match self.pending.pop() {
            Some(ticket) => self.coordinator.cancel(now, ticket),
            None => Vec::new(),
        }
    }

    pub fn take(&mut self, ticket: TicketId) -> bool {
        match self.pending.iter().position(|pending| *pending == ticket) {
            Some(position) => {
                self.pending.remove(position);
                true
            }
            None => false,
        }
    }

    pub fn release(&mut self, now: Millis, ticket: TicketId) -> Vec<CoordinatorEvent> {
        self.coordinator.release(now, ticket)
    }

    pub fn advance(&mut self, now: Millis) -> Vec<CoordinatorEvent> {
        self.coordinator.advance(now)
    }

    pub fn dispose(&mut self, now: Millis) -> Vec<CoordinatorEvent> {
        self.pending.clear();
        self.coordinator.dispose(now)
    }

    pub fn next_wakeup(&self) -> Option<Millis> {
        self.coordinator.next_wakeup()
    }

    pub fn pending(&self) -> usize {
        self.pending.len()
    }

    pub fn queued(&self) -> usize {
        self.coordinator.queued_connections()
    }

    pub fn active(&self) -> usize {
        self.coordinator.active_connections()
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

pub(crate) fn earliest(current: Option<Millis>, candidate: Option<Millis>) -> Option<Millis> {
    match (current, candidate) {
        (Some(a), Some(b)) => Some(a.min(b)),
        (a, b) => a.or(b),
    }
}
