//! Isolated EEW speech decisions. No audio or notification backend.
//! The JMA and official SASMEX contracts take raw speech fields and resolves its own copy.
//! Other sources still supply their legacy wording and class as inputs.

use crate::{
    eew_local_shindo::rq_jma_predict_shindo,
    travel_times::{Phase, Tables, SWITCH_KM},
    unified_event_policy::{b, i, instant, n, s, SECOND},
};
use serde_json::Value;
use std::{
    collections::HashMap,
    f64::consts::{LN_10, PI},
};

#[path = "eew_voice_policy/host.rs"]
mod host;
#[path = "eew_voice_policy/queue.rs"]
mod queue;
#[path = "eew_voice_policy/source_text.rs"]
mod source_text;
pub(crate) use queue::{PlaybackIntent, SpeechClock, SpeechQueue, SpeechSettings};

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum SpeechKind {
    First,
    Update,
    Caution,
    Warn,
    Final,
    Cancel,
}

impl SpeechKind {
    fn label(self) -> &'static str {
        match self {
            Self::First => "first",
            Self::Update => "update",
            Self::Caution => "caution",
            Self::Warn => "warn",
            Self::Final => "final",
            Self::Cancel => "cancel",
        }
    }
    fn priority(self) -> u8 {
        match self {
            Self::Cancel => 0,
            Self::Warn => 1,
            Self::First | Self::Caution | Self::Final => 2,
            Self::Update => 3,
        }
    }
}

pub(crate) struct Report<'a> {
    pub(crate) event: &'a Value,
    pub(crate) key: &'a str,
    // Exact presentation values consumed by the old provider.
    pub(crate) intensity: &'a str,
    pub(crate) class: &'a str,
    pub(crate) warning: bool,
    pub(crate) body: &'a str,
    pub(crate) is_first: bool,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub(crate) struct SpeechRequest {
    pub(crate) key: String,
    pub(crate) dedupe_key: String,
    pub(crate) kind: SpeechKind,
    pub(crate) body: String,
}

#[derive(Clone, Debug, Eq, PartialEq)]
struct ReportSnapshot {
    intensity: String,
    areas: String,
    report: String,
    body: String,
}

#[derive(Default)]
struct PhaseState {
    warning: bool,
    caution: bool,
    previous: Option<ReportSnapshot>,
}

#[derive(Clone, Copy)]
pub(crate) struct Location {
    pub(crate) lat: f64,
    pub(crate) lng: f64,
}

impl Location {
    fn finite(self) -> bool {
        self.lat.is_finite() && self.lng.is_finite()
    }
}

#[derive(Clone, Copy)]
pub(crate) struct ActiveEvent<'a> {
    pub(crate) key: &'a str,
    pub(crate) event: &'a Value,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub(crate) enum Countdown {
    Seconds(String, i64),
    Arrival(String),
}

#[derive(Default)]
pub(crate) struct EewVoicePolicy {
    events: HashMap<String, PhaseState>,
    last_countdown: HashMap<String, i64>,
    countdown_deadline_ms: Option<i64>,
}

impl EewVoicePolicy {
    /// Mirror the old one-second recurring phase without shifting it when
    /// another bulletin requests an immediate evaluation between wakes.
    fn countdown_wake(
        &mut self,
        has_active_eew: bool,
        now_ms: i64,
        timer_woke: bool,
    ) -> Option<i64> {
        self.countdown_deadline_ms = if !has_active_eew {
            None
        } else {
            Some(match self.countdown_deadline_ms {
                None => now_ms.saturating_add(1000),
                Some(deadline) if timer_woke && now_ms >= deadline => {
                    let elapsed = now_ms.saturating_sub(deadline);
                    now_ms.saturating_add(1000 - (elapsed % 1000))
                }
                Some(deadline) => deadline,
            })
        };
        self.countdown_deadline_ms
    }

    pub(crate) fn forget_report(&mut self, event: &Value, native_key: &str) {
        self.events.remove(&voice_key(event, native_key));
    }

    pub(crate) fn retain_countdowns(&mut self, active: &[ActiveEvent<'_>]) {
        self.last_countdown.retain(|key, _| {
            active
                .iter()
                .any(|entry| entry.key == key && b(entry.event, "isEew"))
        });
    }

    pub(crate) fn retain_countdown_keys(&mut self, keys: &[Value]) {
        self.last_countdown
            .retain(|key, _| keys.iter().any(|row| row.as_str() == Some(key.as_str())));
    }

    /// Called on the existing effects action, not raw frames or accepted.
    /// EEW wording is phase-independent in the existing production helper.
    pub(crate) fn announce(&mut self, input: Report<'_>) -> Option<SpeechRequest> {
        let Report {
            event,
            key,
            intensity,
            class,
            warning,
            body,
            is_first,
        } = input;
        if !b(event, "isEew") {
            return None;
        }
        let key = voice_key(event, key);
        let report = s(event, "reportNumText");
        let kind = if b(event, "isCanceled") {
            SpeechKind::Cancel
        } else {
            let snapshot = ReportSnapshot {
                intensity: intensity.to_owned(),
                areas: if warning {
                    area_signature(s(event, "warnArea"))
                } else {
                    String::new()
                },
                report: report.to_owned(),
                body: body.to_owned(),
            };
            let state = self.events.entry(key.clone()).or_default();
            let unchanged = state.previous.as_ref() == Some(&snapshot);
            state.previous = Some(snapshot);
            let mut kind = if is_first {
                SpeechKind::First
            } else {
                SpeechKind::Update
            };
            if warning && !state.warning {
                state.warning = true;
                state.caution = true;
                if !is_first {
                    kind = SpeechKind::Warn;
                }
            } else if caution_class(class) && !state.caution {
                state.caution = true;
                if !is_first {
                    kind = SpeechKind::Caution;
                }
            }
            if b(event, "isFinal") {
                kind = SpeechKind::Final;
            }
            if kind == SpeechKind::Update && unchanged {
                return None;
            }
            kind
        };
        let dedupe_key = if report.trim().is_empty() {
            format!("{key}:{}", kind.label())
        } else {
            format!("{key}:{}_{}", kind.label(), report.trim())
        };
        Some(SpeechRequest {
            key,
            dedupe_key,
            kind,
            body: body.to_owned(),
        })
    }

    /// Caller supplies active order/selection after the owner's expiry pass
    /// and the NTP UTC clock. A replay yields to the first active live EEW
    /// even if that live EEW is then rejected by further checks.
    pub(crate) fn countdown_tick(
        &mut self,
        active: &[ActiveEvent<'_>],
        selected: Option<usize>,
        location: Option<Location>,
        source_now_us: i64,
        tables_ready: bool,
    ) -> Option<Countdown> {
        let selected = *active.get(selected?)?;
        let chosen = if replay(selected.event).is_some() {
            active
                .iter()
                .find(|entry| b(entry.event, "isEew") && replay(entry.event).is_none())
                .copied()
                .unwrap_or(selected)
        } else {
            selected
        };
        let event = chosen.event;
        // Only the specific aggregate snapshot is suppressed by Dart.
        if s(event, "source") == "kmaEew" && i(event, "origin") == 3 && b(event, "isSnapshot") {
            return None;
        }
        let replay_offset = if replay(event).is_some() {
            i(event, "$replayOffsetUs")
        } else {
            0
        };
        let elapsed = source_now_us
            .saturating_sub(replay_offset)
            .saturating_sub(instant(event, "originTime")?)
            / SECOND;
        let location = location?;
        let count = s_countdown(event, location, elapsed.clamp(0, 999999), tables_ready)?;
        if !strong_local(event, location) || self.last_countdown.get(chosen.key) == Some(&count) {
            return None;
        }
        // Old provider records the value even if the TTS queue/settings decline it.
        self.last_countdown.insert(chosen.key.to_owned(), count);
        match count {
            0 => Some(Countdown::Arrival(chosen.key.to_owned())),
            1..=10 => Some(Countdown::Seconds(chosen.key.to_owned(), count)),
            _ => None,
        }
    }
}

const EEW_DELAY_MS: i64 = 1_250;

/// Adapter surface for one event owner. Feed only the existing ordered
/// effects action; admission and update coalescing stay with the unified
/// engine. This implementation creates no extra timer or audio worker.
/// Resolved wording is kept unchanged except for the existing TTS cleanup.
#[derive(Default)]
pub(crate) struct EewSpeechEffects {
    policy: EewVoicePolicy,
    queue: SpeechQueue,
}

impl EewSpeechEffects {
    pub(crate) fn on_effect(
        &mut self,
        report: Report<'_>,
        clock: SpeechClock,
        settings: SpeechSettings,
    ) -> Vec<PlaybackIntent> {
        self.policy
            .announce(report)
            .map_or_else(Vec::new, |request| {
                self.queue.report(request, EEW_DELAY_MS, clock, settings)
            })
    }

    pub(crate) fn remove(
        &mut self,
        event: &Value,
        key: &str,
        clock: SpeechClock,
        settings: SpeechSettings,
    ) -> Vec<PlaybackIntent> {
        self.policy.forget_report(event, key);
        self.queue
            .discard_report(&voice_key(event, key), clock, settings)
    }

    pub(crate) fn next_deadline(&self) -> Option<i64> {
        self.queue.next_deadline()
    }

    pub(crate) fn poll(
        &mut self,
        clock: SpeechClock,
        settings: SpeechSettings,
    ) -> Vec<PlaybackIntent> {
        self.queue.poll(clock, settings)
    }

    pub(crate) fn completed(
        &mut self,
        ticket: u64,
        clock: SpeechClock,
        settings: SpeechSettings,
    ) -> Vec<PlaybackIntent> {
        self.queue.completed(ticket, clock, settings)
    }

    pub(crate) fn stop_confirmed(
        &mut self,
        ticket: u64,
        clock: SpeechClock,
        settings: SpeechSettings,
    ) -> Vec<PlaybackIntent> {
        self.queue.stop_confirmed(ticket, clock, settings)
    }

    pub(crate) fn stop(&mut self) -> Vec<PlaybackIntent> {
        self.queue.stop()
    }
}

fn replay(event: &Value) -> Option<&str> {
    event["$replaySessionId"].as_str()
}

fn voice_key(event: &Value, native_key: &str) -> String {
    match replay(event) {
        None => native_key.to_owned(),
        Some(id) => format!("{native_key}|replay:{id}"),
    }
}

fn caution_class(class: &str) -> bool {
    matches!(
        class,
        "green" | "yellow" | "orange" | "dark-orange" | "red" | "dark-red" | "purple"
    )
}

fn area_signature(raw: &str) -> String {
    let raw = raw.trim();
    if let Ok(Value::Array(areas)) = serde_json::from_str(raw) {
        let mut names: Vec<String> = areas
            .iter()
            .filter_map(|area| {
                let name = area
                    .get("name")
                    .filter(|v| !v.is_null())
                    .or_else(|| area.get("area"))?;
                let value = match name {
                    Value::Null => return None,
                    Value::String(name) => name.trim().to_owned(),
                    _ => name.to_string(),
                };
                (!value.is_empty()).then_some(value)
            })
            .collect();
        names.sort_unstable_by(|a, b| a.encode_utf16().cmp(b.encode_utf16()));
        names.dedup();
        if !names.is_empty() {
            return names.join("|");
        }
    }
    raw.to_owned()
}

const RADIUS: f64 = 6371.0;

fn surface_km(from: Location, to: Location) -> f64 {
    let dlat = (to.lat - from.lat) * PI / 180.0;
    let dlng = (to.lng - from.lng) * PI / 180.0;
    let a = (dlat / 2.0).sin() * (dlat / 2.0).sin()
        + (from.lat * PI / 180.0).cos()
            * (to.lat * PI / 180.0).cos()
            * (dlng / 2.0).sin()
            * (dlng / 2.0).sin();
    RADIUS * (2.0 * a.sqrt().atan2((1.0 - a).sqrt()))
}

fn site(event: &Value) -> Location {
    Location {
        lat: n(event, "lat"),
        lng: n(event, "lng"),
    }
}

pub(crate) fn s_countdown(event: &Value, loc: Location, elapsed: i64, ready: bool) -> Option<i64> {
    if !b(event, "isEew")
        || b(event, "isCanceled")
        || event["originTime"].is_null()
        || !loc.finite()
        || !ready
    {
        return None;
    }
    let (depth, site) = (n(event, "depth"), site(event));
    if !depth.is_finite() || !site.finite() {
        return None;
    }
    let km = surface_km(site, loc);
    if !km.is_finite() {
        return None;
    }
    let tables = Tables::get().ok()?;
    let table = if km <= SWITCH_KM {
        &tables.jma
    } else {
        &tables.jb
    };
    let arrival = table.curve(Phase::S, depth).arrival(km);
    if !arrival.is_finite() || arrival <= 0.0 {
        return None;
    }
    Some((arrival - elapsed as f64).floor().max(0.0) as i64)
}

pub(crate) fn strong_local(event: &Value, loc: Location) -> bool {
    let (depth, magnitude, site) = (n(event, "depth"), n(event, "magnitude"), site(event));
    if !b(event, "isEew")
        || b(event, "isCanceled")
        || !loc.finite()
        || !site.finite()
        || magnitude < 0.0
        || !depth.is_finite()
    {
        return false;
    }
    if b(event, "useShindo") {
        return rq_jma_predict_shindo(magnitude, depth, site.lat, site.lng, loc.lat, loc.lng, 1.0)
            >= 3.0;
    }
    let km = surface_km(site, loc);
    if !km.is_finite() || km > 10_000.0 || magnitude.is_nan() {
        return false;
    }
    let depth = if depth < 10.0 { 10.0 } else { depth };
    let r = RADIUS - depth;
    let line = (r * r + RADIUS * RADIUS - 2.0 * r * RADIUS * (km / RADIUS).cos()).sqrt();
    let long = 10_f64.powf((magnitude - 3.821) / 1.86);
    let hypocenter = (line - 10.0 - long)
        .max(km - long)
        .max(0.2 * (line - 10.0))
        .max(0.0);
    let calc = |distance: f64| 1.297 * magnitude - 4.368 * (distance + 15.0).ln() / LN_10 + 5.363;
    let first = if km == 0.0 { line } else { km };
    ((calc(first) + calc(hypocenter)) / 2.0)
        .clamp(0.0, 12.0)
        .round()
        >= 5.0
}

#[cfg(test)]
#[path = "eew_voice_policy/tests.rs"]
mod tests;
