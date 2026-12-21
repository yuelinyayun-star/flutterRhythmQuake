use super::{Countdown, SpeechKind, SpeechRequest};
use std::collections::{HashMap, VecDeque};

#[derive(Clone, Copy)]
pub(crate) struct SpeechSettings {
    pub(crate) enabled: bool,
    pub(crate) event_enabled: bool,
    pub(crate) update_enabled: bool,
    pub(crate) countdown_enabled: bool,
}

#[derive(Clone, Copy)]
pub(crate) struct SpeechClock {
    pub(crate) wall_ms: i64,
    pub(crate) monotonic_ms: i64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum PlaybackIntent {
    Speak {
        ticket: u64,
        body: String,
        kind: Option<SpeechKind>,
        opaque: Option<u64>,
        interrupt: bool,
    },
    Stop {
        ticket: u64,
    },
}

struct Job {
    body: String,
    delay_ms: i64,
    event: Option<(String, SpeechKind)>,
    expires_wall_ms: Option<i64>,
    ordinary_key: Option<String>,
    opaque: Option<u64>,
    interrupt: bool,
}

impl Job {
    fn critical(&self) -> bool {
        self.event
            .as_ref()
            .is_some_and(|(_, kind)| *kind != SpeechKind::Update)
    }
    fn for_key(&self, key: &str) -> bool {
        self.event.as_ref().is_some_and(|(event, _)| event == key)
    }
    fn priority(&self) -> u8 {
        self.event.as_ref().map_or(4, |(_, kind)| kind.priority())
    }
}

struct Active {
    job: Job,
    due_ms: i64,
    ticket: Option<u64>,
}

#[derive(Default)]
pub(crate) struct SpeechQueue {
    pending: VecDeque<Job>,
    active: Option<Active>,
    stopping: Option<u64>,
    seen: HashMap<String, (i64, Option<String>, u64)>,
    order: u64,
    tickets: u64,
}

pub(super) struct Ordinary<'a> {
    pub(super) body: &'a str,
    pub(super) delay_ms: i64,
    pub(super) dedupe: Option<(&'a str, i64)>,
    pub(super) key: Option<&'a str>,
    pub(super) opaque: Option<u64>,
    pub(super) interrupt: bool,
    pub(super) preserve_critical: bool,
}

/// Legacy TtsService.speakEvent contract for ordinary information events.
pub(super) struct EventSpeech<'a> {
    pub(super) body: &'a str,
    pub(super) delay_ms: i64,
    pub(super) dedupe: &'a str,
    pub(super) key: Option<&'a str>,
    pub(super) opaque: Option<u64>,
    pub(super) is_update: bool,
    pub(super) current: bool,
}

impl SpeechQueue {
    pub(crate) fn next_deadline(&self) -> Option<i64> {
        self.active
            .as_ref()
            .filter(|v| v.ticket.is_none())
            .map(|v| v.due_ms)
    }

    pub(crate) fn report(
        &mut self,
        report: SpeechRequest,
        delay_ms: i64,
        clock: SpeechClock,
        settings: SpeechSettings,
    ) -> Vec<PlaybackIntent> {
        if !settings.event_enabled || !settings.enabled {
            return Vec::new();
        }
        let SpeechRequest {
            key,
            dedupe_key,
            kind,
            body,
        } = report;
        let update = kind == SpeechKind::Update;
        let delayed_critical = self.active.as_ref().is_some_and(|active| {
            active.job.for_key(&key) && active.job.critical() && active.ticket.is_none()
        });
        if update
            && !settings.update_enabled
            && !delayed_critical
            && !self
                .pending
                .iter()
                .any(|job| job.for_key(&key) && job.critical())
        {
            return Vec::new();
        }
        let body = clean(&body);
        if body.is_empty()
            || self.duplicate(
                format!("event:{dedupe_key}"),
                Some(&body),
                4000,
                clock.wall_ms,
            )
        {
            return Vec::new();
        }
        let same_playing = self
            .active
            .as_ref()
            .is_some_and(|active| active.job.for_key(&key) && active.ticket.is_some());
        self.pending
            .retain(|job| !job.for_key(&key) || (update && job.critical()));
        if update {
            if let Some(job) = self
                .pending
                .iter_mut()
                .find(|job| job.for_key(&key) && job.critical())
            {
                job.body = body;
                return Vec::new();
            }
            if delayed_critical {
                self.active.as_mut().unwrap().job.body = body;
                return Vec::new();
            }
        }
        let mut intents = Vec::new();
        if self
            .active
            .as_ref()
            .is_some_and(|active| active.job.for_key(&key) || (!update && !active.job.critical()))
        {
            self.cancel_active(&mut intents);
        }
        let job = Job {
            body,
            delay_ms: if same_playing { 0 } else { delay_ms },
            event: Some((key, kind)),
            expires_wall_ms: Some(clock.wall_ms.saturating_add(if update {
                12_000
            } else {
                30_000
            })),
            ordinary_key: None,
            opaque: None,
            interrupt: false,
        };
        let at = self
            .pending
            .iter()
            .position(|other| other.priority() > job.priority());
        if let Some(i) = at {
            self.pending.insert(i, job);
        } else {
            self.pending.push_back(job);
        }
        intents.extend(self.poll(clock, settings));
        intents
    }

    pub(crate) fn countdown(
        &mut self,
        countdown: Countdown,
        clock: SpeechClock,
        settings: SpeechSettings,
    ) -> Vec<PlaybackIntent> {
        if !settings.enabled
            || !settings.countdown_enabled
            || self.active.as_ref().is_some_and(|a| a.job.critical())
            || self.pending.iter().any(Job::critical)
        {
            return Vec::new();
        }
        let (body, key, window) = match countdown {
            Countdown::Seconds(id, n) => (n.to_string(), format!("countdown:{id}:{n}"), 30_000),
            Countdown::Arrival(id) => ("地震波到达。".to_owned(), format!("arrival:{id}"), 180_000),
        };
        if self.duplicate(key, None, window, clock.wall_ms) {
            return Vec::new();
        }
        self.pending.retain(Job::critical);
        let mut intents = Vec::new();
        self.cancel_active(&mut intents);
        self.pending.push_front(Job {
            body,
            delay_ms: 0,
            event: None,
            expires_wall_ms: None,
            ordinary_key: None,
            opaque: None,
            interrupt: true,
        });
        intents.extend(self.poll(clock, settings));
        intents
    }

    /// Ordinary voice can be a low-priority job. Its own source/relevance and
    /// wording policy are out of scope here. The EEW policy sees this job
    /// so a critical warning can still preempt non-critical playback.
    pub(crate) fn ordinary(
        &mut self,
        text: &str,
        delay_ms: i64,
        clock: SpeechClock,
        settings: SpeechSettings,
    ) -> Vec<PlaybackIntent> {
        self.host_ordinary(
            Ordinary {
                body: text,
                delay_ms,
                dedupe: None,
                key: None,
                opaque: None,
                interrupt: false,
                preserve_critical: false,
            },
            clock,
            settings,
        )
    }

    pub(crate) fn host_ordinary(
        &mut self,
        request: Ordinary<'_>,
        clock: SpeechClock,
        settings: SpeechSettings,
    ) -> Vec<PlaybackIntent> {
        if !settings.enabled
            || (request.interrupt && request.preserve_critical && self.has_critical())
        {
            return Vec::new();
        }
        let body = clean(request.body);
        if body.is_empty()
            || request.dedupe.is_some_and(|(key, window)| {
                window > 0 && self.duplicate(key.to_owned(), None, window, clock.wall_ms)
            })
        {
            return Vec::new();
        }
        let job = Job {
            body,
            delay_ms: request.delay_ms,
            event: None,
            expires_wall_ms: None,
            ordinary_key: request.key.map(str::to_owned),
            opaque: request.opaque,
            interrupt: request.interrupt,
        };
        let mut intents = Vec::new();
        if request.interrupt {
            self.pending
                .retain(|job| request.preserve_critical && job.critical());
            self.cancel_active(&mut intents);
            self.pending.push_front(job);
        } else {
            self.pending.push_back(job);
        }
        intents.extend(self.poll(clock, settings));
        intents
    }

    /// Legacy `speakEvent` gates and cleaned-text check. Pure predicate: it
    /// does not read the host validity callback, dedupe, or enqueue.
    pub(crate) fn event_open(
        &self,
        body: &str,
        is_update: bool,
        settings: SpeechSettings,
    ) -> bool {
        settings.enabled
            && settings.event_enabled
            && (!is_update || settings.update_enabled)
            && !clean(body).is_empty()
    }

    /// Ordinary information broadcast with the old Dart speakEvent gate,
    /// `event:` dedupe key, 4 s duplicate window, delay and FIFO enqueue.
    pub(crate) fn event_speech(
        &mut self,
        request: EventSpeech<'_>,
        clock: SpeechClock,
        settings: SpeechSettings,
    ) -> Vec<PlaybackIntent> {
        if !self.event_open(request.body, request.is_update, settings) || !request.current {
            return Vec::new();
        }
        let body = clean(request.body);
        if self.duplicate(
            format!("event:{}", request.dedupe),
            None,
            4000,
            clock.wall_ms,
        ) {
            return Vec::new();
        }
        self.pending.push_back(Job {
            body,
            delay_ms: request.delay_ms,
            event: None,
            expires_wall_ms: None,
            ordinary_key: request.key.map(str::to_owned),
            opaque: request.opaque,
            interrupt: false,
        });
        self.poll(clock, settings)
    }

    pub(crate) fn has_critical(&self) -> bool {
        self.active.as_ref().is_some_and(|a| a.job.critical())
            || self.pending.iter().any(Job::critical)
    }

    pub(crate) fn busy(&self) -> bool {
        self.active.is_some() || self.stopping.is_some() || !self.pending.is_empty()
    }

    pub(crate) fn dedupe_count(&self) -> usize {
        self.seen.len()
    }

    pub(crate) fn live_opaque(&self) -> Vec<u64> {
        self.pending
            .iter()
            .chain(self.active.iter().map(|a| &a.job))
            .filter_map(|j| j.opaque)
            .collect()
    }

    pub(crate) fn discard_ordinary(
        &mut self,
        key: &str,
        clock: SpeechClock,
        settings: SpeechSettings,
    ) -> Vec<PlaybackIntent> {
        self.pending
            .retain(|j| j.ordinary_key.as_deref() != Some(key));
        let mut intents = Vec::new();
        if self
            .active
            .as_ref()
            .is_some_and(|a| a.job.ordinary_key.as_deref() == Some(key))
        {
            self.cancel_active(&mut intents);
        }
        intents.extend(self.poll(clock, settings));
        intents
    }

    pub(crate) fn discard_report(
        &mut self,
        key: &str,
        clock: SpeechClock,
        settings: SpeechSettings,
    ) -> Vec<PlaybackIntent> {
        self.pending.retain(|job| !job.for_key(key));
        let mut intents = Vec::new();
        if self
            .active
            .as_ref()
            .is_some_and(|active| active.job.for_key(key))
        {
            self.cancel_active(&mut intents);
        }
        intents.extend(self.poll(clock, settings));
        intents
    }

    pub(crate) fn stop(&mut self) -> Vec<PlaybackIntent> {
        self.pending.clear();
        let mut intents = Vec::new();
        self.cancel_active(&mut intents);
        intents
    }

    fn cancel_active(&mut self, intents: &mut Vec<PlaybackIntent>) {
        if let Some(ticket) = self.active.take().and_then(|a| a.ticket) {
            self.stopping = Some(ticket);
            intents.push(PlaybackIntent::Stop { ticket });
        }
    }

    pub(crate) fn completed(
        &mut self,
        ticket: u64,
        clock: SpeechClock,
        settings: SpeechSettings,
    ) -> Vec<PlaybackIntent> {
        if self.active.as_ref().and_then(|active| active.ticket) != Some(ticket) {
            return Vec::new();
        }
        self.active = None;
        self.poll(clock, settings)
    }

    pub(crate) fn stop_confirmed(
        &mut self,
        ticket: u64,
        clock: SpeechClock,
        settings: SpeechSettings,
    ) -> Vec<PlaybackIntent> {
        if self.stopping != Some(ticket) {
            return Vec::new();
        }
        self.stopping = None;
        self.poll(clock, settings)
    }

    /// Advance with two clocks: wall time for the old dedupe/expiry windows,
    /// monotonic time for its configured delays. A real platform only consumes
    /// the returned intents and acknowledges playback/stop.
    pub(crate) fn poll(
        &mut self,
        clock: SpeechClock,
        settings: SpeechSettings,
    ) -> Vec<PlaybackIntent> {
        if self.stopping.is_some() {
            return Vec::new();
        }
        loop {
            if self.active.is_none() {
                let Some(job) = self.pending.pop_front() else {
                    return Vec::new();
                };
                self.active = Some(Active {
                    due_ms: clock.monotonic_ms.saturating_add(job.delay_ms.max(0)),
                    job,
                    ticket: None,
                });
            }
            let active = self.active.as_mut().unwrap();
            if active.ticket.is_some() || clock.monotonic_ms < active.due_ms {
                return Vec::new();
            }
            if !settings.enabled
                || active
                    .job
                    .expires_wall_ms
                    .is_some_and(|expires| clock.wall_ms > expires)
            {
                self.active = None;
                continue;
            }
            self.tickets += 1;
            active.ticket = Some(self.tickets);
            return vec![PlaybackIntent::Speak {
                ticket: self.tickets,
                body: active.job.body.clone(),
                kind: active.job.event.as_ref().map(|(_, kind)| *kind),
                opaque: active.job.opaque,
                interrupt: active.job.interrupt,
            }];
        }
    }

    fn duplicate(&mut self, key: String, body: Option<&str>, window_ms: i64, now: i64) -> bool {
        self.seen
            .retain(|_, (stamp, _, _)| now.saturating_sub(*stamp) < 3_600_000);
        if self.seen.len() > 256 {
            let mut oldest: Vec<_> = self
                .seen
                .iter()
                .map(|(k, (t, _, i))| (*t, *i, k.clone()))
                .collect();
            oldest.sort_unstable();
            let count = self.seen.len() - 256;
            for (_, _, k) in oldest.into_iter().take(count) {
                self.seen.remove(&k);
            }
        }
        if self.seen.get(&key).is_some_and(|(stamp, old, _)| {
            now.saturating_sub(*stamp) < window_ms && (body.is_none() || old.as_deref() == body)
        }) {
            return true;
        }
        self.order += 1;
        self.seen
            .insert(key, (now, body.map(str::to_owned), self.order));
        false
    }
}

fn clean(text: &str) -> String {
    let whitespace = text.split_whitespace().collect::<Vec<_>>().join(" ");
    let mut last_pipe = false;
    let mut out = String::with_capacity(whitespace.len());
    for ch in whitespace.chars() {
        if ch == '|' {
            if !last_pipe {
                out.push(',');
            }
        } else {
            out.push(ch);
        }
        last_pipe = ch == '|';
    }
    out
}
