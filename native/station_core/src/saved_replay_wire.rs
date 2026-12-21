//! Replay-private staging for a command larger than one FFI envelope.
use serde_json::Value;

const MAX_PART_BYTES: usize = 1024 * 1024;
const IDLE_LIMIT_US: i64 = 30_000_000;

#[derive(Default)]
pub(crate) struct Wire {
    latest: i64,
    open: Option<Batch>,
}

struct Batch {
    request: i64,
    expected: usize,
    next: usize,
    bytes: Vec<u8>,
    deadline: i64,
}

impl Wire {
    pub(super) fn begin(&mut self, request: i64, expected: usize, clock: i64) -> Option<usize> {
        if request <= self.latest || expected == 0 {
            return None;
        }
        self.latest = request;
        self.open = Some(Batch {
            request,
            expected,
            next: 0,
            bytes: Vec::new(),
            deadline: clock.saturating_add(IDLE_LIMIT_US),
        });
        Some(0)
    }

    // None means stale (do not cancel or acknowledge a different generation).
    pub(super) fn part(
        &mut self,
        request: i64,
        at: usize,
        payload: &str,
        clock: i64,
    ) -> Option<Result<usize, &'static str>> {
        let batch = self
            .open
            .as_mut()
            .filter(|batch| batch.request == request)?;
        let allowed = at == batch.next
            && !payload.is_empty()
            && payload.len() <= MAX_PART_BYTES
            && payload.len() <= batch.expected - batch.bytes.len()
            && batch.bytes.try_reserve(payload.len()).is_ok();
        if !allowed {
            self.open = None;
            return Some(Err("invalid saved replay segment"));
        }
        batch.bytes.extend_from_slice(payload.as_bytes());
        batch.next += 1;
        batch.deadline = clock.saturating_add(IDLE_LIMIT_US);
        Some(Ok(batch.next))
    }

    pub(crate) fn commit(&mut self, request: i64) -> Option<Result<Value, &'static str>> {
        if !self
            .open
            .as_ref()
            .is_some_and(|batch| batch.request == request)
        {
            return None;
        }
        let batch = self.open.take().unwrap();
        if batch.expected != batch.bytes.len() {
            return Some(Err("incomplete saved replay segments"));
        }
        Some(
            serde_json::from_slice::<Value>(&batch.bytes)
                .ok()
                .filter(|c| {
                    c["op"] == "savedReplay"
                        && c["intent"] == "play"
                        && c["request"].as_i64() == Some(request)
                })
                .ok_or("invalid saved replay command"),
        )
    }

    pub(crate) fn deadline(&self) -> Option<i64> {
        self.open.as_ref().map(|batch| batch.deadline)
    }

    pub(crate) fn expire(&mut self, clock: i64) {
        if self.deadline().is_some_and(|deadline| deadline <= clock) {
            self.open = None;
        }
    }

    pub(super) fn retire_through(&mut self, request: i64) {
        self.latest = self.latest.max(request);
        if self
            .open
            .as_ref()
            .is_some_and(|batch| batch.request <= request)
        {
            self.open = None;
        }
    }

    pub(super) fn abort(&mut self, request: i64) -> bool {
        if !self
            .open
            .as_ref()
            .is_some_and(|batch| batch.request == request)
        {
            return false;
        }
        self.open = None;
        true
    }
}
