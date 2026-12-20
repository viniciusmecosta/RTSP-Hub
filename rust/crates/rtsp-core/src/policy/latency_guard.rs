use super::error::PolicyError;

pub const DEFAULT_MAX_BUFFERED_SECONDS: f64 = 2.0;
pub const DEFAULT_STRIKES_TO_RESYNC: u32 = 2;

#[derive(Debug, Clone, PartialEq)]
pub struct LatencyGuard {
    max_buffered_seconds: f64,
    strikes_to_resync: u32,
    strikes: u32,
}

impl LatencyGuard {
    pub fn new(max_buffered_seconds: f64, strikes_to_resync: u32) -> Result<Self, PolicyError> {
        if !max_buffered_seconds.is_finite() || max_buffered_seconds < 0.0 {
            return Err(PolicyError::InvalidLatencyLimit);
        }
        if strikes_to_resync == 0 {
            return Err(PolicyError::ZeroStrikeLimit);
        }
        Ok(Self {
            max_buffered_seconds,
            strikes_to_resync,
            strikes: 0,
        })
    }

    pub fn standard() -> Self {
        Self {
            max_buffered_seconds: DEFAULT_MAX_BUFFERED_SECONDS,
            strikes_to_resync: DEFAULT_STRIKES_TO_RESYNC,
            strikes: 0,
        }
    }

    pub fn should_resync(&mut self, buffered_seconds: Option<f64>) -> bool {
        let Some(buffered) = buffered_seconds.filter(|value| value.is_finite()) else {
            return false;
        };
        if buffered <= self.max_buffered_seconds {
            self.strikes = 0;
            return false;
        }
        self.strikes = self.strikes.saturating_add(1);
        if self.strikes < self.strikes_to_resync {
            return false;
        }
        self.strikes = 0;
        true
    }

    pub fn reset(&mut self) {
        self.strikes = 0;
    }
}
