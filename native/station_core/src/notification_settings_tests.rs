use super::*;

fn command(owner: &mut Engine, c: Value) -> Value {
    owner.execute(&c, 0)
}
fn setting(owner: &mut Engine, c: Value) -> Value {
    command(owner, c)["notificationSettings"].clone()
}
fn open(e: &mut Engine) {
    assert!(setting(
        e,
        json!({"op":"watchNotificationSettings","isolated":true,"enabled":true})
    )
    .is_object());
}
fn restore(e: &mut Engine, g: u64, raw: Value) -> Value {
    setting(
        e,
        json!({"op":"notificationSettingsRestore","target":"both","generation":g,"raw":raw}),
    )
}
fn setter(e: &mut Engine, name: &str, value: Value) -> Value {
    setting(
        e,
        json!({"op":"notificationSettingsSet","field":name,"value":value}),
    )
}
fn ack(e: &mut Engine, id: u64, phase: u64, returned: bool) -> Value {
    setting(
        e,
        json!({"op":"notificationSettingsWriteAck","request":id,"phase":phase,"returned":returned}),
    )
}
#[test]
fn defaults_legacy_mode_partial_cast_and_generation() {
    let mut owner = Engine::default();
    open(&mut owner);
    let empty = restore(&mut owner, 1, json!({}));
    assert_eq!(empty["snapshot"]["editor"], empty["snapshot"]["hosted"]);
    assert_eq!(
        empty["snapshot"]["hosted"],
        json!({"enabled":false,"report":true,"eew":true,
        "mode":"allEew","minimum":0.0,"sources":[],"readError":null,"canNotifyReport":false,"canNotifyEew":false})
    );
    let legacy = restore(&mut owner, 2, json!({(ENABLED):true,(MIN):3.25}));
    assert_eq!(legacy["snapshot"]["hosted"]["minimum"], 3.25);
    assert_eq!(legacy["snapshot"]["hosted"]["mode"], "localIntensity");
    let explicit = restore(
        &mut owner,
        3,
        json!({(ENABLED):true,(MIN):3.25,(MODE):"alien-mode"}),
    );
    assert_eq!(explicit["snapshot"]["hosted"]["mode"], "allEew");
    let damaged = restore(
        &mut owner,
        4,
        json!({(ENABLED):false,(REPORT):false,(EEW):false,(MIN):3}),
    );
    assert_eq!(damaged["restore"]["hosted"]["typeError"], MIN);
    assert_eq!(damaged["snapshot"]["hosted"]["enabled"], false);
    assert_eq!(damaged["snapshot"]["hosted"]["eew"], false);
    assert_eq!(damaged["snapshot"]["hosted"]["minimum"], 3.25);
    assert!(owner
        .notification_settings
        .as_ref()
        .unwrap()
        .hosted_policy(Some(4))
        .is_none());
    let stale = restore(&mut owner, 3, json!({(ENABLED):true}));
    assert_eq!(stale["snapshot"], damaged["snapshot"]);
    assert_eq!(stale["restore"]["hosted"], "stale");
}
#[test]
fn editor_write_phases_and_failed_store_match_legacy_contract() {
    let mut owner = Engine::default();
    open(&mut owner);
    let issued = setter(&mut owner, "minimum", json!(1.5));
    assert_eq!(
        issued["write"],
        json!({"request":1,"phase":1,"key":MIN,"value":2.0})
    );
    assert_eq!(issued["snapshot"]["editor"]["mode"], "allEew");
    assert_eq!(issued["snapshot"]["hosted"]["minimum"], 0.0);
    assert_eq!(
        ack(&mut owner, 1, 1, true)["write"],
        json!({"request":1,"phase":2,"key":MODE,"value":"localIntensity"})
    );
    assert_eq!(ack(&mut owner, 1, 1, true)["ignored"], true);
    assert_eq!(ack(&mut owner, 1, 2, true)["changed"], 1);
    assert_eq!(setter(&mut owner, "minimum", json!(1.9))["unchanged"], true);
    let writes = setter(
        &mut owner,
        "sources",
        json!(["kmaEew", "jmaEew", "x", "kmaEew"]),
    );
    assert_eq!(writes["write"]["value"], json!(["jmaEew", "kmaEew"]));
    assert_eq!(
        writes["snapshot"]["editor"]["sources"],
        json!(["kmaEew", "jmaEew"])
    );
    assert_eq!(ack(&mut owner, 2, 1, false)["writeThrew"], 2);
    assert_eq!(
        setter(&mut owner, "sources", json!(["jmaEew", "kmaEew"]))["unchanged"],
        true
    );
    let invalid = restore(
        &mut owner,
        5,
        json!({(MODE):"selectedAgencies",(SOURCES):["jmaEew",3]}),
    );
    assert_eq!(invalid["restore"]["editor"]["typeError"], SOURCES);
    assert_eq!(
        invalid["snapshot"]["editor"]["sources"],
        json!(["kmaEew", "jmaEew"])
    );
}
fn hosted_report(owner: &mut Engine, id: u64) -> Value {
    command(
        owner,
        json!({"op":"hostedNoticeAccepted","event":{"eventId":format!("E{id}"),
            "$token":id,"source":"jmaEew","isEew":true}}),
    )
}
fn hosted_ack(owner: &mut Engine, id: u64, g: u64, forged_enabled: bool) -> Value {
    command(
        owner,
        json!({"op":"hostedNoticeReady","request":id,"ready":true,
        "settingsGeneration":g,"backend":{"initialized":true,"supported":true},
        "settings":{"enabled":forged_enabled,"eew":forged_enabled}}),
    )
}
#[test]
fn owned_snapshot_not_host_derived_policy_drives_hosted_post() {
    let mut owner = Engine::default();
    open(&mut owner);
    command(
        &mut owner,
        json!({"op":"watchHostedNotices","isolated":true,"enabled":true}),
    );
    restore(&mut owner, 1, json!({}));
    assert_eq!(
        hosted_report(&mut owner, 1)["hostedNotices"][0]["phase"],
        "prepare"
    );
    assert!(hosted_ack(&mut owner, 1, 1, true)
        .get("hostedNotices")
        .is_none());
    restore(
        &mut owner,
        2,
        json!({(ENABLED):true,(MODE):"selectedAgencies",(SOURCES):["jmaEew"]}),
    );
    hosted_report(&mut owner, 2);
    assert!(hosted_ack(&mut owner, 2, 1, true)
        .get("hostedNotices")
        .is_none());
    hosted_report(&mut owner, 3);
    assert_eq!(
        hosted_ack(&mut owner, 3, 2, false)["hostedNotices"][0]["phase"],
        "post"
    );
    restore(&mut owner, 3, json!({(ENABLED):true,(MIN):"invalid"}));
    hosted_report(&mut owner, 4);
    assert!(hosted_ack(&mut owner, 4, 3, true)
        .get("hostedNotices")
        .is_none());
}
