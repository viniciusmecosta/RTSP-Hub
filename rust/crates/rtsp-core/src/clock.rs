#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Default)]
pub struct Millis(u64);

impl Millis {
    pub const ZERO: Self = Self(0);

    pub const fn new(raw: u64) -> Self {
        Self(raw)
    }

    pub const fn get(self) -> u64 {
        self.0
    }

    pub const fn saturating_add(self, delta: Millis) -> Self {
        Self(self.0.saturating_add(delta.0))
    }

    pub const fn saturating_elapsed_since(self, earlier: Millis) -> Millis {
        Millis(self.0.saturating_sub(earlier.0))
    }
}

pub trait Clock {
    fn now(&self) -> Millis;
}
