//! Optional owner for the six Android background notification preference keys.
//! The distinct foreground/game-mode settings use an independent board; not part of the Android
//! contract. Host executes typed persistence operations, not business rules.
use super::Engine;
#[path = "notification_settings_runtime/foreground.rs"]
mod foreground;
#[path = "notification_settings_runtime/lifecycle.rs"]
mod lifecycle;
use crate::system_notification_policy::{BackgroundMode, BackgroundSettings};
use crate::unified_event_policy::{b, n, number, s};
use serde_json::{json, Value};
use std::collections::HashMap;

#[cfg(test)]
#[path = "notification_settings_tests.rs"]
mod tests;

const ENABLED: &str = "background_enabled";
const REPORT: &str = "background_report_enabled";
const EEW: &str = "background_eew_enabled";
const MIN: &str = "background_eew_min_intensity";
const MODE: &str = "background_eew_notification_mode";
const SOURCES: &str = "background_eew_notification_sources";
const KNOWN: &[&str] = &[
    "jmaEew", "cwaEew", "ceaEew", "scEew", "fjEew", "cqEew", "kmaEew", "sa", "sasmex",
];

#[derive(Clone, Copy, Default, PartialEq)]
enum Mode {
    #[default]
    All,
    Local,
    Selected,
}
impl Mode {
    fn parse(s: &str) -> Option<Self> {
        Some(match s {
            "allEew" => Self::All,
            "localIntensity" => Self::Local,
            "selectedAgencies" => Self::Selected,
            _ => return None,
        })
    }
    fn name(self) -> &'static str {
        match self {
            Self::All => "allEew",
            Self::Local => "localIntensity",
            Self::Selected => "selectedAgencies",
        }
    }
    fn from_legacy_min(x: f64) -> Self {
        if x > 0.0 {
            Self::Local
        } else {
            Self::All
        }
    }
}

struct Board {
    enabled: bool,
    report: bool,
    eew: bool,
    min: f64,
    mode: Mode,
    sources: Vec<String>,
    error: Option<&'static str>,
}
impl Default for Board {
    fn default() -> Self {
        Self {
            enabled: false,
            report: true,
            eew: true,
            min: 0.0,
            mode: Mode::All,
            sources: Vec::new(),
            error: None,
        }
    }
}

fn stored_bool(raw: &Value, key: &'static str, default: bool) -> Result<bool, &'static str> {
    if raw[key].is_null() {
        return Ok(default);
    }
    raw[key].as_bool().ok_or(key)
}
fn stored_double(raw: &Value, key: &'static str) -> Result<f64, &'static str> {
    let v = &raw[key];
    if v.is_null() {
        return Ok(0.0);
    }
    // SharedPreferences.getDouble is an actual cast, not numeric coercion.
    if v.is_f64() || v.get("$rqF64").is_some() {
        return number(v).ok_or(key);
    }
    Err(key)
}
fn wire_double(x: f64) -> Value {
    if x.is_finite() {
        json!(x)
    } else {
        json!({"$rqF64":format!("{:x}",x.to_bits())})
    }
}
fn sources(v: &Value, key: &'static str) -> Result<Vec<String>, &'static str> {
    let mut out = Vec::new();
    if v.is_null() {
        return Ok(out);
    }
    for item in v.as_array().ok_or(key)? {
        let name = item.as_str().ok_or(key)?;
        if KNOWN.contains(&name) && !out.iter().any(|x| x == name) {
            out.push(name.to_owned());
        }
    }
    Ok(out)
}
fn normalize(x: f64) -> f64 {
    for i in 0..7 {
        if x < (i as f64) + 0.5 {
            return i as f64;
        }
    }
    7.0
}

impl Board {
    fn restore(&mut self, raw: &Value) -> Result<(), &'static str> {
        // Preserve the original provider's partial assignment before the
        // first failing typed read, and its no-notify behavior on that error.
        let load = (|| {
            self.enabled = stored_bool(raw, ENABLED, false)?;
            self.report = stored_bool(raw, REPORT, true)?;
            self.eew = stored_bool(raw, EEW, true)?;
            self.min = stored_double(raw, MIN)?;
            self.mode = if raw[MODE].is_null() {
                Mode::from_legacy_min(self.min)
            } else {
                Mode::parse(raw[MODE].as_str().ok_or(MODE)?).unwrap_or(Mode::All)
            };
            self.sources = sources(&raw[SOURCES], SOURCES)?;
            Ok(())
        })();
        self.error = load.err();
        load
    }
    fn policy(&self) -> BackgroundSettings {
        BackgroundSettings {
            enabled: self.enabled,
            eew: self.eew,
            information: self.report,
            mode: match self.mode {
                Mode::All => BackgroundMode::All,
                Mode::Local => BackgroundMode::LocalIntensity(self.min),
                Mode::Selected => {
                    BackgroundMode::SelectedAgencies(self.sources.iter().cloned().collect())
                }
            },
        }
    }

    fn view(&self) -> Value {
        json!({"enabled":self.enabled,"report":self.report,"eew":self.eew,
                "minimum":wire_double(self.min),"mode":self.mode.name(),"sources":self.sources,
                "readError":self.error,"canNotifyReport":self.enabled&&self.report,
                "canNotifyEew":self.enabled&&self.eew})
    }
}

struct Pending {
    phase: u64,
    resume_min: Option<Mode>,
}
#[derive(Default)]
pub(super) struct Runtime {
    windows_foreground: foreground::ForegroundBoard,
    auto_start_on_boot: bool,
    hide_from_recents: bool,
    editor: Board,
    hosted: Board,
    editor_generation: Option<u64>,
    hosted_generation: Option<u64>,
    pending: HashMap<u64, Pending>,
    serial: u64,
}

impl Runtime {
    pub(super) fn hosted_policy(&self, snapshot: Option<u64>) -> Option<BackgroundSettings> {
        (snapshot.is_some() && snapshot == self.hosted_generation && self.hosted.error.is_none())
            .then(|| self.hosted.policy())
    }
    pub(super) fn reload_host(&mut self, raw: &Value) -> Option<(u64, BackgroundSettings)> {
        if !raw.is_object() {
            return None;
        }
        let generation = self.hosted_generation.unwrap_or(0).checked_add(1)?;
        self.hosted_generation = Some(generation);
        self.hosted.restore(raw).ok()?;
        Some((generation, self.hosted.policy()))
    }

    fn view(&self) -> Value {
        json!({"editor":self.editor.view(),"hosted":self.hosted.view(),
            "editorGeneration":self.editor_generation,"hostedGeneration":self.hosted_generation})
    }
    fn restore(&mut self, target: &str, g: u64, raw: &Value) -> Value {
        let mut statuses = serde_json::Map::new();
        for (name, board, last) in [
            ("editor", &mut self.editor, &mut self.editor_generation),
            ("hosted", &mut self.hosted, &mut self.hosted_generation),
        ] {
            if target != name && target != "both" {
                continue;
            }
            if last.is_some_and(|previous| g <= previous) {
                statuses.insert(name.to_owned(), json!("stale"));
                continue;
            }
            *last = Some(g);
            let status = match board.restore(raw) {
                Ok(()) => json!("loaded"),
                Err(key) => json!({"typeError":key}),
            };
            statuses.insert(name.to_owned(), status);
        }
        json!({"restore":statuses})
    }

    fn write(id: u64, phase: u64, key: &str, value: Value) -> Value {
        json!({"write":{"request":id,"phase":phase,"key":key,"value":value}})
    }

    fn apply(&mut self, name: &str, value: &Value) -> Value {
        let (key, next, resume) = match name {
            "enabled" | "report" | "eew" => {
                let Some(v) = value.as_bool() else {
                    return json!({"invalid":name});
                };
                let (key, target) = match name {
                    "enabled" => (ENABLED, &mut self.editor.enabled),
                    "report" => (REPORT, &mut self.editor.report),
                    _ => (EEW, &mut self.editor.eew),
                };
                if *target == v {
                    return json!({"unchanged":true});
                }
                *target = v;
                (key, json!(v), None)
            }
            "mode" => {
                let Some(m) = value.as_str().and_then(Mode::parse) else {
                    return json!({"invalid":name});
                };
                if m == self.editor.mode {
                    return json!({"unchanged":true});
                }
                self.editor.mode = m;
                (MODE, json!(m.name()), None)
            }
            "sources" => {
                let Ok(next) = sources(value, SOURCES) else {
                    return json!({"invalid":name});
                };
                if self.editor.sources.len() == next.len()
                    && next.iter().all(|x| self.editor.sources.contains(x))
                {
                    return json!({"unchanged":true});
                }
                self.editor.sources = next;
                let mut ordered = self.editor.sources.clone();
                ordered.sort_unstable();
                (SOURCES, json!(ordered), None)
            }
            "minimum" => {
                let Some(x) = number(value) else {
                    return json!({"invalid":name});
                };
                let x = normalize(x);
                let m = Mode::from_legacy_min(x);
                if x == self.editor.min && m == self.editor.mode {
                    return json!({"unchanged":true});
                }
                self.editor.min = x;
                (MIN, wire_double(x), Some(m))
            }
            _ => return json!({"invalid":name}),
        };
        self.serial = self.serial.wrapping_add(1);
        let id = self.serial;
        self.pending.insert(
            id,
            Pending {
                phase: 1,
                resume_min: resume,
            },
        );
        Self::write(id, 1, key, next)
    }

    fn acknowledge(&mut self, id: u64, phase: u64, returned: bool) -> Value {
        if self.pending.get(&id).is_none_or(|p| p.phase != phase) {
            return json!({"ignored":true});
        }
        let p = self.pending.remove(&id).unwrap();
        // Legacy prefs returns a bool that the setters ignore; a thrown
        // exception, unlike false, skips the next write and notification.
        if !returned {
            return json!({"writeThrew":id});
        }
        if let Some(m) = p.resume_min.filter(|&m| m != self.editor.mode) {
            self.editor.mode = m;
            self.pending.insert(
                id,
                Pending {
                    phase: 2,
                    resume_min: None,
                },
            );
            return Self::write(id, 2, MODE, json!(m.name()));
        }
        json!({"changed":id})
    }
}

impl Engine {
    pub(super) fn initialize_hosted_notification_settings(&mut self, raw: &Value) {
        let mut state = Runtime {
            serial: self.notification_settings_serial,
            ..Runtime::default()
        };
        let mut initial = state.restore("both", 1, raw);
        initial["snapshot"] = state.view();
        self.notification_settings_result = Some(initial);
        self.notification_settings = Some(state);
    }
    pub(super) fn notification_settings_command(&mut self, op: &str, c: &Value) {
        if op == "watchNotificationSettings" {
            if self
                .hosted_notices
                .as_ref()
                .is_some_and(super::hosted_notices::HostedNotices::owns_raw_settings)
            {
                return;
            }
            if b(c, "enabled") && b(c, "isolated") {
                self.notification_settings.get_or_insert_with(|| Runtime {
                    serial: self.notification_settings_serial,
                    ..Runtime::default()
                });
            } else {
                self.notification_settings = None;
            }
        }
        let Some(state) = self.notification_settings.as_mut() else {
            return;
        };
        let mut out = match op {
            "notificationSettingsRestore" => match c["generation"].as_u64() {
                Some(g) if c["raw"].is_object() => state.restore(s(c, "target"), g, &c["raw"]),
                _ => json!({"invalid":"snapshot"}),
            },
            "notificationSettingsSet" => state.apply(s(c, "field"), &c["value"]),
            "notificationSettingsWriteAck" => match (c["request"].as_u64(), c["phase"].as_u64()) {
                (Some(id), Some(phase)) => state.acknowledge(id, phase, b(c, "returned")),
                _ => json!({"invalid":"ack"}),
            },
            _ => json!({}),
        };
        self.notification_settings_serial = state.serial;
        out["snapshot"] = state.view();
        self.notification_settings_result = Some(out);
    }
}
