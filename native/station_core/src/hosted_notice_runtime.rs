//! Isolated Android hosted system notification phase, after the existing
//! accepted-source boundary. One Engine owns timers and pending host requests.
//! No second effects timer, location access, permission request or OS IO.
use super::Engine;
use crate::hosted_local_intensity::local_intensity as hosted_local_intensity;
use crate::system_notification_policy::{
    BackendState, BackgroundMode, BackgroundSettings, HostedAttempt, HostedPolicy, NoticeKind,
    Report,
};
use crate::unified_event_policy::{b, effective_warn, i, n, number, s};
use serde_json::{json, Value};
use std::{collections::HashMap, sync::Arc};

#[cfg(test)]
#[path = "hosted_notice_tests.rs"]
mod tests;

const UPDATE_DELAY_US: i64 = 300_000;

pub(super) struct HostedNotices {
    visible: bool,
    raw_settings: bool,
    policy: HostedPolicy,
    waiting: HashMap<u64, HostedAttempt>,
}

impl HostedNotices {
    pub(super) fn owns_raw_settings(&self) -> bool {
        self.raw_settings
    }

    pub(super) fn deadline(&self) -> Option<i64> {
        self.policy.next_deadline()
    }

    pub(super) fn tokens(&self) -> impl Iterator<Item = i64> + '_ {
        self.policy
            .timer_tokens()
            .chain(self.waiting.values().map(HostedAttempt::token))
    }
}

fn read_position(c: &Value) -> Option<(f64, f64)> {
    let position = c.get("position")?;
    if !position.is_object() {
        return None;
    }
    Some((
        number(&position["latitude"])?,
        number(&position["longitude"])?,
    ))
}

fn read_settings(value: &Value) -> Option<BackgroundSettings> {
    if !value.is_object() {
        return None;
    }
    let mode = match s(value, "mode") {
        "localIntensity" => BackgroundMode::LocalIntensity(n(value, "minimum")),
        "selectedAgencies" => BackgroundMode::SelectedAgencies(
            value["sources"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(Value::as_str)
                .map(str::to_owned)
                .collect(),
        ),
        // BackgroundSettingsProvider's existing fallback for unknown modes.
        _ => BackgroundMode::All,
    };
    Some(BackgroundSettings {
        enabled: b(value, "enabled"),
        eew: b(value, "eew"),
        information: b(value, "information"),
        mode,
    })
}

impl Engine {
    /// One explicit lifetime for the production actor's isolated raw Android
    /// lane. It owns the same state, scheduling and view leases as before.
    pub(super) fn open_raw_hosted_notification_session(&mut self, c: &Value) {
        if !b(c, "isolated") {
            return;
        }
        if !b(c, "enabled") {
            if self
                .hosted_notices
                .as_ref()
                .is_some_and(|state| state.raw_settings)
            {
                self.hosted_notices = None;
                self.notification_settings = None;
            }
            return;
        }
        if self.hosted_notices.is_some() || !c["raw"].is_object() {
            return;
        }
        self.hosted_notices = Some(HostedNotices {
            visible: b(c, "visible"),
            raw_settings: true,
            policy: HostedPolicy::default(),
            waiting: HashMap::new(),
        });
        self.initialize_hosted_notification_settings(&c["raw"]);
    }

    pub(super) fn hosted_notice_command(&mut self, op: &str, c: &Value) {
        if op == "watchHostedNotices" {
            if self
                .hosted_notices
                .as_ref()
                .is_some_and(HostedNotices::owns_raw_settings)
            {
                return;
            }
            if !b(c, "isolated") || !b(c, "enabled") {
                self.hosted_notices = None;
            } else if let Some(hosted) = self.hosted_notices.as_mut() {
                hosted.visible = b(c, "visible");
            } else {
                self.hosted_notices = Some(HostedNotices {
                    raw_settings: false,
                    policy: HostedPolicy::default(),
                    visible: b(c, "visible"),
                    waiting: HashMap::new(),
                });
            }
            return;
        }
        let Some(hosted) = self.hosted_notices.as_mut() else {
            return;
        };
        match op {
            "hostedNoticeVisibility" => hosted.visible = b(c, "visible"),
            "hostedNoticeAccepted" => {
                let e = &c["event"];
                // Raw replay commands never come from BackgroundEventProcessor.
                // Do not create a second mode of notifying historical replays.
                if !e.is_object() || e["$replaySessionId"].is_string() || i(e, "$token") == 0 {
                    return;
                }
                let report = Report {
                    event: Arc::new(e.clone()),
                    effective_warn: effective_warn(e),
                    is_update: b(c, "isUpdate"),
                };
                if let Some(attempt) =
                    hosted
                        .policy
                        .accept_at(report, self.clock, UPDATE_DELAY_US, hosted.visible)
                {
                    self.send_hosted_prepare(attempt);
                }
            }
            "hostedNoticeReady" => {
                let Some(id) = c["request"].as_u64() else {
                    return;
                };
                let Some(attempt) = hosted.waiting.remove(&id) else {
                    return;
                };
                let visible = hosted.visible || b(c, "visible");
                let ready = b(c, "ready");
                let mut generation = None;
                let policy = if hosted.raw_settings {
                    // Just like the old host, first wait for setup, then
                    // reload original preferences, then check visibility
                    // and the policy. A corrupt reload cannot send.
                    if !ready {
                        return;
                    }
                    let Some((current, policy)) = self
                        .notification_settings
                        .as_mut()
                        .and_then(|settings| settings.reload_host(&c["rawSettings"]))
                    else {
                        return;
                    };
                    generation = Some(current);
                    Some(policy)
                } else if let Some(settings) = self.notification_settings.as_ref() {
                    let Some(policy) = settings.hosted_policy(c["settingsGeneration"].as_u64())
                    else {
                        return;
                    };
                    Some(policy)
                } else {
                    read_settings(&c["settings"])
                };
                let local_intensity = if b(attempt.event(), "isEew") {
                    hosted_local_intensity(attempt.event(), read_position(c))
                } else {
                    0.0
                };
                let Some(intent) = attempt.finish(
                    visible,
                    ready,
                    BackendState {
                        initialized: b(&c["backend"], "initialized"),
                        supports_notifications: b(&c["backend"], "supported"),
                    },
                    policy.as_ref(),
                    local_intensity,
                ) else {
                    return;
                };
                let mut row = json!({
                    "phase":"post","request":id,"viewToken":i(&intent.event,"$token"),
                    "kind":if intent.kind == NoticeKind::Eew {"eew"} else {"information"},
                    "atUs":self.clock
                });
                if let Some(generation) = generation {
                    row["settingsGeneration"] = json!(generation);
                }
                self.hosted_notice_rows.push(row);
            }
            _ => {}
        }
    }

    fn send_hosted_prepare(&mut self, attempt: HostedAttempt) {
        let Some(hosted) = self.hosted_notices.as_mut() else {
            return;
        };
        self.hosted_notice_serial = self.hosted_notice_serial.wrapping_add(1);
        let id = self.hosted_notice_serial;
        self.hosted_notice_rows.push(json!({
            "phase":"prepare","request":id,"viewToken":attempt.token(),"atUs":self.clock
        }));
        hosted.waiting.insert(id, attempt);
    }

    pub(super) fn advance_hosted_notices(&mut self, clock: i64) {
        let Some(hosted) = self.hosted_notices.as_mut() else {
            return;
        };
        if hosted.deadline().is_some_and(|due| due <= clock) {
            for attempt in hosted.policy.advance(clock, hosted.visible) {
                self.send_hosted_prepare(attempt);
            }
        }
    }
}
