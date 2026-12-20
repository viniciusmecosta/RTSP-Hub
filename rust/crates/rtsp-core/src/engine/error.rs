use core::fmt;

use crate::clock::Millis;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum EngineError {
    ZeroTimeout,
    UnsupportedVersion { expected: u32, found: u32 },
    EpochMismatch { expected: u64, found: u64 },
    StaleSequence { last: u64, found: u64 },
    ClockRegression { last: Millis, found: Millis },
    TooManyEvents { limit: usize, found: usize },
    TooManySlots { limit: usize, found: usize },
    InvalidSlot { limit: usize, found: u16 },
}

impl fmt::Display for EngineError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::ZeroTimeout => f.write_str("timeouts must be greater than zero"),
            Self::UnsupportedVersion { expected, found } => {
                write!(f, "unsupported batch version {found}, expected {expected}")
            }
            Self::EpochMismatch { expected, found } => {
                write!(
                    f,
                    "batch epoch {found} does not match engine epoch {expected}"
                )
            }
            Self::StaleSequence { last, found } => {
                write!(f, "batch sequence {found} is not after {last}")
            }
            Self::ClockRegression { last, found } => {
                write!(f, "batch time {} is before {}", found.get(), last.get())
            }
            Self::TooManyEvents { limit, found } => {
                write!(f, "batch has {found} events, limit is {limit}")
            }
            Self::TooManySlots { limit, found } => {
                write!(f, "layout has {found} slots, limit is {limit}")
            }
            Self::InvalidSlot { limit, found } => {
                write!(f, "slot {found} is outside the limit of {limit}")
            }
        }
    }
}

impl core::error::Error for EngineError {}
