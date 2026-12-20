use crate::clock::Millis;

use super::error::PolicyError;

pub const DEFAULT_STALL_TIMEOUT: Millis = Millis::new(20_000);
pub const PROBE_AFTER: Millis = Millis::new(10_000);

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct HealthSignals {
    pub playing: bool,
    pub buffering: bool,
    pub video_pts: Option<f64>,
    pub input_bytes_per_second: Option<f64>,
    pub end_of_stream: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct PlaybackHealth {
    stall_timeout: Millis,
    latest: Millis,
    last_progress: Option<Millis>,
    network_idle_since: Option<Millis>,
    interrupted_since: Option<Millis>,
    position_ms: i64,
    video_pts: Option<f64>,
    video_advanced: bool,
}

impl PlaybackHealth {
    pub fn new(stall_timeout: Millis) -> Result<Self, PolicyError> {
        if stall_timeout == Millis::ZERO {
            return Err(PolicyError::ZeroStallTimeout);
        }
        Ok(Self {
            stall_timeout,
            latest: Millis::ZERO,
            last_progress: None,
            network_idle_since: None,
            interrupted_since: None,
            position_ms: 0,
            video_pts: None,
            video_advanced: false,
        })
    }

    pub fn standard() -> Self {
        Self {
            stall_timeout: DEFAULT_STALL_TIMEOUT,
            latest: Millis::ZERO,
            last_progress: None,
            network_idle_since: None,
            interrupted_since: None,
            position_ms: 0,
            video_pts: None,
            video_advanced: false,
        }
    }

    pub fn begin(&mut self, now: Millis) {
        self.latest = now;
        self.last_progress = Some(now);
        self.network_idle_since = None;
        self.interrupted_since = None;
        self.position_ms = 0;
        self.video_pts = None;
        self.video_advanced = false;
    }

    pub fn position_changed(&mut self, position_ms: i64, now: Millis) {
        let now = self.observe(now);
        if position_ms != self.position_ms && position_ms >= 0 {
            self.last_progress = Some(now);
        }
        self.position_ms = position_ms;
    }

    pub fn needs_probe(&mut self, now: Millis) -> bool {
        let now = self.observe(now);
        self.last_progress
            .is_some_and(|last| now.saturating_elapsed_since(last) >= PROBE_AFTER)
    }

    pub fn is_stalled(&mut self, now: Millis, signals: HealthSignals) -> bool {
        let now = self.observe(now);
        let Some(mut last_progress) = self.last_progress else {
            return false;
        };
        if signals.end_of_stream {
            return true;
        }
        if let Some(pts) = signals.video_pts.filter(|value| value.is_finite()) {
            if self.video_pts.is_some_and(|previous| previous != pts) {
                last_progress = now;
                self.last_progress = Some(now);
                self.video_advanced = true;
            }
            self.video_pts = Some(pts);
        }
        if let Some(rate) = signals
            .input_bytes_per_second
            .filter(|value| value.is_finite())
        {
            if rate > 0.0 {
                self.network_idle_since = None;
            } else {
                self.network_idle_since.get_or_insert(now);
            }
        }
        if !signals.playing || signals.buffering {
            self.interrupted_since.get_or_insert(now);
        } else {
            self.interrupted_since = None;
        }
        if let Some(interrupted) = self.interrupted_since
            && now.saturating_elapsed_since(interrupted) >= self.stall_timeout
        {
            return true;
        }
        if now.saturating_elapsed_since(last_progress) < self.stall_timeout {
            return false;
        }
        (self.video_advanced && signals.video_pts.is_some())
            || self
                .network_idle_since
                .is_some_and(|idle| now.saturating_elapsed_since(idle) >= self.stall_timeout)
    }

    fn observe(&mut self, now: Millis) -> Millis {
        self.latest = self.latest.max(now);
        self.latest
    }
}
