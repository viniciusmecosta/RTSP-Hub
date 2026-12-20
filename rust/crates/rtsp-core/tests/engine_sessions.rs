mod common;

use common::*;

#[test]
fn opens_focus_first_then_slot_order_with_admission_spacing() {
    let mut h = Harness::standard();
    let mut effects = h.send(0, vec![layout(1, &[10, 11, 12, 13], Some(12))]);
    effects.extend(h.advance_to(1_000));
    let order: Vec<u64> = opens(&effects).iter().map(|o| o.source.get()).collect();
    assert_eq!(order, vec![12, 10, 11, 13]);
    let times: Vec<u64> = h
        .log
        .iter()
        .filter(|(_, effect)| matches!(effect, Effect::Open(_)))
        .map(|(at, _)| *at)
        .collect();
    assert_eq!(times, vec![0, 180, 360, 540]);
    assert!(
        opens(&effects)
            .iter()
            .all(|o| o.target.generation == Generation::new(1))
    );
}

#[test]
fn camera_in_two_slots_uses_one_session_with_largest_box() {
    let mut config = EngineConfig::new(EPOCH);
    config.sized_textures = true;
    let mut h = Harness::new(config);
    let mut effects = h.send(
        0,
        vec![
            layout(1, &[5, 6, 5], None),
            Input::Resize {
                slot: 0,
                width: 320,
                height: 180,
            },
            Input::Resize {
                slot: 2,
                width: 640,
                height: 360,
            },
        ],
    );
    effects.extend(h.advance_to(500));
    assert_eq!(opens(&effects).len(), 2);
    assert_eq!(h.state().sessions.len(), 2);
    let open = open_for(&effects, 5);
    let effects = live(&mut h, &open);
    let expected = RenderSize::fit(1920, 1080, 640.0, 360.0).expect("valid fit");
    assert!(effects.contains(&Effect::SetTextureSize(
        Target {
            op: texture_op(&effects),
            ..open.target
        },
        expected
    )));
    let effects = h.now(vec![Input::Resize {
        slot: 2,
        width: 100,
        height: 100,
    }]);
    let shrunk = RenderSize::fit(1920, 1080, 320.0, 180.0).expect("valid fit");
    assert!(matches!(
        effects.as_slice(),
        [Effect::SetTextureSize(target, size)] if target.session == open.target.session && *size == shrunk
    ));
}

fn texture_op(effects: &[Effect]) -> rtsp_core::OpId {
    effects
        .iter()
        .find_map(|effect| match effect {
            Effect::SetTextureSize(target, _) => Some(target.op),
            _ => None,
        })
        .expect("texture effect")
}

#[test]
fn first_frame_requires_renderable_dimensions() {
    let mut h = Harness::standard();
    let effects = h.send(0, vec![layout(1, &[1], None)]);
    let open = open_for(&effects, 1);
    h.now(vec![Input::Opened(open.target)]);
    assert_eq!(h.view(1).status, SessionStatus::Playing);
    assert!(!h.view(1).ready);
    let tiny = FrameInfo {
        rect_width: 1,
        rect_height: 1,
        ..frame()
    };
    let empty = FrameInfo {
        width: 0,
        ..frame()
    };
    let effects = h.now(vec![
        Input::FirstFrame(open.target, tiny),
        Input::FirstFrame(open.target, empty),
    ]);
    assert!(effects.is_empty());
    assert!(!h.view(1).ready);
    assert!(h.view(1).frame_signal);
    let effects = h.now(vec![Input::FirstFrame(open.target, frame())]);
    assert!(h.view(1).ready);
    assert!(matches!(
        effects.as_slice(),
        [Effect::SetDecodeBudget(_, SkipFrame::Default)]
    ));
}

#[test]
fn transient_failure_closes_before_retrying_with_new_generation() {
    let (mut h, open) = started_live(1);
    let effects = h.send(
        1_000,
        vec![Input::Failure(open.target, FailureKind::Timeout)],
    );
    let close = closes(&effects);
    assert_eq!(close.len(), 1);
    assert_eq!(close[0].generation, open.target.generation);
    assert_ne!(close[0].op, open.target.op);
    let view = h.view(1);
    assert_eq!(view.status, SessionStatus::Reconnecting);
    assert_eq!(
        view.failure,
        Some(FailureCause::Reported(FailureKind::Timeout))
    );
    let retry_at = view.retry_at.expect("retry scheduled").get();
    assert!((3_000..=3_400).contains(&retry_at));
    assert!(opens(&h.advance_to(retry_at + 1_000)).is_empty());
    let effects = h.now(vec![Input::Closed(close[0])]);
    let reopened = open_for(&effects, 1);
    assert_eq!(reopened.target.generation, Generation::new(2));
    assert_eq!(h.view(1).reconnects, 1);
}

#[test]
fn closed_requires_close_op_and_retired_generation() {
    let (mut h, open) = started_live(1);
    let effects = h.send(500, vec![layout(2, &[], None)]);
    let close = closes(&effects)[0];
    let ignored = h.engine.stats().ignored_events;
    h.now(vec![Input::Closed(Target {
        op: open.target.op,
        ..close
    })]);
    h.now(vec![Input::Closed(Target {
        generation: Generation::new(9),
        ..close
    })]);
    assert_eq!(h.engine.stats().sessions, 1);
    assert_eq!(h.engine.stats().ignored_events, ignored + 2);
    h.now(vec![Input::Closed(close)]);
    assert_eq!(h.engine.stats().sessions, 0);
    assert_eq!(h.engine.stats().indexed_sources, 0);
}

#[test]
fn late_events_from_retired_generation_do_not_reactivate() {
    let (mut h, first) = started_live(1);
    let effects = h.send(
        1_000,
        vec![Input::Failure(first.target, FailureKind::Unreachable)],
    );
    let close = closes(&effects)[0];
    h.now(vec![Input::Closed(close)]);
    let effects = h.advance_to(5_000);
    let second = open_for(&effects, 1);
    assert_eq!(second.target.generation, Generation::new(2));
    let ignored = h.engine.stats().ignored_events;
    let effects = h.now(vec![
        Input::Opened(first.target),
        Input::FirstFrame(first.target, frame()),
        Input::Failure(first.target, FailureKind::Timeout),
        Input::Closed(close),
    ]);
    assert!(effects.is_empty());
    assert_eq!(h.engine.stats().ignored_events, ignored + 4);
    let view = h.view(1);
    assert!(!view.ready);
    assert_eq!(view.generation, Generation::new(2));
    assert_eq!(view.status, SessionStatus::Reconnecting);
}

#[test]
fn duplicate_events_are_idempotent() {
    let mut h = Harness::standard();
    let effects = h.send(0, vec![layout(1, &[1], None)]);
    let open = open_for(&effects, 1);
    h.send(1_000, vec![Input::Opened(open.target)]);
    let due = h.engine.next_due();
    h.send(2_000, vec![Input::Opened(open.target)]);
    assert_eq!(h.engine.next_due(), due);
    let first = h.now(vec![Input::FirstFrame(open.target, frame())]);
    let second = h.now(vec![Input::FirstFrame(open.target, frame())]);
    assert_eq!(first.len(), 1);
    assert!(second.is_empty());
    let effects = h.now(vec![
        Input::Failure(open.target, FailureKind::Timeout),
        Input::Failure(open.target, FailureKind::Timeout),
    ]);
    let close = closes(&effects);
    assert_eq!(close.len(), 1);
    h.now(vec![Input::Closed(close[0])]);
    let effects = h.now(vec![Input::Closed(close[0])]);
    assert!(effects.is_empty());
    assert_eq!(h.engine.stats().closes, 1);
    assert_eq!(h.view(1).status, SessionStatus::Reconnecting);
}

#[test]
fn permanent_failure_is_stable_until_new_revision() {
    let (mut h, open) = started_live(1);
    let effects = h.send(
        1_000,
        vec![Input::Failure(open.target, FailureKind::Authentication)],
    );
    h.now(vec![Input::Closed(closes(&effects)[0])]);
    let view = h.view(1);
    assert_eq!(view.status, SessionStatus::Error);
    assert_eq!(
        view.failure,
        Some(FailureCause::Reported(FailureKind::Authentication))
    );
    assert_eq!(h.engine.next_due(), None);
    let mut effects = h.advance_to(120_000);
    effects.extend(h.now(vec![Input::Lifecycle { active: false }]));
    effects.extend(h.now(vec![Input::Lifecycle { active: true }]));
    effects.extend(h.now(vec![layout(2, &[1], None)]));
    assert!(effects.is_empty());
    assert_eq!(h.view(1).status, SessionStatus::Error);
    let revised = SlotSpec {
        revision: 2,
        ..slot(1)
    };
    let effects = h.now(vec![layout_with(
        3,
        LayoutSettings::default(),
        vec![revised],
        None,
    )]);
    let reopened = open_for(&effects, 1);
    assert_eq!(reopened.revision, 2);
    assert_eq!(h.view(1).failures, 0);
    assert_eq!(h.view(1).failure, None);
}

#[test]
fn failure_of_one_camera_does_not_affect_others() {
    let mut h = Harness::standard();
    h.send(0, vec![layout(1, &[1, 2, 3], None)]);
    let log = h.pump(2_000, |_| Reply::Live);
    let effects: Vec<Effect> = log.iter().map(|(_, effect)| *effect).collect();
    let target = open_for(&effects, 2).target;
    let effects = h.send(
        2_500,
        vec![Input::Failure(target, FailureKind::ConnectionRefused)],
    );
    assert!(
        matches!(effects.as_slice(), [Effect::Close(close)] if close.session == target.session)
    );
    for raw in [1, 3] {
        let view = h.view(raw);
        assert!(view.ready);
        assert_eq!(view.status, SessionStatus::Playing);
        assert_eq!(view.failures, 0);
    }
    assert_eq!(h.view(2).status, SessionStatus::Reconnecting);
}

#[test]
fn stream_change_closes_before_opening_replacement() {
    let (mut h, open) = started_live(1);
    assert_eq!(open.stream, StreamKind::Sub);
    let main = LayoutSettings {
        manual_stream: Some(StreamKind::Main),
        ..LayoutSettings::default()
    };
    let effects = h.send(1_000, vec![layout_with(2, main, vec![slot(1)], None)]);
    assert!(opens(&effects).is_empty());
    let close = closes(&effects);
    assert_eq!(close.len(), 1);
    assert_eq!(close[0].generation, open.target.generation);
    let effects = h.now(vec![Input::Closed(close[0])]);
    let reopened = open_for(&effects, 1);
    assert_eq!(reopened.stream, StreamKind::Main);
    assert_eq!(reopened.target.generation, Generation::new(2));
    assert_eq!(h.view(1).failures, 0);
}

#[test]
fn focus_without_stream_change_keeps_surface() {
    let mut h = Harness::standard();
    h.send(0, vec![layout(1, &[1, 2], None)]);
    h.pump(1_000, |_| Reply::Live);
    let effects = h.send(1_500, vec![layout(2, &[1, 2], Some(1))]);
    assert!(opens(&effects).is_empty());
    assert!(closes(&effects).is_empty());
    let other = h.view(2).session;
    assert!(matches!(
        effects.as_slice(),
        [Effect::SetDecodeBudget(target, SkipFrame::NonRef)] if target.session == other
    ));
    assert!(h.view(1).ready && h.view(2).ready);
}

#[test]
fn focus_during_backoff_keeps_backoff_when_stream_is_unchanged() {
    let (mut h, open) = started_live(1);
    let effects = h.send(
        1_000,
        vec![Input::Failure(open.target, FailureKind::Timeout)],
    );
    h.now(vec![Input::Closed(closes(&effects)[0])]);
    let retry_at = h.view(1).retry_at;
    let effects = h.send(1_200, vec![layout(2, &[1], Some(1))]);
    assert!(effects.is_empty());
    assert_eq!(h.view(1).retry_at, retry_at);
    assert_eq!(h.view(1).failures, 1);
}

#[test]
fn focus_during_backoff_upgrading_stream_reopens_at_once() {
    let simple = LayoutSettings {
        simple_mode: true,
        ..LayoutSettings::default()
    };
    let mut h = Harness::standard();
    let effects = h.send(
        0,
        vec![layout_with(1, simple, vec![slot(1), slot(2)], None)],
    );
    let open = open_for(&effects, 1);
    assert_eq!(open.stream, StreamKind::Sub);
    live(&mut h, &open);
    let effects = h.send(
        1_000,
        vec![Input::Failure(open.target, FailureKind::Timeout)],
    );
    h.now(vec![Input::Closed(closes(&effects)[0])]);
    assert!(h.view(1).retry_at.is_some());
    let retry_at = h.view(1).retry_at.expect("backoff").get();
    let mut effects = h.send(
        1_100,
        vec![layout_with(2, simple, vec![slot(1), slot(2)], Some(1))],
    );
    effects.extend(h.advance_to(1_180));
    assert!(retry_at > 1_180);
    let reopened = open_for(&effects, 1);
    assert_eq!(reopened.stream, StreamKind::Main);
    assert_eq!(h.view(1).failures, 0);
    assert_eq!(h.view(1).retry_at, None);
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Stage {
    Queued,
    Opening,
    OpenedWithoutFrame,
    Live,
    Waiting,
    Closing,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Cancel {
    Pause,
    Leave,
}

fn reach(stage: Stage) -> (Harness, u64) {
    let mut h = Harness::standard();
    let effects = h.send(0, vec![layout(1, &[1, 2], None)]);
    if stage == Stage::Queued {
        assert_eq!(opens(&effects).len(), 1);
        return (h, 2);
    }
    let open = open_for(&effects, 1);
    match stage {
        Stage::Opening => {}
        Stage::OpenedWithoutFrame => {
            h.now(vec![Input::Opened(open.target)]);
        }
        Stage::Live | Stage::Waiting | Stage::Closing => {
            let effects = live(&mut h, &open);
            ack_budgets(&mut h, &effects);
            if stage != Stage::Live {
                let effects = h.now(vec![Input::Failure(open.target, FailureKind::Timeout)]);
                if stage == Stage::Waiting {
                    h.now(vec![Input::Closed(closes(&effects)[0])]);
                }
            }
        }
        Stage::Queued => unreachable!(),
    }
    (h, 1)
}

#[test]
fn cancellation_in_each_phase_closes_once_and_clears_deadlines() {
    let stages = [
        Stage::Queued,
        Stage::Opening,
        Stage::OpenedWithoutFrame,
        Stage::Live,
        Stage::Waiting,
        Stage::Closing,
    ];
    for stage in stages {
        for cancel in [Cancel::Pause, Cancel::Leave] {
            let (mut h, raw) = reach(stage);
            let session = h.view(raw).session;
            let outstanding: Vec<Target> = h
                .log
                .iter()
                .filter_map(|(_, effect)| match effect {
                    Effect::Close(target) => Some(*target),
                    _ => None,
                })
                .collect();
            let event = match cancel {
                Cancel::Pause => Input::Lifecycle { active: false },
                Cancel::Leave => layout(2, &[], None),
            };
            let effects = h.send(100, vec![event]);
            let own: Vec<Target> = closes(&effects)
                .into_iter()
                .filter(|close| close.session == session)
                .collect();
            let expected = usize::from(matches!(
                stage,
                Stage::Opening | Stage::OpenedWithoutFrame | Stage::Live
            ));
            assert_eq!(own.len(), expected, "{stage:?} {cancel:?}");
            assert!(
                effects
                    .iter()
                    .all(|effect| matches!(effect, Effect::Close(_))),
                "{stage:?} {cancel:?}"
            );
            let replies: Vec<Input> = outstanding
                .into_iter()
                .chain(closes(&effects))
                .map(Input::Closed)
                .collect();
            let mut after = h.now(replies);
            after.extend(h.advance_to(60_000));
            assert!(after.is_empty(), "{stage:?} {cancel:?} {after:?}");
            assert_eq!(h.engine.next_due(), None, "{stage:?} {cancel:?}");
            let stats = h.engine.stats();
            assert_eq!(stats.queued, 0);
            assert_eq!(stats.coordinator_queued, 0);
            assert_eq!(stats.pending_opens, 0);
            match cancel {
                Cancel::Pause => {
                    assert_eq!(h.view(raw).status, SessionStatus::Paused, "{stage:?}");
                    let resumed = h.send(70_000, vec![Input::Lifecycle { active: true }]);
                    assert_eq!(opens(&resumed).len(), 1, "{stage:?}");
                }
                Cancel::Leave => {
                    assert_eq!(stats.sessions, 0, "{stage:?}");
                    assert_eq!(stats.indexed_sources, 0, "{stage:?}");
                }
            }
        }
    }
}

fn tv() -> LayoutSettings {
    settings(AdmissionProfile::Television)
}

#[test]
fn reconnect_burst_respects_spacing_and_reopens_each_session_once() {
    let mut h = Harness::standard();
    let sources: Vec<u64> = (1..=8).collect();
    h.send(
        0,
        vec![layout_with(
            1,
            tv(),
            sources.iter().copied().map(slot).collect(),
            None,
        )],
    );
    h.pump(10_000, |_| Reply::Live);
    let initial: Vec<OpenCommand> = h
        .log
        .iter()
        .filter_map(|(_, effect)| match effect {
            Effect::Open(open) => Some(*open),
            _ => None,
        })
        .collect();
    assert_eq!(initial.len(), 8);
    let failures: Vec<Input> = initial
        .iter()
        .map(|open| Input::Failure(open.target, FailureKind::Timeout))
        .collect();
    let effects = h.send(20_000, failures);
    assert_eq!(closes(&effects).len(), 8);
    let log = h.pump(40_000, |_| Reply::Live);
    let reopened: Vec<(u64, OpenCommand)> = log
        .iter()
        .filter_map(|(at, effect)| match effect {
            Effect::Open(open) => Some((*at, *open)),
            _ => None,
        })
        .collect();
    assert_eq!(reopened.len(), 8);
    let sessions: BTreeSet<SessionId> = reopened.iter().map(|(_, o)| o.target.session).collect();
    assert_eq!(sessions.len(), 8);
    for pair in reopened.windows(2) {
        assert!(pair[1].0 - pair[0].0 >= 400);
    }
    assert!(
        reopened
            .iter()
            .all(|(_, o)| o.target.generation == Generation::new(2))
    );
    assert!(h.state().sessions.iter().all(|view| view.ready));
}

#[test]
fn repeated_failures_do_not_starve_late_slots() {
    let mut h = Harness::standard();
    let count = 100u64;
    let sources: Vec<u64> = (1..=count).collect();
    h.send(
        0,
        vec![layout_with(
            1,
            tv(),
            sources.iter().copied().map(slot).collect(),
            None,
        )],
    );
    let mut due: BTreeMap<SessionId, u64> = BTreeMap::new();
    let mut worst_wait = 0;
    let mut opened: BTreeMap<SessionId, u32> = BTreeMap::new();
    let mut pending: Vec<Effect> = h.last.clone();
    while h.now < 600_000 {
        for view in h.state().sessions {
            if let Some(retry_at) = view.retry_at {
                due.insert(view.session, retry_at.get());
            }
        }
        let mut events = Vec::new();
        for effect in pending.drain(..) {
            match effect {
                Effect::Open(open) => {
                    *opened.entry(open.target.session).or_default() += 1;
                    if let Some(retry_at) = due.remove(&open.target.session) {
                        worst_wait = worst_wait.max(h.now.saturating_sub(retry_at));
                    }
                    events.push(Input::Failure(open.target, FailureKind::Unreachable));
                }
                Effect::Close(target) => events.push(Input::Closed(target)),
                _ => {}
            }
        }
        if events.is_empty() {
            let next = h.engine.next_due().expect("pending work").get();
            pending = h.send(next, vec![Input::Tick]);
        } else {
            pending = h.now(events);
        }
    }
    assert_eq!(opened.len(), count as usize);
    assert!(opened.values().all(|opens| *opens >= 10), "{opened:?}");
    assert!(worst_wait <= count * 400, "worst wait {worst_wait}");
}

#[test]
fn hundred_cycles_return_tables_to_initial_size() {
    let mut h = Harness::standard();
    let initial = h.engine.stats();
    let mut revision = 0;
    for cycle in 0..100u64 {
        revision += 1;
        let base = cycle * 10;
        h.now(vec![layout(
            revision,
            &[base + 1, base + 2, base + 1, base + 3],
            None,
        )]);
        let until = h.now + 2_000;
        h.pump(until, |_| Reply::Live);
        assert_eq!(h.state().sessions.len(), 3);
        assert!(h.state().sessions.iter().all(|view| view.ready));
        revision += 1;
        h.now(vec![layout(revision, &[], None)]);
        let until = h.now + 1_000;
        h.pump(until, |_| Reply::Silent);
        let stats = h.engine.stats();
        assert_eq!(stats.sessions, initial.sessions);
        assert_eq!(stats.indexed_sources, initial.indexed_sources);
        assert_eq!(stats.queued, initial.queued);
        assert_eq!(stats.coordinator_queued, initial.coordinator_queued);
        assert_eq!(stats.coordinator_active, initial.coordinator_active);
        assert_eq!(stats.pending_opens, initial.pending_opens);
        assert_eq!(h.engine.next_due(), None);
        assert!(h.state().sessions.is_empty());
    }
    assert_eq!(h.engine.stats().opens, 300);
    assert_eq!(h.engine.stats().closes, 300);
}

#[test]
fn next_due_is_the_single_earliest_deadline() {
    let mut config = EngineConfig::new(EPOCH);
    config.first_frame_timeout = Millis::new(3_000);
    config.open_timeout = Millis::new(5_000);
    let mut h = Harness::new(config);
    let effects = h.send(0, vec![layout(1, &[1], None)]);
    let open = open_for(&effects, 1);
    assert_eq!(open.deadline, Some(Millis::new(5_000)));
    assert_eq!(h.engine.next_due(), Some(Millis::new(5_000)));
    h.send(1_000, vec![Input::Opened(open.target)]);
    assert_eq!(h.engine.next_due(), Some(Millis::new(4_000)));
    let effects = h.send(2_000, vec![Input::FirstFrame(open.target, frame())]);
    assert_eq!(h.engine.next_due(), Some(Millis::new(2_750)));
    ack_budgets(&mut h, &effects);
    assert_eq!(h.engine.next_due(), Some(Millis::new(7_000)));
    let effects = h.advance_to(7_000);
    assert!(matches!(effects.as_slice(), [Effect::ProbeHealth(_)]));
    assert_eq!(h.engine.next_due(), Some(Millis::new(12_000)));
}

#[test]
fn open_timeout_and_first_frame_timeout_are_distinct() {
    let mut config = EngineConfig::new(EPOCH);
    config.first_frame_timeout = Millis::new(3_000);
    config.open_timeout = Millis::new(5_000);
    let mut h = Harness::new(config);
    h.send(0, vec![layout(1, &[1, 2], None)]);
    let effects = h.advance_to(200);
    let second = open_for(&effects, 2);
    h.send(1_000, vec![Input::Opened(second.target)]);
    let effects = h.advance_to(5_000);
    assert_eq!(closes(&effects).len(), 2);
    assert_eq!(h.view(1).failure, Some(FailureCause::OpenTimeout));
    assert_eq!(h.view(2).failure, Some(FailureCause::FirstFrameTimeout));
    let at = h
        .log
        .iter()
        .filter(|(_, effect)| matches!(effect, Effect::Close(_)))
        .map(|(at, _)| *at)
        .collect::<Vec<_>>();
    assert_eq!(at, vec![4_000, 5_000]);
}

#[test]
fn decode_failure_while_opening_waits_and_labels_the_timeout() {
    let mut h = Harness::standard();
    let effects = h.send(0, vec![layout(1, &[1, 2], None)]);
    let first = open_for(&effects, 1);
    let effects = h.advance_to(200);
    let second = open_for(&effects, 2);
    let effects = h.send(
        500,
        vec![
            Input::Opened(first.target),
            Input::Failure(first.target, FailureKind::CodecFailure),
            Input::Failure(second.target, FailureKind::UnsupportedCodec),
        ],
    );
    assert!(closes(&effects).is_empty());
    assert_eq!(h.view(1).failure, None);
    let effects = h.advance_to(8_500);
    assert_eq!(closes(&effects).len(), 2);
    let codec = h.view(1);
    assert_eq!(
        codec.failure,
        Some(FailureCause::Reported(FailureKind::CodecFailure))
    );
    assert_eq!(codec.status, SessionStatus::Reconnecting);
    let unsupported = h.view(2);
    assert_eq!(
        unsupported.failure,
        Some(FailureCause::Reported(FailureKind::UnsupportedCodec))
    );
    assert_eq!(unsupported.status, SessionStatus::Error);
}

#[test]
fn decode_failure_before_first_frame_does_not_close_the_session() {
    let mut h = Harness::standard();
    let effects = h.send(0, vec![layout(1, &[1], None)]);
    let open = open_for(&effects, 1);
    let effects = h.send(
        100,
        vec![
            Input::Opened(open.target),
            Input::Failure(open.target, FailureKind::MalformedStream),
            Input::FirstFrame(open.target, frame()),
        ],
    );
    assert!(closes(&effects).is_empty());
    let view = h.view(1);
    assert!(view.ready);
    assert_eq!(view.failure, None);
    let ignored = h.engine.stats().ignored_events;
    let effects = h.send(
        200,
        vec![Input::Failure(open.target, FailureKind::CodecFailure)],
    );
    assert!(closes(&effects).is_empty());
    assert!(h.view(1).ready);
    assert_eq!(h.engine.stats().ignored_events, ignored + 1);
}

#[test]
fn permanent_decode_failure_is_not_overwritten_by_retryable_codec_failure() {
    let mut h = Harness::standard();
    let effects = h.send(0, vec![layout(1, &[1, 2, 3], None)]);
    let first = open_for(&effects, 1);
    let effects = h.advance_to(200);
    let second = open_for(&effects, 2);
    let effects = h.advance_to(400);
    let third = open_for(&effects, 3);
    let effects = h.send(
        500,
        vec![
            Input::Failure(first.target, FailureKind::UnsupportedCodec),
            Input::Failure(first.target, FailureKind::CodecFailure),
            Input::Failure(second.target, FailureKind::MalformedStream),
            Input::Failure(second.target, FailureKind::CodecFailure),
            Input::Failure(third.target, FailureKind::CodecFailure),
            Input::Failure(third.target, FailureKind::UnsupportedCodec),
        ],
    );
    assert!(closes(&effects).is_empty());
    let effects = h.advance_to(8_500);
    assert_eq!(closes(&effects).len(), 3);
    let unsupported = h.view(1);
    assert_eq!(unsupported.status, SessionStatus::Error);
    assert_eq!(
        unsupported.failure,
        Some(FailureCause::Reported(FailureKind::UnsupportedCodec))
    );
    assert_eq!(unsupported.retry_at, None);
    let malformed = h.view(2);
    assert_eq!(malformed.status, SessionStatus::Error);
    assert_eq!(
        malformed.failure,
        Some(FailureCause::Reported(FailureKind::MalformedStream))
    );
    assert_eq!(malformed.retry_at, None);
    let upgraded = h.view(3);
    assert_eq!(upgraded.status, SessionStatus::Error);
    assert_eq!(
        upgraded.failure,
        Some(FailureCause::Reported(FailureKind::UnsupportedCodec))
    );
    assert_eq!(upgraded.retry_at, None);
}

#[test]
fn reported_timeout_while_opening_promotes_recorded_decode_failure() {
    let mut h = Harness::standard();
    let effects = h.send(0, vec![layout(1, &[1, 2], None)]);
    let first = open_for(&effects, 1);
    let effects = h.advance_to(200);
    let second = open_for(&effects, 2);
    let effects = h.send(
        500,
        vec![
            Input::Failure(first.target, FailureKind::UnsupportedCodec),
            Input::Failure(second.target, FailureKind::CodecFailure),
        ],
    );
    assert!(closes(&effects).is_empty());
    let effects = h.send(
        7_900,
        vec![
            Input::Failure(first.target, FailureKind::Timeout),
            Input::Failure(second.target, FailureKind::Timeout),
        ],
    );
    assert_eq!(closes(&effects).len(), 2);
    let unsupported = h.view(1);
    assert_eq!(unsupported.status, SessionStatus::Error);
    assert_eq!(
        unsupported.failure,
        Some(FailureCause::Reported(FailureKind::UnsupportedCodec))
    );
    assert_eq!(unsupported.retry_at, None);
    let codec = h.view(2);
    assert_eq!(codec.status, SessionStatus::Reconnecting);
    assert_eq!(
        codec.failure,
        Some(FailureCause::Reported(FailureKind::CodecFailure))
    );
    assert!(codec.retry_at.is_some());
}

#[test]
fn default_first_frame_timeout_is_eight_seconds() {
    let mut h = Harness::standard();
    let effects = h.send(0, vec![layout(1, &[1], None)]);
    let open = open_for(&effects, 1);
    assert_eq!(open.deadline, Some(Millis::new(8_000)));
    h.send(500, vec![Input::Opened(open.target)]);
    assert_eq!(h.engine.next_due(), Some(Millis::new(8_500)));
}

#[test]
fn invalid_batches_are_rejected_without_mutation() {
    let mut h = Harness::standard();
    h.send(1_000, vec![layout(1, &[1], None)]);
    let state = h.state();
    let stats = h.engine.stats();
    let mut wrong_version = h.batch(1_100, vec![layout(2, &[], None)]);
    wrong_version.version = 2;
    let mut wrong_epoch = h.batch(1_100, vec![layout(2, &[], None)]);
    wrong_epoch.epoch = 8;
    let mut stale = h.batch(1_100, vec![layout(2, &[], None)]);
    stale.sequence = h.sequence;
    let regression = h.batch(900, vec![layout(2, &[], None)]);
    let crowded = h.batch(1_100, vec![Input::Tick; 65]);
    let wide = h.batch(
        1_100,
        vec![layout_with(
            2,
            LayoutSettings::default(),
            vec![slot(1); 257],
            None,
        )],
    );
    let outside = h.batch(
        1_100,
        vec![
            layout(2, &[], None),
            Input::Resize {
                slot: 300,
                width: 1,
                height: 1,
            },
        ],
    );
    let results = [
        wrong_version,
        wrong_epoch,
        stale,
        regression,
        crowded,
        wide,
        outside,
    ]
    .into_iter()
    .map(|batch| h.engine.step(batch).map(|_| ()))
    .collect::<Vec<_>>();
    assert_eq!(
        results,
        vec![
            Err(EngineError::UnsupportedVersion {
                expected: 1,
                found: 2
            }),
            Err(EngineError::EpochMismatch {
                expected: EPOCH,
                found: 8
            }),
            Err(EngineError::StaleSequence { last: 1, found: 1 }),
            Err(EngineError::ClockRegression {
                last: Millis::new(1_000),
                found: Millis::new(900)
            }),
            Err(EngineError::TooManyEvents {
                limit: 64,
                found: 65
            }),
            Err(EngineError::TooManySlots {
                limit: 256,
                found: 257
            }),
            Err(EngineError::InvalidSlot {
                limit: 256,
                found: 300
            }),
        ]
    );
    assert_eq!(h.state(), state);
    assert_eq!(h.engine.stats(), stats);
    let effects = h.send(1_100, vec![layout(2, &[], None)]);
    assert_eq!(closes(&effects).len(), 1);
}

#[test]
fn zero_timeouts_are_rejected() {
    let mut config = EngineConfig::new(EPOCH);
    config.open_timeout = Millis::ZERO;
    assert!(matches!(Engine::new(config), Err(EngineError::ZeroTimeout)));
}

#[test]
fn pending_opens_count_real_opens_without_outcome() {
    let mut h = Harness::standard();
    h.send(0, vec![layout(1, &[1, 2, 3], None)]);
    let effects = h.advance_to(400);
    let mut all = h.log.iter().map(|(_, effect)| *effect).collect::<Vec<_>>();
    all.extend(effects);
    assert_eq!(h.engine.stats().pending_opens, 3);
    assert_eq!(h.state().pending_opens, 3);
    h.now(vec![Input::Opened(open_for(&all, 1).target)]);
    assert_eq!(h.engine.stats().pending_opens, 2);
    h.now(vec![Input::FirstFrame(open_for(&all, 2).target, frame())]);
    assert_eq!(h.engine.stats().pending_opens, 1);
    h.now(vec![Input::Failure(
        open_for(&all, 3).target,
        FailureKind::Timeout,
    )]);
    assert_eq!(h.engine.stats().pending_opens, 0);
}

#[test]
fn shutdown_closes_once_withdraws_queue_and_drains() {
    let mut h = Harness::standard();
    let effects = h.send(0, vec![layout(1, &[1, 2, 3], None)]);
    let open = open_for(&effects, 1);
    assert_eq!(h.engine.stats().queued, 2);
    let effects = h.send(50, vec![Input::Shutdown, Input::Shutdown]);
    let close = closes(&effects);
    assert_eq!(close.len(), 1);
    assert_eq!(close[0].session, open.target.session);
    assert_eq!(h.engine.stats().coordinator_queued, 0);
    assert_eq!(h.engine.stats().queued, 0);
    let effects = h.now(vec![
        layout(2, &[4], None),
        Input::Lifecycle { active: true },
        Input::Opened(open.target),
    ]);
    assert!(effects.is_empty());
    h.now(vec![Input::Closed(close[0])]);
    assert_eq!(h.engine.stats().sessions, 0);
    assert!(h.advance_to(60_000).is_empty());
    assert_eq!(h.engine.next_due(), None);
}

#[test]
fn stalled_playback_is_closed_and_retried() {
    let (mut h, open) = started_live(1);
    let mut closed = None;
    for _ in 0..10 {
        let effects = h.advance_to(h.engine.next_due().expect("health due").get());
        if let Some(Effect::ProbeHealth(target)) = effects.first() {
            let effects = h.now(vec![Input::Sample(*target, frozen())]);
            if let Some(close) = closes(&effects).first() {
                closed = Some((h.now, *close));
                break;
            }
        }
    }
    let (at, close) = closed.expect("stall detected");
    assert_eq!(close.generation, open.target.generation);
    assert!(at >= 20_000);
    assert_eq!(h.view(1).failure, Some(FailureCause::Stalled));
    assert_eq!(h.view(1).status, SessionStatus::Reconnecting);
}

#[test]
fn stale_probe_sample_is_ignored() {
    let (mut h, open) = started_live(1);
    let effects = h.advance_to(5_000);
    let Some(Effect::ProbeHealth(probe)) = effects.first().copied() else {
        panic!("probe expected");
    };
    let ignored = h.engine.stats().ignored_events;
    h.now(vec![Input::Sample(
        Target {
            op: open.target.op,
            ..probe
        },
        frozen(),
    )]);
    assert_eq!(h.engine.stats().ignored_events, ignored + 1);
    h.now(vec![Input::Sample(probe, healthy(5_000))]);
    assert!(h.view(1).ready);
}

#[test]
fn latency_resync_requires_two_valid_readings() {
    let mut config = EngineConfig::new(EPOCH);
    config.live_tuning = true;
    let mut h = Harness::new(config);
    let effects = h.send(0, vec![layout(1, &[1], None)]);
    let open = open_for(&effects, 1);
    assert!(open.options.live_tuning);
    let effects = live(&mut h, &open);
    ack_budgets(&mut h, &effects);
    let lagging = |now: u64| Sample {
        buffered_seconds: Some(3.0),
        ..healthy(now)
    };
    let missing = |now: u64| Sample {
        buffered_seconds: None,
        ..healthy(now)
    };
    let mut results = Vec::new();
    for sample in [lagging as fn(u64) -> Sample, missing, lagging] {
        let effects = h.advance_to(h.engine.next_due().expect("due").get());
        let Some(Effect::ProbeHealth(probe)) = effects.first().copied() else {
            panic!("probe expected");
        };
        let effects = h.now(vec![Input::Sample(probe, sample(h.now))]);
        results.push(closes(&effects).len());
    }
    assert_eq!(results, vec![0, 0, 1]);
    assert_eq!(h.view(1).failure, Some(FailureCause::LatencyResync));
}

#[test]
fn missing_secret_is_a_stable_typed_failure() {
    let mut h = Harness::standard();
    let effects = h.send(0, vec![layout(1, &[1], None)]);
    let open = open_for(&effects, 1);
    let effects = h.now(vec![Input::EffectResult(
        open.target,
        EffectOutcome::Failed(EffectError::MissingSecret),
    )]);
    let close = closes(&effects);
    assert_eq!(close.len(), 1);
    h.now(vec![Input::Closed(close[0])]);
    assert_eq!(h.view(1).status, SessionStatus::Error);
    assert_eq!(h.view(1).failure, Some(FailureCause::MissingSecret));
    assert!(h.advance_to(60_000).is_empty());
}

#[test]
fn retry_disabled_turns_transient_failure_into_stable_error() {
    let mut config = EngineConfig::new(EPOCH);
    config.retry_enabled = false;
    let mut h = Harness::new(config);
    let effects = h.send(0, vec![layout(1, &[1], None)]);
    let open = open_for(&effects, 1);
    let effects = h.now(vec![Input::Failure(open.target, FailureKind::Timeout)]);
    h.now(vec![Input::Closed(closes(&effects)[0])]);
    assert_eq!(h.view(1).status, SessionStatus::Error);
    assert!(h.advance_to(60_000).is_empty());
}

#[test]
fn identical_inputs_replay_identically() {
    let run = || {
        let mut h = Harness::new(EngineConfig {
            jitter_seed: 42,
            ..EngineConfig::new(EPOCH)
        });
        h.send(0, vec![layout(1, &[1, 2, 3], None)]);
        h.pump(30_000, |open| {
            if open.source == source(2) {
                Reply::Fail(FailureKind::Timeout)
            } else {
                Reply::Live
            }
        })
    };
    assert_eq!(run(), run());
}

#[test]
fn page_revision_older_than_current_is_ignored() {
    let mut h = Harness::standard();
    h.send(0, vec![layout(5, &[1], None)]);
    let effects = h.now(vec![layout(4, &[], None)]);
    assert!(effects.is_empty());
    assert_eq!(h.engine.stats().sessions, 1);
}

#[test]
fn stream_change_refreshes_failed_session_and_reports_effective_stream() {
    let mut h = Harness::standard();
    let effects = h.send(0, vec![layout(1, &[1], None)]);
    let open = open_for(&effects, 1);
    assert_eq!(open.stream, StreamKind::Sub);
    let effects = h.send(
        100,
        vec![Input::Failure(open.target, FailureKind::NotFound)],
    );
    let close = closes(&effects);
    assert_eq!(close.len(), 1);
    h.send(200, vec![Input::Closed(close[0])]);
    assert_eq!(h.view(1).status, SessionStatus::Error);
    assert_eq!(h.view(1).stream, StreamKind::Sub);
    assert_eq!(
        h.view(1).failure,
        Some(FailureCause::Reported(FailureKind::NotFound))
    );

    let settings = LayoutSettings {
        manual_stream: Some(StreamKind::Main),
        ..LayoutSettings::default()
    };
    let effects = h.send(300, vec![layout_with(2, settings, vec![slot(1)], None)]);
    let reopened = open_for(&effects, 1);
    assert_eq!(reopened.stream, StreamKind::Main);
    assert_eq!(reopened.target.generation, Generation::new(2));
    assert_eq!(h.view(1).stream, StreamKind::Main);
    assert_eq!(h.view(1).status, SessionStatus::Connecting);
    assert_eq!(h.view(1).failure, None);
    live(&mut h, &reopened);
    assert!(h.view(1).ready);
    assert_eq!(h.view(1).status, SessionStatus::Playing);
    assert_eq!(h.view(1).stream, StreamKind::Main);
}

#[test]
fn failed_session_keeps_failed_stream_when_switch_is_noop_or_stuck() {
    let mut h = Harness::standard();
    let main_only = SlotSpec {
        source: source(1),
        visible: true,
        has_sub_stream: false,
        revision: 1,
    };
    let effects = h.send(
        0,
        vec![layout_with(
            1,
            LayoutSettings::default(),
            vec![main_only],
            None,
        )],
    );
    let open = open_for(&effects, 1);
    assert_eq!(open.stream, StreamKind::Main);
    let effects = h.send(
        100,
        vec![Input::Failure(open.target, FailureKind::NotFound)],
    );
    h.send(200, vec![Input::Closed(closes(&effects)[0])]);
    assert_eq!(h.view(1).status, SessionStatus::Error);
    assert_eq!(h.view(1).stream, StreamKind::Main);

    let sd_settings = LayoutSettings {
        manual_stream: Some(StreamKind::Sub),
        ..LayoutSettings::default()
    };
    let effects = h.send(
        300,
        vec![layout_with(2, sd_settings, vec![main_only], None)],
    );
    assert!(opens(&effects).is_empty());
    assert_eq!(h.view(1).status, SessionStatus::Error);
    assert_eq!(h.view(1).stream, StreamKind::Main);

    let mut stuck = Harness::standard();
    let effects = stuck.send(0, vec![layout(1, &[2], None)]);
    let sub_open = open_for(&effects, 2);
    live(&mut stuck, &sub_open);
    let hd_settings = LayoutSettings {
        manual_stream: Some(StreamKind::Main),
        ..LayoutSettings::default()
    };
    let effects = stuck.send(500, vec![layout_with(2, hd_settings, vec![slot(2)], None)]);
    assert_eq!(closes(&effects).len(), 1);
    assert_eq!(stuck.view(2).stream, StreamKind::Sub);
    stuck.advance_to(11_000);
    assert_eq!(stuck.view(2).status, SessionStatus::Error);
    assert_eq!(stuck.view(2).failure, Some(FailureCause::CloseTimeout));
    assert_eq!(stuck.view(2).stream, StreamKind::Sub);
}
