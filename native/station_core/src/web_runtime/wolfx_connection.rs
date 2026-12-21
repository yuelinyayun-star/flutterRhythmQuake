use serde_json::{json, Value};

use crate::wolfx_policy::{next_endpoint, retry_seconds, QUERIES, QUERY_CYCLE, QUERY_INTERVAL};
const HANDSHAKE_TIMEOUT: i64 = 10_000_000;

#[derive(Clone, Copy, PartialEq)]
enum Phase {
    Stopped,
    Handshake { deadline: i64 },
    Connected { due: i64, cycle: i64, query: usize },
    Closing { backoff: i64 },
    Retry { due: i64 },
}

pub(super) struct WolfxConnection {
    phase: Phase,
    generation: u64,
    endpoint: u8,
    failures: u8,
}

impl Default for WolfxConnection {
    fn default() -> Self {
        Self {
            phase: Phase::Stopped,
            generation: 0,
            endpoint: 0,
            failures: 0,
        }
    }
}

impl WolfxConnection {
    fn status(out: &mut Vec<Value>, state: &str) {
        out.push(json!({"op":"status","state":state}));
    }
    fn open(&mut self, now: i64, out: &mut Vec<Value>) {
        self.generation += 1;
        self.phase = Phase::Handshake {
            deadline: now + HANDSHAKE_TIMEOUT,
        };
        Self::status(out, "connecting");
        out.push(json!({"op":"open","generation":self.generation,"endpoint":self.endpoint}));
    }

    pub(super) fn start(&mut self, now: i64, out: &mut Vec<Value>) -> bool {
        if self.phase != Phase::Stopped {
            return false;
        }
        self.open(now, out);
        true
    }

    pub(super) fn stop(&mut self, out: &mut Vec<Value>) {
        if self.phase == Phase::Stopped {
            return;
        }
        if matches!(
            self.phase,
            Phase::Handshake { .. } | Phase::Connected { .. }
        ) {
            out.push(json!({"op":"close","generation":self.generation}));
        }
        self.generation += 1;
        self.phase = Phase::Stopped;
        self.failures = 0; // Legacy manual disconnect retains fallback URL.
        Self::status(out, "disconnected");
    }

    pub(super) fn opened(&mut self, generation: u64, now: i64, out: &mut Vec<Value>) {
        if generation != self.generation || !matches!(self.phase, Phase::Handshake { .. }) {
            return;
        }
        self.phase = Phase::Connected {
            due: now,
            cycle: now,
            query: 0,
        };
        Self::status(out, "connected");
        self.tick(now, out);
    }

    pub(super) fn packet(&mut self, generation: u64, out: &mut Vec<Value>) -> bool {
        if generation != self.generation || !matches!(self.phase, Phase::Connected { .. }) {
            return false;
        }
        self.failures = 0;
        Self::status(out, "connected");
        true
    }

    pub(super) fn send(&self, generation: u64, text: &str, out: &mut Vec<Value>) {
        if generation == self.generation && matches!(self.phase, Phase::Connected { .. }) {
            out.push(json!({"op":"send","generation":generation,"text":text}));
        }
    }

    pub(super) fn failed(&mut self, generation: u64, out: &mut Vec<Value>) {
        if generation != self.generation {
            return;
        }
        match self.phase {
            Phase::Handshake { .. } => self.endpoint = next_endpoint(self.endpoint.into()) as u8,
            Phase::Connected { .. } => (),
            _ => return,
        }
        let backoff = i64::from(retry_seconds(self.failures.into())) * 1_000_000;
        self.failures = (self.failures + 1).min(7);
        self.phase = Phase::Closing { backoff };
        Self::status(out, "error");
        out.push(json!({"op":"close","generation":generation}));
    }

    pub(super) fn closed(&mut self, generation: u64, now: i64) {
        if generation != self.generation {
            return;
        }
        if let Phase::Closing { backoff } = self.phase {
            self.phase = Phase::Retry { due: now + backoff };
        }
    }

    pub(super) fn deadline(&self) -> Option<i64> {
        match self.phase {
            Phase::Handshake { deadline } => Some(deadline),
            Phase::Connected { due, .. } | Phase::Retry { due } => Some(due),
            _ => None,
        }
    }

    pub(super) fn tick(&mut self, now: i64, out: &mut Vec<Value>) {
        match self.phase {
            Phase::Handshake { deadline } if now >= deadline => self.failed(self.generation, out),
            Phase::Retry { due } if now >= due => self.open(now, out),
            Phase::Connected { due, cycle, query } if now >= due => {
                self.send(self.generation, QUERIES[query], out);
                self.phase = if query + 1 == QUERIES.len() {
                    let cycle = (cycle + QUERY_CYCLE).max(now + QUERY_INTERVAL);
                    Phase::Connected {
                        due: cycle,
                        cycle,
                        query: 0,
                    }
                } else {
                    Phase::Connected {
                        due: now + QUERY_INTERVAL,
                        cycle,
                        query: query + 1,
                    }
                };
            }
            _ => (),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn deadline_rotation_query_retry_and_generation() {
        let mut c = WolfxConnection::default();
        let mut o = vec![];
        assert!(c.start(0, &mut o));
        assert_eq!(c.deadline(), Some(10_000_000));
        c.tick(10_000_000, &mut o);
        assert_eq!(o.last().unwrap()["op"], "close");
        assert!(!c.packet(1, &mut o));
        c.closed(1, 10_001_000);
        assert_eq!(c.deadline(), Some(13_001_000));
        c.tick(13_001_000, &mut o);
        assert_eq!(o.last().unwrap()["endpoint"], 1);
        c.opened(2, 13_010_000, &mut o);
        assert_eq!(o.last().unwrap()["text"], "query_jmaeew");
        c.tick(14_121_000, &mut o);
        assert_eq!(o.last().unwrap()["text"], "query_cwaeew");
        c.failed(2, &mut o);
        c.closed(2, 14_220_000);
        assert_eq!(c.deadline(), Some(18_220_000)); // Open without first packet did not reset.
        c.tick(18_220_000, &mut o);
        assert_eq!(o.last().unwrap()["endpoint"], 1); // Connected close did not rotate.
        c.opened(3, 18_221_000, &mut o);
        assert!(c.packet(3, &mut o));
        c.failed(3, &mut o);
        c.closed(3, 18_222_000);
        assert_eq!(c.deadline(), Some(21_222_000)); // First packet reset to 3s.
        c.stop(&mut o);
        assert_eq!(c.deadline(), None);
        assert!(c.start(19_000_000, &mut o));
        assert_eq!(o.last().unwrap()["endpoint"], 1);
        assert!(!c.packet(3, &mut o));
    }
}
