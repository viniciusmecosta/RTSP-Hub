#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum FailureKind {
    Timeout,
    Authentication,
    ConnectionRefused,
    Unreachable,
    NotFound,
    InvalidAddress,
    UnsupportedCodec,
    CodecFailure,
    MalformedStream,
    Unknown,
}

impl FailureKind {
    pub const fn is_retry_eligible(self) -> bool {
        matches!(
            self,
            Self::Timeout
                | Self::ConnectionRefused
                | Self::Unreachable
                | Self::CodecFailure
                | Self::Unknown
        )
    }

    pub const fn is_authentication(self) -> bool {
        matches!(self, Self::Authentication)
    }

    pub const fn is_decode(self) -> bool {
        matches!(
            self,
            Self::UnsupportedCodec | Self::CodecFailure | Self::MalformedStream
        )
    }
}
