use crate::error::CoreError;

pub const ABI_VERSION: u32 = 1;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AbiVersion(u32);

impl AbiVersion {
    pub const CURRENT: Self = Self(ABI_VERSION);

    pub fn validate(found: u32) -> Result<Self, CoreError> {
        if found == ABI_VERSION {
            Ok(Self(found))
        } else {
            Err(CoreError::UnsupportedAbiVersion {
                expected: ABI_VERSION,
                found,
            })
        }
    }

    pub const fn get(self) -> u32 {
        self.0
    }
}
