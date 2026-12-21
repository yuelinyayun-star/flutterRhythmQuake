//! Session-scoped report decision boundary. Platform playback stays outside.
use super::{
    queue::{EventSpeech, Ordinary},
    Countdown, EewVoicePolicy, PlaybackIntent, Report, SpeechClock, SpeechKind, SpeechQueue,
    SpeechRequest, SpeechSettings,
};
use serde_json::{json, Value};
use std::sync::{LazyLock, Mutex};

type Owners = (u64, std::collections::HashMap<u64, EewVoicePolicy>);
static OWNERS: LazyLock<Mutex<Owners>> = LazyLock::new(|| Mutex::new(Default::default()));

type Queues = (u64, std::collections::HashMap<u64, SpeechQueue>);
static QUEUES: LazyLock<Mutex<Queues>> = LazyLock::new(|| Mutex::new(Default::default()));

fn queue_process(request: &Value, op: &str) -> Result<Value, String> {
    let mut queues = QUEUES.lock().map_err(|_| "Speech queue lock poisoned")?;
    if op == "open" {
        if queues.1.len() >= 4 {
            return Err("Speech queue owner limit".into());
        }
        queues.0 += 1;
        let id = queues.0;
        queues.1.insert(id, SpeechQueue::default());
        return Ok(json!({"id":id}));
    }
    let id = request["id"]
        .as_u64()
        .ok_or("Missing speech queue owner id")?;
    if op == "close" {
        queues.1.remove(&id);
        return Ok(Value::Null);
    }
    let q = queues.1.get_mut(&id).ok_or("Expired speech queue owner")?;
    let t = |k: &str| {
        request[k]
            .as_str()
            .ok_or_else(|| format!("Missing speech queue field {k}"))
    };
    let ticket = || request["ticket"].as_u64().ok_or("Missing playback ticket");
    let clock = SpeechClock {
        wall_ms: request["wallMs"].as_i64().ok_or("Missing wall time")?,
        monotonic_ms: request["monoMs"].as_i64().ok_or("Missing monotonic time")?,
    };
    let config = &request["settings"];
    let settings = SpeechSettings {
        enabled: config["enabled"] == true,
        event_enabled: config["event"] == true,
        update_enabled: config["update"] == true,
        countdown_enabled: config["countdown"] == true,
    };
    let delay = request["delayMs"].as_i64().unwrap_or(0);
    let intents = match op {
        "report" => {
            let kind = match t("kind")? {
                "first" => SpeechKind::First,
                "update" => SpeechKind::Update,
                "caution" => SpeechKind::Caution,
                "warn" => SpeechKind::Warn,
                "finalReport" => SpeechKind::Final,
                "cancel" => SpeechKind::Cancel,
                _ => return Err("Unknown EEW speech kind".into()),
            };
            q.report(
                SpeechRequest {
                    key: t("key")?.into(),
                    dedupe_key: t("dedupe")?.into(),
                    body: t("body")?.into(),
                    kind,
                },
                delay,
                clock,
                settings,
            )
        }
        "jma-information" => {
            let first = request["first"]
                .as_bool()
                .ok_or("Missing information phase")?;
            let title = t("title")?;
            if t("source")? != "jmaEqlist"
                || request["useShindo"] != true
                || request["isLpgm"] == true
                || request["isVolcano"] == true
                || title.contains("遠地噴火")
            {
                return Err("Unsupported JMA ordinary information class".into());
            }
            if !settings.event_enabled || (!first && !settings.update_enabled) {
                Vec::new()
            } else {
                let key = t("key")?;
                let phase = if first { "first" } else { "update" };
                let report = super::source_text::trim_dart(t("report")?);
                let dedupe = if report.is_empty() {
                    format!("event:{key}:{phase}")
                } else {
                    format!("event:{key}:{phase}_{report}")
                };
                q.host_ordinary(
                    Ordinary {
                        body: t(if first { "firstBody" } else { "updateBody" })?,
                        delay_ms: 1250,
                        dedupe: Some((&dedupe, 4000)),
                        key: None,
                        opaque: None,
                        interrupt: false,
                        preserve_critical: false,
                    },
                    clock,
                    settings,
                )
            }
        }
        "jma-ordinary-information" => {
            let first = request["first"]
                .as_bool()
                .ok_or("Missing information phase")?;
            let key = t("key")?;
            let body = super::source_text::jma_information_body(request)?;
            let phase = if first { "first" } else { "update" };
            let report = super::source_text::trim_dart(t("report")?);
            // Legacy speakEvent builds `{key}:{phase}[_{rawReport}]`; the
            // shared event_speech adds its own `event:` prefix.
            let dedupe = if report.is_empty() {
                format!("{key}:{phase}")
            } else {
                format!("{key}:{phase}_{report}")
            };
            q.event_speech(
                EventSpeech {
                    body: &body,
                    delay_ms: 1250,
                    dedupe: &dedupe,
                    key: None,
                    opaque: None,
                    is_update: !first,
                    current: true,
                },
                clock,
                settings,
            )
        }
        "jma-lpgm-information" => {
            let first = request["first"]
                .as_bool()
                .ok_or("Missing information phase")?;
            let key = t("key")?;
            let body = super::source_text::jma_lpgm_body(request)?;
            let phase = if first { "first" } else { "update" };
            let report = super::source_text::trim_dart(t("report")?);
            // Legacy speakEvent builds `{key}:{phase}[_{rawReport}]`; the
            // shared event_speech adds its own `event:` prefix.
            let dedupe = if report.is_empty() {
                format!("{key}:{phase}")
            } else {
                format!("{key}:{phase}_{report}")
            };
            q.event_speech(
                EventSpeech {
                    body: &body,
                    delay_ms: 1250,
                    dedupe: &dedupe,
                    key: None,
                    opaque: None,
                    is_update: !first,
                    current: true,
                },
                clock,
                settings,
            )
        }
        "android-information" => {
            let first = request["first"]
                .as_bool()
                .ok_or("Missing information phase")?;
            let key = t("key")?;
            let body = super::source_text::android_information_body(request)?;
            let phase = if first { "first" } else { "update" };
            let report = super::source_text::trim_dart(t("report")?);
            // Same legacy speakEvent key as the JMA ordinary information ops:
            // `{key}:{phase}[_{rawReport}]`; event_speech adds `event:`.
            let dedupe = if report.is_empty() {
                format!("{key}:{phase}")
            } else {
                format!("{key}:{phase}_{report}")
            };
            q.event_speech(
                EventSpeech {
                    body: &body,
                    delay_ms: 1250,
                    dedupe: &dedupe,
                    key: request["eventKey"].as_str(),
                    opaque: request["opaque"].as_u64(),
                    is_update: !first,
                    current: request["current"].as_bool().unwrap_or(true),
                },
                clock,
                settings,
            )
        }
        "android-information-gate" => {
            let first = request["first"]
                .as_bool()
                .ok_or("Missing information phase")?;
            let body = super::source_text::android_information_body(request)?;
            return Ok(json!({
                "open": q.event_open(&body, !first, settings),
            }));
        }
        "jma-far-eruption-information" => {
            let first = request["first"]
                .as_bool()
                .ok_or("Missing information phase")?;
            let key = t("key")?;
            let body = super::source_text::jma_far_eruption_body(request)?;
            let phase = if first { "first" } else { "update" };
            let report = super::source_text::trim_dart(t("report")?);
            // Legacy speakEvent builds `{key}:{phase}[_{rawReport}]`; the
            // shared event_speech adds its own `event:` prefix.
            let dedupe = if report.is_empty() {
                format!("{key}:{phase}")
            } else {
                format!("{key}:{phase}_{report}")
            };
            q.event_speech(
                EventSpeech {
                    body: &body,
                    delay_ms: 1250,
                    dedupe: &dedupe,
                    key: None,
                    opaque: None,
                    is_update: !first,
                    current: true,
                },
                clock,
                settings,
            )
        }
        "event-gate" => {
            return Ok(json!({
                "open": q.event_open(t("body")?, request["isUpdate"] == true, settings),
            }));
        }
        "event" => q.event_speech(
            EventSpeech {
                body: t("body")?,
                delay_ms: delay,
                dedupe: t("dedupe")?,
                key: request["key"].as_str(),
                opaque: request["opaque"].as_u64(),
                is_update: request["isUpdate"] == true,
                current: request["current"].as_bool().unwrap_or(true),
            },
            clock,
            settings,
        ),
        "ordinary" => q.host_ordinary(
            Ordinary {
                body: t("body")?,
                delay_ms: delay,
                dedupe: request["dedupe"].as_str().zip(request["windowMs"].as_i64()),
                key: request["key"].as_str(),
                opaque: request["opaque"].as_u64(),
                interrupt: request["interrupt"] == true,
                preserve_critical: request["preserveCritical"] == true,
            },
            clock,
            settings,
        ),
        "countdown" => q.countdown(
            Countdown::Seconds(
                t("key")?.into(),
                request["seconds"]
                    .as_i64()
                    .ok_or("Missing countdown seconds")?,
            ),
            clock,
            settings,
        ),
        "arrival" => q.countdown(Countdown::Arrival(t("key")?.into()), clock, settings),
        "discard-report" => q.discard_report(t("key")?, clock, settings),
        "discard-ordinary" => q.discard_ordinary(t("key")?, clock, settings),
        "completed" => q.completed(ticket()?, clock, settings),
        "stopped" => q.stop_confirmed(ticket()?, clock, settings),
        "tick" => q.poll(clock, settings),
        "stop" => q.stop(),
        _ => return Err("Unknown speech queue operation".into()),
    };
    let intents: Vec<Value> = intents.into_iter().map(|intent| match intent {
        PlaybackIntent::Speak { ticket, body, opaque, interrupt, .. } =>
            json!({"intent":"speak","ticket":ticket,"body":body,"opaque":opaque,"interrupt":interrupt}),
        PlaybackIntent::Stop { ticket } => json!({"intent":"stop","ticket":ticket}),
    }).collect();
    Ok(json!({
        "intents": intents, "deadline": q.next_deadline(), "busy": q.busy(),
        "dedupeCount": q.dedupe_count(), "liveOpaque": q.live_opaque(),
    }))
}

fn process(request: &Value) -> Result<Value, String> {
    if let Some(op) = request["op"]
        .as_str()
        .and_then(|op| op.strip_prefix("queue:"))
    {
        return queue_process(request, op);
    }
    let mut owners = OWNERS.lock().map_err(|_| "EEW voice owner lock poisoned")?;
    let op = request["op"]
        .as_str()
        .ok_or("Missing EEW speech operation")?;
    if op == "open" {
        if owners.1.len() >= 64 {
            return Err("EEW voice owner limit".into());
        }
        owners.0 += 1;
        let id = owners.0;
        owners.1.insert(id, EewVoicePolicy::default());
        return Ok(json!({"id":id}));
    }
    let id = request["id"].as_u64().ok_or("Missing EEW voice owner id")?;
    if op == "dispose" {
        owners.1.remove(&id);
        return Ok(Value::Null);
    }
    let owner = owners.1.get_mut(&id).ok_or("Expired EEW voice owner")?;
    if op == "countdown-wake" {
        let rows = request["events"]
            .as_array()
            .ok_or("Missing countdown wake rows")?;
        let now_ms = request["monoMs"].as_i64().ok_or("Missing monotonic time")?;
        let keys: Vec<Value> = rows
            .iter()
            .filter(|row| row["isEew"] == true)
            .map(|row| row["key"].clone())
            .collect();
        owner.retain_countdown_keys(&keys);
        let deadline = owner.countdown_wake(!keys.is_empty(), now_ms, request["woke"] == true);
        return Ok(json!({"deadline": deadline}));
    }
    if op == "prune-countdown" {
        owner.retain_countdown_keys(request["keys"].as_array().ok_or("Missing countdown keys")?);
        return Ok(Value::Null);
    }
    if op == "countdown-tick" {
        let rows = request["events"]
            .as_array()
            .ok_or("Missing countdown events")?;
        let active = rows
            .iter()
            .map(|row| {
                Ok(super::ActiveEvent {
                    key: row["key"].as_str().ok_or("Missing countdown key")?,
                    event: &row["event"],
                })
            })
            .collect::<Result<Vec<_>, String>>()?;
        let selected = request["selected"]
            .as_u64()
            .and_then(|idx| usize::try_from(idx).ok());
        let location = request["lat"]
            .as_f64()
            .zip(request["lng"].as_f64())
            .map(|(lat, lng)| super::Location { lat, lng });
        let now = request["nowUs"]
            .as_i64()
            .ok_or("Missing countdown timestamp")?;
        let count = owner.countdown_tick(
            &active,
            selected,
            location,
            now,
            request["tablesReady"] == true,
        );
        return Ok(match count {
            None => Value::Null,
            Some(Countdown::Seconds(key, seconds)) => json!({"key":key,"seconds":seconds}),
            Some(Countdown::Arrival(key)) => json!({"key":key,"seconds":0}),
        });
    }
    let key = request["key"].as_str().ok_or("Missing EEW voice key")?;
    let event = &request["event"];
    if op == "forget" {
        owner.forget_report(event, key);
        return Ok(Value::Null);
    }
    if !matches!(
        op,
        "announce" | "announce-jma-text" | "announce-sasmex-text" | "announce-android-text"
    ) {
        return Err("Unknown EEW voice operation".into());
    }
    let warn = request["warn"].as_bool().ok_or("Missing warning status")?;
    if op == "announce-android-text" {
        let fields = &request["androidText"];
        let first = request["first"]
            .as_bool()
            .ok_or("Missing first-report status")?;
        // The legacy provider stored the snapshot body using phaseInput
        // (`cancel` or `update`) and only the spoken volcano body uses the
        // resolved kind's phase (`first` vs update).
        let snapshot_phase = if crate::unified_event_policy::b(event, "isCanceled") {
            "cancel"
        } else {
            "update"
        };
        let snapshot_body =
            super::source_text::android_eew_body(request, fields, snapshot_phase)?;
        let mut speech = owner.announce(Report {
            event,
            key,
            intensity: request["intensity"]
                .as_str()
                .ok_or("Missing intensity")?,
            class: request["class"].as_str().ok_or("Missing class")?,
            warning: warn,
            body: &snapshot_body,
            is_first: first,
        });
        if let Some(speech) = speech.as_mut() {
            if fields
                .get("volcano")
                .is_some_and(|value| !value.is_null())
            {
                let phase = speech.kind.label();
                speech.body = super::source_text::android_eew_body(request, fields, phase)?;
            }
        }
        return Ok(speech.map_or(Value::Null, |speech| {
            json!({
                "key":speech.key, "dedupe":speech.dedupe_key,
                "kind":speech.kind.label(), "body":speech.body,
            })
        }));
    }
    let fields = &request[if op == "announce-sasmex-text" {
        "sasmexText"
    } else {
        "jmaText"
    }];
    let native_body = match op {
        "announce-jma-text" => Some(super::source_text::jma_body(event, fields, warn)?),
        "announce-sasmex-text" => Some(super::source_text::sasmex_body(event, fields, warn)),
        _ => None,
    };
    let (intensity, body) = if let Some(body) = native_body.as_deref() {
        (
            super::source_text::trim_dart(crate::unified_event_policy::s(fields, "maxIntensity")),
            body,
        )
    } else {
        (
            request["intensity"].as_str().ok_or("Missing intensity")?,
            request["body"].as_str().ok_or("Missing speech body")?,
        )
    };
    let speech = owner.announce(Report {
        event,
        key,
        intensity,
        class: request["class"].as_str().ok_or("Missing class")?,
        warning: warn,
        body,
        is_first: request["first"]
            .as_bool()
            .ok_or("Missing first-report status")?,
    });
    Ok(speech.map_or(Value::Null, |speech| {
        json!({
            "key":speech.key, "dedupe":speech.dedupe_key,
            "kind":speech.kind.label(), "body":speech.body,
        })
    }))
}

#[no_mangle]
pub unsafe extern "C" fn rq_eew_voice_reports_v1(
    input: *const u8,
    len: usize,
    output_len: *mut usize,
) -> *mut u8 {
    if output_len.is_null() {
        return std::ptr::null_mut();
    }
    unsafe {
        *output_len = 0;
    }
    if input.is_null() || len > 16 * 1024 * 1024 {
        return std::ptr::null_mut();
    }
    std::panic::catch_unwind(|| {
        let result =
            serde_json::from_slice::<Value>(unsafe { std::slice::from_raw_parts(input, len) })
                .map_err(|error| error.to_string())
                .and_then(|request| process(&request));
        let bytes = serde_json::to_vec(&result.unwrap_or_else(|error| json!({"error":error})))
            .unwrap()
            .into_boxed_slice();
        unsafe {
            *output_len = bytes.len();
        }
        Box::into_raw(bytes).cast::<u8>()
    })
    .unwrap_or(std::ptr::null_mut())
}

#[no_mangle]
pub unsafe extern "C" fn rq_eew_voice_reports_free_v1(output: *mut u8, len: usize) {
    if !output.is_null() {
        drop(unsafe { Box::from_raw(std::ptr::slice_from_raw_parts_mut(output, len)) });
    }
}

#[cfg(test)]
mod information_tests {
    use super::*;

    #[test]
    fn jma_information_gate_phase_and_exact_windows() {
        let id = queue_process(&Value::Null, "open").unwrap()["id"].clone();
        let mut report = json!({
            "id": id, "monoMs": 100, "wallMs": 100,
            "settings": {"enabled":true,"event":false,"update":false},
            "source": "jmaEqlist", "title": "震度速報", "useShindo": true,
            "first": true, "key": "jma:archive", "report": " 第1報 ",
            "firstBody": "first", "updateBody": "update",
        });
        let command = |row: &Value, op| queue_process(row, op).unwrap();
        assert_eq!(command(&report, "jma-information")["dedupeCount"], 0);
        report["settings"]["event"] = json!(true);
        let first = command(&report, "jma-information");
        assert_eq!(first["deadline"], 1350);
        assert_eq!(first["dedupeCount"], 1);
        assert_eq!(command(&report, "jma-information")["dedupeCount"], 1);
        report["first"] = json!(false);
        assert_eq!(command(&report, "jma-information")["dedupeCount"], 1);
        report["monoMs"] = json!(1349);
        assert!(command(&report, "tick")["intents"]
            .as_array()
            .unwrap()
            .is_empty());
        report["monoMs"] = json!(1350);
        let speak = command(&report, "tick");
        assert_eq!(speak["intents"][0]["body"], "first");
        report["ticket"] = speak["intents"][0]["ticket"].clone();
        command(&report, "completed");
        report["settings"]["update"] = json!(true);
        assert_eq!(command(&report, "jma-information")["deadline"], 2600);
        report["monoMs"] = json!(2600);
        assert_eq!(command(&report, "tick")["intents"][0]["body"], "update");
        report["isLpgm"] = json!(true);
        assert!(queue_process(&report, "jma-information").is_err());
        command(&report, "close");
    }

    #[test]
    fn ordinary_event_gate_delay_dedupe_expiry_current_and_discard() {
        let id = queue_process(&Value::Null, "open").unwrap()["id"].clone();
        let mut row = json!({
            "id": id, "monoMs": 100, "wallMs": 100,
            "settings": {"enabled": true, "event": false, "update": true, "countdown": false},
            "key": "evt|1", "dedupe": "evt|1:first", "body": "  第1报 | 情報 ",
            "isUpdate": false, "current": true, "opaque": 7, "delayMs": 1150,
        });
        let command = |row: &Value, op| queue_process(row, op).unwrap();
        let disabled = command(&row, "event");
        assert_eq!(disabled["dedupeCount"], 0);
        assert_eq!(disabled["deadline"], Value::Null);
        assert_eq!(disabled["liveOpaque"], json!([]));

        row["settings"]["event"] = json!(true);
        let first = command(&row, "event");
        assert_eq!(first["deadline"], 1250);
        assert_eq!(first["dedupeCount"], 1);
        assert_eq!(first["busy"], true);
        assert_eq!(first["liveOpaque"], json!([7]));
        row["monoMs"] = json!(200);
        row["wallMs"] = json!(200);
        row["body"] = json!("changed");
        assert_eq!(command(&row, "event")["dedupeCount"], 1);

        row["settings"]["update"] = json!(false);
        row["isUpdate"] = json!(true);
        row["dedupe"] = json!("evt|1:update");
        let blocked_update = command(&row, "event");
        assert_eq!(blocked_update["dedupeCount"], 1);
        assert_eq!(blocked_update["deadline"], 1250);

        row["monoMs"] = json!(1250);
        row["wallMs"] = json!(1250);
        let due = command(&row, "tick");
        assert_eq!(due["intents"][0]["body"], "第1报 , 情報");
        assert_eq!(due["intents"][0]["opaque"], 7);
        row["ticket"] = due["intents"][0]["ticket"].clone();
        row["monoMs"] = json!(1300);
        row["wallMs"] = json!(1300);
        command(&row, "completed");

        row["settings"]["update"] = json!(true);
        row["isUpdate"] = json!(false);
        row["current"] = json!(false);
        row["dedupe"] = json!("evt|1:stale");
        assert_eq!(command(&row, "event")["dedupeCount"], 1);

        row["current"] = json!(true);
        row["dedupe"] = json!("evt|1:first");
        row["body"] = json!("again");
        row["delayMs"] = json!(1150);
        row["wallMs"] = json!(4099);
        row["monoMs"] = json!(5000);
        assert_eq!(command(&row, "event")["dedupeCount"], 1);
        row["wallMs"] = json!(4100);
        row["monoMs"] = json!(5001);
        let again = command(&row, "event");
        assert_eq!(again["dedupeCount"], 1);
        assert_eq!(again["deadline"], 6151);
        row["monoMs"] = json!(6151);
        row["wallMs"] = json!(6151);
        let again_speak = command(&row, "tick");
        assert_eq!(again_speak["intents"][0]["body"], "again");
        row["ticket"] = again_speak["intents"][0]["ticket"].clone();
        command(&row, "completed");

        row["dedupe"] = json!("evt|2:first");
        row["key"] = json!("evt|2");
        row["body"] = json!("discard me");
        row["delayMs"] = json!(50);
        row["monoMs"] = json!(6200);
        row["wallMs"] = json!(6200);
        let queued = command(&row, "event");
        assert_eq!(queued["deadline"], 6250);
        assert_eq!(queued["liveOpaque"], json!([7]));
        let discarded = command(&row, "discard-ordinary");
        assert_eq!(discarded["deadline"], Value::Null);
        assert_eq!(discarded["liveOpaque"], json!([]));
        row["monoMs"] = json!(6300);
        row["wallMs"] = json!(6300);
        assert!(command(&row, "tick")["intents"]
            .as_array()
            .unwrap()
            .is_empty());
        command(&row, "close");
    }

    #[test]
    fn jma_ordinary_information_wording_gate_delay_and_raw_report_keys() {
        let id = queue_process(&Value::Null, "open").unwrap()["id"].clone();
        let mut row = json!({
            "id": id, "monoMs": 100, "wallMs": 100,
            "settings": {"enabled": true, "event": false, "update": false, "countdown": false},
            "key": "jma|ordinary", "first": true,
            "source": "jmaEqlist", "title": "震度速報",
            "report": " 第1報 ", "hypocenter": "東京湾", "magnitude": 4.2,
            "depth": 10.0, "maxIntensity": "4", "useShindo": true,
            "isJmaLpgm": false, "isCanceled": false, "warnArea": "",
        });
        let command = |row: &Value, op| queue_process(row, op).unwrap();
        let disabled = command(&row, "jma-ordinary-information");
        assert_eq!(disabled["dedupeCount"], 0);
        assert_eq!(disabled["deadline"], Value::Null);
        assert!(disabled["intents"].as_array().unwrap().is_empty());
        row["settings"]["event"] = json!(true);
        let first = command(&row, "jma-ordinary-information");
        assert_eq!(first["deadline"], 1350);
        assert_eq!(first["dedupeCount"], 1);
        assert!(first["intents"].as_array().unwrap().is_empty());
        row["monoMs"] = json!(200);
        row["wallMs"] = json!(200);
        row["maxIntensity"] = json!("5-");
        let duplicate = command(&row, "jma-ordinary-information");
        assert_eq!(duplicate["dedupeCount"], 1);
        assert_eq!(duplicate["deadline"], 1350);
        row["monoMs"] = json!(1349);
        assert!(command(&row, "tick")["intents"]
            .as_array()
            .unwrap()
            .is_empty());
        row["monoMs"] = json!(1350);
        let speak = command(&row, "tick");
        assert_eq!(
            speak["intents"][0]["body"],
            "震度速报，东京湾，震级4.2，最大震度4，深度10公里。日本气象厅。"
        );
        row["ticket"] = speak["intents"][0]["ticket"].clone();
        command(&row, "completed");
        // A legacy `event` call uses `{key}:{phase}[_{rawReport}]` and the
        // shared event_speech adds one `event:` prefix; the ordinary op must
        // reserve that same single-prefix key so the two paths suppress each
        // other within the 4 s window.
        let legacy_first = json!({
            "id": id.clone(), "monoMs": 1350, "wallMs": 1350,
            "settings": {"enabled": true, "event": true, "update": true, "countdown": false},
            "key": "jma|ordinary", "dedupe": "jma|ordinary:first_第1報",
            "body": "legacy duplicate", "isUpdate": false, "current": true,
            "delayMs": 10,
        });
        let legacy_first = command(&legacy_first, "event");
        assert_eq!(legacy_first["dedupeCount"], 1);
        assert!(legacy_first["intents"].as_array().unwrap().is_empty());
        row["first"] = json!(false);
        row["report"] = json!("第2報");
        row["monoMs"] = json!(1400);
        row["wallMs"] = json!(1400);
        let blocked = command(&row, "jma-ordinary-information");
        assert_eq!(blocked["dedupeCount"], 1);
        assert_eq!(blocked["deadline"], Value::Null);
        row["settings"]["update"] = json!(true);
        let update = command(&row, "jma-ordinary-information");
        assert_eq!(update["deadline"], 2650);
        assert_eq!(update["dedupeCount"], 2);
        row["monoMs"] = json!(2650);
        row["wallMs"] = json!(2650);
        let update_speak = command(&row, "tick");
        assert_eq!(
            update_speak["intents"][0]["body"],
            "震度速报更新，东京湾，震级4.2，最大震度5弱，深度10公里。日本气象厅。"
        );
        row["ticket"] = update_speak["intents"][0]["ticket"].clone();
        command(&row, "completed");
        // Same raw report number on the legacy `event` path shares the
        // update dedupe key instead of creating a second `event:event:` key.
        let legacy_update = json!({
            "id": id.clone(), "monoMs": 2700, "wallMs": 2700,
            "settings": {"enabled": true, "event": true, "update": true, "countdown": false},
            "key": "jma|ordinary", "dedupe": "jma|ordinary:update_第2報",
            "body": "legacy update duplicate", "isUpdate": true, "current": true,
            "delayMs": 10,
        });
        let legacy_update = command(&legacy_update, "event");
        assert_eq!(legacy_update["dedupeCount"], 2);
        assert!(legacy_update["intents"].as_array().unwrap().is_empty());
        row["monoMs"] = json!(2700);
        row["wallMs"] = json!(2700);
        let same_update = command(&row, "jma-ordinary-information");
        assert_eq!(same_update["dedupeCount"], 2);
        assert_eq!(same_update["deadline"], Value::Null);
        row["report"] = json!("第3報");
        row["monoMs"] = json!(2800);
        row["wallMs"] = json!(2800);
        let new_update = command(&row, "jma-ordinary-information");
        assert_eq!(new_update["deadline"], 4050);
        assert_eq!(new_update["dedupeCount"], 3);
        row["monoMs"] = json!(4050);
        row["wallMs"] = json!(4050);
        row["ticket"] = command(&row, "tick")["intents"][0]["ticket"].clone();
        command(&row, "completed");
        row["report"] = json!("");
        row["isJmaLpgm"] = json!(true);
        row["title"] = json!("長周期地震動に関する情報");
        row["monoMs"] = json!(5000);
        row["wallMs"] = json!(5000);
        let lpgm = command(&row, "jma-ordinary-information");
        assert_eq!(lpgm["dedupeCount"], 4);
        row["monoMs"] = json!(6250);
        row["wallMs"] = json!(6250);
        let lpgm_speak = command(&row, "tick");
        assert_eq!(
            lpgm_speak["intents"][0]["body"],
            "长周期地震动情报更新，东京湾，震级4.2，最大震度5弱，深度10公里。日本气象厅。"
        );
        let mut missing = row.clone();
        missing.as_object_mut().unwrap().remove("report");
        assert!(queue_process(&missing, "jma-ordinary-information").is_err());
        row["source"] = json!("usgsEqlist");
        assert!(queue_process(&row, "jma-ordinary-information").is_err());
        command(&row, "close");
    }

    #[test]
    fn jma_lpgm_information_preserves_both_source_entries_and_gate() {
        let id = queue_process(&Value::Null, "open").unwrap()["id"].clone();
        let command = |row: &Value, op| queue_process(row, op).unwrap();
        let mut eq = json!({
            "id": id, "monoMs": 100, "wallMs": 100,
            "settings": {"enabled": true, "event": false, "update": false, "countdown": false},
            "key": "jmaEqlist|lpgm", "first": true,
            "source": "jmaEqlist", "isJmaLpgm": true,
            "title": "長周期地震動に関する情報", "report": "第1報",
            "hypocenter": "日向灘", "magnitude": 4.8, "depth": 30.0,
            "maxIntensity": "3", "useShindo": true,
            "isCanceled": false, "warnArea": "",
        });
        let disabled = command(&eq, "jma-lpgm-information");
        assert_eq!(disabled["dedupeCount"], 0);
        assert_eq!(disabled["deadline"], Value::Null);
        assert!(disabled["intents"].as_array().unwrap().is_empty());
        eq["settings"]["event"] = json!(true);
        let first = command(&eq, "jma-lpgm-information");
        assert_eq!(first["deadline"], 1350);
        assert_eq!(first["dedupeCount"], 1);
        eq["monoMs"] = json!(200);
        eq["wallMs"] = json!(200);
        eq["maxIntensity"] = json!("4");
        let duplicate = command(&eq, "jma-lpgm-information");
        assert_eq!(duplicate["dedupeCount"], 1);
        assert_eq!(duplicate["deadline"], 1350);
        eq["monoMs"] = json!(1349);
        assert!(command(&eq, "tick")["intents"]
            .as_array()
            .unwrap()
            .is_empty());
        eq["monoMs"] = json!(1350);
        eq["wallMs"] = json!(1350);
        let speak = command(&eq, "tick");
        assert_eq!(
            speak["intents"][0]["body"],
            "长周期地震动情报，日向滩，震级4.8，最大震度3，深度30公里。日本气象厅。"
        );
        eq["ticket"] = speak["intents"][0]["ticket"].clone();
        command(&eq, "completed");
        eq["first"] = json!(false);
        eq["report"] = json!("第2報");
        eq["monoMs"] = json!(1400);
        eq["wallMs"] = json!(1400);
        let blocked = command(&eq, "jma-lpgm-information");
        assert_eq!(blocked["dedupeCount"], 1);
        assert_eq!(blocked["deadline"], Value::Null);
        eq["settings"]["update"] = json!(true);
        let update = command(&eq, "jma-lpgm-information");
        assert_eq!(update["deadline"], 2650);
        assert_eq!(update["dedupeCount"], 2);
        eq["monoMs"] = json!(2650);
        eq["wallMs"] = json!(2650);
        let update_speak = command(&eq, "tick");
        assert_eq!(
            update_speak["intents"][0]["body"],
            "长周期地震动情报更新，日向滩，震级4.8，最大震度4，深度30公里。日本气象厅。"
        );
        eq["ticket"] = update_speak["intents"][0]["ticket"].clone();
        command(&eq, "completed");

        // Standalone jmaLpgm source keeps its own label, raw place name,
        // visible report serial and non-shindo intensity wording.
        let mut src = json!({
            "id": id, "monoMs": 5000, "wallMs": 5000,
            "settings": {"enabled": true, "event": true, "update": true, "countdown": false},
            "key": "jmaLpgm|source", "first": true,
            "source": "jmaLpgm", "isJmaLpgm": true,
            "title": "長周期地震動に関する観測情報", "report": "第1报",
            "hypocenter": "日向灘", "magnitude": 4.8, "depth": 30.0,
            "maxIntensity": "3", "useShindo": false,
            "isCanceled": false, "warnArea": "",
        });
        let src_first = command(&src, "jma-lpgm-information");
        assert_eq!(src_first["deadline"], 6250);
        src["monoMs"] = json!(6250);
        src["wallMs"] = json!(6250);
        let src_speak = command(&src, "tick");
        assert_eq!(
            src_speak["intents"][0]["body"],
            "长周期地震动情报，日向灘，震级4.8，最大烈度3，深度30公里。jmaLpgm，第1报。"
        );
        src["ticket"] = src_speak["intents"][0]["ticket"].clone();
        command(&src, "completed");
        src["isCanceled"] = json!(true);
        src["first"] = json!(false);
        src["report"] = json!("第2报");
        src["monoMs"] = json!(7000);
        src["wallMs"] = json!(7000);
        let cancel = command(&src, "jma-lpgm-information");
        assert_eq!(cancel["deadline"], 8250);
        src["monoMs"] = json!(8250);
        src["wallMs"] = json!(8250);
        assert_eq!(
            command(&src, "tick")["intents"][0]["body"],
            "jmaLpgm，地震信息已取消。"
        );

        let mut bad = eq.clone();
        bad["source"] = json!("jmaEqlist");
        bad["isJmaLpgm"] = json!(false);
        assert!(queue_process(&bad, "jma-lpgm-information").is_err());
        bad["source"] = json!("usgsEqlist");
        bad["isJmaLpgm"] = json!(true);
        assert!(queue_process(&bad, "jma-lpgm-information").is_err());
        bad["source"] = json!("jmaEqlist");
        bad["title"] = json!("遠地噴火に関する情報");
        assert!(queue_process(&bad, "jma-lpgm-information").is_err());
        bad["title"] = json!("長周期地震動に関する情報");
        bad["volcano"] = json!({"displayLocation": "桜島"});
        assert!(queue_process(&bad, "jma-lpgm-information").is_err());
        command(&src, "close");
    }

    #[test]
    fn event_gate_is_side_effect_free_and_matches_event_speech_gate() {
        let id = queue_process(&Value::Null, "open").unwrap()["id"].clone();
        let mut row = json!({
            "id": id, "monoMs": 100, "wallMs": 100,
            "settings": {"enabled": true, "event": false, "update": true, "countdown": false},
            "key": "evt|gate", "opaque": 9,
            "body": "  第1报 | 情報 ", "isUpdate": false,
        });
        let command = |row: &Value, op| queue_process(row, op).unwrap();
        assert_eq!(command(&row, "event-gate")["open"], false);

        row["settings"]["event"] = json!(true);
        row["isUpdate"] = json!(true);
        row["settings"]["update"] = json!(false);
        assert_eq!(command(&row, "event-gate")["open"], false);

        row["isUpdate"] = json!(false);
        row["body"] = json!(" \n\t ");
        assert_eq!(command(&row, "event-gate")["open"], false);

        row["settings"]["enabled"] = json!(false);
        row["body"] = json!("valid");
        assert_eq!(command(&row, "event-gate")["open"], false);

        row["settings"]["enabled"] = json!(true);
        for _ in 0..2 {
            assert_eq!(command(&row, "event-gate")["open"], true);
        }
        // Gate probes never reserve a ticket, dedupe key or queue slot.
        let state = command(&row, "tick");
        assert_eq!(state["dedupeCount"], 0);
        assert_eq!(state["deadline"], Value::Null);
        assert_eq!(state["liveOpaque"], json!([]));
        assert_eq!(state["busy"], false);

        // The host resolves current only after the gate; a stale callback
        // still must not consume dedupe or enqueue.
        row["dedupe"] = json!("evt|gate:stale");
        row["current"] = json!(false);
        let stale = command(&row, "event");
        assert_eq!(stale["dedupeCount"], 0);
        assert_eq!(stale["deadline"], Value::Null);
        assert_eq!(stale["liveOpaque"], json!([]));
        assert_eq!(stale["busy"], false);

        row["current"] = json!(true);
        row["body"] = json!("  第1报 | 情報 ");
        row["dedupe"] = json!("evt|gate:first");
        row["delayMs"] = json!(0);
        let queued = command(&row, "event");
        assert_eq!(queued["dedupeCount"], 1);
        assert_eq!(queued["liveOpaque"], json!([9]));
        assert_eq!(queued["intents"][0]["body"], "第1报 , 情報");
        assert_eq!(queued["intents"][0]["opaque"], 9);
        command(&row, "close");
    }

    #[test]
    fn android_information_gate_current_legacy_keys_and_discard() {
        let id = queue_process(&Value::Null, "open").unwrap()["id"].clone();
        let mut row = json!({
            "id": id, "monoMs": 100, "wallMs": 100,
            "settings": {"enabled": true, "event": false, "update": true, "countdown": false},
            "key": "evt|usgs", "first": true, "source": "usgsEqlist",
            "title": "", "report": "第1報", "hypocenter": "Alaska",
            "magnitude": 4.2, "depth": 15.0, "maxIntensity": "4",
            "useShindo": true, "isJmaLpgm": false, "isCanceled": false,
            "warnArea": "", "eventKey": null, "opaque": null, "current": true,
        });
        let command = |row: &Value, op| queue_process(row, op).unwrap();
        assert_eq!(command(&row, "android-information-gate")["open"], false);
        let blocked = command(&row, "android-information");
        assert_eq!(blocked["dedupeCount"], 0);
        assert_eq!(blocked["deadline"], Value::Null);
        assert_eq!(blocked["busy"], false);

        row["settings"]["event"] = json!(true);
        for _ in 0..2 {
            assert_eq!(command(&row, "android-information-gate")["open"], true);
        }
        let probe = command(&row, "tick");
        assert_eq!(probe["dedupeCount"], 0);
        assert_eq!(probe["deadline"], Value::Null);
        assert_eq!(probe["busy"], false);

        let first = command(&row, "android-information");
        assert_eq!(first["deadline"], 1350);
        assert_eq!(first["dedupeCount"], 1);
        assert!(first["intents"].as_array().unwrap().is_empty());
        // The legacy speakEvent path uses the same `event:` single-prefix key
        // and must suppress the duplicate within the 4 s window.
        let legacy = json!({
            "id": id.clone(), "monoMs": 150, "wallMs": 150,
            "settings": {"enabled": true, "event": true, "update": true, "countdown": false},
            "key": "evt|usgs", "dedupe": "evt|usgs:first_第1報",
            "body": "legacy duplicate", "isUpdate": false, "current": true,
            "delayMs": 1250,
        });
        let suppressed = command(&legacy, "event");
        assert_eq!(suppressed["dedupeCount"], 1);
        assert_eq!(suppressed["deadline"], 1350);
        row["monoMs"] = json!(1349);
        assert!(command(&row, "tick")["intents"]
            .as_array()
            .unwrap()
            .is_empty());
        row["monoMs"] = json!(1350);
        let speak = command(&row, "tick");
        assert_eq!(
            speak["intents"][0]["body"],
            "地震信息，Alaska，震级4.2，最大震度4，深度15公里。美国地质调查局，第1报。"
        );
        row["ticket"] = speak["intents"][0]["ticket"].clone();
        command(&row, "completed");

        // Update is gated by the shared update switch.
        row["first"] = json!(false);
        row["report"] = json!("第2報");
        row["settings"]["update"] = json!(false);
        row["monoMs"] = json!(1500);
        row["wallMs"] = json!(1500);
        assert_eq!(command(&row, "android-information-gate")["open"], false);
        let gated_update = command(&row, "android-information");
        assert_eq!(gated_update["dedupeCount"], 1);
        assert_eq!(gated_update["deadline"], Value::Null);
        row["settings"]["update"] = json!(true);

        // EMSC carries the host event key and validity result after the gate.
        let mut emsc = json!({
            "id": id, "monoMs": 3000, "wallMs": 3000,
            "settings": {"enabled": true, "event": true, "update": true, "countdown": false},
            "key": "evt|emsc", "first": true, "source": "emsc",
            "title": "", "report": "第1報", "hypocenter": "Greece",
            "magnitude": 4.2, "depth": 15.0, "maxIntensity": "4",
            "useShindo": true, "isJmaLpgm": false, "isCanceled": false,
            "warnArea": "", "eventKey": "evt|emsc", "opaque": 42, "current": false,
        });
        let stale = command(&emsc, "android-information");
        assert_eq!(stale["dedupeCount"], 1);
        assert_eq!(stale["deadline"], Value::Null);
        assert_eq!(stale["liveOpaque"], json!([]));
        emsc["current"] = json!(true);
        let queued = command(&emsc, "android-information");
        assert_eq!(queued["dedupeCount"], 2);
        assert_eq!(queued["deadline"], 4250);
        assert_eq!(queued["liveOpaque"], json!([42]));
        emsc["monoMs"] = json!(4250);
        emsc["wallMs"] = json!(4250);
        let speak = command(&emsc, "tick");
        assert_eq!(speak["intents"][0]["opaque"], 42);
        assert_eq!(
            speak["intents"][0]["body"],
            "地震信息，Greece，震级4.2，最大震度4，深度15公里。欧洲地中海地震中心，第1报。"
        );
        emsc["ticket"] = speak["intents"][0]["ticket"].clone();
        command(&emsc, "completed");

        // discard-ordinary drops pending/active jobs by the host event key.
        let mut queued_row = emsc.clone();
        queued_row["key"] = json!("evt|emsc2");
        queued_row["eventKey"] = json!("evt|emsc2");
        queued_row["first"] = json!(true);
        queued_row["report"] = json!("第2報");
        queued_row["monoMs"] = json!(5000);
        queued_row["wallMs"] = json!(5000);
        queued_row["opaque"] = json!(43);
        let queued2 = command(&queued_row, "android-information");
        assert_eq!(queued2["liveOpaque"], json!([43]));
        let mut discard = queued_row.clone();
        discard["key"] = json!("evt|emsc2");
        let discarded = command(&discard, "discard-ordinary");
        assert_eq!(discarded["liveOpaque"], json!([]));
        assert_eq!(discarded["deadline"], Value::Null);

        let mut missing = row.clone();
        missing.as_object_mut().unwrap().remove("first");
        assert!(queue_process(&missing, "android-information").is_err());
        assert!(queue_process(&missing, "android-information-gate").is_err());
        command(&row, "close");
    }

    #[test]
    fn announce_android_text_uses_owner_kinds_and_volcano_phase() {
        let id = process(&json!({"op": "open"})).unwrap()["id"].as_u64().unwrap();
        let request = |key: &str, first: bool, canceled: bool, report: &str, volcano: Option<&str>| {
            json!({
                "op": "announce-android-text", "id": id, "key": key,
                "event": {
                    "isEew": true, "isCanceled": canceled, "isFinal": false,
                    "reportNumText": report, "warnArea": "", "$replaySessionId": null,
                },
                "intensity": "5弱", "class": "yellow", "warn": false, "first": first,
                "androidText": {
                    "source": "jmaEew", "hypocenter": "日向灘",
                    "magnitude": 5.1, "maxIntensity": "5弱",
                    "useShindo": true, "intensity": "5弱", "isWarn": false,
                    "volcano": volcano.map(|loc| json!({"displayLocation": loc})),
                },
            })
        };
        let first = process(&request("eew|jma", true, false, "第1報", None)).unwrap();
        assert_eq!(first["kind"], "first");
        assert_eq!(first["dedupe"], "eew|jma:first_第1報");
        assert_eq!(
            first["body"],
            "紧急地震速报，日向滩，震级5.1，预计最大震度5弱。日本气象厅，第1报。"
        );
        let update = process(&request("eew|jma", false, false, "第2報", None)).unwrap();
        assert_eq!(update["kind"], "update");
        assert_eq!(update["dedupe"], "eew|jma:update_第2報");
        let unchanged = process(&request("eew|jma", false, false, "第2報", None));
        assert_eq!(unchanged.unwrap(), Value::Null);
        let canceled = process(&request("eew|jma", false, true, "第3報", None)).unwrap();
        assert_eq!(canceled["kind"], "cancel");
        assert_eq!(canceled["body"], "日本气象厅，紧急地震速报已取消。");

        // Volcano wording uses the owner-resolved kind phase; the stored
        // snapshot uses the legacy provider's cancel/update phase input.
        let volcano_first = process(&request("eew|volcano", true, false, "第1報", Some("桜島"))).unwrap();
        assert_eq!(volcano_first["kind"], "first");
        assert_eq!(volcano_first["body"], "日本气象厅，发布火山情报。桜島。");
        let volcano_update =
            process(&request("eew|volcano", false, false, "第2報", Some("桜島"))).unwrap();
        assert_eq!(volcano_update["kind"], "update");
        assert_eq!(volcano_update["body"], "日本气象厅，更新火山情报。桜島。");
        let volcano_cancel =
            process(&request("eew|volcano", false, true, "第3報", Some("桜島"))).unwrap();
        assert_eq!(volcano_cancel["kind"], "cancel");
        assert_eq!(volcano_cancel["body"], "日本气象厅，已取消火山情报。桜島。");
        // First volcano snapshot is stored with legacy phaseInput `update`, so
        // a same-report update compares equal to it and is suppressed.
        let volcano2_first =
            process(&request("eew|volcano2", true, false, "第1報", Some("桜島"))).unwrap();
        assert_eq!(volcano2_first["body"], "日本气象厅，发布火山情报。桜島。");
        let volcano2_same =
            process(&request("eew|volcano2", false, false, "第1報", Some("桜島"))).unwrap();
        assert_eq!(volcano2_same, Value::Null);
        process(&json!({"op": "dispose", "id": id})).unwrap();
    }
}
