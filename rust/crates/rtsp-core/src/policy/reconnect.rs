use crate::clock::Millis;

use super::error::PolicyError;

const BASE_SECONDS: f64 = 2.0;
const GROWTH: f64 = 1.7;
const CEILING_SECONDS: f64 = 30.0;
const JITTER_RATIO: f64 = 0.2;
const JITTER_CEILING_SECONDS: f64 = 1.5;
const MAX_TRACKED_FAILURES: u32 = 1000;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Jitter(f64);

impl Jitter {
    pub const NONE: Self = Self(0.0);

    pub const fn from_permille(permille: i32) -> Self {
        let clamped = if permille < 0 {
            0
        } else if permille > 1000 {
            1000
        } else {
            permille
        };
        Self(clamped as f64 / 1000.0)
    }

    pub fn from_factor(factor: f64) -> Result<Self, PolicyError> {
        if factor.is_finite() {
            Ok(Self(factor.clamp(0.0, 1.0)))
        } else {
            Err(PolicyError::NonFiniteValue)
        }
    }

    pub const fn factor(self) -> f64 {
        self.0
    }
}

pub fn delay_for(consecutive_failures: u32, jitter: Jitter) -> Millis {
    let attempts = consecutive_failures.clamp(1, MAX_TRACKED_FAILURES);
    let base = (BASE_SECONDS * GROWTH.powf(f64::from(attempts - 1))).min(CEILING_SECONDS);
    let jitter_limit = JITTER_CEILING_SECONDS.min(base * JITTER_RATIO);
    let total = (base + jitter_limit * jitter.factor()).min(CEILING_SECONDS);
    Millis::new((total * 1000.0).round() as u64)
}
