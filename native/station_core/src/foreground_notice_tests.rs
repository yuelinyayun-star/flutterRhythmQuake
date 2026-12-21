use super::*;
use crate::unified_event_policy::{instant, iso_utc};
fn controls() -> Value {
    json!({"op":"watchForegroundNotices","enabled":true,"isolated":true,
        "backend":{"initialized":true,"supported":true},
        "settings":{"eew":true,"eewWarn":true,"information":true}})
}
fn sample(report: i64) -> Value {
    // Real geometry/times; non-final report numbers vary to exercise the
    // old actor's 300 ms grouping and interrupt cases with a controlled clock.
    let raw: Value = serde_json::from_slice(include_bytes!(
        "../../../test/fixtures/cut13-wave/kumamoto.json"
    ))
    .unwrap();
    let time = |field: &str| {
        raw[field]
            .as_str()
            .unwrap()
            .replace('/', "-")
            .replace(' ', "T")
    };
    let event = json!({"$token":report,"eventId":raw["EventID"],"source":"jmaEew","origin":0,
        "isEew":true,"hasReportSequence":true,"timeZone":9,
        "reportNumText":format!("第{report}報"),"titleText":raw["Title"],
        "originTime":time("OriginTime"),"reportTime":time("AnnouncedTime"),
        "magnitude":raw["Magunitude"],"depth":raw["Depth"],"lat":raw["Latitude"],"lng":raw["Longitude"],
        "isWarn":false,"isFinal":false,"isCanceled":false});
    let now = instant(&event, "reportTime").unwrap();
    json!({"op":"admit","event":event,"context":{"nowUs":now,"eewNowUs":now,
        "sourceNowUs":now,"nowIso":iso_utc(now),"localOffsetMinutes":480}})
}
fn compare(
    reference: &mut Engine,
    candidate: &mut Engine,
    command: Value,
    clock: i64,
) -> Vec<Value> {
    let mut legacy = reference.execute(&command, clock);
    let mut current = candidate.execute(&command, clock);
    assert!(legacy.get("foregroundNotices").is_none());
    let rows = current
        .as_object_mut()
        .unwrap()
        .remove("foregroundNotices")
        .map(|a| a.as_array().unwrap().clone())
        .unwrap_or_default();
    // Retention is an unordered HashSet of tokens. Compare its membership,
    // but keep every other list (especially action order) byte-for-byte.
    for batch in [&mut legacy, &mut current] {
        if let Some(ids) = batch["retained"].as_array_mut() {
            ids.sort_by_key(Value::as_i64);
        }
    }
    assert_eq!(legacy, current);
    for row in &rows {
        let index = row["actionIndex"].as_u64().unwrap() as usize;
        let action = &legacy["actions"][index];
        assert_eq!(action[0], "effects");
        assert_eq!(action[1], row["viewToken"]);
        assert_eq!(action[2], row["isUpdate"]);
        assert_eq!(row["route"], "foreground");
        assert_eq!(row["kind"], "eew");
    }
    rows
}
#[test]
fn windows_text_is_opt_in_and_built_at_the_original_effect_boundary() {
    let original = sample(1);
    let mut baseline = Engine::default();
    let mut actor = Engine::default();
    let mut options = controls();
    actor.execute(&options, 0);
    let first = compare(&mut baseline, &mut actor, original.clone(), 0);
    assert_eq!(first.len(), 1);
    assert!(!first[0].as_object().unwrap().contains_key("windowsPayload"));

    let mut baseline = Engine::default();
    let mut actor = Engine::default();
    options["payloadContract"] = json!("windows-eew-fixed-local-intensity-v1");
    actor.execute(&options, 0);
    let mut event = original;
    event["event"]["hypocenter"] = json!("熊本県天草・芦北");
    event["event"]["depthText"] = json!("10km");
    event["event"]["magnitude"] = json!(1.25);
    let first = compare(&mut baseline, &mut actor, event, 0);
    assert_eq!(first.len(), 1);
    assert_eq!(
        first[0]["windowsPayload"],
        json!({"title":"地震预警",
        "body":"震源 熊本県天草・芦北，M1.3，10km。","subtitle":"","silent":false,"actions":[]})
    );
}

#[test]
fn ordinary_update_groups_share_effects_and_never_modify_the_legacy_batch() {
    let mut base = Engine::default();
    let mut actor = Engine::default();
    actor.execute(&controls(), 0);
    let first = compare(&mut base, &mut actor, sample(1), 0);
    assert_eq!(first.len(), 1);
    assert_eq!(first[0]["sequence"], 1);
    assert!(compare(&mut base, &mut actor, sample(1), 0).is_empty());
    assert!(compare(&mut base, &mut actor, sample(2), 1000).is_empty());
    assert!(compare(&mut base, &mut actor, sample(3), 6000).is_empty());
    let tick = json!({"op":"tick"});
    assert!(compare(&mut base, &mut actor, tick.clone(), 305999).is_empty());
    let later = compare(&mut base, &mut actor, tick.clone(), 306000);
    assert_eq!(later.len(), 1);
    assert_eq!(later[0]["sequence"], 2);
    assert_eq!(later[0]["isUpdate"], true);
    assert!(compare(&mut base, &mut actor, tick, 306001).is_empty());
}
#[test]
fn policy_checked_at_dispatch_and_replay_bypasses_the_system_backend() {
    let mut base = Engine::default();
    let mut actor = Engine::default();
    actor.execute(&controls(), 0);
    let mut muted = sample(1);
    muted["suppressEffects"] = json!(true);
    assert!(compare(&mut base, &mut actor, muted, 0).is_empty());
    assert!(compare(&mut base, &mut actor, sample(2), 5000).is_empty());
    let mut config = controls();
    config["settings"]["gameMode"] = json!(true);
    actor.execute(&config, 6000);
    assert!(compare(&mut base, &mut actor, json!({"op":"tick"}), 305000).is_empty());
    actor.execute(&controls(), 310000);
    let mut replay = sample(3);
    replay["op"] = json!("replay");
    replay["event"]["$replaySessionId"] = json!("history");
    replay["event"]["eventId"] = json!("history:demo");
    assert!(compare(&mut base, &mut actor, replay, 320000).is_empty());
}
#[test]
fn stop_and_backend_unavailable_never_leak_a_pending_post() {
    for field in [
        "uninitialized",
        "unsupported",
        "background",
        "disabled",
        "not_isolated",
    ] {
        let mut base = Engine::default();
        let mut actor = Engine::default();
        actor.execute(&controls(), 0);
        let mut config = controls();
        match field {
            "disabled" => config["enabled"] = json!(false),
            "not_isolated" => config["isolated"] = json!(false),
            "background" => config["inBackground"] = json!(true),
            "uninitialized" => config["backend"]["initialized"] = json!(false),
            _ => config["backend"]["supported"] = json!(false),
        }
        actor.execute(&config, 0);
        assert!(compare(&mut base, &mut actor, sample(1), 0).is_empty());
    }
}
