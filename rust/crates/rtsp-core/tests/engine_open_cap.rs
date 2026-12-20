mod common;

use common::*;

fn capped(open_cap: bool) -> Harness {
    let mut config = EngineConfig::new(EPOCH);
    config.open_cap = open_cap;
    Harness::new(config)
}

fn grid(profile: AdmissionProfile, sources: &[u64], focus: Option<u64>) -> Input {
    layout_with(
        1,
        settings(profile),
        sources.iter().copied().map(slot).collect(),
        focus,
    )
}

fn open_times(h: &Harness) -> Vec<(u64, u64)> {
    h.log
        .iter()
        .filter_map(|(at, effect)| match effect {
            Effect::Open(open) => Some((open.source.get(), *at)),
            _ => None,
        })
        .collect()
}

fn in_flight(h: &Harness) -> usize {
    h.engine.stats().opens_in_flight
}

struct Trial {
    peak: usize,
    entries: Vec<(u64, u64)>,
}

fn trial(
    open_cap: bool,
    profile: AdmissionProfile,
    sources: &[u64],
    until: u64,
    latency: impl Fn(u64) -> Option<u64>,
) -> Trial {
    let mut h = capped(open_cap);
    let mut scheduled: Vec<(u64, Input)> = Vec::new();
    let mut effects = h.send(0, vec![grid(profile, sources, None)]);
    for _ in 0..100_000 {
        for effect in effects.drain(..) {
            match effect {
                Effect::Open(open) => {
                    if let Some(delay) = latency(open.source.get()) {
                        scheduled.push((h.now + delay, Input::Opened(open.target)));
                        scheduled.push((h.now + delay, Input::FirstFrame(open.target, frame())));
                    }
                }
                other => {
                    for input in respond(other, h.now, &|_: &OpenCommand| Reply::Live) {
                        scheduled.push((h.now, input));
                    }
                }
            }
        }
        let next_reply = scheduled.iter().map(|(at, _)| *at).min();
        let next = match (next_reply, h.engine.next_due().map(Millis::get)) {
            (Some(a), Some(b)) => a.min(b),
            (a, b) => match a.or(b) {
                Some(at) => at,
                None => break,
            },
        };
        if next > until {
            break;
        }
        let at = next.max(h.now);
        let (due, rest): (Vec<_>, Vec<_>) = scheduled.drain(..).partition(|(when, _)| *when <= at);
        scheduled = rest;
        let events: Vec<Input> = due.into_iter().map(|(_, input)| input).collect();
        effects = if at == h.now && !events.is_empty() {
            h.now(events)
        } else {
            h.send(
                at,
                if events.is_empty() {
                    vec![Input::Tick]
                } else {
                    events
                },
            )
        };
    }
    Trial {
        peak: h.peak_in_flight,
        entries: open_times(&h),
    }
}

fn entry(trial: &Trial, raw: u64) -> u64 {
    trial
        .entries
        .iter()
        .find(|(source, _)| *source == raw)
        .map(|(_, at)| *at)
        .expect("source entered")
}

#[test]
fn caps_real_opens_per_profile() {
    for (profile, cap) in [
        (AdmissionProfile::Standard, 3),
        (AdmissionProfile::Light, 2),
        (AdmissionProfile::Television, 2),
    ] {
        let mut h = capped(true);
        h.send(0, vec![grid(profile, &[1, 2, 3, 4, 5, 6], None)]);
        h.advance_to(7_000);
        assert_eq!(open_times(&h).len(), cap, "{profile:?}");
        assert_eq!(h.peak_in_flight, cap, "{profile:?}");
        assert_eq!(in_flight(&h), cap, "{profile:?}");
    }
}

#[test]
fn disabled_cap_keeps_the_existing_schedule() {
    let mut h = capped(false);
    h.send(
        0,
        vec![grid(AdmissionProfile::Standard, &[1, 2, 3, 4, 5, 6], None)],
    );
    h.advance_to(7_000);
    let times: Vec<u64> = open_times(&h).iter().map(|(_, at)| *at).collect();
    assert_eq!(times, vec![0, 180, 360, 540, 720, 900]);
    assert_eq!(h.peak_in_flight, 6);
}

#[test]
fn spacing_is_unchanged_below_the_cap() {
    let mut h = capped(true);
    h.send(0, vec![grid(AdmissionProfile::Standard, &[1, 2, 3], None)]);
    h.advance_to(1_000);
    let times: Vec<u64> = open_times(&h).iter().map(|(_, at)| *at).collect();
    assert_eq!(times, vec![0, 180, 360]);
}

#[test]
fn fourth_camera_enters_only_after_a_real_first_frame() {
    let mut h = capped(true);
    let effects = h.send(
        0,
        vec![grid(AdmissionProfile::Standard, &[1, 2, 3, 4], None)],
    );
    let first = open_for(&effects, 1);
    h.advance_to(1_000);
    assert_eq!(open_times(&h).len(), 3);
    assert!(opens(&h.now(vec![Input::Opened(first.target)])).is_empty());
    let invalid = FrameInfo {
        rect_width: 0,
        ..frame()
    };
    assert!(opens(&h.send(1_500, vec![Input::FirstFrame(first.target, invalid)])).is_empty());
    assert_eq!(h.engine.stats().pending_opens, 2);
    assert_eq!(in_flight(&h), 3);
    let effects = h.send(2_000, vec![Input::FirstFrame(first.target, frame())]);
    assert_eq!(opens(&effects).len(), 1);
    assert_eq!(open_for(&effects, 4).source, source(4));
    assert_eq!(in_flight(&h), 3);
}

#[test]
fn failure_holds_the_slot_until_the_close_is_confirmed() {
    let mut h = capped(true);
    let effects = h.send(0, vec![grid(AdmissionProfile::Light, &[1, 2, 3], None)]);
    let first = open_for(&effects, 1);
    h.advance_to(1_000);
    assert_eq!(open_times(&h).len(), 2);
    let effects = h.send(
        1_200,
        vec![Input::Failure(first.target, FailureKind::ConnectionRefused)],
    );
    let pending = closes(&effects);
    assert_eq!(pending.len(), 1);
    assert!(opens(&effects).is_empty());
    assert_eq!(in_flight(&h), 2);
    let effects = h.send(1_300, vec![Input::Closed(pending[0])]);
    assert_eq!(open_for(&effects, 3).source, source(3));
}

#[test]
fn open_timeout_holds_the_slot_until_the_close_is_confirmed() {
    let mut h = capped(true);
    h.send(0, vec![grid(AdmissionProfile::Light, &[1, 2, 3], None)]);
    let before = h.advance_to(7_999);
    assert_eq!(opens(&before).len(), 1);
    let effects = h.advance_to(8_000);
    let pending = closes(&effects);
    assert_eq!(pending.len(), 1);
    assert!(opens(&effects).is_empty());
    let effects = h.send(8_100, vec![Input::Closed(pending[0])]);
    assert_eq!(open_for(&effects, 3).source, source(3));
}

#[test]
fn timed_out_opens_with_hung_closes_keep_the_cap() {
    let mut h = capped(true);
    h.send(0, vec![grid(AdmissionProfile::Light, &[1, 2, 3, 4], None)]);
    h.advance_to(8_400);
    assert_eq!(open_times(&h).len(), 2);
    assert_eq!(in_flight(&h), 2);
    let effects = h.advance_to(8_000 + DEFAULT_CLOSE_TIMEOUT.get());
    assert_eq!(opens(&effects).len(), 1);
    assert!(in_flight(&h) <= 2);
}

#[test]
fn focus_takes_the_next_free_slot() {
    let mut h = capped(true);
    let effects = h.send(
        0,
        vec![grid(AdmissionProfile::Standard, &[1, 2, 3, 4, 5], None)],
    );
    let first = open_for(&effects, 1);
    h.advance_to(1_000);
    h.send(
        1_100,
        vec![layout_with(
            2,
            settings(AdmissionProfile::Standard),
            [1, 2, 3, 4, 5].into_iter().map(slot).collect(),
            Some(5),
        )],
    );
    let effects = h.send(1_200, vec![Input::FirstFrame(first.target, frame())]);
    assert_eq!(
        opens(&effects)
            .iter()
            .map(|open| open.source.get())
            .collect::<Vec<_>>(),
        vec![5]
    );
}

#[test]
fn a_hung_camera_does_not_block_healthy_ones() {
    let off = trial(
        false,
        AdmissionProfile::Light,
        &[1, 2, 3, 4],
        7_000,
        |raw| (raw != 1).then_some(100),
    );
    let on = trial(true, AdmissionProfile::Light, &[1, 2, 3, 4], 7_000, |raw| {
        (raw != 1).then_some(100)
    });
    assert_eq!(off.entries.len(), 4);
    assert_eq!(on.entries.len(), 4);
    assert!(entry(&on, 4) < 1_500);
    assert_eq!(on.peak, 2);
}

fn outstanding_retries(h: &Harness, healthy: &[u64]) -> usize {
    let mut open: BTreeMap<(SessionId, Generation), u64> = BTreeMap::new();
    for (_, effect) in &h.log {
        match effect {
            Effect::Open(command) => {
                open.insert(
                    (command.target.session, command.target.generation),
                    command.source.get(),
                );
            }
            Effect::Close(target) => {
                open.remove(&(target.session, target.generation));
            }
            _ => {}
        }
    }
    open.values().filter(|raw| !healthy.contains(raw)).count()
}

#[test]
fn retrying_cameras_leave_a_slot_for_healthy_ones() {
    let mut h = capped(true);
    h.send(0, vec![grid(AdmissionProfile::Light, &[1, 2, 3], None)]);
    let reply = |open: &OpenCommand| {
        if open.source == source(3) || open.source == source(4) {
            Reply::Live
        } else {
            Reply::Silent
        }
    };
    let mut peak_retries = 0;
    for until in (500..=20_000).step_by(500) {
        h.pump(until, reply);
        if h.view(1).failures > 0 && h.view(2).failures > 0 {
            peak_retries = peak_retries.max(outstanding_retries(&h, &[3]));
        }
    }
    assert!(h.view(3).ready);
    assert_eq!(peak_retries, 1);
    let arrival = h.now + 1;
    h.send(
        arrival,
        vec![layout_with(
            2,
            settings(AdmissionProfile::Light),
            [1, 2, 3, 4].into_iter().map(slot).collect(),
            None,
        )],
    );
    h.pump(arrival + 300, reply);
    assert!(h.view(4).ready);
    assert!(outstanding_retries(&h, &[3, 4]) <= 1);
}

#[test]
fn retry_reservation_caps_failed_cameras_below_the_limit() {
    let mut h = capped(true);
    h.send(0, vec![grid(AdmissionProfile::Light, &[1, 2], None)]);
    let mut peak_after_failure = 0;
    for _ in 0..200 {
        let Some(due) = h.engine.next_due() else {
            break;
        };
        if due.get() > 60_000 {
            break;
        }
        let effects = h.send(due.get(), vec![Input::Tick]);
        let closed: Vec<Input> = closes(&effects).into_iter().map(Input::Closed).collect();
        if !closed.is_empty() {
            h.now(closed);
        }
        if h.state().sessions.iter().all(|view| view.failures > 0) {
            peak_after_failure = peak_after_failure.max(in_flight(&h));
        }
    }
    assert_eq!(peak_after_failure, 1);
}

#[test]
fn closing_an_opening_holds_the_slot_until_confirmed() {
    let mut h = capped(true);
    h.send(0, vec![grid(AdmissionProfile::Light, &[1, 2], None)]);
    h.advance_to(1_000);
    let effects = h.send(
        1_100,
        vec![layout_with(
            2,
            settings(AdmissionProfile::Light),
            vec![slot(6), slot(7)],
            None,
        )],
    );
    let pending = closes(&effects);
    assert_eq!(pending.len(), 2);
    assert!(opens(&effects).is_empty());
    assert_eq!(in_flight(&h), 2);
    let effects = h.send(1_200, vec![Input::Closed(pending[0])]);
    assert_eq!(open_for(&effects, 6).source, source(6));
    assert_eq!(in_flight(&h), 2);
}

#[test]
fn stranded_close_releases_the_slot() {
    let mut h = capped(true);
    h.send(0, vec![grid(AdmissionProfile::Light, &[1, 2], None)]);
    h.advance_to(1_000);
    h.send(
        1_100,
        vec![layout_with(
            2,
            settings(AdmissionProfile::Light),
            vec![slot(6), slot(7)],
            None,
        )],
    );
    let effects = h.advance_to(1_100 + DEFAULT_CLOSE_TIMEOUT.get() + 300);
    assert_eq!(opens(&effects).len(), 2);
    assert_eq!(h.engine.stats().stuck, 2);
}

#[test]
fn late_closed_releases_only_its_own_stuck_attempt() {
    let mut config = EngineConfig::new(EPOCH);
    config.open_cap = true;
    let mut h = Harness::new(config);
    h.send(
        0,
        vec![layout_with(
            1,
            settings(AdmissionProfile::Light),
            (1..=4).map(slot).collect(),
            None,
        )],
    );
    let closing = closes(&h.advance_to(17_999));
    assert_eq!(closing.len(), 2);
    assert_eq!(h.engine.stats().opens_in_flight, 2);
    assert_eq!(h.engine.stats().stuck, 0);
    assert_eq!(open_for(&h.advance_to(18_000), 3).source, source(3));
    assert_eq!(h.engine.stats().stuck, 1);
    assert_eq!(open_for(&h.advance_to(18_300), 4).source, source(4));
    assert_eq!(h.engine.stats().stuck, 2);
    assert!(!h.engine.stats().recovery);
    h.now(vec![Input::Closed(closing[0]), Input::Closed(closing[0])]);
    assert_eq!(h.engine.stats().stuck, 1);
    assert_eq!(h.engine.stats().opens_in_flight, 2);
}

#[test]
fn pause_releases_slots_after_close_confirmation() {
    let mut h = capped(true);
    h.send(
        0,
        vec![grid(AdmissionProfile::Standard, &[1, 2, 3, 4, 5], None)],
    );
    h.advance_to(1_000);
    let effects = h.send(1_100, vec![Input::Lifecycle { active: false }]);
    let pending = closes(&effects);
    assert_eq!(pending.len(), 3);
    assert_eq!(in_flight(&h), 3);
    h.now(pending.into_iter().map(Input::Closed).collect());
    assert_eq!(in_flight(&h), 0);
    let effects = h.send(1_200, vec![Input::Lifecycle { active: true }]);
    assert_eq!(opens(&effects).len(), 1);
    h.advance_to(3_000);
    assert_eq!(in_flight(&h), 3);
}

#[test]
fn shutdown_releases_slots_without_new_opens() {
    let mut h = capped(true);
    h.send(
        0,
        vec![grid(AdmissionProfile::Standard, &[1, 2, 3, 4, 5], None)],
    );
    h.advance_to(1_000);
    let effects = h.send(1_100, vec![Input::Shutdown]);
    let pending = closes(&effects);
    assert_eq!(pending.len(), 3);
    let effects = h.now(pending.into_iter().map(Input::Closed).collect());
    assert!(opens(&effects).is_empty());
    assert_eq!(in_flight(&h), 0);
    assert!(opens(&h.advance_to(5_000)).is_empty());
}

#[test]
fn reports_peak_and_fourth_entry_before_and_after() {
    let slow = |_: u64| Some(1_000);
    let cases = [
        (AdmissionProfile::Standard, false, 4, 540),
        (AdmissionProfile::Standard, true, 3, 1_000),
        (AdmissionProfile::Light, false, 4, 900),
        (AdmissionProfile::Light, true, 2, 1_300),
        (AdmissionProfile::Television, false, 3, 1_200),
        (AdmissionProfile::Television, true, 2, 1_400),
    ];
    for (profile, open_cap, peak, fourth) in cases {
        let result = trial(open_cap, profile, &[1, 2, 3, 4], 10_000, slow);
        println!(
            "profile={profile:?} open_cap={open_cap} peak={} fourth_entry_ms={}",
            result.peak,
            entry(&result, 4)
        );
        assert_eq!(result.peak, peak, "{profile:?} {open_cap}");
        assert_eq!(entry(&result, 4), fourth, "{profile:?} {open_cap}");
    }
}
