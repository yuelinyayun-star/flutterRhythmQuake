//! Offline link from the existing NIED FIFO to the existing Rust KA and SREV.
//! Windows Debug loopback only. Outputs are data and record intents; no actual
//! notifications, external HYP callbacks, or native archive writer lives here.
use super::{State, View, ROW};
use crate::{
    ka_history::{self, Input, Output},
    station_json::unpack_value,
};
use serde_json::{json, Value};
use std::time::{Duration, Instant};

const EXPIRE: i64 = 10;
const CAP: usize = 60;

pub(crate) struct GifDetectionLab {
    detector: Option<State>,
    xy: Vec<f64>,
    ids: Vec<i64>,
    names: Vec<String>,
    prefectures: Vec<String>,
    codes: Vec<String>,
    sensitivity: i64,
    solve: bool,
    clock_origin: Option<Instant>,
    wall_shift_ms: i64,
    previous_stamp: Option<i64>,
    stations: Vec<Slot>,
    input: Vec<i64>,
    projection: Value,
    layer: String,
}

#[derive(Default)]
struct Slot {
    history: Vec<i64>,
    ka: Output,
    abnormal: Option<i64>,
    active: bool,
    trigger: i64,
    missing: bool,
    fine: Option<f64>,
    presented: Option<View>,
}

fn gif_level(shindo: Option<f64>) -> i64 {
    match shindo.filter(|x| x.is_finite()) {
        Some(x) if x == -3.0 => 0,
        Some(x) if x < -3.0 => -1,
        Some(x) if x >= 6.5 => 20,
        Some(x) => (x * 2.0 + 7.0).floor() as i64,
        None => -1,
    }
}

impl GifDetectionLab {
    pub(crate) fn open(settings: &Value, codes: &[String]) -> Option<Self> {
        let catalogue = settings["niedGifDetectionLab"].as_array()?;
        if codes.len() != catalogue.len() || codes.is_empty() {
            return None;
        }
        let mut xy = Vec::with_capacity(codes.len() * 2);
        let mut names = Vec::with_capacity(codes.len());
        let mut ids = Vec::with_capacity(codes.len());
        let mut prefectures = Vec::with_capacity(codes.len());
        for (code, row) in codes.iter().zip(catalogue) {
            let fields = row.as_array()?;
            let [gid, name, lat, lng, station, rest @ ..] = fields.as_slice() else {
                return None;
            };
            if rest.len() > 1 || station.as_str()? != code {
                return None;
            }
            ids.push(gid.as_i64()?);
            prefectures.push(rest.first().and_then(Value::as_str).unwrap_or("").to_owned());
            names.push(name.as_str()?.to_owned());
            xy.push(lat.as_f64().filter(|x| (-90.0..=90.0).contains(x))?);
            xy.push(lng.as_f64().filter(|x| (-180.0..=180.0).contains(x))?);
        }
        Some(Self {
            detector: None,
            xy,
            ids,
            names,
            prefectures,
            codes: codes.to_vec(),
            sensitivity: settings["niedGifDetectionSensitivity"].as_i64().unwrap_or(2).clamp(1, 3),
            solve: settings["niedGifDetectionSolve"].as_bool().unwrap_or(false),
            clock_origin: None,
            wall_shift_ms: 0,
            previous_stamp: None,
            stations: (0..codes.len()).map(|_| Slot::default()).collect(),
            input: vec![0; codes.len() * ROW],
            projection: Value::Null,
            layer: String::new(),
        })
    }

    pub(crate) fn reset(&mut self) {
        self.detector = None;
        self.clock_origin = None;
        self.previous_stamp = None;
        self.projection = Value::Null;
        self.layer.clear();
        self.stations.iter_mut().for_each(|s| *s = Slot::default());
    }

    pub(crate) fn wall_clock(&mut self, shift: i64) {
        self.wall_shift_ms = shift.clamp(-64_800_000, 64_800_000);
    }

    pub(crate) fn configure(&mut self, sensitivity: i64, solve: bool) {
        self.sensitivity = sensitivity.clamp(1, 3);
        self.solve = solve;
    }

    pub(crate) fn deadline(&self) -> Option<Instant> {
        Some(self.clock_origin? + Duration::from_millis(self.detector.as_ref()?.next()? as u64))
    }

    pub(crate) fn solve_enabled(&self) -> bool {
        self.solve
    }

    pub(crate) fn advance(&mut self, at: Instant) -> Result<Option<Value>, ()> {
        if self.deadline().is_none_or(|t| at < t) {
            return Ok(None);
        }
        let state = self.detector.as_mut().ok_or(())?;
        state.clock = at.saturating_duration_since(self.clock_origin.ok_or(())?)
            .as_millis() as i64;
        state.advance();
        if state.queue.is_empty() { return Ok(None); }
        self.drain(false, true).map(Some)
    }

    fn sample(&mut self, rows: &[Value], stamp: i64) {
        let delta = self.previous_stamp.map_or(0, |p| stamp - p);
        self.previous_stamp = Some(stamp);
        let missing = if delta > 1500 {
            (((delta + 500) / 1000) - 1).clamp(0, CAP as i64) as usize
        } else {
            0
        };
        for (i, (row, s)) in rows.iter().zip(&mut self.stations).enumerate() {
            if delta < 0 {
                s.history.clear();
                s.active = false;
            } else if missing != 0 {
                s.history.truncate(CAP - missing);
                let length = s.history.len();
                s.history.resize(length + missing, -1);
                s.history.copy_within(..length, missing);
                s.history[..missing].fill(-1);
                if delta > 10_000 {
                    s.active = false;
                }
            }
            s.fine = row["shindo"].as_f64();
            s.missing = row["missingReason"].is_string();
            let level = gif_level(s.fine);
            s.ka = ka_history::update(&mut s.history, &Input {
                station: i as u64,
                level,
                expire: EXPIRE,
                time_ms: stamp,
                flags: u64::from(s.active) | (u64::from(s.abnormal.is_some()) << 1),
                abnormal: s.abnormal.unwrap_or(0),
            });
            s.abnormal = ((s.ka.length & (1 << 32)) != 0).then_some(s.ka.abnormal);
            s.trigger = s.ka.trigger_ms;
        }
    }

    /// Exactly one invocation per actual station publication. A physical-only
    /// republish runs detection like old accept() but does not push KA history.
    pub(crate) fn accept(
        &mut self, rows: &[Value], stamp: i64, at: Instant,
        physical_only: bool,
    ) -> Result<Value, ()> {
        let stamp = stamp.saturating_add(self.wall_shift_ms);
        if rows.len() != self.stations.len() {
            return Err(());
        }
        if !physical_only {
            self.sample(rows, stamp);
        } else if self.previous_stamp != Some(stamp) {
            return Err(());
        }
        let state = self.detector.get_or_insert_with(|| {
            for s in &mut self.stations {
                s.presented = Some(View {
                    active: s.active, state: 0, reason: String::new(), trigger_ms: s.trigger,
                });
            }
            State::new(
                self.xy.clone(),
                self.codes.iter().zip(&self.ids)
                    .map(|(code, id)| (code.clone(), false, 0, String::new(), *id))
                    .collect(),
                Some(&self.names),
            )
        });
        state.clock = at.saturating_duration_since(*self.clock_origin.get_or_insert(at)).as_millis() as i64;
        for (s, r) in self.stations.iter().zip(self.input.chunks_exact_mut(ROW)) {
            let raw = s.history.first().copied().unwrap_or(s.ka.level);
            let fine = s.fine.filter(|&x| gif_level(Some(x)) == raw).unwrap_or(f64::NAN);
            r.copy_from_slice(&[
                s.ka.level, s.ka.activity.to_bits() as i64, raw, fine.to_bits() as i64,
                s.trigger, stamp.saturating_mul(1000), 0,
                i64::from(s.active) | (i64::from(s.missing) << 1) | (i64::from(self.solve) << 2),
            ]);
        }
        state.apply(&self.input, self.sensitivity)?;
        self.drain(physical_only, false)
    }

    fn drain(&mut self, physical_only: bool, detection_only: bool) -> Result<Value, ()> {
        let state = self.detector.as_mut().ok_or(())?;
        let mut actions = vec![];
        let mut events = vec![];
        let mut archive = vec![];
        let mut sources = json!([]);
        let mut idle_delivery = vec![];
        while let Some(packed) = state.queue.pop_front() {
            let wire = unpack_value(&packed, 0).map_err(|_| ())?;
            for row in wire[0].as_array().ok_or(())? {
                let idx = row[0].as_u64().ok_or(())? as usize;
                let s = self.stations.get_mut(idx).ok_or(())?;
                s.presented = Some(View {
                    active: row[1].as_bool().ok_or(())?,
                    state: row[2].as_i64().ok_or(())?,
                    reason: row[3].as_str().ok_or(())?.to_owned(),
                    trigger_ms: row[4].as_i64().ok_or(())?,
                });
            }
            let wire_actions = wire[1].as_array().ok_or(())?;
            if detection_only {
                for action in wire_actions {
                    let signal = match action[0].as_i64() {
                        Some(0) => action[1].clone(),
                        Some(3) => Value::Null,
                        _ => continue,
                    };
                    idle_delivery.push(json!({
                        "signals":[signal],
                        "summary":&self.projection.as_array().ok_or(())?[..5],
                        "eventState":self.projection[10],
                    }));
                }
            }
            actions.extend(wire_actions.iter().cloned());
            if !wire[2].is_null() {
                let v = &wire[2];
                if detection_only {
                    // Legacy _bindNativeDetection emits a new snapshot before
                    // calling onEventDetectionChanged, preserving the prior
                    // event state on this particular public callback.
                    idle_delivery.push(json!({
                        "signals":[],
                        "summary":&v.as_array().ok_or(())?[..5],
                        "eventState":self.projection[10],
                    }));
                }
                let stage = ["idle", "weak", "detected", "strong"]
                    .get(v[0].as_u64().ok_or(())? as usize).ok_or(())?;
                let stations: Result<Vec<_>, ()> = v[5].as_array().ok_or(())?.iter().map(|r| {
                    let i = r[0].as_u64().ok_or(())? as usize;
                    Ok(json!({"code":self.codes.get(i).ok_or(())?,
                        "pref":self.prefectures.get(i).ok_or(())?, "level":r[1],
                        "shindo":r[2], "state":r[3], "reason":r[4]}))
                }).collect();
                archive.push(json!({"type":"detection", "stage":stage, "weak":v[1],
                    "detected":v[2], "strong":v[3], "max_shindo":v[4], "stations":stations?}));
                self.projection = v.clone();
                events.push(v.clone());
            }
            if let Some(rows) = wire.get(4) { sources = rows.clone(); }
            if let Some(layer) = wire[3].as_str() {
                self.layer = layer.to_owned();
            }
        }
        let station_rows: Vec<_> = self.stations.iter_mut().zip(&self.codes)
            .map(|(s, code)| {
                let v = s.presented.as_ref().unwrap();
                s.active = v.active;
                s.trigger = v.trigger_ms;
                json!([code, s.ka.level, s.ka.ascend, s.ka.activity, s.trigger,
                       s.active, v.state, v.reason, s.abnormal, s.missing, s.fine])
            }).collect();
        let active = self.stations.iter().filter(|s| s.active).count();
        for item in &mut idle_delivery {
            item["activeStations"] = json!(active);
        }
        Ok(json!({"rows":station_rows, "projection":self.projection,
            "observedTransitions":events, "actions":actions, "layer":self.layer,
            "physicalOnly":physical_only, "srevSources":sources,
            "archiveIntents":archive, "idlePublications":idle_delivery}))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn gif_scale_and_gap_policy_stays_separate_from_array() {
        assert_eq!(gif_level(Some(-3.0)), 0);
        assert_eq!(gif_level(Some(-2.99)), 1);
        assert_eq!(gif_level(Some(6.5)), 20);
        assert_eq!(gif_level(Some(7.1)), 20);
        assert_eq!(gif_level(Some(f64::NAN)), -1);
        let mut host = GifDetectionLab::open(
            &json!({"niedGifDetectionLab":[[272,"HKD091",43,140,"HKD091"]]}),
            &["HKD091".into()]
        ).unwrap();
        let gif = [json!({"shindo":-2.9})];
        host.sample(&gif, 1000);
        host.sample(&gif, 2500);
        assert_eq!(host.stations[0].history, [1, 1]);
        host.sample(&gif, 4001);
        assert_eq!(host.stations[0].history, [1, -1, 1, 1]);
        host.stations[0].active = true;
        host.sample(&gif, 14001);
        assert!(host.stations[0].active);
        host.sample(&gif, 24002);
        assert!(!host.stations[0].active);
        host.sample(&gif, 24000);
        assert_eq!(host.stations[0].history, [1]);
        host.reset();
        assert_eq!(host.previous_stamp, None);
        assert!(host.stations[0].history.is_empty());
    }
}
