mod common;

use common::*;

#[test]
fn review_pause() {
    let mut h = Harness::standard();
    h.send(0, vec![layout(1, &[1, 2, 3], None)]);
    let fx = h.send(180, vec![Input::Lifecycle { active: false }]);
    assert!(opens(&fx).is_empty(), "{fx:?}");
}

#[test]
fn review_shutdown() {
    let mut h = Harness::standard();
    h.send(0, vec![layout(1, &[1, 2, 3], None)]);
    let fx = h.send(180, vec![Input::Shutdown]);
    assert!(opens(&fx).is_empty(), "{fx:?}");
}

#[test]
fn review_batch() {
    let mut h = Harness::standard();
    let fx = h.send(0, vec![layout(1, &[1], None), Input::Shutdown]);
    assert!(fx.is_empty(), "{fx:?}");
}

#[test]
fn review_late_tick() {
    let mut h = Harness::standard();
    h.send(0, vec![layout(1, &[1, 2, 3, 4], None)]);
    let fx = h.send(500, vec![Input::Tick]);
    assert_eq!(
        (opens(&fx).len(), h.engine.next_due()),
        (1, Some(Millis::new(680)))
    );
}

#[test]
fn review_starve() {
    let mut h = Harness::standard();
    h.send(0, vec![layout(1, &[1, 2], Some(2))]);
    for i in 1..=100 {
        let fx = h.send(i * 180 - 1, vec![layout(i + 1, &[1, i + 2], Some(i + 2))]);
        h.now(closes(&fx).into_iter().map(Input::Closed).collect());
        h.send(i * 180, vec![Input::Tick]);
    }
    assert!(
        h.log
            .iter()
            .any(|(_, fx)| matches!(fx, Effect::Open(a) if a.source == source(1))),
        "{:?}",
        h.engine.stats()
    );
}

#[test]
fn review_late_opened() {
    let mut h = Harness::standard();
    let a = opens(&h.send(0, vec![layout(1, &[1], None)]))[0];
    h.send(8001, vec![Input::Opened(a.target)]);
    assert_eq!(h.view(1).failure, Some(FailureCause::OpenTimeout));
}

#[test]
fn review_overflow() {
    let (mut h, _) = started_live(1);
    h.send(u64::MAX, vec![Input::Tick]);
    assert!(h.now(vec![Input::Tick]).is_empty());
}

#[test]
fn effects_superseded_by_close_in_the_same_batch_are_discarded() {
    let (mut h, open) = started_live(1);
    let fx = h.send(
        5_001,
        vec![Input::Failure(open.target, FailureKind::Unreachable)],
    );
    assert!(
        matches!(fx.as_slice(), [Effect::Close(target)] if target.generation == open.target.generation),
        "{fx:?}"
    );
}

#[test]
fn review_health() {
    let (mut h, _) = started_live(1);
    for t in [5000, 10000, 15000, 20000, 25000] {
        let Effect::ProbeHealth(p) = h.send(t, vec![Input::Tick])[0] else {
            panic!()
        };
        let mut s = healthy(t);
        s.signals.buffering = t == 5000 || t == 25000;
        let fx = h.now(vec![Input::Sample(p, s)]);
        assert!(h.view(1).ready, "{t} {fx:?} {:?}", h.view(1));
    }
}

#[test]
fn review_replay() {
    let mut h = Harness::standard();
    let b = h.batch(0, vec![layout(1, &[1], None)]);
    assert_eq!(h.engine.step(b.clone()), h.engine.step(b));
}

#[test]
fn replay_only_answers_the_last_identical_batch() {
    let mut h = Harness::standard();
    let first = h.batch(0, vec![layout(1, &[1, 2], None)]);
    let reply = h.engine.step(first.clone()).expect("first batch");
    h.sequence = first.sequence;
    let stats = h.engine.stats();
    let mut altered = first.clone();
    altered.events = vec![layout(2, &[], None)];
    assert_eq!(
        h.engine.step(altered),
        Err(EngineError::StaleSequence { last: 1, found: 1 })
    );
    assert_eq!(h.engine.stats(), stats);
    assert_eq!(h.engine.step(first.clone()), Ok(reply));
    assert_eq!(h.engine.stats(), stats);
    h.send(200, vec![Input::Tick]);
    assert_eq!(
        h.engine.step(first),
        Err(EngineError::StaleSequence { last: 2, found: 1 })
    );
}

#[test]
fn review_closing_unbounded() {
    let mut h = Harness::standard();
    for i in 1..=300 {
        h.send(i * 180, vec![layout(i, &[i], None)]);
    }
    assert!(h.engine.stats().sessions <= 256, "{:?}", h.engine.stats());
}

#[test]
fn unconfirmed_close_strands_the_camera_until_closed_arrives() {
    let (mut h, open) = started_live(1);
    let close = closes(&h.send(1_000, vec![layout(2, &[], None)]))[0];
    assert_eq!(h.engine.next_due(), Some(Millis::new(11_000)));
    h.advance_to(11_000);
    assert_eq!(h.engine.stats().stuck, 1);
    let mut effects = h.send(12_000, vec![layout(3, &[1], None)]);
    effects.extend(h.advance_to(60_000));
    assert!(opens(&effects).is_empty(), "{effects:?}");
    let view = h.view(1);
    assert_eq!(view.session, open.target.session);
    assert_eq!(view.status, SessionStatus::Error);
    assert_eq!(view.failure, Some(FailureCause::CloseTimeout));
    let ignored = h.engine.stats().ignored_events;
    h.now(vec![Input::Failure(open.target, FailureKind::Timeout)]);
    assert_eq!(h.engine.stats().ignored_events, ignored + 1);
    let effects = h.now(vec![Input::Closed(close)]);
    let reopened = open_for(&effects, 1);
    assert_eq!(reopened.target.generation, Generation::new(2));
    assert_eq!(h.engine.stats().stuck, 0);
}

#[test]
fn stranded_closes_beyond_the_limit_enter_recovery_without_reopening() {
    let mut h = Harness::standard();
    let mut revision = 0;
    let mut source_id = 0;
    while !h.engine.stats().recovery {
        revision += 1;
        source_id += 1;
        let at = h.now + 180;
        let effects = h.send(at, vec![layout(revision, &[source_id], None)]);
        for open in opens(&effects) {
            h.now(vec![
                Input::Opened(open.target),
                Input::FirstFrame(open.target, frame()),
            ]);
        }
        assert!(revision < 1_000);
    }
    assert!(h.state().recovery);
    assert_eq!(h.engine.stats().stuck, MAX_STUCK);
    let mut effects = h.send(h.now + 1_000, vec![layout(revision + 1, &[9_999], None)]);
    effects.extend(h.advance_to(h.now + 60_000));
    assert!(opens(&effects).is_empty(), "{effects:?}");
    let closing_window = DEFAULT_CLOSE_TIMEOUT.get().div_ceil(180) as usize;
    assert!(h.engine.stats().sessions <= MAX_STUCK + closing_window + 2);
}

#[test]
fn recheck_replay_after_failed_step_returns_cached_and_no_mutation() {
    let mut h = Harness::standard();
    let first = h.batch(0, vec![layout(1, &[1], None)]);
    let r1 = h.engine.step(first.clone()).unwrap();
    let mut bad = first.clone();
    bad.sequence = 2;
    bad.epoch = 99;
    assert!(h.engine.step(bad).is_err());
    assert_eq!(h.engine.step(first), Ok(r1));
}

#[test]
fn recheck_due_equal_now_with_pause_in_batch() {
    let (mut h, open) = started_live(1);
    h.send(
        100,
        vec![Input::Failure(open.target, FailureKind::Unreachable)],
    );
    let c = closes(&h.last)[0];
    h.now(vec![Input::Closed(c)]);
    let due = h.view(1).retry_at.unwrap().get();
    let fx = h.send(due, vec![Input::Lifecycle { active: false }]);
    assert!(opens(&fx).is_empty(), "{fx:?}");
    assert_eq!(h.engine.next_due(), None);
}

#[test]
fn recheck_aging_defeats_focus_in_tv_burst() {
    let mut h = Harness::standard();
    let tv = settings(AdmissionProfile::Television);
    let sources: Vec<u64> = (1..=16).collect();
    let slots = |s: &[u64]| s.iter().copied().map(slot).collect::<Vec<_>>();
    h.send(0, vec![layout_with(1, tv, slots(&sources), None)]);
    h.advance_to(2_000);
    let fx = h.send(2_400, vec![layout_with(2, tv, slots(&sources), Some(16))]);
    let admitted: Vec<_> = opens(&fx).iter().map(|o| o.source).collect();
    assert_eq!(
        admitted,
        vec![source(16)],
        "focused queued camera not admitted next"
    );
}

#[test]
fn focus_still_leads_among_aged_requests() {
    let mut h = Harness::standard();
    let tv = settings(AdmissionProfile::Television);
    let sources: Vec<u64> = (1..=4).collect();
    let slots = |s: &[u64]| s.iter().copied().map(slot).collect::<Vec<_>>();
    h.send(0, vec![layout_with(1, tv, slots(&sources), None)]);
    let fx = h.send(5_000, vec![layout_with(2, tv, slots(&sources), Some(4))]);
    assert_eq!(
        opens(&fx).iter().map(|o| o.source).collect::<Vec<_>>(),
        vec![source(4)]
    );
}

fn strand_until_recovery(h: &mut Harness) -> u64 {
    let mut revision = 0;
    let mut source_id = 0;
    while !h.engine.stats().recovery {
        revision += 1;
        source_id += 1;
        let at = h.now + 180;
        let effects = h.send(at, vec![layout(revision, &[source_id], None)]);
        for open in opens(&effects) {
            h.now(vec![
                Input::Opened(open.target),
                Input::FirstFrame(open.target, frame()),
            ]);
        }
        assert!(revision < 1_000);
    }
    revision
}

fn unconfirmed_closes(h: &Harness) -> Vec<Target> {
    h.log
        .iter()
        .filter_map(|(_, effect)| match effect {
            Effect::Close(target) => Some(*target),
            _ => None,
        })
        .collect()
}

#[test]
fn recheck_recovery_never_exits_after_all_closed() {
    let mut h = Harness::standard();
    let revision = strand_until_recovery(&mut h);
    for chunk in unconfirmed_closes(&h).chunks(32) {
        h.now(chunk.iter().copied().map(Input::Closed).collect());
    }
    let st = h.engine.stats();
    assert_eq!(st.stuck, 0);
    assert!(!h.state().recovery);
    let mut fx = h.send(h.now + 1_000, vec![layout(revision + 1, &[1, 2], None)]);
    fx.extend(h.advance_to(h.now + 30_000));
    assert!(
        !h.engine.stats().recovery,
        "recovery never clears; opens={}",
        opens(&fx).len()
    );
    assert_eq!(opens(&fx).len(), 2);
}

#[test]
fn recovery_keeps_admissions_frozen_until_stuck_drop_below_half() {
    let mut h = Harness::standard();
    strand_until_recovery(&mut h);
    h.advance_to(h.now + 20_000);
    let pending = unconfirmed_closes(&h);
    let stuck = h.engine.stats().stuck;
    let release = stuck - MAX_STUCK / 2;
    for chunk in pending[..release].chunks(32) {
        h.now(chunk.iter().copied().map(Input::Closed).collect());
    }
    assert_eq!(h.engine.stats().stuck, MAX_STUCK / 2);
    assert!(h.engine.stats().recovery);
    h.now(vec![Input::Closed(pending[release])]);
    assert!(!h.engine.stats().recovery);
}

#[test]
fn recheck_removed_owner_is_forgotten() {
    let mut h = Harness::standard();
    strand_until_recovery(&mut h);
    h.advance_to(h.now + 20_000);
    let tracked: Vec<_> = h.state().sessions.iter().map(|v| v.session).collect();
    let pending = unconfirmed_closes(&h);
    assert!(
        pending.iter().all(|close| tracked.contains(&close.session)),
        "session with unconfirmed Close was dropped from the table"
    );
    let ignored = h.engine.stats().ignored_events;
    h.now(vec![Input::Closed(pending[pending.len() - 1])]);
    assert_eq!(h.engine.stats().ignored_events, ignored);
}

#[test]
fn swaps_without_closed_stay_bounded_and_keep_every_owner() {
    let mut h = Harness::standard();
    for i in 1..=300 {
        let effects = h.send(i * 180, vec![layout(i, &[i], None)]);
        for open in opens(&effects) {
            h.now(vec![
                Input::Opened(open.target),
                Input::FirstFrame(open.target, frame()),
            ]);
        }
    }
    h.advance_to(h.now + 20_000);
    let closing_window = DEFAULT_CLOSE_TIMEOUT.get().div_ceil(180) as usize;
    let stats = h.engine.stats();
    assert!(
        stats.sessions <= MAX_STUCK + closing_window + 2,
        "{stats:?}"
    );
    let tracked: Vec<_> = h.state().sessions.iter().map(|v| v.session).collect();
    assert!(
        unconfirmed_closes(&h)
            .iter()
            .all(|close| tracked.contains(&close.session))
    );
    assert_eq!(stats.opens as usize, unconfirmed_closes(&h).len());
}

#[test]
fn recheck_late_sample_dropped_by_before_events_probe() {
    let (mut h, _) = started_live(1);
    let Effect::ProbeHealth(p) = h.send(5_000, vec![Input::Tick])[0] else {
        panic!()
    };
    let ignored = h.engine.stats().ignored_events;
    let fx = h.send(10_001, vec![Input::Sample(p, healthy(10_001))]);
    assert_eq!(
        h.engine.stats().ignored_events,
        ignored,
        "valid sample for outstanding probe ignored: {fx:?}"
    );
    assert!(matches!(fx.as_slice(), [Effect::ProbeHealth(next)] if next.op != p.op));
}

#[test]
fn recheck_stall_detected_when_reply_lags_probe_interval() {
    let (mut h, _) = started_live(1);
    let mut pending = None;
    let mut detected = None;
    for t in (5_000..=60_000).step_by(5_000) {
        let mut ev = vec![];
        if let Some(p) = pending.take() {
            ev.push(Input::Sample(p, frozen()));
        }
        let fx = h.send(t + 1, ev);
        pending = fx.iter().find_map(|e| match e {
            Effect::ProbeHealth(p) => Some(*p),
            _ => None,
        });
        if !h.view(1).ready {
            detected = Some(t);
            break;
        }
    }
    assert_eq!(h.view(1).failure, Some(FailureCause::Stalled));
    assert!(detected.is_some_and(|t| t <= 30_000), "{detected:?}");
}

#[test]
fn budget_change_superseded_by_failure_in_the_same_batch_is_discarded() {
    let mut h = Harness::standard();
    h.send(0, vec![layout(1, &[1, 2], None)]);
    let log = h.pump(1_000, |_| Reply::Live);
    let effects: Vec<Effect> = log.iter().map(|(_, effect)| *effect).collect();
    let other = open_for(&effects, 2).target;
    let fx = h.send(
        1_500,
        vec![
            layout(2, &[1, 2], Some(1)),
            Input::Failure(other, FailureKind::Unreachable),
        ],
    );
    assert!(
        matches!(fx.as_slice(), [Effect::Close(target)] if target.session == other.session),
        "{fx:?}"
    );
}

#[test]
fn published_state_keeps_every_referenced_slot_then_stuck_sessions() {
    let mut h = Harness::standard();
    let revision = strand_until_recovery(&mut h);
    h.advance_to(h.now + 20_000);
    let stuck: Vec<SessionId> = h
        .state()
        .sessions
        .iter()
        .filter(|view| view.failure == Some(FailureCause::CloseTimeout))
        .map(|view| view.session)
        .collect();
    assert!(stuck.len() >= MAX_STUCK);
    let full: Vec<u64> = (10_000..10_000 + MAX_PUBLISHED as u64).collect();
    h.send(h.now + 180, vec![layout(revision + 1, &full, None)]);
    assert!(h.engine.stats().sessions > MAX_PUBLISHED);
    let state = h.engine.state();
    assert_eq!(state.sessions.len(), MAX_PUBLISHED);
    assert!(state.recovery);
    let shown: BTreeSet<u64> = state.sessions.iter().map(|v| v.source.get()).collect();
    assert_eq!(shown, full.iter().copied().collect());
    assert!(state.sessions.is_sorted_by_key(|view| view.session));

    let partial = &full[..200];
    h.send(h.now + 180, vec![layout(revision + 2, partial, None)]);
    let state = h.engine.state();
    assert_eq!(state.sessions.len(), MAX_PUBLISHED);
    let referenced = state
        .sessions
        .iter()
        .filter(|v| partial.contains(&v.source.get()))
        .count();
    assert_eq!(referenced, partial.len());
    let kept: Vec<SessionId> = state
        .sessions
        .iter()
        .filter(|v| !partial.contains(&v.source.get()))
        .map(|v| v.session)
        .collect();
    assert_eq!(kept, stuck[..MAX_PUBLISHED - partial.len()]);
    assert!(state.sessions.is_sorted_by_key(|view| view.session));
}
