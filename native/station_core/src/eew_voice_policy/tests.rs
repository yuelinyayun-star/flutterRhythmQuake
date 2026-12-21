use super::*;
use serde_json::json;

fn clock(ms: i64) -> SpeechClock {
    SpeechClock {
        wall_ms: ms,
        monotonic_ms: ms,
    }
}

const ON: SpeechSettings = SpeechSettings {
    enabled: true,
    event_enabled: true,
    update_enabled: true,
    countdown_enabled: true,
};

fn report(kind: SpeechKind, key: &str, version: &str, text: &str) -> SpeechRequest {
    SpeechRequest {
        kind,
        key: key.into(),
        dedupe_key: format!("{key}:{version}"),
        body: text.into(),
    }
}

fn spoken(mut intents: Vec<PlaybackIntent>, expected: &str) -> u64 {
    assert_eq!(intents.len(), 1, "{intents:?}");
    let PlaybackIntent::Speak { ticket, body, .. } = intents.remove(0) else {
        panic!("expected an audible intent, not a stop")
    };
    assert_eq!(body, expected);
    ticket
}

#[test]
fn grow_severity_keep_final_and_cancel_and_dedup_only_equal_updates() {
    let mut p = EewVoicePolicy::default();
    let mut event = json!({"isEew":true,"reportNumText":" 第2报 ","warnArea":"[]"});
    let decide = |p: &mut EewVoicePolicy, event: &Value, warning, class, body, is_first| {
        p.announce(Report {
            event,
            key: "jma|a",
            intensity: "5-",
            class,
            warning,
            body,
            is_first,
        })
    };
    let r = decide(&mut p, &event, false, "gray", "initial", true).unwrap();
    assert_eq!(r.kind, SpeechKind::First);
    assert_eq!(r.dedupe_key, "jma|a:first_第2报");
    assert!(decide(&mut p, &event, false, "gray", "initial", false).is_none());
    assert_eq!(
        decide(&mut p, &event, false, "yellow", "initial", false)
            .unwrap()
            .kind,
        SpeechKind::Caution
    );
    event["warnArea"] = json!(r#"[{"name":"A"},{"area":"B"}]"#);
    assert_eq!(
        decide(&mut p, &event, true, "red", "warning", false)
            .unwrap()
            .kind,
        SpeechKind::Warn
    );
    event["warnArea"] = json!(r#"[{"name":"B"},{"name":"A"},{"name":"A"}]"#);
    assert!(decide(&mut p, &event, true, "red", "warning", false).is_none());
    event["isFinal"] = json!(true);
    assert_eq!(
        decide(&mut p, &event, true, "red", "final", false)
            .unwrap()
            .kind,
        SpeechKind::Final
    );
    event["isCanceled"] = json!(true);
    let r = decide(&mut p, &event, true, "red", "canceled", false).unwrap();
    assert_eq!(r.kind, SpeechKind::Cancel);
    assert_eq!(r.dedupe_key, "jma|a:cancel_第2报");

    event["$replaySessionId"] = json!("offline-test");
    let r = decide(&mut p, &event, true, "red", "replay canceled", false).unwrap();
    assert_eq!(r.key, "jma|a|replay:offline-test");
    p.forget_report(&event, "jma|a");
    event["isCanceled"] = json!(false);
    event["isFinal"] = json!(false);
    assert_eq!(
        decide(&mut p, &event, true, "red", "warn replay", false)
            .unwrap()
            .kind,
        SpeechKind::Warn
    );
}

#[test]
fn dart_order_cancel_then_other_first_and_countdown_cannot_overtake() {
    let mut q = SpeechQueue::default();
    let blocker = spoken(
        q.report(
            report(SpeechKind::First, "blocker", "first", "blocker"),
            0,
            clock(0),
            ON,
        ),
        "blocker",
    );
    for (kind, key, version, text) in [
        (SpeechKind::Update, "A", "up", "A update"),
        (SpeechKind::First, "B", "first", "B first"),
        (SpeechKind::Warn, "A", "warn", "A warn"),
        (SpeechKind::Cancel, "A", "cancel", "A cancel"),
    ] {
        assert!(q
            .report(report(kind, key, version, text), 0, clock(0), ON)
            .is_empty());
    }
    assert!(q
        .countdown(Countdown::Seconds("A".into(), 5), clock(1), ON)
        .is_empty());
    assert!(q
        .countdown(Countdown::Arrival("A".into()), clock(2), ON)
        .is_empty());
    let canceled = spoken(q.completed(blocker, clock(3), ON), "A cancel");
    let first = spoken(q.completed(canceled, clock(4), ON), "B first");
    assert!(q.completed(first, clock(5), ON).is_empty());
}

#[test]
fn idle_no_deadline_burst_latest_and_delay_replacement_follow_dart() {
    let mut q = SpeechQueue::default();
    assert_eq!(q.next_deadline(), None);
    let blocker = spoken(q.ordinary("blocker", 0, clock(0), ON), "blocker");
    for i in 2..=8 {
        let i = i.to_string();
        assert!(q
            .report(report(SpeechKind::Update, "A", &i, &i), 0, clock(1), ON)
            .is_empty());
    }
    let latest = spoken(q.completed(blocker, clock(2), ON), "8");
    assert!(q.completed(latest, clock(3), ON).is_empty());
    assert_eq!(q.next_deadline(), None);

    assert!(q
        .report(
            report(SpeechKind::Update, "A", "old", "old"),
            2_000,
            clock(5),
            ON
        )
        .is_empty());
    assert_eq!(q.next_deadline(), Some(2_005));
    spoken(
        q.report(
            report(SpeechKind::Update, "A", "new", "new"),
            0,
            clock(6),
            ON,
        ),
        "new",
    );
}

#[test]
fn disabled_updates_refresh_waiting_first_but_not_playing_first() {
    let off = SpeechSettings {
        update_enabled: false,
        ..ON
    };
    let mut q = SpeechQueue::default();
    assert!(q
        .report(
            report(SpeechKind::First, "A", "first", "A first"),
            1250,
            clock(0),
            off
        )
        .is_empty());
    assert!(q
        .report(
            report(SpeechKind::Update, "A", "u", "latest A"),
            1250,
            clock(1),
            off
        )
        .is_empty());
    let ticket = spoken(q.poll(clock(1250), off), "latest A");
    assert!(q
        .report(
            report(SpeechKind::Update, "A", "u2", "do not speak"),
            1250,
            clock(1251),
            off
        )
        .is_empty());
    assert_eq!(
        q.report(
            report(SpeechKind::Warn, "A", "warn", "warning"),
            1250,
            clock(1252),
            off
        ),
        [PlaybackIntent::Stop { ticket }]
    );
    assert!(q.completed(ticket, clock(1253), off).is_empty());
    let warn = spoken(q.stop_confirmed(ticket, clock(1254), off), "warning"); // same key replacement: no delay
    assert_eq!(
        q.report(
            report(SpeechKind::Cancel, "A", "cancel", "canceled"),
            1250,
            clock(1255),
            off
        ),
        [PlaybackIntent::Stop { ticket: warn }]
    );
    spoken(q.stop_confirmed(warn, clock(1256), off), "canceled");
}

#[test]
fn all_playing_same_event_kinds_can_be_replaced_and_dedupe_compares_text() {
    for kind in [SpeechKind::First, SpeechKind::Update, SpeechKind::Warn] {
        let mut q = SpeechQueue::default();
        let prior = spoken(
            q.report(report(kind, "A", "old", "old"), 0, clock(0), ON),
            "old",
        );
        let replacement = report(SpeechKind::Update, "A", "old", "new");
        assert_eq!(
            q.report(replacement.clone(), 1250, clock(1), ON),
            [PlaybackIntent::Stop { ticket: prior }]
        );
        let next = spoken(q.stop_confirmed(prior, clock(2), ON), "new");
        assert!(q.report(replacement, 1250, clock(3), ON).is_empty());
        assert!(q.completed(prior, clock(4), ON).is_empty());
        assert_eq!(
            q.discard_report("A", clock(5), ON),
            [PlaybackIntent::Stop { ticket: next }]
        );
        assert!(q.stop_confirmed(next, clock(6), ON).is_empty());
    }
}

#[test]
fn queue_drops_stale_jobs_keeps_critical_fifo_and_separates_clocks() {
    let mut q = SpeechQueue::default();
    let first = spoken(
        q.report(
            report(SpeechKind::First, "A", "1", "first"),
            0,
            clock(0),
            ON,
        ),
        "first",
    );
    assert!(q
        .report(
            report(SpeechKind::Update, "B", "2", "expired"),
            0,
            clock(0),
            ON
        )
        .is_empty());
    assert!(q
        .report(
            report(SpeechKind::Caution, "C", "1", "first pending"),
            10,
            clock(1),
            ON
        )
        .is_empty());
    assert!(q
        .report(
            report(SpeechKind::Final, "D", "1", "second pending"),
            0,
            clock(2),
            ON
        )
        .is_empty());
    let clocks = SpeechClock {
        wall_ms: 13_000,
        monotonic_ms: 1,
    };
    assert!(q.completed(first, clocks, ON).is_empty());
    assert_eq!(q.next_deadline(), Some(11));
    assert!(q
        .poll(
            SpeechClock {
                wall_ms: 20_000,
                monotonic_ms: 10
            },
            ON
        )
        .is_empty());
    let next = spoken(
        q.poll(
            SpeechClock {
                wall_ms: 20_000,
                monotonic_ms: 11,
            },
            ON,
        ),
        "first pending",
    );
    let last = spoken(
        q.completed(
            next,
            SpeechClock {
                wall_ms: 20_001,
                monotonic_ms: 12,
            },
            ON,
        ),
        "second pending",
    );
    assert!(q.completed(last, clock(20_002), ON).is_empty());
    assert_eq!(q.next_deadline(), None);
}

#[test]
fn stop_waits_for_matching_ack_and_keeps_old_dedupe_windows() {
    let mut queue = SpeechQueue::default();
    let request = report(SpeechKind::First, "A", "first", "initial");
    let ticket = spoken(queue.report(request.clone(), 0, clock(0), ON), "initial");
    assert!(queue.ordinary("queued", 0, clock(1), ON).is_empty());
    assert_eq!(queue.stop(), [PlaybackIntent::Stop { ticket }]);
    assert!(queue.completed(ticket, clock(2), ON).is_empty());
    assert!(queue.stop_confirmed(ticket + 1, clock(3), ON).is_empty());
    assert!(queue.stop_confirmed(ticket, clock(4), ON).is_empty());
    assert_eq!(queue.next_deadline(), None);
    assert!(queue.report(request.clone(), 0, clock(3999), ON).is_empty());
    spoken(queue.report(request, 0, clock(4000), ON), "initial");
}

#[test]
fn countdown_selects_live_over_replay_and_records_a_declined_second() {
    let mut event = json!({"isEew":true,"originTime":"2026-12-16T12:00:00",
        "timeZone":9,"depth":32.0,"magnitude":7.0,"lat":35.6,"lng":140.2,"useShindo":true});
    let loc = site(&event);
    let count = s_countdown(&event, loc, 0, true).unwrap();
    let now = instant(&event, "originTime").unwrap() + (count - 5) * SECOND;
    let mut replay = event.clone();
    replay["$replaySessionId"] = json!("replay");
    replay["$replayOffsetUs"] = json!(2 * SECOND);
    let mut p = EewVoicePolicy::default();
    let active = [
        ActiveEvent {
            key: "demo",
            event: &replay,
        },
        ActiveEvent {
            key: "live",
            event: &event,
        },
    ];
    assert!(p
        .countdown_tick(&active, Some(0), None, now, true)
        .is_none());
    assert!(p
        .countdown_tick(&active, Some(0), Some(loc), now, false)
        .is_none());
    let request = p
        .countdown_tick(&active, Some(0), Some(loc), now, true)
        .unwrap();
    assert_eq!(request, Countdown::Seconds("live".into(), 5));
    let mut q = SpeechQueue::default();
    let off = SpeechSettings {
        countdown_enabled: false,
        ..ON
    };
    assert!(q.countdown(request, clock(0), off).is_empty());
    assert!(p
        .countdown_tick(&active, Some(0), Some(loc), now, true)
        .is_none());
    assert_eq!(
        p.countdown_tick(&active, Some(0), Some(loc), now + 5 * SECOND, true),
        Some(Countdown::Arrival("live".into()))
    );
    p.retain_countdowns(&active[..1]);
    assert_eq!(
        p.countdown_tick(&active[..1], Some(0), Some(loc), now, true),
        Some(Countdown::Seconds("demo".into(), 7))
    );
    event["source"] = json!("kmaEew");
    event["origin"] = json!(3);
    event["isSnapshot"] = json!(true);
    let active = [ActiveEvent {
        key: "cached",
        event: &event,
    }];
    assert!(p
        .countdown_tick(&active, Some(0), Some(loc), now, true)
        .is_none());
}

#[derive(Default)]
struct SilentPlayback {
    active: Option<u64>,
    spoken: Vec<String>,
    stops: usize,
}

impl SilentPlayback {
    fn apply(
        &mut self,
        driver: &mut EewSpeechEffects,
        clock: SpeechClock,
        intents: Vec<PlaybackIntent>,
    ) {
        for intent in intents {
            match intent {
                PlaybackIntent::Speak { ticket, body, .. } => {
                    assert!(
                        self.active.replace(ticket).is_none(),
                        "overlapping fake playback"
                    );
                    self.spoken.push(body);
                }
                PlaybackIntent::Stop { ticket } => {
                    assert_eq!(self.active.take(), Some(ticket));
                    self.stops += 1;
                    let followup = driver.stop_confirmed(ticket, clock, ON);
                    self.apply(driver, clock, followup);
                }
            }
        }
    }

    fn elapse(&mut self, driver: &mut EewSpeechEffects, monotonic_ms: i64) {
        while let Some(due) = driver.next_deadline().filter(|due| *due <= monotonic_ms) {
            let clock = SpeechClock {
                wall_ms: 0,
                monotonic_ms: due,
            };
            let actions = driver.poll(clock, ON);
            self.apply(driver, clock, actions);
        }
    }
}

#[test]
fn real_whews_effects_feed_the_rust_driver_and_match_fake_dart_playback() {
    let fixture: Value = serde_json::from_str(include_str!(
        "../../../../test/fixtures/eew_real_report_speech_dart_oracle.json"
    ))
    .unwrap();
    assert_eq!(fixture["inputs"].as_array().unwrap().len(), 5);
    let rows = fixture["effects"].as_array().unwrap();
    assert_eq!(
        rows.iter()
            .map(|row| s(&row["event"], "reportNumText"))
            .collect::<Vec<_>>(),
        ["第1報", "第2報", "第5報（最終）"]
    );

    let mut candidate = EewSpeechEffects::default();
    let mut playback = SilentPlayback::default();
    for row in rows {
        let clock = SpeechClock {
            wall_ms: 0,
            monotonic_ms: row["clockMs"].as_i64().unwrap(),
        };
        playback.elapse(&mut candidate, clock.monotonic_ms);
        let effect = || Report {
            event: &row["event"],
            key: s(row, "key"),
            intensity: s(row, "intensity"),
            class: s(row, "class"),
            warning: b(row, "warn"),
            body: s(row, "body"),
            is_first: b(row, "isFirst"),
        };
        let actions = candidate.on_effect(effect(), clock, ON);
        playback.apply(&mut candidate, clock, actions);
        if s(&row["event"], "reportNumText") == "第2報" {
            // Independent check at the handoff boundary: an accidental
            // identical update effect must not replace the playing report.
            assert!(candidate.on_effect(effect(), clock, ON).is_empty());
        }
    }
    playback.elapse(&mut candidate, 10_000);
    let expected: Vec<String> = serde_json::from_value(fixture["spoken"].clone()).unwrap();
    assert_eq!(playback.spoken, expected);
    assert_eq!(playback.stops, 2); // report 2 and then final replace playing speech
    assert!(playback.active.is_some());
    let last = rows.last().unwrap();
    let clock = clock(11_000);
    let removed = candidate.remove(&last["event"], s(last, "key"), clock, ON);
    playback.apply(&mut candidate, clock, removed);
    assert!(playback.active.is_none());
    assert_eq!(candidate.next_deadline(), None);
    assert!(candidate.stop().is_empty());
}

#[test]
fn effect_driver_accepts_audio_completion_without_an_extra_voice() {
    let event = json!({"isEew":true,"reportNumText":"第1報"});
    let mut driver = EewSpeechEffects::default();
    let mut playback = SilentPlayback::default();
    let first = driver.on_effect(
        Report {
            event: &event,
            key: "jmaEew|a",
            intensity: "3",
            class: "gray",
            warning: false,
            body: "文本",
            is_first: true,
        },
        clock(0),
        ON,
    );
    assert!(first.is_empty());
    playback.elapse(&mut driver, 1_250);
    let ticket = playback.active.take().unwrap();
    assert!(driver.completed(ticket, clock(1_251), ON).is_empty());
    assert_eq!(playback.spoken, ["文本"]);
    assert!(driver.stop().is_empty());
}

#[test]
fn real_report_countdown_matches_original_dart_math_matrix() {
    let fitted: Vec<Value> = serde_json::from_str(include_str!(
        "../../../../test/fixtures/eew_voice_countdown_dart_oracle.json"
    ))
    .unwrap();
    assert_eq!(fitted.len(), 60);
    for (idx, row) in fitted.iter().enumerate() {
        let event = &row["event"];
        let loc = Location {
            lat: row["coords"][0].as_f64().unwrap(),
            lng: row["coords"][1].as_f64().unwrap(),
        };
        assert_eq!(
            s_countdown(event, loc, row["age"].as_i64().unwrap(), true),
            row["seconds"].as_i64(),
            "row {idx}"
        );
        assert_eq!(
            strong_local(event, loc),
            row["strong"].as_bool().unwrap(),
            "row {idx}"
        );
    }
}

#[test]
fn countdown_wakes_follow_native_recurring_phase_without_report_drift() {
    let mut policy = EewVoicePolicy::default();
    assert_eq!(policy.countdown_wake(false, 0, false), None);
    assert_eq!(policy.countdown_wake(true, 125, false), Some(1125));
    assert_eq!(policy.countdown_wake(true, 510, false), Some(1125));
    assert_eq!(policy.countdown_wake(true, 1124, true), Some(1125));
    assert_eq!(policy.countdown_wake(true, 1125, true), Some(2125));
    assert_eq!(policy.countdown_wake(true, 4800, true), Some(5125));
    assert_eq!(policy.countdown_wake(false, 5000, false), None);
    assert_eq!(policy.countdown_wake(true, 5010, false), Some(6010));
}
