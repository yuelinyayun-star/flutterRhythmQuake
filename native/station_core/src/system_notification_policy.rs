//! Isolated notification routing and hosted-service debounce policy. No OS
//! APIs, renderer, sound, request for permission, or shipping caller here.

use crate::unified_event_policy::{b, i, s};
use serde_json::Value;
use std::{
    collections::{BTreeMap, HashMap, HashSet, VecDeque},
    sync::Arc,
};

#[derive(Clone)]
pub(crate) struct Report {
    pub(crate) event: Arc<Value>,
    pub(crate) effective_warn: bool,
    pub(crate) is_update: bool,
}

impl Report {
    fn key(&self) -> String {
        format!("{}|{}", s(&self.event, "source"), s(&self.event, "eventId"))
    }
    fn kind(&self) -> NoticeKind {
        if b(&self.event, "isEew") {
            NoticeKind::Eew
        } else {
            NoticeKind::Information
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum NoticeKind {
    Eew,
    Information,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum DeliveryRoute {
    Foreground,
    UiBackgroundFallback,
    HostedBackground,
}

#[derive(Clone)]
pub(crate) struct Intent {
    pub(crate) route: DeliveryRoute,
    pub(crate) kind: NoticeKind,
    // Do not substitute a native estimate or rebuild text. Presentation and
    // OS payload assembly continue to use the accepted report unchanged.
    pub(crate) event: Arc<Value>,
}

fn intent(report: Report, route: DeliveryRoute) -> Intent {
    Intent {
        route,
        kind: report.kind(),
        event: report.event,
    }
}

#[derive(Clone, Copy, Default)]
pub(crate) struct ForegroundSettings {
    pub(crate) game_mode: bool,
    pub(crate) eew: bool,
    pub(crate) eew_warn: bool,
    pub(crate) information: bool,
}

pub(crate) enum BackgroundMode {
    All,
    LocalIntensity(f64),
    SelectedAgencies(HashSet<String>),
}

pub(crate) struct BackgroundSettings {
    pub(crate) enabled: bool,
    pub(crate) eew: bool,
    pub(crate) information: bool,
    pub(crate) mode: BackgroundMode,
}

#[derive(Clone, Copy)]
pub(crate) struct BackendState {
    pub(crate) initialized: bool,
    pub(crate) supports_notifications: bool,
}

impl BackendState {
    fn available(self) -> bool {
        self.initialized && self.supports_notifications
    }
}

fn background_allowed(
    report: &Report,
    settings: Option<&BackgroundSettings>,
    local_intensity: f64,
) -> bool {
    match report.kind() {
        NoticeKind::Information => {
            settings.is_some_and(|settings| settings.enabled && settings.information)
        }
        NoticeKind::Eew => settings.is_none_or(|settings| {
            settings.enabled
                && settings.eew
                && match &settings.mode {
                    BackgroundMode::All => true,
                    BackgroundMode::SelectedAgencies(sources) => {
                        sources.contains(s(&report.event, "source"))
                    }
                    BackgroundMode::LocalIntensity(minimum) => {
                        *minimum <= 0.0 || local_intensity >= *minimum
                    }
                }
        }),
    }
}

/// Only the effects action enters this route. Native replay calls the front
/// callback only (and is explicitly replay by contract); cached restores and
/// accepted-only actions have no system-notification effect.
#[derive(Clone, Copy)]
pub(crate) enum UiAction {
    Effects,
    ReplayPresentation,
    CachedRestore,
    AcceptedOnly,
}

pub(crate) struct UiState<'a> {
    pub(crate) in_background: bool,
    pub(crate) supports_background_handling: bool,
    // Use the original resolved flag: actual Android hosting AND ready.
    pub(crate) hosted_notifications_ready: bool,
    pub(crate) front: ForegroundSettings,
    pub(crate) back: Option<&'a BackgroundSettings>,
    pub(crate) backend: BackendState,
}

pub(crate) fn from_ui(
    action: UiAction,
    report: Report,
    ui: UiState<'_>,
    local_intensity: f64,
) -> Option<Intent> {
    if !matches!(action, UiAction::Effects) || !ui.backend.available() {
        return None;
    }
    if ui.in_background {
        // The host fallback uses separate background switches, not
        // foreground game mode. The real replay action never enters here.
        if !ui.supports_background_handling
            || ui.hosted_notifications_ready
            || (report.kind() == NoticeKind::Information && report.is_update)
            || !background_allowed(&report, ui.back, local_intensity)
        {
            return None;
        }
        return Some(intent(report, DeliveryRoute::UiBackgroundFallback));
    }
    let front = ui.front;
    if front.game_mode
        || report.event["$replaySessionId"].is_string()
        || report.event["replaySessionId"].is_string()
    {
        return None;
    }
    let enabled = match report.kind() {
        NoticeKind::Eew => front.eew || (report.effective_warn && front.eew_warn),
        NoticeKind::Information => front.information,
    };
    enabled.then(|| intent(report, DeliveryRoute::Foreground))
}

const UPDATE_DELAY_MS: i64 = 300;
const WARN_KEYS: usize = 100;
type Order = (i64, u64);

#[derive(Default)]
pub(crate) struct HostedPolicy {
    warn: HashMap<String, bool>,
    warn_order: VecDeque<String>,
    by_event: HashMap<String, Order>,
    timers: BTreeMap<Order, (String, Report)>,
    sequence: u64,
}

pub(crate) struct HostedAttempt {
    report: Report,
}

impl HostedAttempt {
    pub(crate) fn token(&self) -> i64 {
        i(&self.report.event, "$token")
    }

    pub(crate) fn event(&self) -> &Value {
        &self.report.event
    }

    /// After the original async initialization/settings reload. Visibility,
    /// backend availability and eligibility are evaluated as of delivery.
    /// The OS still controls permission and actual delivery.
    pub(crate) fn finish(
        self,
        app_visible: bool,
        notifications_ready: bool,
        backend: BackendState,
        settings: Option<&BackgroundSettings>,
        local_intensity: f64,
    ) -> Option<Intent> {
        (!app_visible
            && notifications_ready
            && backend.available()
            && background_allowed(&self.report, settings, local_intensity))
        .then(|| intent(self.report, DeliveryRoute::HostedBackground))
    }
}

impl HostedPolicy {
    pub(crate) fn accept(
        &mut self,
        report: Report,
        monotonic_ms: i64,
        app_visible: bool,
    ) -> Option<HostedAttempt> {
        self.accept_at(report, monotonic_ms, UPDATE_DELAY_MS, app_visible)
    }

    pub(crate) fn accept_at(
        &mut self,
        report: Report,
        monotonic: i64,
        delay: i64,
        app_visible: bool,
    ) -> Option<HostedAttempt> {
        // The hosted processor sees live-source acceptance, not replay
        // presentation. Leave its actual predicate unchanged: history and
        // snapshots are explicitly blocked here, replay is blocked upstream.
        if b(&report.event, "isHistory") || b(&report.event, "isSnapshot") {
            return None;
        }
        if report.kind() == NoticeKind::Information {
            return (!report.is_update && !app_visible).then_some(HostedAttempt { report });
        }
        let key = report.key();
        let earlier_warn = self.warn.insert(key.clone(), report.effective_warn);
        let upgrade = report.effective_warn && earlier_warn != Some(true);
        if earlier_warn.is_none() {
            self.warn_order.push_back(key.clone());
            if self.warn_order.len() > WARN_KEYS {
                self.warn.remove(&self.warn_order.pop_front().unwrap());
            }
        }
        if let Some(order) = self.by_event.remove(&key) {
            self.timers.remove(&order);
        }
        if !report.is_update
            || b(&report.event, "isFinal")
            || b(&report.event, "isCanceled")
            || upgrade
        {
            return (!app_visible).then_some(HostedAttempt { report });
        }
        self.sequence = self.sequence.wrapping_add(1);
        let order = (monotonic.saturating_add(delay), self.sequence);
        self.by_event.insert(key.clone(), order);
        self.timers.insert(order, (key, report));
        None
    }

    pub(crate) fn timer_tokens(&self) -> impl Iterator<Item = i64> + '_ {
        self.timers.values().map(|(_, report)| i(&report.event, "$token"))
    }

    pub(crate) fn next_deadline(&self) -> Option<i64> {
        self.timers.first_key_value().map(|((at, _), _)| *at)
    }

    /// Drain due timers before/after input as the caller orders them, using
    /// current visibility at actual callback time. Equal due times remain FIFO.
    pub(crate) fn advance(&mut self, monotonic_ms: i64, app_visible: bool) -> Vec<HostedAttempt> {
        let mut due = Vec::new();
        while self.next_deadline().is_some_and(|at| at <= monotonic_ms) {
            let (_, (key, report)) = self.timers.pop_first().unwrap();
            self.by_event.remove(&key);
            if !app_visible {
                due.push(HostedAttempt { report });
            }
        }
        due
    }

    pub(crate) fn stop(&mut self) {
        self.by_event.clear();
        self.timers.clear();
        self.warn.clear();
        self.warn_order.clear();
    }
}

#[cfg(test)]
#[path = "system_notification_policy/tests.rs"]
mod tests;
