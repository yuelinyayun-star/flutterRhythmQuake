//! The existing built-in GlobalQuake rule's complete delay program. Uses the
//! same shadow session's selection, fields, once keys, and recording owners.
use super::{agency, number, parse_double, s, Result, Session};
#[path = "obs_sasmex_program_rule.rs"]
mod sasmex;
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashMap};

#[cfg(test)]
#[path = "obs_globalquake_program_tests.rs"]
mod tests;

#[derive(Default)]
pub(super) struct Program {
    now: i64,
    serial: u64,
    rules: Vec<Rule>,
    pending_start: HashMap<String, DelayedStop>,
    scheduled: BTreeMap<(i64, u64), DelayedStop>,
    waiters: BTreeMap<(i64, u64), DelayedStop>,
}

#[derive(Clone)]
struct Rule {
    preset: String,
    stack: String,
    minimum: f64,
    duration_ms: i64,
    start: Value,
    stop: Value,
    report_wait: Option<sasmex::AgencyReportRule>,
}
struct DelayedStop {
    execution_id: String,
    duration_ms: i64,
    block: Value,
    match_report: Option<sasmex::ReportWait>,
}

impl Rule {
    fn read(preset: &Value, stack: &Value) -> Result<Self> {
        let blocks = stack["blocks"]
            .as_array()
            .ok_or("Missing GlobalQuake blocks")?;
        let kinds = [
            "unifiedEvent",
            "isEew",
            "eewAgency",
            "magnitude",
            "startRecord",
            "wait",
            "stopRecord",
            "stopScript",
        ];
        let same_kinds = blocks.len() == kinds.len()
            && blocks
                .iter()
                .zip(kinds)
                .all(|(block, kind)| block["type"] == kind);
        if !same_kinds
            || blocks[0]["parameters"]["oncePerEvent"] != "true"
            || blocks[2]["parameters"]["operator"]
                .as_str()
                .unwrap_or("equals")
                != "equals"
            || !blocks[2]["parameters"]["value"]
                .as_str()
                .is_some_and(|x| x.trim().eq_ignore_ascii_case("globalQuake"))
            || blocks[3]["parameters"]["operator"] != "greaterThanOrEqual"
        {
            return Err(
                "Unsupported rule; only the existing GlobalQuake delay shape is migrated".into(),
            );
        }
        let minimum = blocks[3]["parameters"]["value"]
            .as_str()
            .and_then(parse_double)
            .ok_or("Missing GlobalQuake magnitude limit")?;
        let seconds = blocks[5]["parameters"]["seconds"]
            .as_str()
            .and_then(parse_double)
            .filter(|s| s.is_finite() && *s > 0.)
            .unwrap_or(1.);
        let ms = (seconds * 1000.).round();
        if !ms.is_finite() || !(1. ..9_007_199_254_740_992.).contains(&ms) {
            return Err("GlobalQuake delay outside the supported positive-ms shadow range".into());
        }
        let mut actions = [blocks[4].clone(), blocks[6].clone()];
        for block in &mut actions {
            if !block["parameters"].is_null()
                && block["parameters"]
                    .as_object()
                    .is_none_or(|p| !p.is_empty())
            {
                return Err("Unsupported parameters in GlobalQuake recording action".into());
            }
            // The existing runner resolves an empty parameters map, while preset
            // serialization omits that optional property.
            block["parameters"] = json!({});
        }
        Ok(Self {
            preset: s(preset, "id")?.into(),
            stack: s(stack, "id")?.into(),
            minimum,
            duration_ms: ms as i64,
            start: actions[0].clone(),
            stop: actions[1].clone(),
            report_wait: None,
        })
    }
    fn matches(&self, event: &Value, phase: &Value) -> bool {
        if let Some(report_wait) = &self.report_wait {
            return event["isEew"] == true
                && event["source"]
                    .as_str()
                    .and_then(|source| agency(source, true))
                    .as_deref()
                    == Some(report_wait.trigger.as_str())
                && phase == "added";
        }
        event["isEew"] == true
            && event["source"]
                .as_str()
                .and_then(|source| agency(source, true))
                .as_deref()
                == Some("globalQuake")
            && number(&event["magnitude"])
                .is_some_and(|n| n.is_finite() && n >= 0. && n >= self.minimum)
    }
}

impl Program {
    pub(super) fn waiter_count(&self) -> usize {
        self.waiters.len()
    }

    pub(super) fn status(&self) -> Value {
        let scheduled = self.scheduled.first_key_value().map(|(&key, _)| key);
        let wait = self.waiters.first_key_value().map(|(&key, _)| key);
        let next = scheduled.into_iter().chain(wait).min().map(|k| k.0);
        json!({"nextDeadlineMs":next,
               "awaitingStartAck":self.pending_start.len(),"scheduledStops":self.scheduled.len()})
    }

    pub(super) fn stop_listening(&mut self) {
        self.rules.clear();
        self.pending_start.clear();
        self.scheduled.clear();
        self.waiters.clear();
    }

    pub(super) fn apply(
        &mut self,
        session: &mut Session,
        req: &Value,
        out: &mut Vec<Value>,
    ) -> Result<()> {
        let now = req["clockMs"]
            .as_i64()
            .filter(|stamp| *stamp >= self.now)
            .ok_or("Nonmonotonic or missing OBS program clock")?;
        self.now = now;
        // The virtual pump runs timers due by this instant first. Equal
        // deadlines resume in scheduling order, as with Dart fake timers.
        loop {
            let delayed = self.scheduled.first_key_value().map(|(&key, _)| key);
            let waiting = self.waiters.first_key_value().map(|(&key, _)| key);
            let next = delayed.into_iter().chain(waiting).min();
            let Some((due, order)) = next.filter(|&(due, _)| due <= now) else {
                break;
            };
            if delayed == next {
                let job = self.scheduled.remove(&(due, order)).unwrap();
                Self::record(session, &job.execution_id, &job.block, due, out)?;
            } else {
                let job = self.waiters.remove(&(due, order)).unwrap();
                Self::record(
                    session,
                    &job.execution_id,
                    &json!({
                        "id":"wait-timeout-stop-record","type":"stopRecord","parameters":{}
                    }),
                    due,
                    out,
                )?;
            }
        }
        match s(req, "op")? {
            "configureGlobalQuakeV1" => {
                // Single existing policy for preset/rule enablement, including
                // enabled presets with all rows disabled leaving timers alive.
                let selected = super::super::select(req)?;
                let mut rules = Vec::new();
                for choice in selected.as_array().unwrap() {
                    let preset = &req["presets"][choice["presetIndex"].as_u64().unwrap() as usize];
                    for idx in choice["stackIndices"].as_array().unwrap() {
                        let stack = &preset["stacks"][idx.as_u64().unwrap() as usize];
                        let global = req["allowGlobalQuake"] != false;
                        let sasmex = req["allowSasmex"] == true;
                        let cea = req["allowCeaCenc"] == true;
                        let cwa = req["allowCwa"] == true;
                        let jma = req["allowJma"] == true;
                        let other_builtin = req["allowOtherBuiltIn"] == true;
                        let rule = global
                            .then(|| Rule::read(preset, stack).ok())
                            .flatten()
                            .or_else(|| {
                                sasmex::read(preset, stack, sasmex, cea, cwa, jma, other_builtin)
                                    .ok()
                            })
                            .ok_or("Enabled OBS preset has a non-migrated rule")?;
                        rules.push(rule);
                    }
                }
                self.rules = rules;
                if selected.as_array().unwrap().is_empty() {
                    self.stop_listening();
                    session.apply(&json!({"op":"stopListening"}))?;
                }
            }
            "inputGlobalQuakeV1" => {
                let event = &req["event"];
                if req["tsunamiReceipt"] == true {
                    return Ok(());
                }
                let mut matching_waits: Vec<_> = self
                    .waiters
                    .iter()
                    .filter_map(|(&(due, order), job)| {
                        job.match_report
                            .as_ref()
                            .is_some_and(|wait| wait.matches(event))
                            .then_some((order, due))
                    })
                    .collect();
                matching_waits.sort_unstable();
                for (order, due) in matching_waits {
                    let mut job = self.waiters.remove(&(due, order)).unwrap();
                    job.match_report = None;
                    self.schedule(job)?;
                }
                for rule in self.rules.clone() {
                    if !rule.matches(event, &req["phase"]) {
                        continue;
                    }
                    let mut accepted = Vec::new();
                    session.trigger(
                        &json!({"matched":true,"oncePerEvent":if rule.report_wait.is_some() {"false"} else {"true"},
                        "presetId":rule.preset,"stackId":rule.stack,"event":event,"phase":req["phase"]}),
                        &mut accepted,
                    )?;
                    let Some(start) = accepted.first() else {
                        continue;
                    };
                    let id = s(start, "executionId")?.to_owned();
                    let job = DelayedStop {
                        execution_id: id.clone(),
                        duration_ms: rule.duration_ms,
                        block: rule.stop,
                        match_report: rule
                            .report_wait
                            .map(|rule| sasmex::ReportWait::new(rule, event)),
                    };
                    if Self::record(session, &id, &rule.start, now, out)? {
                        // _advance awaits the first real StartRecord completion
                        // before it begins the delay. A second owner suppresses
                        // IO and proceeds to its own program delay immediately.
                        self.pending_start.insert(id, job);
                    } else {
                        self.schedule(job)?;
                    }
                }
            }
            "startGlobalQuakeAckV1" => {
                let id = s(req, "executionId")?;
                let Some(job) = self.pending_start.remove(id) else {
                    // Duplicate or late acknowledgement after cancellation.
                    return Ok(());
                };
                if req["success"] == true {
                    self.schedule(job)?;
                } else {
                    session.apply(
                        &json!({"op":"startFailed","executionId":id,"blockType":"startRecord"}),
                    )?;
                    session.apply(&json!({"op":"programFailed","executionId":id}))?;
                }
            }
            "tickGlobalQuakeV1" => {}
            _ => return Err("Unknown GlobalQuake program operation".into()),
        }
        Ok(())
    }

    fn schedule(&mut self, job: DelayedStop) -> Result<()> {
        let delay = job
            .match_report
            .as_ref()
            .map_or(job.duration_ms, |wait| wait.timeout_ms());
        let due = self
            .now
            .checked_add(delay)
            .ok_or("OBS delay clock overflow")?;
        if job.match_report.is_some() {
            if self.waiters.len() >= 64 {
                if let Some(&oldest) = self.waiters.keys().min_by_key(|key| key.1) {
                    self.waiters.remove(&oldest);
                }
            }
            self.waiters.insert((due, self.serial), job);
        } else {
            self.scheduled.insert((due, self.serial), job);
        }
        self.serial += 1;
        Ok(())
    }

    fn record(
        session: &mut Session,
        id: &str,
        block: &Value,
        now: i64,
        out: &mut Vec<Value>,
    ) -> Result<bool> {
        let count = out.len();
        session.record_block(&json!({"executionId":id,"resolvedBlock":block}), out)?;
        for intent in &mut out[count..] {
            intent["atMs"] = json!(now);
        }
        Ok(out.len() != count)
    }
}
