use super::*;
use serde_json::json;

const READY: BackendState = BackendState {
    initialized: true,
    supports_notifications: true,
};
const FOREGROUND_ALL: ForegroundSettings = ForegroundSettings {
    game_mode: false,
    eew: true,
    eew_warn: true,
    information: true,
};
const BACKGROUND_ALL: BackgroundSettings = BackgroundSettings {
    enabled: true,
    eew: true,
    information: true,
    mode: BackgroundMode::All,
};

fn report(event: Value, warn: bool, update: bool) -> Report {
    Report {
        event: Arc::new(event),
        effective_warn: warn,
        is_update: update,
    }
}

#[test]
fn verified_dart_foreground_and_background_endpoint_matrix() {
    let oracle: Value = serde_json::from_str(include_str!(
        "../../../../test/fixtures/system_notification_dart_oracle.json"
    ))
    .unwrap();
    let original: Value = serde_json::from_str(include_str!(
        "../../../../test/fixtures/accepted_event_buffer_whews_parity.json"
    ))
    .unwrap();
    let source = original["atRestore"][0].clone();

    let front = oracle["foreground"].as_array().unwrap();
    let back = oracle["backgroundFacade"].as_array().unwrap();
    assert_eq!((front.len(), back.len()), (12, 10));
    for (index, row) in front.iter().enumerate() {
        let front = ForegroundSettings {
            game_mode: b(row, "game"),
            eew: b(row, "baseEnabled"),
            eew_warn: b(row, "warnEnabled"),
            information: b(row, "reportEnabled"),
        };
        let mut frame = source.clone();
        for (field, key) in [
            ("isEew", "isEew"),
            ("isSnapshot", "snapshot"),
            ("isCanceled", "canceled"),
            ("isWarn", "warn"),
        ] {
            frame[field] = row[key].clone();
        }
        if b(row, "replay") {
            frame["$replaySessionId"] = json!("isolated-replay");
        }
        let input = report(frame, b(row, "warn"), b(row, "update"));
        let preserved = input.event.clone();
        let kind = input.kind();
        let result = from_ui(
            UiAction::Effects,
            input,
            UiState {
                in_background: false,
                supports_background_handling: false,
                hosted_notifications_ready: false,
                front,
                back: None,
                backend: READY,
            },
            0.0,
        );
        assert_eq!(
            usize::from(result.is_some()),
            row["posts"].as_array().unwrap().len(),
            "foreground {index}"
        );
        if let Some(result) = result {
            assert_eq!(result.route, DeliveryRoute::Foreground);
            assert_eq!(result.kind, kind);
            assert!(Arc::ptr_eq(&preserved, &result.event));
        }
    }

    for (index, row) in back.iter().enumerate() {
        let mode = match s(row, "mode") {
            "allEew" => BackgroundMode::All,
            "localIntensity" => BackgroundMode::LocalIntensity(5.0),
            "selectedAgencies" => {
                let name = if b(row, "includeSource") {
                    s(&source, "source")
                } else {
                    "kmaEew"
                };
                BackgroundMode::SelectedAgencies(HashSet::from([name.to_owned()]))
            }
            _ => unreachable!(),
        };
        let settings = BackgroundSettings {
            enabled: b(row, "enabled"),
            eew: b(row, "allowEew"),
            information: b(row, "allowReport"),
            mode,
        };
        let mut frame = source.clone();
        frame["isEew"] = row["isEew"].clone();
        let sample = report(frame, false, false);
        let intensity = row["local"].as_f64().unwrap_or(f64::NEG_INFINITY);
        // Compare specifically the facade's original admission rules. Windows
        // fake invocation is only a backend stand-in; Windows has no UI fallback.
        assert_eq!(
            usize::from(background_allowed(&sample, Some(&settings), intensity)),
            row["posts"].as_array().unwrap().len(),
            "back facade {index}"
        );
    }
    let mobile = oracle["androidFrames"].as_array().unwrap();
    assert_eq!(
        mobile
            .iter()
            .map(|row| b(row, "canceled"))
            .collect::<Vec<_>>(),
        [false, true]
    );
}

#[test]
fn android_hosted_scheduler_matches_exact_dart_excerpt_order() {
    let oracle: Value = serde_json::from_str(include_str!(
        "../../../../test/fixtures/hosted_notification_timing_dart_oracle.json"
    ))
    .unwrap();
    let mut visible = false;
    let mut engine = HostedPolicy::default();
    let mut posts = Vec::new();
    let mut record = |result: HostedAttempt, at, visible| {
        if let Some(intent) = result.finish(visible, true, READY, Some(&BACKGROUND_ALL), 0.0) {
            assert_eq!(intent.route, DeliveryRoute::HostedBackground);
            posts.push(json!({"at":at,"label":s(&intent.event,"reportNumText")}));
        }
    };
    for row in oracle["ops"].as_array().unwrap() {
        let at = row["at"].as_i64().unwrap();
        while let Some(next) = engine.next_deadline().filter(|v| *v <= at) {
            for item in engine.advance(next, visible) {
                record(item, next, visible);
            }
        }
        if let Some(v) = row["visible"].as_bool() {
            visible = v;
            continue;
        }
        let frame = json!({
            "source":oracle["source"],"eventId":row["id"],"reportNumText":row["label"],
            "isEew":row["isEew"],"isWarn":row["warn"],"isFinal":row["final"],
            "isCanceled":row["canceled"],"isSnapshot":row["snapshot"],"isHistory":row["history"],
            "$replaySessionId": if b(row,"replay") { Some("isolated-replay") } else { None },
        });
        if let Some(item) =
            engine.accept(report(frame, b(row, "warn"), b(row, "update")), at, visible)
        {
            record(item, at, visible);
        }
    }
    while let Some(next) = engine.next_deadline() {
        for item in engine.advance(next, visible) {
            record(item, next, visible);
        }
    }
    assert_eq!(posts, oracle["posts"].as_array().unwrap().as_slice());
}

#[test]
fn ui_fallback_not_ready_checks_separate_background_policy_and_skips_info_updates() {
    let route = |action, eew, update, ready, supports, active, initialized| {
        let input = report(
            json!({"source":"jmaEew","eventId":"original","isEew":eew}),
            false,
            update,
        );
        from_ui(
            action,
            input,
            UiState {
                in_background: active,
                supports_background_handling: supports,
                hosted_notifications_ready: ready,
                front: ForegroundSettings {
                    game_mode: true,
                    ..FOREGROUND_ALL
                },
                back: Some(&BACKGROUND_ALL),
                backend: BackendState {
                    initialized,
                    ..READY
                },
            },
            0.0,
        )
    };
    assert!(route(UiAction::Effects, true, true, true, true, true, true).is_none());
    assert!(route(UiAction::Effects, true, true, false, false, true, true).is_none());
    assert!(route(UiAction::Effects, true, true, false, true, true, false).is_none());
    assert!(route(UiAction::Effects, false, true, false, true, true, true).is_none());
    assert!(route(UiAction::Effects, false, false, false, true, true, true).is_some());
    assert_eq!(
        route(UiAction::Effects, true, true, false, true, true, true)
            .unwrap()
            .route,
        DeliveryRoute::UiBackgroundFallback
    );
    // Frontend game mode must not disable separate background delivery.
    assert!(route(UiAction::Effects, true, false, false, true, false, true).is_none());
    for action in [
        UiAction::CachedRestore,
        UiAction::ReplayPresentation,
        UiAction::AcceptedOnly,
    ] {
        assert!(route(action, true, false, false, true, true, true).is_none());
    }
}

#[test]
fn hosted_after_initialization_rechecks_visibility_and_latest_threshold() {
    let mut engine = HostedPolicy::default();
    let frame = || {
        report(
            json!({"source":"kmaEew","eventId":"A","isEew":true,"isCanceled":true}),
            true,
            true,
        )
    };
    let input = engine.accept(frame(), 0, false).unwrap();
    assert!(input
        .finish(true, true, READY, Some(&BACKGROUND_ALL), 6.0)
        .is_none());
    let input = engine.accept(frame(), 1, false).unwrap();
    assert!(input
        .finish(false, false, READY, Some(&BACKGROUND_ALL), 6.0)
        .is_none());
    let local = BackgroundSettings {
        mode: BackgroundMode::LocalIntensity(5.0),
        ..BACKGROUND_ALL
    };
    let input = engine.accept(frame(), 2, false).unwrap();
    assert!(input
        .finish(false, true, READY, Some(&local), f64::NEG_INFINITY)
        .is_none());
    let input = engine.accept(frame(), 3, false).unwrap();
    let delivered = input.finish(false, true, READY, Some(&local), 5.0).unwrap();
    assert_eq!(delivered.kind, NoticeKind::Eew);
    assert_eq!(delivered.route, DeliveryRoute::HostedBackground);
    assert!(b(&delivered.event, "isCanceled")); // A new notice, not remove old.
    assert!(engine.accept(frame(), 4, true).is_none());
}

#[test]
fn hosted_warning_memory_is_fifo_not_lru_and_stop_cancels_pending_timers() {
    let mut engine = HostedPolicy::default();
    let frame = |id: i32, update| {
        report(
            json!({"source":"jmaEew","eventId":id.to_string(),"isEew":true}),
            true,
            update,
        )
    };
    for id in 0..100 {
        assert!(engine.accept(frame(id, false), 0, false).is_some());
    }
    // An update to the first entry does not move its insertion order.
    assert!(engine.accept(frame(0, true), 1, false).is_none());
    assert!(engine.accept(frame(100, false), 2, false).is_some());
    assert!(engine.accept(frame(0, true), 3, false).is_some()); // forgotten -> new warn upgrade
    assert!(engine.accept(frame(100, true), 5, false).is_none());
    assert_eq!(engine.next_deadline(), Some(305));
    engine.stop();
    assert!(engine.advance(305, false).is_empty());
    assert_eq!(engine.next_deadline(), None);
}
