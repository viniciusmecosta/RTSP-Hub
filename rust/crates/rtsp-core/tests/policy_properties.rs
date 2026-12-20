use rtsp_core::{
    AdmissionProfile, ApplyOutcome, ConnectionCoordinator, CoordinatorConfig, CoordinatorEvent,
    DecodeBudget, FailureKind, HealthSignals, Jitter, LatencyGuard, Millis, PagePreference,
    PlaybackHealth, PolicyError, RenderSize, StreamKind, TicketId, bytes_for, delay_for, page_size,
    properties,
};

struct Lcg(u64);

impl Lcg {
    fn next(&mut self) -> u64 {
        self.0 = self
            .0
            .wrapping_mul(6364136223846793005)
            .wrapping_add(1442695040888963407);
        self.0 >> 33
    }
}

fn idle_signals() -> HealthSignals {
    HealthSignals {
        playing: true,
        buffering: false,
        video_pts: None,
        input_bytes_per_second: None,
        end_of_stream: false,
    }
}

#[test]
fn page_size_stays_within_one_and_camera_count() {
    let counts = (0..=40).chain([1000, u32::MAX - 1, u32::MAX]);
    for count in counts {
        for raw in -5..=20 {
            for television in [false, true] {
                let size = page_size(count, PagePreference::from_raw(raw), television);
                assert!(
                    size >= 1 && size <= count.max(1),
                    "{count} {raw} {television}"
                );
            }
        }
    }
}

#[test]
fn page_size_all_and_desktop_automatic_show_every_camera() {
    for count in 1..=64 {
        assert_eq!(page_size(count, PagePreference::All, true), count);
        assert_eq!(page_size(count, PagePreference::Automatic, false), count);
        assert_eq!(
            page_size(count, PagePreference::Automatic, true),
            count.min(4)
        );
    }
    assert_eq!(page_size(0, PagePreference::All, false), 1);
}

#[test]
fn reconnect_delay_is_bounded_and_monotonic() {
    let mut previous = Millis::ZERO;
    for failures in (0..=1100).chain([u32::MAX]) {
        let delay = delay_for(failures, Jitter::NONE);
        assert!(delay >= previous);
        assert!(delay >= Millis::new(2000) && delay <= Millis::new(30_000));
        previous = delay;
    }
    for failures in [0, 1, 2, 7, 12, 1000, u32::MAX] {
        let mut last = Millis::ZERO;
        for permille in -500..=1500 {
            let delay = delay_for(failures, Jitter::from_permille(permille));
            assert!(delay >= last && delay <= Millis::new(30_000));
            last = delay;
        }
    }
    assert_eq!(
        delay_for(u32::MAX, Jitter::from_permille(i32::MAX)),
        Millis::new(30_000)
    );
    assert_eq!(
        delay_for(1, Jitter::from_permille(i32::MIN)),
        Millis::new(2000)
    );
}

#[test]
fn jitter_rejects_non_finite_factors_and_clamps_the_rest() {
    for value in [f64::NAN, f64::INFINITY, f64::NEG_INFINITY] {
        assert_eq!(Jitter::from_factor(value), Err(PolicyError::NonFiniteValue));
    }
    assert_eq!(Jitter::from_factor(-3.0).map(Jitter::factor), Ok(0.0));
    assert_eq!(Jitter::from_factor(7.0).map(Jitter::factor), Ok(1.0));
    assert_eq!(Jitter::from_factor(0.25).map(Jitter::factor), Ok(0.25));
}

#[test]
fn buffer_bytes_stay_within_stream_bounds() {
    for stream in [StreamKind::Main, StreamKind::Sub] {
        let (floor, ceiling) = match stream {
            StreamKind::Main => (256 * 1024, 4_096_000),
            StreamKind::Sub => (128 * 1024, 2_048_000),
        };
        let mut previous = 0;
        for target in (0..=2500).chain([u64::MAX / 2, u64::MAX]) {
            let bytes = bytes_for(Millis::new(target), stream).get();
            assert!(bytes >= floor && bytes <= ceiling && bytes >= previous);
            previous = bytes;
        }
    }
    for target in 0..=2500 {
        let main = bytes_for(Millis::new(target), StreamKind::Main);
        let sub = bytes_for(Millis::new(target), StreamKind::Sub);
        assert!(main >= sub);
    }
}

#[test]
fn render_size_rejects_invalid_inputs() {
    assert_eq!(
        RenderSize::fit(0, 10, 5.0, 5.0),
        Err(PolicyError::ZeroDimension)
    );
    assert_eq!(
        RenderSize::fit(10, 0, 5.0, 5.0),
        Err(PolicyError::ZeroDimension)
    );
    for bad in [0.0, -1.0, f64::NAN, f64::INFINITY, f64::NEG_INFINITY] {
        assert_eq!(
            RenderSize::fit(640, 480, bad, 100.0),
            Err(PolicyError::InvalidBox)
        );
        assert_eq!(
            RenderSize::fit(640, 480, 100.0, bad),
            Err(PolicyError::InvalidBox)
        );
    }
}

#[test]
fn render_size_below_minimum_video_is_a_typed_error_only_when_scaling() {
    for side in 1..64 {
        assert_eq!(
            RenderSize::fit(side, 480, 0.5, 0.5),
            Err(PolicyError::VideoBelowMinimum)
        );
        assert_eq!(
            RenderSize::fit(640, side, 0.5, 0.5),
            Err(PolicyError::VideoBelowMinimum)
        );
        assert_eq!(RenderSize::fit(side, side, 10_000.0, 10_000.0), Ok(None));
    }
    assert_eq!(
        RenderSize::fit(64, 64, 10.0, 10.0),
        Ok(Some(RenderSize::new(64, 64)))
    );
}

#[test]
fn render_size_stays_within_video_and_minimum() {
    let videos = [
        64,
        65,
        100,
        321,
        640,
        1280,
        1920,
        1921,
        3840,
        7680,
        u32::MAX,
    ];
    let boxes = [
        0.001,
        1.0,
        63.0,
        64.0,
        99.5,
        300.0,
        849.9,
        1600.0,
        9999.0,
        1e12,
        f64::MAX,
    ];
    for &width in &videos {
        for &height in &videos {
            for &box_width in &boxes {
                for &box_height in &boxes {
                    match RenderSize::fit(width, height, box_width, box_height) {
                        Ok(Some(size)) => {
                            assert!(size.width() >= 64 && size.width() <= width);
                            assert!(size.height() >= 64 && size.height() <= height);
                            assert!(size.close_to(Some(size)));
                        }
                        Ok(None) => {}
                        Err(error) => {
                            panic!("{error} for {width}x{height} in {box_width}x{box_height}")
                        }
                    }
                }
            }
        }
    }
}

#[test]
fn render_size_close_to_tolerance_edges() {
    let base = RenderSize::new(1000, 500);
    assert!(base.close_to(Some(RenderSize::new(1100, 550))));
    assert!(!base.close_to(Some(RenderSize::new(1101, 550))));
    assert!(!base.close_to(None));
    let zero = RenderSize::new(0, 0);
    assert!(zero.close_to(Some(RenderSize::new(0, 0))));
    assert!(!zero.close_to(Some(RenderSize::new(1, 0))));
    let huge = RenderSize::new(u32::MAX, u32::MAX);
    assert!(!huge.close_to(Some(RenderSize::new(0, 0))));
    assert!(huge.close_to(Some(huge)));
}

#[test]
fn latency_guard_ignores_missing_and_non_finite_readings() {
    let mut guard = LatencyGuard::standard();
    assert!(!guard.should_resync(Some(3.0)));
    for ignored in [
        None,
        Some(f64::NAN),
        Some(f64::INFINITY),
        Some(f64::NEG_INFINITY),
    ] {
        assert!(!guard.should_resync(ignored));
    }
    assert!(guard.should_resync(Some(3.0)));
    assert!(!guard.should_resync(Some(3.0)));
}

#[test]
fn latency_guard_requires_exact_strike_count() {
    for strikes in 1..=6u32 {
        let mut guard = LatencyGuard::new(2.0, strikes).unwrap();
        for round in 0..3 {
            for _ in 1..strikes {
                assert!(
                    !guard.should_resync(Some(2.5)),
                    "strikes {strikes} round {round}"
                );
            }
            assert!(
                guard.should_resync(Some(2.5)),
                "strikes {strikes} round {round}"
            );
        }
        for _ in 1..strikes {
            guard.should_resync(Some(9.0));
        }
        guard.reset();
        for _ in 1..strikes {
            assert!(!guard.should_resync(Some(9.0)));
        }
    }
}

#[test]
fn latency_guard_rejects_invalid_configuration() {
    for limit in [-0.1, f64::NAN, f64::INFINITY] {
        assert_eq!(
            LatencyGuard::new(limit, 2),
            Err(PolicyError::InvalidLatencyLimit)
        );
    }
    assert_eq!(LatencyGuard::new(2.0, 0), Err(PolicyError::ZeroStrikeLimit));
}

#[test]
fn playback_health_survives_regressive_and_extreme_clocks() {
    let mut health = PlaybackHealth::standard();
    health.begin(Millis::new(50_000));
    assert!(!health.needs_probe(Millis::new(10)));
    assert!(!health.is_stalled(Millis::new(0), idle_signals()));
    assert!(!health.needs_probe(Millis::new(59_999)));
    assert!(health.needs_probe(Millis::new(60_000)));
    assert!(health.needs_probe(Millis::new(1)));
    health.position_changed(5, Millis::new(3));
    assert!(!health.needs_probe(Millis::new(3)));
    let paused = HealthSignals {
        playing: false,
        ..idle_signals()
    };
    assert!(!health.is_stalled(Millis::new(u64::MAX / 2), paused));
    assert!(health.is_stalled(Millis::new(u64::MAX), paused));
    assert!(health.needs_probe(Millis::new(u64::MAX)));
}

#[test]
fn playback_health_ignores_non_finite_signals() {
    let mut health = PlaybackHealth::standard();
    health.begin(Millis::ZERO);
    for value in [f64::NAN, f64::INFINITY, f64::NEG_INFINITY] {
        let signals = HealthSignals {
            video_pts: Some(value),
            input_bytes_per_second: Some(value),
            ..idle_signals()
        };
        assert!(!health.is_stalled(Millis::new(60_000), signals));
    }
}

#[test]
fn playback_health_missing_signals_never_count_as_zero() {
    let mut health = PlaybackHealth::standard();
    health.begin(Millis::ZERO);
    for step in 1..=100u64 {
        assert!(!health.is_stalled(Millis::new(step * 1000), idle_signals()));
    }
    assert!(health.needs_probe(Millis::new(100_000)));
}

#[test]
fn playback_health_rejects_zero_timeout() {
    assert_eq!(
        PlaybackHealth::new(Millis::ZERO),
        Err(PolicyError::ZeroStallTimeout)
    );
}

#[test]
fn playback_health_stalls_when_network_goes_idle_without_progress() {
    let mut health = PlaybackHealth::new(Millis::new(5000)).unwrap();
    health.begin(Millis::ZERO);
    let idle = HealthSignals {
        input_bytes_per_second: Some(0.0),
        ..idle_signals()
    };
    assert!(!health.is_stalled(Millis::new(1000), idle));
    assert!(!health.is_stalled(Millis::new(5999), idle));
    assert!(health.is_stalled(Millis::new(6000), idle));
}

#[test]
fn failure_kinds_are_exclusive_in_classes() {
    let kinds = [
        FailureKind::Timeout,
        FailureKind::Authentication,
        FailureKind::ConnectionRefused,
        FailureKind::Unreachable,
        FailureKind::NotFound,
        FailureKind::InvalidAddress,
        FailureKind::UnsupportedCodec,
        FailureKind::CodecFailure,
        FailureKind::MalformedStream,
        FailureKind::Unknown,
    ];
    for kind in kinds {
        assert!(!(kind.is_authentication() && kind.is_decode()), "{kind:?}");
        assert!(
            !(kind.is_authentication() && kind.is_retry_eligible()),
            "{kind:?}"
        );
    }
    assert!(!FailureKind::UnsupportedCodec.is_retry_eligible());
    assert!(FailureKind::CodecFailure.is_retry_eligible());
}

#[test]
fn live_tuning_rejects_invalid_whitelists() {
    assert_eq!(properties(&[]), Err(PolicyError::EmptyProtocolWhitelist));
    for bad in ["", "a,b", "a[", "]"] {
        assert_eq!(properties(&["tcp", bad]), Err(PolicyError::InvalidProtocol));
    }
}

fn run_budget(budget: &mut DecodeBudget, now: Millis, outcome: ApplyOutcome, flip: bool) {
    let mut request = budget.set_background(now, flip);
    while let Some(apply) = request.take() {
        request = budget.complete(now, apply.token, outcome);
    }
}

#[test]
fn decode_budget_ignores_stale_and_duplicate_completions() {
    let mut budget = DecodeBudget::new();
    let first = budget.set_background(Millis::new(0), true).unwrap();
    assert_eq!(budget.next_deadline(), Some(Millis::new(750)));
    assert_eq!(budget.tick(Millis::new(750)), None);
    assert!(!budget.is_pending());
    assert_eq!(
        budget.complete(Millis::new(800), first.token, ApplyOutcome::Applied),
        None
    );
    assert_eq!(budget.applied_background(), None);
    let second = budget.set_background(Millis::new(800), true).unwrap();
    assert_ne!(first.token, second.token);
    assert_eq!(
        budget.complete(Millis::new(801), second.token, ApplyOutcome::Applied),
        None
    );
    assert_eq!(
        budget.complete(Millis::new(802), second.token, ApplyOutcome::Failed),
        None
    );
    assert_eq!(budget.applied_background(), Some(true));
}

#[test]
fn decode_budget_collapses_queued_changes_to_the_latest() {
    let mut budget = DecodeBudget::new();
    let first = budget.set_background(Millis::new(0), true).unwrap();
    assert_eq!(budget.set_background(Millis::new(1), false), None);
    assert_eq!(budget.set_background(Millis::new(2), true), None);
    assert_eq!(
        budget.complete(Millis::new(3), first.token, ApplyOutcome::Applied),
        None
    );
    assert_eq!(budget.applied_background(), Some(true));
    assert!(!budget.is_pending());
}

#[test]
fn decode_budget_survives_clock_regression_and_dispose() {
    let mut budget = DecodeBudget::new();
    let first = budget.set_background(Millis::new(1000), true).unwrap();
    assert_eq!(budget.tick(Millis::new(10)), None);
    assert!(budget.is_pending());
    budget.dispose();
    assert_eq!(
        budget.complete(Millis::new(5), first.token, ApplyOutcome::Applied),
        None
    );
    assert_eq!(budget.applied_background(), None);
    assert_eq!(budget.set_background(Millis::new(5), false), None);
    let mut other = DecodeBudget::new();
    for step in 0..200u64 {
        run_budget(
            &mut other,
            Millis::new(step % 7),
            ApplyOutcome::Applied,
            step % 3 == 0,
        );
    }
    run_budget(
        &mut other,
        Millis::new(u64::MAX / 2),
        ApplyOutcome::Applied,
        true,
    );
    assert_eq!(other.applied_background(), Some(true));
    let mut saturated = DecodeBudget::new();
    let request = saturated
        .set_background(Millis::new(u64::MAX), true)
        .unwrap();
    assert_eq!(saturated.next_deadline(), Some(Millis::new(u64::MAX)));
    assert_eq!(saturated.tick(Millis::new(u64::MAX)), None);
    assert!(!saturated.is_pending());
    assert_eq!(
        saturated.complete(Millis::new(u64::MAX), request.token, ApplyOutcome::Applied),
        None
    );
    assert_eq!(saturated.applied_background(), None);
}

fn config(max: u32, spacing: u64, timeout: u64) -> CoordinatorConfig {
    CoordinatorConfig::new(max, Millis::new(spacing), Millis::new(timeout)).unwrap()
}

#[test]
fn coordinator_clamps_concurrency_and_rejects_zero_timeout() {
    assert_eq!(config(0, 0, 1).max_concurrent(), 1);
    assert_eq!(config(100, 0, 1).max_concurrent(), 8);
    assert_eq!(
        CoordinatorConfig::new(2, Millis::ZERO, Millis::ZERO),
        Err(PolicyError::ZeroPreparationTimeout)
    );
}

#[test]
fn coordinator_profiles_preserve_legacy_consumer_values() {
    let tv = CoordinatorConfig::for_profile(AdmissionProfile::Television);
    let light = CoordinatorConfig::for_profile(AdmissionProfile::Light);
    let standard = CoordinatorConfig::for_profile(AdmissionProfile::Standard);
    assert_eq!((tv.max_concurrent(), tv.spacing()), (1, Millis::new(400)));
    assert_eq!(
        (light.max_concurrent(), light.spacing()),
        (1, Millis::new(300))
    );
    assert_eq!(
        (standard.max_concurrent(), standard.spacing()),
        (2, Millis::new(180))
    );
    for profile in [tv, light, standard] {
        assert_eq!(profile.preparation_timeout(), Millis::new(2000));
    }
    assert_eq!(CoordinatorConfig::default(), standard);
}

#[test]
fn coordinator_spaces_admissions() {
    let mut coordinator = ConnectionCoordinator::new(config(4, 300, 60_000));
    let a = coordinator.request(Millis::new(0), 0);
    let b = coordinator.request(Millis::new(0), 0);
    let c = coordinator.request(Millis::new(0), 0);
    let (a, b, c) = (a.ticket.unwrap(), b.ticket.unwrap(), c.ticket.unwrap());
    assert_eq!(coordinator.active_connections(), 1);
    assert_eq!(coordinator.next_wakeup(), Some(Millis::new(300)));
    assert!(coordinator.advance(Millis::new(299)).is_empty());
    assert_eq!(
        coordinator.advance(Millis::new(300)),
        vec![CoordinatorEvent::Granted(b)]
    );
    assert_eq!(
        coordinator.advance(Millis::new(1000)),
        vec![CoordinatorEvent::Granted(c)]
    );
    assert_eq!(coordinator.active_connections(), 3);
    assert_ne!(a, b);
}

#[test]
fn coordinator_catches_up_over_a_long_jump_in_order() {
    let mut coordinator = ConnectionCoordinator::new(config(8, 100, 60_000));
    let tickets: Vec<TicketId> = (0..5)
        .map(|_| coordinator.request(Millis::new(0), 0).ticket.unwrap())
        .collect();
    let events = coordinator.advance(Millis::new(10_000));
    let expected: Vec<CoordinatorEvent> = tickets[1..]
        .iter()
        .copied()
        .map(CoordinatorEvent::Granted)
        .collect();
    assert_eq!(events, expected);
    assert_eq!(coordinator.active_connections(), 5);
}

#[test]
fn coordinator_reconfigure_applies_new_spacing() {
    let mut coordinator = ConnectionCoordinator::new(config(4, 10_000, 60_000));
    coordinator.request(Millis::new(0), 0);
    let waiting = coordinator.request(Millis::new(1), 0).ticket.unwrap();
    assert_eq!(coordinator.queued_connections(), 1);
    let events = coordinator.configure(Millis::new(2), config(4, 0, 60_000));
    assert_eq!(events, vec![CoordinatorEvent::Granted(waiting)]);
}

#[test]
fn coordinator_survives_regressive_clock() {
    let mut coordinator = ConnectionCoordinator::new(config(1, 0, 1000));
    let first = coordinator.request(Millis::new(5000), 0).ticket.unwrap();
    let second = coordinator.request(Millis::new(10), 0);
    assert!(second.events.is_empty());
    assert_eq!(coordinator.active_connections(), 1);
    assert!(coordinator.advance(Millis::new(0)).is_empty());
    let events = coordinator.advance(Millis::new(6000));
    assert_eq!(
        events,
        vec![
            CoordinatorEvent::LeaseExpired(first),
            CoordinatorEvent::Granted(second.ticket.unwrap())
        ]
    );
}

#[test]
fn coordinator_saturates_at_the_end_of_time() {
    let mut coordinator = ConnectionCoordinator::new(config(1, u64::MAX, u64::MAX));
    let first = coordinator.request(Millis::new(u64::MAX - 1), 0);
    assert_eq!(coordinator.active_connections(), 1);
    let second = coordinator.request(Millis::new(u64::MAX - 1), 0);
    assert_eq!(coordinator.queued_connections(), 1);
    coordinator.release(Millis::new(u64::MAX), first.ticket.unwrap());
    assert_eq!(coordinator.queued_connections(), 0);
    assert!(coordinator.active_connections() <= 1);
    assert!(second.ticket.is_ok());
    coordinator.advance(Millis::new(u64::MAX));
    assert!(coordinator.active_connections() <= 1);
}

#[test]
fn coordinator_caps_the_queue() {
    let mut coordinator = ConnectionCoordinator::new(config(1, 0, 60_000));
    coordinator.request(Millis::ZERO, 0);
    let mut accepted = 0;
    loop {
        let admission = coordinator.request(Millis::ZERO, 0);
        match admission.ticket {
            Ok(_) => accepted += 1,
            Err(error) => {
                assert_eq!(error, PolicyError::QueueFull);
                break;
            }
        }
    }
    assert_eq!(accepted, 1024);
    assert_eq!(coordinator.queued_connections(), 1024);
}

#[test]
fn coordinator_random_walk_never_exceeds_limits() {
    let mut rng = Lcg(7);
    let max = 3;
    let mut coordinator = ConnectionCoordinator::new(config(max, 50, 400));
    let mut live: Vec<TicketId> = Vec::new();
    let mut granted: Vec<TicketId> = Vec::new();
    let mut now = 0u64;
    for _ in 0..5000 {
        now = now.saturating_add(rng.next() % 120);
        let at = if rng.next().is_multiple_of(11) {
            now / 2
        } else {
            now
        };
        let events = match rng.next() % 4 {
            0 => {
                let admission = coordinator.request(Millis::new(at), (rng.next() % 4) as i32);
                live.push(admission.ticket.unwrap());
                admission.events
            }
            1 if !live.is_empty() => {
                let ticket = live[(rng.next() as usize) % live.len()];
                coordinator.release(Millis::new(at), ticket)
            }
            2 if !live.is_empty() => {
                let ticket = live[(rng.next() as usize) % live.len()];
                coordinator.cancel(Millis::new(at), ticket)
            }
            _ => coordinator.advance(Millis::new(at)),
        };
        for event in events {
            if let CoordinatorEvent::Granted(ticket) = event {
                assert!(!granted.contains(&ticket));
                granted.push(ticket);
            }
        }
        assert!(coordinator.active_connections() <= max as usize);
        assert!(coordinator.queued_connections() <= 1024);
    }
}

#[test]
fn coordinator_dispose_is_idempotent_and_rejects_new_requests() {
    let mut coordinator = ConnectionCoordinator::new(config(1, 0, 1000));
    coordinator.request(Millis::ZERO, 0);
    let queued = coordinator.request(Millis::ZERO, 0).ticket.unwrap();
    assert_eq!(
        coordinator.dispose(Millis::ZERO),
        vec![CoordinatorEvent::Rejected(queued)]
    );
    assert!(coordinator.dispose(Millis::ZERO).is_empty());
    let late = coordinator.request(Millis::ZERO, 0);
    assert_eq!(
        late.events,
        vec![CoordinatorEvent::Rejected(late.ticket.unwrap())]
    );
    assert_eq!(coordinator.next_wakeup(), None);
}
