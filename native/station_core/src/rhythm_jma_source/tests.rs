use super::*;
use crate::unified_event_policy::{absolute, instant};

fn fixture() -> Vec<Value> {
    serde_json::from_str(include_str!(
        "../../../../test/fixtures/rhythm_jma_gateway_offline.json"
    ))
    .unwrap()
}

fn clock(monotonic_us: i64, received_utc_us: i64) -> FrameClock {
    FrameClock {
        monotonic_us,
        received_utc_us,
        local_offset_minutes: 480,
    }
}

fn compatibility(row: &Value) -> Value {
    let mut v = row["gateway"].clone();
    v["type"] = json!("data"); // only the envelope shim; never a deployed claim
    v
}

fn unused_catalog(place: &str, _: Option<f64>, _: Option<f64>) -> String {
    panic!("fixture must preserve its official upstream location: {place}")
}

fn action(batch: &Value, name: &str) -> bool {
    batch["actions"]
        .as_array()
        .unwrap()
        .iter()
        .any(|v| v[0] == name)
}

fn configure(origin_us: i64) -> Value {
    json!({
        "nowUs":origin_us,
        "sourceNowUs":origin_us,
        "eewNowUs":origin_us,
        "localOffsetMinutes":480,
    })
}

fn send(runtime: &mut RhythmJmaRuntime, route: Route, row: &Value, elapsed_us: i64) -> Value {
    let parsed = parse_envelope(row.clone(), route, clock(0, 0), unused_catalog).unwrap();
    let now_us = instant(&parsed, "originTime").unwrap() + elapsed_us;
    let body = serde_json::to_vec(row).unwrap();
    let ctx = configure(now_us);
    let (status, batch) = runtime
        .frame(route, 1, &body, clock(elapsed_us, now_us), &ctx, false)
        .unwrap();
    assert_eq!(status, Transport::Status(route, SocketStatus::Connected));
    batch
}

#[test]
fn actual_gateway_wire_and_dart_compatible_projection_are_distinct() {
    let fixtures = fixture();
    assert_eq!(fixtures.len(), 3);
    let dart: Vec<Value> = serde_json::from_str(include_str!(
        "../../../../test/fixtures/rhythm_jma_dart_projection.json"
    ))
    .unwrap();
    for (row, expected) in fixtures.iter().zip(dart) {
        let (route, other) = if row["channel"] == "jma-eew" {
            (Route::Eew, Route::Information)
        } else {
            (Route::Information, Route::Eew)
        };
        let clock = clock(0, 0);
        assert!(parse_envelope(row["gateway"].clone(), route, clock, unused_catalog).is_none());
        assert!(parse_envelope(row["gateway"].clone(), other, clock, unused_catalog).is_none());
        let replay = compatibility(row);
        assert!(parse_envelope(replay.clone(), other, clock, unused_catalog).is_none());
        let mut event = parse_envelope(replay.clone(), route, clock, unused_catalog).unwrap();
        let fields = event.as_object_mut().unwrap();
        let original = fields.remove("sourcePayload").unwrap();
        assert_eq!(original["sourcePayloadKind"], "rhythm-jma-data-envelope");
        assert_eq!(original["data"], replay["data"]);
        fields.remove("arrivedAt");
        assert_eq!(event, expected);
    }
}

#[test]
fn both_routes_deliver_to_one_native_owner_and_dedup_in_admission() {
    let source = fixture();
    let mut run = RhythmJmaRuntime::new(Engine::default(), unused_catalog);
    assert!(Route::Eew.url().ends_with("/jma-eew"));
    assert!(Route::Information.url().ends_with("/jma-information"));
    for route in [Route::Eew, Route::Information] {
        assert_eq!(
            run.start(route, 0),
            [
                Transport::Status(route, SocketStatus::Connecting),
                Transport::Open(route, 1)
            ]
        );
        assert_eq!(
            run.ready(route, 1, 0),
            [Transport::Status(route, SocketStatus::Connected)]
        );
    }
    let first = compatibility(&source[0]);
    let next = compatibility(&source[1]);
    let info = compatibility(&source[2]);
    let batch = send(&mut run, Route::Eew, &first, 0);
    assert!(action(&batch, "accepted") && action(&batch, "effects"));
    let duplicate = send(&mut run, Route::Eew, &first, 1);
    assert!(!action(&duplicate, "accepted") && !action(&duplicate, "effects"));
    let revision = send(&mut run, Route::Eew, &next, 2);
    assert!(action(&revision, "accepted"));
    let obsolete = send(&mut run, Route::Eew, &first, 3);
    assert!(!action(&obsolete, "accepted") && !action(&obsolete, "effects"));
    let other = send(&mut run, Route::Information, &info, 4);
    assert!(action(&other, "accepted") && action(&other, "effects"));
    let duplicate = send(&mut run, Route::Information, &info, 5);
    assert!(!action(&duplicate, "accepted") && !action(&duplicate, "effects"));
    assert!(run
        .owner
        .active
        .iter()
        .any(|event| event["source"] == "jmaEqlist"));
}

#[test]
fn stock_timing_and_generation_discard_old_callbacks_without_waiting_on_pong() {
    use Route::{Eew, Information};
    use SocketStatus::*;
    let mut run = RhythmJmaRuntime::new(Engine::default(), unused_catalog);
    run.start(Eew, 0);
    run.start(Information, 0);
    assert!(run.start(Eew, 1).is_empty());
    assert_eq!(
        run.ready(Information, 1, 1_000_000),
        [Transport::Status(Information, Connected)]
    );
    assert_eq!(run.next_deadline(), Some(20_000_000));
    assert!(run.tick(19_999_999).is_empty());
    assert_eq!(
        run.tick(20_000_000),
        [Transport::Close(Eew, 1), Transport::Status(Eew, Error)]
    );
    assert!(run.ready(Eew, 1, 20_000_050).is_empty());
    assert_eq!(
        run.tick(21_000_000),
        [Transport::Send(Information, 1, r#"{"type":"ping"}"#)]
    );
    assert_eq!(
        run.tick(25_000_000),
        [Transport::Status(Eew, Connecting), Transport::Open(Eew, 2)]
    );
    assert!(run.failure(Eew, 1, 25_000_001).is_empty());
    assert_eq!(
        run.ready(Eew, 2, 25_000_002),
        [Transport::Status(Eew, Connected)]
    );
    let raw = serde_json::to_vec(&compatibility(&fixture()[0])).unwrap();
    assert!(run
        .frame(Eew, 1, &raw, clock(25_000_003, 1), &configure(1), false)
        .is_none());
    assert!(run
        .frame(Eew, 2, b"\xff", clock(25_000_004, 1), &configure(1), false)
        .is_none());
    assert_eq!(
        run.tick(41_000_000),
        [Transport::Send(Information, 1, r#"{"type":"ping"}"#)]
    );
    assert_eq!(
        run.failure(Information, 1, 41_000_001),
        [
            Transport::Close(Information, 1),
            Transport::Status(Information, Error)
        ]
    );
    assert_eq!(
        run.stop(Information),
        [Transport::Status(Information, Disconnected)]
    );
    assert_eq!(
        run.tick(46_000_001),
        [Transport::Send(Eew, 2, r#"{"type":"ping"}"#)]
    );
    assert!(run.failure(Information, 1, 46_000_002).is_empty());
    assert_eq!(
        run.stop(Eew),
        [
            Transport::Close(Eew, 2),
            Transport::Status(Eew, Disconnected)
        ]
    );
    assert_eq!(run.next_deadline(), None);
}

#[test]
fn test_and_snapshot_flags_and_null_depth_keep_the_dart_projection() {
    let mut raw = compatibility(&fixture()[0]);
    raw["isTraining"] = json!(true);
    raw["isTest"] = json!(true);
    raw["isCanceled"] = json!(true);
    raw["isSnapshot"] = json!(true);
    raw["data"]["hypocenter"]["depth"] = Value::Null;
    let parsed = parse_envelope(raw, Route::Eew, clock(0, 5), unused_catalog).unwrap();
    assert_eq!(parsed["depth"], -1.0);
    assert_eq!(parsed["isCanceled"], true);
    assert_eq!(parsed["isSnapshot"], true);
    assert_eq!(parsed["sourcePayload"]["isTraining"], true);
    assert_eq!(parsed["sourcePayload"]["isTest"], true);
    assert_eq!(parsed["arrivedAt"], "1970-01-01T00:00:00.000005Z");
}

#[test]
fn utc_projection_exposes_existing_source_clock_gap_without_hiding_it() {
    let projection = parse_envelope(
        compatibility(&fixture()[0]),
        Route::Eew,
        clock(0, 0),
        unused_catalog,
    )
    .unwrap();
    let origin = projection["originTime"].as_str().unwrap();
    let absolute_utc = absolute(origin, 0).unwrap();
    let current_owner_interpretation = instant(&projection, "originTime").unwrap();
    assert_eq!(
        absolute_utc - current_owner_interpretation,
        9 * 3_600_000_000
    );
    let mut engine = Engine::default();
    let batch = engine.execute(
        &json!({
            "op":"admit","event":projection,"context":configure(absolute_utc),
        }),
        0,
    );
    assert!(!action(&batch, "accepted"));
}

#[test]
fn original_dart_service_routes_reconnects_and_cancels_in_the_same_order() {
    let oracle: Value = serde_json::from_str(include_str!(
        "../../../../test/fixtures/rhythm_jma_lifecycle_dart_oracle.json"
    ))
    .unwrap();
    let rows = fixture();
    let mut runtime = RhythmJmaRuntime::new(Engine::default(), unused_catalog);
    let mut generations: [Vec<u64>; 2] = [Vec::new(), Vec::new()];
    let mut effects = Vec::new();
    let append = |effects: &mut Vec<Value>, all: &mut [Vec<u64>; 2], when: i64, op: Transport| {
        let item = match op {
            Transport::Status(route, phase) => json!([
                when,
                route.index(),
                "status",
                format!("{phase:?}").to_lowercase()
            ]),
            Transport::Open(route, id) => {
                let serial = all[route.index()].len();
                all[route.index()].push(id);
                json!([when, route.index(), "open", serial])
            }
            Transport::Close(route, id) => {
                let serial = all[route.index()]
                    .iter()
                    .position(|generation| *generation == id)
                    .unwrap();
                json!([when, route.index(), "close", serial])
            }
            Transport::Send(route, _, body) => json!([when, route.index(), "send", body]),
        };
        effects.push(item);
    };

    for step in oracle["steps"].as_array().unwrap() {
        let index = step["route"].as_u64().unwrap() as usize;
        let route = [Route::Eew, Route::Information][index];
        let ms = step["at"].as_i64().unwrap();
        let at = ms * 1000;
        let id = step["socket"]
            .as_u64()
            .map(|socket| generations[index][socket as usize]);
        let events = match step["action"].as_str().unwrap() {
            "advance" => {
                while let Some(due) = runtime.next_deadline().filter(|due| *due <= at) {
                    for effect in runtime.tick(due) {
                        append(&mut effects, &mut generations, due / 1000, effect);
                    }
                }
                vec![]
            }
            "start" => runtime.start(route, at),
            "stop" => runtime.stop(route),
            "ready" => runtime.ready(route, id.unwrap(), at),
            "error" | "closed" => runtime.failure(route, id.unwrap(), at),
            "frame" => {
                let mut row = rows[step["row"].as_u64().unwrap() as usize]["gateway"].clone();
                if step["compat"] == true {
                    row["type"] = json!("data");
                }
                if step["canceled"] == true {
                    row["isCanceled"] = json!(true);
                }
                let accepted = parse_envelope(row.clone(), route, clock(at, 0), unused_catalog);
                let now = accepted
                    .as_ref()
                    .and_then(|event| instant(event, "originTime"))
                    .unwrap_or(0)
                    + at;
                let bytes = serde_json::to_vec(&row).unwrap();
                if let Some((effect, _admission)) = runtime.frame(
                    route,
                    id.unwrap(),
                    &bytes,
                    clock(at, now),
                    &configure(now),
                    false,
                ) {
                    append(&mut effects, &mut generations, ms, effect);
                    let parsed = accepted.unwrap();
                    effects.push(json!([
                        ms,
                        index,
                        "event",
                        [
                            parsed["eventId"],
                            parsed["reportNumText"],
                            parsed["isCanceled"],
                            parsed["source"]
                        ]
                    ]));
                }
                vec![]
            }
            other => panic!("unexpected action {other}"),
        };
        for effect in events {
            append(&mut effects, &mut generations, ms, effect);
        }
    }
    assert_eq!(json!(effects), oracle["effects"]);
}
