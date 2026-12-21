//! Opt-in foreground delivery at the single unified actor effects boundary.
//! No OS call, timer, acceptance decision, acknowledgement or retry here.
//! The original action is always published unchanged; a normal session
//! never creates a foreground notification owner. Android hosted routing is separate.
use super::Engine;
use crate::system_notification_policy::{
    self as notices, BackendState, DeliveryRoute, ForegroundSettings, NoticeKind, Report, UiAction,
    UiState,
};
use crate::unified_event_policy::{b, effective_warn, i};
use serde_json::{json, Value};
use std::sync::Arc;

#[path = "desktop_eew_notice.rs"]
mod desktop_eew_notice;

#[cfg(test)]
#[path = "foreground_notice_tests.rs"]
mod tests;

pub(super) struct ForegroundMirror {
    backend: BackendState,
    front: ForegroundSettings,
    in_background: bool,
    windows_eew_payload: bool,
    receiver: Option<(f64, f64)>,
}

impl ForegroundMirror {
    pub(super) fn configure(input: &Value) -> Option<Self> {
        if !(b(input, "isolated") || b(input, "windowsForegroundHost")) || !b(input, "enabled") {
            return None;
        }
        let backend = &input["backend"];
        let settings = &input["settings"];
        Some(Self {
            backend: BackendState {
                initialized: b(backend, "initialized"),
                supports_notifications: b(backend, "supported"),
            },
            front: ForegroundSettings {
                game_mode: b(settings, "gameMode"),
                eew: b(settings, "eew"),
                eew_warn: b(settings, "eewWarn"),
                information: b(settings, "information"),
            },
            in_background: b(input, "inBackground"),
            windows_eew_payload: input["payloadContract"] == "windows-eew-fixed-local-intensity-v1",
            receiver: input["receiver"]["lat"]
                .as_f64()
                .zip(input["receiver"]["lng"].as_f64()),
        })
    }
}

impl Engine {
    pub(super) fn publish_effects(&mut self, event: Value, update: bool) {
        let action_index = self.actions.len();
        self.actions
            .push(json!(["effects", i(&event, "$token"), update]));
        let Some(mirror) = self.front_notice.as_ref() else {
            return;
        };
        // For delayed effects this reads the settings at delivery, not the
        // switches that happened to be in effect at the time of admission.
        let state = UiState {
            in_background: mirror.in_background,
            supports_background_handling: false,
            hosted_notifications_ready: false,
            front: mirror.front,
            back: None,
            backend: mirror.backend,
        };
        // The original effect already owns this view until dispatch. Move
        // it directly into the policy instead of cloning the entire event.
        let report = Report {
            effective_warn: effective_warn(&event),
            event: Arc::new(event),
            is_update: update,
        };
        let Some(intent) = notices::from_ui(UiAction::Effects, report, state, 0.0) else {
            return;
        };
        if intent.route != DeliveryRoute::Foreground {
            return;
        }
        let kind = match intent.kind {
            NoticeKind::Eew => "eew",
            NoticeKind::Information => "information",
        };
        self.notice_sequence = self.notice_sequence.wrapping_add(1);
        // Bind to precisely the view consumed by the legacy action.
        let mut row = json!({
            "sequence":self.notice_sequence,"actionIndex":action_index,
            "viewToken":i(&intent.event,"$token"),"kind":kind,
            "route":"foreground","isUpdate":update
        });
        if mirror.windows_eew_payload {
            if let Some(payload) =
                desktop_eew_notice::windows_payload_for_receiver(&intent.event, mirror.receiver)
            {
                row["windowsPayload"] = payload;
            }
        }
        self.notice_intents.push(row);
    }
}
