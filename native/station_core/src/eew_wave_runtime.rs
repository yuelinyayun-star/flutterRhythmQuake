//! One optional subscription to the unified worker, not a per-frame query.
//! `watchWaves` carries view preferences, never elapsed time or computed distances.
//! Event identity, revision selection, clock, replay and removal all come from
//! Engine. This projection is read-only with respect to effects and admission.
use crate::{
    travel_times::{Cursor, Phase, Tables, SWITCH_KM},
    unified_event_policy::{b, i, instant, n, s, SECOND},
};
use serde_json::{json, Value};
use std::{collections::HashMap, f64::consts::PI};

mod sasmex;
mod sasmex_catalog;

#[cfg(test)]
mod tests;

#[derive(Clone, Copy)]
struct Position {
    lat: f64,
    lng: f64,
}

impl Position {
    fn read(v: &Value) -> Option<Self> {
        let lat = n(v, "lat");
        let lng = n(v, "lng");
        (lat.abs() <= 90.0 && lng.abs() <= 180.0).then_some(Self { lat, lng })
    }

    // Match QuakeCalculator.haversineDistance, including argument order.
    fn distance(self, other: Self) -> f64 {
        let lat = (other.lat - self.lat) * PI / 180.0;
        let lng = (other.lng - self.lng) * PI / 180.0;
        let x = (lat / 2.0).sin();
        let y = (lng / 2.0).sin();
        let a = x * x + (self.lat * PI / 180.0).cos() * (other.lat * PI / 180.0).cos() * y * y;
        6371.0 * (2.0 * a.sqrt().atan2((1.0 - a).sqrt()))
    }
}

struct Front {
    local: Cursor<'static>,
    distant: Cursor<'static>,
}

impl Front {
    fn radius(&mut self, elapsed: f64) -> f64 {
        let km = self.local.sample(elapsed).1;
        if km > SWITCH_KM {
            self.distant.sample(elapsed).1
        } else {
            km
        }
    }
}

struct Track {
    fronts: [Front; 2],
    arrival: Option<[f64; 2]>,
    live: bool,
}

impl Track {
    fn new(t: &'static Tables, depth: f64, position: Position, receiver: Option<Position>) -> Self {
        let fronts = [Phase::P, Phase::S].map(|phase| Front {
            local: t.jma.curve(phase, depth).cursor(),
            distant: t.jb.curve(phase, depth).cursor(),
        });
        let arrival = receiver
            .map(|r| position.distance(r))
            .filter(|km| *km > 0.0 && km.is_finite())
            .map(|km| t.arrivals(depth, km));
        Self {
            fronts,
            arrival,
            live: true,
        }
    }
}

enum Loading {
    Cold,
    Pending,
    Ready(&'static Tables),
    Failed(&'static str),
}

#[derive(Default)]
struct MaskDisplay {
    next: Option<i64>,
    tokens: Vec<i64>,
    rows: Vec<Value>,
    last_now: Option<i64>,
}

impl MaskDisplay {
    fn events(active: &[Value]) -> impl Iterator<Item = &Value> {
        active
            .iter()
            .filter(|e| s(e, "source") == "sasmex" && b(e, "isEew"))
    }

    fn needs_sample(&self, active: &[Value], clock: i64, now: i64) -> bool {
        if self.last_now.is_some_and(|last| last > now) {
            return true;
        }
        self.next.is_some_and(|due| clock >= due)
            || !Self::events(active)
                .map(|e| i(e, "$token"))
                .eq(self.tokens.iter().copied())
    }

    fn sample(&mut self, active: &[Value], clock: i64, now: i64) {
        self.last_now = Some(now);
        self.tokens.clear();
        self.rows.clear();
        for event in Self::events(active) {
            let token = i(event, "$token");
            self.tokens.push(token);
            let Some(mut origin) = instant(event, "originTime") else {
                continue;
            };
            if !s(event, "$replaySessionId").is_empty() {
                origin = origin.saturating_add(i(event, "$replayOffsetUs"));
            }
            let elapsed = (now.saturating_sub(origin) / 1000) as f64 / 1000.0;
            let view = sasmex::state_mask(
                elapsed,
                event["sourcePayload"]["severity"].as_str(),
                b(event, "isHistory"),
                b(event, "isCanceled"),
                n(event, "lat"),
                n(event, "lng"),
            );
            if let Some(severe) = view {
                if let Some(index) = sasmex_catalog::index(
                    &event["sourcePayload"],
                    (n(event, "lng"), n(event, "lat")),
                ) {
                    self.rows
                        .push(json!({"token":token,"severe":severe,"index":index}));
                }
            }
        }
        self.next = if self.tokens.is_empty() {
            None
        } else {
            let due = self.next.unwrap_or(clock);
            Some(if clock < due {
                due
            } else {
                clock + SECOND - (clock - due) % SECOND
            })
        };
    }
}

struct OrdinaryClock {
    offset_ms: i64,
    sampled_us: Option<i64>,
    // Frozen wall for manual, offline acceptance; actual workers read OS UTC.
    manual_wall: Option<(i64, i64)>,
}

impl OrdinaryClock {
    fn read(command: &Value, worker_clock: i64) -> Option<Self> {
        let sample = command.get("ordinaryClock")?.as_object()?;
        Some(Self {
            offset_ms: sample.get("offsetMs").and_then(Value::as_i64).unwrap_or(0),
            sampled_us: sample.get("sampleUs").and_then(Value::as_i64),
            manual_wall: sample.get("wallUs").and_then(Value::as_i64).map(|wall| (wall, worker_clock)),
        })
    }

    fn at(&self, worker_clock: i64) -> i64 {
        let now_us = self.manual_wall.map_or_else(wall_now_us, |(wall, reference)| {
            wall.saturating_add(worker_clock.saturating_sub(reference))
        });
        if self.sampled_us.is_some_and(|sample| {
            crate::background_api_policy::ntp_sample_is_usable(now_us, sample)
        }) {
            now_us.saturating_add(self.offset_ms.saturating_mul(1000))
        } else {
            now_us
        }
    }
}

fn wall_now_us() -> i64 {
    use std::time::{SystemTime, UNIX_EPOCH};
    match SystemTime::now().duration_since(UNIX_EPOCH) {
        Ok(span) => i64::try_from(span.as_micros()).unwrap_or(i64::MAX),
        Err(error) => -i64::try_from(error.duration().as_micros()).unwrap_or(i64::MAX),
    }
}

pub(crate) struct WaveDisplay {
    ordinary_clock: Option<OrdinaryClock>,
    receiver: Option<Position>,
    include_sasmex: bool,
    mask: Option<MaskDisplay>,
    generation: u64,
    period_us: i64,
    next: Option<i64>,
    last_now: Option<i64>,
    tokens: Vec<i64>,
    tables: Loading,
    tracks: HashMap<i64, Track>,
}

impl WaveDisplay {
    #[cfg(test)]
    pub fn subscribe(command: &Value, generation: u64, old: Option<Self>) -> Option<Self> {
        Self::subscribe_at(command, generation, old, 0)
    }

    pub fn subscribe_at(command: &Value, generation: u64, old: Option<Self>, worker_clock: i64) -> Option<Self> {
        if !b(command, "enabled") {
            return None;
        }
        // Same 1/2/4 Hz buckets as EventAnimationClock. No work with zero tracks.
        let fps = n(command, "frameRate");
        let period_us = if fps <= 1.0 {
            SECOND
        } else if fps <= 2.0 {
            SECOND / 2
        } else {
            SECOND / 4
        };
        let (tables, previous_mask) = old.map_or((Loading::Cold, None), |o| (o.tables, o.mask));
        Some(Self {
            ordinary_clock: OrdinaryClock::read(command, worker_clock),
            receiver: Position::read(&command["receiver"]),
            include_sasmex: b(command, "includeSasmex"),
            mask: b(command, "includeSasmexState").then(|| previous_mask.unwrap_or_default()),
            generation,
            period_us,
            next: None,
            last_now: None,
            tokens: Vec::new(),
            // Repositioning an observer must not blank already loaded rings.
            tables,
            tracks: HashMap::new(),
        })
    }

    pub(crate) fn refresh_ordinary_clock(&mut self, command: &Value, clock: i64) {
        if let Some(anchor) = OrdinaryClock::read(command, clock) {
            self.ordinary_clock = Some(anchor);
            self.last_now = None;
        }
    }

    fn ordinary_now(&self, now_us: i64, clock: i64) -> i64 {
        self.ordinary_clock.as_ref().map_or(now_us, |clock_source| clock_source.at(clock))
    }

    pub fn next_deadline(&self) -> Option<i64> {
        self.next
            .into_iter()
            .chain(self.mask.as_ref().and_then(|mask| mask.next))
            .min()
    }

    fn relevant(&self, e: &Value) -> bool {
        // The shared map painter keeps projecting a cancelled ordinary
        // EEW while it remains active and its location is still known.
        // Missing coordinates are excluded below; only the independent
        // SASMEX propagation model explicitly suppresses cancelled rings.
        b(e, "isEew") && (self.include_sasmex || s(e, "source") != "sasmex")
    }

    /// Business traffic (catalog, history, unrelated data) must not increase
    /// the requested frame rate. Identity tokens are immutable per revision.
    #[cfg(test)]
    pub fn on_batch(&mut self, active: &[Value], clock: i64, now_us: i64) -> Option<Value> {
        self.on_batch_with_source_clock(active, clock, now_us, now_us)
    }

    pub fn on_batch_with_source_clock(
        &mut self,
        active: &[Value],
        clock: i64,
        now_us: i64,
        source_now: i64,
    ) -> Option<Value> {
        let due = self.next.is_some_and(|due| due <= clock)
            || self
                .mask
                .as_ref()
                .is_some_and(|mask| mask.needs_sample(active, clock, source_now));
        let ordinary_now = self.ordinary_now(now_us, clock);
        let same_clock = self.last_now.is_some_and(|t| ordinary_now >= t);
        if !due
            && same_clock
            && active
                .iter()
                .filter(|e| self.relevant(e))
                .map(|e| i(e, "$token"))
                .eq(self.tokens.iter().copied())
        {
            return None;
        }
        Some(self.project_with_source_clock(active, clock, now_us, source_now))
    }

    #[cfg(test)]
    pub fn project(&mut self, active: &[Value], clock: i64, now_us: i64) -> Value {
        self.project_with_source_clock(active, clock, now_us, now_us)
    }

    pub fn project_with_source_clock(
        &mut self,
        active: &[Value],
        clock: i64,
        now_us: i64,
        source_now: i64,
    ) -> Value {
        if let Some(mask) = &mut self.mask {
            if mask.needs_sample(active, clock, source_now) {
                mask.sample(active, clock, source_now);
            }
        }
        let ordinary_now = self.ordinary_now(now_us, clock);
        self.last_now = Some(ordinary_now);
        self.tokens.clear();
        let mut rows = Vec::with_capacity(self.tracks.len());
        for track in self.tracks.values_mut() {
            track.live = false;
        }
        let resolve = matches!(self.tables, Loading::Pending);
        for event in active {
            if !self.relevant(event) {
                continue;
            }
            let token = i(event, "$token");
            self.tokens.push(token);
            let Some(position) = Position::read(event) else {
                continue;
            };
            let Some(mut origin) = instant(event, "originTime") else {
                continue;
            };
            if !s(event, "$replaySessionId").is_empty() {
                origin = origin.saturating_add(i(event, "$replayOffsetUs"));
            }
            // Duration.inMilliseconds truncates toward zero, including on rewind.
            let wave_clock = if s(event, "source") == "sasmex" {
                now_us
            } else {
                ordinary_now
            };
            let elapsed = (wave_clock.saturating_sub(origin) / 1000) as f64 / 1000.0;
            if s(event, "source") == "sasmex" {
                // No travel tables, generic depth gate or ordinary cancellation semantics.
                let frame = sasmex::project(elapsed, b(event, "isWarn"), b(event, "isCanceled"));
                let started = frame.is_some();
                let progress = frame.as_ref().and_then(|_| {
                    self.receiver
                        .map(|receiver| position.distance(receiver))
                        .filter(|km| *km > 0.0 && km.is_finite())
                        .map(|km| [((km / 8.0) - 7.0).max(0.0), km / 5.0])
                        .map(|times| {
                            times.map(|t| {
                                if elapsed >= t {
                                    1.0
                                } else {
                                    (elapsed / t).clamp(0.0, 1.0)
                                }
                            })
                        })
                });
                let (p, s, camera) =
                    frame.map_or((0.0, 0.0, 0.0), |f| (f.p_km, f.s_km, f.camera_km));
                rows.push(json!({
                    "token":token,"started":started,"progress":progress,
                    "pRadiusKm":p,"sRadiusKm":s,"cameraRadiusKm":camera,
                    "arrivalSeconds":null,"countdown":[-1,-1],
                }));
                continue;
            }
            let depth = n(event, "depth");
            if !depth.is_finite() {
                continue;
            }
            if matches!(self.tables, Loading::Cold) {
                self.tables = Loading::Pending;
            } else if resolve && matches!(self.tables, Loading::Pending) {
                self.tables = match Tables::get() {
                    Ok(t) => Loading::Ready(t),
                    Err(reason) => Loading::Failed(reason),
                };
            }
            let (radii, camera, arrival, progress_times) = if let Loading::Ready(t) = self.tables {
                // Tokens refer to immutable event views. A revised depth obtains
                // a fresh token; retired cursors are dropped after this batch.
                let track = self
                    .tracks
                    .entry(token)
                    .or_insert_with(|| Track::new(t, depth, position, self.receiver));
                track.live = true;
                let km = if elapsed >= 0.0 {
                    track.fronts.each_mut().map(|f| f.radius(elapsed))
                } else {
                    [0.0; 2]
                };
                (km, km[0], track.arrival, track.arrival)
            } else {
                let factor = if depth > 0.0 {
                    (1.0 - (depth / 700.0) * 0.15).clamp(0.85, 1.0)
                } else {
                    1.0
                };
                let p = elapsed.max(0.0) * 6.0 * factor;
                // The camera estimates while waiting, the map only estimates on failure.
                let km = if matches!(self.tables, Loading::Failed(_)) {
                    [p, elapsed.max(0.0) * 3.5 * factor]
                } else {
                    [0.0; 2]
                };
                // The CPU receiver arc estimates arrival even while the
                // wave rings are waiting. The numeric countdown stays unset.
                let estimates = self
                    .receiver
                    .map(|r| position.distance(r))
                    .filter(|km| *km > 0.0 && km.is_finite())
                    .map(|km| [km / (6.0 * factor), km / (3.5 * factor)]);
                (km, p, None, estimates)
            };
            let [p, s] = radii.map(|r| if r > 0.0 && r <= 10_000.0 { r } else { 0.0 });
            let countdown = arrival.unwrap_or([0.0; 2]).map(|t| {
                if t > 0.0 && t.is_finite() {
                    (t - elapsed).floor().max(0.0) as i64
                } else {
                    -1
                }
            });
            let progress = progress_times.map(|times| {
                times.map(|t| {
                    if elapsed >= t {
                        1.0
                    } else {
                        (elapsed / t).clamp(0.0, 1.0)
                    }
                })
            });
            rows.push(json!({
                "token":token,"started":elapsed>=0.0,"progress":progress,
                "pRadiusKm":p,"sRadiusKm":s,
                "cameraRadiusKm": if elapsed > 0.0 && camera > 0.0 && camera.is_finite() {camera} else {0.0},
                "arrivalSeconds":arrival,"countdown":countdown,
            }));
        }
        self.tracks.retain(|_, t| t.live);
        // An unrelated event must not postpone the next tick. After a stall
        // skip missed frames, rather than bursting the worker's output queue.
        self.next = if rows.is_empty() {
            None
        } else if matches!(self.tables, Loading::Pending) {
            Some(clock)
        } else {
            let due = self.next.unwrap_or(clock);
            Some(if due > clock {
                due
            } else {
                clock + self.period_us - (clock - due) % self.period_us
            })
        };
        let (status, error) = match self.tables {
            Loading::Cold => ("cold", None),
            Loading::Pending => ("pending", None),
            Loading::Ready(_) => ("ready", None),
            Loading::Failed(reason) => ("failed", Some(reason)),
        };
        let mut payload =
            json!({"generation":self.generation,"status":status, "error": error, "rows":rows});
        if let Some(mask) = &self.mask {
            payload["sasmexMask"] = json!(mask.rows);
        }
        payload
    }
}

/// The normal camera asks at the instant its existing UI policy runs. This
/// entry point is intentionally not a wave subscription or a 4 Hz snapshot.
#[no_mangle]
pub extern "C" fn rq_eew_camera_radius(
    depth: f64,
    origin_us: i64,
    now_us: i64,
    tables_loaded: u8,
) -> f64 {
    let elapsed = ((i128::from(now_us) - i128::from(origin_us)) / 1000) as f64 / 1000.0;
    if elapsed <= 0.0 {
        return 0.0;
    }
    let radius = if tables_loaded != 0 {
        let Ok(tables) = Tables::get() else {
            return f64::NAN;
        };
        Front {
            local: tables.jma.curve(Phase::P, depth).cursor(),
            distant: tables.jb.curve(Phase::P, depth).cursor(),
        }
        .radius(elapsed)
    } else {
        let factor = if depth > 0.0 {
            (1.0 - (depth / 700.0) * 0.15).clamp(0.85, 1.0)
        } else {
            1.0
        };
        elapsed * 6.0 * factor
    };
    if radius.is_finite() && radius > 0.0 { radius } else { 0.0 }
}

#[derive(Default)]
pub struct CameraFollowGate {
    signature: Vec<u16>,
    minimum_since_us: Option<i64>,
    released: bool,
}

#[no_mangle]
pub extern "C" fn rq_eew_camera_follow_open() -> *mut CameraFollowGate {
    Box::into_raw(Box::<CameraFollowGate>::default())
}

#[no_mangle]
pub unsafe extern "C" fn rq_eew_camera_follow_close(gate: *mut CameraFollowGate) {
    if !gate.is_null() {
        drop(unsafe { Box::from_raw(gate) });
    }
}

#[no_mangle]
pub unsafe extern "C" fn rq_eew_camera_follow_sync(
    gate: *mut CameraFollowGate,
    keys: *const u8,
    len: usize,
    now_us: i64,
) -> u8 {
    let Some(gate) = (unsafe { gate.as_mut() }) else {
        return 2;
    };
    if keys.is_null() || len == 0 {
        return 2;
    }
    // Dart String equality/sort compare UTF-16 code units. Keep even
    // unpaired surrogate units and the prior signature join semantics.
    let Ok(mut keys) =
        serde_json::from_slice::<Vec<Vec<u16>>>(unsafe { std::slice::from_raw_parts(keys, len) })
    else {
        return 2;
    };
    keys.sort_unstable();
    keys.dedup();
    let mut signature = Vec::new();
    for (i, key) in keys.into_iter().enumerate() {
        if i != 0 {
            signature.push(u16::from(b'|'));
        }
        signature.extend(key);
    }
    if signature != gate.signature || signature.is_empty() {
        gate.signature = signature;
        gate.minimum_since_us = None;
        gate.released = false;
    }
    if !gate.signature.is_empty()
        && !gate.released
        && gate.minimum_since_us.is_some_and(|since| {
            i128::from(now_us) - i128::from(since) >= 10_000_000
        })
    {
        gate.released = true;
    }
    u8::from(gate.released)
}

#[no_mangle]
pub unsafe extern "C" fn rq_eew_camera_follow_note_zoom(
    gate: *mut CameraFollowGate,
    target: f64,
    minimum: f64,
    now_us: i64,
) {
    if let Some(gate) = unsafe { gate.as_mut() } {
        if !gate.signature.is_empty()
            && !gate.released
            && target <= minimum + 0.0001
            && gate.minimum_since_us.is_none()
        {
            gate.minimum_since_us = Some(now_us);
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn rq_eew_camera_follow_released(gate: *const CameraFollowGate) -> u8 {
    u8::from(unsafe { gate.as_ref() }.is_some_and(|gate| gate.released))
}

#[no_mangle]
pub extern "C" fn rq_eew_camera_focus_single(split: u8, selected: u8) -> u8 {
    u8::from(split != 0 && selected != 0)
}
