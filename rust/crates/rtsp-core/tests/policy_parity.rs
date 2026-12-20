use std::collections::BTreeMap;

use rtsp_core::{
    ApplyOutcome, ApplyRequest, ConnectionCoordinator, CoordinatorConfig, CoordinatorEvent,
    DecodeBudget, DefaultStreamMode, FailureKind, HealthSignals, Jitter, LatencyGuard, Millis,
    PagePreference, PlaybackHealth, PolicyError, RenderSize, ResourceMode, StreamKind, TicketId,
    bytes_for, delay_for, hwdec_override, page_size, properties, software_video,
    upgrades_focused_stream, use_main_stream,
};
use serde_json::Value;

fn load(raw: &str, policy: &str) -> Vec<Value> {
    let root: Value = serde_json::from_str(raw).expect("fixture json");
    assert_eq!(root["version"], 1);
    assert_eq!(root["policy"], policy);
    let cases = root["cases"].as_array().expect("cases").clone();
    assert!(!cases.is_empty());
    cases
}

fn text(value: &Value, key: &str) -> String {
    value[key]
        .as_str()
        .unwrap_or_else(|| panic!("{key}"))
        .to_owned()
}

fn int(value: &Value, key: &str) -> i64 {
    value[key].as_i64().unwrap_or_else(|| panic!("{key}"))
}

fn flag(value: &Value, key: &str) -> bool {
    value[key].as_bool().unwrap_or_else(|| panic!("{key}"))
}

fn millis(raw: i64) -> Millis {
    Millis::new(u64::try_from(raw).expect("non negative"))
}

fn stream_kind(main: bool) -> StreamKind {
    if main {
        StreamKind::Main
    } else {
        StreamKind::Sub
    }
}

#[test]
fn paging_matches_dart_vectors() {
    let cases = load(
        include_str!("../../../../test/fixtures/engine/monitor_paging_policy.json"),
        "monitor_paging_policy",
    );
    assert_eq!(cases.len(), 100);
    for case in &cases {
        let count = u32::try_from(int(case, "camera_count")).expect("count");
        let preference = PagePreference::from_raw(i32::try_from(int(case, "preference")).unwrap());
        let actual = page_size(count, preference, flag(case, "television"));
        assert_eq!(
            i64::from(actual),
            int(case, "expected_page_size"),
            "{}",
            text(case, "id")
        );
    }
}

#[test]
fn reconnect_matches_dart_vectors() {
    let cases = load(
        include_str!("../../../../test/fixtures/engine/reconnect_policy.json"),
        "reconnect_policy",
    );
    for case in &cases {
        let failures = u32::try_from(int(case, "consecutive_failures")).expect("failures");
        let jitter = Jitter::from_permille(i32::try_from(int(case, "jitter_permille")).unwrap());
        assert_eq!(
            delay_for(failures, jitter),
            millis(int(case, "expected_delay_ms")),
            "{}",
            text(case, "id")
        );
    }
}

#[test]
fn buffer_matches_dart_vectors() {
    let cases = load(
        include_str!("../../../../test/fixtures/engine/rtsp_buffer_policy.json"),
        "rtsp_buffer_policy",
    );
    for case in &cases {
        let target = Millis::new(u64::try_from(int(case, "target_ms")).unwrap_or(0));
        let actual = bytes_for(target, stream_kind(flag(case, "main_stream")));
        assert_eq!(
            i64::try_from(actual.get()).unwrap(),
            int(case, "expected_bytes"),
            "{}",
            text(case, "id")
        );
    }
}

#[test]
fn latency_guard_matches_dart_vectors() {
    let cases = load(
        include_str!("../../../../test/fixtures/engine/rtsp_latency_guard.json"),
        "rtsp_latency_guard",
    );
    for case in &cases {
        let mut guard = LatencyGuard::new(
            case["max_buffered_seconds"].as_f64().unwrap(),
            u32::try_from(int(case, "strikes_to_resync")).unwrap(),
        )
        .unwrap();
        for (index, step) in case["steps"].as_array().unwrap().iter().enumerate() {
            assert_eq!(
                guard.should_resync(step["buffered_seconds"].as_f64()),
                flag(step, "expected_resync"),
                "{} step {index}",
                text(case, "id")
            );
        }
    }
}

#[test]
fn live_tuning_matches_dart_vectors() {
    let cases = load(
        include_str!("../../../../test/fixtures/engine/rtsp_live_tuning.json"),
        "rtsp_live_tuning",
    );
    for case in &cases {
        let whitelist: Vec<String> = case["protocol_whitelist"]
            .as_array()
            .unwrap()
            .iter()
            .map(|entry| entry.as_str().unwrap().to_owned())
            .collect();
        let borrowed: Vec<&str> = whitelist.iter().map(String::as_str).collect();
        let actual: BTreeMap<String, String> = properties(&borrowed)
            .unwrap()
            .into_iter()
            .map(|(key, value)| (key.to_owned(), value))
            .collect();
        let expected: BTreeMap<String, String> = case["expected_properties"]
            .as_object()
            .unwrap()
            .iter()
            .map(|(key, value)| (key.clone(), value.as_str().unwrap().to_owned()))
            .collect();
        assert_eq!(actual, expected, "{}", text(case, "id"));
        let environment = case["environment"].as_object().unwrap();
        let lookup = |name: &str| environment.get(name).and_then(Value::as_str);
        assert_eq!(
            hwdec_override(lookup("RTSP_HUB_HWDEC")),
            case["expected_hwdec_override"].as_str(),
            "{}",
            text(case, "id")
        );
        assert_eq!(
            software_video(lookup("RTSP_HUB_SOFTWARE_VIDEO")),
            flag(case, "expected_software_video"),
            "{}",
            text(case, "id")
        );
    }
}

#[test]
fn render_size_matches_dart_vectors() {
    let cases = load(
        include_str!("../../../../test/fixtures/engine/rtsp_render_size.json"),
        "rtsp_render_size",
    );
    for case in &cases {
        let id = text(case, "id");
        match text(case, "op").as_str() {
            "fit" => {
                let video_width = int(case, "video_width");
                let video_height = int(case, "video_height");
                let box_width = case["box_width"].as_f64().unwrap();
                let box_height = case["box_height"].as_f64().unwrap();
                let expected = case["expected"].as_object().map(|size| {
                    RenderSize::new(
                        u32::try_from(size["width"].as_i64().unwrap()).unwrap(),
                        u32::try_from(size["height"].as_i64().unwrap()).unwrap(),
                    )
                });
                let (Ok(width), Ok(height)) =
                    (u32::try_from(video_width), u32::try_from(video_height))
                else {
                    assert_eq!(expected, None, "{id}");
                    continue;
                };
                let actual = RenderSize::fit(width, height, box_width, box_height);
                if width == 0 || height == 0 {
                    assert_eq!(actual, Err(PolicyError::ZeroDimension), "{id}");
                    assert_eq!(expected, None, "{id}");
                } else if box_width <= 0.0 || box_height <= 0.0 {
                    assert_eq!(actual, Err(PolicyError::InvalidBox), "{id}");
                    assert_eq!(expected, None, "{id}");
                } else {
                    assert_eq!(actual, Ok(expected), "{id}");
                }
            }
            "close_to" => {
                let size = |value: &Value| {
                    RenderSize::new(
                        u32::try_from(value["width"].as_i64().unwrap()).unwrap(),
                        u32::try_from(value["height"].as_i64().unwrap()).unwrap(),
                    )
                };
                let base = size(case);
                let other = case["other"].is_object().then(|| size(&case["other"]));
                assert_eq!(base.close_to(other), flag(case, "expected"), "{id}");
            }
            other => panic!("unknown op {other}"),
        }
    }
}

#[test]
fn stream_selection_matches_dart_vectors() {
    let cases = load(
        include_str!("../../../../test/fixtures/engine/stream_selection_policy.json"),
        "stream_selection_policy",
    );
    for case in &cases {
        let id = text(case, "id");
        let resource_mode = ResourceMode::from_config(&text(case, "resource_mode"));
        match text(case, "op").as_str() {
            "use_main_stream" => {
                let manual = case["manual_choice"].as_bool().map(stream_kind);
                let actual = use_main_stream(
                    resource_mode,
                    DefaultStreamMode::from_config(&text(case, "default_stream_mode")),
                    manual,
                    flag(case, "focused"),
                    flag(case, "has_sub_stream"),
                    flag(case, "upgrade_focused_stream"),
                );
                assert_eq!(
                    actual == StreamKind::Main,
                    flag(case, "expected_main_stream"),
                    "{id}"
                );
            }
            "upgrades_focused_stream" => {
                assert_eq!(
                    upgrades_focused_stream(resource_mode, flag(case, "desktop")),
                    flag(case, "expected_upgrade"),
                    "{id}"
                );
            }
            other => panic!("unknown op {other}"),
        }
    }
}

fn failure_kind_for(id: &str) -> FailureKind {
    match id {
        "timeout_transitorio" => FailureKind::Timeout,
        "conexao_recusada_transitoria" => FailureKind::ConnectionRefused,
        "rede_inacessivel_transitoria" => FailureKind::Unreachable,
        "erro_desconhecido_transitorio" => FailureKind::Unknown,
        "credencial_401"
        | "credencial_403"
        | "credencial_unauthorized"
        | "credencial_acesso_negado"
        | "credencial_com_termo_codec_continua_credencial" => FailureKind::Authentication,
        "uri_formato_invalido" | "uri_caractere_invalido" => FailureKind::InvalidAddress,
        "nao_encontrado_404" | "nao_encontrado_texto" => FailureKind::NotFound,
        "codec_explicito" => FailureKind::UnsupportedCodec,
        "codec_generico_sem_frase_explicita" | "dados_invalidos_de_codec" => {
            FailureKind::CodecFailure
        }
        "formato_decodificacao_nao_e_retentavel" => FailureKind::MalformedStream,
        other => panic!("unmapped failure fixture {other}"),
    }
}

#[test]
fn failure_classification_matches_dart_vectors() {
    let cases = load(
        include_str!("../../../../test/fixtures/engine/rtsp_failure_message.json"),
        "rtsp_failure_message",
    );
    assert_eq!(cases.len(), 17);
    for case in &cases {
        let id = text(case, "id");
        let kind = failure_kind_for(&id);
        assert_eq!(
            kind.is_retry_eligible(),
            flag(case, "expected_retry_eligible"),
            "{id}"
        );
        assert_eq!(
            kind.is_authentication(),
            flag(case, "expected_authentication"),
            "{id}"
        );
        assert_eq!(kind.is_decode(), flag(case, "expected_decode"), "{id}");
    }
}

#[test]
fn playback_health_matches_dart_vectors() {
    let cases = load(
        include_str!("../../../../test/fixtures/engine/rtsp_playback_health.json"),
        "rtsp_playback_health",
    );
    assert_eq!(cases.len(), 15);
    for case in &cases {
        let id = text(case, "id");
        let mut health = match case["stall_timeout_ms"].as_i64() {
            Some(timeout) => PlaybackHealth::new(millis(timeout)).unwrap(),
            None => PlaybackHealth::standard(),
        };
        for (index, step) in case["steps"].as_array().unwrap().iter().enumerate() {
            let now = millis(int(step, "now_ms"));
            let label = format!("{id} step {index}");
            match text(step, "op").as_str() {
                "begin" => health.begin(now),
                "position" => health.position_changed(int(step, "position_ms"), now),
                "probe" => assert_eq!(health.needs_probe(now), flag(step, "expected"), "{label}"),
                "stalled" => {
                    let signals = HealthSignals {
                        playing: flag(step, "playing"),
                        buffering: flag(step, "buffering"),
                        video_pts: step["video_pts"].as_f64(),
                        input_bytes_per_second: step["input_bytes_per_second"].as_f64(),
                        end_of_stream: flag(step, "end_of_stream"),
                    };
                    assert_eq!(
                        health.is_stalled(now, signals),
                        flag(step, "expected"),
                        "{label}"
                    );
                }
                other => panic!("unknown op {other}"),
            }
        }
    }
}

fn drive_budget(
    budget: &mut DecodeBudget,
    mode: &str,
    now: Millis,
    mut request: Option<ApplyRequest>,
    calls: &mut Vec<String>,
) {
    while let Some(apply) = request.take() {
        calls.push(apply.value.as_property_value().to_owned());
        let outcome = match mode {
            "ok" => ApplyOutcome::Applied,
            "throw" => ApplyOutcome::Failed,
            "hang" => return,
            other => panic!("unknown apply mode {other}"),
        };
        request = budget.complete(now, apply.token, outcome);
    }
}

#[test]
fn decode_budget_matches_dart_vectors() {
    let cases = load(
        include_str!("../../../../test/fixtures/engine/rtsp_decode_budget.json"),
        "rtsp_decode_budget",
    );
    assert_eq!(cases.len(), 5);
    for case in &cases {
        let id = text(case, "id");
        let mode = text(case, "apply");
        let mut budget = DecodeBudget::new();
        let mut calls: Vec<String> = Vec::new();
        let mut now = Millis::ZERO;
        for (index, step) in case["steps"].as_array().unwrap().iter().enumerate() {
            match text(step, "op").as_str() {
                "set_background" => {
                    let request = budget.set_background(now, flag(step, "value"));
                    drive_budget(&mut budget, &mode, now, request, &mut calls);
                }
                "elapse" => {
                    now = now.saturating_add(millis(int(step, "ms")));
                    let request = budget.tick(now);
                    drive_budget(&mut budget, &mode, now, request, &mut calls);
                }
                "dispose" => budget.dispose(),
                other => panic!("unknown op {other}"),
            }
            let expected: Vec<String> = step["expected_calls"]
                .as_array()
                .unwrap()
                .iter()
                .map(|call| call.as_str().unwrap().to_owned())
                .collect();
            assert_eq!(calls, expected, "{id} step {index}");
        }
    }
}

fn names(ids: &[TicketId], registry: &BTreeMap<String, TicketId>) -> Vec<String> {
    ids.iter()
        .map(|id| {
            registry
                .iter()
                .find(|(_, candidate)| *candidate == id)
                .map(|(name, _)| name.clone())
                .expect("known ticket")
        })
        .collect()
}

#[test]
fn connection_coordinator_matches_dart_vectors() {
    let cases = load(
        include_str!("../../../../test/fixtures/engine/rtsp_connection_coordinator.json"),
        "rtsp_connection_coordinator",
    );
    assert_eq!(cases.len(), 6);
    for case in &cases {
        let id = text(case, "id");
        let config = CoordinatorConfig::new(
            u32::try_from(int(case, "max_concurrent")).unwrap(),
            millis(int(case, "spacing_ms")),
            millis(int(case, "preparation_timeout_ms")),
        )
        .unwrap();
        let mut coordinator = ConnectionCoordinator::new(config);
        let mut registry: BTreeMap<String, TicketId> = BTreeMap::new();
        let mut granted: Vec<TicketId> = Vec::new();
        let mut rejected: Vec<TicketId> = Vec::new();
        let mut now = Millis::ZERO;
        for (index, step) in case["steps"].as_array().unwrap().iter().enumerate() {
            let events = match text(step, "op").as_str() {
                "request" => {
                    let priority = step["priority"].as_i64().unwrap_or(0);
                    let admission = coordinator.request(now, i32::try_from(priority).unwrap());
                    registry.insert(text(step, "ticket"), admission.ticket.unwrap());
                    admission.events
                }
                "release" => coordinator.release(now, registry[&text(step, "ticket")]),
                "cancel" => coordinator.cancel(now, registry[&text(step, "ticket")]),
                "elapse" => {
                    now = now.saturating_add(millis(int(step, "ms")));
                    coordinator.advance(now)
                }
                "dispose" => coordinator.dispose(now),
                other => panic!("unknown op {other}"),
            };
            for event in events {
                match event {
                    CoordinatorEvent::Granted(ticket) => granted.push(ticket),
                    CoordinatorEvent::Rejected(ticket) => rejected.push(ticket),
                    CoordinatorEvent::LeaseExpired(_) => {}
                }
            }
            let expected = &step["expected"];
            let strings = |key: &str| -> Vec<String> {
                expected[key]
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|name| name.as_str().unwrap().to_owned())
                    .collect()
            };
            let label = format!("{id} step {index}");
            assert_eq!(names(&granted, &registry), strings("granted"), "{label}");
            assert_eq!(names(&rejected, &registry), strings("rejected"), "{label}");
            assert_eq!(
                i64::try_from(coordinator.active_connections()).unwrap(),
                int(expected, "active"),
                "{label}"
            );
            assert_eq!(
                i64::try_from(coordinator.queued_connections()).unwrap(),
                int(expected, "queued"),
                "{label}"
            );
        }
    }
}
