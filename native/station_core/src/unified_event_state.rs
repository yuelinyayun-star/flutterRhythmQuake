use crate::unified_event_policy::*;
use serde_json::{json, Value};
use std::collections::HashMap;

#[path = "foreground_notice_runtime.rs"]
mod foreground_notices;
#[path = "hosted_notice_runtime.rs"]
mod hosted_notices;
#[path = "notification_settings_runtime.rs"]
mod notification_settings;
#[path = "saved_replay.rs"]
mod saved_replay;
#[path = "unified_product_overlay.rs"]
mod product_overlay;
#[path = "saved_replay_zip.rs"]
mod saved_replay_zip;
#[path = "saved_replay_legacy.rs"]
mod saved_replay_legacy;

#[derive(Default)]
pub struct Engine {
    pub identity: Identity,
    pub active: Vec<Value>,
    pub history: Vec<Vec<Value>>,
    history_first: Vec<i64>,
    history_ids: Vec<String>,
    dismissed: Times,
    reviewed: Times,
    canceled: Times,
    ignored: HashMap<String, i64>,
    ignored_order: Vec<String>,
    accepted_eew: HashMap<String, i64>,
    accepted_eew_seen: Times,
    no_update_seen: Times,
    bodies: HashMap<String, Times>,
    deadlines: HashMap<String, i64>,
    effects: HashMap<String, (i64, Value)>,
    config: Value,
    clock: i64,
    now: i64,
    source_now: i64,
    eew_now: i64,
    offset: i64,
    next_view: i64,
    views: Vec<Value>,
    actions: Vec<Value>,
    #[cfg(any(target_arch = "wasm32", test))]
    obs_intents: Vec<Value>,
    #[cfg(any(target_arch = "wasm32", test))]
    web_recording: bool,
    #[cfg(any(target_arch = "wasm32", test))]
    web_recording_keys: std::collections::HashSet<(String, String)>,
    #[cfg(any(target_arch = "wasm32", test))]
    web_station_prefix: Option<String>,
    #[cfg(any(target_arch = "wasm32", test))]
    web_station_keys: HashMap<(String, String), std::collections::HashSet<String>>,
    persist_due: Option<i64>,
    catalog: crate::unified_catalog_history::CatalogHistory,
    bucket_policy: crate::unified_catalog_bucket::BucketPolicy,
    early_rows: Vec<Value>,
    lpgm_display: crate::jma_lpgm_display::LpgmDisplay,
    #[cfg(any(target_arch = "wasm32", test))]
    web_lpgm: crate::jma_lpgm_display::WebLpgmIngress,
    wave_display: Option<crate::eew_wave_runtime::WaveDisplay>,
    wave_generation: u64,
    saved_replay: Option<saved_replay::SavedReplay>,
    saved_wire: saved_replay::wire::Wire,
    saved_serial: u64,
    saved_update: Option<Value>,
    front_notice: Option<foreground_notices::ForegroundMirror>,
    notice_sequence: u64,
    notice_intents: Vec<Value>,
    hosted_notices: Option<hosted_notices::HostedNotices>,
    hosted_notice_serial: u64,
    hosted_notice_rows: Vec<Value>,
    notification_settings: Option<notification_settings::Runtime>,
    notification_settings_result: Option<Value>,
    notification_settings_serial: u64,
    product_revision: u64,
    sync_product_overlay: product_overlay::Overlay,
    accepted_event_store: Option<crate::accepted_event_store::AcceptedEventStore>,
}
impl Engine {
    #[cfg(test)]
    pub(crate) fn attach_accepted_event_store(
        &mut self,
        store: crate::accepted_event_store::AcceptedEventStore,
    ) {
        self.accepted_event_store = Some(store);
    }

    pub(crate) fn accepted_checkpoint_deadline(&self) -> Option<i64> {
        self.accepted_event_store.as_ref()?.next_checkpoint()
    }

    pub(crate) fn dispatch_accepted_checkpoint(&mut self, monotonic_us: i64) {
        if let Some(store) = self.accepted_event_store.as_mut() {
            if let Err(error) = store.dispatch_checkpoint(monotonic_us) {
                eprintln!("[AcceptedEvents] could not start checkpoint worker: {error}");
            }
        }
    }

    pub(crate) fn flush_accepted_event_store(&mut self) -> std::io::Result<()> {
        if let Some(store) = self.accepted_event_store.as_mut() {
            store.flush()?;
        }
        Ok(())
    }

    fn remember_ignored(&mut self, key: String, number: i64) {
        if !self.ignored.contains_key(&key) {
            self.ignored_order.push(key.clone());
        }
        self.ignored.insert(key, number);
    }
    fn startup_history(&mut self, c: &Value) {
        let Some(input) = c["groups"].as_array() else {
            return;
        };
        let restored = i(c, "restoredCount") as usize;
        let mut groups = Vec::<(usize, String, i64, Vec<Value>)>::new();
        let mut index = HashMap::new();
        for (j, raw) in input.iter().enumerate() {
            let Some(rows) = raw.as_array() else {
                continue;
            };
            if rows.is_empty() {
                continue;
            }
            if rows.iter().any(|e| {
                self.config["blockedSources"]
                    .as_array()
                    .is_some_and(|v| v.iter().any(|source| source == s(e, "source")))
            }) {
                continue;
            }
            let id = c["eventIds"][j]
                .as_str()
                .unwrap_or(s(&rows[0], "eventId"))
                .to_owned();
            let key = (s(&rows[0], "source").to_owned(), id.clone());
            let first = c["firstArrivedUs"][j].as_i64().unwrap_or(self.now);
            if let Some(&old_index) = index.get(&key) {
                let old: &mut (usize, String, i64, Vec<Value>) = &mut groups[old_index];
                if j < restored {
                    *old = (j, id, first, rows.clone());
                } else {
                    for e in rows.iter().rev() {
                        let records = &mut old.3;
                        let duplicate = records.iter().position(|v| {
                            if s(v, "source") == "iclEew" && s(e, "source") == "iclEew" {
                                report_sort(v) == report_sort(e)
                            } else {
                                v["reportNumText"] == e["reportNumText"]
                                    && v["isCanceled"] == e["isCanceled"]
                            }
                        });
                        if let Some(k) = duplicate {
                            if s(e, "source") != "iclEew" {
                                records[k] = e.clone();
                            }
                        } else {
                            records.insert(0, e.clone());
                        }
                        records.sort_by(|a, bv| {
                            b(bv, "isCanceled")
                                .cmp(&b(a, "isCanceled"))
                                .then_with(|| report_sort(bv).cmp(&report_sort(a)))
                        });
                    }
                }
            } else {
                index.insert(key, groups.len());
                groups.push((j, id, first, rows.clone()));
            }
        }
        let mut history_tokens = Vec::with_capacity(groups.len());
        self.history.clear();
        self.history_ids.clear();
        self.history_first.clear();
        for (input_index, id, first, rows) in groups {
            history_tokens.push(json!([
                input_index,
                rows.iter().map(|e| i(e, "$token")).collect::<Vec<_>>()
            ]));
            self.history.push(rows);
            self.history_ids.push(id);
            self.history_first.push(first);
        }
        for j in (0..self.history.len()).rev() {
            let first = &self.history[j][0];
            let mut anchor = first;
            for active in &self.active {
                if self.identity.same_eew(active, first) {
                    anchor = active;
                    break;
                }
            }
            for report in &self.history[j] {
                self.identity.remember_alias(anchor, report, true);
            }
            if b(first, "isCanceled") {
                self.canceled.put(
                    self.key(first),
                    absolute(s(first, "arrivedAt"), self.offset).unwrap_or(self.history_first[j]),
                );
            }
        }
        self.canceled.prune(self.now, 24 * 3600 * SECOND, 200);
        self.actions.push(json!(["startupHistory", history_tokens]));
        self.retain_history();
        self.action("persistSeen", &Value::Null);
    }
    pub fn next_deadline(&self) -> Option<i64> {
        self.business_deadline()
            .into_iter()
            .chain(self.wave_display.as_ref().and_then(|w| w.next_deadline()))
            .min()
    }
    fn business_deadline(&self) -> Option<i64> {
        self.deadlines
            .values()
            .copied()
            .chain(self.effects.values().map(|v| v.0))
            .chain(self.persist_due)
            .chain(self.lpgm_display.next_deadline())
            .chain(self.saved_replay.as_ref().and_then(|p| p.deadline()))
            .chain(self.saved_wire.deadline())
            .chain(self.hosted_notices.as_ref().and_then(|state| state.deadline()))
            .min()
    }
    fn cfg(&self, k: &str) -> bool {
        b(&self.config, k)
    }
    fn key(&self, e: &Value) -> String {
        self.identity.key(e)
    }
    fn first(&self, e: &Value) -> Option<&Value> {
        let key = self.key(e);
        self.active.iter().find(|v| self.key(v) == key)
    }
    fn remaining(&self, e: &Value) -> i64 {
        remaining(
            e,
            self.first(e),
            self.now,
            if b(e, "isEew") {
                self.eew_now
            } else {
                self.source_now
            },
            self.offset,
            self.cfg("showStale"),
        )
    }
    fn action(&mut self, kind: &str, e: &Value) {
        if kind.starts_with("persist") {
            self.persist_due.get_or_insert(self.clock + 250_000);
            return;
        }
        self.actions.push(json!([kind, i(e, "$token")]));
    }
    fn list(&mut self, e: &Value) {
        if b(e, "isEew") {
            return;
        }
        if s(e, "source") == "earlyEst" && !e["originTime"].is_null() {
            // Admission must see a history report immediately, even while its
            // immutable UI row is waiting for the asynchronous list binding.
            let mut row = e.clone();
            row["$quakeSource"] = json!("earlyEst");
            row["reviewType"] = message_fields(e)["reviewType"].clone();
            row["$historyRecord"] = json!(true);
            let result=self.bucket_policy.upsert(&json!({"bucket":"earlyEst","rows":self.early_rows,"incoming":row,"replayOnly":b(e,"isHistory")}));
            self.early_rows = result["indices"]
                .as_array()
                .unwrap()
                .iter()
                .map(|j| {
                    let j = j.as_i64().unwrap();
                    if j < 0 {
                        row.clone()
                    } else {
                        self.early_rows[j as usize].clone()
                    }
                })
                .collect();
        }
        self.actions
            .push(json!(["list", i(e, "$token"), message_fields(e)]));
    }
    fn view(&mut self, mut e: Value, base: i64, inherit: Value, arrival: Option<&Value>) -> Value {
        self.next_view -= 1;
        let token = self.next_view;
        e["$token"] = json!(token);
        if let Some(value) = arrival {
            e["arrivedAt"] = value.clone();
        }
        let arrival = absolute(s(&e, "arrivedAt"), self.offset);
        self.views.push(json!({"id":token,"base":base,"inherit":inherit,"arrivalUs":arrival,"arrivalUtc":s(&e,"arrivedAt").ends_with('Z')}));
        e
    }
    fn stamp(&self, e: &Value) -> Value {
        if e["arrivedAt"].is_null() {
            self.config["nowIso"].clone()
        } else {
            e["arrivedAt"].clone()
        }
    }
    fn remember(&mut self, e: &Value) {
        if !b(e, "isEew") {
            self.identity.remember(e, self.now);
        } else {
            let key = self.key(e);
            let old = self.accepted_eew.get(&key).copied().unwrap_or(report(e));
            self.accepted_eew.insert(key.clone(), old.max(report(e)));
            self.accepted_eew_seen.put(key, self.now);
            self.accepted_eew_seen
                .prune(self.now, 24 * 3600 * SECOND, 100);
            self.accepted_eew
                .retain(|k, _| self.accepted_eew_seen.values.contains_key(k));
        }
        self.action("persistSeen", e);
    }
    fn remember_no_update(&mut self, e: &Value) {
        if let Some(key) = no_update_key(&self.identity, e) {
            self.no_update_seen.put(key, self.now);
            self.no_update_seen.prune(self.now, 48 * 3600 * SECOND, 500);
            self.action("persistNoUpdate", e);
        }
    }
    fn same_eew_index(&mut self, e: &Value) -> Option<usize> {
        self.active
            .iter()
            .position(|old| b(old, "isEew") && self.identity.same_eew(old, e))
    }
    fn add_history(&mut self, e: Value) {
        let old_index = self.history.iter().enumerate().position(|(j, group)| {
            group.first().is_some_and(|old| {
                (s(old, "source") == s(&e, "source") && self.history_ids[j] == s(&e, "eventId"))
                    || self.identity.same_eew(old, &e)
            })
        });
        let index = old_index.unwrap_or(0);
        if old_index.is_some() {
            let records = &mut self.history[index];
            let duplicate = records.iter().position(|v| {
                if s(v, "source") == "iclEew" && s(&e, "source") == "iclEew" {
                    report_sort(v) == report_sort(&e)
                } else {
                    v["reportNumText"] == e["reportNumText"] && v["isCanceled"] == e["isCanceled"]
                }
            });
            if let Some(k) = duplicate {
                if s(&e, "source") != "iclEew" {
                    records[k] = e;
                }
            } else {
                records.insert(0, e);
            }
            records.sort_by(|a, bv| {
                b(bv, "isCanceled")
                    .cmp(&b(a, "isCanceled"))
                    .then_with(|| report_sort(bv).cmp(&report_sort(a)))
            });
        } else {
            self.history_first.insert(
                0,
                absolute(s(&e, "arrivedAt"), self.offset).unwrap_or(self.now),
            );
            self.history_ids.insert(0, s(&e, "eventId").into());
            self.history.insert(0, vec![e]);
        }
        self.actions.push(json!([
            "history",
            old_index,
            index,
            self.history[index]
                .iter()
                .map(|v| i(v, "$token"))
                .collect::<Vec<_>>()
        ]));
        if self.cfg("historyLoaded") {
            self.retain_history();
        }
    }
    fn retain_history(&mut self) {
        let mut order = (0..self.history.len()).collect::<Vec<_>>();
        order.sort_by_key(|&j| std::cmp::Reverse(self.history_first[j]));
        if !self.cfg("historyKeepForever") {
            let max = i(&self.config, "historyMaxPerSource").max(1);
            let mut counts = HashMap::<String, i64>::new();
            order.retain(|&j| {
                let source = s(&self.history[j][0], "source").to_owned();
                let count = counts.entry(source).or_default();
                *count += 1;
                *count <= max
            });
        }
        let unchanged =
            order.len() == self.history.len() && order.iter().enumerate().all(|(i, &j)| i == j);
        if !unchanged {
            self.actions.push(json!(["historyOrder", order]));
            let mut history = std::mem::take(&mut self.history);
            self.history = order
                .iter()
                .map(|&j| std::mem::take(&mut history[j]))
                .collect();
            self.history_first = order.iter().map(|&j| self.history_first[j]).collect();
            self.history_ids = order.iter().map(|&j| self.history_ids[j].clone()).collect();
        }
    }
    fn schedule(&mut self, e: &Value) {
        let left = self.remaining(e).clamp(1, duration(e));
        self.deadlines
            .insert(self.key(e), self.clock.saturating_add(left * SECOND));
    }
    fn sort(&mut self) {
        let offset = self.offset;
        let now = self.now;
        self.active.sort_by(|a,b| product_overlay::display_order(a,b,offset,now));
    }
    fn suppressed_body(&mut self, e: &Value) -> bool {
        let Some(key) = body_cache_key(e) else {
            return false;
        };
        let source = if s(e, "source") == "emscEqlist" {
            "emsc"
        } else {
            s(e, "source")
        };
        let cache = self.bodies.entry(source.into()).or_default();
        cache.prune(self.now, 24 * 3600 * SECOND, 1000);
        let found = cache.values.contains_key(&key);
        cache.put(key, self.now);
        if !found {
            self.action("persistBodies", e);
        }
        found
    }
    fn no_update_blocked(&mut self, e: &Value) -> bool {
        let Some(key) = no_update_key(&self.identity, e) else {
            return false;
        };
        self.no_update_seen.prune(self.now, 48 * 3600 * SECOND, 500);
        self.no_update_seen.values.contains_key(&key)
            && !self
                .active
                .iter()
                .any(|v| no_update_key(&self.identity, v).as_ref() == Some(&key))
    }
    fn freshness(&self, e: &Value, previous: Option<&Value>) -> bool {
        if !b(e, "isEew") || !b(e, "isCanceled") || b(e, "isHistory") {
            return false;
        }
        if previous.is_some_and(|v| !cancellation_transition(v, e)) {
            return false;
        }
        if let Some(t) = instant(
            e,
            if e["reportTime"].is_null() {
                "originTime"
            } else {
                "reportTime"
            },
        ) {
            let age = self.eew_now - i(e, "$replayOffsetUs") - t;
            if (-5 * SECOND..20 * SECOND).contains(&age) {
                return true;
            }
        }
        previous.is_some_and(|old| {
            absolute(s(old, "arrivedAt"), self.offset)
                .is_some_and(|t| self.now >= t && self.now - t < timeout(old) * SECOND)
        })
    }
    pub fn admit(&mut self, mut e: Value, accepted: bool, suppress: bool) {
        if self.config["blockedSources"]
            .as_array()
            .is_some_and(|v| v.iter().any(|v| v == s(&e, "source")))
        {
            return;
        }
        if !e["volcanoEvent"].is_null() && !self.cfg("volcanoEnabled") {
            return;
        }
        if !b(&e, "isEew") && s(&e, "source") == "earlyEst" {
            let canonical = self.identity.canonical(&e);
            for old in self.active.iter() {
                if !b(old, "isEew")
                    && s(old, "source") == "earlyEst"
                    && !canonical.is_empty()
                    && self.identity.canonical(old) == canonical
                {
                    if crate::unified_catalog_bucket::information_order(old, &e) == Some(-1) {
                        return;
                    }
                }
            }
            for old in self
                .catalog
                .events("earlyEst")
                .chain(self.early_rows.iter())
            {
                if !canonical.is_empty()
                    && (canonical == catalog_id("earlyEst", s(old, "eventId"))
                        || crate::unified_catalog_bucket::same_catalog("earlyEst", old, &e))
                    && crate::unified_catalog_bucket::information_order(old, &e) == Some(-1)
                {
                    return;
                }
            }
        }
        let mut cancel = false;
        if b(&e, "isEew") {
            let key = self.key(&e);
            let index = self.same_eew_index(&e);
            let restoring = accepted
                && b(&e, "isCanceled")
                && !e["arrivedAt"].is_null()
                && elapsed(&e, self.now, self.eew_now, self.offset, false) < 20
                && !self.dismissed.values.contains_key(&key)
                && index.is_none();
            if self.canceled.values.contains_key(&key) && !restoring {
                return;
            }
            if b(&e, "isCanceled") {
                let mut previous = index.map(|j| self.active[j].clone());
                if previous.is_none() {
                    for j in 0..self.history.len() {
                        let old = self.history[j][0].clone();
                        if self.identity.same_eew(&old, &e) {
                            previous = Some(old);
                            break;
                        }
                    }
                }
                cancel = restoring || self.freshness(&e, previous.as_ref());
                if !cancel
                    || (accepted && elapsed(&e, self.now, self.eew_now, self.offset, false) >= 20)
                {
                    return;
                }
            }
        }
        if b(&e, "isEew")
            && !cancel
            && elapsed(&e, self.now, self.eew_now, self.offset, false) >= timeout(&e)
        {
            return;
        }
        if suppress
            && !b(&e, "isEew")
            && (absolute(s(&e, "arrivedAt"), self.offset)
                .is_some_and(|t| self.now - t >= duration(&e) * SECOND)
                || (uses_window(&e) && self.remaining(&e) <= 0))
        {
            self.list(&e);
            self.action("notify", &e);
            return;
        }
        if !b(&e, "isEew") && !accepted {
            let threshold = self.config["filters"][s(&e, "source")].as_f64();
            if let Some(t) = threshold {
                if t < 0.0 {
                    return;
                }
                if t > 0.0
                    && !(n(&e, "magnitude") >= t
                        || s(&self.config, "whitelist")
                            .split('|')
                            .map(str::trim)
                            .filter(|v| !v.is_empty())
                            .any(|v| s(&e, "hypocenter").contains(v)))
                {
                    return;
                }
            }
            if b(&e, "isHistory") {
                if !e["originTime"].is_null() {
                    self.list(&e);
                }
                self.action("notify", &e);
                return;
            }
            let newer = s(&e, "source") == "earlyEst"
                && self.active.iter().any(|v| {
                    self.identity.same_info(v, &e)
                        && first_number(s(v, "reportNumText"))
                            .zip(first_number(s(&e, "reportNumText")))
                            .is_some_and(|(a, b)| b > a)
                });
            if !newer && self.identity.seen_report(&e) {
                self.list(&e);
                self.remember(&e);
                self.action("notify", &e);
                return;
            }
            if agency(s(&e, "source")).is_some()
                && !self.identity.unseen_review(&e)
                && self.identity.seen.values.contains_key(&self.key(&e))
                && !self.active.iter().any(|v| self.key(v) == self.key(&e))
            {
                self.list(&e);
                self.action("notify", &e);
                return;
            }
            if self.suppressed_body(&e) {
                return;
            }
        }
        if b(&e, "isHistory") {
            if !b(&e, "isEew") && !e["originTime"].is_null() {
                self.list(&e);
                self.action("notify", &e);
            }
            return;
        }
        if !b(&e, "isEew")
            && (!accepted || uses_catalog(&e))
            && uses_window(&e)
            && self.remaining(&e) <= 0
        {
            if s(&e, "source") != "cencEqlist" {
                self.list(&e);
            }
            self.action("notify", &e);
            return;
        }
        let index = if b(&e, "isEew") {
            self.same_eew_index(&e)
        } else {
            self.active.iter().position(|v| {
                !b(v, "isEew") && s(v, "$replaySessionId").is_empty() && slot(v) == slot(&e)
            })
        };
        let key = self.key(&e);
        let old = index.map(|j| self.active[j].clone());
        if s(&e, "source") != "cwaEqlist" && self.dismissed.values.contains_key(&key) && !cancel {
            if !b(&e, "isEew")
                && review(&e) == "reviewed"
                && !self.reviewed.values.contains_key(&key)
            {
                self.dismissed.values.remove(&key);
                self.reviewed.values.remove(&key);
            } else {
                return;
            }
        }
        if !accepted && self.no_update_blocked(&e) {
            self.list(&e);
            self.action("notify", &e);
            return;
        }
        if b(&e, "isEew") {
            let stored = self.stored(&e, old.as_ref());
            if !cancel
                && stored.is_some_and(|v| report(&e) <= v)
                && !old
                    .as_ref()
                    .is_some_and(|v| self.identity.same_revision(v, &e))
            {
                return;
            }
            let arrival = self.stamp(&e);
            let hist = self.view(e.clone(), i(&e, "$token"), json!({}), Some(&arrival));
            self.add_history(hist);
            if cancel {
                self.canceled.put(key.clone(), self.now);
                self.canceled.prune(self.now, i64::MAX, 200);
                self.dismissed.values.remove(&key);
            }
        }
        let mut quiet = false;
        let mut new_info = false;
        if let Some(ref old) = old {
            let old_key = self.key(old);
            if b(&e, "isEew") {
                let stored = self.stored(&e, Some(old));
                if stored.is_some_and(|v| report(&e) <= v) && !self.identity.same_revision(old, &e)
                {
                    return;
                }
                if old_key != key {
                    self.deadlines.remove(&old_key);
                    self.effects.remove(&old_key);
                    self.dismissed.values.remove(&old_key);
                    self.reviewed.values.remove(&old_key);
                    self.ignored.remove(&old_key);
                    self.ignored_order.retain(|v| v != &old_key);
                }
                self.remember_ignored(key.clone(), stored.unwrap_or(report(&e)).max(report(&e)));
            } else {
                let precision = cenc_order(old, &e);
                if precision == Some(-1)
                    || (self.identity.same_info(old, &e)
                        && review(old) == "reviewed"
                        && review(&e) == "automatic")
                {
                    self.list(&e);
                    return;
                }
                if slot(&e) == "emsc" && !self.identity.same_info(old, &e) && !self.later(old, &e) {
                    self.list(&e);
                    self.action("notify", &e);
                    return;
                }
                if (s(&e, "source") == "usgsEqlist"
                    && s(old, "source") == s(&e, "source")
                    && self.identity.same_body(old, &e))
                    || (i(&e, "origin") != 3
                        && no_update(s(&e, "source")).is_some()
                        && no_update(s(old, "source")) == no_update(s(&e, "source"))
                        && self.identity.same_body(old, &e))
                    || (self.identity.same_info(old, &e) && self.identity.same_body(old, &e))
                {
                    return;
                }
                let publication = |v: &Value| {
                    if slot(&e) == "emsc" {
                        instant(v, "reportTime")
                    } else {
                        time(v, "reportTime")
                    }
                };
                if let (Some(a), Some(t)) = (publication(old), publication(&e)) {
                    if precision != Some(1)
                        && s(&e, "source") == "cencEqlist"
                        && i(&e, "origin") != 3
                        && time(old, "originTime") != Some(a)
                        && time(&e, "originTime") != Some(t)
                        && t - a >= 0
                        && t - a < 30 * SECOND
                    {
                        return;
                    }
                    let numbered = s(&e, "source") == "earlyEst"
                        && self.identity.same_info(old, &e)
                        && first_number(s(old, "reportNumText"))
                            .zip(first_number(s(&e, "reportNumText")))
                            .is_some_and(|(a, b)| b > a);
                    let lpgm = b(old, "isJmaLpgm")
                        && b(&e, "isJmaLpgm")
                        && old["jmaLpgmBulletin"]["eventId"] == e["jmaLpgmBulletin"]["eventId"]
                        && i(&e["jmaLpgmBulletin"], "serial")
                            > i(&old["jmaLpgmBulletin"], "serial");
                    let corrected = observed_revision(old, &e)
                        || (i(&e, "origin") != 3
                            && no_update(s(&e, "source")).is_some()
                            && no_update(s(old, "source")) == no_update(s(&e, "source"))
                            && s(old, "eventId") == s(&e, "eventId")
                            && !s(&e, "eventId").trim().is_empty()
                            && !self.identity.same_body(old, &e));
                    let usgs = s(&e, "source") == "usgsEqlist"
                        && s(old, "source") == s(&e, "source")
                        && s(old, "eventId") == s(&e, "eventId")
                        && !self.identity.same_body(old, &e)
                        && t == a;
                    let whews = (agency(s(&e, "source")).is_some()
                        || i(old, "origin") == 3
                        || i(&e, "origin") == 3)
                        && slot(old) == slot(&e)
                        && self.identity.canonical(old) == self.identity.canonical(&e)
                        && !self.identity.same_body(old, &e)
                        && t == a;
                    quiet = usgs || whews || observed_revision(old, &e);
                    if precision != Some(1)
                        && t <= a
                        && !numbered
                        && !lpgm
                        && !(t == a
                            && time(old, "originTime")
                                .zip(time(&e, "originTime"))
                                .is_some_and(|(a, b)| b > a))
                        && !corrected
                        && !usgs
                        && !whews
                    {
                        return;
                    }
                } else if !self.identity.same_info(old, &e) && !self.later(old, &e) {
                    return;
                }
                if precision == Some(1) {
                    quiet = true;
                }
                if old_key != key {
                    self.dismissed.values.remove(&old_key);
                    self.reviewed.values.remove(&old_key);
                    self.deadlines.remove(&old_key);
                }
            }
            self.dismissed.values.remove(&key);
            self.reviewed.values.remove(&key);
            new_info =
                !b(&e, "isEew") && self.identity.canonical(old) != self.identity.canonical(&e);
            if !b(&e, "isEew")
                && !new_info
                && (agency(s(&e, "source")).is_some()
                    || (i(&e, "origin") != 3 && no_update(s(&e, "source")).is_some()))
            {
                quiet = true;
            }
            if new_info {
                self.actions
                    .push(json!(["discard", i(old, "$token"), old_key]));
            }
        }
        let next = if b(&e, "isEew") {
            e.clone()
        } else if let Some(ref old) = old {
            self.identity.merge(old, &e)
        } else {
            e.clone()
        };
        let arrival = if old.is_none() || new_info || cancel {
            self.stamp(&e)
        } else {
            old.as_ref().unwrap()["arrivedAt"].clone()
        };
        let mut inherit = json!({});
        if let Some(ref old) = old {
            for k in [
                "eventId",
                "titleText",
                "reportNumText",
                "hypocenter",
                "lat",
                "lng",
                "depth",
                "depthText",
                "maxIntensity",
                "className",
                "warnArea",
                "apiTypeLabel",
                "centroidDepth",
                "momentTensor",
                "cmtMetadata",
                "volcanoEvent",
                "magnitude",
            ] {
                if next[k] != e[k] {
                    inherit[k] = json!(i(old, "$token"));
                }
            }
        }
        let next = self.view(next, i(&e, "$token"), inherit, Some(&arrival));
        if let Some(j) = index {
            self.active[j] = next.clone();
        } else {
            self.active.insert(0, next.clone());
        }
        if b(&e, "isEew") && index.is_none() {
            let count = self.ignored.get(&key).copied().unwrap_or(0).max(report(&e));
            self.remember_ignored(key.clone(), count);
        }
        self.remember(&next);
        self.sort();
        if b(&e, "isEew")
            || matches!(s(&e, "source"), "jmaEqlist" | "p2pJmaEqlist")
            || new_info
            || !self.deadlines.contains_key(&key)
        {
            self.schedule(if b(&e, "isEew") || index.is_none() {
                &next
            } else {
                &e
            });
        }
        self.list(&next);
        self.remember_no_update(&next);
        let immediate = old.is_none()
            || b(&next, "isFinal")
            || b(&next, "isCanceled")
            || old
                .as_ref()
                .is_some_and(|v| !effective_warn(v) && effective_warn(&next));
        #[cfg(any(target_arch = "wasm32", test))]
        if !suppress {
            let action = self.actions.len();
            self.obs_intents.extend(
                obs_acceptance_intents(&next, old.as_ref(), new_info)
                    .into_iter()
                    .map(|row| json!([action, row[0], row[1]])),
            );
        }
        self.actions.push(json!([
            "accepted",
            i(&next, "$token"),
            old.as_ref().map(|v| i(v, "$token")),
            new_info,
            suppress,
            quiet,
            immediate
        ]));
        if !accepted && s(&e, "$replaySessionId").is_empty() {
            if let Some(store) = self.accepted_event_store.as_mut() {
                // Persist the admitted source report, not actor-only view
                // metadata or an effect. This path performs no file I/O.
                if let Some(fields) = e.as_object_mut() {
                    fields.retain(|name, _| !name.starts_with('$'));
                }
                if let Err(error) =
                    store.record_at(&e, crate::accepted_event_store::wall_now_ms, self.clock)
                {
                    eprintln!("[AcceptedEvents] could not encode report: {error}");
                }
            }
        }
        if !suppress {
            if old.is_some() && b(&next, "isEew") && !immediate {
                self.effects.insert(key, (self.clock + 300_000, next));
            } else if !quiet || b(&next, "isEew") || old.is_none() {
                self.effects.remove(&key);
                self.publish_effects(next, old.is_some());
            }
        } else {
            self.effects.remove(&key);
        }
    }
    fn stored(&self, e: &Value, old: Option<&Value>) -> Option<i64> {
        if !b(e, "hasReportSequence") && old.is_none() {
            return None;
        }
        let mut stored = self.ignored.get(&self.key(e)).copied();
        if let Some(old) = old {
            stored = Some(
                stored
                    .unwrap_or(i64::MIN)
                    .max(
                        self.ignored
                            .get(&self.key(old))
                            .copied()
                            .unwrap_or(i64::MIN),
                    )
                    .max(report(old)),
            );
        }
        stored
    }
    fn later(&self, a: &Value, bv: &Value) -> bool {
        let value = |e: &Value| {
            if slot(bv) == "emsc" {
                instant(e, "originTime")
            } else {
                time(e, "originTime")
            }
        };
        if let (Some(a), Some(b)) = (value(a), value(bv)) {
            b > a
        } else {
            absolute(s(a, "arrivedAt"), self.offset)
                .zip(absolute(s(bv, "arrivedAt"), self.offset))
                .is_some_and(|(a, b)| b > a)
        }
    }
    pub fn remove(&mut self, key: &str) {
        // An identity change can leave a deadline without a matching active view.
        // Consume it even then so the worker can wait for the next deadline.
        self.deadlines.remove(key);
        let Some(index) = self.active.iter().position(|v| self.key(v) == key) else {
            return;
        };
        let e = self.active.remove(index);
        if !s(&e, "$replaySessionId").is_empty() {
            self.effects.remove(key);
            self.action("stopReplay", &e);
            return;
        }
        self.remember_no_update(&e);
        if s(&e, "source") != "cwaEqlist" {
            self.dismissed.put(key.into(), self.now);
            if !b(&e, "isEew") && review(&e) == "reviewed" {
                self.reviewed.put(key.into(), self.now);
            } else {
                self.reviewed.values.remove(key);
            }
        }
        self.effects.remove(key);
        if b(&e, "isEew") {
            let count = self.ignored.get(key).copied().unwrap_or(0).max(report(&e));
            self.remember_ignored(key.into(), count);
            if self.ignored.len() > 10 {
                let keep = self.active.iter().map(|v| self.key(v)).collect::<Vec<_>>();
                if let Some(remove) = self
                    .ignored_order
                    .iter()
                    .find(|v| !keep.contains(v) && *v != key)
                    .cloned()
                {
                    self.ignored.remove(&remove);
                    self.ignored_order.retain(|v| v != &remove);
                }
            }
        }
        self.dismissed.prune(self.now, i64::MAX, 200);
        let mut groups = vec![];
        if b(&e, "isEew") {
            for j in 0..self.history.len() {
                let latest = &self.history[j][0];
                if s(latest, "source") == s(&e, "source")
                    && (self.history_ids[j] == s(&e, "eventId")
                        || self.identity.same_eew(latest, &e))
                {
                    groups.push(j);
                }
            }
        }
        #[cfg(any(target_arch = "wasm32", test))]
        if !groups.is_empty() {
            self.persist_due.get_or_insert(self.clock + 250_000);
        }
        #[cfg(any(target_arch = "wasm32", test))]
        self.obs_intents.push(json!([self.actions.len(), i(&e, "$token"), "removed"]));
        self.actions
            .push(json!(["removed", i(&e, "$token"), key, groups]));
    }
    fn present_replay(&mut self, e: &Value) {
        let index = self.same_eew_index(e);
        let old = index.map(|j| self.active[j].clone());
        if !old.as_ref().is_some_and(|v| {
            b(v, "isCanceled")
                || ((b(v, "hasReportSequence") || b(e, "hasReportSequence"))
                    && report(e) <= report(v)
                    && !self.identity.same_revision(v, e))
        }) {
            if let Some(j) = index {
                self.active.remove(j);
            }
            let next = self.view(e.clone(), i(e, "$token"), json!({}), None);
            self.active.insert(0, next.clone());
            self.sort();
            self.actions.push(json!([
                "replay",
                i(&next, "$token"),
                old.is_some(),
                old.as_ref().map(|previous| i(previous, "$token"))
            ]));
        }
    }
    fn clear_replay(&mut self, session: &str) {
        let tokens = self
            .active
            .iter()
            .filter(|v| s(v, "$replaySessionId") == session)
            .map(|v| i(v, "$token"))
            .collect::<Vec<_>>();
        self.active.retain(|v| s(v, "$replaySessionId") != session);
        self.identity
            .aliases
            .retain(|k, _| !k.starts_with(&format!("{session}|")));
        self.actions.push(json!(["replayCleared", tokens]));
    }
    fn expire_replay(&mut self, e: &Value) {
        let mut tokens = vec![];
        for j in (0..self.active.len()).rev() {
            let old = &self.active[j];
            // The timer belongs to a saved group, even when the live
            // identity joins it with another CEA transport in replay.
            let different_cea_transport = s(old, "source") == "ceaEew"
                && i(old, "origin") != i(e, "origin")
                && (jian_cea_wire_event_id(old).is_some()
                    || jian_cea_wire_event_id(e).is_some())
                && eew_id(old) == eew_id(e);
            if s(old, "$replaySessionId") == s(e, "$replaySessionId")
                && s(old, "source") == s(e, "source")
                && (old["eventId"] == e["eventId"]
                    || (!different_cea_transport && self.identity.same_eew(old, e)))
            {
                tokens.push(i(old, "$token"));
                self.active.remove(j);
            }
        }
        self.actions.push(json!(["replayCleared", tokens]));
    }
    pub fn advance(&mut self, clock: i64) {
        self.saved_wire.expire(clock);
        let delta = (clock - self.clock).max(0);
        self.now += delta;
        self.source_now += delta;
        self.eew_now += delta;
        self.clock = clock;
        if self.persist_due.is_some_and(|v| v <= clock) {
            self.persist_due = None;
            self.actions.push(json!(["persist"]));
        }
        let due = self
            .deadlines
            .iter()
            .filter(|(_, t)| **t <= clock)
            .map(|(k, _)| k.clone())
            .collect::<Vec<_>>();
        for key in due {
            self.remove(&key);
        }
        let due = self
            .effects
            .iter()
            .filter(|(_, v)| v.0 <= clock)
            .map(|(k, _)| k.clone())
            .collect::<Vec<_>>();
        for key in due {
            if let Some((_, e)) = self.effects.remove(&key) {
                if self.active.iter().any(|v| self.key(v) == key) {
                    self.publish_effects(e, true);
                }
            }
        }
        self.tick_saved();
        self.advance_hosted_notices(clock);
    }
    /// A display-only deadline carries no history, effects, or retention
    /// metadata. If anything else is due, publish one normal, ordered batch.
    pub fn pulse(&mut self, clock: i64) -> Value {
        let wave_only = self.wave_display.as_ref().and_then(|w| w.next_deadline())
            .is_some_and(|due| due <= clock)
            && !self.business_deadline().is_some_and(|due| due <= clock);
        self.advance(clock);
        if wave_only {
            if let Some(display) = &mut self.wave_display {
                let frame = display.project_with_source_clock(&self.active, self.clock, self.eew_now, self.source_now);
                return json!({"eewWaves":frame, "nextDeadline":self.next_deadline()});
            }
        }
        self.finish()
    }
    fn clear_jma_lpgm(&mut self, id: &str) {
        for index in (0..self.active.len()).rev() {
            let event = &self.active[index];
            if b(event, "isJmaLpgm") && (id.is_empty() || s(event, "eventId") == id) {
                let key = self.key(event);
                self.remove(&key);
            }
        }
    }

    pub fn execute(&mut self, c: &Value, clock: i64) -> Value {
        self.saved_wire.expire(clock);
        // A complete staged replay becomes the ordinary command before
        // binding its context, handling its intent, or retaining view tokens.
        let staged = if s(c, "op") == "savedReplay" && s(c, "intent") == "stageCommit" {
            c["request"].as_i64().filter(|id| *id > 0)
                .map(|id| self.saved_wire.commit(id)
                    .unwrap_or(Err("saved replay staging is no longer active")))
                .map(|result| result.map(|mut command| {
                    if !c["context"].is_null() {
                        command["context"] = c["context"].clone();
                    }
                    command
                }))
        } else {
            None
        };
        let c = staged.as_ref().and_then(|value| value.as_ref().ok()).unwrap_or(c);
        if s(c, "op") == "tick" {
            return self.pulse(clock);
        }
        let elapsed = (clock - self.clock).max(0);
        self.clock = clock;
        if !c["context"].is_null() {
            self.config = c["context"].clone();
            self.now = i(&self.config, "nowUs");
            self.source_now = i(&self.config, "sourceNowUs");
            self.eew_now = i(&self.config, "eewNowUs");
            self.offset = i(&self.config, "localOffsetMinutes");
            self.lpgm_display.speech_busy = b(&self.config, "speechBusy");
        } else {
            self.now += elapsed;
            self.source_now += elapsed;
            self.eew_now += elapsed;
        }
        // Hosted timers win ties with subsequent arrivals, as when the
        // service's old timer is already due before the next input callback.
        self.advance_hosted_notices(clock);
        let mut product_ack = None;
        #[cfg(any(target_arch = "wasm32", test))]
        let mut station_ack = None;
        match s(c, "op") {
            "replaceProductSlot" => {
                let revision = self.replace_product_slot(c);
                product_ack = Some(json!({
                    "requestId": c["requestId"],
                    "source": c["source"],
                    "revision": revision,
                }));
            }
            #[cfg(any(target_arch = "wasm32", test))]
            "stationArchiveSeed" => self.web_station_seed(c),
            #[cfg(any(target_arch = "wasm32", test))]
            "stationFrame" => station_ack = Some(self.web_station_frame(c)),
            "watchHostedNotificationSession" => self.open_raw_hosted_notification_session(c),
            op @ ("watchHostedNotices" | "hostedNoticeVisibility" | "hostedNoticeAccepted" | "hostedNoticeReady") =>
                self.hosted_notice_command(op, c),
            op @ ("watchNotificationSettings" | "notificationSettingsRestore" | "notificationSettingsSet" |
                "notificationSettingsWriteAck" | "notificationSettingsRead") => self.notification_settings_command(op, c),
            "watchWaves" => {
                self.wave_generation = self.wave_generation.wrapping_add(1);
                self.wave_display = crate::eew_wave_runtime::WaveDisplay::subscribe_at(
                    c, self.wave_generation, self.wave_display.take(), clock,
                );
            }
            "refreshWaveClock" => {
                if let Some(display) = self.wave_display.as_mut() {
                    display.refresh_ordinary_clock(c, clock);
                }
            }
            "jmaLpgmSpeech" => {
                self.lpgm_display.speech_busy = b(c, "busy");
            }
            "clearJmaLpgm" => self.clear_jma_lpgm(s(c, "eventId")),
            "bucketUpsertAsync" => {
                let result = self.bucket_policy.upsert(c);
                self.actions
                    .push(json!(["bucketUpsert", i(c, "request"), result]));
            }
            "startupHistory" => self.startup_history(c),
            "catalog" => {
                if let Some(tokens) = self.catalog.snapshot(c) {
                    self.actions.push(json!(["flat", tokens]));
                }
            }
            "importRows" => {
                if let Some(caches) = c["rows"].as_object() {
                    for (name, rows) in caches {
                        if name == "background_accepted_eew_report_nums" {
                            if let Some(rows) = rows.as_array() {
                                for row in rows {
                                    if let Some((body, stamp)) =
                                        row.as_str().and_then(|v| v.rsplit_once('|'))
                                    {
                                        if let (Some((key, report)), Ok(stamp)) =
                                            (body.rsplit_once('|'), stamp.parse::<i64>())
                                        {
                                            if let Ok(report) = report.parse::<i64>() {
                                                self.accepted_eew.insert(
                                                    key.into(),
                                                    self.accepted_eew
                                                        .get(key)
                                                        .copied()
                                                        .unwrap_or(report)
                                                        .max(report),
                                                );
                                                self.accepted_eew_seen.put(
                                                    key.into(),
                                                    self.accepted_eew_seen
                                                        .values
                                                        .get(key)
                                                        .copied()
                                                        .unwrap_or(i64::MIN)
                                                        .max(stamp * 1000),
                                                );
                                            }
                                        }
                                    }
                                }
                            }
                            continue;
                        }
                        let cache = match name.as_str() {
                            "seen_no_update_info_events" => Some(&mut self.no_update_seen),
                            "seen_usgs_info_body_keys" => {
                                Some(self.bodies.entry("usgsEqlist".into()).or_default())
                            }
                            "seen_emsc_info_body_keys" => {
                                Some(self.bodies.entry("emsc".into()).or_default())
                            }
                            "seen_cwa_info_body_keys" => {
                                Some(self.bodies.entry("cwaEqlist".into()).or_default())
                            }
                            "background_seen_unified_info_events" => Some(&mut self.identity.seen),
                            "canceled_eew_events" => Some(&mut self.canceled),
                            _ => None,
                        };
                        if let Some(cache) = cache {
                            if let Some(rows) = rows.as_array() {
                                for row in rows {
                                    if let Some((key, stamp)) =
                                        row.as_str().and_then(|v| v.rsplit_once('|'))
                                    {
                                        if let Ok(stamp) = stamp.parse::<i64>() {
                                            cache.put(
                                                key.into(),
                                                cache
                                                    .values
                                                    .get(key)
                                                    .copied()
                                                    .unwrap_or(i64::MIN)
                                                    .max(stamp * 1000),
                                            );
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                self.identity.seen.prune(self.now, 48 * 3600 * SECOND, 1000);
                self.no_update_seen.prune(self.now, 48 * 3600 * SECOND, 500);
                self.canceled.prune(self.now, 24 * 3600 * SECOND, 200);
                self.accepted_eew_seen
                    .prune(self.now, 24 * 3600 * SECOND, 100);
                self.accepted_eew
                    .retain(|k, _| self.accepted_eew_seen.values.contains_key(k));
                for cache in self.bodies.values_mut() {
                    cache.prune(self.now, 24 * 3600 * SECOND, 1000);
                }
            }
            #[cfg(any(target_arch = "wasm32", test))]
            "webLpgmInput" => {
                use crate::jma_lpgm_display::WebLpgmRoute::*;
                let event = &c["event"];
                match self.web_lpgm.route(event, b(c, "direct"), self.now) {
                    Admit => self.admit(event.clone(), b(c, "alreadyAccepted"), b(c, "suppressEffects")),
                    Clear(id) => self.clear_jma_lpgm(&id),
                    Ignore => {}
                }
            }
            "admit" => self.admit(
                c["event"].clone(),
                b(c, "alreadyAccepted"),
                b(c, "suppressEffects"),
            ),
            "dismiss" => self.remove(s(c, "key")),
            "tick" => self.advance(clock),
            "seed" => {
                self.identity.seen.import(&c["seen"]);
                self.no_update_seen.import(&c["noUpdate"]);
                self.canceled.import(&c["canceled"]);
                for source in ["usgsEqlist", "emsc", "cwaEqlist"] {
                    self.bodies
                        .entry(source.into())
                        .or_default()
                        .import(&c["bodies"][source]);
                }
            }
            "seedHistory" => {
                if let Some(groups) = c["groups"].as_array() {
                    self.history = groups
                        .iter()
                        .filter_map(|v| v.as_array().cloned())
                        .collect();
                    self.history_first = self
                        .history
                        .iter()
                        .enumerate()
                        .map(|(j, group)| {
                            c["firstArrivedUs"][j]
                                .as_i64()
                                .or_else(|| {
                                    group
                                        .last()
                                        .and_then(|e| absolute(s(e, "arrivedAt"), self.offset))
                                })
                                .unwrap_or(self.now)
                        })
                        .collect();
                    self.history_ids = self
                        .history
                        .iter()
                        .enumerate()
                        .map(|(j, group)| {
                            c["eventIds"][j]
                                .as_str()
                                .unwrap_or(s(&group[0], "eventId"))
                                .to_owned()
                        })
                        .collect();
                    for group in &self.history {
                        if let Some(first) = group.first() {
                            for report in group {
                                self.identity.remember_alias(first, report, true);
                            }
                            if b(first, "isCanceled") {
                                self.canceled.put(
                                    self.key(first),
                                    absolute(s(first, "arrivedAt"), self.offset)
                                        .unwrap_or(self.now),
                                );
                            }
                        }
                    }
                }
            }
            "retainHistory" => self.retain_history(),
            "rebindHistory" => {
                if let Some(rows) = c["mappings"].as_array() {
                    for row in rows {
                        let from = row[0].as_i64().unwrap_or(0);
                        let to = row[1].as_i64().unwrap_or(0);
                        for report in self.history.iter_mut().flatten() {
                            if i(report, "$token") == from {
                                report["$token"] = json!(to);
                            }
                        }
                    }
                }
            }
            "watchForegroundNotices" => {
                self.front_notice = foreground_notices::ForegroundMirror::configure(c);
            }
            "savedReplay" if s(c, "intent") == "selectLegacyImportLocal" => {}
            "savedReplay" => {
                if let Some(Err(message)) = staged.as_ref() {
                    self.saved_update = Some(json!({"request":c["request"],"stageError":message}));
                } else {
                    self.saved_intent(c);
                }
            }
            "replay" => self.present_replay(&c["event"]),
            "clearReplay" => {
                let session = s(c, "session");
                if self.saved_replay.as_ref().is_some_and(|p| p.session == session) {
                    self.stop_saved();
                } else {
                    self.clear_replay(session);
                }
            }
            "expireReplay" => self.expire_replay(&c["event"]),
            _ => {}
        }
        let mut result = self.finish();
        if staged.as_ref().is_some_and(Result::is_ok) {
            result["savedReplayStageCommit"] = c["request"].clone();
        }
        #[cfg(any(target_arch = "wasm32", test))]
        if let Some(ack) = station_ack {
            result["stationFrameAck"] = ack;
        }
        if let Some(ack) = product_ack {
            result["productSlotAck"] = ack;
        }
        if s(c, "op") == "savedReplay" && s(c, "intent") == "selectLegacyImportLocal" {
            result["savedReplayLegacyImportLocal"] = json!({
                "id": c["indexId"],
                "index": saved_replay::SavedReplay::select_legacy_import_local(self, c),
            });
        }
        if s(c, "op") == "savedReplayZipIndex" {
            result["savedReplayZipIndex"] = json!({
                "id": c["indexId"],
                "index": saved_replay_zip::index(c),
            });
        }
        if s(c, "op") == "savedReplayLegacyIndex" {
            result["savedReplayLegacyIndex"] = json!({
                "id": c["indexId"],
                "index": saved_replay_legacy::index(c),
            });
        }
        result["consumed"] = json!(c
            .get("event")
            .filter(|v| !v.is_null())
            .map(|e| vec![i(e, "$token")])
            .unwrap_or_default());
        if s(c, "op") == "rebindHistory" {
            result["consumed"] = json!(c["mappings"]
                .as_array()
                .map(|v| v.iter().filter_map(|r| r[1].as_i64()).collect::<Vec<_>>())
                .unwrap_or_default());
        }
        if s(c, "op") == "savedReplay" {
            if let Some(reports) = c["loadedReports"].as_array() {
                let linked = c["linkedGroups"].as_array().into_iter().flatten()
                    .filter_map(|group| group["reports"].as_array()).flatten();
                result["consumed"] = json!(reports.iter().chain(linked)
                    .map(|e|i(e,"$token")).collect::<Vec<_>>());
            }
        }
        if matches!(s(c, "op"), "seedHistory" | "startupHistory") {
            result["consumed"] = json!(c["groups"]
                .as_array()
                .map(|v| v
                    .iter()
                    .filter_map(Value::as_array)
                    .flatten()
                    .map(|e| i(e, "$token"))
                    .collect::<Vec<_>>())
                .unwrap_or_default());
        }
        result
    }
    #[cfg(any(target_arch = "wasm32", test))]
    fn web_station_seed(&mut self, c: &Value) {
        // The storage prefix is a host namespace, not an admission rule.
        let prefix = s(c, "storagePrefix");
        if !matches!(prefix, "unified_eew_history" | "unified_eew_history_public") {
            return;
        }
        self.web_station_prefix = Some(prefix.into());
        for row in c["groups"].as_array().into_iter().flatten() {
            let id = (s(row, "source").to_owned(), s(row, "eventId").to_owned());
            let keys = self.web_station_keys.entry(id).or_default();
            keys.extend(row["storedKeys"].as_array().into_iter().flatten()
                .filter_map(Value::as_str).map(str::to_owned));
            keys.extend(row["frames"].as_array().into_iter().flatten().filter_map(|frame| {
                frame[1].as_i64().map(|at| format!("{prefix}_station_{}_{at}", frame[0].as_str().unwrap_or("")))
            }));
        }
    }

    #[cfg(any(target_arch = "wasm32", test))]
    fn web_station_frame(&mut self, c: &Value) -> Value {
        let mut ack = json!({"requestId":c["requestId"],"targets":[],"status":"rejected"});
        let Some(prefix) = self.web_station_prefix.as_deref() else { return ack };
        let kind = s(c, "stationKind");
        let Some(at) = c["receivedAtUs"].as_i64() else { return ack };
        if i(c, "requestId") <= 0 || !b(c, "enabled")
            || !matches!(kind, "nied" | "snet" | "kma" | "cwa" | "seisjs" | "palert" | "lpgm") {
            return ack;
        }
        let frame = format!("{prefix}_station_{kind}_{at}");
        let current_groups: std::collections::HashSet<_> = self.history.iter().enumerate()
            .filter_map(|(j, rows)| rows.first().map(|e|
                (s(e, "source").to_owned(), self.history_ids[j].clone())))
            .collect();
        self.web_station_keys.retain(|key, _| current_groups.contains(key));
        let mut targets = Vec::new();
        for (j, group) in self.history.iter().enumerate() {
            let Some(latest) = group.first() else { continue };
            let source = s(latest, "source");
            let id = &self.history_ids[j];
            if at < self.history_first[j].saturating_sub(180 * SECOND) ||
                !self.active.iter().any(|e| b(e, "isEew") && s(e, "$replaySessionId").is_empty()
                    && s(e, "source") == source &&
                    (s(e, "eventId") == id || self.identity.same_eew(e, latest))) {
                continue;
            }
            if self.web_station_keys.entry((source.into(), id.clone())).or_default().insert(frame.clone()) {
                targets.push(json!([source, id]));
            }
        }
        if !targets.is_empty() {
            self.persist_due.get_or_insert(self.clock + 2 * SECOND);
        }
        ack["status"] = json!("ok");
        ack["targets"] = json!(targets);
        ack
    }

    #[cfg(any(target_arch = "wasm32", test))]
    fn web_recorder_projection(&mut self) -> Option<Value> {
        // The old Provider calls the recorder on accepted/removal, not on
        // arbitrary rendering pulses, saved replay, or history restore alone.
        if !self.actions.iter().any(|act| matches!(act[0].as_str(), Some("accepted" | "removed"))) {
            return None;
        }
        let live = self.active.iter().filter(|e| {
            b(e, "isEew") && s(e, "$replaySessionId").is_empty()
        }).collect::<Vec<_>>();
        if live.is_empty() {
            return self.stop_web_recorder();
        }
        let mut keys = std::collections::HashSet::new();
        let mut seeds = Vec::new();
        for (index, group) in self.history.iter().enumerate() {
            let Some(latest) = group.first() else { continue };
            let source = s(latest, "source");
            let id = &self.history_ids[index];
            if live.iter().any(|e| s(e, "source") == source
                && (s(e, "eventId") == id || self.identity.same_eew(e, latest))) {
                keys.insert((source.to_owned(), id.clone()));
                seeds.push(json!([source, id, self.history_first[index], i(latest, "$token")]));
            }
        }
        let phase = if !self.web_recording { "start" } else if keys != self.web_recording_keys {
            "update"
        } else {
            return None;
        };
        self.web_recording = true;
        self.web_recording_keys = keys;
        Some(json!({"phase":phase, "seeds":seeds}))
    }

    #[cfg(any(target_arch = "wasm32", test))]
    pub(crate) fn stop_web_recorder(&mut self) -> Option<Value> {
        if !std::mem::take(&mut self.web_recording) { return None; }
        self.web_recording_keys.clear();
        Some(json!({"phase":"stop", "seeds":[]}))
    }

    pub fn finish(&mut self) -> Value {
        let lpgm_display = self.lpgm_display.project(&self.active, self.clock);
        // Opt-in projection only. Legacy owners neither allocate curves nor
        // schedule wave ticks. The worker advances its own monotonic clock.
        let waves = self.wave_display.as_mut().and_then(|display| {
            display.on_batch_with_source_clock(&self.active, self.clock, self.eew_now, self.source_now)
        });
        let keys = self
            .active
            .iter()
            .map(|v| json!([i(v, "$token"), self.key(v)]))
            .collect::<Vec<_>>();
        let retained = self
            .active
            .iter()
            .chain(self.history.iter().flatten())
            .chain(self.effects.values().map(|v| &v.1))
            .map(|v| i(v, "$token"))
            .chain(self.saved_replay.iter().flat_map(|p| p.bases()))
            .chain(self.hosted_notices.iter().flat_map(|state| state.tokens()))
            .collect::<std::collections::HashSet<_>>();
        #[cfg(any(target_arch = "wasm32", test))]
        let retained = {
            let mut retained = retained;
            retained.extend(self.web_lpgm.rows().map(|(_, token)| token));
            retained
        };
        #[cfg(any(target_arch = "wasm32", test))]
        let recorder = self.web_recorder_projection();
        let mut batch = json!({"views":std::mem::take(&mut self.views),"actions":std::mem::take(&mut self.actions),"active":self.active.iter().map(|v|i(v,"$token")).collect::<Vec<_>>(),"jmaLpgmDisplay":lpgm_display,"keys":keys,"retained":retained,"nextDeadline":self.next_deadline(),"nowUs":self.now,"catalogRevision":self.catalog.revision(),"catalogRetained":self.catalog.retained()});
        #[cfg(any(target_arch = "wasm32", test))]
        {
            batch["webLpgmCompanions"] = json!(self.web_lpgm.rows().collect::<Vec<_>>());
            if let Some(intent) = recorder {
                batch["recorderIntent"] = intent;
            }
        }
        batch["presentationRows"] = Value::Array(
            self.active
                .iter()
                .map(|v| {
                    json!([
                        i(v, "$token"),
                        message_fields(v),
                        duration(v),
                        slot(v),
                        self.identity.canonical(v)
                    ])
                })
                .collect(),
        );
        #[cfg(any(target_arch = "wasm32", test))]
        if !self.obs_intents.is_empty() {
            batch["obsIntents"] = Value::Array(std::mem::take(&mut self.obs_intents));
        }
        if !self.notice_intents.is_empty() {
            batch["foregroundNotices"] = Value::Array(std::mem::take(&mut self.notice_intents));
        }
        if !self.hosted_notice_rows.is_empty() {
            batch["hostedNotices"] = Value::Array(std::mem::take(&mut self.hosted_notice_rows));
        }
        if let Some(result) = self.notification_settings_result.take() {
            batch["notificationSettings"] = result;
        }
        if let Some(update) = self.saved_update.take() {
            batch["savedReplay"] = update;
        }
        if let Some(update) = self.saved_replay.as_mut().and_then(saved_replay::SavedReplay::station_update) {
            batch["savedReplayStations"] = update;
        }
        if let Some(waves) = waves {
            batch["eewWaves"] = waves;
        }
        if self.product_revision != 0 {
            batch["productRevision"] = json!(self.product_revision);
            batch["productTokens"] = json!(self
                .active
                .iter()
                .filter(|e| b(e, "$productSlot"))
                .map(|e| i(e, "$token"))
                .collect::<Vec<_>>());
        }
        batch
    }

    /// Automatic USGS products already passed their service's publication
    /// rules. Replace their slot without queueing a general event command.
    fn replace_product_slot(&mut self, c: &Value) -> Value {
        let source = s(c, "source");
        let event = &c["event"];
        if !matches!(source, "usgsDyfi" | "usgsShakeMap")
            || (!event.is_null()
                && (s(event, "source") != source || i(event, "$token") <= 0))
        {
            return Value::Null;
        }
        self.active
            .retain(|view| !b(view, "$productSlot") || s(view, "source") != source);
        if !event.is_null() {
            let mut view = event.clone();
            view["$productSlot"] = json!(true);
            self.active.push(view);
        }
        self.sort();
        self.product_revision += 1;
        json!(self.product_revision)
    }
    pub fn query(&mut self, c: &Value) -> Value {
        let e = &c["event"];
        let a = &c["previous"];
        match s(c, "op") {
            "ordinaryWaveClockCapability" => json!(true),
            "replaceProductSlot" => self.replace_product_slot(c),
            "replaceProductSlotV2" => {
                let result=self.replace_product_slot(c);
                match result.as_u64() {
                    Some(revision)=>self.sync_product_overlay.replace(s(c,"source"),e,revision),
                    None=>Value::Null
                }
            }
            "reconcileProductSnapshotV2" => self.sync_product_overlay.project(c,self.offset,self.now).unwrap_or(Value::Null),
            "bucketUpsert" => self.bucket_policy.upsert(c),
            "jmaObservedMapBindings" => crate::unified_catalog_bucket::jma_observed_map_bindings(c),
            "effectiveWarn" => json!(effective_warn(e)),
            "messageFields" => message_fields(e),
            "renderCencIrIndex" => render_cenc_ir_index(c),
            "formatNumbers" => json!([
                dart_double(n(c, "value")),
                fixed(n(c, "value"), i(c, "places") as u32)
            ]),
            "key" => json!(self.key(e)),
            "canonical" => json!(self.identity.canonical(e)),
            "slot" => json!(slot(e)),
            "sameEew" => json!(self.identity.same_eew(a, e)),
            "sameRevision" => json!(self.identity.same_revision(a, e)),
            "sameInfo" => json!(self.identity.same_info(a, e)),
            "jmaLpgmSameEvent" => json!(
                jma_lpgm_same_event(e, &c["bulletin"])
            ),
            "sameBody" => json!(self.identity.same_body(a, e)),
            "merge" => self.identity.merge(a, e),
            "duration" => json!(duration(e)),
            "remaining" => json!(self.remaining(e)),
            "mergeFields" => {
                let merged = self.identity.merge(a, e);
                json!([
                    "eventId",
                    "titleText",
                    "reportNumText",
                    "hypocenter",
                    "lat",
                    "lng",
                    "depth",
                    "depthText",
                    "maxIntensity",
                    "className",
                    "warnArea",
                    "apiTypeLabel",
                    "centroidDepth",
                    "momentTensor",
                    "cmtMetadata",
                    "volcanoEvent",
                    "magnitude"
                ]
                .into_iter()
                .filter(|k| merged[*k] != e[*k])
                .collect::<Vec<_>>())
            }
            "sort" => {
                let Some(events) = c["events"].as_array() else {
                    return json!([]);
                };
                let mut indices = (0..events.len()).collect::<Vec<_>>();
                let offset = self.offset;
                let now = self.now;
                indices.sort_by(|&a,&b| product_overlay::display_order(&events[a],&events[b],offset,now));
                json!(indices)
            }
            "export" => {
                let rows = |cache: &Times| {
                    cache
                        .order
                        .iter()
                        .filter_map(|k| cache.values.get(k).map(|v| format!("{k}|{}", v / 1000)))
                        .collect::<Vec<_>>()
                };
                json!({"preferenceRows":{
                    "background_seen_unified_info_events":rows(&self.identity.seen),
                    "seen_no_update_info_events":rows(&self.no_update_seen),
                    "canceled_eew_events":rows(&self.canceled),
                    "background_accepted_eew_report_nums":self.accepted_eew_seen.order.iter().filter_map(|key|self.accepted_eew_seen.values.get(key).map(|stamp|format!("{key}|{}|{}",self.accepted_eew.get(key).copied().unwrap_or(1),stamp/1000))).collect::<Vec<_>>(),
                    "seen_usgs_info_body_keys":self.bodies.get("usgsEqlist").map(&rows).unwrap_or_default(),
                    "seen_emsc_info_body_keys":self.bodies.get("emsc").map(&rows).unwrap_or_default(),
                    "seen_cwa_info_body_keys":self.bodies.get("cwaEqlist").map(&rows).unwrap_or_default(),
                }})
            }
            _ => Value::Null,
        }
    }
}
/// OBS input policy only: the host must not reinterpret source or user rules here.
#[cfg(any(target_arch = "wasm32", test))]
fn obs_acceptance_intents(next: &Value, previous: Option<&Value>, new_info: bool) -> Vec<Value> {
    let token = i(next, "$token");
    if let Some(previous) = previous.filter(|_| new_info) {
        return vec![json!([i(previous, "$token"), "removed"]), json!([token, "added"])];
    }
    let phase = if b(next, "isCanceled") && !previous.is_some_and(|v| b(v, "isCanceled")) {
        "canceled"
    } else if previous.is_none() {
        "added"
    } else {
        "updated"
    };
    vec![json!([token, phase])]
}

fn report_sort(e: &Value) -> i64 {
    s(e, "reportNumText")
        .find('第')
        .and_then(|j| {
            let rest = &s(e, "reportNumText")[j + '第'.len_utf8()..];
            let text = rest.split(|c: char| !c.is_ascii_digit()).next()?;
            text.parse().ok()
        })
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn web_station_archive_applies_group_window_saved_keys_and_live_dedup() {
        let mut core = Engine::default();
        let jma = json!({"source":"jmaEew","eventId":"j","isEew":true});
        let cwa = json!({"source":"cwaEew","eventId":"c","isEew":true});
        let replay = json!({"source":"cwaEew","eventId":"r","isEew":true,"$replaySessionId":"fake"});
        core.active = vec![jma.clone(), cwa.clone(), replay.clone()];
        core.history = vec![vec![jma], vec![cwa], vec![replay]];
        core.history_first = vec![300 * SECOND, 310 * SECOND, 300 * SECOND];
        core.history_ids = vec!["j".into(), "c".into(), "r".into()];
        core.web_station_seed(&json!({"storagePrefix":"unified_eew_history","groups":[
            {"source":"cwaEew","eventId":"c",
             "storedKeys":["unified_eew_history_station_palert_131000000"]},
        ]}));
        let frame = |at, enabled| json!({
            "requestId":1,"stationKind":"palert","receivedAtUs":at,"enabled":enabled,
        });
        assert_eq!(core.web_station_frame(&frame(120 * SECOND - 1, true))["targets"], json!([]));
        assert_eq!(core.web_station_frame(&frame(120 * SECOND, false))["targets"], json!([]));
        assert_eq!(core.web_station_frame(&frame(120 * SECOND, true))["targets"], json!([["jmaEew","j"]]));
        assert_eq!(core.web_station_frame(&frame(120 * SECOND, true))["targets"], json!([]));
        assert_eq!(core.web_station_frame(&frame(131 * SECOND, true))["targets"], json!([["jmaEew","j"]]));
        assert_eq!(core.web_station_frame(&frame(132 * SECOND, true))["targets"],
            json!([["jmaEew","j"],["cwaEew","c"]]));
        assert_eq!(core.persist_due, Some(2 * SECOND));
    }

    #[test]
    fn web_recorder_publishes_seed_changes_and_releases_once() {
        let mut engine = Engine::default();
        let first = json!({"source":"jmaEew","eventId":"a","isEew":true,"$token":1});
        let second = json!({"source":"cwaEew","eventId":"b","isEew":true,"$token":2});
        let replay = json!({"source":"globalQuakeEew","eventId":"replay","isEew":true,
            "$token":3,"$replaySessionId":"offline"});
        engine.active = vec![first.clone(), replay];
        engine.history = vec![vec![first], vec![second.clone()]];
        engine.history_first = vec![10, 20];
        engine.history_ids = vec!["a".into(), "b".into()];
        engine.actions = vec![json!(["accepted"])];
        assert_eq!(engine.web_recorder_projection(), Some(json!({
            "phase":"start","seeds":[["jmaEew","a",10,1]]
        })));
        assert!(engine.web_recorder_projection().is_none());
        engine.active.push(second);
        assert_eq!(engine.web_recorder_projection().unwrap()["phase"], "update");
        engine.active.remove(0);
        assert_eq!(engine.web_recorder_projection(), Some(json!({
            "phase":"update","seeds":[["cwaEew","b",20,2]]
        })));
        engine.active.pop();
        assert_eq!(engine.web_recorder_projection(), Some(json!({"phase":"stop","seeds":[]})));
        assert!(engine.stop_web_recorder().is_none());
    }

    #[test]
    fn obs_input_uses_admitted_phase_and_old_new_order() {
        let first = json!({"$token": 1, "isCanceled": false});
        let update = json!({"$token": 2, "isCanceled": false});
        let cancel = json!({"$token": 3, "isCanceled": true});
        assert_eq!(obs_acceptance_intents(&first, None, false), vec![json!([1, "added"])]);
        assert_eq!(obs_acceptance_intents(&update, Some(&first), false), vec![json!([2, "updated"])]);
        assert_eq!(obs_acceptance_intents(&cancel, Some(&update), false), vec![json!([3, "canceled"])]);
        assert_eq!(obs_acceptance_intents(&cancel, Some(&cancel), false), vec![json!([3, "updated"])]);
        assert_eq!(
            obs_acceptance_intents(&update, Some(&first), true),
            vec![json!([1, "removed"]), json!([2, "added"])]
        );
    }

    #[test]
    fn expired_deadline_without_active_event_is_consumed_once() {
        let mut engine = Engine::default();
        let active = json!({"source": "ceaEew", "eventId": "active", "isEew": true, "$token": 1});
        let active_key = engine.key(&active);
        engine.active.push(active);
        engine.deadlines.insert(active_key.clone(), 20);
        engine.deadlines.insert("ceaEew|stale".into(), 10);

        assert_eq!(engine.next_deadline(), Some(10));
        engine.advance(10);
        assert_eq!(engine.next_deadline(), Some(20));
        assert_eq!(engine.active.len(), 1);
        assert!(engine.actions.is_empty());

        engine.advance(20);
        assert_eq!(engine.next_deadline(), None);
        assert!(engine.active.is_empty());
        assert_eq!(engine.actions, vec![json!(["removed", 1, active_key, []])]);
        let batch = engine.finish();
        assert_eq!(batch["obsIntents"], json!([[0, 1, "removed"]]));
        assert!(engine.finish().get("obsIntents").is_none());
    }
}
