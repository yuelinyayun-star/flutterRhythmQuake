use super::wolfx_cwa::{dart_text, first, number, palette, shindo, source_wall};
use crate::{unified_event_policy::absolute, wolfx_jma_detail};
use base64::{engine::general_purpose::STANDARD, Engine as _};
use serde_json::{json, Value};
use std::collections::{HashMap, VecDeque};

const POLL: i64 = 10_000_000;
const TIMEOUT: i64 = 8_000_000;

#[derive(Default)]
pub(super) struct DetailFeed {
    running: bool,
    epoch: u64,
    serial: u64,
    due: Option<i64>,
    // One Worker, two independent old feed lifetimes: live and observation-only.
    // Slot values are (request id, generation, monotonic timeout).
    requests: [Option<(u64, u64, i64)>; 2],
    waiters: [Vec<(u64, Value)>; 2],
    completed_slot: Option<usize>,
    cold: ColdObservation,
    has_snapshot: bool,
    preexisting_snapshot: bool,
    last_snapshot_at: Option<i64>,
    digest: Option<String>,
    selected: Value,
    seen: VecDeque<(String, String)>,
    observed: HashMap<(String, String), Value>,
    token_serial: i64,
}

#[derive(Default)]
struct ColdObservation {
    last_at: Option<i64>,
    digest: Option<String>,
    rows: Vec<Value>,
}

fn select_observation(summary: &Value, observations: &[Value]) -> Value {
    let reports = observations
        .iter()
        .map(|event| {
            let mut descriptor = event.clone();
            descriptor["$quakeSource"] = json!("wolfx");
            descriptor
        })
        .collect::<Vec<_>>();
    let matches = crate::unified_catalog_bucket::jma_observed_map_bindings(
        &json!({"summaries":[summary],"reports":reports}),
    );
    matches[0]
        .as_u64()
        .and_then(|index| observations.get(index as usize))
        .map_or(Value::Null, |event| event["warnArea"].clone())
}

fn selected_body(c: &Value) -> Option<Value> {
    c["bodyBase64"]
        .as_str()
        .and_then(|s| STANDARD.decode(s).ok())
        .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
        .and_then(|v| wolfx_jma_detail::reports(&v))
}

impl DetailFeed {
    pub(super) fn deadline(&self) -> Option<i64> {
        self.due
            .into_iter()
            .chain(self.requests.iter().flatten().map(|r| r.2))
            .min()
    }
    pub(super) fn start(&mut self, clock: i64, actions: &mut Vec<Value>) {
        if self.running {
            return;
        }
        self.running = true;
        self.due = Some(clock + POLL);
        self.begin(clock, false, actions);
    }
    pub(super) fn stop(&mut self, actions: &mut Vec<Value>) {
        self.running = false;
        self.due = None;
        self.epoch += 1;
        if let Some((id, _, _)) = self.requests[1].take() {
            actions.push(json!({"op":"cancel","id":id}));
        }
        for slot in 0..2 {
            self.finish_waiters(actions, slot, false);
        }
    }
    pub(super) fn dispose(&mut self, actions: &mut Vec<Value>) {
        self.stop(actions);
        if let Some((id, _, _)) = self.requests[0].take() {
            actions.push(json!({"op":"cancel","id":id}));
        }
    }
    fn begin(&mut self, clock: i64, cold: bool, actions: &mut Vec<Value>) {
        let slot = usize::from(cold);
        if self.requests[slot].is_some() {
            return;
        }
        self.serial += 1;
        self.requests[slot] = Some((self.serial, self.epoch, clock + TIMEOUT));
        // The actual old browser path omits If-None-Match.
        actions.push(json!({"op":"get","id":self.serial}));
    }
    pub(super) fn tick(&mut self, clock: i64, actions: &mut Vec<Value>) {
        for slot in 0..2 {
            if self.requests[slot].is_some_and(|r| r.2 <= clock) {
                let (id, epoch, _) = self.requests[slot].take().unwrap();
                actions.push(json!({"op":"cancel","id":id}));
                self.finish_waiters(actions, slot, epoch == self.epoch);
            }
        }
        if self.due.is_some_and(|due| due <= clock) {
            self.due = Some(clock + POLL);
            self.begin(clock, false, actions);
        }
    }
    fn live_rows(&self) -> Vec<Value> {
        self.selected["reports"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|row| key(row).and_then(|key| self.observed.get(&key)))
            .filter(|event| !event["originTime"].is_null())
            .cloned()
            .collect()
    }

    fn finish_waiters(&mut self, actions: &mut Vec<Value>, slot: usize, use_snapshot: bool) {
        let waiters = std::mem::take(&mut self.waiters[slot]);
        if waiters.is_empty() {
            return;
        }
        let live;
        let rows: &[Value] = if !use_snapshot {
            &[]
        } else if slot == 1 {
            &self.cold.rows
        } else {
            live = self.live_rows();
            &live
        };
        for (id, summary) in waiters {
            actions.push(json!({"op":"match","id":id,
                "warnArea":select_observation(&summary,rows)}));
        }
    }

    pub(super) fn lookup(&mut self, command: &Value, clock: i64, actions: &mut Vec<Value>) {
        let Some(id) = command["id"].as_u64() else {
            return;
        };
        let summary = command["summary"].clone();
        let now = command["nowUs"].as_i64().unwrap_or(0);
        if self.waiters.iter().map(Vec::len).sum::<usize>() >= 64 {
            actions.push(json!({"op":"match","id":id,"warnArea":null}));
            return;
        }
        if self.requests[0].is_some_and(|r| r.1 == self.epoch) {
            self.waiters[0].push((id, summary));
            return;
        }
        if self.running && self.last_snapshot_at.is_some_and(|at| now - at < POLL) {
            self.waiters[0].push((id, summary));
            self.finish_waiters(actions, 0, true);
            return;
        }
        self.waiters[1].push((id, summary));
        if self.requests[1].is_some() {
            return;
        }
        if self.cold.last_at.is_some_and(|at| now - at < POLL) {
            self.finish_waiters(actions, 1, true);
        } else {
            self.begin(clock, true, actions);
        }
    }

    /// Diagnostic read remains only against the current fresh live snapshot.
    pub(super) fn matching_observation(&self, summary: &Value, now: i64) -> Value {
        if !self.running || !self.last_snapshot_at.is_some_and(|at| now - at < POLL) {
            return Value::Null;
        }
        select_observation(summary, &self.live_rows())
    }

    pub(super) fn finish_response(&mut self, actions: &mut Vec<Value>, status: &str) {
        if let Some(slot) = self.completed_slot.take() {
            self.finish_waiters(actions, slot, status != "stale");
        }
    }

    pub(super) fn snapshot(&self, now: i64) -> Value {
        json!({
            "fresh": self.last_snapshot_at.is_some_and(|at| now - at < POLL),
            "hasSnapshot": self.has_snapshot,
            "body": self.selected,
            "ordinaryObserved": self.selected["reports"].as_array().into_iter().flatten()
                .filter_map(|row| key(row).and_then(|key| self.observed.get(&key)))
                .collect::<Vec<_>>()
        })
    }

    pub(super) fn publish(&mut self, wall: i64, offset_min: i64) -> Vec<Value> {
        let mut observed = HashMap::new();
        let mut pending = Vec::new();
        for row in self.selected["reports"].as_array().into_iter().flatten() {
            if !matches!(
                row["report"]["product"].as_str(),
                Some("VXSE51" | "VXSE52" | "VXSE53" | "VXSE62")
            ) {
                continue;
            }
            let Some(key) = key(row) else { continue };
            let seen = self.seen.contains(&key);
            if let Some(previous) = self.observed.get(&key) {
                observed.insert(key.clone(), previous.clone());
                if seen {
                    continue;
                }
            }
            let lpgm = row["report"]["product"] == "VXSE62";
            let event = if lpgm {
                if seen {
                    continue;
                }
                let event = super::wolfx_detail_lpgm::project_lpgm(
                    row,
                    !self.preexisting_snapshot,
                    offset_min,
                );
                let Some(event) = event.filter(|e| {
                    e["jmaLpgmBulletin"]["freshnessEpochUs"]
                        .as_i64()
                        .is_some_and(|t| wall - t <= 60_000_000)
                }) else {
                    self.seen.push_back(key);
                    continue;
                };
                event
            } else {
                project(row, !self.preexisting_snapshot)
            };
            if event["isCanceled"] == false && event["warnArea"] != "" {
                observed.insert(key.clone(), event.clone());
            }
            if !seen {
                let order = if lpgm {
                    event["jmaLpgmBulletin"]["freshnessEpochUs"].as_i64()
                } else {
                    event["reportTime"]
                        .as_str()
                        .and_then(|time| absolute(time, 540))
                };
                pending.push((order, key, event));
            }
        }
        self.observed = observed;
        pending.sort_by_key(|item| item.0);
        let mut events = Vec::new();
        for (_, key, mut event) in pending {
            if self.seen.contains(&key) {
                continue;
            }
            self.seen.push_back(key);
            self.token_serial += 1;
            event["$token"] = json!((1_i64 << 42) + self.token_serial);
            events.push(event);
        }
        while self.seen.len() > 1024 {
            self.seen.pop_front();
        }
        events
    }

    /// Applies raw HTTP response metadata/content to the same worker owner.
    /// Publishing a display/admission event from these rows is not implicit.
    pub(super) fn response(&mut self, c: &Value, clock: i64) -> &'static str {
        self.completed_slot = None;
        let Some(id) = c["id"].as_u64() else {
            return "stale";
        };
        let Some(slot) = self
            .requests
            .iter()
            .position(|r| r.is_some_and(|r| r.0 == id))
        else {
            return "stale";
        };
        let (_, generation, deadline) = self.requests[slot].take().unwrap();
        if generation != self.epoch {
            return "stale";
        }
        self.completed_slot = Some(slot);
        if clock >= deadline {
            return "stale";
        }
        let cold = slot == 1;
        let now = c["nowUs"].as_i64().unwrap_or(0);
        if cold {
            if c["status"] == 304 {
                self.cold.last_at = Some(now);
            } else if c["status"] == 200 {
                if let Some(root) = selected_body(c) {
                    let digest = root["md5"].as_str().map(str::to_owned);
                    if !digest
                        .as_ref()
                        .is_some_and(|d| !d.is_empty() && Some(d) == self.cold.digest.as_ref())
                    {
                        self.cold.rows = root["reports"]
                            .as_array()
                            .into_iter()
                            .flatten()
                            .filter(|row| row["report"]["product"] != "VXSE62")
                            .map(|row| project(row, true))
                            .filter(|e| {
                                e["isCanceled"] == false
                                    && e["warnArea"] != ""
                                    && !e["originTime"].is_null()
                            })
                            .collect();
                        self.cold.digest = digest;
                    }
                    self.cold.last_at = Some(now);
                }
            }
            return "manual";
        }
        if c["status"] == 304 {
            self.last_snapshot_at = Some(now);
            return "notModified";
        }
        if c["status"] != 200 {
            return "httpError";
        }
        let root = selected_body(c);
        let Some(root) = root else {
            return "invalid";
        };
        let digest = root["md5"].as_str().map(str::to_owned);
        if digest
            .as_ref()
            .is_some_and(|d| !d.is_empty() && Some(d) == self.digest.as_ref())
        {
            self.last_snapshot_at = Some(now);
            return "unchanged";
        }
        self.selected = root;
        self.digest = digest;
        self.preexisting_snapshot = self.has_snapshot;
        self.has_snapshot = true;
        self.last_snapshot_at = Some(now);
        "snapshot"
    }
}

fn key(row: &Value) -> Option<(String, String)> {
    Some((
        row["eventId"].as_str()?.to_owned(),
        row["report"]["id"].as_str()?.to_owned(),
    ))
}

pub(super) fn trimmed(val: &Value) -> String {
    if val.is_null() {
        String::new()
    } else {
        dart_text(val).trim().to_owned()
    }
}

pub(super) fn known(value: &Value) -> Option<(String, i64)> {
    let (name, _) = shindo(&trimmed(value));
    let rank = match name.as_str() {
        "0" => 0,
        "1" => 1,
        "2" => 2,
        "3" => 3,
        "4" => 4,
        "5-" => 5,
        "5+" => 6,
        "6-" => 7,
        "6+" => 8,
        "7" => 9,
        _ => return None,
    };
    Some((name, rank))
}

pub(super) fn project(row: &Value, snapshot: bool) -> Value {
    let report = &row["report"];
    let hypo = &row["hypocenter"];
    let observation = &report["observation"];
    let product = report["product"].as_str().unwrap_or_default();
    let status = report["status"].as_str().unwrap_or_default();
    let canceled = status == "cancelled";
    let mut areas: Vec<(String, (String, i64))> = vec![];
    let mut maximum = None;
    for area in observation["areas"].as_array().into_iter().flatten() {
        let Some(intensity) = known(&area["int"]) else {
            continue;
        };
        if maximum.as_ref().is_none_or(|(_, rank)| intensity.1 > *rank) {
            maximum = Some(intensity.clone());
        }
        let name = trimmed(&area["name"]);
        if name.is_empty() {
            continue;
        }
        if let Some((_, prior)) = areas.iter_mut().find(|(n, _)| *n == name) {
            if intensity.1 > prior.1 {
                *prior = intensity;
            }
        } else {
            areas.push((name, intensity));
        }
    }
    let intensity = known(&observation["maxIntensity"]).or(maximum).map(|x| x.0);
    let color = |name: &str| palette(name.is_empty(), shindo(name).1);
    let json_string = |s: &str| serde_json::to_string(s).unwrap();
    let warn_area = if canceled || areas.is_empty() {
        String::new()
    } else {
        format!(
            "[{}]",
            areas
                .iter()
                .map(|(name, (rank, _))| format!(
                    "{{\"name\":{},\"intensity\":{},\"className\":{}}}",
                    json_string(name),
                    json_string(rank),
                    json_string(color(rank)),
                ))
                .collect::<Vec<_>>()
                .join(",")
        )
    };
    let finite = |obj: &Value, k: &str| number(obj, &[k]).filter(|n| n.is_finite());
    let lat = finite(hypo, "latitude");
    let lng = finite(hypo, "longitude");
    let located = matches!((lat,lng), (Some(a),Some(b)) if (-90.0..=90.0).contains(&a) && (-180.0..=180.0).contains(&b) && (a != 0.0 || b != 0.0));
    let depth = finite(hypo, "depth")
        .filter(|n| *n >= 0.0)
        .unwrap_or_else(|| {
            if matches!(
                trimmed(&hypo["depth"]).to_lowercase().as_str(),
                "ごく浅い" | "very shallow"
            ) {
                0.0
            } else {
                -1.0
            }
        });
    let depth_text = if depth < 0.0 {
        String::new()
    } else if depth == 0.0 {
        "深さ: ごく浅い".into()
    } else {
        format!("深さ: {}km", depth as i64)
    };
    let mut payload = json!({"eventId":row["eventId"],"report":report});
    if !hypo.is_null() {
        payload["hypocenter"] = hypo.clone();
    }
    json!({
        "source":"jmaEqlist", "origin":0, "eventId":row["eventId"],"isEew":false,
        "timeZone":9,"titleText":match product {
            "VXSE51"=>"震度速報", "VXSE52"=>"震源に関する情報", _=>"震度・震源に関する情報"
        },
        "reportNumText":match status { "corrected"=>"訂正", "cancelled"=>"取消", _=>"" },
        "useShindo":true,"maxIntensity":intensity.as_deref().unwrap_or("-"),
        "className":if canceled {"dark-gray"} else {color(intensity.as_deref().unwrap_or(""))},
        "hypocenter":trimmed(&hypo["name"]),
        "originTime":first(report, if product == "VXSE51" { &["originTime","targetTime"] } else { &["originTime"] })
            .as_str().and_then(|t| source_wall(t,9)),
        "reportTime":first(report,&["issuedAt","time"]).as_str().and_then(|t|source_wall(t,9)),
        "magnitude":finite(report,"magnitude").filter(|m|*m>0.0).unwrap_or(-1.0),
        "depth":depth,"depthText":depth_text,"lat":if located {lat}else{None},
        "lng":if located {lng}else{None},"isCanceled":canceled,"warnArea":warn_area,
        "apiTypeLabel":"Wolfx","isSnapshot":snapshot,"useSourceTimeForExpiry":true,
        "sourcePayload":payload,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn no_overlapping_request_and_late_completion_or_timeout() {
        let mut feed = DetailFeed::default();
        let mut acts = vec![];
        feed.start(0, &mut acts);
        assert_eq!(acts, vec![json!({"op":"get","id":1})]);
        assert_eq!(feed.deadline(), Some(8_000_000));
        acts.clear();
        feed.stop(&mut vec![]);
        feed.start(5, &mut acts);
        assert!(acts.is_empty());
        assert_eq!(feed.response(&json!({"id":1,"status":200}), 6), "stale");
        feed.tick(10_000_005, &mut acts);
        assert_eq!(acts, vec![json!({"op":"get","id":2})]);
        feed.tick(18_000_005, &mut acts);
        assert_eq!(acts.last().unwrap(), &json!({"op":"cancel","id":2}));
        assert_eq!(
            feed.response(&json!({"id":2,"status":200}), 18_000_006),
            "stale"
        );
    }

    #[test]
    fn vxse53_ordinary_archive_projection_fifo_and_cancellation() {
        let archived = include_bytes!("../../../../test/fixtures/wolfx_jma_detail_20261119/jma_earthquake_detail.original.json");
        let mut feed = DetailFeed::default();
        feed.start(0, &mut vec![]);
        assert_eq!(
            feed.response(
                &json!({
                    "id":1,"status":200,"bodyBase64":STANDARD.encode(archived),"nowUs":1
                }),
                1
            ),
            "snapshot"
        );
        let reports = feed.publish(i64::MAX / 2, 0);
        let e = reports
            .iter()
            .find(|e| e["eventId"] == "20261119022225")
            .unwrap();
        assert_eq!(e["source"], "jmaEqlist");
        assert_eq!(e["originTime"], "2026-11-19T02:22:00.000");
        assert_eq!(e["maxIntensity"], "5-");
        assert_eq!(e["className"], "orange");
        assert_eq!(e["isSnapshot"], true);
        assert_eq!(
            serde_json::from_str::<Value>(e["warnArea"].as_str().unwrap())
                .unwrap()
                .as_array()
                .unwrap()
                .len(),
            42
        );
        assert!(reports
            .iter()
            .all(|e| e["sourcePayload"]["report"]["product"] == "VXSE53"));
        assert!(feed.publish(i64::MAX / 2, 0).is_empty());
        let mut row = feed.selected["reports"]
            .as_array()
            .unwrap()
            .iter()
            .find(|row| row["eventId"] == "20261119022225" && row["report"]["product"] == "VXSE53")
            .unwrap()
            .clone();
        row["report"]["id"] = json!("fixture-cancel");
        row["report"]["status"] = json!("cancelled");
        feed.preexisting_snapshot = true;
        feed.selected["reports"] = json!([row]);
        let cancel = feed.publish(i64::MAX / 2, 0);
        assert_eq!(cancel.len(), 1);
        assert_eq!(cancel[0]["reportNumText"], "取消");
        assert_eq!(cancel[0]["warnArea"], "");
        assert_eq!(cancel[0]["className"], "dark-gray");
        assert_eq!(cancel[0]["isSnapshot"], false);
        assert_eq!(feed.snapshot(1)["ordinaryObserved"], json!([]));
    }

    #[test]
    fn partial_jma_products_keep_original_title_time_and_missing_fields() {
        let archived = include_bytes!("../../../../test/fixtures/wolfx_jma_detail_20261119/jma_earthquake_detail.original.json");
        let original: Value = serde_json::from_slice(archived).unwrap();
        let event = original["events"]
            .as_array()
            .unwrap()
            .iter()
            .find(|e| e["eventId"] == "20261119093846")
            .unwrap();
        let mut feed = DetailFeed::default();
        for product in ["VXSE51", "VXSE52"] {
            let mut isolated = event.clone();
            isolated["reports"] = json!([event["reports"]
                .as_array()
                .unwrap()
                .iter()
                .find(|r| r["product"] == product)
                .unwrap()]);
            feed.selected = wolfx_jma_detail::reports(&json!({"events":[isolated]})).unwrap();
            let projected = feed.publish(i64::MAX / 2, 0);
            assert_eq!(projected.len(), 1);
            let row = &projected[0];
            assert_eq!(row["originTime"], "2026-11-19T09:38:00.000");
            if product == "VXSE51" {
                assert_eq!(row["titleText"], "震度速報");
                assert_eq!(row["magnitude"], -1.0);
                assert_eq!(row["lat"], Value::Null);
                assert_eq!(row["maxIntensity"], "3");
                assert_ne!(row["warnArea"], "");
                assert_eq!(
                    feed.snapshot(1)["ordinaryObserved"]
                        .as_array()
                        .unwrap()
                        .len(),
                    1
                );
            } else {
                assert_eq!(row["titleText"], "震源に関する情報");
                assert_eq!(row["magnitude"], 3.6);
                assert_eq!(row["maxIntensity"], "-");
                assert_eq!(row["warnArea"], "");
                assert_eq!(feed.snapshot(1)["ordinaryObserved"], json!([]));
            }
            assert!(feed.publish(i64::MAX / 2, 0).is_empty());
        }
    }

    #[test]
    fn manual_selection_reads_only_fresh_running_observations() {
        let archive = include_bytes!("../../../../test/fixtures/wolfx_jma_detail_20261119/jma_earthquake_detail.original.json");
        let mut feed = DetailFeed::default();
        feed.start(0, &mut vec![]);
        feed.response(
            &json!({"id":1,"status":200,"bodyBase64":STANDARD.encode(archive),"nowUs":1}),
            1,
        );
        let events = feed.publish(i64::MAX / 2, 0);
        let event = events
            .iter()
            .find(|e| e["eventId"] == "20261119022225")
            .unwrap();
        let descriptor = json!({
            "$quakeSource":"wolfx","eventId":event["eventId"],"originTime":event["originTime"],
            "hypocenter":event["hypocenter"],"lat":event["lat"],"lng":event["lng"],
            "magnitude":event["magnitude"],"depth":event["depth"]
        });
        assert_eq!(feed.matching_observation(&descriptor, 1), event["warnArea"]);
        let mut wrong = descriptor.clone();
        wrong["eventId"] = json!("20261119022226");
        assert_eq!(feed.matching_observation(&wrong, 1), Value::Null);
        assert_eq!(
            feed.matching_observation(&descriptor, POLL + 1),
            Value::Null
        );
        feed.stop(&mut vec![]);
        assert_eq!(feed.matching_observation(&descriptor, 1), Value::Null);
    }

    #[test]
    fn live_starts_and_publishes_while_manual_request_is_pending() {
        let archive = include_bytes!("../../../../test/fixtures/wolfx_jma_detail_20261119/jma_earthquake_detail.original.json");
        let body = STANDARD.encode(archive);
        let mut feed = DetailFeed::default();
        let mut actions = vec![];
        feed.lookup(&json!({"id":10,"nowUs":0,"summary":{}}), 0, &mut actions);
        assert_eq!(actions, vec![json!({"op":"get","id":1})]);
        actions.clear();
        feed.start(1, &mut actions);
        assert_eq!(actions, vec![json!({"op":"get","id":2})]);
        actions.clear();
        let status = feed.response(&json!({"id":2,"status":200,"bodyBase64":body,"nowUs":2}), 2);
        assert_eq!(status, "snapshot");
        assert!(!feed.publish(i64::MAX / 2, 0).is_empty());
        feed.finish_response(&mut actions, status);
        assert!(
            actions.is_empty(),
            "live completion must not drain manual waiters"
        );
        let status = feed.response(&json!({"id":1,"status":200,"bodyBase64":body,"nowUs":3}), 3);
        assert_eq!(status, "manual");
        feed.finish_response(&mut actions, status);
        assert_eq!(actions, vec![json!({"op":"match","id":10,"warnArea":null})]);
        assert!(feed.publish(i64::MAX / 2, 0).is_empty());
        assert_eq!(feed.deadline(), Some(POLL + 1));
    }

    #[test]
    fn cold_and_live_waiters_share_requests_and_only_live_publishes() {
        let archive = include_bytes!("../../../../test/fixtures/wolfx_jma_detail_20261119/jma_earthquake_detail.original.json");
        let body = STANDARD.encode(archive);
        let mut feed = DetailFeed::default();
        let mut actions = vec![];
        feed.start(0, &mut actions);
        assert_eq!(
            feed.response(&json!({"id":1,"status":200,"bodyBase64":body,"nowUs":1}), 1),
            "snapshot"
        );
        let events = feed.publish(i64::MAX / 2, 0);
        let event = events
            .iter()
            .find(|e| e["eventId"] == "20261119022225" && e["isJmaLpgm"] != true)
            .unwrap();
        let descriptor = json!({
            "$quakeSource":"wolfx","eventId":event["eventId"],"originTime":event["originTime"],
            "hypocenter":event["hypocenter"],"lat":event["lat"],"lng":event["lng"],
            "magnitude":event["magnitude"],"depth":event["depth"]
        });
        let expected = event["warnArea"].clone();
        let query = |id, now| json!({"id":id,"nowUs":now,"summary":descriptor});
        actions.clear();
        feed.tick(POLL, &mut actions);
        feed.lookup(&query(1, POLL), POLL, &mut actions);
        feed.lookup(&query(2, POLL), POLL, &mut actions);
        assert_eq!(actions, vec![json!({"op":"get","id":2})]);
        let status = feed.response(&json!({"id":2,"status":500}), POLL + 1);
        actions.clear();
        feed.finish_response(&mut actions, status);
        assert_eq!(
            actions,
            vec![
                json!({"op":"match","id":1,"warnArea":expected}),
                json!({"op":"match","id":2,"warnArea":expected})
            ]
        );

        feed.stop(&mut actions);
        actions.clear();
        feed.lookup(&query(3, POLL + 2), POLL + 2, &mut actions);
        feed.lookup(&query(4, POLL + 2), POLL + 2, &mut actions);
        assert_eq!(actions, vec![json!({"op":"get","id":3})]);
        let status = feed.response(
            &json!({"id":3,"status":200,"bodyBase64":body,"nowUs":POLL+3}),
            POLL + 3,
        );
        assert_eq!(status, "manual");
        assert!(feed.publish(i64::MAX / 2, 0).is_empty());
        actions.clear();
        feed.finish_response(&mut actions, status);
        assert_eq!(
            actions,
            vec![
                json!({"op":"match","id":3,"warnArea":expected}),
                json!({"op":"match","id":4,"warnArea":expected})
            ]
        );
        actions.clear();
        feed.lookup(&query(5, POLL + 4), POLL + 4, &mut actions);
        assert_eq!(
            actions,
            vec![json!({"op":"match","id":5,"warnArea":expected})]
        );
        actions.clear();
        feed.lookup(&query(6, POLL * 2 + 3), POLL * 2 + 3, &mut actions);
        assert_eq!(actions, vec![json!({"op":"get","id":4})]);
    }

    #[test]
    fn archived_snapshot_304_failure_and_digest_leave_original_rows() {
        let archived = include_bytes!("../../../../test/fixtures/wolfx_jma_detail_20261119/jma_earthquake_detail.original.json");
        let mut feed = DetailFeed::default();
        let mut actions = vec![];
        feed.start(0, &mut actions);
        assert_eq!(
            feed.response(
                &json!({"id":1,"status":200,"bodyBase64":STANDARD.encode(archived),"nowUs":1}),
                1
            ),
            "snapshot"
        );
        let before = feed.snapshot(1);
        assert_eq!(before["fresh"], true);
        let target: Vec<_> = before["body"]["reports"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|r| r["eventId"] == "20261119022225")
            .map(|r| r["report"]["product"].as_str().unwrap())
            .collect();
        assert_eq!(target, ["VXSE53", "VXSE62"]);
        feed.tick(POLL, &mut actions);
        assert_eq!(
            feed.response(&json!({"id":2,"status":304,"nowUs":POLL}), POLL + 1),
            "notModified"
        );
        assert_eq!(feed.snapshot(POLL + 1), before);
        feed.tick(POLL * 2, &mut actions);
        assert_eq!(
            feed.response(&json!({"id":3,"status":500}), POLL * 2 + 1),
            "httpError"
        );
        assert_eq!(feed.snapshot(POLL * 2 + 1)["body"], before["body"]);
        assert_eq!(feed.snapshot(POLL * 2 + 1)["fresh"], false);
        feed.tick(POLL * 3, &mut actions);
        assert_eq!(
            feed.response(
                &json!({"id":4,"status":200,"bodyBase64":STANDARD.encode(archived),"nowUs":POLL*3}),
                POLL * 3 + 1
            ),
            "unchanged"
        );
        assert_eq!(feed.snapshot(POLL * 3 + 1), before);
    }
}
