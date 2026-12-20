use core::fmt;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum CoreError {
    NullSessionId,
    GenerationOverflow,
    UnsupportedAbiVersion { expected: u32, found: u32 },
}

impl fmt::Display for CoreError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::NullSessionId => f.write_str("session id must not be zero"),
            Self::GenerationOverflow => f.write_str("generation counter overflowed"),
            Self::UnsupportedAbiVersion { expected, found } => {
                write!(f, "unsupported abi version {found}, expected {expected}")
            }
        }
    }
}

impl core::error::Error for CoreError {}
