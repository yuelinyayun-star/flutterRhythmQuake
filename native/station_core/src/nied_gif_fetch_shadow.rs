//! Controlled NIED fetch scheduler on the existing shadow station owner.
//! Returns transport intents and accepts fixtures in place of a real transport.
use super::{Shadow, Update, MAX_STAMP_MS, STANDARD};
use base64::Engine as _;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;

const SECOND: i64 = 1000;
const JST: i64 = 9 * 3600 * SECOND;
const ANCHOR_REFRESH: i64 = 15 * SECOND;
const RECOVERY_RETRY: i64 = 3 * SECOND;
const LAYERS: [&str; 4] = ["jma_s", "acmap_s", "vcmap_s", "dcmap_s"];

#[derive(Clone, Copy)]
enum Purpose {
    Metadata { needed: bool, recovery: bool },
    Surface { index: usize, stamp: i64 },
    Physical(usize),
}
struct Attempt {
    stamp: i64,
    result: Option<Value>,
}
struct Pass {
    frames: Vec<Attempt>,
    forward: bool,
    cursor: usize,
    fetched: bool,
}
struct Motion {
    token: u64,
    result: [Option<Value>; 3],
}

#[derive(Default)]
pub(super) struct Fetch {
    running: bool,
    kmoni: bool,
    replay: Option<(i64, i64)>,
    generation: u64,
    next_token: u64,
    sequence: u64,
    elapsed: i64,
    pending: BTreeMap<u64, Purpose>,
    pass: Option<Pass>,
    motion: Option<Motion>,
    events: Vec<Value>,
    sync_at: Option<i64>,
    metadata_at: Option<i64>,
    metadata_token: Option<u64>,
    anchor: Option<(i64, i64)>,
    progress_at: i64,
    recovering: bool,
    delay: i64,
}
impl Fetch {
    #[cfg(windows)]
    pub(super) fn is_running(&self) -> bool {
        self.running
    }
    #[cfg(windows)]
    pub(super) fn local_http_state(&self) -> (u64, u64, i64, Vec<Value>) {
        (
            self.sequence,
            self.generation,
            self.elapsed,
            self.events.clone(),
        )
    }
    pub(super) fn view(&self) -> Value {
        json!({"sequence":self.sequence,"running":self.running,"events":self.events})
    }

    pub(super) fn command(
        &mut self,
        op: &str,
        v: &Value,
        clock: i64,
        owner: &mut Shadow,
    ) -> Option<Update> {
        let generation = v["generation"].as_u64()?;
        let elapsed = v["elapsedMs"]
            .as_i64()
            .filter(|n| (0..=MAX_STAMP_MS).contains(n))?;
        if self.sequence > 0 && elapsed < self.elapsed && op != "nied_gif_fetch_stop" {
            return None;
        }
        // Stop is a lifecycle barrier, not an observation. Never reject it
        // just because it crosses the Rust fixture clock's latest tick.
        let elapsed = elapsed.max(self.elapsed);
        if op == "nied_gif_fetch_reply" {
            let token = v["request"].as_u64()?;
            if !self.running || generation != self.generation || !self.pending.contains_key(&token)
            {
                return None;
            }
        }
        self.events.clear();
        self.elapsed = elapsed;
        let result = match op {
            "nied_gif_fetch_configure" if generation > self.generation => {
                let replay = if v["replayStartMs"].is_null() {
                    None
                } else {
                    Some((
                        v["replayStartMs"]
                            .as_i64()
                            .filter(|t| (0..=MAX_STAMP_MS).contains(t))?,
                        v["stepSeconds"].as_i64().unwrap_or(1).clamp(1, 60) * SECOND,
                    ))
                };
                self.cancel_all();
                if !self.running {
                    self.sync_at = None;
                }
                self.running = true;
                self.generation = generation;
                self.kmoni = v["source"] == "kmoni";
                self.replay = replay;
                self.anchor = None;
                self.recovering = false;
                self.progress_at = elapsed;
                self.delay = 0;
                owner.reset_for_fetch(generation, self.replay.is_some());
                #[cfg(all(windows, debug_assertions))]
                if let Some(lab) = &mut owner.detection_lab {
                    lab.wall_clock(v["detectionWallShiftMs"].as_i64().unwrap_or(0));
                }
                self.tick(clock, owner.previous);
                Update::Seek
            }
            "nied_gif_fetch_stop" if self.running && generation > self.generation => {
                self.cancel_all();
                self.running = false;
                self.generation = generation;
                owner.reset_for_fetch(generation, self.replay.is_some());
                owner.physical.as_mut()?.for_inference = false;
                Update::FetchStopped
            }
            "nied_gif_fetch_tick" if generation == self.generation && self.running => {
                self.tick(clock, owner.previous);
                Update::TransportEffects
            }
            "nied_gif_fetch_reply" if self.running && generation == self.generation => {
                let token = v["request"].as_u64()?;
                let purpose = self.pending.remove(&token)?;
                self.reply(token, purpose, &v["body"], clock, owner)?
            }
            _ => return None,
        };
        self.sequence += 1;
        Some(result)
    }

    fn cancel_all(&mut self) {
        self.events.extend(
            self.pending
                .keys()
                .map(|id| json!({"kind":"cancel","request":id})),
        );
        self.pending.clear();
        self.metadata_at = None;
        self.metadata_token = None;
        self.motion = None;
        self.pass = None;
    }

    fn event(&mut self, event: Value) {
        self.events.push(event);
    }

    fn base(&self) -> &'static str {
        if self.kmoni {
            "http://www.kmoni.bosai.go.jp"
        } else {
            "https://www.lmoni.bosai.go.jp/img_svr"
        }
    }
    fn url(&self, stamp: i64, lane: usize) -> String {
        let key: String = super::super::iso(stamp + JST)
            .chars()
            .take(19)
            .filter(|c| c.is_ascii_digit())
            .collect();
        let day = &key[..8];
        let layer = LAYERS[lane];
        format!(
            "{}/data/map_img/RealTimeImg/{layer}/{day}/{key}.{layer}.gif",
            self.base()
        )
    }
    fn request(&mut self, kind: &str, url: String, purpose: Purpose) -> u64 {
        self.next_token += 1;
        let id = self.next_token;
        self.pending.insert(id, purpose);
        self.event(json!({"kind":kind,"url":url,"request":id,"phaseTimeoutMs":3000}));
        id
    }

    fn begin_recovery(&mut self) {
        if self.recovering {
            return;
        }
        self.recovering = true;
        self.metadata_at = None;
        // Any old background refresh cannot replace the recovered anchor.
        if let Some(token) = self.metadata_token.take() {
            self.pending.remove(&token);
            self.event(json!({"kind":"cancel","request":token}));
        }
        self.event(json!({"kind":"rotateTransport"}));
    }

    fn tick(&mut self, corrected_utc: i64, previous: Option<i64>) {
        if self.pass.is_some()
            || self
                .metadata_token
                .and_then(|id| self.pending.get(&id))
                .is_some_and(|p| matches!(p, Purpose::Metadata { needed: true, .. }))
        {
            return;
        }
        if let Some((stamp, step)) = self.replay {
            self.replay = Some((stamp.saturating_add(step), step));
            self.pass(vec![stamp], false);
            return;
        }
        if !self.recovering && self.elapsed - self.progress_at >= RECOVERY_RETRY {
            self.begin_recovery();
        }

        let interval = if self.recovering { 30 } else { 300 } * SECOND;
        if self.sync_at.is_none_or(|t| self.elapsed - t >= interval) {
            self.sync_at = Some(self.elapsed);
            self.event(json!({"kind":"clock"}));
        }

        let due = self.metadata_at.is_none_or(|t| {
            self.elapsed - t
                >= if self.recovering {
                    RECOVERY_RETRY
                } else {
                    ANCHOR_REFRESH
                }
        });
        if due {
            let needed = self.recovering || self.anchor.is_none();
            self.metadata_at = Some(self.elapsed);
            let url = format!(
                "{}/webservice/server/pros/latest.json?_={corrected_utc}",
                self.base()
            );
            if let Some(token) = self.metadata_token {
                self.pending.remove(&token);
            }
            self.metadata_token = Some(self.request(
                "metadata",
                url,
                Purpose::Metadata {
                    needed,
                    recovery: self.recovering,
                },
            ));
            if needed {
                return;
            }
        }
        if self.recovering {
            return;
        }
        self.live_pass(corrected_utc, previous);
    }

    fn live_pass(&mut self, corrected_utc: i64, previous: Option<i64>) {
        let (latest, projected) = match self.anchor {
            Some((latest, at)) => (
                latest,
                latest + ((self.elapsed - at - self.delay).max(0) / SECOND) * SECOND,
            ),
            None => (corrected_utc - self.delay, corrected_utc - self.delay),
        };
        let target = latest.max(projected);
        let mut candidates = Vec::new();
        if let Some(prev) = previous {
            if latest - prev > 10 * SECOND {
                candidates.push(latest);
            } else {
                let t = if latest > prev { latest } else { target };
                candidates.extend((1..=3).map(|i| prev + i * SECOND).take_while(|p| *p <= t));
            }
        } else {
            candidates.push(latest);
            let ahead = ((target - latest) / SECOND).clamp(0, 12);
            if ahead > 0 {
                candidates.extend((1..=ahead).rev().map(|i| latest + i * SECOND));
            }
            candidates.extend((1..=2).map(|i| latest - i * SECOND));
        }
        candidates.truncate(3);
        let forward = candidates.len() >= 2 && candidates.windows(2).all(|w| w[1] > w[0]);
        self.pass(candidates, forward);
    }

    fn pass(&mut self, times: Vec<i64>, forward: bool) {
        if times.is_empty() {
            return;
        }
        let count = times.len();
        self.pass = Some(Pass {
            frames: times
                .into_iter()
                .map(|stamp| Attempt {
                    stamp,
                    result: None,
                })
                .collect(),
            forward,
            cursor: 0,
            fetched: false,
        });
        for i in 0..if forward { count } else { 1 } {
            self.request_surface(i);
        }
    }

    fn request_surface(&mut self, index: usize) {
        let stamp = self.pass.as_ref().unwrap().frames[index].stamp;
        self.request(
            "fetch",
            self.url(stamp, 0),
            Purpose::Surface { index, stamp },
        );
    }

    fn queue_motion(&mut self, stamp: i64, receipt: i64, owner: &mut Shadow) {
        if self.motion.is_some()
            || (self.replay.is_some() && !owner.physical.as_ref().unwrap().for_inference)
        {
            return;
        }
        let token = self.next_token + 1;
        if owner
            .input(
                &json!({"type":"nied_gif_physical_begin","generation":self.generation,
                         "request":token,"dataTimeMs":stamp}),
                receipt,
            )
            .is_none()
        {
            return;
        }
        self.motion = Some(Motion {
            token,
            result: [None, None, None],
        });
        for i in 0..3 {
            self.request("fetch", self.url(stamp, i + 1), Purpose::Physical(i));
        }
    }

    fn reply(
        &mut self,
        token: u64,
        purpose: Purpose,
        body: &Value,
        clock: i64,
        owner: &mut Shadow,
    ) -> Option<Update> {
        match purpose {
            Purpose::Metadata { needed, recovery } => {
                if self.metadata_token != Some(token) {
                    return None;
                }
                self.metadata_token = None;
                let latest = body
                    .as_str()
                    .and_then(|s| serde_json::from_str::<Value>(s).ok())
                    .and_then(|data| {
                        let t = data["latest_time"].as_str()?;
                        if t.len() != 19
                            || !(t.as_bytes()[4] == b'/'
                                && t.as_bytes()[7] == b'/'
                                && t.as_bytes()[10] == b' '
                                && t.as_bytes()[13] == b':'
                                && t.as_bytes()[16] == b':')
                        {
                            return None;
                        }
                        super::super::timestamp(&data["latest_time"], false, JST)
                    });
                if let Some(time) = latest {
                    self.anchor = Some((time, self.elapsed));
                    if recovery {
                        self.delay = 0;
                        if owner.previous.is_none_or(|p| time > p) {
                            self.pass(vec![time], false);
                        }
                    } else if needed {
                        self.live_pass(clock, owner.previous);
                    }
                } else if needed && !recovery {
                    // The input clock here is already the fake transport's
                    // corrected time. This does not run or measure NTP.
                    self.live_pass(clock, owner.previous);
                }
                Some(Update::TransportEffects)
            }
            Purpose::Surface { index, stamp } => {
                let pass = self.pass.as_mut()?;
                let frame = pass.frames.get_mut(index)?;
                if frame.stamp != stamp {
                    return None;
                }
                frame.result = Some(body.clone());
                if pass.forward && pass.frames.iter().any(|f| f.result.is_none()) {
                    return Some(Update::TransportEffects);
                }
                self.drain_surface(clock, owner)
            }
            Purpose::Physical(lane) => {
                let motion = self.motion.as_mut()?;
                motion.result[lane] = Some(body.clone());
                if motion.result.iter().any(Option::is_none) {
                    return Some(Update::TransportEffects);
                }
                let completed = self.motion.take()?;
                let layers = completed
                    .result
                    .map(|v| v.filter(Value::is_string).unwrap_or(Value::Null));
                let update = owner.input(
                    &json!({"type":"nied_gif_physical_end","generation":self.generation,
                                "request":completed.token,"layers":layers}),
                    clock,
                )?;
                if matches!(update, Update::PhysicalPublish) {
                    self.station_publication(owner);
                }
                Some(Update::TransportEffects)
            }
        }
    }

    fn station_publication(&mut self, owner: &mut Shadow) {
        let useful = owner
            .physical
            .as_ref()
            .unwrap()
            .stations
            .iter()
            .filter(|row| matches!(row[0], super::LaneObservation::Value { .. }))
            .count();
        let revision = owner.record_observation_publication();
        self.event(
            json!({"kind":"publish","stamp":owner.previous,"validPga":useful,
                          "publicationRevision":revision}),
        );
    }

    fn drain_surface(&mut self, clock: i64, owner: &mut Shadow) -> Option<Update> {
        let mut pass = self.pass.take()?;
        let mut published_count = 0;
        let mut final_stamp = None;
        while let Some(attempt) = pass.frames.get_mut(pass.cursor) {
            let stamp = attempt.stamp;
            let Some(bytes) = attempt.result.take() else {
                self.pass = Some(pass);
                self.request_surface(self.pass.as_ref()?.cursor);
                return Some(final_stamp.map_or(Update::TransportEffects, |stamp| {
                    Update::FetchFrames {
                        stamp,
                        count: published_count,
                    }
                }));
            };
            pass.cursor += 1;
            #[cfg(all(test, windows))]
            if self.replay.is_some() && bytes.is_null() {
                if let Some(archive) = &owner.archive_probe {
                    archive.log(stamp, &self.url(stamp, 0), false);
                }
            }
            if owner
                .input(
                    &json!({"type":"nied_gif_surface","generation":self.generation,
                                      "dataTimeMs":stamp,"gifBase64":bytes}),
                    clock,
                )
                .is_some()
            {
                pass.fetched = true;
                self.recovering = false;
                self.progress_at = self.elapsed;
                self.delay = (self.delay - 100).max(0);
                let replay = self.replay.is_some();
                if replay {
                    self.station_publication(owner);
                }
                if !pass.forward || pass.cursor == pass.frames.len() {
                    self.queue_motion(stamp, clock, owner);
                }
                if let Some(decoded) = bytes.as_str().and_then(|s| STANDARD.decode(s).ok()) {
                    #[cfg(all(test, windows))]
                    if let Some(archive) = &owner.archive_probe {
                        archive.accepted(stamp, &self.url(stamp, 0), &decoded);
                    }
                    let hash = format!("{:x}", Sha256::digest(&decoded));
                    self.event(
                        json!({"kind":"record","stamp":stamp,"layer":"jma_s","sha256":hash}),
                    );
                }
                if !replay {
                    self.station_publication(owner);
                }
                final_stamp = Some(stamp);
                published_count += 1;
                if !pass.forward {
                    break;
                }
            }
        }
        if !pass.fetched && self.replay.is_none() {
            self.delay = (self.delay + 100).min(5000);
            if owner.previous.is_some() {
                self.begin_recovery();
            }
        }
        Some(
            final_stamp.map_or(Update::TransportEffects, |stamp| Update::FetchFrames {
                stamp,
                count: published_count,
            }),
        )
    }
}
