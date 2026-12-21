use super::*;

fn event(source: &str, id: &str, eew: bool, canceled: bool) -> Value {
    json!({"source":source,"eventId":id,"isEew":eew,"isCanceled":canceled,
           "maxIntensity":"震度5強","useShindo":true,
           "titleText":"緊急地震速報（予報）","reportNumText":"第4報（最終）",
           "lat":32.4,"lng":130.4,"magnitude":3.3,"depth":0.0,
           "hypocenter":"熊本県天草・芦北地方"})
}
fn dispatch(
    action: Value,
    active: Value,
    groups: Value,
    pool: Value,
    listen: bool,
    bg: bool,
    missing: bool,
) -> Value {
    json!({"op":"dispatch","action":action,"pool":pool,"hasObsListener":listen,
           "recordWindow":{"active":active,"matchedGroups":groups,"enabledKinds":["nied","palert"],
             "backgroundOwnsWindow":bg,"hasMatchedGroupWithoutStationHistory":missing}})
}
fn names(value: &Value) -> Vec<&str> {
    value
        .as_array()
        .unwrap()
        .iter()
        .map(|v| v["intent"].as_str().unwrap())
        .collect()
}
fn apply(state: &mut Session, step: Value) -> Value {
    state.apply(&step).unwrap()
}
fn record(id: &str, kind: &str) -> Value {
    json!({"op":"recordBlock","executionId":id,"resolvedBlock":{"id":"legacy","type":kind,"parameters":{"value":"do not rewrite"}}})
}
fn trigger(preset: &str, stack: &str, id: &str, source: &str, phase: &str) -> Value {
    json!({"op":"trigger","matched":true,"oncePerEvent":"true","presetId":preset,"stackId":stack,
           "phase":phase,"event":event(source,id,true,false)})
}

#[test]
fn same_builtin_dispatch_order_and_replay_never_emits() {
    let mut sess = Session::default();
    let e = event("jmaEew", "real-1", true, false);
    let canceled = event("jmaEew", "real-1", true, true);
    let info = event("jmaEqlist", "info-2", false, false);
    let replacement = event("jmaEqlist", "info-3", false, false);
    let pool = json!({"1":e,"2":canceled,"3":info,"4":replacement});
    let seeds = json!([{"recordKey":"k","firstArrivedAt":"t","latest":e}]);
    let born = apply(
        &mut sess,
        dispatch(
            json!(["accepted", 1, null, false, false, false, true]),
            json!([e]),
            seeds.clone(),
            pool.clone(),
            true,
            false,
            false,
        ),
    );
    assert_eq!(
        names(&born),
        [
            "listenForRecordingEnd",
            "updateStationHistoryRecording",
            "addStationFrameListener",
            "captureLatestStationFrames",
            "emitUnifiedEvent"
        ]
    );
    assert_eq!(born[4]["phase"], "added");
    let unchanged_seed = apply(
        &mut sess,
        dispatch(
            json!(["accepted", 2, 1, false, false, false, true]),
            json!([canceled]),
            seeds.clone(),
            pool.clone(),
            true,
            false,
            true,
        ),
    );
    assert_eq!(
        names(&unchanged_seed),
        ["captureLatestStationFrames", "emitUnifiedEvent"]
    );
    assert_eq!(unchanged_seed[1]["phase"], "canceled");
    let repeated = apply(
        &mut sess,
        dispatch(
            json!(["accepted", 2, 2, false, false, false, true]),
            json!([canceled]),
            seeds.clone(),
            pool.clone(),
            true,
            true,
            true,
        ),
    );
    assert_eq!(names(&repeated), ["emitUnifiedEvent"]);
    assert_eq!(repeated[0]["phase"], "updated");
    let replaced = apply(
        &mut sess,
        dispatch(
            json!(["accepted", 4, 3, true, false, false, true]),
            json!([canceled, replacement]),
            seeds.clone(),
            pool.clone(),
            true,
            true,
            true,
        ),
    );
    assert_eq!(names(&replaced), ["emitUnifiedEvent", "emitUnifiedEvent"]);
    assert_eq!(replaced[0]["token"], 3);
    assert_eq!(replaced[0]["phase"], "removed");
    assert_eq!(replaced[1]["token"], 4);
    assert_eq!(replaced[1]["phase"], "added");
    let removed = apply(
        &mut sess,
        dispatch(
            json!(["removed", 2, "jmaEew|real-1", [0]]),
            json!([replacement]),
            json!([]),
            pool.clone(),
            true,
            false,
            false,
        ),
    );
    assert_eq!(
        names(&removed),
        [
            "emitUnifiedEvent",
            "updateStationHistoryRecording",
            "removeStationFrameListener"
        ]
    );
    assert_eq!(removed[1]["enabledKinds"], Value::Null);
    assert_eq!(
        apply(
            &mut sess,
            json!({"op":"dispatch","action":["replay",1,false,null]})
        ),
        json!([])
    );
    assert_eq!(
        apply(
            &mut sess,
            json!({"op":"dispatch","action":["replayCleared",[1]]})
        ),
        json!([])
    );
}

#[test]
fn suppression_does_not_suppress_station_window_and_seed_key_changes() {
    let mut sess = Session::default();
    let e = event("sa", "a", true, false);
    let pool = json!({"1":e});
    let accepted = json!(["accepted", 1, null, false, true, false, true]);
    let suppressed = apply(
        &mut sess,
        dispatch(
            accepted.clone(),
            json!([e]),
            json!([]),
            pool.clone(),
            true,
            true,
            false,
        ),
    );
    assert_eq!(
        names(&suppressed),
        [
            "listenForRecordingEnd",
            "updateStationHistoryRecording",
            "addStationFrameListener"
        ]
    );
    let seeded = apply(
        &mut sess,
        dispatch(
            accepted.clone(),
            json!([e]),
            json!([{"recordKey":"one"}]),
            pool.clone(),
            false,
            true,
            true,
        ),
    );
    assert_eq!(names(&seeded), ["updateStationHistoryRecording"]);
    let unchanged = apply(
        &mut sess,
        dispatch(
            accepted.clone(),
            json!([e]),
            json!([{"recordKey":"one","changed":true}]),
            pool.clone(),
            true,
            true,
            true,
        ),
    );
    assert_eq!(unchanged, json!([]));
    let transient = json!({"isEew":true,"replaySessionId":""});
    let only_replay = apply(
        &mut sess,
        dispatch(
            accepted,
            json!([transient]),
            json!([]),
            pool,
            true,
            true,
            false,
        ),
    );
    assert_eq!(
        names(&only_replay),
        [
            "updateStationHistoryRecording",
            "removeStationFrameListener"
        ]
    );
}

#[test]
fn matched_trigger_keeps_legacy_once_sequence_and_failed_owner_semantics() {
    let mut sess = Session::default();
    let first = trigger("A", "S", "same", "globalQuakeEew", "added");
    let alias = trigger("A", "S", "same", "gqEew", "updated");
    let canceled = trigger("A", "S", "different", "gqEew", "canceled");
    let start = apply(&mut sess, first.clone());
    assert_eq!(start[0]["executionId"], "A:S:0");
    assert_eq!(apply(&mut sess, alias.clone()), json!([]));
    assert_eq!(apply(&mut sess, canceled), json!([]));
    let no_tsunami = apply(
        &mut sess,
        json!({"op":"trigger","tsunamiReceipt":true,"matched":true}),
    );
    assert_eq!(no_tsunami, json!([]));
    assert_eq!(
        names(&apply(&mut sess, record("A:S:0", "startRecord"))),
        ["executeRecordingBlock"]
    );
    assert_eq!(apply(&mut sess, record("B:S:1", "startRecord")), json!([]));
    assert_eq!(
        apply(
            &mut sess,
            json!({"op":"startFailed","executionId":"A:S:0","blockType":"startRecord"})
        ),
        json!([])
    );
    assert_eq!(
        apply(
            &mut sess,
            json!({"op":"programFailed","executionId":"A:S:0"})
        ),
        json!([])
    );
    assert_eq!(apply(&mut sess, alias)[0]["executionId"], "A:S:3");
    assert_eq!(apply(&mut sess, record("A:S:3", "startRecord")), json!([]));
    assert_eq!(apply(&mut sess, record("B:S:1", "stopRecord")), json!([]));
    assert_eq!(
        names(&apply(&mut sess, record("external", "stopRecord"))),
        ["executeRecordingBlock"]
    );
    assert_eq!(
        names(&apply(&mut sess, record("external", "stopRecord"))),
        ["executeRecordingBlock"]
    );
    assert_eq!(
        names(&apply(&mut sess, record("external", "startReplayBuffer"))),
        ["executeRecordingBlock"]
    );
    assert_eq!(apply(&mut sess, json!({"op":"stopListening"})), json!([]));
    let restarted = apply(&mut sess, first);
    assert_eq!(restarted[0]["executionId"], "A:S:4");
    assert_eq!(restarted[0]["generation"], 1);
}

#[test]
fn eviction_keeps_an_actual_recording_owner_and_drops_first_nonowner() {
    let mut sess = Session::default();
    for i in 0..513 {
        let out = apply(
            &mut sess,
            trigger("p", "s", &i.to_string(), "jmaEew", "added"),
        );
        if i == 0 {
            let owner = out[0]["executionId"].as_str().unwrap();
            apply(&mut sess, record(owner, "startRecord"));
        }
    }
    assert_eq!(sess.triggers.len(), 512);
    assert_eq!(
        apply(&mut sess, trigger("p", "s", "0", "jmaEew", "updated")),
        json!([])
    );
    assert_eq!(
        names(&apply(
            &mut sess,
            trigger("p", "s", "1", "jmaEew", "updated")
        )),
        ["startExecution"]
    );
}

#[test]
fn core_fields_keep_legacy_precedence_not_new_inference() {
    let fixture: Value = serde_json::from_slice(include_bytes!(
        "../../../test/fixtures/cut13-wave/kumamoto.json"
    ))
    .unwrap();
    let mut e = event("jmaEew", fixture["EventID"].as_str().unwrap(), true, false);
    e["reportNumText"] = json!("由9调到10");
    e["rawReportNumber"] = fixture["Serial"].clone();
    e["maxIntensity"] = json!("震度6＋級");
    e["magnitude"] = json!(-1.0);
    let projected = fields(&e, "added").unwrap();
    assert_eq!(projected["agency"], "jma");
    assert_eq!(projected["reportNumber"], 4.);
    assert_eq!(projected["estimatedIntensity"], 8.);
    assert_eq!(projected["magnitude"], Value::Null);
    assert_eq!(projected["depth"], 0.);
    e["isEew"] = json!(false);
    e["rawSource"] = json!("cencCmt");
    e["rawReviewType"] = json!("AUTOMATIC");
    e["reportNumText"] = json!("正式测定");
    e["rawReportNumber"] = Value::Null;
    e["source"] = json!("cencEqlist");
    assert_eq!(fields(&e, "updated").unwrap()["eventType"], "cmt");
    assert_eq!(fields(&e, "updated").unwrap()["reviewType"], "reviewed");
    assert_eq!(fields(&e, "updated").unwrap()["agency"], "cenc");
    assert_eq!(fields(&e, "updated").unwrap()["reportNumber"], Value::Null);
    assert!(compare_trace(&json!({"steps":[{"op":"stopListening"}]})).is_err());
}
