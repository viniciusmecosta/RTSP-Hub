use rtsp_core::{ABI_VERSION, AbiVersion, Clock, CoreError, Generation, Millis, SessionId};

struct FixedClock(Millis);

impl Clock for FixedClock {
    fn now(&self) -> Millis {
        self.0
    }
}

#[test]
fn rejects_null_session_id() {
    assert_eq!(SessionId::new(0), Err(CoreError::NullSessionId));
}

#[test]
fn accepts_non_null_session_id() {
    assert_eq!(SessionId::new(7).map(SessionId::get), Ok(7));
}

#[test]
fn accepts_current_abi_version() {
    assert_eq!(AbiVersion::validate(ABI_VERSION), Ok(AbiVersion::CURRENT));
}

#[test]
fn rejects_unknown_abi_version() {
    assert_eq!(
        AbiVersion::validate(2),
        Err(CoreError::UnsupportedAbiVersion {
            expected: ABI_VERSION,
            found: 2
        })
    );
    assert!(AbiVersion::validate(0).is_err());
}

#[test]
fn generation_advances_and_detects_overflow() {
    let first = Generation::new(0);
    let second = first.next().unwrap();
    assert!(second.is_current(Generation::new(1)));
    assert!(!second.is_current(first));
    assert_eq!(
        Generation::new(u64::MAX).next(),
        Err(CoreError::GenerationOverflow)
    );
}

#[test]
fn injected_clock_drives_time_arithmetic() {
    let clock = FixedClock(Millis::new(1_500));
    let started = Millis::new(1_000);
    assert_eq!(
        clock.now().saturating_elapsed_since(started),
        Millis::new(500)
    );
    assert_eq!(started.saturating_elapsed_since(clock.now()), Millis::ZERO);
    assert_eq!(
        Millis::new(u64::MAX).saturating_add(Millis::new(1)),
        Millis::new(u64::MAX)
    );
}
