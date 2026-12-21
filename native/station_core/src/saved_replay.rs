//! Saved EEW history playback on the existing unified event actor.
//! One scheduler for selected reports and independently expiring linked groups.
#[path = "saved_replay_linked.rs"]
mod linked;
#[path = "saved_replay_stations.rs"]
mod stations;
#[path = "saved_replay_wire.rs"]
pub(super) mod wire;
use super::Engine;
use crate::unified_event_policy::*;
use serde_json::{json, Value};
use std::collections::{HashMap, VecDeque};

#[cfg(test)]
#[path = "saved_replay_tests.rs"]
mod tests;

const DAY: i64 = 86_400 * SECOND;
const HOLD: i64 = 30 * SECOND;

struct Report {
    original: Value,
    sequence: i64,
    at: i64,
}

pub(super) struct SavedReplay {
    pub(super) session: String,
    reports: Vec<Report>,
    played: usize,
    basis: &'static str,
    start_clock: i64,
    offset: i64,
    end: i64,
    request: Option<i64>,
    waiting_read: Option<i64>,
    linked: Option<linked::PlanDisplay>,
    expiries: VecDeque<(i64, Vec<Value>)>,
    stations: Option<stations::Playback>,
    finish_retry: Option<i64>,
}

fn consistent(group: &[&Value], times: &[Option<i64>]) -> bool {
    let mut sequences = HashMap::<(&str, &str), Vec<(i64, i64)>>::new();
    for (&event, &time) in group.iter().zip(times) {
        let Some(at) = time else {
            return false;
        };
        if instant(event, "originTime")
            .is_some_and(|origin| !(0..=DAY).contains(&at.saturating_sub(origin)))
        {
            return false;
        }
        if !b(event, "isCanceled") && b(event, "hasReportSequence") {
            if let Some(n) = first_number(s(event, "reportNumText")).filter(|&n| n > 0) {
                sequences
                    .entry((s(event, "source"), s(event, "eventId")))
                    .or_default()
                    .push((n, at));
            }
        }
    }
    sequences.values_mut().all(|items| {
        items.sort_by_key(|p| p.0);
        items.windows(2).all(|p| p[0].1 <= p[1].1)
    })
}

fn prepare_group(
    engine: &Engine,
    group: &[Value],
    prepared: bool,
    capture: Option<i64>,
    forced: Option<&'static str>,
    stations: &[stations::Frame],
) -> Result<(&'static str, Vec<Report>, i64), &'static str> {
    let rows: Vec<_> = group
        .iter()
        .filter(|e| {
            if prepared {
                b(e, "hasReplayPayload")
            } else {
                !b(e, "$payloadAbsent")
            }
        })
        .collect();
    if rows.is_empty() || rows.len() > 1000 {
        return Err("invalid report count");
    }
    for e in &rows {
        if !b(e, "isEew")
            || b(e, "isJmaLpgm")
            || !e["volcanoEvent"].is_null()
            || s(e, "eventId").is_empty()
            || s(e, "source").is_empty()
            || i(e, "$token") == 0
            || !(-12..=14).contains(&i(e, "timeZone"))
            || !n(e, "magnitude").is_finite()
            || n(e, "magnitude") > (i64::MAX / 60 / SECOND) as f64
            || !n(e, "depth").is_finite()
            || (!e["lat"].is_null() && !(n(e, "lat").abs() <= 90.0))
            || (!e["lng"].is_null() && !(n(e, "lng").abs() <= 180.0))
        {
            return Err("not an in-memory EEW report");
        }
    }
    let source: Vec<_> = rows
        .iter()
        .map(|e| {
            if prepared {
                let mut timing = (*e).clone();
                timing["sourcePayload"] = e["replaySourceClock"].clone();
                crate::replay_policy::report_instant(&timing)
            } else {
                crate::replay_policy::report_instant(e)
            }
        })
        .collect();
    let arrival: Vec<_> = rows
        .iter()
        .map(|e| {
            if prepared {
                e["arrivalMicros"].as_i64()
            } else {
                absolute(s(e, "arrivedAt"), engine.offset)
            }
        })
        .collect();
    let arrival_valid = consistent(&rows, &arrival);
    if !stations.is_empty() && !arrival_valid {
        return Err("stations require arrival clock");
    }
    let (basis, times) = if let Some(basis) = forced {
        if !stations.is_empty() && basis != "arrival" {
            return Err("missing linked clock");
        }
        let times = if basis == "arrival" { arrival } else { source };
        if !consistent(&rows, &times) {
            return Err("missing linked clock");
        }
        (basis, times)
    } else if stations.is_empty() && consistent(&rows, &source) {
        ("report", source)
    } else if arrival_valid {
        ("arrival", arrival)
    } else {
        ("manual", vec![Some(0); rows.len()])
    };
    let mut reports: Vec<_> = rows
        .into_iter()
        .zip(times)
        .map(|(e, t)| Report {
            original: e.clone(),
            sequence: first_number(s(e, "reportNumText")).unwrap_or(0),
            at: t.unwrap(),
        })
        .collect();
    // Stable ties: source or arrival time, non-cancellation, report number,
    // then the original input order. Manual packages have no time sort.
    reports.sort_by_key(|r| (r.at, b(&r.original, "isCanceled"), r.sequence));
    if basis == "manual" {
        let origin = instant(&reports[0].original, "originTime")
            .or_else(|| prepared.then_some(0))
            .ok_or("missing manual origin")?;
        for row in &mut reports {
            row.at = origin;
        }
    }
    let start = reports[0].at;
    let last = reports.last().unwrap();
    if last.at.saturating_sub(start) > DAY {
        return Err("history spans over 24h");
    }
    let mut end = last.at.saturating_add(HOLD);
    if let Some(origin) = instant(&last.original, "originTime") {
        let span = duration(&last.original)
            .checked_mul(SECOND)
            .ok_or("invalid duration")?;
        end = end.max(origin.checked_add(span).ok_or("invalid expiry")?);
    }
    if let Some(capture) = capture {
        if !(0..=DAY).contains(&capture.saturating_sub(start)) {
            return Err("invalid capture end");
        }
        end = end.max(capture);
    }
    if stations
        .iter()
        .any(|frame| frame.at.abs_diff(start) > DAY as u64)
    {
        return Err("invalid capture end");
    }
    if let Some(last) = stations.iter().map(|frame| frame.at).max() {
        end = end.max(last.saturating_add(HOLD));
    }
    Ok((basis, reports, end))
}
impl SavedReplay {
    fn load(engine: &Engine, intent: &Value) -> Result<Self, &'static str> {
        let request = intent["request"].as_i64().filter(|&n| n > 0);
        let linked_groups = intent["linkedGroups"].as_array();
        if request.is_none() && (linked_groups.is_some() || !intent["stationFrames"].is_null()) {
            return Err("missing saved replay request");
        }
        let group = if let Some(loaded) = intent["loadedReports"].as_array() {
            if request.is_none() || (!b(intent, "preparedSingle") && linked_groups.is_none()) {
                return Err("missing saved replay request");
            }
            loaded
        } else {
            let token = intent["groupToken"]
                .as_i64()
                .filter(|&t| t != 0)
                .ok_or("missing group token")?;
            engine
                .history
                .iter()
                .find(|rows| rows.first().is_some_and(|e| i(e, "$token") == token))
                .ok_or("history selection is stale")?
        };
        let capture = intent["captureEndedUs"].as_i64();
        let station_frames = stations::frames(&intent["stationFrames"])?;
        let (basis, reports, end) = prepare_group(
            engine,
            group,
            request.is_some(),
            capture,
            None,
            &station_frames,
        )?;
        let (basis, reports, end, expiries, linked, station_frames) =
            if let Some(groups) = linked_groups {
                linked::assemble(
                    engine,
                    (basis, reports, end),
                    capture,
                    groups,
                    station_frames,
                    b(intent, "importPreviewRepeatedSkips"),
                )?
            } else {
                (
                    basis,
                    reports,
                    end,
                    VecDeque::new(),
                    None,
                    stations::merge(station_frames)?,
                )
            };
        let start = reports[0].at;
        Ok(Self {
            session: format!(
                "replay-{}-{}",
                engine.eew_now,
                request
                    .map(|n| n as u64)
                    .unwrap_or_else(|| engine.saved_serial.wrapping_add(1))
            ),
            reports,
            played: 0,
            basis,
            start_clock: engine.clock,
            offset: engine.eew_now.saturating_sub(start),
            end,
            request,
            waiting_read: None,
            linked,
            expiries,
            stations: stations::Playback::new(station_frames),
            finish_retry: None,
        })
    }

    // Prepare and drop the same linked plan without installing a session.
    // This read-only preview has one candidate and header metadata only; its
    // result authorizes the host to materialize that old archive if selected.
    pub(super) fn select_legacy_import_local(engine: &Engine, command: &Value) -> Value {
        let Some(groups) = command["linkedGroups"].as_array() else {
            return json!({"error": "invalid legacy replay candidates"});
        };
        if !(1..=2).contains(&groups.len()) {
            return json!({"error": "invalid legacy replay candidates"});
        }
        fn capture_header(group: &mut Value, last: Option<i64>) {
            if let Some(end) = last.map(|at| at.saturating_add(30_000_000)) {
                let explicit = group["captureEndedUs"].as_i64();
                group["captureEndedUs"] = json!(explicit.map_or(end, |value| value.max(end)));
            }
        }
        let mut preview = command.clone();
        capture_header(&mut preview, command["anchorLastFrameUs"].as_i64());
        for (index, group) in groups.iter().enumerate() {
            let own = group["legacyFrameKeys"].as_array();
            let keys = own.or_else(|| (groups.len() == 1)
                .then(|| command["localFrameKeys"].as_array()).flatten());
            let last = keys.into_iter().flatten()
                .filter_map(|key| key.as_str()?.rsplit('_').next()?.parse::<i64>().ok())
                .max();
            capture_header(&mut preview["linkedGroups"][index], last);
        }
        match Self::load(engine, &preview) {
            Ok(plan) => json!({
                "includeLocal": plan.linked.as_ref().is_some_and(|v| !v.selected_candidates.is_empty()),
                "selectedCandidates": plan.linked.as_ref().map(|v| v.selected_candidates.clone()).unwrap_or_default(),
            }),
            Err(error) => json!({"error": error}),
        }
    }

    pub(super) fn bases(&self) -> impl Iterator<Item = i64> + '_ {
        self.reports
            .iter()
            .map(|row| i(&row.original, "$token"))
            .chain(
                self.linked
                    .iter()
                    .flat_map(|plan| plan.anchor.iter().map(|&(token, _)| token)),
            )
    }
    pub(super) fn deadline(&self) -> Option<i64> {
        self.report_deadline()
            .into_iter()
            .chain(self.expiry_deadline())
            .chain(self.stations.as_ref().and_then(|s| {
                s.next_at()
                    .map(|at| self.clock_at(at).max(self.start_clock))
            }))
            .chain(
                self.stations
                    .as_ref()
                    .and_then(stations::Playback::publish_at),
            )
            .min()
    }
    pub(super) fn station_update(&mut self) -> Option<Value> {
        self.stations.as_mut()?.take(self.request?)
    }
    fn advance_stations(&mut self, clock: i64) {
        let position = self.reports[0]
            .at
            .saturating_add(clock.saturating_sub(self.start_clock).max(0));
        if let Some(stations) = &mut self.stations {
            stations.advance(clock, position);
        }
    }
    fn clock_at(&self, at: i64) -> i64 {
        self.start_clock
            .saturating_add(at.saturating_sub(self.reports[0].at))
    }
    fn expiry_deadline(&self) -> Option<i64> {
        self.expiries.front().map(|(at, _)| self.clock_at(*at))
    }
    fn report_deadline(&self) -> Option<i64> {
        if self.waiting_read.is_some() {
            return None;
        }
        let target = match self.reports.get(self.played) {
            Some(_) if self.basis == "manual" => return None,
            Some(row) => row.at,
            None => return self.finish_retry.or_else(|| Some(self.clock_at(self.end))),
        };
        Some(self.clock_at(target))
    }
    fn status(&self, clock: i64, active: bool) -> Value {
        let mut result = json!({"session":self.session,"active":active,"played":self.played,"total":self.reports.len(),
            "holding":active && self.played==self.reports.len(),"basis":self.basis,
            "startUs":self.reports[0].at,"endUs":self.end,"offsetUs":self.offset,
            "positionUs":self.reports[0].at.saturating_add(clock.saturating_sub(self.start_clock).max(0))});
        if let Some(id) = self.request {
            result["request"] = json!(id);
            if let Some(stations) = &self.stations {
                result["stationCount"] = json!(stations.count());
            }
            if let Some(linked) = &self.linked {
                result["linkedEventCount"] = json!(linked.event_count);
                result["skipped"] = json!(linked.skipped);
                result["missingAnchorTime"] = json!(linked.missing_anchor);
                result["anchorBasis"] = json!(linked.anchor_basis);
            }
            if active && self.played <= 1 {
                result["plan"] = if let Some(linked) = &self.linked {
                    json!(linked.anchor)
                } else {
                    json!(self
                        .reports
                        .iter()
                        .map(|r| (i(&r.original, "$token"), r.at))
                        .collect::<Vec<_>>())
                };
            }
        }
        result
    }
}

impl Engine {
    fn saved_play(&mut self, c: &Value) {
        let plan = match SavedReplay::load(self, c) {
            Ok(plan) => plan,
            Err(message) => {
                let mut failure = json!({"error":message});
                if let Some(request) = c["request"].as_i64() {
                    failure["request"] = json!(request);
                }
                self.saved_update = Some(failure);
                return;
            }
        };
        self.stop_saved();
        self.saved_serial = self.saved_serial.wrapping_add(1);
        self.saved_replay = Some(plan);
        self.saved_replay
            .as_mut()
            .unwrap()
            .advance_stations(self.clock);
        self.deliver_saved();
    }

    pub(super) fn saved_intent(&mut self, c: &Value) {
        let intent = s(c, "intent");
        if intent == "play" {
            if let Some(request) = c["request"].as_i64() {
                self.saved_wire.retire_through(request);
            }
            self.saved_play(c);
            return;
        }
        if matches!(intent, "stageBegin" | "stagePart" | "stageAbort") {
            self.saved_stage(c, intent);
            return;
        }
        if intent == "stop" {
            if let Some(request) = c["request"].as_i64() {
                self.saved_wire.abort(request);
            }
        }
        let Some(plan) = self.saved_replay.as_ref() else {
            return;
        };
        let matched = if let Some(id) = plan.request {
            c["request"].as_i64() == Some(id)
        } else {
            s(c, "session") == plan.session
        };
        if !matched {
            return;
        }
        match s(c, "intent") {
            "next"
                if plan.basis == "manual"
                    && plan.played < plan.reports.len()
                    && plan.waiting_read.is_none() =>
            {
                self.deliver_saved()
            }
            "loaded" | "readFailed"
                if plan.waiting_read.is_some() && c["readBase"].as_i64() == plan.waiting_read =>
            {
                if s(c, "intent") == "loaded" && i(&c["event"], "$token") != 0 {
                    self.saved_replay.as_mut().unwrap().waiting_read = None;
                    self.publish_saved_report(c["event"].clone());
                } else {
                    self.stop_saved();
                    if let Some(out) = self.saved_update.as_mut() {
                        out["readError"] = c["error"].clone();
                    }
                }
            }
            "stationLoaded" | "stationReadFailed" | "stationInferred" => {
                let Some(id) = c["readId"].as_u64().and_then(|n| usize::try_from(n).ok()) else {
                    return;
                };
                let plan = self.saved_replay.as_mut().unwrap();
                let Some(station) = plan.stations.as_mut() else {
                    return;
                };
                match s(c, "intent") {
                    "stationLoaded" if station.waiting_on(id) => {
                        station.loaded(id, self.clock);
                        plan.advance_stations(self.clock);
                    }
                    "stationReadFailed" if station.waiting_on(id) => {
                        self.stop_saved();
                        if let Some(out) = self.saved_update.as_mut() {
                            out["stationError"] = c["error"].clone();
                        }
                    }
                    "stationInferred" => station.inferred(id),
                    _ => {}
                }
            }
            "stop" => self.stop_saved(),
            _ => {}
        }
    }

    fn saved_stage(&mut self, c: &Value, intent: &str) {
        let Some(request) = c["request"].as_i64().filter(|n| *n > 0) else {
            return;
        };
        let number = |key: &str| c[key].as_u64().and_then(|n| usize::try_from(n).ok());
        let state = match intent {
            "stageBegin" => number("bytes")
                .and_then(|bytes| self.saved_wire.begin(request, bytes, self.clock))
                .map(Ok),
            "stagePart" => self.saved_wire.part(request,
                number("part").unwrap_or(usize::MAX), c["payload"].as_str().unwrap_or(""), self.clock),
            "stageAbort" => {
                if self.saved_wire.abort(request) {
                    self.saved_update = Some(json!({"request":request,"stageAborted":true}));
                }
                return;
            }
            _ => unreachable!(),
        };
        if let Some(state) = state {
            self.saved_update = Some(match state {
                Ok(next) => json!({"request":request,"stageNext":next}),
                Err(error) => json!({"request":request,"stageError":error}),
            });
        }
    }

    pub(super) fn stop_saved(&mut self) {
        if let Some(plan) = self.saved_replay.take() {
            self.clear_replay(&plan.session);
            self.saved_update = Some(plan.status(self.clock, false));
        }
    }

    pub(super) fn tick_saved(&mut self) {
        let Some(plan) = self.saved_replay.as_mut() else {
            return;
        };
        plan.advance_stations(self.clock);
        let due = plan.report_deadline();
        if plan
            .expiry_deadline()
            .is_some_and(|expiry| expiry <= self.clock && due.is_none_or(|report| expiry < report))
        {
            let plan = self.saved_replay.as_mut().unwrap();
            let (_, originals) = plan.expiries.pop_front().unwrap();
            let session = plan.session.clone();
            for mut original in originals {
                original["eventId"] = json!(format!("{session}:{}", s(&original, "eventId")));
                original["$replaySessionId"] = json!(session);
                self.expire_replay(&original);
            }
            return;
        }
        if due.is_some_and(|due| due <= self.clock) {
            if plan.played < plan.reports.len() {
                self.deliver_saved();
            } else if plan.stations.as_ref().is_some_and(stations::Playback::busy) {
                // Keep the old 100ms natural-end rendezvous with the existing
                // consumer, but its retry belongs to the same replay clock.
                plan.finish_retry = Some(self.clock.saturating_add(stations::FINISH_RETRY));
            } else {
                self.stop_saved();
            }
        }
    }

    fn deliver_saved(&mut self) {
        let plan = self.saved_replay.as_mut().unwrap();
        let event = &plan.reports[plan.played].original;
        if plan.request.is_some() && b(event, "replayRead") {
            let token = i(event, "$token");
            plan.waiting_read = Some(token);
            let mut state = plan.status(self.clock, true);
            state["readBase"] = json!(token);
            self.saved_update = Some(state);
            return;
        }
        let event = event.clone();
        self.publish_saved_report(event);
    }

    fn publish_saved_report(&mut self, mut event: Value) {
        let plan = self.saved_replay.as_mut().unwrap();
        plan.played += 1;
        if plan.played == plan.reports.len() {
            // Timer latency and manual delays must not eat the final 30s hold.
            plan.end = plan.end.max(
                plan.reports[0]
                    .at
                    .saturating_add(self.clock.saturating_sub(plan.start_clock))
                    .saturating_add(HOLD),
            );
        }
        event["eventId"] = json!(format!("{}:{}", plan.session, s(&event, "eventId")));
        event["$replaySessionId"] = json!(plan.session);
        event["$replayOffsetUs"] = json!(plan.offset);
        event["arrivedAt"] = json!(iso_utc(self.eew_now));
        event["isHistory"] = json!(false);
        event["isSnapshot"] = json!(false);
        event["apiTypeLabel"] = json!("Mock 路 鍥炴斁");
        self.saved_update = Some(plan.status(self.clock, true));
        let before = self.views.len();
        self.present_replay(&event);
        if self.views.len() != before {
            // The Dart codec reuses the immutable original body by base token.
            self.views[before]["savedReplay"] = json!({
                "eventId":event["eventId"],"session":event["$replaySessionId"],
                "offsetUs":event["$replayOffsetUs"],"apiTypeLabel":event["apiTypeLabel"],
                "isHistory":event["isHistory"],"isSnapshot":event["isSnapshot"]
            });
        }
    }
}
