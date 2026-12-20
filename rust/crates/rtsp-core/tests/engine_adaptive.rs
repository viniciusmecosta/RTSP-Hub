mod common;

use std::cell::Cell;

use common::*;

struct VirtualClock(Cell<u64>);

impl VirtualClock {
    fn new(start: u64) -> Self {
        Self(Cell::new(start))
    }

    fn set(&self, ms: u64) {
        self.0.set(ms);
    }

    fn advance(&self, delta: u64) {
        self.0.set(self.0.get().saturating_add(delta));
    }
}

impl Clock for VirtualClock {
    fn now(&self) -> Millis {
        Millis::new(self.0.get())
    }
}

fn adaptive_harness(sized_textures: bool, open_cap: bool) -> Harness {
    let mut config = EngineConfig::new(EPOCH);
    config.adaptive = true;
    config.sized_textures = sized_textures;
    config.open_cap = open_cap;
    Harness::new(config)
}

fn quality_auto_settings(profile: AdmissionProfile) -> LayoutSettings {
    LayoutSettings {
        profile,
        resource_mode: ResourceMode::Quality,
        default_stream_mode: DefaultStreamMode::Auto,
        simple_mode: false,
        desktop: true,
        manual_stream: None,
        buffer: Millis::new(400),
    }
}

fn proc_metrics(sample: AdaptiveSample) -> Input {
    Input::Metrics(MetricsSample {
        session: None,
        sample,
    })
}

fn session_metrics(view: SessionView, sample: AdaptiveSample) -> Input {
    Input::Metrics(MetricsSample {
        session: Some((view.session, view.generation)),
        sample,
    })
}

fn drops(dropped: u32, total: u32) -> AdaptiveSample {
    AdaptiveSample {
        dropped_frames: Some(dropped),
        total_frames: Some(total),
        ..AdaptiveSample::default()
    }
}

fn queue(p95_us: u64, interval_us: u64) -> AdaptiveSample {
    AdaptiveSample {
        render_queue_p95_us: Some(p95_us),
        frame_interval_us: Some(interval_us),
        ..AdaptiveSample::default()
    }
}

fn both(dropped: u32, total: u32, p95_us: u64, interval_us: u64) -> AdaptiveSample {
    AdaptiveSample {
        dropped_frames: Some(dropped),
        total_frames: Some(total),
        render_queue_p95_us: Some(p95_us),
        frame_interval_us: Some(interval_us),
        ..AdaptiveSample::default()
    }
}

fn bring_all_live(h: &mut Harness, until: u64) {
    h.pump(until, |_| Reply::Live);
}

fn feed_windows(
    h: &mut Harness,
    windows: usize,
    sample: AdaptiveSample,
    reply: &impl Fn(&OpenCommand) -> Reply,
) {
    let mut pending = Vec::new();
    for _ in 0..windows {
        let target = h.now + WINDOW_DURATION.get();
        while let Some(due) = h.engine.next_due() {
            if due.get() >= target {
                break;
            }
            let fx = h.send(due.get(), vec![Input::Tick]);
            pending.extend(fx);
            drain_pending(h, &mut pending, reply);
        }
        let fx = h.send(target, vec![proc_metrics(sample)]);
        pending.extend(fx);
        drain_pending(h, &mut pending, reply);
    }
}

fn drain_pending(
    h: &mut Harness,
    pending: &mut Vec<Effect>,
    reply: &impl Fn(&OpenCommand) -> Reply,
) {
    while !pending.is_empty() {
        let events: Vec<Input> = pending
            .drain(..)
            .flat_map(|effect| respond(effect, h.now, reply))
            .collect();
        if events.is_empty() {
            break;
        }
        for chunk in events.chunks(32) {
            pending.extend(h.now(chunk.to_vec()));
        }
    }
}

#[test]
fn missing_sensors_and_unreliable_denominators_disable_signals() {
    let clock = VirtualClock::new(0);
    let mut ctrl = AdaptiveController::started_at(true, clock.now());

    for sample in [
        AdaptiveSample::default(),
        AdaptiveSample {
            dropped_frames: Some(50),
            total_frames: None,
            ..AdaptiveSample::default()
        },
        AdaptiveSample {
            dropped_frames: Some(50),
            total_frames: Some(0),
            ..AdaptiveSample::default()
        },
        AdaptiveSample {
            render_queue_p95_us: Some(500_000),
            frame_interval_us: None,
            ..AdaptiveSample::default()
        },
        AdaptiveSample {
            render_queue_p95_us: Some(500_000),
            frame_interval_us: Some(0),
            ..AdaptiveSample::default()
        },
    ] {
        for _ in 0..6 {
            clock.advance(WINDOW_DURATION.get());
            ctrl.record_with_clock(&clock, sample);
            ctrl.advance_with_clock(&clock);
            assert_eq!(ctrl.step(), AdaptiveStep::None);
            assert_eq!(ctrl.reason(), AdaptiveReason::None);
            assert_eq!(ctrl.next_due(), None);
        }
    }
}

#[test]
fn exact_thresholds_for_drops_and_render_queue() {
    let clock = VirtualClock::new(0);
    let mut ctrl = AdaptiveController::started_at(true, clock.now());
    clock.set(WARMUP_DURATION.get());

    for _ in 0..6 {
        clock.advance(WINDOW_DURATION.get());
        ctrl.record_with_clock(&clock, drops(3, 100));
        ctrl.advance_with_clock(&clock);
    }
    assert_eq!(ctrl.step(), AdaptiveStep::None);

    for _ in 0..2 {
        clock.advance(WINDOW_DURATION.get());
        ctrl.record_with_clock(&clock, drops(31, 1000));
        ctrl.advance_with_clock(&clock);
    }
    assert_eq!(ctrl.step(), AdaptiveStep::None);

    clock.advance(WINDOW_DURATION.get());
    ctrl.record_with_clock(&clock, drops(31, 1000));
    ctrl.advance_with_clock(&clock);
    assert_eq!(ctrl.step(), AdaptiveStep::DeferAndSpace);
    assert_eq!(ctrl.reason(), AdaptiveReason::FrameDrops);

    for _ in 0..14 {
        clock.advance(WINDOW_DURATION.get());
        ctrl.record_with_clock(&clock, drops(1, 100));
        ctrl.advance_with_clock(&clock);
    }
    assert_eq!(ctrl.step(), AdaptiveStep::DeferAndSpace);

    for _ in 0..11 {
        clock.advance(WINDOW_DURATION.get());
        ctrl.record_with_clock(&clock, drops(9, 1000));
        ctrl.advance_with_clock(&clock);
    }
    assert_eq!(ctrl.step(), AdaptiveStep::DeferAndSpace);

    clock.advance(WINDOW_DURATION.get());
    ctrl.record_with_clock(&clock, drops(9, 1000));
    ctrl.advance_with_clock(&clock);
    assert_eq!(ctrl.step(), AdaptiveStep::None);
    assert_eq!(ctrl.reason(), AdaptiveReason::None);

    let interval = 16_667u64;
    let clock_q = VirtualClock::new(0);
    let mut ctrl_q = AdaptiveController::started_at(true, clock_q.now());
    clock_q.set(WARMUP_DURATION.get());

    for _ in 0..6 {
        clock_q.advance(WINDOW_DURATION.get());
        ctrl_q.record_with_clock(&clock_q, queue(interval * 2, interval));
        ctrl_q.advance_with_clock(&clock_q);
    }
    assert_eq!(ctrl_q.step(), AdaptiveStep::None);

    for _ in 0..3 {
        clock_q.advance(WINDOW_DURATION.get());
        ctrl_q.record_with_clock(&clock_q, queue(interval * 2 + 1, interval));
        ctrl_q.advance_with_clock(&clock_q);
    }
    assert_eq!(ctrl_q.step(), AdaptiveStep::DeferAndSpace);
    assert_eq!(ctrl_q.reason(), AdaptiveReason::RenderQueue);

    for _ in 0..14 {
        clock_q.advance(WINDOW_DURATION.get());
        ctrl_q.record_with_clock(&clock_q, queue(interval, interval));
        ctrl_q.advance_with_clock(&clock_q);
    }
    assert_eq!(ctrl_q.step(), AdaptiveStep::DeferAndSpace);

    for _ in 0..11 {
        clock_q.advance(WINDOW_DURATION.get());
        ctrl_q.record_with_clock(&clock_q, queue(interval - 1, interval));
        ctrl_q.advance_with_clock(&clock_q);
    }
    assert_eq!(ctrl_q.step(), AdaptiveStep::DeferAndSpace);

    clock_q.advance(WINDOW_DURATION.get());
    ctrl_q.record_with_clock(&clock_q, queue(interval - 1, interval));
    ctrl_q.advance_with_clock(&clock_q);
    assert_eq!(ctrl_q.step(), AdaptiveStep::None);
    assert_eq!(ctrl_q.reason(), AdaptiveReason::None);
}

#[test]
fn combined_reason_and_minimum_interval_prevent_flapping() {
    let clock = VirtualClock::new(0);
    let mut ctrl = AdaptiveController::started_at(true, clock.now());
    clock.set(WARMUP_DURATION.get());

    for _ in 0..3 {
        clock.advance(WINDOW_DURATION.get());
        ctrl.record_with_clock(&clock, both(10, 100, 40_000, 16_667));
        ctrl.advance_with_clock(&clock);
    }
    assert_eq!(ctrl.step(), AdaptiveStep::DeferAndSpace);
    assert_eq!(ctrl.reason(), AdaptiveReason::FrameDropsAndRenderQueue);
    let first_change = clock.now().get();

    for _ in 0..5 {
        clock.advance(WINDOW_DURATION.get());
        ctrl.record_with_clock(&clock, drops(10, 100));
        ctrl.advance_with_clock(&clock);
        assert_eq!(ctrl.step(), AdaptiveStep::DeferAndSpace);
    }
    assert_eq!(clock.now().get() - first_change, 25_000);

    clock.advance(WINDOW_DURATION.get());
    ctrl.record_with_clock(&clock, drops(10, 100));
    ctrl.advance_with_clock(&clock);
    assert_eq!(clock.now().get() - first_change, MIN_CHANGE_INTERVAL.get());
    assert_eq!(ctrl.step(), AdaptiveStep::ReduceHidden);
    assert_eq!(ctrl.reason(), AdaptiveReason::FrameDrops);

    for _ in 0..12 {
        clock.advance(WINDOW_DURATION.get());
        ctrl.record_with_clock(&clock, both(0, 100, 8_000, 16_667));
        ctrl.advance_with_clock(&clock);
    }
    assert_eq!(ctrl.step(), AdaptiveStep::DeferAndSpace);
    let recovered_at = clock.now().get();

    for _ in 0..5 {
        clock.advance(WINDOW_DURATION.get());
        ctrl.record_with_clock(&clock, drops(10, 100));
        ctrl.advance_with_clock(&clock);
        assert_eq!(ctrl.step(), AdaptiveStep::DeferAndSpace);
    }
    assert_eq!(clock.now().get() - recovered_at, 25_000);
    clock.advance(WINDOW_DURATION.get());
    ctrl.record_with_clock(&clock, drops(10, 100));
    ctrl.advance_with_clock(&clock);
    assert_eq!(ctrl.step(), AdaptiveStep::ReduceHidden);
}

#[test]
fn oscillation_never_triggers_flapping() {
    let clock = VirtualClock::new(0);
    let mut ctrl = AdaptiveController::started_at(true, clock.now());
    clock.set(WARMUP_DURATION.get());

    for _ in 0..30 {
        for _ in 0..2 {
            clock.advance(WINDOW_DURATION.get());
            ctrl.record_with_clock(&clock, drops(15, 100));
            ctrl.advance_with_clock(&clock);
        }
        clock.advance(WINDOW_DURATION.get());
        ctrl.record_with_clock(&clock, drops(2, 100));
        ctrl.advance_with_clock(&clock);
        assert_eq!(ctrl.step(), AdaptiveStep::None);
    }
}

#[test]
fn ignores_warmup_pause_network_failure_and_intentional_drops() {
    let mut h = adaptive_harness(false, false);
    h.send(
        0,
        vec![layout_with(
            1,
            quality_auto_settings(AdmissionProfile::Standard),
            vec![slot(1), slot(2)],
            None,
        )],
    );
    bring_all_live(&mut h, 1_000);

    for t in [2_000, 3_000, 4_000, 4_999] {
        h.send(t, vec![proc_metrics(drops(50, 100))]);
    }
    assert_eq!(h.state().adaptive.step, AdaptiveStep::None);

    h.advance_to(6_000);
    let v1 = h.view(1);
    h.send(
        6_000,
        vec![session_metrics(
            v1,
            AdaptiveSample {
                dropped_frames: Some(50),
                total_frames: Some(100),
                intentional_drops: true,
                ..AdaptiveSample::default()
            },
        )],
    );
    h.advance_to(10_000);
    for _ in 0..5 {
        let next = h.now + WINDOW_DURATION.get();
        h.send(
            next,
            vec![proc_metrics(AdaptiveSample {
                dropped_frames: Some(50),
                total_frames: Some(100),
                network_issue: true,
                ..AdaptiveSample::default()
            })],
        );
    }
    assert_eq!(h.state().adaptive.step, AdaptiveStep::None);

    let effects = h.send(h.now + 1_000, vec![Input::Lifecycle { active: false }]);
    let mut pending = effects;
    drain_pending(&mut h, &mut pending, &|_| Reply::Live);
    for _ in 0..5 {
        let next = h.now + WINDOW_DURATION.get();
        h.send(next, vec![proc_metrics(drops(50, 100))]);
    }
    assert_eq!(h.state().adaptive.step, AdaptiveStep::None);

    h.send(h.now + 1_000, vec![Input::Lifecycle { active: true }]);
    let resumed_at = h.now;
    bring_all_live(&mut h, resumed_at + 1_000);
    for offset in [1_500, 2_500, 3_500, 4_500] {
        h.send(resumed_at + offset, vec![proc_metrics(drops(50, 100))]);
    }
    assert_eq!(h.state().adaptive.step, AdaptiveStep::None);
}

#[test]
fn bad_network_buffering_and_failures_do_not_trigger_adaptation() {
    let mut h = adaptive_harness(false, false);
    h.send(
        0,
        vec![layout_with(
            1,
            quality_auto_settings(AdmissionProfile::Standard),
            vec![slot(1), slot(2)],
            None,
        )],
    );
    bring_all_live(&mut h, 1_000);
    h.advance_to(5_000);

    let v1 = h.view(1);
    let v2 = h.view(2);
    let mut pending = h.send(
        5_500,
        vec![Input::Failure(
            Target {
                session: v1.session,
                generation: v1.generation,
                op: OpId::new(1),
            },
            FailureKind::Timeout,
        )],
    );
    drain_pending(&mut h, &mut pending, &|open| {
        if open.source == source(1) {
            Reply::Fail(FailureKind::Unreachable)
        } else {
            Reply::Live
        }
    });

    for _ in 0..4 {
        let due = h.now + HEALTH_INTERVAL.get();
        let fx = h.send(due, vec![Input::Tick]);
        let mut replies = Vec::new();
        for effect in fx {
            match effect {
                Effect::ProbeHealth(target) if target.session == v2.session => {
                    replies.push(Input::Sample(
                        target,
                        Sample {
                            position_ms: Some(h.now as i64),
                            signals: HealthSignals {
                                playing: true,
                                buffering: true,
                                video_pts: Some(h.now as f64 / 1000.0),
                                input_bytes_per_second: Some(1_000.0),
                                end_of_stream: false,
                            },
                            buffered_seconds: Some(0.1),
                        },
                    ));
                }
                other => replies.extend(respond(other, h.now, &|open| {
                    if open.source == source(1) {
                        Reply::Fail(FailureKind::Timeout)
                    } else {
                        Reply::Live
                    }
                })),
            }
        }
        if !replies.is_empty() {
            let mut next_fx = h.now(replies);
            drain_pending(&mut h, &mut next_fx, &|open| {
                if open.source == source(1) {
                    Reply::Fail(FailureKind::Timeout)
                } else {
                    Reply::Live
                }
            });
        }
        let current_v2 = h.view(2);
        h.now(vec![
            session_metrics(current_v2, drops(25, 100)),
            proc_metrics(queue(60_000, 16_667)),
        ]);
    }
    assert_eq!(h.state().adaptive.step, AdaptiveStep::None);
}

#[test]
fn background_session_drops_are_treated_as_intentional() {
    let mut h = adaptive_harness(false, false);
    h.send(
        0,
        vec![layout_with(
            1,
            quality_auto_settings(AdmissionProfile::Standard),
            vec![slot(1), slot(2)],
            Some(1),
        )],
    );
    bring_all_live(&mut h, 1_000);
    h.advance_to(5_000);

    let bg = h.view(2);
    for _ in 0..5 {
        let next = h.now + WINDOW_DURATION.get();
        let fx = h.send(next, vec![session_metrics(bg, drops(40, 100))]);
        let mut pending = fx;
        drain_pending(&mut h, &mut pending, &|_| Reply::Live);
    }
    assert_eq!(h.state().adaptive.step, AdaptiveStep::None);
}

#[test]
fn stale_generation_metrics_are_discarded() {
    let mut h = adaptive_harness(false, false);
    h.send(
        0,
        vec![layout_with(
            1,
            quality_auto_settings(AdmissionProfile::Standard),
            vec![slot(1)],
            None,
        )],
    );
    bring_all_live(&mut h, 1_000);
    let old = h.view(1);

    let mut pending = h.send(
        2_000,
        vec![layout_with(
            2,
            quality_auto_settings(AdmissionProfile::Standard),
            vec![SlotSpec {
                source: source(1),
                visible: true,
                has_sub_stream: true,
                revision: 2,
            }],
            None,
        )],
    );
    drain_pending(&mut h, &mut pending, &|_| Reply::Live);
    h.advance_to(10_000);

    let before_ignored = h.engine.stats().ignored_events;
    for _ in 0..4 {
        let next = h.now + WINDOW_DURATION.get();
        h.send(next, vec![session_metrics(old, drops(50, 100))]);
    }
    assert_eq!(h.state().adaptive.step, AdaptiveStep::None);
    assert!(h.engine.stats().ignored_events >= before_ignored + 4);
}

#[test]
fn relief_order_applies_spacing_hidden_reduction_substream_and_page_suggestion() {
    let mut h = adaptive_harness(true, false);
    let slots = vec![
        slot(1),
        slot(2),
        slot(3),
        SlotSpec {
            source: source(4),
            visible: true,
            has_sub_stream: false,
            revision: 1,
        },
    ];
    h.send(
        0,
        vec![layout_with(
            1,
            quality_auto_settings(AdmissionProfile::Standard),
            slots.clone(),
            Some(1),
        )],
    );
    bring_all_live(&mut h, 2_000);
    for idx in 0..4 {
        h.now(vec![Input::Resize {
            slot: idx,
            width: 640,
            height: 360,
        }]);
    }
    h.advance_to(5_000);

    feed_windows(&mut h, 3, drops(10, 100), &|_| Reply::Live);
    assert_eq!(h.state().adaptive.step, AdaptiveStep::DeferAndSpace);
    assert_eq!(h.state().adaptive.reason, AdaptiveReason::FrameDrops);
    assert_eq!(h.state().adaptive.suggested_page_size, None);

    let mut with_extra = slots.clone();
    with_extra.push(slot(5));
    with_extra.push(slot(6));
    let spacing_start = h.now + 500;
    let first_fx = h.send(
        spacing_start,
        vec![layout_with(
            2,
            quality_auto_settings(AdmissionProfile::Standard),
            with_extra,
            Some(1),
        )],
    );
    let open5 = open_for(&first_fx, 5);
    let open5_at = h.now;
    let mut pending = first_fx;
    drain_pending(&mut h, &mut pending, &|_| Reply::Live);
    h.pump(open5_at + 400, |_| Reply::Live);
    let open6_at = h
        .log
        .iter()
        .filter_map(|(at, fx)| match fx {
            Effect::Open(cmd) if cmd.source == source(6) => Some(*at),
            _ => None,
        })
        .next()
        .expect("source 6 opened");
    assert_eq!(open5.source, source(5));
    assert_eq!(open6_at - open5_at, 360);

    h.send(
        h.now + 100,
        vec![layout_with(
            3,
            quality_auto_settings(AdmissionProfile::Standard),
            slots.clone(),
            Some(1),
        )],
    );
    let after_restore_layout = h.now;
    bring_all_live(&mut h, after_restore_layout + WARMUP_DURATION.get());

    let log_before_step2 = h.log.len();
    feed_windows(&mut h, 6, drops(10, 100), &|_| Reply::Live);
    assert_eq!(h.state().adaptive.step, AdaptiveStep::ReduceHidden);

    let step2_effects: Vec<Effect> = h.log[log_before_step2..]
        .iter()
        .map(|(_, fx)| *fx)
        .collect();
    let v1 = h.view(1);
    let v2 = h.view(2);
    assert!(step2_effects.iter().any(|fx| matches!(
        fx,
        Effect::SetDecodeBudget(t, SkipFrame::NonKey) if t.session == v2.session
    )));
    assert!(!step2_effects.iter().any(|fx| matches!(
        fx,
        Effect::SetDecodeBudget(t, SkipFrame::NonKey) if t.session == v1.session
    )));
    assert!(step2_effects.iter().any(|fx| matches!(
        fx,
        Effect::SetTextureSize(t, Some(size))
            if t.session == v2.session && size.width() == 114 && size.height() == 64
    )));

    feed_windows(&mut h, 6, drops(10, 100), &|_| Reply::Live);
    assert_eq!(h.state().adaptive.step, AdaptiveStep::PreferSubStream);
    assert_eq!(h.view(1).stream, StreamKind::Main);
    assert_eq!(h.view(2).stream, StreamKind::Sub);
    assert_eq!(h.view(3).stream, StreamKind::Sub);
    assert_eq!(h.view(4).stream, StreamKind::Main);
    assert_eq!(h.state().sessions.len(), 4);

    feed_windows(&mut h, 6, drops(10, 100), &|_| Reply::Live);
    assert_eq!(h.state().adaptive.step, AdaptiveStep::SuggestSmallerPage);
    assert_eq!(h.state().adaptive.suggested_page_size, Some(2));
    assert_eq!(h.state().sessions.len(), 4);
}

#[test]
fn manual_hd_and_manual_focus_always_win_over_adaptation() {
    let mut h = adaptive_harness(false, false);
    let slots = vec![slot(1), slot(2), slot(3), slot(4)];
    h.send(
        0,
        vec![layout_with(
            1,
            quality_auto_settings(AdmissionProfile::Standard),
            slots.clone(),
            None,
        )],
    );
    bring_all_live(&mut h, 2_000);
    h.advance_to(5_000);

    feed_windows(&mut h, 3, drops(10, 100), &|_| Reply::Live);
    feed_windows(&mut h, 6, drops(10, 100), &|_| Reply::Live);
    feed_windows(&mut h, 6, drops(10, 100), &|_| Reply::Live);
    assert_eq!(h.state().adaptive.step, AdaptiveStep::PreferSubStream);
    for id in 1..=4 {
        assert_eq!(h.view(id).stream, StreamKind::Sub);
    }

    let mut pending = h.send(
        h.now + 500,
        vec![layout_with(
            2,
            quality_auto_settings(AdmissionProfile::Standard),
            slots.clone(),
            Some(2),
        )],
    );
    drain_pending(&mut h, &mut pending, &|_| Reply::Live);
    h.pump(h.now + 1_000, |_| Reply::Live);
    assert_eq!(h.view(2).stream, StreamKind::Main);
    assert_eq!(h.view(1).stream, StreamKind::Sub);
    assert_eq!(h.view(3).stream, StreamKind::Sub);
    assert_eq!(h.view(4).stream, StreamKind::Sub);

    let mut manual_hd = quality_auto_settings(AdmissionProfile::Standard);
    manual_hd.manual_stream = Some(StreamKind::Main);
    let mut pending = h.send(
        h.now + 500,
        vec![layout_with(3, manual_hd, slots.clone(), None)],
    );
    drain_pending(&mut h, &mut pending, &|_| Reply::Live);
    h.pump(h.now + 2_000, |_| Reply::Live);
    for id in 1..=4 {
        assert_eq!(h.view(id).stream, StreamKind::Main);
    }
    assert_eq!(h.state().adaptive.step, AdaptiveStep::PreferSubStream);
}

#[test]
fn explicit_default_main_stream_is_never_downgraded() {
    let mut h = adaptive_harness(false, false);
    let mut settings = quality_auto_settings(AdmissionProfile::Standard);
    settings.default_stream_mode = DefaultStreamMode::Main;
    h.send(
        0,
        vec![layout_with(1, settings, vec![slot(1), slot(2)], None)],
    );
    bring_all_live(&mut h, 2_000);
    h.advance_to(5_000);

    feed_windows(&mut h, 3, drops(10, 100), &|_| Reply::Live);
    feed_windows(&mut h, 6, drops(10, 100), &|_| Reply::Live);
    feed_windows(&mut h, 6, drops(10, 100), &|_| Reply::Live);
    assert_eq!(h.state().adaptive.step, AdaptiveStep::PreferSubStream);
    assert_eq!(h.view(1).stream, StreamKind::Main);
    assert_eq!(h.view(2).stream, StreamKind::Main);
}

#[test]
fn recovery_restores_quality_one_camera_at_a_time_spaced() {
    let mut h = adaptive_harness(false, false);
    h.send(
        0,
        vec![layout_with(
            1,
            quality_auto_settings(AdmissionProfile::Standard),
            vec![slot(1), slot(2), slot(3), slot(4)],
            None,
        )],
    );
    bring_all_live(&mut h, 2_000);
    h.advance_to(5_000);

    feed_windows(&mut h, 3, drops(10, 100), &|_| Reply::Live);
    feed_windows(&mut h, 6, drops(10, 100), &|_| Reply::Live);
    feed_windows(&mut h, 6, drops(10, 100), &|_| Reply::Live);
    assert_eq!(h.state().adaptive.step, AdaptiveStep::PreferSubStream);
    for id in 1..=4 {
        assert_eq!(h.view(id).stream, StreamKind::Sub);
    }

    let before_recovery = h.log.len();
    feed_windows(&mut h, 12, drops(0, 100), &|_| Reply::Live);
    assert_eq!(h.state().adaptive.step, AdaptiveStep::ReduceHidden);

    h.pump(h.now + 10_000, |_| Reply::Live);
    for id in 1..=4 {
        assert_eq!(h.view(id).stream, StreamKind::Main);
    }

    let main_opens: Vec<(u64, u64)> = h.log[before_recovery..]
        .iter()
        .filter_map(|(at, fx)| match fx {
            Effect::Open(cmd) if cmd.stream == StreamKind::Main => Some((cmd.source.get(), *at)),
            _ => None,
        })
        .collect();
    assert_eq!(main_opens.len(), 4);
    assert_eq!(
        main_opens.iter().map(|(src, _)| *src).collect::<Vec<_>>(),
        vec![1, 2, 3, 4]
    );
    for pair in main_opens.windows(2) {
        assert!(
            pair[1].1 >= pair[0].1 + RESTORE_SPACING.get(),
            "expected spacing >= {}, got {:?}",
            RESTORE_SPACING.get(),
            pair
        );
    }
}

#[test]
fn disabling_adaptation_recovers_immediately_and_restores_gradually() {
    let mut h = adaptive_harness(true, false);
    h.send(
        0,
        vec![layout_with(
            1,
            quality_auto_settings(AdmissionProfile::Standard),
            vec![slot(1), slot(2), slot(3)],
            None,
        )],
    );
    bring_all_live(&mut h, 2_000);
    h.advance_to(5_000);

    feed_windows(&mut h, 3, drops(10, 100), &|_| Reply::Live);
    feed_windows(&mut h, 6, drops(10, 100), &|_| Reply::Live);
    feed_windows(&mut h, 6, drops(10, 100), &|_| Reply::Live);
    assert_eq!(h.state().adaptive.step, AdaptiveStep::PreferSubStream);
    h.pump(h.now + 2_000, |_| Reply::Live);
    for id in 1..=3 {
        assert_eq!(h.view(id).stream, StreamKind::Sub);
        assert!(h.view(id).ready);
    }

    let before_disable = h.log.len();
    let fx = h.send(h.now + 100, vec![Input::SetAdaptive { enabled: false }]);
    assert_eq!(h.state().adaptive, AdaptiveState::disabled());
    assert_eq!(closes(&fx).len(), 1);
    let mut pending = fx;
    drain_pending(&mut h, &mut pending, &|_| Reply::Live);
    assert_eq!(h.view(1).stream, StreamKind::Main);
    assert_eq!(h.view(2).stream, StreamKind::Sub);
    assert_eq!(h.view(3).stream, StreamKind::Sub);

    h.pump(h.now + 8_000, |_| Reply::Live);
    for id in 1..=3 {
        assert_eq!(h.view(id).stream, StreamKind::Main);
    }
    let main_opens: Vec<u64> = h.log[before_disable..]
        .iter()
        .filter_map(|(at, fx)| match fx {
            Effect::Open(cmd) if cmd.stream == StreamKind::Main => Some(*at),
            _ => None,
        })
        .collect();
    assert_eq!(main_opens.len(), 3);
    assert!(main_opens[1] >= main_opens[0] + RESTORE_SPACING.get());
    assert!(main_opens[2] >= main_opens[1] + RESTORE_SPACING.get());

    for _ in 0..5 {
        let next = h.now + WINDOW_DURATION.get();
        h.send(next, vec![proc_metrics(drops(50, 100))]);
    }
    assert_eq!(h.state().adaptive, AdaptiveState::disabled());
}

#[test]
fn disabled_flag_matches_unadapted_behavior_identically() {
    let mut baseline = Harness::standard();
    let mut with_metrics = Harness::standard();
    let init = layout_with(
        1,
        quality_auto_settings(AdmissionProfile::Standard),
        vec![slot(1), slot(2), slot(3), slot(4)],
        Some(1),
    );
    baseline.send(0, vec![init.clone()]);
    with_metrics.send(0, vec![init]);
    bring_all_live(&mut baseline, 2_000);
    bring_all_live(&mut with_metrics, 2_000);

    for step in 1..=10u64 {
        let at = 5_000 + step * WINDOW_DURATION.get();
        let fx_a = baseline.send(at, vec![Input::Tick]);
        let fx_b = with_metrics.send(at, vec![proc_metrics(both(50, 100, 90_000, 16_667))]);
        assert_eq!(fx_a, fx_b);
        assert_eq!(baseline.state(), with_metrics.state());
        assert_eq!(baseline.engine.next_due(), with_metrics.engine.next_due());
    }
}

#[test]
fn page_size_suggestions_step_down_cleanly() {
    assert_eq!(suggested_page_size(0), None);
    assert_eq!(suggested_page_size(1), None);
    assert_eq!(suggested_page_size(2), Some(1));
    assert_eq!(suggested_page_size(4), Some(2));
    assert_eq!(suggested_page_size(6), Some(4));
    assert_eq!(suggested_page_size(9), Some(6));
    assert_eq!(suggested_page_size(16), Some(9));
    assert_eq!(suggested_page_size(25), Some(16));
}

#[test]
fn standalone_controller_handles_clock_regression_and_extreme_timestamps() {
    let mut ctrl = AdaptiveController::started_at(true, Millis::new(10_000));
    ctrl.record(Millis::new(5_000), drops(50, 100));
    ctrl.advance(Millis::new(5_000));
    assert_eq!(ctrl.step(), AdaptiveStep::None);

    ctrl.record(Millis::new(u64::MAX - 10), drops(50, 100));
    ctrl.advance(Millis::new(u64::MAX));
    assert_eq!(ctrl.next_due(), None);
}

#[test]
fn recovery_requires_all_available_metrics_and_restores_hidden_surfaces() {
    let mut h = adaptive_harness(true, false);
    h.send(
        0,
        vec![layout_with(
            1,
            quality_auto_settings(AdmissionProfile::Standard),
            vec![slot(1), slot(2)],
            Some(1),
        )],
    );
    bring_all_live(&mut h, 2_000);
    h.advance_to(5_000);

    feed_windows(&mut h, 3, queue(40_000, 16_667), &|_| Reply::Live);
    feed_windows(&mut h, 6, queue(40_000, 16_667), &|_| Reply::Live);
    assert_eq!(h.state().adaptive.step, AdaptiveStep::ReduceHidden);

    feed_windows(&mut h, 14, both(0, 100, 20_000, 16_667), &|_| Reply::Live);
    assert_eq!(h.state().adaptive.step, AdaptiveStep::ReduceHidden);

    let before_recover = h.log.len();
    feed_windows(&mut h, 12, queue(10_000, 16_667), &|_| Reply::Live);
    assert_eq!(h.state().adaptive.step, AdaptiveStep::DeferAndSpace);

    let v2 = h.view(2);
    let recovered_fx: Vec<Effect> = h.log[before_recover..].iter().map(|(_, fx)| *fx).collect();
    assert!(recovered_fx.iter().any(|fx| matches!(
        fx,
        Effect::SetDecodeBudget(t, SkipFrame::NonRef) if t.session == v2.session
    )));
    assert!(recovered_fx.iter().any(|fx| matches!(
        fx,
        Effect::SetTextureSize(t, None) if t.session == v2.session
    )));
}

#[test]
fn manual_hd_during_gradual_restoration_overrides_immediately() {
    let mut h = adaptive_harness(false, false);
    let slots = vec![slot(1), slot(2), slot(3), slot(4)];
    h.send(
        0,
        vec![layout_with(
            1,
            quality_auto_settings(AdmissionProfile::Standard),
            slots.clone(),
            None,
        )],
    );
    bring_all_live(&mut h, 2_000);
    h.advance_to(5_000);

    feed_windows(&mut h, 3, drops(10, 100), &|_| Reply::Live);
    feed_windows(&mut h, 6, drops(10, 100), &|_| Reply::Live);
    feed_windows(&mut h, 6, drops(10, 100), &|_| Reply::Live);
    assert_eq!(h.state().adaptive.step, AdaptiveStep::PreferSubStream);

    feed_windows(&mut h, 12, drops(0, 100), &|_| Reply::Live);
    assert_eq!(h.state().adaptive.step, AdaptiveStep::ReduceHidden);
    assert_eq!(h.view(1).stream, StreamKind::Main);
    assert_eq!(h.view(2).stream, StreamKind::Sub);
    assert_eq!(h.view(3).stream, StreamKind::Sub);
    assert_eq!(h.view(4).stream, StreamKind::Sub);

    let mut manual = quality_auto_settings(AdmissionProfile::Standard);
    manual.manual_stream = Some(StreamKind::Main);
    let mut fx = h.send(h.now + 100, vec![layout_with(2, manual, slots, None)]);
    assert_eq!(closes(&fx).len(), 3);
    drain_pending(&mut h, &mut fx, &|_| Reply::Live);
    h.pump(h.now + 1_000, |_| Reply::Live);
    for id in 1..=4 {
        assert_eq!(h.view(id).stream, StreamKind::Main);
    }
}

fn loaded_open_cap(windows: u64) -> Harness {
    let mut cfg = EngineConfig::new(EPOCH);
    cfg.adaptive = true;
    cfg.open_cap = true;
    let mut h = Harness::new(cfg);
    let settings = LayoutSettings {
        resource_mode: ResourceMode::Quality,
        ..Default::default()
    };
    h.send(
        0,
        vec![layout_with(
            1,
            settings,
            vec![slot(1), slot(2), slot(3)],
            None,
        )],
    );
    h.pump(5_000, |_| Reply::Live);
    for i in 1..=windows {
        h.send(5_000 * i + 4_000, vec![proc_metrics(drops(10, 100))]);
        h.pump(5_000 * i + 5_000, |_| Reply::Live);
    }
    h
}

#[test]
fn step_one_caps_real_opens_in_flight_to_one() {
    let mut h = loaded_open_cap(3);
    assert_eq!(h.state().adaptive.step, AdaptiveStep::DeferAndSpace);
    let settings = LayoutSettings {
        resource_mode: ResourceMode::Quality,
        ..Default::default()
    };
    h.send(
        21_000,
        vec![layout_with(2, settings, (1..=6).map(slot).collect(), None)],
    );
    h.pump(22_000, |_| Reply::Silent);
    assert_eq!(h.engine.stats().opens_in_flight, 1);
}

#[test]
fn step_one_preserves_solitary_retry_and_prioritizes_healthy_cameras() {
    let mut h = loaded_open_cap(3);
    assert_eq!(h.state().adaptive.step, AdaptiveStep::DeferAndSpace);
    let settings = LayoutSettings {
        resource_mode: ResourceMode::Quality,
        ..Default::default()
    };
    h.send(
        21_000,
        vec![layout_with(
            2,
            settings,
            vec![slot(1), slot(2), slot(3), slot(4)],
            None,
        )],
    );
    h.pump(21_500, |open| {
        if open.source == source(4) {
            Reply::Fail(FailureKind::ConnectionRefused)
        } else {
            Reply::Live
        }
    });
    assert_eq!(h.view(4).failures, 1);
    assert!(h.view(4).retry_at.is_some());

    let retry_at = h.view(4).retry_at.unwrap().get();
    h.pump(retry_at + 1_000, |_| Reply::Live);
    assert!(h.view(4).ready);
    assert_eq!(h.view(4).failures, 0);

    let fail_start = h.now + 500;
    h.send(
        fail_start,
        vec![layout_with(
            3,
            settings,
            vec![slot(1), slot(2), slot(3), slot(4), slot(5), slot(6)],
            None,
        )],
    );
    h.pump(fail_start + 500, |open| {
        if open.source == source(5) {
            Reply::Fail(FailureKind::ConnectionRefused)
        } else {
            Reply::Silent
        }
    });
    assert_eq!(h.view(5).failures, 1);
    assert_eq!(h.engine.stats().opens_in_flight, 1);
    let log_len = h.log.len();
    let retry_due = h.view(5).retry_at.unwrap().get();
    h.send(
        retry_due,
        vec![layout_with(
            4,
            settings,
            vec![
                slot(1),
                slot(2),
                slot(3),
                slot(4),
                slot(5),
                slot(6),
                slot(7),
            ],
            None,
        )],
    );
    let v6 = h.view(6);
    let open6_target = h
        .log
        .iter()
        .rev()
        .find_map(|(_, fx)| match fx {
            Effect::Open(cmd) if cmd.source == source(6) => Some(cmd.target),
            _ => None,
        })
        .expect("open for source 6");
    assert_eq!(v6.session, open6_target.session);
    let fx = h.send(
        retry_due + 10,
        vec![
            Input::Opened(open6_target),
            Input::FirstFrame(open6_target, frame()),
        ],
    );
    let opened_next = opens(&fx);
    assert_eq!(opened_next.len(), 1);
    assert_eq!(opened_next[0].source, source(7));
    assert!(
        !h.log[log_len..]
            .iter()
            .any(|(_, e)| matches!(e, Effect::Open(cmd) if cmd.source == source(5)))
    );
}

#[test]
fn disabled_preserves_existing_texture_on_slot_swap() {
    let mut cfg = EngineConfig::new(EPOCH);
    cfg.sized_textures = true;
    assert!(!cfg.adaptive);
    let mut h = Harness::new(cfg);
    h.send(0, vec![layout(1, &[1, 2], None)]);
    h.pump(1_000, |_| Reply::Live);
    let fx = h.now(vec![Input::Resize {
        slot: 0,
        width: 640,
        height: 360,
    }]);
    assert!(
        fx.iter()
            .any(|e| matches!(e, Effect::SetTextureSize(_, Some(_))))
    );
    let swapped = h.now(vec![layout(2, &[2, 1], None)]);
    assert!(
        !swapped
            .iter()
            .any(|e| matches!(e, Effect::SetTextureSize(_, None))),
        "{swapped:?}"
    );
}

#[test]
fn pause_during_restore_after_disable_resumes_in_main() {
    let mut h = loaded_open_cap(15);
    h.pump(83_000, |_| Reply::Live);
    assert_eq!(h.state().adaptive.step, AdaptiveStep::PreferSubStream);
    assert_eq!(h.view(3).stream, StreamKind::Sub);
    h.now(vec![Input::SetAdaptive { enabled: false }]);
    h.pump(84_000, |_| Reply::Live);
    assert_eq!(h.view(1).stream, StreamKind::Main);
    h.now(vec![Input::Lifecycle { active: false }]);
    h.pump(85_000, |_| Reply::Live);
    h.now(vec![Input::Lifecycle { active: true }]);
    h.pump(120_000, |_| Reply::Live);
    assert!(!h.state().adaptive.enabled);
    assert_eq!(h.view(3).stream, StreamKind::Main);
}

#[test]
fn delayed_tick_keeps_thirty_seconds_between_effective_steps() {
    let mut a = AdaptiveController::started_at(true, Millis::ZERO);
    let high = drops(10, 100);
    for end in [10_000, 15_000] {
        a.record(Millis::new(end), high);
        a.advance(Millis::new(end));
    }
    a.record(Millis::new(19_000), high);
    assert_eq!(a.step(), AdaptiveStep::None);
    a.advance(Millis::new(45_000));
    assert_eq!(a.step(), AdaptiveStep::DeferAndSpace);
    for end in [50_000, 55_000, 60_000, 65_000, 70_000] {
        a.record(Millis::new(end), high);
        a.advance(Millis::new(end));
        assert_eq!(a.step(), AdaptiveStep::DeferAndSpace);
    }
    a.record(Millis::new(75_000), high);
    a.advance(Millis::new(75_000));
    assert_eq!(a.step(), AdaptiveStep::ReduceHidden);
}

#[test]
fn delayed_record_keeps_thirty_seconds_between_effective_steps() {
    let mut a = AdaptiveController::started_at(true, Millis::ZERO);
    let high = drops(10, 100);
    for end in [10_000, 15_000] {
        a.record(Millis::new(end), high);
        a.advance(Millis::new(end));
    }
    a.record(Millis::new(19_000), high);
    assert_eq!(a.step(), AdaptiveStep::None);
    assert!(a.record(Millis::new(46_000), high));
    assert_eq!(a.step(), AdaptiveStep::DeferAndSpace);
    for end in [50_000, 55_000, 60_000, 65_000, 70_000, 75_000] {
        a.record(Millis::new(end), high);
        a.advance(Millis::new(end));
        assert_eq!(a.step(), AdaptiveStep::DeferAndSpace);
    }
    a.record(Millis::new(80_000), high);
    a.advance(Millis::new(80_000));
    assert_eq!(a.step(), AdaptiveStep::ReduceHidden);
}

fn loaded_sized_open_cap(windows: u64) -> Harness {
    let mut cfg = EngineConfig::new(EPOCH);
    cfg.adaptive = true;
    cfg.sized_textures = true;
    cfg.open_cap = true;
    let mut h = Harness::new(cfg);
    let settings = LayoutSettings {
        resource_mode: ResourceMode::Quality,
        ..Default::default()
    };
    h.send(
        0,
        vec![layout_with(
            1,
            settings,
            vec![slot(1), slot(2), slot(3)],
            None,
        )],
    );
    h.pump(5_000, |_| Reply::Live);
    for i in 1..=windows {
        h.send(5_000 * i + 4_000, vec![proc_metrics(drops(10, 100))]);
        h.pump(5_000 * i + 5_000, |_| Reply::Live);
    }
    h
}

#[test]
fn resume_during_restore_preserves_spaced_sequence() {
    let mut h = loaded_sized_open_cap(15);
    h.pump(83_000, |_| Reply::Live);
    h.now(vec![Input::SetAdaptive { enabled: false }]);
    h.pump(84_000, |_| Reply::Live);
    assert_eq!(h.view(1).stream, StreamKind::Main);
    assert_eq!(h.view(2).stream, StreamKind::Sub);
    assert_eq!(h.view(3).stream, StreamKind::Sub);
    h.now(vec![Input::Lifecycle { active: false }]);
    h.pump(85_000, |_| Reply::Live);
    let from = h.log.len();
    h.now(vec![Input::Lifecycle { active: true }]);
    h.pump(86_000, |_| Reply::Silent);
    assert!(h.engine.stats().opens_in_flight < 3);

    let mut h2 = loaded_sized_open_cap(15);
    h2.pump(83_000, |_| Reply::Live);
    h2.now(vec![Input::SetAdaptive { enabled: false }]);
    h2.pump(84_000, |_| Reply::Live);
    h2.now(vec![Input::Lifecycle { active: false }]);
    h2.pump(85_000, |_| Reply::Live);
    let from2 = h2.log.len();
    h2.now(vec![Input::Lifecycle { active: true }]);
    h2.pump(95_000, |_| Reply::Live);
    let main_opens: Vec<(u64, u64)> = h2.log[from2..]
        .iter()
        .filter_map(|(t, e)| match e {
            Effect::Open(cmd) if cmd.stream == StreamKind::Main => Some((*t, cmd.source.get())),
            _ => None,
        })
        .collect();
    assert_eq!(main_opens.len(), 3);
    assert_eq!(
        main_opens.iter().map(|(_, s)| *s).collect::<Vec<_>>(),
        vec![1, 2, 3]
    );
    for pair in main_opens.windows(2) {
        assert!(
            pair[1].0 >= pair[0].0 + RESTORE_SPACING.get(),
            "expected spacing >= {}, got {:?}",
            RESTORE_SPACING.get(),
            pair
        );
    }
    assert!(
        h.log[from..]
            .iter()
            .filter(|(_, e)| matches!(e, Effect::Open(cmd) if cmd.stream == StreamKind::Main))
            .count()
            < 3
    );
}

#[test]
fn healthy_aged_focused_retry_under_churn() {
    let mut h = loaded_sized_open_cap(3);
    let quality = LayoutSettings {
        resource_mode: ResourceMode::Quality,
        ..Default::default()
    };
    let page = |rev, extra: Option<u64>| {
        layout_with(
            rev,
            quality,
            (1..=4).chain(extra).map(slot).collect(),
            Some(4),
        )
    };
    h.send(21_000, vec![page(2, None)]);
    h.pump(21_900, |_| Reply::Fail(FailureKind::ConnectionRefused));
    assert!(h.view(4).retry_at.is_some());
    for i in 0..60 {
        let now = 22_000 + 1_000 * i;
        h.send(now, vec![page(3 + i, Some(5 + i))]);
        h.pump(now + 999, |cmd| {
            if cmd.source == source(4) {
                Reply::Live
            } else {
                Reply::Silent
            }
        });
    }
    assert!(h.view(4).ready);
}

#[test]
fn healthy_after_silent_open_stable_layout() {
    let mut h = loaded_sized_open_cap(3);
    let quality = LayoutSettings {
        resource_mode: ResourceMode::Quality,
        ..Default::default()
    };
    h.send(
        21_000,
        vec![layout_with(2, quality, (1..=5).map(slot).collect(), None)],
    );
    h.pump(30_000, |cmd| {
        if cmd.source == source(4) {
            Reply::Silent
        } else {
            Reply::Live
        }
    });
    assert!(h.view(5).ready);
}

#[test]
fn hidden_texture_cleanup() {
    let quality = LayoutSettings {
        resource_mode: ResourceMode::Quality,
        ..Default::default()
    };
    for op in 0..3 {
        let mut h = loaded_sized_open_cap(9);
        let focus = h.now(vec![layout_with(
            2,
            quality,
            vec![slot(1), slot(2), slot(3)],
            Some(1),
        )]);
        let session = h.view(2).session;
        assert!(
            focus
                .iter()
                .any(|e| matches!(e, Effect::SetTextureSize(t, Some(_)) if t.session == session))
        );
        h.pump(51_000, |_| Reply::Live);
        let start = h.log.len();
        match op {
            0 => {
                h.now(vec![layout_with(
                    3,
                    quality,
                    vec![slot(2), slot(1), slot(3)],
                    None,
                )]);
            }
            1 => {
                h.now(vec![Input::SetAdaptive { enabled: false }]);
            }
            _ => {
                h.now(vec![Input::Lifecycle { active: false }]);
                h.pump(52_000, |_| Reply::Live);
                h.now(vec![
                    layout_with(3, quality, vec![slot(2), slot(1), slot(3)], None),
                    Input::Lifecycle { active: true },
                ]);
            }
        }
        h.pump(54_000, |_| Reply::Live);
        assert_eq!(
            h.log[start..]
                .iter()
                .filter(
                    |(_, e)| matches!(e, Effect::SetTextureSize(t, None) if t.session == session)
                )
                .count(),
            if op == 2 { 0 } else { 1 }
        );
    }
}

#[test]
fn focused_retry_with_two_alternating_slots_and_immediate_open() {
    let mut h = loaded_sized_open_cap(3);
    let quality = LayoutSettings {
        resource_mode: ResourceMode::Quality,
        ..Default::default()
    };
    let page = |rev, extra: Option<u64>| {
        layout_with(
            rev,
            quality,
            (1..=4).chain(extra).map(slot).collect(),
            Some(4),
        )
    };
    h.send(21_000, vec![page(2, None)]);
    h.pump(21_900, |_| Reply::Fail(FailureKind::ConnectionRefused));
    assert!(h.view(4).retry_at.is_some());
    for i in 0..170 {
        let now = 22_000 + 360 * i;
        h.send(now, vec![page(3 + i, Some(5 + i % 2))]);
        h.pump(now + 359, |_| Reply::Live);
    }
    assert!(h.view(4).ready);
}

#[test]
fn late_default_applied_confirmation_after_timeout() {
    let mut h = loaded_sized_open_cap(0);
    let quality = LayoutSettings {
        resource_mode: ResourceMode::Quality,
        ..Default::default()
    };
    let layout = |rev, focus| layout_with(rev, quality, vec![slot(1), slot(2), slot(3)], focus);
    h.now(vec![layout(2, Some(1))]);
    h.pump(6_000, |_| Reply::Live);
    let v = h.view(2);
    let fx = h.now(vec![layout(3, None)]);
    let target = fx
        .into_iter()
        .find_map(|e| match e {
            Effect::SetDecodeBudget(t, SkipFrame::Default) if t.session == v.session => Some(t),
            _ => None,
        })
        .unwrap();
    h.advance_to(7_000);
    h.now(vec![Input::EffectResult(target, EffectOutcome::Applied)]);
    for i in 1..=12 {
        h.send(
            5_000 * i + 4_000,
            vec![Input::Metrics(MetricsSample {
                session: Some((target.session, target.generation)),
                sample: drops(25, 125),
            })],
        );
        h.pump(5_000 * i + 5_000, |_| Reply::Live);
    }
    assert_ne!(h.state().adaptive.step, AdaptiveStep::None);
}

#[test]
fn unanswered_default_does_not_schedule_another_write() {
    let mut h = loaded_sized_open_cap(0);
    let quality = LayoutSettings {
        resource_mode: ResourceMode::Quality,
        ..Default::default()
    };
    let layout = |rev, focus| layout_with(rev, quality, vec![slot(1), slot(2), slot(3)], focus);
    h.now(vec![layout(2, Some(1))]);
    h.pump(6_000, |_| Reply::Live);
    let v = h.view(2);
    let start = h.log.len();
    h.now(vec![layout(3, None)]);
    h.advance_to(35_000);
    let times: Vec<u64> = h.log[start..]
        .iter()
        .filter_map(|(at, e)| {
            matches!(e, Effect::SetDecodeBudget(t, SkipFrame::Default) if t.session == v.session)
                .then_some(*at)
        })
        .collect();
    assert_eq!(times, vec![6_000]);
}

fn check_late_confirmation(at: u64, tick: bool) {
    let mut h = loaded_sized_open_cap(0);
    let quality = LayoutSettings {
        resource_mode: ResourceMode::Quality,
        ..Default::default()
    };
    let layout = |rev, focus| layout_with(rev, quality, (1..=3).map(slot).collect(), focus);
    h.now(vec![layout(2, Some(1))]);
    h.pump(6_000, |_| Reply::Live);
    let v = h.view(2);
    let fx = h.now(vec![layout(3, None)]);
    let t = fx
        .iter()
        .find_map(|e| match e {
            Effect::SetDecodeBudget(t, SkipFrame::Default) if t.session == v.session => Some(*t),
            _ => None,
        })
        .unwrap();
    if tick {
        h.advance_to(at);
    }
    h.send(at, vec![Input::EffectResult(t, EffectOutcome::Applied)]);
    for i in 1..=12 {
        h.send(
            5_000 * i + 4_000,
            vec![Input::Metrics(MetricsSample {
                session: Some((t.session, t.generation)),
                sample: drops(25, 125),
            })],
        );
        h.pump(5_000 * i + 5_000, |_| Reply::Live);
    }
    assert_ne!(h.state().adaptive.step, AdaptiveStep::None);
}

#[test]
fn late_default_applied_at_and_after_timeout_without_prior_tick() {
    check_late_confirmation(6_749, false);
    check_late_confirmation(6_750, false);
    check_late_confirmation(7_000, false);
    check_late_confirmation(7_000, true);
}

#[test]
fn adaptive_disabled_from_creation_does_not_retry_decode_budget() {
    let mut h = Harness::standard();
    let fx = h.send(0, vec![layout(1, &[1], None)]);
    let open = open_for(&fx, 1);
    live(&mut h, &open);
    h.advance_to(10_000);
    let times: Vec<u64> = h
        .log
        .iter()
        .filter_map(|(t, e)| matches!(e, Effect::SetDecodeBudget(..)).then_some(*t))
        .collect();
    assert_eq!(times.len(), 1);
}

#[test]
fn resume_waits_for_slow_close_and_spaces_from_first_frame() {
    let mut h = loaded_sized_open_cap(15);
    h.pump(83_000, |_| Reply::Live);
    h.now(vec![Input::SetAdaptive { enabled: false }]);
    h.pump(84_000, |_| Reply::Live);
    assert!(h.view(1).ready);
    assert_eq!(h.view(1).stream, StreamKind::Main);
    let closed = closes(&h.now(vec![Input::Lifecycle { active: false }]));
    let start = h.log.len();
    h.send(85_000, vec![Input::Lifecycle { active: true }]);
    h.send(86_500, closed.into_iter().map(Input::Closed).collect());
    h.pump(96_000, |_| Reply::Live);
    let times: Vec<(u64, u64)> = h.log[start..]
        .iter()
        .filter_map(|(t, e)| match e {
            Effect::Open(cmd) => Some((*t, cmd.source.get())),
            _ => None,
        })
        .collect();
    assert!((1..=3).all(|i| h.view(i).ready));
    assert_eq!(times.len(), 3);
    assert!(times.windows(2).all(|p| p[1].0 - p[0].0 >= 2_000));
}

#[test]
fn resume_holds_remaining_restorations_while_first_open_is_silent() {
    let mut h = loaded_sized_open_cap(15);
    h.pump(83_000, |_| Reply::Live);
    h.now(vec![Input::SetAdaptive { enabled: false }]);
    h.pump(84_000, |_| Reply::Live);
    h.now(vec![Input::Lifecycle { active: false }]);
    h.pump(85_000, |_| Reply::Live);
    let start = h.log.len();
    h.now(vec![Input::Lifecycle { active: true }]);
    h.pump(88_000, |_| Reply::Silent);
    let times: Vec<(u64, u64)> = h.log[start..]
        .iter()
        .filter_map(|(t, e)| match e {
            Effect::Open(cmd) => Some((*t, cmd.source.get())),
            _ => None,
        })
        .collect();
    assert_eq!(times.len(), 1);
}

#[test]
fn old_generation_budget_result_is_ignored_and_focus_opens_first() {
    let mut h = loaded_sized_open_cap(3);
    let quality = LayoutSettings {
        resource_mode: ResourceMode::Quality,
        ..Default::default()
    };
    let fx = h.now(vec![layout_with(
        2,
        quality,
        (1..=3).map(slot).collect(),
        Some(1),
    )]);
    let old = fx
        .iter()
        .find_map(|e| match e {
            Effect::SetDecodeBudget(t, SkipFrame::NonRef) => Some(*t),
            _ => None,
        })
        .unwrap();
    h.advance_to(21_000);
    h.now(vec![Input::Lifecycle { active: false }]);
    h.pump(22_000, |_| Reply::Live);
    let fx = h.now(vec![
        layout_with(3, quality, (1..=3).map(slot).collect(), Some(3)),
        Input::Lifecycle { active: true },
    ]);
    assert_eq!(opens(&fx)[0].source, source(3));
    h.pump(25_000, |_| Reply::Live);
    assert_ne!(h.view(2).generation, old.generation);
    let fx = h.now(vec![Input::EffectResult(old, EffectOutcome::Applied)]);
    assert!(fx.is_empty());
    assert!((1..=3).all(|i| h.view(i).ready));
}

#[test]
fn resize_does_not_retry_rejected_transitions_and_focus_changes_write_once() {
    let mut h = loaded_sized_open_cap(0);
    let quality = LayoutSettings {
        resource_mode: ResourceMode::Quality,
        ..Default::default()
    };
    h.now(vec![layout_with(
        2,
        quality,
        (1..=3).map(slot).collect(),
        Some(1),
    )]);
    h.pump(6_000, |_| Reply::Live);
    let v = h.view(2);
    let start = h.log.len();
    for i in 0..20u32 {
        let event = if i == 0 {
            layout_with(3, quality, (1..=3).map(slot).collect(), None)
        } else {
            Input::Resize {
                slot: 1,
                width: 640 + i * 2,
                height: 360,
            }
        };
        let fx = h.send(6_000 + u64::from(i) * 20, vec![event]);
        let rejected = fx
            .iter()
            .filter_map(|e| match e {
                Effect::SetDecodeBudget(t, _) if t.session == v.session => Some(
                    Input::EffectResult(*t, EffectOutcome::Failed(EffectError::Rejected)),
                ),
                Effect::SetDecodeBudget(t, _) => {
                    Some(Input::EffectResult(*t, EffectOutcome::Applied))
                }
                _ => None,
            })
            .collect();
        h.now(rejected);
    }
    let times: Vec<u64> = h.log[start..]
        .iter()
        .filter_map(|(at, e)| {
            matches!(e, Effect::SetDecodeBudget(t, _) if t.session == v.session).then_some(*at)
        })
        .collect();
    assert_eq!(times.len(), 1);

    let burst_start = h.log.len();
    for i in 1..=20u64 {
        let focus = if i % 2 == 1 { Some(1) } else { None };
        let fx = h.send(
            6_400 + i * 20,
            vec![layout_with(
                3 + i,
                quality,
                (1..=3).map(slot).collect(),
                focus,
            )],
        );
        let rejected: Vec<Input> = fx
            .iter()
            .filter_map(|e| match e {
                Effect::SetDecodeBudget(t, _) if t.session == v.session => Some(
                    Input::EffectResult(*t, EffectOutcome::Failed(EffectError::Rejected)),
                ),
                Effect::SetDecodeBudget(t, _) => {
                    Some(Input::EffectResult(*t, EffectOutcome::Applied))
                }
                _ => None,
            })
            .collect();
        if !rejected.is_empty() {
            h.now(rejected);
        }
    }
    let burst_writes: Vec<SkipFrame> = h.log[burst_start..]
        .iter()
        .filter_map(|(_, e)| match e {
            Effect::SetDecodeBudget(t, skip) if t.session == v.session => Some(*skip),
            _ => None,
        })
        .collect();
    assert_eq!(burst_writes, vec![SkipFrame::Default; 10]);
    assert!(
        !h.advance_to(15_000)
            .iter()
            .any(|e| matches!(e, Effect::SetDecodeBudget(..)))
    );
}

#[test]
fn resume_serializes_all_main_reopens_after_one_or_two_promotions() {
    for pause_at in [84_000, 85_500] {
        for silent in [false, true] {
            let mut h = loaded_sized_open_cap(15);
            h.pump(83_000, |_| Reply::Live);
            h.now(vec![Input::SetAdaptive { enabled: false }]);
            h.pump(pause_at, |_| Reply::Live);
            assert!(h.view(1).ready && h.view(2).ready);
            assert_eq!(h.view(1).stream, StreamKind::Main);
            assert_eq!(h.view(2).stream == StreamKind::Main, pause_at == 85_500);
            assert_eq!(h.view(3).stream, StreamKind::Sub);
            h.now(vec![Input::Lifecycle { active: false }]);
            let resume = pause_at + 1_000;
            h.pump(resume, |_| Reply::Live);
            let start = h.log.len();
            let first = open_for(&h.now(vec![Input::Lifecycle { active: true }]), 1);
            h.now(vec![Input::Opened(first.target)]);
            let completed = if silent {
                resume + 8_000
            } else {
                h.send(resume + 500, vec![Input::FirstFrame(first.target, frame())]);
                resume + 500
            };
            h.pump(resume + 40_000, |cmd| {
                if silent && cmd.source == source(1) {
                    Reply::Silent
                } else {
                    Reply::Live
                }
            });
            let times: Vec<_> = h.log[start..]
                .iter()
                .filter_map(|(t, e)| match e {
                    Effect::Open(cmd) if cmd.source != source(1) => Some((*t, cmd.source.get())),
                    _ => None,
                })
                .collect();
            assert!(h.view(2).ready && h.view(3).ready);
            assert_eq!(times, [(completed + 2_000, 2), (completed + 4_000, 3)]);
        }
    }
}

fn first_budget(fx: &[Effect]) -> Target {
    fx.iter()
        .find_map(|e| match e {
            Effect::SetDecodeBudget(t, _) => Some(*t),
            _ => None,
        })
        .expect("decode budget effect")
}

#[test]
fn toggle_adaptive_off_with_rejected_or_pending_budget_leaves_no_overdue_timer() {
    for rejected in [true, false] {
        let mut h = Harness::standard();
        h.send(
            0,
            vec![Input::SetAdaptive { enabled: true }, layout(1, &[1], None)],
        );
        let open = open_for(&h.last, 1);
        let b = first_budget(&live(&mut h, &open));
        if rejected {
            h.now(vec![Input::EffectResult(
                b,
                EffectOutcome::Failed(EffectError::Rejected),
            )]);
        }
        let disable_fx = h.send(500, vec![Input::SetAdaptive { enabled: false }]);
        assert!(
            !disable_fx
                .iter()
                .any(|e| matches!(e, Effect::SetDecodeBudget(..)))
        );
        for at in [1_000, 1_001, 1_500, 2_000, 4_999, 5_000, 5_100] {
            h.send(at, vec![Input::Tick]);
            assert!(h.engine.next_due().expect("next due").get() > h.now);
        }
    }
}

#[test]
fn continuous_budget_rejection_for_one_hour_emits_only_initial_write() {
    let mut cfg = EngineConfig::new(EPOCH);
    cfg.adaptive = true;
    let mut h = Harness::new(cfg);
    h.send(0, vec![layout(1, &[1], None)]);
    let open = open_for(&h.last, 1);
    live(&mut h, &open);
    let mut writes = Vec::new();
    while h.now < 3_600_000 {
        let events: Vec<Input> = h
            .last
            .iter()
            .filter_map(|e| match e {
                Effect::SetDecodeBudget(t, _) => {
                    writes.push(h.now);
                    Some(Input::EffectResult(
                        *t,
                        EffectOutcome::Failed(EffectError::Rejected),
                    ))
                }
                _ => None,
            })
            .collect();
        if !events.is_empty() {
            h.now(events);
        }
        let due = h.engine.next_due().expect("next due").get();
        assert!(due > h.now);
        h.send(due, vec![Input::Tick]);
    }
    assert_eq!(writes, vec![0]);
}

#[test]
fn disabled_late_applied_and_rejected_resize_match_base_writes() {
    for (at, outcome) in [
        (800, EffectOutcome::Applied),
        (100, EffectOutcome::Failed(EffectError::Rejected)),
    ] {
        let mut h = Harness::standard();
        h.send(0, vec![layout(1, &[1], None)]);
        let open = open_for(&h.last, 1);
        let b = first_budget(&live(&mut h, &open));
        h.send(at, vec![Input::EffectResult(b, outcome)]);
        h.send(
            900,
            vec![Input::Resize {
                slot: 0,
                width: 640,
                height: 360,
            }],
        );
        let times: Vec<u64> = h
            .log
            .iter()
            .filter_map(|(t, e)| matches!(e, Effect::SetDecodeBudget(..)).then_some(*t))
            .collect();
        assert_eq!(times, vec![0, 900]);
    }
}

#[test]
fn unconfirmed_budget_disables_only_its_loss_signal_and_recovers_via_peer_queue_or_confirm() {
    let quality = LayoutSettings {
        resource_mode: ResourceMode::Quality,
        ..Default::default()
    };
    for rejected in [false, true] {
        let mut h = loaded_sized_open_cap(0);
        let grid = |rev, focus| layout_with(rev, quality, vec![slot(1), slot(2), slot(3)], focus);
        h.now(vec![grid(2, Some(1))]);
        h.pump(6_000, |_| Reply::Live);
        let v2 = h.view(2);
        let v3 = h.view(3);
        let fx = h.now(vec![grid(3, None)]);
        let t2 = fx
            .iter()
            .find_map(|e| match e {
                Effect::SetDecodeBudget(t, SkipFrame::Default) if t.session == v2.session => {
                    Some(*t)
                }
                _ => None,
            })
            .expect("v2 default budget");
        let t3 = fx
            .iter()
            .find_map(|e| match e {
                Effect::SetDecodeBudget(t, SkipFrame::Default) if t.session == v3.session => {
                    Some(*t)
                }
                _ => None,
            })
            .expect("v3 default budget");
        h.now(vec![Input::EffectResult(t3, EffectOutcome::Applied)]);
        if rejected {
            h.now(vec![Input::EffectResult(
                t2,
                EffectOutcome::Failed(EffectError::Rejected),
            )]);
        }

        for i in 1..=5 {
            h.send(
                5_000 * i + 4_000,
                vec![Input::Metrics(MetricsSample {
                    session: Some((v2.session, v2.generation)),
                    sample: drops(50, 100),
                })],
            );
            h.pump(5_000 * i + 5_000, |_| Reply::Live);
        }
        assert_eq!(h.state().adaptive.step, AdaptiveStep::None);

        for i in 6..=9 {
            h.send(
                5_000 * i + 4_000,
                vec![
                    Input::Metrics(MetricsSample {
                        session: Some((v2.session, v2.generation)),
                        sample: drops(0, 1000),
                    }),
                    Input::Metrics(MetricsSample {
                        session: Some((v3.session, v3.generation)),
                        sample: drops(10, 100),
                    }),
                ],
            );
            h.pump(5_000 * i + 5_000, |_| Reply::Live);
        }
        assert_eq!(h.state().adaptive.step, AdaptiveStep::DeferAndSpace);
        assert_eq!(h.state().adaptive.reason, AdaptiveReason::FrameDrops);

        for i in 10..=24 {
            h.send(
                5_000 * i + 4_000,
                vec![
                    Input::Metrics(MetricsSample {
                        session: Some((v2.session, v2.generation)),
                        sample: drops(50, 100),
                    }),
                    Input::Metrics(MetricsSample {
                        session: Some((v3.session, v3.generation)),
                        sample: drops(0, 100),
                    }),
                ],
            );
            h.pump(5_000 * i + 5_000, |_| Reply::Live);
        }
        assert_eq!(h.state().adaptive.step, AdaptiveStep::None);
    }

    let mut h_queue = loaded_sized_open_cap(0);
    let grid = |rev, focus| layout_with(rev, quality, vec![slot(1), slot(2)], focus);
    h_queue.now(vec![grid(2, Some(1))]);
    h_queue.pump(6_000, |_| Reply::Live);
    let v2 = h_queue.view(2);
    let fx = h_queue.now(vec![grid(3, None)]);
    let t2 = fx
        .iter()
        .find_map(|e| match e {
            Effect::SetDecodeBudget(t, SkipFrame::Default) if t.session == v2.session => Some(*t),
            _ => None,
        })
        .expect("v2 default budget");
    for i in 1..=4 {
        h_queue.send(
            5_000 * i + 4_000,
            vec![Input::Metrics(MetricsSample {
                session: Some((v2.session, v2.generation)),
                sample: both(50, 100, 40_000, 16_667),
            })],
        );
        h_queue.pump(5_000 * i + 5_000, |_| Reply::Live);
    }
    assert_eq!(h_queue.state().adaptive.step, AdaptiveStep::DeferAndSpace);
    assert_eq!(h_queue.state().adaptive.reason, AdaptiveReason::RenderQueue);

    let confirm_at = h_queue.now + 1_000;
    h_queue.send(
        confirm_at,
        vec![Input::EffectResult(t2, EffectOutcome::Applied)],
    );
    let quiet_before = confirm_at + 4_000;
    h_queue.send(
        quiet_before,
        vec![Input::Metrics(MetricsSample {
            session: Some((v2.session, v2.generation)),
            sample: drops(50, 100),
        })],
    );
    h_queue.pump(confirm_at + 5_000, |_| Reply::Live);
    assert_eq!(h_queue.state().adaptive.step, AdaptiveStep::DeferAndSpace);
    assert_eq!(h_queue.state().adaptive.reason, AdaptiveReason::RenderQueue);

    let start = h_queue.now;
    for i in 1..=8 {
        h_queue.send(
            start + 5_000 * i - 1_000,
            vec![Input::Metrics(MetricsSample {
                session: Some((v2.session, v2.generation)),
                sample: drops(20, 100),
            })],
        );
        h_queue.pump(start + 5_000 * i, |_| Reply::Live);
    }
    assert_eq!(h_queue.state().adaptive.step, AdaptiveStep::ReduceHidden);
    assert_eq!(h_queue.state().adaptive.reason, AdaptiveReason::FrameDrops);
}

#[test]
fn late_nonref_applied_prevents_false_pressure_and_allows_default_on_unfocus() {
    let quality = LayoutSettings {
        resource_mode: ResourceMode::Quality,
        ..Default::default()
    };
    let grid = |rev, focus| layout_with(rev, quality, vec![slot(1), slot(2)], focus);

    let mut h_before = loaded_sized_open_cap(0);
    let v2 = h_before.view(2);
    let fx = h_before.send(6_000, vec![grid(2, Some(1))]);
    let nonref = fx
        .iter()
        .find_map(|e| match e {
            Effect::SetDecodeBudget(t, SkipFrame::NonRef) if t.session == v2.session => Some(*t),
            _ => None,
        })
        .expect("nonref budget");
    h_before.advance_to(126_000);
    h_before.now(vec![Input::EffectResult(nonref, EffectOutcome::Applied)]);
    let unfocus = h_before.now(vec![grid(3, None)]);
    let default_target = unfocus
        .iter()
        .find_map(|e| match e {
            Effect::SetDecodeBudget(t, SkipFrame::Default) if t.session == v2.session => Some(*t),
            _ => None,
        })
        .expect("default budget after late nonref");
    h_before.now(vec![Input::EffectResult(
        default_target,
        EffectOutcome::Applied,
    )]);
    for i in 1..=6 {
        h_before.send(
            126_000 + 5_000 * i,
            vec![Input::Metrics(MetricsSample {
                session: Some((v2.session, v2.generation)),
                sample: drops(25, 125),
            })],
        );
    }
    assert_ne!(h_before.state().adaptive.step, AdaptiveStep::None);

    let mut h_after = loaded_sized_open_cap(0);
    let v2 = h_after.view(2);
    let fx = h_after.send(6_000, vec![grid(2, Some(1))]);
    let nonref = fx
        .iter()
        .find_map(|e| match e {
            Effect::SetDecodeBudget(t, SkipFrame::NonRef) if t.session == v2.session => Some(*t),
            _ => None,
        })
        .expect("nonref budget");
    h_after.send(6_200, vec![grid(3, None)]);
    h_after.advance_to(8_200);
    h_after.now(vec![Input::EffectResult(nonref, EffectOutcome::Applied)]);
    for i in 1..=12 {
        h_after.send(
            8_200 + 5_000 * i,
            vec![Input::Metrics(MetricsSample {
                session: Some((v2.session, v2.generation)),
                sample: drops(25, 125),
            })],
        );
    }
    assert_eq!(h_after.state().adaptive.step, AdaptiveStep::None);
}

#[test]
fn resume_skips_failed_first_slot_and_restores_healthy_peers() {
    let mut h = loaded_sized_open_cap(15);
    h.pump(83_000, |_| Reply::Live);
    assert_eq!(h.state().adaptive.step, AdaptiveStep::PreferSubStream);
    assert!((1..=3).all(|i| h.view(i).stream == StreamKind::Sub));

    h.now(vec![Input::SetAdaptive { enabled: false }]);
    h.pump(84_000, |cmd| {
        if cmd.source == source(1) && cmd.stream == StreamKind::Main {
            Reply::Fail(FailureKind::Authentication)
        } else {
            Reply::Live
        }
    });
    assert_eq!(h.view(1).status, SessionStatus::Error);
    assert_eq!(
        h.view(1).failure,
        Some(FailureCause::Reported(FailureKind::Authentication))
    );
    assert_eq!(h.view(1).stream, StreamKind::Main);
    assert_eq!(h.view(2).stream, StreamKind::Sub);
    assert_eq!(h.view(3).stream, StreamKind::Sub);

    h.now(vec![Input::Lifecycle { active: false }]);
    h.pump(85_000, |_| Reply::Live);
    let start = h.log.len();
    h.now(vec![Input::Lifecycle { active: true }]);
    h.pump(95_000, |_| Reply::Live);

    let opens_after_resume: Vec<(u64, u64, StreamKind)> = h.log[start..]
        .iter()
        .filter_map(|(t, e)| match e {
            Effect::Open(cmd) => Some((*t, cmd.source.get(), cmd.stream)),
            _ => None,
        })
        .collect();
    assert_eq!(
        opens_after_resume,
        vec![(85_000, 2, StreamKind::Main), (87_000, 3, StreamKind::Main)]
    );
    assert_eq!(h.view(1).status, SessionStatus::Error);
    assert!(h.view(2).ready && h.view(2).stream == StreamKind::Main);
    assert!(h.view(3).ready && h.view(3).stream == StreamKind::Main);
}

#[test]
fn resume_skips_stuck_first_slot_and_restores_healthy_peers() {
    for pause_while_restoring in [false, true] {
        let mut h = loaded_sized_open_cap(15);
        h.pump(83_000, |_| Reply::Live);
        assert_eq!(h.state().adaptive.step, AdaptiveStep::PreferSubStream);

        h.now(vec![Input::SetAdaptive { enabled: false }]);
        if pause_while_restoring {
            h.pump(83_500, |cmd| {
                if cmd.source == source(1) && cmd.stream == StreamKind::Main {
                    Reply::Silent
                } else {
                    Reply::Live
                }
            });
            assert_eq!(h.view(1).status, SessionStatus::Connecting);
        } else {
            h.pump(84_000, |_| Reply::Live);
            assert!(h.view(1).ready && h.view(1).stream == StreamKind::Main);
        }
        assert_eq!(h.view(2).stream, StreamKind::Sub);
        assert_eq!(h.view(3).stream, StreamKind::Sub);

        let s1 = h.view(1).session;
        let closed = closes(&h.now(vec![Input::Lifecycle { active: false }]));
        assert!(closed.iter().any(|target| target.session == s1));
        let peer_closes: Vec<Input> = closed
            .into_iter()
            .filter(|target| target.session != s1)
            .map(Input::Closed)
            .collect();
        h.now(peer_closes);
        let stuck_at = h.now + DEFAULT_CLOSE_TIMEOUT.get() + 100;
        h.advance_to(stuck_at);
        assert_eq!(h.view(1).status, SessionStatus::Error);
        assert_eq!(h.view(1).failure, Some(FailureCause::CloseTimeout));

        let resume_at = h.now;
        let start = h.log.len();
        h.now(vec![Input::Lifecycle { active: true }]);
        h.pump(resume_at + 10_000, |_| Reply::Live);

        let opens_after_resume: Vec<(u64, u64, StreamKind)> = h.log[start..]
            .iter()
            .filter_map(|(t, e)| match e {
                Effect::Open(cmd) => Some((*t, cmd.source.get(), cmd.stream)),
                _ => None,
            })
            .collect();
        assert_eq!(
            opens_after_resume,
            vec![
                (resume_at, 2, StreamKind::Main),
                (resume_at + 2_000, 3, StreamKind::Main),
            ]
        );
        assert_eq!(h.view(1).status, SessionStatus::Error);
        assert_eq!(h.view(1).failure, Some(FailureCause::CloseTimeout));
        assert!(h.view(2).ready && h.view(2).stream == StreamKind::Main);
        assert!(h.view(3).ready && h.view(3).stream == StreamKind::Main);
    }
}

#[test]
fn expired_nonref_applied_fifo_after_rejected_nonref_requires_default_before_drops() {
    let quality = LayoutSettings {
        resource_mode: ResourceMode::Quality,
        ..Default::default()
    };
    let grid = |rev, focus| layout_with(rev, quality, vec![slot(1), slot(2)], focus);

    for deliver_op2_applied in [true, false] {
        let mut h = loaded_sized_open_cap(0);
        let v2 = h.view(2);

        let fx_focus_1 = h.send(6_000, vec![grid(2, Some(1))]);
        let op2 = fx_focus_1
            .iter()
            .find_map(|e| match e {
                Effect::SetDecodeBudget(t, SkipFrame::NonRef) if t.session == v2.session => {
                    Some(*t)
                }
                _ => None,
            })
            .expect("op2 nonref");

        h.send(6_750, vec![Input::Tick]);
        let fx_unfocus_1 = h.send(6_800, vec![grid(3, None)]);
        assert!(!fx_unfocus_1.iter().any(|e| {
            matches!(e, Effect::SetDecodeBudget(t, SkipFrame::Default) if t.session == v2.session)
        }));

        let fx_focus_2 = h.send(6_900, vec![grid(4, Some(1))]);
        let op3 = fx_focus_2
            .iter()
            .find_map(|e| match e {
                Effect::SetDecodeBudget(t, SkipFrame::NonRef) if t.session == v2.session => {
                    Some(*t)
                }
                _ => None,
            })
            .expect("op3 nonref");
        assert!(op3.op > op2.op);

        if deliver_op2_applied {
            h.send(
                7_000,
                vec![Input::EffectResult(op2, EffectOutcome::Applied)],
            );
        }
        h.send(
            7_050,
            vec![Input::EffectResult(
                op3,
                EffectOutcome::Failed(EffectError::Rejected),
            )],
        );

        let unfocus_start = h.log.len();
        let fx_unfocus_2 = h.send(7_100, vec![grid(5, None)]);
        let op4 = fx_unfocus_2
            .iter()
            .find_map(|e| match e {
                Effect::SetDecodeBudget(t, SkipFrame::Default) if t.session == v2.session => {
                    Some(*t)
                }
                _ => None,
            })
            .expect("op4 default");
        assert!(op4.op > op3.op);

        for i in 1..=6 {
            let at = 7_100 + 5_000 * i;
            h.advance_to(at - 1_000);
            h.send(
                at,
                vec![Input::Metrics(MetricsSample {
                    session: Some((v2.session, v2.generation)),
                    sample: drops(25, 125),
                })],
            );
        }
        assert_eq!(h.state().adaptive.step, AdaptiveStep::None);
        assert_eq!(h.state().adaptive.reason, AdaptiveReason::None);

        let default_writes: Vec<u64> = h.log[unfocus_start..]
            .iter()
            .filter_map(|(t, e)| {
                matches!(e, Effect::SetDecodeBudget(target, SkipFrame::Default) if target.session == v2.session)
                    .then_some(*t)
            })
            .collect();
        assert_eq!(default_writes, vec![7_100]);

        let confirm_at = h.now + 1_000;
        h.send(
            confirm_at,
            vec![Input::EffectResult(op4, EffectOutcome::Applied)],
        );

        h.send(
            confirm_at + 4_000,
            vec![Input::Metrics(MetricsSample {
                session: Some((v2.session, v2.generation)),
                sample: drops(25, 125),
            })],
        );
        assert_eq!(h.state().adaptive.step, AdaptiveStep::None);

        for i in 1..=4 {
            let at = confirm_at + 5_000 * i;
            h.advance_to(at - 1_000);
            h.send(
                at,
                vec![Input::Metrics(MetricsSample {
                    session: Some((v2.session, v2.generation)),
                    sample: drops(25, 125),
                })],
            );
        }
        assert_eq!(h.state().adaptive.step, AdaptiveStep::DeferAndSpace);
        assert_eq!(h.state().adaptive.reason, AdaptiveReason::FrameDrops);
    }
}
