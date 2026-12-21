//! The actual hourly forecast state machine: location, poll, all four
//! request phases, timeout, stale generation and snapshot ownership.

use super::decode;
use crate::unified_event_policy::{dart_double, fixed};
use serde_json::{json, Value};
use std::collections::{HashMap, VecDeque};

const REFRESH_MS: u64 = 600_000;
const TIMEOUT_MS: u64 = 15_000;

#[derive(Clone, Copy)]
pub(super) struct Clock {
    pub elapsed: u64,
    pub wall: i64,
}

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
struct Deadline {
    at: u64,
    order: u64,
}

#[derive(Clone)]
struct DataValue {
    id: u64,
    value: Value,
}

#[derive(Clone, Default)]
struct Data {
    area: String,
    name: String,
    hours: Option<DataValue>,
    outlook: Option<DataValue>,
    current: Option<DataValue>,
    rain: Option<DataValue>,
}

#[derive(Clone, Copy)]
enum Stage {
    Lookup,
    Forecast,
    Current,
    Rain,
}

struct Request {
    id: u64,
    origin_generation: u64,
    call: u64,
    coordinates: (f64, f64),
    stage: Stage,
    deadline: Deadline,
    previous: Data,
    candidate: Data,
}

#[derive(Default)]
pub(super) struct Runtime {
    pub output: VecDeque<Value>,
    location: Option<(f64, f64)>,
    generation: u64,
    loaded_at: Option<i64>,
    poll: Option<Deadline>,
    pending: HashMap<u64, Request>,
    snapshot: Data,
    serial: u64,
    order: u64,
}

impl Runtime {
    fn emit(&mut self, message: Value) {
        self.output.push_back(message);
    }

    fn done(&mut self, call: u64) {
        if call != 0 {
            self.emit(json!({"type":"done","call":call}));
        }
    }

    fn publish(&mut self, data: Data, loading: bool, failed: bool, current_loading: bool) {
        let wire = |field: &Option<DataValue>| -> Value {
            field
                .as_ref()
                .map_or(Value::Null, |field| json!([field.id, field.value]))
        };
        self.emit(json!({
            "type":"snapshot",
            "areaId":data.area,
            "areaName":data.name,
            "loading":loading,
            "failed":failed,
            "currentLoading":current_loading,
            "hours":wire(&data.hours),
            "outlook":wire(&data.outlook),
            "current":wire(&data.current),
            "rain":wire(&data.rain)
        }));
        self.snapshot = data;
    }

    fn reset(&mut self) {
        self.snapshot = Data::default();
        self.emit(json!({"type":"reset"}));
    }
    fn deadline(&mut self, now: u64, interval: u64) -> Deadline {
        self.order = self.order.wrapping_add(1);
        Deadline {
            at: now.saturating_add(interval),
            order: self.order,
        }
    }

    pub fn start(&mut self, location: (f64, f64), now: Clock, call: u64) {
        if !location.0.is_finite()
            || !location.1.is_finite()
            || location.0.abs() > 90.0
            || location.1.abs() > 180.0
        {
            self.pause(true);
            self.done(call);
            return;
        }
        if self.location != Some(location) {
            self.generation = self.generation.wrapping_add(1);
            self.location = Some(location);
            self.loaded_at = None;
            self.reset();
        }
        if self.poll.is_none() {
            self.poll = Some(self.deadline(now.elapsed, REFRESH_MS));
        }
        if self
            .loaded_at
            .is_none_or(|stamp| now.wall.saturating_sub(stamp) >= REFRESH_MS as i64)
        {
            self.refresh(now, call);
        } else {
            self.done(call);
        }
    }

    pub fn pause(&mut self, clear: bool) {
        self.poll = None;
        self.generation = self.generation.wrapping_add(1);
        if clear {
            self.location = None;
            self.loaded_at = None;
            self.reset();
        }
        // Existing pause does not abort in-flight HTTP; its response or timeout
        // ends the old caller but cannot publish after this generation change.
    }

    pub fn refresh(&mut self, now: Clock, call: u64) {
        let Some(location) = self.location.filter(|_| self.poll.is_some()) else {
            self.done(call);
            return;
        };
        if self
            .pending
            .values()
            .any(|inflight| inflight.origin_generation == self.generation)
        {
            self.done(call);
            return;
        }
        let previous = self.snapshot.clone();
        self.publish(previous.clone(), true, false, true);
        let stage = if previous.area.is_empty() {
            Stage::Lookup
        } else {
            Stage::Forecast
        };
        let request = Request {
            id: 0,
            origin_generation: self.generation,
            call,
            coordinates: location,
            stage,
            deadline: Deadline { at: 0, order: 0 },
            previous: previous.clone(),
            candidate: previous,
        };
        self.get(request, stage, now);
    }

    fn get(&mut self, mut request: Request, stage: Stage, now: Clock) {
        self.serial = self.serial.wrapping_add(1);
        request.id = self.serial;
        request.stage = stage;
        request.deadline = self.deadline(now.elapsed, TIMEOUT_MS);
        let area = &request.candidate.area;
        let (lat, lon) = request.coordinates;
        let (host, path, query) = match stage {
            Stage::Lookup => (
                "d4.weather.com.cn",
                "/geong/v1/api".to_owned(),
                json!({"params": format!(
                    "{{\"method\":\"stationinfo\",\"lat\":{},\"lng\":{},\"callback\":\"getData\"}}",
                    dart_double(lat), dart_double(lon)
                )}),
            ),
            Stage::Forecast => (
                "d1.weather.com.cn",
                format!("/wap_40d/{area}.html"),
                json!({}),
            ),
            Stage::Current => (
                "d1.weather.com.cn",
                format!("/sk_2d/{area}.html"),
                json!({}),
            ),
            Stage::Rain => (
                "d3.weather.com.cn",
                "/webgis_rain_new/webgis/minute".into(),
                json!({"lat":fixed(lat,4),"lon":fixed(lon,4)}),
            ),
        };
        let id = request.id;
        self.pending.insert(id, request);
        self.emit(json!({"type":"get","id":id,"host":host,"path":path,"query":query}));
    }

    pub fn reply(&mut self, id: u64, status: u32, bytes: &[u8], now: Clock) {
        if let Some(request) = self.pending.remove(&id) {
            self.reduce(request, status, bytes, now);
        }
    }

    fn failed(&mut self, mut request: Request) {
        request.previous.current = None;
        self.publish(request.previous, false, true, false);
        self.done(request.call);
    }

    fn reduce(&mut self, mut request: Request, status: u32, bytes: &[u8], now: Clock) {
        if request.origin_generation != self.generation || self.poll.is_none() {
            self.done(request.call);
            return;
        }
        let response = |kind| {
            if status != 200 {
                return Err("HTTP failure");
            }
            decode(kind, bytes, &request.candidate.area)
        };
        let normalized = |value| {
            Some(DataValue {
                id: request.id,
                value,
            })
        };
        match request.stage {
            Stage::Lookup => {
                let Ok(value) = response(1) else {
                    self.failed(request);
                    return;
                };
                request.candidate.area = value["areaId"].as_str().unwrap_or("").into();
                request.candidate.name = value["areaName"].as_str().unwrap_or("").into();
                self.get(request, Stage::Forecast, now);
            }
            Stage::Forecast => {
                let Ok(hours) = response(2) else {
                    self.failed(request);
                    return;
                };
                if hours
                    .as_array()
                    .and_then(|rows| rows.last())
                    .and_then(|row| row["timeMs"].as_i64())
                    .is_none_or(|last| last <= now.wall)
                {
                    self.failed(request);
                    return;
                }
                request.candidate.outlook = response(3).ok().and_then(normalized);
                request.candidate.hours = normalized(hours);
                request.candidate.current = None;
                self.loaded_at = Some(now.wall);
                self.publish(request.candidate.clone(), false, false, true);
                self.get(request, Stage::Current, now);
            }
            Stage::Current => {
                request.candidate.current = response(4).ok().and_then(normalized);
                self.publish(request.candidate.clone(), false, false, false);
                self.get(request, Stage::Rain, now);
            }
            Stage::Rain => {
                if let Ok(rain) = response(5) {
                    request.candidate.rain = (!rain.is_null()).then(|| DataValue {
                        id: request.id,
                        value: rain,
                    });
                    self.publish(request.candidate, false, false, false);
                }
                self.done(request.call);
            }
        }
    }

    fn nearest(&self) -> Option<(Deadline, Option<u64>)> {
        self.pending
            .values()
            .map(|r| (r.deadline, Some(r.id)))
            .chain(self.poll.map(|due| (due, None)))
            .min_by_key(|entry| entry.0)
    }

    pub fn has_pending(&self) -> bool {
        !self.pending.is_empty()
    }

    pub fn next_deadline(&self) -> Option<u64> {
        self.nearest().map(|entry| entry.0.at)
    }

    pub fn advance(&mut self, now: Clock, manual: bool) {
        while let Some((deadline, request)) = self.nearest().filter(|r| r.0.at <= now.elapsed) {
            let event_clock = if manual {
                Clock {
                    elapsed: deadline.at,
                    ..now
                }
            } else {
                now
            };
            if let Some(id) = request {
                self.reply(id, 0, &[], event_clock);
            } else {
                self.refresh(event_clock, 0);
                let lag = event_clock.elapsed - deadline.at;
                let missed = if lag > REFRESH_MS {
                    lag / REFRESH_MS
                } else {
                    0
                };
                self.poll = Some(self.deadline(
                    deadline.at,
                    REFRESH_MS.saturating_mul(missed.saturating_add(1)),
                ));
            }
            if deadline.at == u64::MAX {
                break;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const STATION: &[u8] =
        include_bytes!("../../../../test/fixtures/china_weather_hourly/beijing_location.jsonp");
    const HOURS: &[u8] =
        include_bytes!("../../../../test/fixtures/china_weather_hourly/beijing.js");

    fn events(run: &mut Runtime, kind: &str) -> Vec<Value> {
        std::mem::take(&mut run.output)
            .into_iter()
            .filter(|one| one["type"] == kind)
            .collect()
    }

    fn get(run: &mut Runtime, path: &str) -> u64 {
        let outputs = events(run, "get");
        assert_eq!(outputs.len(), 1);
        assert_eq!(outputs[0]["path"], path);
        outputs[0]["id"].as_u64().unwrap()
    }

    #[test]
    fn rust_deadline_controls_optional_current_http_and_global_poll() {
        let wall = decode(2, HOURS, "").unwrap()[0]["timeMs"].as_i64().unwrap();
        let c = |elapsed| Clock {
            elapsed,
            wall: wall + elapsed as i64,
        };
        let mut run = Runtime::default();
        run.start((39.9, 116.4), c(0), 1);
        let station = get(&mut run, "/geong/v1/api");
        run.reply(station, 200, STATION, c(0));
        let hourly = get(&mut run, "/wap_40d/101010100.html");
        run.reply(hourly, 200, HOURS, c(0));
        let current = get(&mut run, "/sk_2d/101010100.html");
        assert_eq!(run.next_deadline(), Some(TIMEOUT_MS));
        run.advance(c(TIMEOUT_MS - 1), true);
        assert!(run.output.is_empty());
        run.advance(c(TIMEOUT_MS), true);
        let rain = get(&mut run, "/webgis_rain_new/webgis/minute");
        run.reply(current, 503, &[], c(TIMEOUT_MS + 1));
        assert!(
            run.output.is_empty(),
            "old HTTP timeout callback is ignored"
        );
        run.reply(rain, 200, br#"{"status":false}"#, c(TIMEOUT_MS + 1));
        let done = events(&mut run, "done");
        assert_eq!(done[0]["call"], 1);
        assert_eq!(run.next_deadline(), Some(REFRESH_MS));
        run.advance(c(REFRESH_MS), true);
        get(&mut run, "/wap_40d/101010100.html");
    }

    #[test]
    fn resetting_location_invalidates_only_the_old_generation_not_new_work() {
        let mut run = Runtime::default();
        let now = Clock {
            wall: 0,
            elapsed: 0,
        };
        run.start((39.9, 116.4), now, 1);
        let old = get(&mut run, "/geong/v1/api");
        run.start((29.3, 120.09), now, 2);
        let new_id = get(&mut run, "/geong/v1/api");
        assert_ne!(old, new_id);
        run.reply(old, 200, STATION, now);
        assert_eq!(run.output.len(), 1);
        assert_eq!(run.output.pop_front().unwrap()["call"], 1);
        assert!(run.pending.contains_key(&new_id));
        run.pause(true);
        run.output.clear();
        run.advance(
            Clock {
                elapsed: TIMEOUT_MS,
                wall: 0,
            },
            true,
        );
        assert_eq!(run.output.len(), 1);
        assert_eq!(run.output.pop_front().unwrap()["call"], 2);
        assert_eq!(run.next_deadline(), None);
    }
}
