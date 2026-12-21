//! Isolated native source for the two Rhythm relay JMA lanes. Owns source
//! lifecycle and submits a unified event directly to the native event engine.
//! The source lifecycle can also run independently using the loopback-only
//! host bridge. That bridge leaves app wire projection and admission untouched.

use crate::{
    unified_event_policy::{iso_utc, wall},
    unified_event_state::Engine,
};
use serde_json::{json, Value};

const READY_TIMEOUT_US: i64 = 20_000_000;
const PING_INTERVAL_US: i64 = 20_000_000;
const RETRY_US: i64 = 5_000_000;
const PING_FRAME: &str = r#"{"type":"ping"}"#;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum Route {
    Eew,
    Information,
}

impl Route {
    fn index(self) -> usize {
        match self {
            Self::Eew => 0,
            Self::Information => 1,
        }
    }

    pub(crate) fn url(self) -> &'static str {
        match self {
            Self::Eew => "wss://ws.yuelinrhythm.top/jma-eew",
            Self::Information => "wss://ws.yuelinrhythm.top/jma-information",
        }
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum SocketStatus {
    Connecting,
    Connected,
    Error,
    Disconnected,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum Transport {
    Status(Route, SocketStatus),
    Open(Route, u64),
    Close(Route, u64),
    Send(Route, u64, &'static str),
}

#[derive(Clone, Copy, Default)]
enum Phase {
    #[default]
    Stopped,
    Connecting(i64),
    Connected(i64),
    Retry(i64),
}

#[derive(Default)]
struct Lane {
    generation: u64,
    phase: Phase,
}

impl Lane {
    fn open(&mut self, route: Route, clock_us: i64) -> Vec<Transport> {
        self.generation = self.generation.wrapping_add(1);
        self.phase = Phase::Connecting(clock_us.saturating_add(READY_TIMEOUT_US));
        vec![
            Transport::Status(route, SocketStatus::Connecting),
            Transport::Open(route, self.generation),
        ]
    }

    fn fail(&mut self, route: Route, clock_us: i64) -> Vec<Transport> {
        self.phase = Phase::Retry(clock_us.saturating_add(RETRY_US));
        vec![
            Transport::Close(route, self.generation),
            Transport::Status(route, SocketStatus::Error),
        ]
    }
}

#[derive(Clone, Copy)]
pub(crate) struct FrameClock {
    pub(crate) monotonic_us: i64,
    pub(crate) received_utc_us: i64,
    pub(crate) local_offset_minutes: i64,
}

/// Inject the native catalog resolver. Catalog geometry and language choices
/// require a separate parity check before production; no Dart callback here.
pub(crate) type CatalogLocation = fn(&str, Option<f64>, Option<f64>) -> String;

#[derive(Default)]
pub(crate) struct RhythmJmaLifecycle {
    lanes: [Lane; 2],
}

impl RhythmJmaLifecycle {
    pub(crate) fn start(&mut self, route: Route, clock_us: i64) -> Vec<Transport> {
        let lane = &mut self.lanes[route.index()];
        if matches!(lane.phase, Phase::Stopped) {
            lane.open(route, clock_us)
        } else {
            Vec::new()
        }
    }

    pub(crate) fn stop(&mut self, route: Route) -> Vec<Transport> {
        let lane = &mut self.lanes[route.index()];
        let mut effects = Vec::new();
        if matches!(lane.phase, Phase::Connecting(_) | Phase::Connected(_)) {
            effects.push(Transport::Close(route, lane.generation));
        }
        lane.phase = Phase::Stopped;
        lane.generation = lane.generation.wrapping_add(1);
        effects.push(Transport::Status(route, SocketStatus::Disconnected));
        effects
    }

    pub(crate) fn ready(&mut self, route: Route, generation: u64, clock_us: i64) -> Vec<Transport> {
        let lane = &mut self.lanes[route.index()];
        if lane.generation != generation {
            return Vec::new();
        }
        let Phase::Connecting(due) = lane.phase else {
            return Vec::new();
        };
        if clock_us >= due {
            return lane.fail(route, clock_us);
        }
        lane.phase = Phase::Connected(clock_us.saturating_add(PING_INTERVAL_US));
        vec![Transport::Status(route, SocketStatus::Connected)]
    }

    pub(crate) fn failure(
        &mut self,
        route: Route,
        generation: u64,
        clock_us: i64,
    ) -> Vec<Transport> {
        let lane = &mut self.lanes[route.index()];
        if lane.generation != generation
            || !matches!(lane.phase, Phase::Connecting(_) | Phase::Connected(_))
        {
            return Vec::new();
        }
        lane.fail(route, clock_us)
    }

    pub(crate) fn next_deadline(&self) -> Option<i64> {
        self.lanes
            .iter()
            .filter_map(|lane| match lane.phase {
                Phase::Stopped => None,
                Phase::Connecting(due) | Phase::Connected(due) | Phase::Retry(due) => Some(due),
            })
            .min()
    }

    pub(crate) fn tick(&mut self, clock_us: i64) -> Vec<Transport> {
        let mut effects = Vec::new();
        for route in [Route::Eew, Route::Information] {
            let lane = &mut self.lanes[route.index()];
            match lane.phase {
                Phase::Connecting(due) if clock_us >= due => {
                    effects.extend(lane.fail(route, clock_us))
                }
                Phase::Retry(due) if clock_us >= due => effects.extend(lane.open(route, clock_us)),
                Phase::Connected(due) if clock_us >= due => {
                    // Dart sends application JSON pings; it has no app-level
                    // pong timeout. Skip missed periods rather than burst.
                    let waited = clock_us.saturating_sub(due);
                    let next =
                        clock_us.saturating_add(PING_INTERVAL_US - waited % PING_INTERVAL_US);
                    lane.phase = Phase::Connected(next);
                    effects.push(Transport::Send(route, lane.generation, PING_FRAME));
                }
                _ => {}
            }
        }
        effects
    }

    fn owns(&self, route: Route, generation: u64, require_connected: bool) -> bool {
        let lane = &self.lanes[route.index()];
        lane.generation == generation
            && (matches!(lane.phase, Phase::Connected(_))
                || !require_connected && matches!(lane.phase, Phase::Connecting(_)))
    }
}

pub(crate) struct RhythmJmaRuntime {
    lifecycle: RhythmJmaLifecycle,
    owner: Engine,
    token: i64,
    location: CatalogLocation,
}

impl std::ops::Deref for RhythmJmaRuntime {
    type Target = RhythmJmaLifecycle;

    fn deref(&self) -> &Self::Target {
        &self.lifecycle
    }
}

impl std::ops::DerefMut for RhythmJmaRuntime {
    fn deref_mut(&mut self) -> &mut Self::Target {
        &mut self.lifecycle
    }
}

impl RhythmJmaRuntime {
    pub(crate) fn new(owner: Engine, location: CatalogLocation) -> Self {
        Self {
            lifecycle: RhythmJmaLifecycle::default(),
            owner,
            token: 0,
            location,
        }
    }

    /// Native socket bytes -> typed fields -> native admission/effect batch.
    /// Both lanes share one owner, which has the existing event identity and
    /// revision policy. No serialization back to Dart for a second admission.
    pub(crate) fn frame(
        &mut self,
        route: Route,
        generation: u64,
        bytes: &[u8],
        clock: FrameClock,
        context: &Value,
        suppress_effects: bool,
    ) -> Option<(Transport, Value)> {
        if !self.lifecycle.owns(route, generation, true) {
            return None;
        }
        let raw = serde_json::from_slice::<Value>(bytes).ok()?;
        let mut event = parse_envelope(raw, route, clock, self.location)?;
        self.token += 1;
        event["$token"] = json!(self.token);
        let admission = self.owner.execute(
            &json!({
                "op":"admit",
                "event":event,
                "context":context,
                "suppressEffects":suppress_effects,
            }),
            clock.monotonic_us,
        );
        Some((Transport::Status(route, SocketStatus::Connected), admission))
    }
}

fn wire_string(v: &Value) -> Option<String> {
    let s = match v {
        Value::Null => return None,
        Value::String(text) => text.trim().to_owned(),
        v => v.to_string(),
    };
    (!s.is_empty()).then_some(s)
}

fn number(v: &Value) -> Option<f64> {
    v.as_f64().or_else(|| v.as_str()?.trim().parse().ok())
}

fn event_number(num: Option<f64>) -> Value {
    match num {
        Some(n) if !n.is_finite() => json!({"$rqF64":format!("{:x}", n.to_bits())}),
        v => json!(v),
    }
}

fn first<T>(a: Option<T>, b: impl FnOnce() -> Option<T>) -> Option<T> {
    a.or_else(b)
}

fn pick<'a>(items: &[&'a Value]) -> &'a Value {
    items
        .iter()
        .copied()
        .find(|v| !v.is_null())
        .unwrap_or(&Value::Null)
}

/// The relay produces ISO timestamps with seconds. Preserve the adapter's UTC
/// projection and leave admission's existing source-zone interpretation alone.
fn wire_time(v: &Value, local_offset_minutes: i64) -> Option<String> {
    let s = v.as_str()?;
    let head = s.get(..19)?;
    let h = head.as_bytes();
    if h[4] != b'-'
        || h[7] != b'-'
        || !matches!(h[10], b'T' | b' ')
        || h[13] != b':'
        || h[16] != b':'
        || h.iter()
            .enumerate()
            .any(|(i, b)| !matches!(i, 4 | 7 | 10 | 13 | 16) && !b.is_ascii_digit())
    {
        return None;
    }
    let mut rest = s.get(19..)?;
    let mut fraction = 0;
    if let Some(digits) = rest.strip_prefix(['.', ',']) {
        let len = digits.bytes().take_while(u8::is_ascii_digit).count();
        if len == 0 {
            return None;
        }
        let prefix = &digits[..len.min(6)];
        fraction = prefix.parse::<i64>().ok()? * 10_i64.pow(6 - prefix.len() as u32);
        rest = &digits[len..];
    }
    let offset = match rest.strip_prefix(' ').unwrap_or(rest) {
        "" if rest.is_empty() => local_offset_minutes,
        "Z" | "z" => 0,
        zone => {
            let sign = match zone.as_bytes().first()? {
                b'+' => 1,
                b'-' => -1,
                _ => return None,
            };
            let h = zone.get(1..3)?;
            let m = match zone.len() {
                3 => "00",
                5 => zone.get(3..5)?,
                6 if zone.as_bytes()[3] == b':' => zone.get(4..6)?,
                _ => return None,
            };
            if !h.bytes().chain(m.bytes()).all(|b| b.is_ascii_digit()) {
                return None;
            }
            sign * (h.parse::<i64>().ok()? * 60 + m.parse::<i64>().ok()?)
        }
    };
    let stamp = wall(head)?
        .checked_add(fraction)?
        .checked_sub(offset.checked_mul(60_000_000)?)?;
    Some(iso_utc(stamp))
}

fn parse_envelope(
    mut payload: Value,
    route: Route,
    clock: FrameClock,
    location: CatalogLocation,
) -> Option<Value> {
    if payload["type"] != "data" {
        // The checked-in gateway currently emits semantic type names instead.
        // Preserve Dart's behavior; widening the wire contract is a separate
        // product decision, not a hidden fallback.
        return None;
    }
    let product = pick(&[&payload["product"], &payload["head"]["type"]]);
    let is_eew = matches!(product.as_str(), Some("VXSE42" | "VXSE44" | "VXSE45"))
        || payload["classification"] == "eew.forecast";
    if is_eew != (route == Route::Eew) {
        return None;
    }
    let data = if payload["data"].is_object() {
        &payload["data"]
    } else {
        &payload
    };
    let hypo = &data["hypocenter"];
    let id = first(
        wire_string(pick(&[&payload["eventId"], &data["eventId"]])),
        || wire_string(&payload["id"]),
    )?;
    let origin = wire_time(
        pick(&[&data["originTime"], &payload["originTime"]]),
        clock.local_offset_minutes,
    )?;
    let lat = number(pick(&[&hypo["latitude"], &data["latitude"]]));
    let lng = number(pick(&[&hypo["longitude"], &data["longitude"]]));
    let depth = number(pick(&[&hypo["depth"], &data["depth"]])).unwrap_or(-1.0);
    let mag = number(pick(&[&hypo["magnitude"], &data["magnitude"]])).unwrap_or(-1.0);
    let intensity = wire_string(pick(&[
        &data["maxIntensity"],
        &data["maxInt"],
        &data["intensity"],
    ]));
    let warn = data["isWarning"] == true || data["isWarn"] == true;
    let title = wire_string(pick(&[&data["title"], &payload["title"]]));
    let report = wire_string(pick(&[&payload["serial"], &data["serial"]]));
    let place = wire_string(pick(&[&hypo["name"], &hypo["code"]]));
    let place = place.as_deref().unwrap_or("日本");
    let place = if !matches!(place.trim(), "未知地区" | "韩国附近")
        && place
            .chars()
            .any(|c| ('\u{4e00}'..='\u{9fff}').contains(&c))
    {
        place.to_owned()
    } else {
        location(place, lat, lng)
    };
    let mut event = json!({
        "source": if is_eew {"jmaEew"} else {"jmaEqlist"},
        "origin": if is_eew {4} else {2},
        "eventId": id, "isEew": is_eew, "timeZone": 9,
        "titleText": title.as_deref().unwrap_or(if is_eew {"JMA紧急地震速报"} else {"JMA地震情报"}),
        "reportNumText": report.map(|serial| format!("第{serial}报")).unwrap_or_default(),
        "useShindo": !is_eew,
        "maxIntensity": intensity.as_deref().unwrap_or("-"),
        "className": if warn {"red"} else {"yellow"},
        "hypocenter": place, "originTime": origin,
        "reportTime": wire_time(pick(&[&payload["reportTime"], &payload["receivedAt"], &data["reportTime"]]), clock.local_offset_minutes),
        "magnitude": event_number(Some(mag)), "depth": event_number(Some(depth)),
        "depthText":"", "lat": event_number(lat), "lng": event_number(lng),
        "isWarn": warn, "isFinal": payload["isFinal"] == true,
        "isCanceled": payload["isCanceled"] == true,
        "isAssumption": data["isAssumedHypocenter"] == true,
        "warnArea":"",
        "apiTypeLabel": "Rhythm",
        "nodalPlane1":Value::Null, "nodalPlane2":Value::Null,
        "centroidDepth":Value::Null, "momentTensor":Value::Null,
        "cmtMetadata":Value::Null, "volcanoEvent":Value::Null,
        "isJmaLpgm":false, "jmaLpgmBulletin":Value::Null, "rawEvent":Value::Null,
        "isSnapshot": payload["isSnapshot"] == true, "isHistory": false,
        "hasReportSequence": false, "useSourceTimeForExpiry": true,
        "arrivedAt": iso_utc(clock.received_utc_us),
    });
    payload["sourcePayloadKind"] = json!("rhythm-jma-data-envelope");
    event["sourcePayload"] = payload;
    Some(event)
}

#[cfg(test)]
#[path = "rhythm_jma_source/tests.rs"]
mod tests;

#[cfg(any(target_os = "windows", target_os = "android"))]
#[path = "rhythm_jma_source/lifecycle_ffi.rs"]
mod lifecycle_ffi;
