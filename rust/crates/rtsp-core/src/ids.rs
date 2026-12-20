use core::num::NonZeroU64;

use crate::error::CoreError;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct SessionId(NonZeroU64);

impl SessionId {
    pub fn new(raw: u64) -> Result<Self, CoreError> {
        NonZeroU64::new(raw)
            .map(Self)
            .ok_or(CoreError::NullSessionId)
    }

    pub const fn get(self) -> u64 {
        self.0.get()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Default)]
pub struct Generation(u64);

impl Generation {
    pub const fn new(raw: u64) -> Self {
        Self(raw)
    }

    pub const fn get(self) -> u64 {
        self.0
    }

    pub fn next(self) -> Result<Self, CoreError> {
        self.0
            .checked_add(1)
            .map(Self)
            .ok_or(CoreError::GenerationOverflow)
    }

    pub const fn is_current(self, observed: Generation) -> bool {
        self.0 == observed.0
    }
}
