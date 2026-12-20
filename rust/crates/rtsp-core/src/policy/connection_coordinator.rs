use crate::clock::Millis;

use super::error::PolicyError;

pub const MIN_CONCURRENT: u32 = 1;
pub const MAX_CONCURRENT: u32 = 8;
pub const MAX_QUEUED: usize = 1024;
pub const DEFAULT_PREPARATION_TIMEOUT: Millis = Millis::new(2_000);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct TicketId(u64);

impl TicketId {
    pub const fn get(self) -> u64 {
        self.0
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AdmissionProfile {
    Television,
    Light,
    Standard,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CoordinatorConfig {
    max_concurrent: u32,
    spacing: Millis,
    preparation_timeout: Millis,
}

impl CoordinatorConfig {
    pub fn new(
        max_concurrent: u32,
        spacing: Millis,
        preparation_timeout: Millis,
    ) -> Result<Self, PolicyError> {
        if preparation_timeout == Millis::ZERO {
            return Err(PolicyError::ZeroPreparationTimeout);
        }
        Ok(Self {
            max_concurrent: max_concurrent.clamp(MIN_CONCURRENT, MAX_CONCURRENT),
            spacing,
            preparation_timeout,
        })
    }

    pub const fn for_profile(profile: AdmissionProfile) -> Self {
        let (max_concurrent, spacing) = match profile {
            AdmissionProfile::Television => (1, Millis::new(400)),
            AdmissionProfile::Light => (1, Millis::new(300)),
            AdmissionProfile::Standard => (2, Millis::new(180)),
        };
        Self {
            max_concurrent,
            spacing,
            preparation_timeout: DEFAULT_PREPARATION_TIMEOUT,
        }
    }

    pub const fn max_concurrent(self) -> u32 {
        self.max_concurrent
    }

    pub const fn spacing(self) -> Millis {
        self.spacing
    }

    pub const fn preparation_timeout(self) -> Millis {
        self.preparation_timeout
    }
}

impl Default for CoordinatorConfig {
    fn default() -> Self {
        Self::for_profile(AdmissionProfile::Standard)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CoordinatorEvent {
    Granted(TicketId),
    Rejected(TicketId),
    LeaseExpired(TicketId),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Admission {
    pub ticket: Result<TicketId, PolicyError>,
    pub events: Vec<CoordinatorEvent>,
}

#[derive(Debug, Clone, Copy)]
struct Queued {
    id: TicketId,
    priority: i32,
}

#[derive(Debug, Clone, Copy)]
struct Lease {
    id: TicketId,
    deadline: Millis,
}

#[derive(Debug, Clone)]
pub struct ConnectionCoordinator {
    config: CoordinatorConfig,
    now: Millis,
    next_id: u64,
    queue: Vec<Queued>,
    leases: Vec<Lease>,
    last_start: Option<Millis>,
    disposed: bool,
}

impl ConnectionCoordinator {
    pub fn new(config: CoordinatorConfig) -> Self {
        Self {
            config,
            now: Millis::ZERO,
            next_id: 1,
            queue: Vec::new(),
            leases: Vec::new(),
            last_start: None,
            disposed: false,
        }
    }

    pub fn active_connections(&self) -> usize {
        self.leases.len()
    }

    pub fn queued_connections(&self) -> usize {
        self.queue.len()
    }

    pub fn next_wakeup(&self) -> Option<Millis> {
        let expiry = self.leases.iter().map(|lease| lease.deadline).min();
        let admission = self.admission_wakeup();
        match (expiry, admission) {
            (Some(a), Some(b)) => Some(a.min(b)),
            (a, b) => a.or(b),
        }
    }

    pub fn configure(&mut self, now: Millis, config: CoordinatorConfig) -> Vec<CoordinatorEvent> {
        let mut events = self.advance_inner(now);
        self.config = config;
        self.drain(&mut events);
        events
    }

    pub fn request(&mut self, now: Millis, priority: i32) -> Admission {
        let mut events = self.advance_inner(now);
        if !self.disposed && self.queue.len() >= MAX_QUEUED {
            return Admission {
                ticket: Err(PolicyError::QueueFull),
                events,
            };
        }
        let id = match self.allocate_id() {
            Ok(id) => id,
            Err(error) => {
                return Admission {
                    ticket: Err(error),
                    events,
                };
            }
        };
        if self.disposed {
            events.push(CoordinatorEvent::Rejected(id));
        } else {
            self.queue.push(Queued { id, priority });
            self.drain(&mut events);
        }
        Admission {
            ticket: Ok(id),
            events,
        }
    }

    pub fn cancel(&mut self, now: Millis, id: TicketId) -> Vec<CoordinatorEvent> {
        let mut events = self.advance_inner(now);
        if let Some(position) = self.queue.iter().position(|queued| queued.id == id) {
            self.queue.remove(position);
            events.push(CoordinatorEvent::Rejected(id));
            self.drain(&mut events);
        }
        events
    }

    pub fn release(&mut self, now: Millis, id: TicketId) -> Vec<CoordinatorEvent> {
        let mut events = self.advance_inner(now);
        if let Some(position) = self.leases.iter().position(|lease| lease.id == id) {
            self.leases.remove(position);
            self.drain(&mut events);
        }
        events
    }

    pub fn advance(&mut self, now: Millis) -> Vec<CoordinatorEvent> {
        self.advance_inner(now)
    }

    pub fn dispose(&mut self, now: Millis) -> Vec<CoordinatorEvent> {
        let mut events = self.advance_inner(now);
        if self.disposed {
            return events;
        }
        self.disposed = true;
        events.extend(
            self.queue
                .drain(..)
                .map(|queued| CoordinatorEvent::Rejected(queued.id)),
        );
        self.leases.clear();
        events
    }

    fn allocate_id(&mut self) -> Result<TicketId, PolicyError> {
        let id = TicketId(self.next_id);
        self.next_id = self
            .next_id
            .checked_add(1)
            .ok_or(PolicyError::TicketIdExhausted)?;
        Ok(id)
    }

    fn admission_wakeup(&self) -> Option<Millis> {
        if self.disposed
            || self.queue.is_empty()
            || self.leases.len() >= self.config.max_concurrent as usize
        {
            return None;
        }
        let ready = self
            .last_start
            .map(|last| last.saturating_add(self.config.spacing))?;
        (ready > self.now).then_some(ready)
    }

    fn advance_inner(&mut self, now: Millis) -> Vec<CoordinatorEvent> {
        let target = self.now.max(now);
        let mut events = Vec::new();
        while let Some(wakeup) = self.next_wakeup().filter(|wakeup| *wakeup <= target) {
            self.now = self.now.max(wakeup);
            self.expire_leases(&mut events);
            self.drain(&mut events);
        }
        self.now = target;
        events
    }

    fn expire_leases(&mut self, events: &mut Vec<CoordinatorEvent>) {
        let now = self.now;
        self.leases.retain(|lease| {
            let expired = lease.deadline <= now;
            if expired {
                events.push(CoordinatorEvent::LeaseExpired(lease.id));
            }
            !expired
        });
    }

    fn drain(&mut self, events: &mut Vec<CoordinatorEvent>) {
        while !self.disposed
            && !self.queue.is_empty()
            && self.leases.len() < self.config.max_concurrent as usize
        {
            if let Some(last) = self.last_start
                && last.saturating_add(self.config.spacing) > self.now
            {
                return;
            }
            let mut next = 0;
            for (index, queued) in self.queue.iter().enumerate().skip(1) {
                if queued.priority > self.queue[next].priority {
                    next = index;
                }
            }
            let ticket = self.queue.remove(next);
            self.last_start = Some(self.now);
            self.leases.push(Lease {
                id: ticket.id,
                deadline: self.now.saturating_add(self.config.preparation_timeout),
            });
            events.push(CoordinatorEvent::Granted(ticket.id));
        }
    }
}
