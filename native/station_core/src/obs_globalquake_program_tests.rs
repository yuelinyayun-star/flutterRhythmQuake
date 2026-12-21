use super::Session;
use serde_json::{json, Value};

fn preset(enabled: bool, enabled_row: bool, seconds: &str, magnitude: &str) -> Value {
    json!({"id":"p","enabled":enabled,"stacks":[{"id":"gq","enabled":enabled_row,"blocks":[
        {"id":"input","type":"unifiedEvent","parameters":{"oncePerEvent":"true"}},
        {"id":"eew","type":"isEew"},
        {"id":"agency","type":"eewAgency","parameters":{"operator":"equals","value":"globalQuake"}},
        {"id":"mag","type":"magnitude","parameters":{"operator":"greaterThanOrEqual","value":magnitude}},
        {"id":"start","type":"startRecord"},
        {"id":"wait","type":"wait","parameters":{"seconds":seconds}},
        {"id":"stop","type":"stopRecord"},
        {"id":"done","type":"stopScript"}
    ]}]})
}
fn config(t: i64, p: Value) -> Value {
    json!({"op":"configureGlobalQuakeV1","clockMs":t,"presets":[p]})
}
fn input(t: i64, source: &str, id: &str, p: &str, m: f64) -> Value {
    json!({"op":"inputGlobalQuakeV1","clockMs":t,"phase":p,
           "event":{"isEew":true,"source":source,"eventId":id,"magnitude":m}})
}
fn ack(t: i64, id: &str, success: bool) -> Value {
    json!({"op":"startGlobalQuakeAckV1","clockMs":t,"executionId":id,"success":success})
}
fn tick(t: i64) -> Value {
    json!({"op":"tickGlobalQuakeV1","clockMs":t})
}
fn step(s: &mut Session, v: Value) -> Value {
    s.apply(&v).unwrap()
}
fn nothing(s: &mut Session, v: Value) {
    assert_eq!(step(s, v), json!([]));
}

#[test]
fn disabled_and_threshold_alias_and_delay_use_same_owners() {
    let mut s = Session::default();
    nothing(&mut s, config(0, preset(false, true, "2", "5.0")));
    nothing(&mut s, input(0, "globalQuakeEew", "A", "added", 5.0));
    nothing(&mut s, config(10, preset(true, true, "2", "5.0")));
    nothing(&mut s, input(11, "sa", "A", "added", 8.0));
    nothing(&mut s, input(12, "globalQuakeEew", "A", "added", 4.99));
    let a = step(&mut s, input(100, "globalQuakeEew", "A", "added", 5.0));
    assert_eq!(a[0]["block"]["type"], "startRecord");
    assert_eq!(a[0]["executionId"], "p:gq:0");
    assert_eq!(
        step(&mut s, json!({"op":"globalQuakeProgramStateV1"})),
        json!({"nextDeadlineMs":null,"awaitingStartAck":1,"scheduledStops":0})
    );
    nothing(&mut s, input(120, "gqEew", "A", "updated", 6.0));
    nothing(&mut s, input(200, "globalQuakeEew", "B", "updated", 6.0));
    nothing(&mut s, ack(300, "p:gq:0", true));
    assert_eq!(
        step(&mut s, json!({"op":"globalQuakeProgramStateV1"})),
        json!({"nextDeadlineMs":2200,"awaitingStartAck":0,"scheduledStops":2})
    );
    nothing(&mut s, tick(2199));
    nothing(&mut s, tick(2200)); // B releases its owner but A met a slow StartRecord ACK.
    let stop = step(&mut s, tick(2500));
    assert_eq!(stop[0]["executionId"], "p:gq:0");
    assert_eq!(stop[0]["atMs"], 2300);
    assert_eq!(stop[0]["block"]["type"], "stopRecord");
    nothing(&mut s, input(2500, "globalQuakeEew", "B", "updated", 8.0));
}

#[test]
fn disabled_row_allows_old_delay_but_disabling_last_preset_cancels() {
    let mut s = Session::default();
    nothing(&mut s, config(0, preset(true, true, "2", "5.0")));
    assert_eq!(
        step(&mut s, input(0, "gqEew", "A", "added", 5.0))[0]["executionId"],
        "p:gq:0"
    );
    nothing(&mut s, ack(0, "p:gq:0", true));
    nothing(&mut s, config(50, preset(true, false, "8", "5.0")));
    nothing(&mut s, input(60, "gqEew", "B", "added", 6.0));
    let old_stop = step(&mut s, tick(2000));
    assert_eq!(old_stop[0]["atMs"], 2000);
    assert_eq!(old_stop[0]["block"]["type"], "stopRecord");
    nothing(&mut s, config(2010, preset(true, true, "2", "5.0")));
    assert_eq!(
        step(&mut s, input(2011, "gqEew", "B", "added", 6.0))[0]["executionId"],
        "p:gq:1"
    );
    nothing(&mut s, config(2012, preset(false, true, "2", "5.0")));
    nothing(&mut s, ack(2013, "p:gq:1", true));
    nothing(&mut s, tick(9000));
    nothing(&mut s, config(9001, preset(true, true, "2", "5.0")));
    assert_eq!(
        step(&mut s, input(9002, "gqEew", "B", "added", 6.0))[0]["executionId"],
        "p:gq:2"
    );
}

#[test]
fn rejection_keeps_generation_and_first_ack_failure_can_retry() {
    let mut s = Session::default();
    nothing(&mut s, config(0, preset(true, true, "0", "5"))); // old wait fallback is one second
    nothing(&mut s, input(2, "gqEew", "A", "canceled", 6.0)); // matched, but once gate rejects this phase
    assert_eq!(
        step(&mut s, input(10, "gqEew", "A", "added", 6.0))[0]["executionId"],
        "p:gq:1"
    );
    nothing(&mut s, ack(30, "p:gq:1", false));
    assert_eq!(
        step(&mut s, input(31, "gqEew", "A", "updated", 6.0))[0]["executionId"],
        "p:gq:2"
    );
    nothing(&mut s, ack(50, "p:gq:2", true));
    nothing(&mut s, tick(1049));
    assert_eq!(step(&mut s, tick(1050))[0]["block"]["type"], "stopRecord");
    assert!(s.apply(&tick(999)).is_err());
    let mut unsupported = preset(true, true, "2", "5.0");
    unsupported["stacks"][0]["blocks"][5]["type"] = json!("waitForUnifiedEvent");
    assert!(s.apply(&config(1060, unsupported)).is_err());
}
