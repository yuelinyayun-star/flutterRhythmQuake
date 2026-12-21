//! Memory-only OBS delivery and recording-intent shadow of the current Dart
//! consumer. This module owns no socket, storage, timers, or executor.
use crate::unified_event_policy::number;
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet, VecDeque};

#[path = "obs_globalquake_program.rs"]
mod obs_globalquake_program;
#[cfg(test)]
#[path = "obs_event_delivery_shadow_tests.rs"]
mod tests;

type Result<T> = std::result::Result<T, String>;

pub(super) fn compare_trace(request: &Value) -> Result<Value> {
    if request["shadow"] != true {
        return Err("OBS intent shadow needs explicit opt-in".into());
    }
    let steps = request["steps"]
        .as_array()
        .filter(|s| !s.is_empty() && s.len() <= 8192)
        .ok_or("Invalid OBS shadow steps")?;
    let mut state = Session::default();
    let trace = steps
        .iter()
        .map(|step| state.apply(step))
        .collect::<Result<Vec<_>>>()?;
    Ok(json!({"steps":trace}))
}

#[path = "obs_station_input.rs"]
mod obs_station_input;

#[derive(Default)]
pub(super) struct Session {
    // Station recording and OBS recording are two different state machines.
    station_window: Window,
    host_network: HashMap<Vec<u16>, (String, i64, u64)>,
    host_legacy_network: HashMap<Vec<u16>, i64>,
    pub(super) host_station_edges: obs_station_input::StationEdges,
    host_station_pending: HashMap<Vec<u16>, (u64, u64)>,
    host_station_order: VecDeque<(Vec<u16>, u64)>,
    host_station_sequence: u64,
    host_station_deadline: Option<u64>,
    obs_records: HashSet<String>,
    obs_buffers: HashSet<String>,
    // Dart Map eviction is insertion ordered; recording owners are protected.
    trigger_order: VecDeque<Trigger>,
    // Formal mixed preset path. Its key preserves Dart UTF-16 code units.
    host_trigger_order: VecDeque<HostTrigger>,
    host_triggers: HashMap<HostTrigger, String>,
    triggers: HashMap<Trigger, String>,
    execution_sequence: u64,
    generation: u64,
    program: obs_globalquake_program::Program,
    pub(super) host_waiters: super::obs_host_waiters::Queue,
    pub(super) host_executions: super::obs_host_executions::HostExecutions,
    pub(super) host_variables: std::collections::HashMap<String, Vec<(Vec<u16>, u64)>>,
}
#[derive(Default)]
struct Window {
    listening_for_end: bool,
    recording: bool,
    sent_keys: bool,
    keys: HashSet<String>,
}
type Trigger = (String, String, String, String);
type HostTrigger = (Vec<u16>, Vec<u16>, Vec<u16>, Vec<u16>);

fn s<'a>(v: &'a Value, key: &str) -> Result<&'a str> {
    v[key]
        .as_str()
        .ok_or_else(|| format!("Missing OBS shadow field {key}"))
}
fn required_bool(v: &Value, key: &str) -> Result<bool> {
    v[key]
        .as_bool()
        .ok_or_else(|| format!("Missing OBS shadow boolean {key}"))
}

impl Window {
    fn sync(&mut self, args: &Value, out: &mut Vec<Value>) -> Result<()> {
        let active = args["active"]
            .as_array()
            .ok_or("Missing active event list")?
            .iter()
            .any(|event| {
                event["isEew"] == true
                    && event
                        .get("replaySessionId")
                        .or_else(|| event.get("$replaySessionId"))
                        .is_none_or(Value::is_null)
            });
        let seed_rows = args["matchedGroups"]
            .as_array()
            .ok_or("Missing matched recording groups")?;
        if !self.listening_for_end {
            self.listening_for_end = true;
            out.push(json!({"intent":"listenForRecordingEnd"}));
        }
        if !active && !self.recording {
            return Ok(());
        }
        let keys: HashSet<String> = seed_rows
            .iter()
            .filter_map(|row| {
                // The actual seed builder already supplied the String record key.
                row["recordKey"]
                    .as_str()
                    .filter(|v| !v.is_empty())
                    .map(str::to_owned)
            })
            .collect();
        let was_recording = self.recording;
        if !active || !self.sent_keys || !was_recording || self.keys != keys {
            self.keys = keys;
            self.sent_keys = active;
            out.push(json!({"intent":"updateStationHistoryRecording",
                "recording":active, "groups":seed_rows,
                "enabledKinds": if active {args["enabledKinds"].clone()} else {Value::Null}
            }));
        }
        self.recording = active;
        if !active {
            out.push(json!({"intent":"removeStationFrameListener"}));
        } else {
            if !was_recording {
                out.push(json!({"intent":"addStationFrameListener"}));
            }
            if args["backgroundOwnsWindow"] != true
                && (!was_recording || args["hasMatchedGroupWithoutStationHistory"] == true)
            {
                out.push(json!({"intent":"captureLatestStationFrames"}));
            }
        }
        Ok(())
    }
}

impl Session {
    pub(super) fn host_station_debounce(&mut self, step: &Value) -> Result<Value> {
        fn key(step: &Value) -> Result<Vec<u16>> {
            step["key"].as_array().ok_or("Missing OBS station key")?.iter()
                .map(|n| n.as_u64().and_then(|x| u16::try_from(x).ok())
                     .ok_or_else(|| "Invalid OBS station key".into())).collect()
        }
        let now = step["nowUs"].as_u64().ok_or("Missing OBS station clock")?;
        let mut removed = Vec::new();
        let mut emitted = Vec::new();
        match s(step, "op")? {
            "hostStationDebounceQueueV1" => {
                let key = key(step)?;
                let token = step["token"].as_u64().ok_or("Missing OBS station token")?;
                if let Some((_, previous)) = self.host_station_pending.get_mut(&key) {
                    removed.push(std::mem::replace(previous, token));
                } else {
                    self.host_station_sequence += 1;
                    let seq = self.host_station_sequence;
                    self.host_station_pending.insert(key.clone(), (seq, token));
                    self.host_station_order.push_back((key, seq));
                }
                self.host_station_deadline.get_or_insert(now.saturating_add(500_000));
            }
            "hostStationDebounceDropV1" => {
                if let Some((_, token)) = self.host_station_pending.remove(&key(step)?) {
                    removed.push(token);
                }
            }
            "hostStationDebounceClearV1" => {
                let prefix = key(step)?;
                self.host_station_pending.retain(|k, (_, token)| {
                    if k.starts_with(&prefix) { removed.push(*token); false } else { true }
                });
            }
            "hostStationDebounceFlushV1" => {
                if self.host_station_deadline.is_some_and(|due| now >= due) {
                    self.host_station_deadline = None;
                    for (key, seq) in self.host_station_order.drain(..) {
                        if self.host_station_pending.get(&key).is_some_and(|r| r.0 == seq) {
                            emitted.push(self.host_station_pending.remove(&key).unwrap().1);
                        }
                    }
                }
            }
            _ => return Err("Invalid OBS station debounce command".into()),
        }
        Ok(json!({"removed":removed,"emitted":emitted,"deadlineUs":self.host_station_deadline}))
    }

    pub(super) fn host_network_edge(&mut self, step: &Value) -> Result<Value> {
        let key = step["network"].as_array().ok_or("Missing OBS input network")?
            .iter().map(|unit| unit.as_u64().and_then(|n| u16::try_from(n).ok())
                .ok_or("Invalid OBS input network")).collect::<std::result::Result<Vec<_>, _>>()?;
        let kind = s(step, "op")?;
        if kind == "hostNetworkClearV1" {
            self.host_network.remove(&key);
            self.host_legacy_network.remove(&key);
            return Ok(json!({"phase":null}));
        }
        if kind == "hostLegacyNetworkEndV1" {
            return Ok(json!({"phase":self.host_legacy_network.remove(&key).map(|_| "ended")}));
        }
        let max = step["max"].as_i64().ok_or("Missing OBS network intensity")?;
        let phase = if kind == "hostLegacyNetworkInputV1" {
            match self.host_legacy_network.insert(key, max) {
                None => Some(if max >= 4 { "strong" } else { "confirmed" }),
                Some(old) if max >= 4 && old < 4 => Some("strong"),
                Some(old) if max > old => Some("enhanced"),
                Some(old) if max < old => Some("weakened"),
                _ => None,
            }
        } else {
            let state = s(step, "state")?;
            let count = step["count"].as_u64().ok_or("Missing OBS station count")?;
            let active = required_bool(step, "active")?;
            let direct = match state {
                "idle" => None,
                "candidate" | "confirmed" | "strong" | "ended" | "rejected" => Some(state),
                _ => return Err("Invalid OBS detection state".into()),
            };
            match self.host_network.insert(key, (state.to_owned(), max, count)) {
                Some((old, old_max, old_count)) if old == state => {
                    if !active { None }
                    else if max > old_max || count > old_count { Some("enhanced") }
                    else if max < old_max || count < old_count { Some("weakened") }
                    else { None }
                }
                _ => direct,
            }
        };
        Ok(json!({"phase":phase}))
    }

    pub(super) fn program_waiter_count(&self) -> usize {
        self.program.waiter_count()
    }

    pub(super) fn host_trigger(&mut self, step: &Value) -> Result<Value> {
        fn text(value: &Value) -> Result<Vec<u16>> {
            value
                .as_array()
                .ok_or("Missing OBS trigger text")?
                .iter()
                .map(|unit| {
                    unit.as_u64()
                        .and_then(|n| u16::try_from(n).ok())
                        .ok_or_else(|| "Invalid OBS trigger text".into())
                })
                .collect()
        }
        let kind = s(step, "op")?;
        if kind == "hostTriggerEligibleV1" {
            return Ok(
                json!({"eligible": matches!(step["phase"].as_str(), Some("added" | "updated"))
                && step["eventId"].as_array().is_some_and(|v| !v.is_empty())}),
            );
        }
        let execution = s(step, "executionId")?;
        if kind == "hostTriggerFailedV1" {
            let old = self
                .host_triggers
                .iter()
                .find_map(|(key, owner)| (owner == execution).then_some(key.clone()));
            if let Some(key) = old {
                self.host_triggers.remove(&key);
                self.host_trigger_order
                    .retain(|candidate| candidate != &key);
            }
            return Ok(json!({"acknowledged":true}));
        }
        if kind != "hostTriggerAdmitV1" {
            return Err("Unknown OBS host trigger operation".into());
        }
        let agency = if step["agency"].is_null() {
            text(&step["source"])?
        } else {
            text(&step["agency"])?
        };
        let key = (
            text(&step["presetId"])?,
            text(&step["stackId"])?,
            agency,
            text(&step["eventId"])?,
        );
        if self.host_triggers.contains_key(&key) {
            return Ok(json!({"admitted":false}));
        }
        self.host_trigger_order.push_back(key.clone());
        self.host_triggers.insert(key.clone(), execution.to_owned());
        while self.host_trigger_order.len() > 512 {
            let Some(index) = self.host_trigger_order.iter().position(|candidate| {
                candidate != &key
                    && self
                        .host_triggers
                        .get(candidate)
                        .is_some_and(|owner| !self.obs_records.contains(owner))
            }) else {
                break;
            };
            let stale = self
                .host_trigger_order
                .remove(index)
                .expect("insertion order index");
            self.host_triggers.remove(&stale);
        }
        Ok(json!({"admitted":true}))
    }

    pub(super) fn owns_recording(&self, execution: &str) -> bool {
        self.obs_records.contains(execution)
    }

    pub(super) fn apply(&mut self, request: &Value) -> Result<Value> {
        let mut out = Vec::new();
        match s(request, "op")? {
            "dispatch" => self.dispatch(request, &mut out)?,
            "globalQuakeProgramStateV1" => return Ok(self.program.status()),
            "configureGlobalQuakeV1"
            | "inputGlobalQuakeV1"
            | "startGlobalQuakeAckV1"
            | "tickGlobalQuakeV1" => {
                let mut program = std::mem::take(&mut self.program);
                let result = program.apply(self, request, &mut out);
                self.program = program;
                result?;
            }
            "project" => return fields(&request["event"], s(request, "phase")?),
            "trigger" => self.trigger(request, &mut out)?,
            "recordBlock" => self.record_block(request, &mut out)?,
            "startFailed" => {
                let owner = s(request, "executionId")?;
                match s(request, "blockType")? {
                    "startRecord" => self.obs_records.remove(owner),
                    "startReplayBuffer" => self.obs_buffers.remove(owner),
                    _ => return Err("Not a rollback-capable OBS start".into()),
                };
            }
            "programFailed" => {
                // _advance removes its trigger only if it still owns the entry.
                // A timeout stop outside _advance does not feed this transition.
                let owner = s(request, "executionId")?;
                if let Some(key) = self
                    .triggers
                    .iter()
                    .find(|(_, id)| *id == owner)
                    .map(|(k, _)| k.clone())
                {
                    self.triggers.remove(&key);
                    self.trigger_order.retain(|item| item != &key);
                }
            }
            "stopListening" => {
                self.generation += 1;
                self.program.stop_listening();
                self.obs_records.clear();
                self.obs_buffers.clear();
                self.triggers.clear();
                self.trigger_order.clear();
                // Old _stopListening intentionally does not issue stopRecord.
                // Station history recording is a different owner and persists.
            }
            _ => return Err("Unknown OBS intent shadow step".into()),
        }
        Ok(json!(out))
    }

    fn dispatch(&mut self, request: &Value, out: &mut Vec<Value>) -> Result<()> {
        let action = request["action"]
            .as_array()
            .ok_or("Invalid unified action")?;
        let kind = action
            .first()
            .and_then(Value::as_str)
            .ok_or("Unified action kind missing")?;
        if !matches!(kind, "accepted" | "removed") {
            // Includes replay, replayCleared, notify, and persisted list actions.
            return Ok(());
        }
        let token = |i: usize| {
            action
                .get(i)
                .and_then(Value::as_i64)
                .ok_or("Missing event token")
        };
        let pool = request["pool"].as_object().ok_or("Missing event pool")?;
        let event = |id: i64| pool.get(&id.to_string()).ok_or("Unknown event token");
        let emit = |out: &mut Vec<Value>, id: i64, event: &Value, phase: &str| -> Result<()> {
            // The live bus is synchronous and a listener may detach between
            // the two replacement intents. Retain the original emitter's
            // per-call listener check instead of pre-sampling availability.
            out.push(
                json!({"intent":"emitUnifiedEvent", "token":id, "phase":phase,
                            "fields":fields(event,phase)?}),
            );
            Ok(())
        };
        if kind == "removed" {
            let id = token(1)?;
            emit(out, id, event(id)?, "removed")?;
            return self.station_window.sync(&request["recordWindow"], out);
        }
        self.station_window.sync(&request["recordWindow"], out)?;
        if action
            .get(4)
            .and_then(Value::as_bool)
            .ok_or("Missing suppress flag")?
        {
            return Ok(());
        }
        let id = token(1)?;
        let current = event(id)?;
        let previous_id = action.get(2).ok_or("Missing previous event slot")?.as_i64();
        let previous = previous_id.map(event).transpose()?;
        if action
            .get(3)
            .and_then(Value::as_bool)
            .ok_or("Missing replacement flag")?
        {
            let old_id = previous_id.ok_or("Information replacement requires previous event")?;
            emit(out, old_id, event(old_id)?, "removed")?;
            emit(out, id, current, "added")?;
        } else {
            let phase = if current["isCanceled"] == true
                && previous.is_none_or(|old| old["isCanceled"] != true)
            {
                "canceled"
            } else if previous.is_none() {
                "added"
            } else {
                "updated"
            };
            emit(out, id, current, phase)?;
        }
        Ok(())
    }

    fn trigger(&mut self, request: &Value, out: &mut Vec<Value>) -> Result<()> {
        // This is downstream of existing matching-waiter/resume and selected
        // rule checks, not a new rule interpreter. Tsunami can satisfy existing
        // waits but _processInput will not give it a new execution.
        if request["tsunamiReceipt"] == true || request["matched"] != true {
            return Ok(());
        }
        let preset = s(request, "presetId")?;
        let stack = s(request, "stackId")?;
        let id = format!("{preset}:{stack}:{}", self.execution_sequence);
        self.execution_sequence += 1;
        if request["oncePerEvent"] == "true" {
            let event = &request["event"];
            let event_id = event["eventId"].as_str().filter(|k| !k.is_empty());
            let Some(event_id) =
                event_id.filter(|_| matches!(request["phase"].as_str(), Some("added" | "updated")))
            else {
                return Ok(());
            };
            let source = s(event, "source")?;
            let agency =
                agency(source, event["isEew"] == true).unwrap_or_else(|| source.to_owned());
            let key = (
                preset.to_owned(),
                stack.to_owned(),
                agency,
                event_id.to_owned(),
            );
            if self.triggers.contains_key(&key) {
                return Ok(());
            }
            self.trigger_order.push_back(key.clone());
            self.triggers.insert(key.clone(), id.clone());
            while self.trigger_order.len() > 512 {
                let Some(index) = self.trigger_order.iter().position(|k| {
                    k != &key
                        && self
                            .triggers
                            .get(k)
                            .is_some_and(|owner| !self.obs_records.contains(owner))
                }) else {
                    break;
                };
                let stale = self.trigger_order.remove(index).unwrap();
                self.triggers.remove(&stale);
            }
        }
        out.push(json!({"intent":"startExecution","executionId":id,"generation":self.generation}));
        Ok(())
    }

    fn record_block(&mut self, request: &Value, out: &mut Vec<Value>) -> Result<()> {
        // The runner may call a stop block outside _advance when a waiter
        // expires. This function models what _executeAction itself does.
        let id = s(request, "executionId")?;
        let block = &request["resolvedBlock"];
        let (owners, start) = match s(block, "type")? {
            "startRecord" => (&mut self.obs_records, true),
            "stopRecord" => (&mut self.obs_records, false),
            "startReplayBuffer" => (&mut self.obs_buffers, true),
            "stopReplayBuffer" => (&mut self.obs_buffers, false),
            _ => return Err("Not an OBS recording-owner block".into()),
        };
        if start {
            if !owners.insert(id.to_owned()) || owners.len() > 1 {
                return Ok(());
            }
        } else if owners.remove(id) {
            if !owners.is_empty() {
                return Ok(());
            }
        } else {
            // Explicit old behavior: a stop by a non-owner clears all owners
            // and executes even if the set was already empty.
            owners.clear();
        }
        out.push(json!({"intent":"executeRecordingBlock","executionId":id,"block":block}));
        Ok(())
    }
}

fn agency(source: &str, is_eew: bool) -> Option<String> {
    let source = source.trim();
    let name = if is_eew {
        match source {
            "jmaEew" => "jma",
            "cwaEew" => "cwa",
            "ceaEew" => "cea",
            "scEew" => "sichuan",
            "fjEew" => "fujian",
            "cqEew" => "chongqing",
            "iclEew" => "icl",
            "kmaEew" => "kma",
            "sa" => "shakeAlert",
            "sasmex" => "sasmex",
            "globalQuakeEew" | "gqEew" => "globalQuake",
            _ => return None,
        }
    } else {
        match source {
            "jmaEqlist" | "p2pJmaEqlist" => "jma",
            "cwaEqlist" => "cwa",
            "cencEqlist" => "cenc",
            "kmaEqlist" => "kma",
            "usgsEqlist" => "usgs",
            "fssnEqlist" => "fssn",
            "geonet" | "whews_geonet" => "geonet",
            "whews_bmkg" | "whews_tmd" | "whews_ingv" | "whews_nrcan" | "whews_mmd"
            | "whews_phivolcs" | "whews_sgc" | "whews_ga" | "whews_cenais" | "whews_gsras"
            | "whews_bgs" | "whews_ipma" | "whews_ssn" | "whews_afad" | "whews_sed"
            | "whews_noa" | "whews_scsn" | "whews_iag" | "whews_igp" | "whews_nepal" => {
                source.strip_prefix("whews_").unwrap()
            }
            "hko" | "emsc" | "bcsf" | "gfz" | "usp" | "ipgp" | "infp" | "isc" | "knmi"
            | "ncedc" | "lmu" | "koeri" | "csn" | "igepn" | "earlyEst" | "ningxia" | "guangxi"
            | "shanxi" | "beijing" | "yunnan" => source,
            _ => return None,
        }
    };
    Some(name.to_owned())
}

fn encoded(value: f64) -> Value {
    if value.is_finite() {
        json!(value)
    } else {
        json!({"$rqF64":format!("{:016x}",value.to_bits())})
    }
}

fn parse_double(input: &str) -> Option<f64> {
    let input = input.trim();
    match input {
        "Infinity" | "+Infinity" => Some(f64::INFINITY),
        "-Infinity" => Some(f64::NEG_INFINITY),
        "NaN" | "+NaN" | "-NaN" => Some(f64::NAN),
        // Dart accepts decimal syntax, but not Rust's case-insensitive nan/inf.
        _ if input
            .bytes()
            .all(|b| b.is_ascii_digit() || matches!(b, b'.' | b'+' | b'-' | b'e' | b'E')) =>
        {
            input.parse().ok()
        }
        _ => None,
    }
}

fn intensity(event: &Value) -> Option<f64> {
    let raw = event["maxIntensity"].as_str()?.trim();
    if event["useShindo"] != true {
        return parse_double(raw);
    }
    let normalized = raw
        .replace(['强', '強', '＋'], "+")
        .replace(['弱', '−'], "-")
        .replace("震度", "")
        .replace('級', "");
    Some(match normalized.as_str() {
        "0" => 0.,
        "1" => 1.,
        "2" => 2.,
        "3" => 3.,
        "4" => 4.,
        "5" | "5-" => 5.,
        "5+" => 6.,
        "6" | "6-" => 7.,
        "6+" => 8.,
        "7" => 9.,
        _ => return None,
    })
}

fn report_number(event: &Value) -> Option<f64> {
    if let Some(raw) = number(&event["rawReportNumber"]) {
        return Some(raw);
    }
    let digits = event["reportNumText"]
        .as_str()?
        .split(|ch: char| !ch.is_ascii_digit())
        .find(|s| !s.is_empty())?;
    parse_double(digits)
}

fn fields(event: &Value, phase: &str) -> Result<Value> {
    let source = s(event, "source")?;
    let is_eew = required_bool(event, "isEew")?;
    let review = if is_eew {
        None
    } else {
        let raw = [
            "rawReviewType",
            "rawInfoTypeName",
            "reportNumText",
            "titleText",
        ]
        .into_iter()
        .filter_map(|key| event[key].as_str())
        .collect::<Vec<_>>()
        .join(" ")
        .to_lowercase();
        if raw.contains("reviewed") || raw.contains("正式") {
            Some("reviewed")
        } else if raw.contains("automatic") || raw.contains("自动") {
            Some("automatic")
        } else {
            None
        }
    };
    let event_type = if event["tsunamiReceipt"] == true {
        "tsunami"
    } else if is_eew {
        "eew"
    } else if event["hasVolcanoEvent"] == true {
        if event["hasAshfallForecast"] == true {
            "ashfall"
        } else {
            "volcano"
        }
    } else if event["rawIsTsunamiWarning"] == true {
        "tsunami"
    } else if matches!(
        event["rawSource"].as_str(),
        Some("fssnCmt" | "cencCmt" | "usgsCmt" | "jmaCmt" | "fnetCmt" | "hinetAquaCmt")
    ) {
        "cmt"
    } else {
        "earthquake"
    };
    let nonnegative = |key: &str| number(&event[key]).filter(|n| *n >= 0.).map(encoded);
    Ok(json!({
        "inputKind":"unifiedEvent","phase":phase,"eventId":event["eventId"],"source":source,
        "agency":agency(source,is_eew),"reviewType":review,"eventType":event_type,
        "isEew":is_eew,"magnitude":nonnegative("magnitude"),
        "estimatedIntensity":intensity(event).map(encoded),"reportNumber":report_number(event).map(encoded),
        "reportText":event["reportNumText"],"title":event["titleText"],"hypocenter":event["hypocenter"],
        "depth":nonnegative("depth"),"latitude":event["lat"],"longitude":event["lng"],
        "isFinal":event["isFinal"],"isCanceled":event["isCanceled"],"isWarn":event["isWarn"],
        "apiType":event["apiTypeLabel"],"originTime":event["originTime"],"reportTime":event["reportTime"],
    }))
}
