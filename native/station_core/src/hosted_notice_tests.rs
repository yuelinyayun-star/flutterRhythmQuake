use super::*;

fn take(engine: &mut Engine, clock: i64, request: Value) -> Value {
    engine.execute(&request, clock)
}
fn start(e: &mut Engine) {
    let batch = take(
        e,
        0,
        json!({"op":"watchHostedNotices","enabled":true,"isolated":true}),
    );
    assert!(batch.get("hostedNotices").is_none());
}
fn accepted(token: i64, updated: bool) -> Value {
    json!({"op":"hostedNoticeAccepted","isUpdate":updated,
           "event":{"$token":token,"eventId":"e","source":"jmaEew","isEew":true}})
}
fn ack(request: u64, ready: bool) -> Value {
    json!({"op":"hostedNoticeReady","request":request,"ready":ready,
        "backend":{"initialized":true,"supported":true},"settings":{"enabled":true,"eew":true}})
}

#[test]
fn native_clock_is_exact_and_acks_are_single_use() {
    let mut e = Engine::default();
    start(&mut e);
    let first = take(&mut e, 1, accepted(1, false));
    assert_eq!(
        first["hostedNotices"],
        json!([{"phase":"prepare","request":1,"viewToken":1,"atUs":1}])
    );
    assert_eq!(first["retained"], json!([1]));
    assert_eq!(
        take(&mut e, 100, ack(1, true))["hostedNotices"],
        json!([{"phase":"post","request":1,"viewToken":1,"kind":"eew","atUs":100}])
    );
    assert!(take(&mut e, 200, ack(1, true))
        .get("hostedNotices")
        .is_none());
    let old = take(&mut e, 434, accepted(2, true));
    assert_eq!(old["nextDeadline"], 300434);
    let latest = take(&mut e, 50046, accepted(3, true));
    assert_eq!(latest["nextDeadline"], 350046);
    assert_eq!(latest["retained"], json!([3]));
    assert!(e.pulse(350045).get("hostedNotices").is_none());
    let due = e.pulse(350046);
    assert_eq!(
        due["hostedNotices"],
        json!([{"phase":"prepare","request":2,"viewToken":3,"atUs":350046}])
    );
    assert!(take(&mut e, 350100, ack(2, false))
        .get("hostedNotices")
        .is_none());
    assert!(take(&mut e, 350101, ack(2, true))
        .get("hostedNotices")
        .is_none());
    assert_eq!(e.finish()["retained"], json!([]));
}

#[test]
fn visibility_stop_real_replay_and_settings_do_not_post() {
    let mut e = Engine::default();
    assert!(take(&mut e, 1, accepted(1, false))
        .get("hostedNotices")
        .is_none());
    start(&mut e);
    let mut replay = accepted(1, false);
    replay["event"]["$replaySessionId"] = json!("history");
    assert!(take(&mut e, 2, replay).get("hostedNotices").is_none());
    take(&mut e, 3, accepted(2, false));
    take(
        &mut e,
        4,
        json!({"op":"hostedNoticeVisibility","visible":true}),
    );
    assert!(take(&mut e, 5, ack(1, true)).get("hostedNotices").is_none());
    take(
        &mut e,
        6,
        json!({"op":"hostedNoticeVisibility","visible":false}),
    );
    take(&mut e, 7, accepted(3, true));
    take(
        &mut e,
        8,
        json!({"op":"watchHostedNotices","isolated":true,"enabled":false}),
    );
    assert!(e.pulse(300007).get("hostedNotices").is_none());
    start(&mut e);
    take(&mut e, 9, accepted(4, false));
    assert!(take(&mut e, 10, ack(1, true))
        .get("hostedNotices")
        .is_none());
    let mut gate = ack(2, true);
    gate["settings"] =
        json!({"enabled":true,"eew":true,"mode":"selectedAgencies","sources":["kmaEew"]});
    assert!(take(&mut e, 11, gate).get("hostedNotices").is_none());
}

#[test]
fn combined_raw_owner_does_not_accept_derived_ack_and_owns_stop() {
    let mut e = Engine::default();
    let mut open = json!({"op":"watchHostedNotificationSession","isolated":true,"enabled":true,
      "raw":{"background_enabled":true}});
    let initial = take(&mut e, 0, open.clone());
    assert_eq!(
        initial["notificationSettings"]["snapshot"]["hostedGeneration"],
        1
    );
    let first = take(&mut e, 1, accepted(1, false));
    assert_eq!(first["hostedNotices"][0]["phase"], "prepare");
    assert!(take(&mut e, 2, ack(1, true)).get("hostedNotices").is_none());
    take(&mut e, 3, accepted(2, false));
    let mut denied = ack(2, true);
    denied["rawSettings"] = json!({"background_enabled":false});
    assert!(take(&mut e, 4, denied).get("hostedNotices").is_none());
    let mut snapshot = accepted(3, false);
    snapshot["event"]["isSnapshot"] = json!(true);
    assert!(take(&mut e, 5, snapshot).get("hostedNotices").is_none());
    let mut canceled = accepted(4, true);
    canceled["event"]["isCanceled"] = json!(true);
    assert_eq!(
        take(&mut e, 6, canceled)["hostedNotices"][0]["phase"],
        "prepare"
    );
    let mut allowed = ack(3, true);
    allowed["rawSettings"] = json!({"background_enabled":true});
    allowed["settings"]["enabled"] = json!(false);
    let posted = take(&mut e, 7, allowed);
    assert_eq!(posted["hostedNotices"][0]["phase"], "post");
    assert_eq!(posted["hostedNotices"][0]["settingsGeneration"], 3);
    let pending = take(&mut e, 8, accepted(5, true));
    assert_eq!(pending["nextDeadline"], 300008);
    open["enabled"] = json!(false);
    take(&mut e, 9, open);
    assert!(e.pulse(300008).get("hostedNotices").is_none());
    assert!(e.notification_settings.is_none());
}

fn hosted_local_posted(event: Value, position: Value) -> bool {
    let mut e = Engine::default();
    let raw = json!({
        "background_enabled": true,
        "background_eew_enabled": true,
        "background_report_enabled": true,
        "background_eew_notification_mode": "localIntensity",
        "background_eew_min_intensity": 4.0,
    });
    take(
        &mut e,
        0,
        json!({"op":"watchHostedNotificationSession","isolated":true,"enabled":true,"raw":raw}),
    );
    let first = take(
        &mut e,
        0,
        json!({"op":"hostedNoticeAccepted","isUpdate":false,"event":event}),
    );
    let request = first["hostedNotices"][0]["request"].clone();
    assert!(request.is_u64(), "accepted event did not request prepare");
    let out = take(
        &mut e,
        1,
        json!({
            "op":"hostedNoticeReady",
            "request":request,
            "ready":true,
            "visible":false,
            "backend":{"initialized":true,"supported":true},
            "rawSettings":raw,
            "position":position,
        }),
    );
    out["hostedNotices"]
        .as_array()
        .is_some_and(|rows| rows.iter().any(|row| row["phase"] == "post"))
}

fn eew_event(source: &str, lat: Value, lng: Value, magnitude: Value, max: &str) -> Value {
    json!({
        "$token": 1,
        "eventId": "local-intensity",
        "source": source,
        "isEew": true,
        "lat": lat,
        "lng": lng,
        "magnitude": magnitude,
        "maxIntensity": max,
        "isAssumption": false,
    })
}

#[test]
fn hosted_local_intensity_matches_kma_ordinary_missing_and_no_position() {
    let tokyo = json!({"latitude":35.0,"longitude":139.0});
    // KMA uses its popup formula with the user's raw position.
    assert!(hosted_local_posted(
        eew_event("kmaEew", json!(35.0), json!(139.0), json!(6.0), "3"),
        tokyo.clone(),
    ));
    assert!(!hosted_local_posted(
        eew_event("kmaEew", json!(35.0), json!(141.0), json!(6.0), "3"),
        tokyo.clone(),
    ));
    // KMA never substitutes maxIntensity when position or event data is missing.
    assert!(!hosted_local_posted(
        eew_event("kmaEew", json!(35.0), json!(139.0), json!(6.0), "7"),
        json!(null),
    ));
    let mut assumed = eew_event("kmaEew", json!(35.0), json!(139.0), json!(6.0), "7");
    assumed["isAssumption"] = json!(true);
    assert!(!hosted_local_posted(assumed, tokyo.clone()));
    assert!(!hosted_local_posted(
        eew_event("kmaEew", Value::Null, json!(139.0), json!(6.0), "7"),
        tokyo.clone(),
    ));

    // Ordinary EEW uses distance when both raw coordinates are present.
    assert!(hosted_local_posted(
        eew_event("jmaEew", json!(35.0), json!(139.0), json!(6.0), "-"),
        tokyo.clone(),
    ));
    assert!(!hosted_local_posted(
        eew_event("jmaEew", json!(35.0), json!(141.0), json!(6.0), "7"),
        tokyo.clone(),
    ));
    // Missing event coordinate falls back to the reported maximum.
    assert!(hosted_local_posted(
        eew_event("jmaEew", Value::Null, json!(139.0), json!(6.0), "5"),
        tokyo.clone(),
    ));
    assert!(!hosted_local_posted(
        eew_event("jmaEew", Value::Null, json!(139.0), json!(6.0), "3"),
        tokyo.clone(),
    ));
    // No position also falls back to the reported maximum.
    assert!(hosted_local_posted(
        eew_event("jmaEew", json!(35.0), json!(139.0), json!(6.0), "5"),
        json!(null),
    ));
    assert!(!hosted_local_posted(
        eew_event("jmaEew", json!(35.0), json!(139.0), json!(6.0), "-"),
        json!(null),
    ));
    // A missing or non-finite magnitude with valid coordinates yields 0.0
    // instead of falling back to the reported maximum.
    assert!(!hosted_local_posted(
        eew_event(
            "jmaEew",
            json!(35.0),
            json!(139.0),
            json!({"$rqF64":"7ff8000000000000"}),
            "7"
        ),
        tokyo,
    ));
}
