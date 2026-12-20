use core::fmt;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum PolicyError {
    ZeroDimension,
    InvalidBox,
    VideoBelowMinimum,
    NonFiniteValue,
    InvalidLatencyLimit,
    ZeroStrikeLimit,
    ZeroStallTimeout,
    ZeroPreparationTimeout,
    QueueFull,
    TicketIdExhausted,
    EmptyProtocolWhitelist,
    InvalidProtocol,
}

impl fmt::Display for PolicyError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            Self::ZeroDimension => "video dimensions must be greater than zero",
            Self::InvalidBox => "render box must be finite and greater than zero",
            Self::VideoBelowMinimum => "video is smaller than the minimum render size",
            Self::NonFiniteValue => "value must be finite",
            Self::InvalidLatencyLimit => "latency limit must be finite and not negative",
            Self::ZeroStrikeLimit => "strike limit must be greater than zero",
            Self::ZeroStallTimeout => "stall timeout must be greater than zero",
            Self::ZeroPreparationTimeout => "preparation timeout must be greater than zero",
            Self::QueueFull => "connection queue is full",
            Self::TicketIdExhausted => "ticket id space exhausted",
            Self::EmptyProtocolWhitelist => "protocol whitelist must not be empty",
            Self::InvalidProtocol => "protocol name is empty or contains a reserved character",
        })
    }
}

impl core::error::Error for PolicyError {}
