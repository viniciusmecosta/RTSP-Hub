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
