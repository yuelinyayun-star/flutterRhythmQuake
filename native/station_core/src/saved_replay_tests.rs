use super::*;

fn linked_report(token: i64, id: &str, number: i64, at: i64) -> Value {
    let mut report = report_at(token, number, 0);
    report["eventId"] = json!(id);
    // JMA source timestamps carry +09:00 wall-clock components even
    // with a Z suffix; only arrivalMicros is an already normalized instant.
    let source_wall = at + 9 * 3600 * SECOND;
    report["arrivalMicros"] = json!(at);
    report["originTime"] = json!(iso_utc(source_wall - 2 * SECOND));
    report["reportTime"] = json!(iso_utc(source_wall - SECOND));
    report["hasReplayPayload"] = json!(true);
    report["isCanceled"] = json!(true); // all synthetic windows are last + 30 s.
    report
}

#[test]
fn linked_snapshot_is_strictly_anchored_and_expires_each_window() {
    let now = 1_796_000_000_000_000_i64;
    let at = |offset| now + offset * SECOND;
    let primary = linked_report(1, "clicked", 1, at(0));
    let older = linked_report(2, "older", 1, at(-14));
    let newer = linked_report(3, "older", 2, at(-4));
    let later = linked_report(4, "later", 1, at(20));
    let past_cursor = linked_report(5, "at-end", 1, at(30));
    let overlap_only_with_later = linked_report(6, "not-transitive", 1, at(37));
    let mut bad = linked_report(7, "missing-arrival", 1, at(9));
    bad["arrivalMicros"] = Value::Null;
    let command = json!({"op":"savedReplay","intent":"play","request":1,
        "loadedReports":[primary],
        "linkedGroups":[{"reports":[older,newer]}, {"reports":[later]},
            {"reports":[past_cursor]}, {"reports":[overlap_only_with_later]},
            {"reports":[bad]}],
        "context":{"nowUs":now,"sourceNowUs":now,"eewNowUs":now,"nowIso":iso_utc(now)}});
    let mut owner = Engine::default();
    let first = owner.execute(&command, 0);
    assert_eq!(first["consumed"], json!([1, 2, 3, 4, 5, 6, 7]));
    assert_eq!(first["savedReplay"]["basis"], "arrival");
    assert_eq!(first["savedReplay"]["anchorBasis"], "report");
    assert_eq!(first["savedReplay"]["plan"], json!([[1, at(-1)]]));
    assert_eq!(first["savedReplay"]["linkedEventCount"], 3);
    assert_eq!(first["savedReplay"]["skipped"], 1);
    assert_eq!(first["savedReplay"]["total"], 3);
    assert_eq!(first["views"][0]["base"], 1);
    assert_eq!(first["nextDeadline"], 0);
    assert_eq!(owner.pulse(0)["views"][0]["base"], 3);
    assert_eq!(owner.pulse(20 * SECOND)["views"][0]["base"], 4);
    let first_expiry = owner.pulse(26 * SECOND);
    assert_eq!(first_expiry["actions"][0][0], "replayCleared");
    assert_eq!(first_expiry["active"].as_array().unwrap().len(), 2);
    let second_expiry = owner.pulse(30 * SECOND);
    assert_eq!(second_expiry["actions"][0][0], "replayCleared");
    assert_eq!(second_expiry["active"].as_array().unwrap().len(), 1);
    let final_state = owner.pulse(50 * SECOND);
    assert_eq!(final_state["savedReplay"]["active"], false);
    assert_eq!(final_state["active"], json!([]));
    assert_eq!(owner.next_deadline(), None);
    assert!(owner.history.is_empty());
}

#[test]
fn indexed_station_replay_projects_one_clock_and_merges_file_tokens() {
    let now = 1_796_000_000_000_000_i64;
    let a = linked_report(1, "clicked", 1, now);
    let b = linked_report(2, "related", 1, now + 5 * SECOND);
    let frame = |token, offset, kind, identity| json!({"at":now+offset,"token":token,"kind":kind,"identity":identity});
    let mut owner = Engine::default();
    let output = owner.execute(
        &json!({"op":"savedReplay","intent":"play","request":41,
        "loadedReports":[a],"stationFrames":[frame(10,-SECOND,"nied","pre"),
            frame(11,40_000,"nied","mid"),frame(12,SECOND,"palert","last")],
        "linkedGroups":[{"reports":[b],"stationFrames":[frame(99,-SECOND,"nied","pre")]}],
        "context":{"nowUs":now,"sourceNowUs":now,"eewNowUs":now,"nowIso":iso_utc(now)}}),
        0,
    );
    assert_eq!(output["savedReplay"]["stationCount"], 3);
    assert_eq!(output["savedReplay"]["basis"], "arrival");
    assert_eq!(output["savedReplayStations"]["read"]["tokens"], json!([10]));
    let ack = |intent, read_id, request| json!({"op":"savedReplay","intent":intent,"request":request,"readId":read_id});
    let first = owner.execute(&ack("stationLoaded", 1, 41), 0);
    assert_eq!(first["savedReplayStations"]["view"], json!([10]));
    owner.execute(&ack("stationInferred", 1, 41), 0);
    let before = owner.pulse(39_999);
    assert!(before["savedReplayStations"].is_null());
    let due = owner.pulse(40_000);
    assert_eq!(due["savedReplayStations"]["read"]["tokens"], json!([11]));
    let second = owner.execute(&ack("stationLoaded", 2, 41), 41_000);
    assert!(second["savedReplayStations"]["view"].is_null());
    assert_eq!(second["nextDeadline"], 80_000);
    owner.execute(&ack("stationInferred", 2, 41), 41_000);
    assert_eq!(
        owner.pulse(80_000)["savedReplayStations"]["view"],
        json!([11])
    );
    assert_eq!(
        owner.pulse(SECOND)["savedReplayStations"]["read"]["tokens"],
        json!([12])
    );
    let third = owner.execute(&ack("stationLoaded", 3, 41), SECOND);
    assert_eq!(third["savedReplayStations"]["view"], json!([11, 12]));
    owner.pulse(5 * SECOND);
    owner.pulse(31 * SECOND);
    assert!(owner.pulse(35 * SECOND)["savedReplay"].is_null());
    let retry = owner.next_deadline().unwrap();
    assert_eq!(retry, 35 * SECOND);
    owner.pulse(retry); // The linked package expires independently while inference is pending.
    owner.execute(&ack("stationInferred", 3, 40), 35 * SECOND);
    assert_eq!(owner.next_deadline(), Some(35 * SECOND + 100_000));
    owner.execute(&ack("stationInferred", 3, 41), 35 * SECOND);
    assert_eq!(
        owner.pulse(35 * SECOND + 100_000)["savedReplay"]["active"],
        false
    );
    assert_eq!(owner.next_deadline(), None);
}

#[test]
fn empty_initial_station_view_starts_the_legacy_publication_interval() {
    let now = 1_796_000_000_000_000_i64;
    let mut owner = Engine::default();
    let output = owner.execute(
        &json!({"op":"savedReplay","intent":"play","request":1,
        "preparedSingle":true,
        "loadedReports":[linked_report(1,"clicked",1,now)],
        "stationFrames":[{"at":now+10_000,"kind":"palert","token":20,"identity":"one"}],
        "context":{"nowUs":now,"sourceNowUs":now,"eewNowUs":now,"nowIso":iso_utc(now)}}),
        0,
    );
    assert_eq!(output["savedReplayStations"]["view"], json!([]));
    assert_eq!(output["nextDeadline"], 10_000);
    let due = owner.pulse(10_000);
    assert_eq!(due["savedReplayStations"]["read"]["tokens"], json!([20]));
    let loaded = owner.execute(
        &json!({"op":"savedReplay","intent":"stationLoaded",
        "request":1,"readId":1}),
        10_000,
    );
    assert!(loaded["savedReplayStations"]["view"].is_null());
    assert_eq!(loaded["nextDeadline"], 80_000);
    assert_eq!(
        owner.pulse(80_000)["savedReplayStations"]["view"],
        json!([20])
    );
}

#[test]
fn imported_link_preserves_the_old_preview_plus_final_skip_count() {
    let now = 1_796_000_000_000_000_i64;
    let mut missing = linked_report(2, "related", 1, now + SECOND);
    missing["arrivalMicros"] = Value::Null;
    let mut owner = Engine::default();
    let first = owner.execute(
        &json!({"op":"savedReplay","intent":"play","request":9,
        "loadedReports":[linked_report(1,"clicked",1,now)],
        "linkedGroups":[{"reports":[missing]}],"importPreviewRepeatedSkips":true,
        "context":{"nowUs":now,"sourceNowUs":now,"eewNowUs":now,"nowIso":iso_utc(now)}}),
        0,
    );
    assert_eq!(first["savedReplay"]["basis"], "arrival");
    assert_eq!(first["savedReplay"]["skipped"], 2);
    assert_eq!(first["savedReplay"]["total"], 1);
    assert_eq!(first["savedReplay"]["linkedEventCount"], 1);
}

#[test]
fn linked_arrival_selection_does_not_fall_back_on_invalid_capture() {
    let now = 1_796_000_000_000_000_i64;
    let mut anchor = linked_report(1, "capture", 1, now);
    anchor["arrivalMicros"] = json!(now + SECOND);
    let mut owner = Engine::default();
    let output = owner.execute(
        &json!({"op":"savedReplay","intent":"play","request":1,
        "loadedReports":[anchor],"captureEndedUs":now,"linkedGroups":[],
        "context":{"nowUs":now,"sourceNowUs":now,"eewNowUs":now,"nowIso":iso_utc(now)}}),
        0,
    );
    assert_eq!(output["savedReplay"]["error"], "invalid capture end");
    assert!(output["actions"].as_array().unwrap().is_empty());
    assert_eq!(owner.next_deadline(), None);
}

#[test]
fn linked_missing_anchor_keeps_manual_clock_and_original_ui_status() {
    let now = 1_796_000_000_000_000_i64;
    let mut manual = linked_report(1, "manual", 1, now);
    manual["arrivalMicros"] = Value::Null;
    manual["reportTime"] = Value::Null;
    manual["replaySourceClock"] = Value::Null;
    let mut owner = Engine::default();
    let output = owner.execute(
        &json!({"op":"savedReplay","intent":"play","request":1,
        "loadedReports":[manual],"linkedGroups":[{"reports":[]}],
        "context":{"nowUs":now,"sourceNowUs":now,"eewNowUs":now,"nowIso":iso_utc(now)}}),
        0,
    );
    assert_eq!(output["savedReplay"]["basis"], "manual");
    assert_eq!(output["savedReplay"]["linkedEventCount"], 1);
    assert_eq!(output["savedReplay"]["skipped"], 0);
    assert_eq!(output["savedReplay"]["missingAnchorTime"], true);
}

fn report_at(token: i64, number: i64, delay: i64) -> Value {
    let raw: Value = serde_json::from_slice(include_bytes!(
        "../../../test/fixtures/cut13-wave/kumamoto.json"
    ))
    .unwrap();
    let origin = raw["OriginTime"]
        .as_str()
        .unwrap()
        .replace('/', "-")
        .replace(' ', "T");
    let stamp = raw["AnnouncedTime"]
        .as_str()
        .unwrap()
        .replace('/', "-")
        .replace(' ', "T");
    json!({"$token":token,"eventId":raw["EventID"],"source":"jmaEew","origin":0,
        "isEew":true,"hasReportSequence":true,"timeZone":9,
        "reportNumText":format!("第{number}報"),"titleText":raw["Title"],
        "originTime":origin,"reportTime":iso_utc(wall(&stamp).unwrap()+delay),
        "magnitude":raw["Magunitude"],"depth":raw["Depth"],"lat":raw["Latitude"],"lng":raw["Longitude"],
        "sourcePayload":raw,"isHistory":true,"isSnapshot":true})
}
#[test]
fn prepared_file_read_is_only_due_once_and_late_ack_cannot_resurrect() {
    let mut owner = Engine::default();
    let mut summary = report_at(1, 1, 0);
    let origin = instant(&summary, "originTime").unwrap();
    summary["hasReplayPayload"] = json!(true);
    summary["replayRead"] = json!(true);
    summary["storedReportInstant"] = json!(origin + SECOND);
    summary["reportTime"] = Value::Null;
    summary["sourcePayload"] = Value::Null;
    summary["replaySourceClock"] = Value::Null;
    let mut command = json!({"op":"savedReplay","intent":"play","request":1,"preparedSingle":true,
        "loadedReports":[summary],
        "context":{"nowUs":origin,"sourceNowUs":origin,"eewNowUs":origin,"nowIso":iso_utc(origin),"localOffsetMinutes":480}});
    let first = owner.execute(&command, 0);
    assert_eq!(first["savedReplay"]["readBase"], 1);
    assert_eq!(first["savedReplay"]["plan"], json!([[1, origin + SECOND]]));
    assert_eq!(first["consumed"], json!([1]));
    assert!(first["nextDeadline"].is_null());
    assert!(first["actions"].as_array().unwrap().is_empty());
    assert!(owner.history.is_empty());
    let mut original = report_at(2, 1, 0);
    original["isCanceled"] = json!(true);
    let mut done =
        json!({"op":"savedReplay","intent":"loaded","request":1,"readBase":1,"event":original});
    owner.execute(&json!({"op":"savedReplay","intent":"stop","request":1}), 1);
    assert!(owner.execute(&done, 2)["actions"]
        .as_array()
        .unwrap()
        .is_empty());
    command["request"] = json!(2);
    owner.execute(&command, 3);
    done["request"] = json!(2);
    let loaded = owner.execute(&done, 10);
    assert_eq!(loaded["savedReplay"]["played"], 1);
    assert_eq!(loaded["savedReplay"]["holding"], true);
    assert_eq!(loaded["views"][0]["base"], 2);
    assert_eq!(loaded["actions"][0][0], "replay");
    assert!(owner.execute(&done, 11)["actions"]
        .as_array()
        .unwrap()
        .is_empty());
    let end = owner.next_deadline().unwrap();
    assert!(end >= 30 * SECOND + 10);
    assert_eq!(owner.pulse(end)["savedReplay"]["active"], false);
    assert!(owner.active.is_empty());
}

fn start(group: Vec<Value>) -> (Engine, Value) {
    let selected = group[0]["$token"].clone();
    let mut owner = Engine::default();
    owner.execute(&json!({"op":"seedHistory","groups":[group]}), 0);
    let now = 1_796_000_000_123_456_i64;
    let first=owner.execute(&json!({"op":"savedReplay","intent":"play","groupToken":selected,
        "context":{"nowUs":now,"sourceNowUs":now,"eewNowUs":now,"nowIso":iso_utc(now),"localOffsetMinutes":480}}),0);
    assert_eq!(first["savedReplay"]["active"], true, "{first}");
    (owner, first)
}

#[test]
fn stable_history_reuses_the_same_revision_and_cancel_gate() {
    let first = report_at(1, 4, 0);
    let mut cancel = report_at(2, 5, 2 * SECOND);
    cancel["isCanceled"] = json!(true);
    let late = report_at(3, 6, 3 * SECOND);
    let source = vec![late.clone(), cancel.clone(), first.clone()];
    let (mut owner, a) = start(source.clone());
    assert_eq!(a["savedReplay"]["basis"], "report");
    assert_eq!(a["nextDeadline"], 2 * SECOND);
    assert_eq!(owner.active[0]["sourcePayload"], first["sourcePayload"]);
    assert_eq!(owner.active[0]["isHistory"], false);
    assert_eq!(owner.active[0]["isSnapshot"], false);
    assert_eq!(a["views"][0]["base"], 1);
    assert_eq!(a["actions"][0][0], "replay");
    let early = owner.pulse(2 * SECOND - 1);
    assert!(early.get("savedReplay").is_none());
    let b = owner.pulse(2 * SECOND);
    assert_eq!(b["actions"], json!([["replay", -2, true, -1]]));
    assert_eq!(b["views"][0]["base"], 2);
    assert_eq!(b["nextDeadline"], 3 * SECOND);
    // A backwards test clock does not deliver any revision twice.
    assert_eq!(owner.pulse(SECOND)["actions"], json!([]));
    let discarded = owner.pulse(3 * SECOND);
    assert_eq!(discarded["actions"], json!([]));
    assert_eq!(discarded["savedReplay"]["played"], 3);
    assert_eq!(discarded["savedReplay"]["holding"], true);
    assert_eq!(owner.active.len(), 1);
    assert_eq!(owner.active[0]["isCanceled"], true);
    let due = owner.next_deadline().unwrap();
    let cleared = owner.pulse(due);
    assert_eq!(cleared["actions"], json!([["replayCleared", [-2]]]));
    assert_eq!(cleared["savedReplay"]["active"], false);
    assert!(owner.active.is_empty());
    assert_eq!(owner.next_deadline(), None);
    assert_eq!(owner.history[0], source);
}

#[test]
fn manual_next_delay_gives_final_report_its_full_hold_and_stale_stop_is_harmless() {
    let mut group = vec![report_at(2, 5, 0), report_at(1, 4, 0)];
    for e in &mut group {
        e["reportTime"] = Value::Null;
        e["sourcePayload"] = json!({"payload":"no clock"});
    }
    group[0]["isCanceled"] = json!(true);
    let (mut owner, a) = start(group);
    let session = &a["savedReplay"]["session"];
    assert_eq!(a["savedReplay"]["basis"], "manual");
    assert_eq!(a["views"][0]["base"], 1);
    assert!(owner.next_deadline().is_none());
    let next = json!({"op":"savedReplay","intent":"next","session":session});
    let b = owner.execute(&next, 500 * SECOND);
    assert_eq!(b["views"][0]["base"], 2);
    assert_eq!(b["nextDeadline"], 530 * SECOND);
    assert_eq!(owner.execute(&next, 501 * SECOND)["actions"], json!([]));
    let stale = owner.execute(
        &json!({"op":"savedReplay","intent":"play","groupToken":99}),
        502 * SECOND,
    );
    assert!(stale["savedReplay"]["error"].is_string());
    assert_eq!(owner.next_deadline(), Some(530 * SECOND));
    let restart = owner.execute(
        &json!({"op":"savedReplay","intent":"play","groupToken":2}),
        503 * SECOND,
    );
    assert_ne!(&restart["savedReplay"]["session"], session);
    assert_eq!(restart["actions"][0][0], "replayCleared");
    assert_eq!(restart["actions"][1][0], "replay");
    owner.execute(
        &json!({"op":"savedReplay","intent":"stop","session":session}),
        504 * SECOND,
    );
    assert_eq!(owner.active.len(), 1);
    let stop = owner.execute(
        &json!({"op":"savedReplay","intent":"stop","session":restart["savedReplay"]["session"]}),
        505 * SECOND,
    );
    assert_eq!(stop["savedReplay"]["active"], false);
    assert!(owner.active.is_empty());
    assert!(owner.next_deadline().is_none());
}

#[test]
fn arrival_fallback_keeps_snapshots_alive_while_catalog_changes_and_releases_on_clear() {
    let mut group = vec![report_at(1, 4, 2 * SECOND), report_at(2, 5, 0)];
    let t = instant(&group[1], "reportTime").unwrap();
    group[0]["arrivedAt"] = json!(iso_utc(t));
    group[1]["arrivedAt"] = json!(iso_utc(t + 123456));
    let (mut owner, first) = start(group);
    assert_eq!(first["savedReplay"]["basis"], "arrival");
    assert_eq!(first["nextDeadline"], 123456);
    let replaced = owner.execute(&json!({"op":"seedHistory","groups":[]}), 1);
    assert!(replaced["retained"].as_array().unwrap().contains(&json!(2)));
    let last = owner.pulse(123456);
    assert_eq!(last["views"][0]["base"], 2);
    let stop = owner.execute(
        &json!({"op":"clearReplay","session":first["savedReplay"]["session"]}),
        125000,
    );
    assert_eq!(stop["retained"], json!([]));
    assert!(owner.next_deadline().is_none());
}

#[test]
fn shared_clock_priority_and_source_payload_timestamp() {
    let mut event = report_at(1, 4, 0);
    event["reportTime"] = Value::Null;
    let (mut owner, first) = start(vec![report_at(2, 5, SECOND), event]);
    assert_eq!(first["savedReplay"]["basis"], "report");
    assert_eq!(first["nextDeadline"], SECOND);
    owner.execute(&json!({"op":"watchWaves","enabled":true,"frameRate":4}), 0);
    let ready = owner.pulse(0);
    assert_eq!(ready["eewWaves"]["status"], "ready");
    let early = owner.pulse(250_000);
    assert!(early.get("actions").is_none());
    assert!(early.get("savedReplay").is_none());
    let both = owner.pulse(SECOND);
    assert_eq!(both["actions"][0][0], "replay");
    assert_eq!(both["savedReplay"]["played"], 2);
    assert_eq!(both["eewWaves"]["rows"][0]["token"], both["active"][0]);
    let expiry = both["savedReplay"]["endUs"].as_i64().unwrap()
        - both["savedReplay"]["startUs"].as_i64().unwrap();
    let cleared = owner.pulse(expiry);
    assert_eq!(cleared["eewWaves"]["rows"], json!([]));
    assert_eq!(cleared["savedReplay"]["active"], false);
    assert_eq!(owner.next_deadline(), None);
}

#[test]
fn staged_saved_replay_over_ffi_envelope_preserves_the_ordinary_commit() {
    let now = 1_796_000_000_000_000_i64;
    let frame = |token, at| json!({
        "at":at,"token":token,"kind":"kma","identity":"a".repeat(64),"checkWhenDue":true
    });
    let mut linked = (0..5).map(|i| json!({
        "reports":[linked_report(2+i,&format!("linked-{i}"),1,now+i*SECOND)],
        "stationFrames":[frame(100+i,now+i*SECOND)],
    })).collect::<Vec<_>>();
    for i in 0..20 {
        let outside = now + (i+1)*3600*SECOND;
        linked.push(json!({
            "reports":[linked_report(1000+i,&format!("outside-{i}"),1,outside)],
            "stationFrames":(0..7000).map(|j| frame(2000+i*7000+j,outside+j)).collect::<Vec<_>>(),
        }));
    }
    let direct_command = json!({"op":"savedReplay","intent":"play","request":71,
        "loadedReports":[linked_report(1,"anchor",1,now)],
        "linkedGroups":linked,
        "context":{"nowUs":now,"sourceNowUs":now,"eewNowUs":now,"nowIso":iso_utc(now)}});
    let encoded=serde_json::to_string(&direct_command).unwrap();
    assert!(encoded.len()>16*1024*1024);
    use crate::unified_event_runtime::*;
    struct Ffi(*mut std::ffi::c_void);
    impl Drop for Ffi {
        fn drop(&mut self) { unsafe { rq_unified_event_destroy(self.0) } }
    }
    let handle=Ffi(unsafe { rq_unified_event_create(0,std::ptr::null(),1) });
    assert!(!handle.0.is_null());
    assert_eq!(unsafe {rq_unified_event_send(handle.0,encoded.as_ptr(),encoded.len(),0)},1);
    let send=|command: Value, clock| {
        let bytes=serde_json::to_vec(&command).unwrap();
        assert_eq!(unsafe {rq_unified_event_send(handle.0,bytes.as_ptr(),bytes.len(),clock)},0);
        let mut size=0;
        let ptr=unsafe {rq_unified_event_take(handle.0,&mut size)};
        assert!(!ptr.is_null());
        crate::station_json::unpack_value(unsafe {std::slice::from_raw_parts(ptr,size)},0).unwrap()
    };
    let canonical=|mut value: Value| {
        value.as_object_mut().unwrap().remove("savedReplayStageCommit");
        // Native retained is a set encoded as an array; its hash order is not a replay output.
        if let Some(xs)=value["retained"].as_array_mut() {
            xs.sort_unstable_by_key(|v|v.as_i64());
        }
        value
    };
    let mut direct=Engine::default();
    let begin=send(json!({"op":"savedReplay","intent":"stageBegin","request":71,"bytes":encoded.len()}),0);
    assert_eq!(begin["savedReplay"]["stageNext"],0);
    assert!(begin["active"].as_array().is_some_and(Vec::is_empty));
    let mut cursor = 0;
    let mut part = 0;
    while cursor < encoded.len() {
        let mut end = (cursor + 256 * 1024).min(encoded.len());
        while !encoded.is_char_boundary(end) { end -= 1; }
        let reply=send(json!({"op":"savedReplay","intent":"stagePart","request":71,"part":part,
            "payload":&encoded[cursor..end]}),0);
        assert_eq!(reply["savedReplay"]["stageNext"],part+1);
        assert!(reply["active"].as_array().is_some_and(Vec::is_empty));
        cursor=end;
        part+=1;
    }
    let actual=send(json!({"op":"savedReplay","intent":"stageCommit","request":71}),0);
    assert_eq!(actual["savedReplay"]["linkedEventCount"],6);
    assert_eq!(canonical(actual),canonical(direct.execute(&direct_command,0)));
    let stop=json!({"op":"savedReplay","intent":"stop","request":71});
    assert_eq!(canonical(send(stop.clone(),0)),canonical(direct.execute(&stop,0)));
    assert_eq!(canonical(send(json!({"op":"tick"}),60*SECOND)),canonical(direct.pulse(60*SECOND)));
}

#[test]
fn staged_saved_replay_rejects_incomplete_and_canceled_generations() {
    let mut owner=Engine::default();
    let mut call=|intent: &str,request: i64, more: Value| {
        let mut command=json!({"op":"savedReplay","intent":intent,"request":request});
        command.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        owner.execute(&command,0)
    };
    assert_eq!(call("stageBegin",1,json!({"bytes":5}))["savedReplay"]["stageNext"],0);
    assert_eq!(call("stagePart",1,json!({"part":1,"payload":"oops"}))["savedReplay"]["stageError"],"invalid saved replay segment");
    assert_eq!(call("stageCommit",1,json!({}))["savedReplay"]["stageError"],"saved replay staging is no longer active");
    assert_eq!(call("stageBegin",2,json!({"bytes":5}))["savedReplay"]["stageNext"],0);
    assert!(call("stagePart",1,json!({"part":0,"payload":"stale"}))["savedReplay"].is_null());
    assert_eq!(call("stageCommit",2,json!({}))["savedReplay"]["stageError"],"incomplete saved replay segments");
    assert_eq!(call("stageBegin",3,json!({"bytes":5}))["savedReplay"]["stageNext"],0);
    assert_eq!(call("stageAbort",3,json!({}))["savedReplay"]["stageAborted"],true);
    assert!(call("stageBegin",3,json!({"bytes":5}))["savedReplay"].is_null());
    assert_eq!(call("stageCommit",3,json!({}))["savedReplay"]["stageError"],"saved replay staging is no longer active");
}

#[test]
fn staged_saved_replay_idle_pieces_do_not_retain_a_batch_forever() {
    let mut owner = Engine::default();
    let begin = json!({"op":"savedReplay","intent":"stageBegin","request":1,"bytes":5});
    assert_eq!(owner.execute(&begin,0)["savedReplay"]["stageNext"],0);
    let part=json!({"op":"savedReplay","intent":"stagePart","request":1,"part":0,"payload":"abcd"});
    assert_eq!(owner.execute(&part,SECOND)["savedReplay"]["stageNext"],1);
    assert_eq!(owner.next_deadline(),Some(31*SECOND));
    owner.pulse(31*SECOND);
    assert_eq!(owner.next_deadline(),None);
    let commit=json!({"op":"savedReplay","intent":"stageCommit","request":1});
    assert_eq!(owner.execute(&commit,31*SECOND)["savedReplay"]["stageError"],"saved replay staging is no longer active");
    assert!(owner.saved_replay.is_none());
}

#[test]
fn legacy_import_local_preview_is_read_only_and_checks_index_window() {
    let now = 1_796_000_000_000_000_i64;
    let mut owner = Engine::default();
    let ctx = json!({"nowUs":now,"sourceNowUs":now,"eewNowUs":now,"nowIso":iso_utc(now)});
    let preview = |name: &str, local_time: i64, last_frame: i64| json!({
        "op":"savedReplay","intent":"selectLegacyImportLocal","request":1,"indexId":42,
        "context":ctx, "loadedReports":[linked_report(1,"import",1,now)],
        "anchorLastFrameUs": now,
        "linkedGroups":[{"reports":[linked_report(2,name,1,local_time)]}],
        "localFrameKeys":["invalid", format!("event_station_nied_{last_frame}")]
    });

    let cases = [
        ("local", now - 40 * SECOND, now - 20 * SECOND, true),
        ("local", now - 40 * SECOND, now - 30 * SECOND, false),  // exact end
        ("local", now + 30 * SECOND, now + 30 * SECOND, false),  // exact start
        ("import", now - SECOND, now - SECOND, false),          // same identity
    ];
    for (id, at, last, included) in cases {
        let output = owner.execute(&preview(id, at, last), 0);
        assert_eq!(output["savedReplayLegacyImportLocal"]["id"], 42);
        assert_eq!(output["savedReplayLegacyImportLocal"]["index"]["includeLocal"], included);
        assert_eq!(output["consumed"], json!([1, 2]));
        assert!(output["savedReplay"].is_null());
        assert!(output["savedReplayStations"].is_null());
        assert!(owner.saved_replay.is_none());
        assert!(owner.history.is_empty());
        assert_eq!(owner.next_deadline(), None);
    }
}
