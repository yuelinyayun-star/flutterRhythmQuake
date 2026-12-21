//! Native SASMEX relay-session lifecycle. Shared socket drivers execute only I/O.
mod driver;
mod parser;
mod reports;
const SECOND: i64 = 1_000_000;
pub(crate) const APP_PING: &str = r#"{"type":"ping"}"#;
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Status {
    Connecting,
    Connected,
    Error,
    Disconnected,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Action {
    Status(Status),
    Prepare(u64),
    Open(u64),
    Close(u64),
    SendPing(u64),
}
#[derive(Debug, Default)]
enum Phase {
    #[default]
    Stopped,
    Preparing,
    AwaitReady(i64),
    Connected(i64),
    Retry(i64),
}
#[derive(Debug, Default)]
pub(crate) struct RelaySession {
    phase: Phase,
    generation: u64,
    retries: u8,
}
impl RelaySession {
    fn prepare(&mut self) -> Vec<Action> {
        self.generation = self.generation.wrapping_add(1);
        self.phase = Phase::Preparing;
        vec![
            Action::Status(Status::Connecting),
            Action::Prepare(self.generation),
        ]
    }
    pub(crate) fn start(&mut self) -> Vec<Action> {
        if !matches!(self.phase, Phase::Stopped) {
            return vec![];
        }
        self.retries = 0;
        self.prepare()
    }
    pub(crate) fn ready_to_open(&mut self, generation: u64, now: i64) -> Vec<Action> {
        if self.generation != generation || !matches!(self.phase, Phase::Preparing) {
            return vec![];
        }
        self.phase = Phase::AwaitReady(now.saturating_add(20 * SECOND));
        vec![Action::Open(generation)]
    }
    pub(crate) fn connected(&mut self, generation: u64, now: i64) -> Vec<Action> {
        if self.generation != generation || !matches!(self.phase, Phase::AwaitReady(_)) {
            return vec![];
        }
        self.retries = 0;
        self.phase = Phase::Connected(now.saturating_add(20 * SECOND));
        vec![Action::Status(Status::Connected)]
    }
    pub(crate) fn accepts(&self, generation: u64) -> bool {
        self.generation == generation && matches!(self.phase, Phase::Connected(_))
    }
    pub(crate) fn fail(&mut self, generation: u64, now: i64) -> Vec<Action> {
        if self.generation != generation || matches!(self.phase, Phase::Stopped | Phase::Retry(_)) {
            return vec![];
        }
        let close = !matches!(self.phase, Phase::Preparing);
        let retry_s = (3 + self.retries as i64).min(15);
        self.retries = self.retries.saturating_add(1);
        self.phase = Phase::Retry(now.saturating_add(retry_s * SECOND));
        let mut out = Vec::with_capacity(2);
        if close {
            out.push(Action::Close(generation));
        }
        out.push(Action::Status(Status::Error));
        out
    }
    pub(crate) fn stop(&mut self) -> Vec<Action> {
        let close = matches!(self.phase, Phase::Connected(_) | Phase::AwaitReady(_));
        let old = self.generation;
        self.generation = old.wrapping_add(1);
        self.phase = Phase::Stopped;
        let mut out = Vec::with_capacity(2);
        if close {
            out.push(Action::Close(old));
        }
        out.push(Action::Status(Status::Disconnected));
        out
    }
    pub(crate) fn next_deadline(&self) -> Option<i64> {
        match self.phase {
            Phase::AwaitReady(t) | Phase::Connected(t) | Phase::Retry(t) => Some(t),
            Phase::Stopped | Phase::Preparing => None,
        }
    }
    pub(crate) fn tick(&mut self, now: i64) -> Vec<Action> {
        match self.phase {
            Phase::AwaitReady(t) if now >= t => self.fail(self.generation, now),
            Phase::Retry(t) if now >= t => self.prepare(),
            Phase::Connected(t) if now >= t => {
                // Periodic Dart callbacks coalesce after a blocked loop.
                let period = 20 * SECOND;
                self.phase = Phase::Connected(now.saturating_add(period - (now - t) % period));
                vec![Action::SendPing(self.generation)]
            }
            _ => vec![],
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn cold_ready_ping_retry_and_stop_lifecycle() {
        let mut r = RelaySession::default();
        assert_eq!(
            r.start(),
            [Action::Status(Status::Connecting), Action::Prepare(1)]
        );
        assert!(r.start().is_empty());
        assert_eq!(r.next_deadline(), None);
        assert_eq!(r.ready_to_open(1, 40 * SECOND), [Action::Open(1)]);
        assert_eq!(r.next_deadline(), Some(60 * SECOND));
        assert_eq!(
            r.connected(1, 41 * SECOND),
            [Action::Status(Status::Connected)]
        );
        assert!(r.accepts(1));
        assert!(r.tick(60 * SECOND).is_empty());
        assert_eq!(r.tick(61 * SECOND), [Action::SendPing(1)]);
        assert_eq!(APP_PING, r#"{"type":"ping"}"#);
        assert_eq!(
            r.fail(1, 62 * SECOND),
            [Action::Close(1), Action::Status(Status::Error)]
        );
        assert!(!r.accepts(1));
        assert_eq!(r.next_deadline(), Some(65 * SECOND));
        assert!(r.fail(1, 63 * SECOND).is_empty());
        assert_eq!(
            r.tick(65 * SECOND),
            [Action::Status(Status::Connecting), Action::Prepare(2)]
        );
        assert!(r.connected(1, 66 * SECOND).is_empty());
        assert_eq!(r.stop(), [Action::Status(Status::Disconnected)]);
        assert!(r.ready_to_open(2, 66 * SECOND).is_empty());
        assert_eq!(r.next_deadline(), None);
        assert_eq!(
            r.start(),
            [Action::Status(Status::Connecting), Action::Prepare(4)]
        );
    }
    #[test]
    fn ready_timeout_increments_to_15_then_success_resets_delay() {
        let mut r = RelaySession::default();
        r.start();
        let mut now = 0;
        for i in 0..15 {
            let epoch = i + 1;
            r.ready_to_open(epoch, now);
            now += 20 * SECOND;
            assert_eq!(
                r.tick(now),
                [Action::Close(epoch), Action::Status(Status::Error)]
            );
            let retry = ((i as i64 + 3).min(15)) * SECOND;
            assert_eq!(r.next_deadline(), Some(now + retry));
            now += retry;
            r.tick(now);
        }
        r.ready_to_open(16, now);
        r.connected(16, now);
        r.fail(16, now);
        assert_eq!(r.next_deadline(), Some(now + 3 * SECOND));
    }
}
