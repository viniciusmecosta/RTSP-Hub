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
