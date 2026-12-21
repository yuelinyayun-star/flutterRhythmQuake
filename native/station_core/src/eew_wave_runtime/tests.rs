use super::*;
use crate::unified_event_state::Engine;

fn captured() -> Value {
    let raw: Value = serde_json::from_slice(include_bytes!(
        "../../../../test/fixtures/cut13-wave/kumamoto.json"
    ))
    .unwrap();
    let time = |field: &str| {
        raw[field]
            .as_str()
            .unwrap()
            .replace('/', "-")
            .replace(' ', "T")
    };
    json!({
        "$token":1,"isEew":true,"eventId":raw["EventID"],"source":"jmaEew","origin":0,
        "isFinal":raw["isFinal"],"timeZone":9,"titleText":raw["Title"],
        "hasReportSequence":true,"reportNumText":format!("第{}報（最終）",raw["Serial"]),
        "originTime":time("OriginTime"),"reportTime":time("AnnouncedTime"),
        "depth":raw["Depth"],"magnitude":raw["Magunitude"],
        "lat":raw["Latitude"],"lng":raw["Longitude"],"hypocenter":raw["Hypocenter"]
    })
}

fn context(start: i64) -> Value {
    json!({"nowUs":start,"sourceNowUs":start,"eewNowUs":start,"localOffsetMinutes":480,
    "nowIso":"2026-10-13T10:28:11"})
}

fn watch(engine: &mut Engine, fps: f64) {
    engine.execute(
        &json!({"op":"watchWaves","enabled":true,"frameRate":fps,
        "receiver":{"lat":35.68,"lng":139.69}}),
        0,
    );
}

#[test]
fn captured_admission_has_same_ordered_actions_and_no_duplicate_effects() {
    let mut reference = Engine::default();
    let mut enabled = Engine::default();
    watch(&mut enabled, 4.);
    let e = captured();
    let ctx = context(instant(&e, "reportTime").unwrap());
    let admit = json!({"op":"admit","event":e,"context":ctx});
    let expected = reference.execute(&admit, 0);
    let result = enabled.execute(&admit, 0);
    assert!(expected.get("eewWaves").is_none());
    assert_eq!(expected["actions"], result["actions"]);
    assert!(!result["actions"].as_array().unwrap().is_empty());
    assert_eq!(result["eewWaves"]["status"], "pending");
    let cold = &result["eewWaves"]["rows"][0];
    assert_eq!(cold["pRadiusKm"], 0.);
    assert!(n(cold, "cameraRadiusKm") > 0.);
    let tick = json!({"op":"tick"});
    let warm = enabled.execute(&tick, 0);
    assert_eq!(warm["eewWaves"]["status"], "ready");
    assert!(n(&warm["eewWaves"]["rows"][0], "pRadiusKm") > 0.);
    assert_eq!(warm.as_object().unwrap().len(), 2);
    assert!(warm.get("actions").is_none() && warm.get("retained").is_none());
    assert_eq!(warm["eewWaves"]["generation"], 1);
    let duplicate = enabled.execute(&admit, 0);
    assert_eq!(
        reference.execute(&admit, 0)["actions"],
        duplicate["actions"]
    );
    assert_eq!(duplicate["active"], result["active"]);
    assert!(duplicate.get("eewWaves").is_none());
    assert!(!duplicate["actions"]
        .as_array()
        .unwrap()
        .iter()
        .any(|a| a[0] == "effects"));
    for index in 1..=40 {
        let now = index * 250_000;
        let real = enabled.execute(&tick, now);
        let legacy = reference.execute(&tick, now);
        if real.get("actions").is_some() {
            assert_eq!(legacy["actions"], real["actions"]);
        } else {
            assert_eq!(legacy["actions"], json!([]));
            assert_eq!(real.as_object().unwrap().len(), 2);
            assert!(real.get("views").is_none() && real.get("retained").is_none());
        }
        assert_eq!(real["eewWaves"]["rows"].as_array().unwrap().len(), 1);
    }
    assert_eq!(
        enabled.execute(&tick, 600 * SECOND)["eewWaves"]["rows"],
        json!([])
    );
    assert!(enabled.next_deadline().is_none());
}

#[test]
fn replay_origin_offset_seek_frame_cadence_and_release() {
    for (fps, interval) in [(1., SECOND), (2., SECOND / 2), (4., SECOND / 4)] {
        let mut engine = Engine::default();
        let mut event = captured();
        event["$replaySessionId"] = json!("sample");
        event["$replayOffsetUs"] = json!(60 * SECOND);
        let start = instant(&event, "originTime").unwrap() + 60 * SECOND;
        watch(&mut engine, fps);
        engine.execute(
            &json!({"op":"replay","context":context(start),"event":event}),
            0,
        );
        assert_eq!(engine.next_deadline(), Some(0));
        let tick = json!({"op":"tick"});
        let first = engine.execute(&tick, 0);
        assert_eq!(first["eewWaves"]["rows"][0]["pRadiusKm"], 0.);
        assert_eq!(engine.next_deadline(), Some(interval));
        let mut prev = 0.;
        for k in 1..=40 {
            let row = engine.execute(&tick, k * interval);
            let front = &row["eewWaves"]["rows"][0];
            let km = n(front, "pRadiusKm");
            assert!(km >= prev);
            prev = km;
            assert_eq!(engine.next_deadline(), Some((k + 1) * interval));
        }
        assert!(prev > 0.);
        let skip = engine.execute(&tick, 500 * SECOND);
        assert_eq!(engine.next_deadline(), Some(500 * SECOND + interval));
        assert!(n(&skip["eewWaves"]["rows"][0], "pRadiusKm") > SWITCH_KM);
        let seek = engine.execute(
            &json!({"op":"context","context":context(start)}),
            500 * SECOND,
        );
        assert_eq!(seek["eewWaves"]["rows"], first["eewWaves"]["rows"]);
        let cleared = engine.execute(
            &json!({"op":"clearReplay","session":"sample"}),
            500 * SECOND,
        );
        assert_eq!(cleared["eewWaves"]["rows"], json!([]));
        assert_eq!(engine.next_deadline(), None);
        let off = engine.execute(&json!({"op":"watchWaves","enabled":false}), 500 * SECOND);
        assert!(off.get("eewWaves").is_none());
    }
}

#[test]
fn unrelated_business_does_not_emit_frames_or_postpone_the_next_wave() {
    let mut engine = Engine::default();
    watch(&mut engine, 4.);
    let event = captured();
    let start = instant(&event, "reportTime").unwrap();
    engine.execute(
        &json!({"op":"replay","context":context(start),"event":event}),
        0,
    );
    let warm = engine.execute(&json!({"op":"tick"}), 0);
    for k in 1..250 {
        let other = engine.execute(&json!({"op":"jmaLpgmSpeech","busy":false}), k * 1000);
        assert!(other.get("eewWaves").is_none());
        assert_eq!(engine.next_deadline(), Some(250_000));
    }
    let frame = engine.execute(&json!({"op":"tick"}), 250_000);
    assert_eq!(frame.as_object().unwrap().len(), 2);
    let changed = engine.execute(
        &json!({"op":"watchWaves","enabled":true,"frameRate":2.0}),
        250_000,
    );
    assert_eq!(changed["eewWaves"]["generation"], 2);
    assert_eq!(changed["eewWaves"]["status"], "ready");
    let row = &changed["eewWaves"]["rows"][0];
    assert_eq!(row["pRadiusKm"], frame["eewWaves"]["rows"][0]["pRadiusKm"]);
    assert!(row["progress"].is_null());
    assert!(warm["eewWaves"]["rows"][0]["progress"].is_array());
    assert_eq!(engine.next_deadline(), Some(750_000));
}

#[test]
fn independent_p_s_switch_clipping_and_revised_depth() {
    let mut display = WaveDisplay::subscribe(&json!({"enabled":true}), 1, None).unwrap();
    let mut e = captured();
    let start = instant(&e, "originTime").unwrap();
    let project = |d: &mut WaveDisplay, ev: &Value, sec: i64| {
        d.project(std::slice::from_ref(ev), sec * SECOND, start + sec * SECOND)
    };
    project(&mut display, &e, 0);
    let t = Tables::get().unwrap();
    for sec in [0, 40, 180, 300, 350, 400, 500, 900, 1400, 3000, 35, 10] {
        let frame = project(&mut display, &e, sec);
        let row = &frame["rows"][0];
        for (phase, key) in [(Phase::P, "pRadiusKm"), (Phase::S, "sRadiusKm")] {
            let jma = t.jma.curve(phase, 10.).cursor().sample(sec as f64).1;
            let actual = if jma > SWITCH_KM {
                t.jb.curve(phase, 10.).cursor().sample(sec as f64).1
            } else {
                jma
            };
            let visible = if actual > 0. && actual <= 10000. {
                actual
            } else {
                0.
            };
            assert_eq!(n(row, key), visible);
            if key == "pRadiusKm" {
                assert_eq!(n(row, "cameraRadiusKm"), actual);
            }
        }
        assert_eq!(row["countdown"], json!([-1, -1]));
    }
    e["$token"] = json!(2);
    e["depth"] = json!(700);
    assert_eq!(project(&mut display, &e, 10)["rows"][0]["pRadiusKm"], 0.);
    assert_eq!(display.tracks.len(), 1);
    assert!(display.tracks.contains_key(&2));
    e["isCanceled"] = json!(true);
    assert_eq!(project(&mut display, &e, 11)["rows"][0]["token"], 2);
    let mut no_location = e.clone();
    no_location["lat"] = Value::Null;
    no_location["lng"] = Value::Null;
    assert_eq!(project(&mut display, &no_location, 11)["rows"], json!([]));
    e["isCanceled"] = json!(false);
    e["source"] = json!("sasmex");
    assert_eq!(project(&mut display, &e, 12)["rows"], json!([]));
    assert!(display.tracks.is_empty());
    assert_eq!(display.next_deadline(), None);
}

#[test]
fn sasmex_opt_in_does_not_require_depth_or_tables_and_preserves_replay_window() {
    let mut event = json!({
        "$token": 141, "source": "sasmex", "isEew": true,
        "isWarn": true, "isCanceled": false, "lat": 16.5, "lng": -98.5,
        "originTime": "2026-12-16T12:00:00Z",
        "$replaySessionId": "saved", "$replayOffsetUs": 20_000_000,
    });
    let origin = instant(&event, "originTime").unwrap();
    let mut off = WaveDisplay::subscribe(&json!({"enabled":true}), 1, None).unwrap();
    assert_eq!(off.project(&[event.clone()], 0, origin)["rows"], json!([]));
    let mut on = WaveDisplay::subscribe(&json!({"enabled":true,"includeSasmex":true}), 1, None).unwrap();
    let at = origin + 20_000_000;
    let onset = on.project(&[event.clone()], 0, at);
    assert_eq!(onset["status"], "cold");
    assert_eq!(onset["rows"][0]["pRadiusKm"], 56.0);
    assert_eq!(onset["rows"][0]["sRadiusKm"], 0.5);
    assert_eq!(onset["rows"][0]["cameraRadiusKm"], 56.0);
    let capped = on.project(&[event.clone()], 243 * SECOND, at + 243 * SECOND);
    assert_eq!(capped["rows"][0]["pRadiusKm"], 2000.0);
    let expired = on.project(&[event.clone()], 300 * SECOND, at + 300 * SECOND);
    assert_eq!(expired["rows"][0]["started"], false);
    event["isCanceled"] = json!(true);
    assert_eq!(on.project(&[event], 301 * SECOND, at)["rows"][0]["started"], false);
}


#[test]
fn sasmex_mask_keeps_one_hz_even_with_four_hz_rings() {
    let mut event = json!({
        "$token": 3, "source":"sasmex","isEew":true,"isWarn":false,
        "originTime":"2026-12-16T12:00:00Z","lat":16.2,"lng":-98.0,
        "sourcePayload":{"severity":"Detection"}
    });
    let t = instant(&event, "originTime").unwrap() + 179_750_000;
    let mut w = WaveDisplay::subscribe(&json!({
        "enabled":true,"includeSasmex":true,"includeSasmexState":true,"frameRate":4
    }), 1, None).unwrap();
    let first = w.project(&[event.clone()], 0, t);
    assert_eq!(first["sasmexMask"], json!([{"token":3,"severe":false,"index":12}]));
    let quarter = w.on_batch(&[event.clone()], 250_000, t+250_000).unwrap();
    assert_eq!(quarter["rows"][0]["started"], false);
    assert_eq!(quarter["sasmexMask"], first["sasmexMask"]);
    let full = w.on_batch(&[event.clone()], SECOND, t+SECOND).unwrap();
    assert_eq!(full["sasmexMask"], json!([]));
    event["$token"] = json!(4);
    event["sourcePayload"]["severity"] = json!("Severe");
    let switch = w.on_batch(&[event.clone()], SECOND+10, t+SECOND+10).unwrap();
    assert_eq!(switch["sasmexMask"], json!([{"token":4,"severe":true,"index":12}]));
    assert_eq!(switch["rows"][0]["started"], false);
    event["$token"] = json!(5);
    event["isCanceled"] = json!(true);
    assert_eq!(w.on_batch(&[event], SECOND+20, t+SECOND+20).unwrap()["sasmexMask"], json!([]));
    assert_eq!(w.on_batch(&[], SECOND+30, t+SECOND+30).unwrap()["sasmexMask"], json!([]));
    assert_eq!(w.next_deadline(), None);
}

