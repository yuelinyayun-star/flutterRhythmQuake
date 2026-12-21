use super::*;
use serde_json::json;

fn clock_at(ms: i64) -> Clock {
    Clock {
        elapsed_ms: ms as u64,
        wall_ms: ms,
    }
}

fn row(a: &Alert) -> Value {
    json!({
        "id": a.id, "aid": a.aid, "areaName": a.area_name, "title": a.title,
        "fileId": a.file_id, "center": a.center,
        "signalType": a.signal_type, "signalLevel": a.signal_level,
        "typeCode": a.type_code, "levelCode": a.level_code,
        "polygons": a.polygons,
    })
}

fn token(message: Fetch) -> Request {
    let Fetch::Get(token) = message else {
        panic!("{message:?}");
    };
    token
}

#[test]
fn actual_dart_alarmmap_fixture_matches_all_rows_coordinates_errors_and_publications() {
    let oracle: Value = serde_json::from_str(include_str!(
        "../../../../test/fixtures/weather_alert_snapshot_dart_oracle.json"
    ))
    .unwrap();
    let raw: Value = serde_json::from_str(include_str!(
        "../../../../test/fixtures/cut18_weather_badges/alarmMap-sample.json"
    ))
    .unwrap();
    assert_eq!(oracle["fullSha256"], raw["fullSha256"]);
    let traces = oracle["trace"].as_array().unwrap();
    assert_eq!(traces.len(), 12);
    assert_eq!(
        serde_json::from_str::<Value>(traces[0]["body"].as_str().unwrap()).unwrap()["result"]
            ["data"],
        raw["rows"]
    );
    let mut owner = AlertSnapshotRuntime::default();
    let mut requests = 0;
    let mut updates = 0;
    for (index, recorded) in traces.iter().enumerate() {
        let at = index as i64 * 1000;
        let force = recorded["force"].as_bool().unwrap();
        match owner.fetch(force, clock_at(at)) {
            Fetch::Cached { published } => updates += usize::from(published),
            Fetch::Get(request) => {
                requests += 1;
                assert!(owner.is_loading());
                let bytes = if let Some(text) = recorded["body"].as_str() {
                    text.as_bytes().to_vec()
                } else {
                    serde_json::from_value(recorded["body"].clone()).unwrap()
                };
                let status = recorded["status"].as_u64().unwrap() as u16;
                if let Some(job) = owner.receive(request, Some(status), bytes, at) {
                    assert!(owner.is_loading());
                    updates += usize::from(owner.complete(job.decode(), at));
                }
            }
            other => panic!("unexpected fetch decision {other:?} at {index}"),
        }
        assert_eq!(requests, recorded["requests"].as_u64().unwrap());
        assert_eq!(updates, recorded["published"].as_u64().unwrap() as usize);
        assert_eq!(owner.is_loading(), recorded["loading"]);
        let expected = &oracle["states"][recorded["snapshot"].as_u64().unwrap() as usize];
        let actual = Value::Array(owner.snapshot().iter().map(row).collect());
        assert_eq!(&actual, expected, "normalized state at response {index}");
    }
}

fn nonempty_list() -> Vec<u8> {
    br#"{"result":{"data":[["area","bad-file",112,34,"reported","","title",null]]}}"#.to_vec()
}

#[test]
fn same_bytes_renew_freshness_but_http_error_does_not_make_a_new_snapshot() {
    let mut owner = AlertSnapshotRuntime::default();
    let first = token(owner.start(clock_at(0)));
    assert!(owner.is_running());
    assert_eq!(owner.start(clock_at(1)), Fetch::AlreadyRunning);
    assert_eq!(owner.fetch(true, clock_at(1)), Fetch::InFlight);
    let data = owner.receive(first, Some(200), nonempty_list(), 2).unwrap();
    assert!(owner.complete(data.decode(), 3));
    let value = owner.snapshot().clone();
    assert_eq!(owner.last_fetch_ms(), Some(3));
    assert_eq!(
        owner.fetch(false, clock_at(TTL_MS + 2)),
        Fetch::Cached { published: false }
    );

    let check = token(owner.fetch(false, clock_at(TTL_MS + 3)));
    assert!(owner
        .receive(check, Some(200), nonempty_list(), TTL_MS + 20)
        .is_none());
    assert!(Arc::ptr_eq(owner.snapshot(), &value));
    assert_eq!(owner.last_fetch_ms(), Some(TTL_MS + 20));

    let failed = token(owner.fetch(true, clock_at(TTL_MS + 25)));
    assert!(owner
        .receive(failed, None, Vec::new(), TTL_MS + 30)
        .is_none());
    assert!(Arc::ptr_eq(owner.snapshot(), &value));
    assert_eq!(owner.last_fetch_ms(), Some(TTL_MS + 20));
    assert_eq!(
        owner.fetch(false, clock_at(2 * TTL_MS + 19)),
        Fetch::Cached { published: false }
    );
    assert!(matches!(
        owner.fetch(false, clock_at(2 * TTL_MS + 20)),
        Fetch::Get(_)
    ));
}

#[test]
fn stop_drops_stale_http_and_decode_but_does_not_clear_cached_content() {
    let mut owner = AlertSnapshotRuntime::default();
    let first = token(owner.start(clock_at(0)));
    let job = owner.receive(first, Some(200), nonempty_list(), 1).unwrap();
    assert!(owner.complete(job.decode(), 2));
    let previous = owner.snapshot().clone();

    let stale_http = token(owner.fetch(true, clock_at(3)));
    owner.stop();
    assert!(!owner.is_running());
    assert!(owner.is_loading());
    assert!(owner
        .receive(stale_http, Some(200), br#"{}"#.to_vec(), 4)
        .is_none());
    assert!(!owner.is_loading());
    assert!(Arc::ptr_eq(owner.snapshot(), &previous));
    assert_eq!(owner.last_fetch_ms(), Some(2));

    assert_eq!(owner.start(clock_at(5)), Fetch::Cached { published: false });
    let stale_parser = token(owner.fetch(true, clock_at(6)));
    let job = owner
        .receive(stale_parser, Some(200), br#"{}"#.to_vec(), 7)
        .unwrap();
    owner.stop();
    assert!(owner.is_loading());
    assert_eq!(owner.start(clock_at(TTL_MS + 100)), Fetch::InFlight);
    assert!(!owner.complete(job.decode(), TTL_MS + 101));
    assert!(!owner.is_loading());
    assert!(Arc::ptr_eq(owner.snapshot(), &previous));
    assert_eq!(owner.last_fetch_ms(), Some(2));

    let newest = token(owner.fetch(true, clock_at(TTL_MS + 102)));
    assert!(owner
        .receive(stale_http, Some(200), nonempty_list(), TTL_MS + 103)
        .is_none());
    assert!(owner.is_loading());
    assert!(owner
        .receive(newest, Some(200), nonempty_list(), TTL_MS + 104)
        .is_none());
    assert_eq!(owner.last_fetch_ms(), Some(TTL_MS + 104));
}

#[test]
fn stopped_manual_fetch_and_fresh_snapshot_restore_follow_dart() {
    let mut owner = AlertSnapshotRuntime::default();
    let request = token(owner.fetch(true, clock_at(0)));
    owner.stop(); // not running: does not invalidate a manual fetch
    let job = owner
        .receive(request, Some(200), nonempty_list(), 1)
        .unwrap();
    assert!(owner.complete(job.decode(), 2));
    let old = owner.snapshot().clone();
    owner.published = Arc::new(Vec::new()); // old presentation can detach its value
    assert_eq!(owner.start(clock_at(3)), Fetch::Cached { published: true });
    assert!(Arc::ptr_eq(owner.snapshot(), &old));
}

#[test]
fn production_dart_timeline_matches_native_runtime_requests_loading_and_publication() {
    let oracle: Value = serde_json::from_str(include_str!(
        "../../../../test/fixtures/weather_alert_snapshot_schedule_dart_oracle.json"
    ))
    .unwrap();
    let body = oracle["body"].as_str().unwrap().as_bytes();
    let raw: Value = serde_json::from_str(include_str!(
        "../../../../test/fixtures/cut18_weather_badges/alarmMap-sample.json"
    ))
    .unwrap();
    assert_eq!(oracle["fullSha256"], raw["fullSha256"]);
    assert_eq!(
        serde_json::from_slice::<Value>(body).unwrap()["result"]["data"],
        raw["rows"]
    );

    #[derive(Default)]
    struct Driver {
        owner: AlertSnapshotRuntime,
        requests: Vec<Request>,
        events: Vec<Value>,
        notices: u64,
    }

    impl Driver {
        fn ids(&self) -> Vec<&str> {
            self.owner
                .snapshot()
                .iter()
                .map(|alert| alert.id.as_str())
                .collect()
        }

        fn publish(&mut self, elapsed_ms: u64) {
            self.notices += 1;
            let mut event = vec![json!("publish"), json!(elapsed_ms)];
            event.extend(self.ids().into_iter().map(|id| json!(id)));
            self.events.push(Value::Array(event));
        }

        fn effect(&mut self, result: Option<Fetch>, previously_loading: bool, elapsed_ms: u64) {
            if previously_loading != self.owner.is_loading() {
                self.events
                    .push(json!(["load", elapsed_ms, self.owner.is_loading()]));
            }
            match result {
                Some(Fetch::Get(request)) => {
                    self.events
                        .push(json!(["request", elapsed_ms, self.requests.len()]));
                    self.requests.push(request);
                }
                Some(Fetch::Cached { published: true }) => self.publish(elapsed_ms),
                _ => {}
            }
        }

        fn receive(&mut self, request: usize, status: Option<u16>, body: &[u8], now: Clock) {
            let previously_loading = self.owner.is_loading();
            if let Some(job) =
                self.owner
                    .receive(self.requests[request], status, body.to_vec(), now.wall_ms)
            {
                if self.owner.complete(job.decode(), now.wall_ms) {
                    self.publish(now.elapsed_ms);
                }
            }
            self.effect(None, previously_loading, now.elapsed_ms);
        }
    }

    let mut driver = Driver::default();
    let trace = oracle["trace"].as_array().unwrap();
    assert_eq!(trace.len(), 39);
    for (step, expected) in trace.iter().enumerate() {
        // FakeAsync controls Dart timers, not DateTime.now(). Keep that wall
        // dimension frozen here; the expiry boundary has its own independent test.
        let now = Clock {
            elapsed_ms: expected["at"].as_u64().unwrap(),
            wall_ms: 1_700_000_000_000,
        };
        let was_loading = driver.owner.is_loading();
        let result = match expected["action"].as_str().unwrap() {
            "start" => Some(if let Some(interval) = expected["interval"].as_u64() {
                driver
                    .owner
                    .start_with_interval(now, NonZeroU64::new(interval).unwrap())
            } else {
                driver.owner.start(now)
            }),
            "stop" => {
                driver.owner.stop();
                None
            }
            "fetch" => Some(
                driver
                    .owner
                    .fetch(expected["force"].as_bool().unwrap(), now),
            ),
            "respond" | "error" => {
                driver.receive(
                    expected["request"].as_u64().unwrap() as usize,
                    expected["status"].as_u64().map(|status| status as u16),
                    body,
                    now,
                );
                None
            }
            "seed" => {
                let request = driver.requests.len();
                let result = driver.owner.fetch(true, now);
                driver.effect(Some(result), was_loading, now.elapsed_ms);
                driver.receive(request, Some(200), body, now);
                None
            }
            "advance" => {
                while let Some(at) = driver
                    .owner
                    .next_deadline_ms()
                    .filter(|at| *at <= now.elapsed_ms)
                {
                    let was_loading = driver.owner.is_loading();
                    let wake = driver.owner.advance(Clock {
                        elapsed_ms: at,
                        ..now
                    });
                    // Old .timeout clears loading before the periodic callback
                    // can start a new request at the same instant.
                    if wake.http_timed_out {
                        assert!(was_loading);
                        driver.events.push(json!(["load", at, false]));
                    }
                    driver.effect(wake.poll, was_loading && !wake.http_timed_out, at);
                    assert!(driver.owner.next_deadline_ms().is_none_or(|next| next > at));
                }
                None
            }
            action => panic!("unexpected action {action}"),
        };
        if matches!(
            expected["action"].as_str(),
            Some("start" | "stop" | "fetch")
        ) {
            driver.effect(result, was_loading, now.elapsed_ms);
        }
        assert_eq!(
            driver.owner.is_running(),
            expected["running"],
            "step {step}"
        );
        assert_eq!(
            driver.owner.is_loading(),
            expected["loading"],
            "step {step}"
        );
        assert_eq!(
            driver.requests.len(),
            expected["requests"].as_u64().unwrap() as usize,
            "step {step}"
        );
        assert_eq!(
            driver.notices,
            expected["notices"].as_u64().unwrap(),
            "step {step}"
        );
        assert_eq!(json!(driver.ids()), expected["ids"], "step {step}");
    }
    assert_eq!(json!(driver.events), oracle["events"]);
    assert_eq!(driver.owner.next_deadline_ms(), None);
}

#[test]
fn first_poll_reuses_fresh_cache_and_next_poll_refreshes_unforced_after_three_minute_ttl() {
    let mut owner = AlertSnapshotRuntime::default();
    let first = token(owner.start(clock_at(0)));
    let result = owner.receive(first, Some(200), nonempty_list(), 0).unwrap();
    assert!(owner.complete(result.decode(), 0));
    let value = owner.snapshot().clone();
    assert_eq!(owner.next_deadline_ms(), Some(POLL_MS));
    assert_eq!(
        owner.advance(clock_at(POLL_MS as i64)).poll,
        Some(Fetch::Cached { published: false })
    );
    assert_eq!(owner.last_fetch_ms(), Some(0));
    assert_eq!(owner.next_deadline_ms(), Some(2 * POLL_MS));
    let second = token(owner.advance(clock_at(2 * POLL_MS as i64)).poll.unwrap());
    assert_eq!(
        owner.next_deadline_ms(),
        Some(2 * POLL_MS + HTTP_TIMEOUT_MS)
    );
    assert!(owner
        .receive(second, Some(200), nonempty_list(), 2 * POLL_MS as i64 + 1)
        .is_none());
    assert!(Arc::ptr_eq(owner.snapshot(), &value));
    assert_eq!(owner.last_fetch_ms(), Some(2 * POLL_MS as i64 + 1));
    assert_eq!(
        owner.advance(clock_at(3 * POLL_MS as i64)).poll,
        Some(Fetch::Cached { published: false })
    );
}

#[test]
fn http_timeout_and_poll_at_same_instant_follow_native_timer_registration_order() {
    let mut owner = AlertSnapshotRuntime::default();
    let original = token(owner.start_with_interval(clock_at(0), NonZeroU64::new(12_000).unwrap()));
    let wake = owner.advance(clock_at(12_000));
    assert!(wake.http_timed_out);
    let second = token(wake.poll.unwrap());
    assert_ne!(original, second);
    assert!(owner
        .receive(original, Some(200), nonempty_list(), 12_001)
        .is_none());
    assert!(owner.is_loading());
    owner.stop();
    assert_eq!(owner.next_deadline_ms(), Some(24_000));
    assert_eq!(
        owner.advance(clock_at(24_000)),
        Wake {
            http_timed_out: true,
            poll: None
        }
    );
    assert!(!owner.is_loading());
    assert_eq!(owner.next_deadline_ms(), None);

    let original =
        token(owner.start_with_interval(clock_at(30_000), NonZeroU64::new(24_000).unwrap()));
    assert!(owner.receive(original, Some(503), vec![], 30_000).is_none());
    let manual = token(owner.fetch(true, clock_at(42_000)));
    assert_eq!(
        owner.advance(clock_at(54_000)),
        Wake {
            http_timed_out: true,
            poll: Some(Fetch::InFlight)
        }
    );
    assert!(!owner.is_loading());
    assert!(owner
        .receive(manual, Some(200), nonempty_list(), 54_001)
        .is_none());
    assert_eq!(owner.next_deadline_ms(), Some(78_000));
}

#[test]
fn delayed_wake_never_bursts_all_missed_poll_ticks_or_moves_ttl_to_monotonic_time() {
    let mut owner = AlertSnapshotRuntime::default();
    let first = token(owner.start(clock_at(0)));
    let data = owner.receive(first, Some(200), nonempty_list(), 1).unwrap();
    assert!(owner.complete(data.decode(), 1));
    let late = Clock {
        elapsed_ms: 410_000,
        wall_ms: -15_000,
    };
    assert_eq!(
        owner.advance(late).poll,
        Some(Fetch::Cached { published: false })
    );
    assert_eq!(owner.next_deadline_ms(), Some(480_000));
    assert_eq!(owner.advance(late).poll, None);
    assert_eq!(owner.last_fetch_ms(), Some(1));
}
