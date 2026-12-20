use crate::clock::Millis;

use super::stream_selection::StreamKind;

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub struct Bytes(u64);

impl Bytes {
    pub const fn new(raw: u64) -> Self {
        Self(raw)
    }

    pub const fn get(self) -> u64 {
        self.0
    }
}

const MIN_TARGET_MS: u64 = 100;
const MAX_TARGET_MS: u64 = 2000;
const MAX_BYTES: u64 = 4 * 1024 * 1024;

pub fn bytes_for(target: Millis, stream: StreamKind) -> Bytes {
    let (minimum, per_ms) = match stream {
        StreamKind::Main => (256 * 1024, 2048),
        StreamKind::Sub => (128 * 1024, 1024),
    };
    let estimated = target.get().clamp(MIN_TARGET_MS, MAX_TARGET_MS) * per_ms;
    Bytes(estimated.clamp(minimum, MAX_BYTES))
}
