use std::cell::RefCell;
use std::sync::{Mutex, MutexGuard};

use rtsp_core::{
    AdaptiveReason, AdaptiveState, AdaptiveStep, Effect, EngineState, FailureCause, Generation,
    Millis, OpId, OpenCommand, OpenOptions, RenderSize, SessionId, SessionStatus, SessionView,
    SourceId, StepOutput, StreamKind, Target,
};
use serde_json::{Value, json};

use super::*;
use crate::json::{Json, MAX_SAFE_INTEGER, Reader, Wire};
use crate::registry::MAX_ENGINES;
use crate::wire::{
    ADAPTIVE_REASONS, ADAPTIVE_STEPS, CAUSES, MAX_DIMENSION, MAX_EFFECTS, MAX_SESSIONS,
    SKIP_FRAMES, STATUSES, STREAMS, decode_config, encode_output,
};

type Hook = Box<dyn FnOnce()>;

thread_local! {
    static HOOK: RefCell<Option<Hook>> = const { RefCell::new(None) };
    static CREATED: RefCell<Vec<u64>> = const { RefCell::new(Vec::new()) };
}

static SERIAL: Mutex<()> = Mutex::new(());

pub(crate) fn hook() {
    if let Some(action) = HOOK.with(|slot| slot.borrow_mut().take()) {
        action();
    }
}

fn arm(action: impl FnOnce() + 'static) {
    HOOK.with(|slot| *slot.borrow_mut() = Some(Box::new(action)));
}

struct Serial {
    _lock: MutexGuard<'static, ()>,
}

impl Drop for Serial {
    fn drop(&mut self) {
        for id in CREATED.with(RefCell::take) {
            rtsp_destroy(id);
        }
        HOOK.with(|slot| slot.borrow_mut().take());
    }
}

fn serial() -> Serial {
    let lock = SERIAL
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    HOOK.with(|slot| slot.borrow_mut().take());
    Serial { _lock: lock }
}

fn fixture(name: &str) -> Value {
    let path = format!(
        "{}/../../../test/fixtures/engine/abi/{name}.json",
        env!("CARGO_MANIFEST_DIR")
    );
    let text = std::fs::read_to_string(&path).expect("fixture");
    serde_json::from_str(&text).expect("fixture json")
}

fn status_named(name: &str) -> Status {
    match name {
        "ok" => Status::Ok,
        "version" => Status::Version,
        "format" => Status::Format,
        "limit" => Status::Limit,
        "invalid_id" => Status::InvalidId,
        "capacity" => Status::Capacity,
        "internal" => Status::Internal,
        "busy" => Status::Busy,
        other => panic!("unknown status {other}"),
    }
}

fn base64(text: &str) -> Vec<u8> {
    const ALPHABET: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut bits = 0u32;
    let mut count = 0;
    let mut bytes = Vec::new();
    for symbol in text.bytes().filter(|byte| *byte != b'=') {
        let value = ALPHABET
            .iter()
            .position(|candidate| *candidate == symbol)
            .expect("base64");
        bits = (bits << 6) | value as u32;
        count += 6;
        if count >= 8 {
            count -= 8;
            bytes.push((bits >> count) as u8);
        }
    }
    bytes
}

fn payload(vector: &Value) -> Vec<u8> {
    match (vector.get("payload"), vector.get("payload_base64")) {
        (Some(Value::String(text)), _) => text.as_bytes().to_vec(),
        (_, Some(Value::String(encoded))) => base64(encoded),
        _ => panic!("vector without payload"),
    }
}

fn vectors<'a>(document: &'a Value, group: &str) -> &'a Vec<Value> {
    document[group].as_array().expect("vector group")
}

fn config_bytes(epoch: u64) -> Vec<u8> {
    serde_json::to_vec(&json!({
        "version": 1,
        "epoch": epoch.to_string(),
        "first_frame_timeout_ms": 8000,
        "open_timeout_ms": 8000,
        "close_timeout_ms": 10000,
        "retry_enabled": true,
        "live_tuning": false,
        "sized_textures": false,
        "open_cap": false,
        "jitter_seed": "0",
    }))
    .expect("config")
}

fn create_raw(config: &[u8]) -> (i32, u64) {
    let mut id = u64::MAX;
    let status = unsafe {
        rtsp_create(
            config.as_ptr(),
            u32::try_from(config.len()).expect("len"),
            &mut id,
        )
    };
    if status == 0 {
        CREATED.with(|created| created.borrow_mut().push(id));
    }
    (status, id)
}

fn create(epoch: u64) -> u64 {
    let (status, id) = create_raw(&config_bytes(epoch));
    assert_eq!(status, 0);
    assert_ne!(id, 0);
    id
}

struct Reply {
    status: i32,
    written: u32,
    output: Vec<u8>,
}

fn step_raw(id: u64, input: &[u8], capacity: usize) -> Reply {
    let mut output = vec![0xA5u8; capacity];
    let mut written = u32::MAX;
    let status = unsafe {
        rtsp_step(
            id,
            input.as_ptr(),
            u32::try_from(input.len()).expect("len"),
            if capacity == 0 {
                ptr::null_mut()
            } else {
                output.as_mut_ptr()
            },
            u32::try_from(capacity).expect("capacity"),
            &mut written,
        )
    };
    Reply {
        status,
        written,
        output,
    }
}

fn step(id: u64, input: &[u8]) -> Vec<u8> {
    let first = step_raw(id, input, 16 * 1024);
    let reply = if first.status == code(Status::Capacity) {
        step_raw(id, input, first.written as usize)
    } else {
        first
    };
    assert_eq!(reply.status, 0, "step status");
    reply.output[..reply.written as usize].to_vec()
}

fn destroy(id: u64) -> i32 {
    rtsp_destroy(id)
}

fn layout_slot(index: usize) -> Value {
    json!({
        "source": (index + 1).to_string(),
        "visible": true,
        "has_sub_stream": index.is_multiple_of(2),
        "revision": "1",
    })
}

fn batch(epoch: u64, seq: u64, now_ms: u64, events: Vec<Value>) -> Vec<u8> {
    serde_json::to_vec(&json!({
        "version": 1,
        "epoch": epoch.to_string(),
        "seq": seq.to_string(),
        "now_ms": now_ms,
        "events": events,
    }))
    .expect("batch")
}

fn largest_layout(seq: u64) -> Vec<u8> {
    let slots: Vec<Value> = (0..256).map(layout_slot).collect();
    batch(
        1,
        seq,
        1000,
        vec![
            json!({
                "type": "replace_layout",
                "page_revision": "1",
                "settings": {
                    "profile": "standard",
                    "resource_mode": "other",
                    "default_stream_mode": "auto",
                    "simple_mode": false,
                    "desktop": true,
                    "manual_stream": null,
                    "buffer_ms": 400,
                },
                "focus": null,
                "slots": slots,
            }),
            json!({"type": "lifecycle", "active": true}),
        ],
    )
}

fn tick(seq: u64, now_ms: u64) -> Vec<u8> {
    batch(1, seq, now_ms, vec![json!({"type": "tick"})])
}

fn target(reader: &mut Reader<'_>) -> Wire<Target> {
    Ok(Target {
        session: SessionId::new(reader.non_zero_id("session_id")?)
            .map_err(|_| WireError::Format)?,
        generation: Generation::new(reader.id("generation")?),
        op: OpId::new(reader.id("op_id")?),
    })
}

fn decode_session(mut reader: Reader<'_>) -> Wire<SessionView> {
    let view = SessionView {
        session: SessionId::new(reader.non_zero_id("session_id")?)
            .map_err(|_| WireError::Format)?,
        source: SourceId::new(reader.id("source")?),
        generation: Generation::new(reader.id("generation")?),
        status: reader.choice("status", &STATUSES)?,
        ready: reader.flag("ready")?,
        frame_signal: reader.flag("frame_signal")?,
        stream: reader.choice("stream", &STREAMS)?,
        failure: reader.optional_choice("failure", &CAUSES)?,
        failures: count(reader.integer("failures", 0, i64::from(u32::MAX))?),
        reconnects: count(reader.integer("reconnects", 0, i64::from(u32::MAX))?),
        retry_at: reader
            .optional_integer("retry_at_ms", 0, MAX_SAFE_INTEGER)?
            .map(|value| Millis::new(value.unsigned_abs())),
    };
    reader.finish()?;
    Ok(view)
}

fn count(value: i64) -> u32 {
    u32::try_from(value).expect("bounded count")
}

enum Decoded {
    Effect(Effect),
    State(EngineState),
}

fn decode_effect(mut reader: Reader<'_>) -> Wire<Decoded> {
    let decoded = match reader.text("type")? {
        "open" => {
            let target = target(&mut reader)?;
            let source = SourceId::new(reader.id("source")?);
            let revision = reader.id("revision")?;
            let stream = reader.choice("stream", &STREAMS)?;
            let mut options = reader.object("options")?;
            let parsed = OpenOptions {
                buffer: rtsp_core::Bytes::new(
                    options
                        .integer("buffer_bytes", 0, MAX_SAFE_INTEGER)?
                        .unsigned_abs(),
                ),
                live_tuning: options.flag("live_tuning")?,
            };
            options.finish()?;
            let deadline = reader
                .optional_integer("deadline_ms", 0, MAX_SAFE_INTEGER)?
                .map(|value| Millis::new(value.unsigned_abs()));
            Decoded::Effect(Effect::Open(OpenCommand {
                target,
                source,
                revision,
                stream,
                options: parsed,
                deadline,
            }))
        }
        "close" => Decoded::Effect(Effect::Close(target(&mut reader)?)),
        "set_decode_budget" => {
            let target = target(&mut reader)?;
            Decoded::Effect(Effect::SetDecodeBudget(
                target,
                reader.choice("skip_frame", &SKIP_FRAMES)?,
            ))
        }
        "set_texture_size" => {
            let target = target(&mut reader)?;
            let size = match reader.optional_object("size")? {
                None => None,
                Some(mut size) => {
                    let width = size.integer("width", 1, MAX_DIMENSION)?;
                    let height = size.integer("height", 1, MAX_DIMENSION)?;
                    size.finish()?;
                    Some(RenderSize::new(count(width), count(height)))
                }
            };
            Decoded::Effect(Effect::SetTextureSize(target, size))
        }
        "probe_health" => Decoded::Effect(Effect::ProbeHealth(target(&mut reader)?)),
        "publish_state" => {
            let pending_opens = count(reader.integer("pending_opens", 0, i64::from(u32::MAX))?);
            let recovery = reader.flag("recovery")?;
            let adaptive = match reader.optional_object_if_present("adaptive")? {
                None => AdaptiveState::disabled(),
                Some(mut item) => {
                    let enabled = item.flag("enabled")?;
                    let step = item.choice("step", &ADAPTIVE_STEPS)?;
                    let reason = item.choice("reason", &ADAPTIVE_REASONS)?;
                    let suggested_page_size = item
                        .optional_integer("suggested_page_size", 1, MAX_SESSIONS as i64)?
                        .map(count);
                    item.finish()?;
                    AdaptiveState {
                        enabled,
                        step,
                        reason,
                        suggested_page_size,
                    }
                }
            };
            let sessions = reader
                .objects("sessions", MAX_SESSIONS, 0)?
                .into_iter()
                .map(decode_session)
                .collect::<Wire<Vec<_>>>()?;
            Decoded::State(EngineState {
                sessions,
                pending_opens,
                recovery,
                adaptive,
            })
        }
        _ => return Err(WireError::Format),
    };
    reader.finish()?;
    Ok(decoded)
}

fn decode_output(bytes: &[u8]) -> Wire<(u64, StepOutput)> {
    if bytes.len() > MAX_BYTES {
        return Err(WireError::Limit);
    }
    let json = Json::parse(bytes)?;
    let mut reader = Reader::root(&json)?;
    reader.version(1)?;
    let sequence = reader.id("seq")?;
    let mut effects = Vec::new();
    let mut state = None;
    for item in reader.objects("effects", MAX_EFFECTS, 0)? {
        match decode_effect(item)? {
            Decoded::Effect(effect) if state.is_none() => effects.push(effect),
            Decoded::State(published) if state.is_none() => state = Some(published),
            _ => return Err(WireError::Format),
        }
    }
    let next_due = reader
        .optional_integer("next_due_ms", 0, MAX_SAFE_INTEGER)?
        .map(|value| Millis::new(value.unsigned_abs()));
    reader.finish()?;
    Ok((
        sequence,
        StepOutput {
            effects,
            state,
            next_due,
        },
    ))
}

#[test]
fn exports_abi_version_one() {
    assert_eq!(rtsp_abi_version(), 1);
}

#[test]
fn status_codes_match_the_shared_vector() {
    let document = fixture("status");
    assert_eq!(document["abi_version"], json!(rtsp_abi_version()));
    for entry in vectors(&document, "codes") {
        let name = entry["status"].as_str().expect("name");
        assert_eq!(
            entry["code"].as_i64(),
            Some(i64::from(code(status_named(name))))
        );
    }
    for unexpected in vectors(&document["unexpected"], "codes") {
        let value = unexpected.as_i64().expect("code");
        assert!(!(0..=7).contains(&value));
    }
}

#[test]
fn config_vectors_replay_through_the_abi() {
    let _serial = serial();
    let document = fixture("config");
    for vector in vectors(&document, "valid") {
        let config = serde_json::to_vec(&vector["document"]).expect("document");
        let (status, id) = create_raw(&config);
        assert_eq!(status, 0, "{}", vector["name"]);
        assert_ne!(id, 0);
        assert_eq!(destroy(id), 0);
    }
    for vector in vectors(&document, "invalid") {
        let expected = code(status_named(vector["status"].as_str().expect("status")));
        let (status, id) = create_raw(&payload(vector));
        assert_eq!(status, expected, "{}", vector["name"]);
        assert_eq!(id, 0);
    }
}

#[test]
fn config_carries_the_open_cap_flag() {
    let mut config: Value = serde_json::from_slice(&config_bytes(1)).expect("config");
    let disabled = decode_config(&serde_json::to_vec(&config).expect("config")).expect("valid");
    assert!(!disabled.open_cap);
    assert!(!disabled.adaptive);
    config["open_cap"] = json!(true);
    config["adaptive"] = json!(true);
    let enabled = decode_config(&serde_json::to_vec(&config).expect("config")).expect("valid");
    assert!(enabled.open_cap);
    assert!(enabled.adaptive);
    config["adaptive"] = json!(false);
    let explicit_false =
        decode_config(&serde_json::to_vec(&config).expect("config")).expect("valid");
    assert!(!explicit_false.adaptive);
}

#[test]
fn adaptive_events_round_trip_through_the_abi() {
    let _serial = serial();
    let mut cfg: Value = serde_json::from_slice(&config_bytes(1)).expect("config");
    cfg["adaptive"] = json!(true);
    let (status, id) = create_raw(&serde_json::to_vec(&cfg).expect("config"));
    assert_eq!(status, 0);

    let open_batch = batch(
        1,
        1,
        0,
        vec![json!({
            "type": "replace_layout",
            "page_revision": "1",
            "settings": {
                "profile": "standard",
                "resource_mode": "quality",
                "default_stream_mode": "auto",
                "simple_mode": false,
                "desktop": true,
                "manual_stream": null,
                "buffer_ms": 400,
            },
            "focus": null,
            "slots": [
                {"source": "1", "visible": true, "has_sub_stream": true, "revision": "1"},
            ],
        })],
    );
    let (_, first_out) = decode_output(&step(id, &open_batch)).expect("decode");
    let open = match first_out.effects.first().expect("open") {
        Effect::Open(cmd) => *cmd,
        other => panic!("expected open, got {other:?}"),
    };
    let live_batch = batch(
        1,
        2,
        100,
        vec![
            json!({
                "type": "opened",
                "session_id": open.target.session.get().to_string(),
                "generation": open.target.generation.get().to_string(),
                "op_id": open.target.op.get().to_string(),
            }),
            json!({
                "type": "first_frame",
                "session_id": open.target.session.get().to_string(),
                "generation": open.target.generation.get().to_string(),
                "op_id": open.target.op.get().to_string(),
                "width": 1920,
                "height": 1080,
                "rect_width": 640,
                "rect_height": 360,
            }),
        ],
    );
    let (_, live_out) = decode_output(&step(id, &live_batch)).expect("decode");
    let budget = live_out
        .effects
        .iter()
        .find_map(|fx| match fx {
            Effect::SetDecodeBudget(target, _) => Some(*target),
            _ => None,
        })
        .expect("decode budget");
    let ack_budget = batch(
        1,
        3,
        100,
        vec![json!({
            "type": "effect_result",
            "session_id": budget.session.get().to_string(),
            "generation": budget.generation.get().to_string(),
            "op_id": budget.op.get().to_string(),
            "outcome": "applied",
        })],
    );
    step(id, &ack_budget);

    let mut seq = 4u64;
    for at in [10_000u64, 15_000, 20_000] {
        let m = batch(
            1,
            seq,
            at,
            vec![json!({
                "type": "metrics",
                "session_id": null,
                "generation": null,
                "dropped_frames": 10,
                "total_frames": 100,
                "intentional_drops": false,
                "render_queue_p95_us": null,
                "frame_interval_us": null,
                "network_issue": false,
            })],
        );
        seq += 1;
        let (_, out) = decode_output(&step(id, &m)).expect("decode");
        if at == 20_000 {
            let state = out.state.expect("published adaptive step");
            assert!(state.adaptive.enabled);
            assert_eq!(state.adaptive.step, AdaptiveStep::DeferAndSpace);
            assert_eq!(state.adaptive.reason, AdaptiveReason::FrameDrops);
        }
    }

    let disable = batch(
        1,
        seq,
        21_000,
        vec![json!({"type": "set_adaptive", "enabled": false})],
    );
    let (_, disabled_out) = decode_output(&step(id, &disable)).expect("decode");
    let state = disabled_out.state.expect("published disable");
    assert_eq!(state.adaptive, AdaptiveState::disabled());
    assert_eq!(destroy(id), 0);
}

#[test]
fn config_rejects_version_and_zero_close_timeout() {
    let _serial = serial();
    let mut config: Value = serde_json::from_slice(&config_bytes(1)).expect("config");
    config["version"] = json!(2);
    let (status, id) = create_raw(&serde_json::to_vec(&config).expect("config"));
    assert_eq!((status, id), (code(Status::Version), 0));
    config["version"] = json!(1);
    config["close_timeout_ms"] = json!(0);
    let (status, id) = create_raw(&serde_json::to_vec(&config).expect("config"));
    assert_eq!((status, id), (code(Status::Limit), 0));
    config["close_timeout_ms"] = json!(MAX_SAFE_INTEGER + 1);
    let (status, _) = create_raw(&serde_json::to_vec(&config).expect("config"));
    assert_eq!(status, code(Status::Limit));
}

#[test]
fn input_vectors_replay_through_the_abi() {
    let _serial = serial();
    let document = fixture("input");
    for vector in vectors(&document, "valid") {
        let body = &vector["document"];
        let epoch: u64 = body["epoch"].as_str().expect("epoch").parse().expect("u64");
        let id = create(epoch);
        let input = serde_json::to_vec(body).expect("input");
        let output = step(id, &input);
        let (sequence, _) = decode_output(&output).expect("output decodes");
        assert_eq!(sequence.to_string(), body["seq"].as_str().expect("seq"));
        assert_eq!(step(id, &input), output, "{} replay", vector["name"]);
        assert_eq!(destroy(id), 0);
    }
}

#[test]
fn invalid_input_vectors_fail_without_mutation() {
    let _serial = serial();
    let document = fixture("input");
    let reference = create(1);
    let first = largest_layout(1);
    let expected = step(reference, &first);
    let id = create(1);
    for vector in vectors(&document, "invalid") {
        let wanted = code(status_named(vector["status"].as_str().expect("status")));
        let reply = step_raw(id, &payload(vector), 256 * 1024);
        assert_eq!(reply.status, wanted, "{}", vector["name"]);
        assert_eq!(reply.written, 0, "{}", vector["name"]);
        assert!(reply.output.iter().all(|byte| *byte == 0xA5));
    }
    assert_eq!(step(id, &first), expected);
    assert_eq!(destroy(id), 0);
    assert_eq!(destroy(reference), 0);
}

#[test]
fn output_vectors_match_the_encoder() {
    let document = fixture("output");
    for vector in vectors(&document, "valid") {
        let body = &vector["document"];
        let bytes = serde_json::to_vec(body).expect("output");
        let (sequence, output) = decode_output(&bytes).expect("valid output decodes");
        let encoded = encode_output(sequence, &output).expect("encodes");
        let reencoded: Value = serde_json::from_slice(&encoded).expect("json");
        assert_eq!(&reencoded, body, "{}", vector["name"]);
    }
    for vector in vectors(&document, "invalid") {
        let wanted = status_named(vector["status"].as_str().expect("status"));
        let found = decode_output(&payload(vector))
            .map(|_| ())
            .map_err(Status::from);
        assert_eq!(found, Err(wanted), "{}", vector["name"]);
    }
}

#[test]
fn encoder_follows_core_types_for_open_deadline_and_close_timeout() {
    let target = Target {
        session: SessionId::new(7).expect("id"),
        generation: Generation::new(2),
        op: OpId::new(3),
    };
    let open = |deadline| {
        Effect::Open(OpenCommand {
            target,
            source: SourceId::new(9),
            revision: 1,
            stream: StreamKind::Main,
            options: OpenOptions {
                buffer: rtsp_core::Bytes::new(1024),
                live_tuning: true,
            },
            deadline,
        })
    };
    let output = StepOutput {
        effects: vec![
            open(None),
            open(Some(Millis::new(u64::MAX))),
            Effect::SetTextureSize(target, Some(RenderSize::new(640, 360))),
        ],
        state: Some(EngineState {
            sessions: vec![SessionView {
                session: target.session,
                source: SourceId::new(9),
                generation: target.generation,
                status: SessionStatus::Error,
                ready: false,
                frame_signal: false,
                stream: StreamKind::Main,
                failure: Some(FailureCause::CloseTimeout),
                failures: 1,
                reconnects: 0,
                retry_at: Some(Millis::new(u64::MAX)),
            }],
            pending_opens: 0,
            recovery: true,
            adaptive: AdaptiveState::disabled(),
        }),
        next_due: Some(Millis::new(u64::MAX)),
    };
    let encoded: Value =
        serde_json::from_slice(&encode_output(u64::MAX, &output).expect("encodes")).expect("json");
    assert_eq!(encoded["seq"], json!("18446744073709551615"));
    assert_eq!(encoded["effects"][0]["deadline_ms"], Value::Null);
    assert_eq!(
        encoded["effects"][1]["deadline_ms"],
        json!(MAX_SAFE_INTEGER)
    );
    assert_eq!(encoded["effects"][3]["recovery"], json!(true));
    assert_eq!(
        encoded["effects"][3]["sessions"][0]["failure"],
        json!("close_timeout")
    );
    assert_eq!(
        encoded["effects"][3]["sessions"][0]["retry_at_ms"],
        json!(MAX_SAFE_INTEGER)
    );
    assert_eq!(encoded["next_due_ms"], json!(MAX_SAFE_INTEGER));
}

#[test]
fn encoder_rejects_outputs_beyond_the_contract() {
    let target = Target {
        session: SessionId::new(1).expect("id"),
        generation: Generation::new(1),
        op: OpId::new(1),
    };
    let many = StepOutput {
        effects: vec![Effect::ProbeHealth(target); MAX_EFFECTS + 1],
        state: None,
        next_due: None,
    };
    assert_eq!(encode_output(1, &many), Err(WireError::Limit));
    let wide = StepOutput {
        effects: vec![Effect::SetTextureSize(
            target,
            Some(RenderSize::new(65_536, 10)),
        )],
        state: None,
        next_due: None,
    };
    assert_eq!(encode_output(1, &wide), Err(WireError::Limit));
    let view = SessionView {
        session: target.session,
        source: SourceId::new(1),
        generation: target.generation,
        status: SessionStatus::Playing,
        ready: true,
        frame_signal: true,
        stream: StreamKind::Sub,
        failure: None,
        failures: 0,
        reconnects: 0,
        retry_at: None,
    };
    let crowded = StepOutput {
        effects: Vec::new(),
        state: Some(EngineState {
            sessions: vec![view; MAX_SESSIONS + 1],
            pending_opens: 0,
            recovery: false,
            adaptive: AdaptiveState::disabled(),
        }),
        next_due: None,
    };
    assert_eq!(encode_output(1, &crowded), Err(WireError::Limit));
    let invalid_page = StepOutput {
        effects: Vec::new(),
        state: Some(EngineState {
            sessions: Vec::new(),
            pending_opens: 0,
            recovery: false,
            adaptive: AdaptiveState {
                enabled: true,
                step: AdaptiveStep::SuggestSmallerPage,
                reason: AdaptiveReason::FrameDrops,
                suggested_page_size: Some(0),
            },
        }),
        next_due: None,
    };
    assert_eq!(encode_output(1, &invalid_page), Err(WireError::Limit));
}

#[test]
#[should_panic(expected = "abandoned mid-test")]
fn a_failing_test_releases_its_engines_and_hook() {
    let _serial = serial();
    for _ in 0..MAX_ENGINES {
        create(1);
    }
    arm(|| panic!("stale hook"));
    panic!("abandoned mid-test");
}

#[test]
fn short_buffer_reports_size_without_consuming_the_batch() {
    let _serial = serial();
    let reference = create(1);
    let input = largest_layout(1);
    let expected = step(reference, &input);
    assert!(expected.len() > 16 * 1024);
    let id = create(1);
    let probe = step_raw(id, &input, 0);
    assert_eq!(probe.status, code(Status::Capacity));
    assert_eq!(probe.written as usize, expected.len());
    let short = step_raw(id, &input, 64);
    assert_eq!(short.status, code(Status::Capacity));
    assert_eq!(short.written as usize, expected.len());
    assert!(short.output.iter().all(|byte| *byte == 0xA5));
    let exact = step_raw(id, &input, expected.len());
    assert_eq!(exact.status, 0);
    assert_eq!(exact.output, expected);
    let replay = step_raw(id, &input, expected.len());
    assert_eq!((replay.status, replay.output), (0, expected.clone()));
    let stale = step_raw(id, &tick(1, 1000), 1024);
    assert_eq!((stale.status, stale.written), (code(Status::Format), 0));
    let next_reference = step(reference, &tick(2, 1500));
    let next = step(id, &tick(2, 1500));
    assert_eq!(next, next_reference);
    assert_eq!(destroy(id), 0);
    assert_eq!(destroy(reference), 0);
}

#[test]
fn engine_errors_map_to_stable_statuses() {
    let _serial = serial();
    let id = create(5);
    assert_eq!(
        step_raw(id, &tick(1, 10), 4096).status,
        code(Status::Format)
    );
    let id_ok = create(1);
    step(id_ok, &tick(3, 100));
    assert_eq!(
        step_raw(id_ok, &tick(4, 99), 4096).status,
        code(Status::Format)
    );
    let resize = batch(
        1,
        5,
        100,
        vec![json!({"type": "resize", "slot": 255, "width": 1, "height": 1})],
    );
    let status = step_raw(id_ok, &resize, 4096).status;
    assert!(status == 0 || status == code(Status::Limit));
    assert_eq!(destroy(id), 0);
    assert_eq!(destroy(id_ok), 0);
}

#[test]
fn stale_and_repeated_ids_are_rejected() {
    let _serial = serial();
    let first = create(1);
    assert_eq!(destroy(first), 0);
    assert_eq!(destroy(first), code(Status::InvalidId));
    assert_eq!(
        step_raw(first, &tick(1, 1), 1024).status,
        code(Status::InvalidId)
    );
    let second = create(1);
    assert_ne!(second, first);
    assert_eq!(
        step_raw(first, &tick(1, 1), 1024).status,
        code(Status::InvalidId)
    );
    assert_eq!(destroy(first), code(Status::InvalidId));
    step(second, &tick(1, 1));
    for bogus in [0, 1, u64::MAX, (1 << 32) | (MAX_ENGINES as u64 + 1)] {
        assert_eq!(destroy(bogus), code(Status::InvalidId));
        assert_eq!(
            step_raw(bogus, &tick(1, 1), 1024).status,
            code(Status::InvalidId)
        );
    }
    assert_eq!(destroy(second), 0);
}

#[test]
fn registry_saturates_and_recovers() {
    let _serial = serial();
    let ids: Vec<u64> = (0..MAX_ENGINES).map(|_| create(1)).collect();
    let (status, id) = create_raw(&config_bytes(1));
    assert_eq!((status, id), (code(Status::Limit), 0));
    assert_eq!(destroy(ids[3]), 0);
    let reused = create(1);
    assert_ne!(reused, ids[3]);
    assert_eq!(reused & 0xFFFF_FFFF, ids[3] & 0xFFFF_FFFF);
    for id in ids.iter().filter(|id| **id != ids[3]) {
        assert_eq!(destroy(*id), 0);
    }
    assert_eq!(destroy(reused), 0);
}

#[test]
fn invalid_pointers_and_sizes_are_rejected_before_access() {
    let _serial = serial();
    let config = config_bytes(1);
    let mut id = 0u64;
    let len = u32::try_from(config.len()).expect("len");
    assert_eq!(
        unsafe { rtsp_create(ptr::null(), len, &mut id) },
        code(Status::Format)
    );
    assert_eq!(
        unsafe { rtsp_create(config.as_ptr(), len, ptr::null_mut()) },
        code(Status::Format)
    );
    let mut storage = [0u64; 2];
    let misaligned = storage
        .as_mut_ptr()
        .cast::<u8>()
        .wrapping_add(1)
        .cast::<u64>();
    assert_eq!(
        unsafe { rtsp_create(config.as_ptr(), len, misaligned) },
        code(Status::Format)
    );
    let mut shared = config.clone();
    shared.extend_from_slice(&[0; 16]);
    let inside = shared.as_mut_ptr().cast::<u64>();
    if inside.is_aligned() {
        assert_eq!(
            unsafe { rtsp_create(shared.as_ptr(), len, inside) },
            code(Status::Format)
        );
    }
    let oversized = vec![b' '; MAX_BYTES + 1];
    let (status, id) = create_raw(&oversized);
    assert_eq!((status, id), (code(Status::Limit), 0));
    let engine = create(1);
    let input = tick(1, 1);
    let input_len = u32::try_from(input.len()).expect("len");
    let mut output = vec![0u8; 1024];
    let mut written = 7u32;
    assert_eq!(
        unsafe {
            rtsp_step(
                engine,
                input.as_ptr(),
                input_len,
                output.as_mut_ptr(),
                1024,
                ptr::null_mut(),
            )
        },
        code(Status::Format)
    );
    assert_eq!(
        unsafe {
            rtsp_step(
                engine,
                ptr::null(),
                input_len,
                output.as_mut_ptr(),
                1024,
                &mut written,
            )
        },
        code(Status::Format)
    );
    assert_eq!(
        unsafe {
            rtsp_step(
                engine,
                input.as_ptr(),
                input_len,
                ptr::null_mut(),
                1024,
                &mut written,
            )
        },
        code(Status::Format)
    );
    let mut overlap = input.clone();
    overlap.resize(2048, 0);
    assert_eq!(
        unsafe {
            rtsp_step(
                engine,
                overlap.as_ptr(),
                input_len,
                overlap.as_mut_ptr().wrapping_add(4),
                1024,
                &mut written,
            )
        },
        code(Status::Format)
    );
    let mut words = [0u32; 2];
    let misaligned_written = words
        .as_mut_ptr()
        .cast::<u8>()
        .wrapping_add(1)
        .cast::<u32>();
    assert_eq!(
        unsafe {
            rtsp_step(
                engine,
                input.as_ptr(),
                input_len,
                output.as_mut_ptr(),
                1024,
                misaligned_written,
            )
        },
        code(Status::Format)
    );
    let big = step_raw(engine, &oversized, 1024);
    assert_eq!((big.status, big.written), (code(Status::Limit), 0));
    step(engine, &input);
    assert_eq!(destroy(engine), 0);
}

#[test]
fn panic_in_step_poisons_the_instance() {
    let _serial = serial();
    let id = create(1);
    step(id, &tick(1, 1));
    arm(|| panic!("simulated"));
    let reply = step_raw(id, &tick(2, 2), 4096);
    assert_eq!((reply.status, reply.written), (code(Status::Internal), 0));
    assert_eq!(
        step_raw(id, &tick(3, 3), 4096).status,
        code(Status::Internal)
    );
    assert_eq!(destroy(id), 0);
    assert_eq!(destroy(id), code(Status::InvalidId));
    let fresh = create(1);
    step(fresh, &tick(1, 1));
    assert_eq!(destroy(fresh), 0);
}

#[test]
fn panic_in_create_leaks_no_slot() {
    let _serial = serial();
    for _ in 0..MAX_ENGINES + 1 {
        arm(|| panic!("simulated"));
        let (status, id) = create_raw(&config_bytes(1));
        assert_eq!((status, id), (code(Status::Internal), 0));
    }
    let ids: Vec<u64> = (0..MAX_ENGINES).map(|_| create(1)).collect();
    for id in ids {
        assert_eq!(destroy(id), 0);
    }
}

#[test]
fn destroy_and_step_report_busy_while_a_step_is_in_flight() {
    let _serial = serial();
    let id = create(1);
    let observed = std::rc::Rc::new(RefCell::new(Vec::new()));
    let sink = observed.clone();
    arm(move || {
        sink.borrow_mut().push(destroy(id));
        sink.borrow_mut()
            .push(step_raw(id, &tick(9, 9), 1024).status);
    });
    let output = step(id, &tick(1, 1));
    assert!(decode_output(&output).is_ok());
    assert_eq!(*observed.borrow(), [code(Status::Busy), code(Status::Busy)]);
    assert_eq!(destroy(id), 0);
}

#[test]
fn concurrent_steps_and_destroy_never_overlap() {
    let _serial = serial();
    for _ in 0..8 {
        let id = create(1);
        let workers: Vec<_> = (0..4u64)
            .map(|worker| {
                std::thread::spawn(move || {
                    let mut statuses = Vec::new();
                    for round in 0..50u64 {
                        let seq = worker * 1000 + round + 1;
                        statuses.push(step_raw(id, &tick(seq, seq), 4096).status);
                    }
                    statuses
                })
            })
            .collect();
        let closer = std::thread::spawn(move || {
            loop {
                match destroy(id) {
                    0 => break,
                    7 => std::thread::yield_now(),
                    other => panic!("unexpected destroy status {other}"),
                }
            }
        });
        for worker in workers {
            for status in worker.join().expect("worker") {
                assert!(
                    [0, 2, 4, 7].contains(&status),
                    "unexpected step status {status}"
                );
            }
        }
        closer.join().expect("closer");
        assert_eq!(destroy(id), code(Status::InvalidId));
    }
}
