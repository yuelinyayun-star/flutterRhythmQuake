//! Rust owner for the bounded, arrival-ordered accepted-report buffer.
//!
//! Legacy storage is a list of exact UTF-8 JSON rows, not a list of events.
//! Retain those bytes: original payloads and the byte cap must not drift when
//! reopening. The application runtime owns the clock and durable checkpoints;
//! there is no per-report host call or background timer in this policy.

use serde_json::{value::RawValue, Value};
use std::collections::{BTreeMap, VecDeque};
use std::io::Write;
use std::ops::Range;
use std::sync::Arc;

pub(crate) const MAX_ENTRIES: usize = 40;
pub(crate) const MAX_BYTES: usize = 2 * 1024 * 1024;
const MAX_AGE_MS: i64 = 24 * 60 * 60 * 1000;

struct Row {
    wire: Arc<String>,
    received_at_ms: i64,
    object: Option<Range<usize>>,
}

impl Row {
    fn restore(wire: String) -> Option<Self> {
        // Borrow fields, including the event's exact byte range, without
        // materializing any nested payload. A duplicate key is last-wins.
        let fields: BTreeMap<String, &RawValue> = serde_json::from_str(&wire).ok()?;
        let received_at_ms = fields.get("receivedAt")?.get().parse::<i64>().ok()?;
        let object = fields.get("event").and_then(|raw| {
            if !raw.get().starts_with('{') {
                return None;
            }
            let start = raw.get().as_ptr() as usize - wire.as_ptr() as usize;
            Some(start..start + raw.get().len())
        });
        Some(Self {
            wire: Arc::new(wire),
            received_at_ms,
            object,
        })
    }
}

#[derive(Default)]
pub(crate) struct AcceptedEventBuffer {
    rows: VecDeque<Row>,
    total_bytes: usize,
}

impl AcceptedEventBuffer {
    /// Import the old preference value once, preserving the exact row format.
    pub(crate) fn restore(rows: impl IntoIterator<Item = String>, now_ms: i64) -> Self {
        let mut buffer = Self::default();
        for row in rows.into_iter().filter_map(Row::restore) {
            if row.received_at_ms >= now_ms.saturating_sub(MAX_AGE_MS) {
                buffer.push(row);
                buffer.cap_size();
            }
        }
        buffer
    }

    /// Accept a native unified-event wire object. Returns whether it was added;
    /// history and reconnection snapshots do not trigger a write. Two clock
    /// reads preserve the old receipt/prune ordering.
    pub(crate) fn add(
        &mut self,
        event: &Value,
        mut now_ms: impl FnMut() -> i64,
    ) -> Result<bool, serde_json::Error> {
        if !event.is_object() || event["isHistory"] == true || event["isSnapshot"] == true {
            return Ok(false);
        }
        let received_at_ms = now_ms();
        let mut wire = Vec::new();
        write!(wire, "{{\"receivedAt\":{received_at_ms},\"event\":")
            .expect("writing into a Vec cannot return an I/O error");
        let start = wire.len();
        serde_json::to_writer(&mut wire, event)?;
        let end = wire.len();
        wire.push(b'}');
        if wire.len() > MAX_BYTES {
            return Ok(false);
        }
        let wire = String::from_utf8(wire).expect("serde_json writes UTF-8");
        self.push(Row {
            wire: Arc::new(wire),
            received_at_ms,
            object: Some(start..end),
        });
        self.prune(now_ms());
        Ok(true)
    }

    /// Same row strings the legacy preference reader expects. The owner can
    /// checkpoint this view after a successful add, without re-encoding rows.
    pub(crate) fn checkpoint_rows(&self) -> impl ExactSizeIterator<Item = &str> + '_ {
        self.rows.iter().map(|row| row.wire.as_str())
    }

    /// A disk writer shares row bytes, not mutable queue state.
    pub(crate) fn shared_checkpoint_rows(&self) -> Vec<Arc<String>> {
        self.rows.iter().map(|row| Arc::clone(&row.wire)).collect()
    }

    /// Projection stays with the event owner. If its typed decoder rejects a
    /// damaged event object, it can return None without hiding later reports.
    /// As in the old buffer this prunes memory, not the durable checkpoint.
    pub(crate) fn snapshot(&mut self, now_ms: i64) -> impl Iterator<Item = &str> + '_ {
        self.prune(now_ms);
        self.rows
            .iter()
            .filter_map(|row| row.object.as_ref().map(|range| &row.wire[range.clone()]))
    }

    fn push(&mut self, row: Row) {
        self.total_bytes += row.wire.len();
        self.rows.push_back(row);
    }

    fn cap_size(&mut self) {
        while self.rows.len() > MAX_ENTRIES || self.total_bytes > MAX_BYTES {
            self.total_bytes -= self.rows.pop_front().expect("size is nonzero").wire.len();
        }
    }

    fn prune(&mut self, now_ms: i64) {
        let oldest = now_ms.saturating_sub(MAX_AGE_MS);
        let bytes = &mut self.total_bytes;
        self.rows.retain(|row| {
            if row.received_at_ms < oldest {
                *bytes -= row.wire.len();
                false
            } else {
                true
            }
        });
        self.cap_size();
    }
}

/** Legacy preference-backed host. The Rust queue owns the decision, but the
    host retains its exact existing SharedPreferences transport and writes. */
#[no_mangle]
pub unsafe extern "C" fn rq_background_accepted_buffer_open(
    data: *const u8,
    length: usize,
    now_ms: i64,
) -> *mut AcceptedEventBuffer {
    if data.is_null() || length == 0 {
        return std::ptr::null_mut();
    }
    let wire = unsafe { std::slice::from_raw_parts(data, length) };
    let Ok(rows) = serde_json::from_slice::<Vec<String>>(wire) else {
        return std::ptr::null_mut();
    };
    Box::into_raw(Box::new(AcceptedEventBuffer::restore(rows, now_ms)))
}

#[no_mangle]
pub unsafe extern "C" fn rq_background_accepted_buffer_close(owner: *mut AcceptedEventBuffer) {
    if !owner.is_null() {
        drop(unsafe { Box::from_raw(owner) });
    }
}

#[no_mangle]
pub extern "C" fn rq_background_accepted_buffer_eligible(flags: u8) -> u8 {
    u8::from(flags & 3 == 0)
}

#[no_mangle]
pub unsafe extern "C" fn rq_background_accepted_buffer_append(
    owner: *mut AcceptedEventBuffer,
    data: *const u8,
    length: usize,
) -> u8 {
    let Some(owner) = (unsafe { owner.as_mut() }) else {
        return 2;
    };
    if length > MAX_BYTES {
        return 0;
    }
    if data.is_null() || length == 0 {
        return 2;
    }
    let wire = unsafe { std::slice::from_raw_parts(data, length) };
    let Ok(wire) = std::str::from_utf8(wire) else {
        return 2;
    };
    let Some(row) = Row::restore(wire.to_owned()) else {
        return 2;
    };
    owner.push(row);
    1
}

#[no_mangle]
pub unsafe extern "C" fn rq_background_accepted_buffer_read(
    owner: *mut AcceptedEventBuffer,
    now_ms: i64,
    projection: u8,
    length: *mut usize,
) -> *mut u8 {
    let Some(owner) = (unsafe { owner.as_mut() }) else {
        return std::ptr::null_mut();
    };
    if length.is_null() {
        return std::ptr::null_mut();
    }
    let output = match projection {
        0 => {
            owner.prune(now_ms);
            serde_json::to_vec(&owner.checkpoint_rows().collect::<Vec<_>>())
        }
        1 => serde_json::to_vec(&owner.snapshot(now_ms).collect::<Vec<_>>()),
        _ => return std::ptr::null_mut(),
    };
    let Ok(output) = output else {
        return std::ptr::null_mut();
    };
    unsafe { *length = output.len() };
    Box::into_raw(output.into_boxed_slice()).cast::<u8>()
}

#[no_mangle]
pub unsafe extern "C" fn rq_background_accepted_buffer_release(data: *mut u8, length: usize) {
    if !data.is_null() {
        drop(unsafe { Box::from_raw(std::ptr::slice_from_raw_parts_mut(data, length)) });
    }
}
