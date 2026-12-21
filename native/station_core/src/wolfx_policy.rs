use std::ffi::{c_char, CString};
use std::sync::OnceLock;

pub(crate) const QUERIES: [&str; 9] = [
    "query_jmaeew",
    "query_cwaeew",
    "query_cenceew",
    "query_sceew",
    "query_fjeew",
    "query_jmaeqlist",
    "query_cenceqlist",
    "query_jmatsunami",
    "query_jmaspecialeq",
];
pub(crate) const QUERY_CYCLE: i64 = 10_000_000;
pub(crate) const QUERY_INTERVAL: i64 = QUERY_CYCLE / 1000 / QUERIES.len() as i64 * 1000;

pub(crate) fn retry_seconds(failures: u64) -> u32 {
    3 + failures.min(7) as u32
}

pub(crate) fn next_endpoint(endpoint: u32) -> u32 {
    (endpoint % 3 + 1) % 3
}

// The immutable subscription plan is borrowed for the life of the library.
#[no_mangle]
pub extern "C" fn rq_wolfx_subscription_plan() -> *const c_char {
    static PLAN: OnceLock<CString> = OnceLock::new();
    PLAN.get_or_init(|| {
        let plan = serde_json::json!({
            "messages": QUERIES,
            "intervalUs": QUERY_INTERVAL,
            "cycleUs": QUERY_CYCLE,
        });
        CString::new(plan.to_string()).expect("JSON escapes NUL")
    })
    .as_ptr()
}

#[repr(C)]
#[derive(Default, Clone, Copy)]
pub struct RetryPlan {
    failures: u64,
    endpoint: u32,
    delay_seconds: u32,
}

#[no_mangle]
pub extern "C" fn rq_wolfx_retry_plan(
    failures: u64,
    endpoint: u32,
    handshake_failed: bool,
    disconnected: bool,
) -> RetryPlan {
    // An open socket alone does not clear backoff. The caller reports the
    // first packet or a manual stop with both failure flags clear.
    let failed = handshake_failed || disconnected;
    RetryPlan {
        failures: if failed {
            failures.saturating_add(1)
        } else {
            0
        },
        endpoint: if handshake_failed {
            next_endpoint(endpoint)
        } else {
            endpoint
        },
        delay_seconds: if failed { retry_seconds(failures) } else { 0 },
    }
}

// Passed by value. No socket references or allocations survive the FFI call.
#[repr(C)]
#[derive(Default, Clone, Copy)]
pub struct Connection {
    generation: u64,
    retry: RetryPlan,
    stopped: u32,
    failed: u32,
}

#[no_mangle]
pub extern "C" fn rq_wolfx_current(state: Connection, generation: u64) -> bool {
    state.stopped == 0 && state.generation == generation
}

// Mirrors _Action in wolfx_policy_io.dart.
const START: u32 = 0;
const STOP: u32 = 1;
const CLAIM_FAILURE: u32 = 2;
const HANDSHAKE_FAILED: u32 = 3;
const DISCONNECTED: u32 = 4;
const RECOVERED: u32 = 5;

#[no_mangle]
pub extern "C" fn rq_wolfx_transition(mut state: Connection, action: u32) -> Connection {
    match action {
        START | STOP => {
            state.generation = state.generation.wrapping_add(1);
            state.stopped = u32::from(action == STOP);
            state.failed = 0;
            if action == STOP {
                state.retry = rq_wolfx_retry_plan(0, state.retry.endpoint, false, false);
            }
        }
        // Reserve the failure before notifying the status listener. As in
        // Dart, apply the backoff only after the synchronous callback returns.
        CLAIM_FAILURE => state.failed = 1,
        HANDSHAKE_FAILED | DISCONNECTED | RECOVERED => {
            state.retry = rq_wolfx_retry_plan(
                state.retry.failures,
                state.retry.endpoint,
                action == HANDSHAKE_FAILED,
                action == DISCONNECTED,
            );
        }
        _ => state.stopped = 2, // Invalid ABI action, rejected by the host.
    }
    state
}

#[no_mangle]
pub extern "C" fn rq_wolfx_can_fail(state: Connection, generation: u64) -> bool {
    rq_wolfx_current(state, generation) && state.failed == 0
}

/// A zero length skips the row. Otherwise the normalized shindo is returned
/// in the first field of the caller's scratch buffer, never in the source DTO.
/// # Safety
/// `scratch` must be writable for `len` UTF-16 units for this call only.
#[no_mangle]
pub unsafe extern "C" fn rq_wolfx_jma_list_row(
    scratch: *mut u16,
    len: usize,
    shindo_len: usize,
) -> isize {
    if scratch.is_null() || shindo_len > len || len > isize::MAX as usize / 2 {
        return -1;
    }
    let units = unsafe { std::slice::from_raw_parts_mut(scratch, len) };
    let (raw, location) = units.split_at_mut(shindo_len);
    let (value, _) = crate::whews_ingress::jma_shindo(Some(raw.to_vec()));
    if value == [45] || crate::whews_ingress::jma_investigating(&String::from_utf16_lossy(location))
    {
        return 0;
    }
    if value.len() > raw.len() {
        return -1;
    }
    raw[..value.len()].copy_from_slice(&value);
    value.len() as isize
}

/// # Safety
/// `text` is borrowed from the caller for `len` UTF-16 units.
#[no_mangle]
pub unsafe extern "C" fn rq_wolfx_cenc_list_review(text: *const u16, len: usize) -> i32 {
    if text.is_null() || len > isize::MAX as usize / 2 {
        return -1;
    }
    let units = unsafe { std::slice::from_raw_parts(text, len) };
    // The old list accepts only exact spellings. Keep other review types
    // verbatim even though their display label is the automatic one.
    if units.iter().copied().eq("正式测定".encode_utf16())
        || units.iter().copied().eq("reviewed".encode_utf16())
    {
        1
    } else if units.iter().copied().eq("自动测定".encode_utf16()) {
        2
    } else {
        0
    }
}

fn trim_id_text(mut text: &[u16]) -> &[u16] {
    // String.trim also treats the BOM as whitespace. Keep unmatched UTF-16
    // units intact instead of round-tripping the source through UTF-8.
    let space = |&unit: &u16| {
        unit == 0xfeff || char::from_u32(unit.into()).is_some_and(char::is_whitespace)
    };
    while text.first().is_some_and(space) {
        text = &text[1..];
    }
    while text.last().is_some_and(space) {
        text = &text[..text.len() - 1];
    }
    text
}

fn cenc_list_id(fields: [Option<&[u16]>; 12], lat: f64, lng: f64) -> Vec<u16> {
    use crate::unified_event_policy::fixed;
    let [event_id, alternate_id, parsed_time, origin, shock, time, location, place, magnitude, alternate_magnitude, md5, id] =
        fields;
    let explicit = trim_id_text(event_id.or(alternate_id).unwrap_or_default());
    if !explicit.is_empty() {
        return explicit.to_vec();
    }
    let stamp = parsed_time
        .or(origin)
        .or(shock)
        .or(time)
        .unwrap_or_default();
    let place = trim_id_text(location.or(place).unwrap_or_default());
    let located = lat != 0.0 || lng != 0.0;
    if trim_id_text(stamp).is_empty() || (!located && place.is_empty()) {
        return md5.or(id).unwrap_or_default().to_vec();
    }
    let mut result: Vec<u16> = "cenc_".encode_utf16().collect();
    result.extend_from_slice(stamp);
    result.push(b'_' as u16);
    if located {
        result.extend(fixed(lat, 3).encode_utf16());
        result.push(b'_' as u16);
        result.extend(fixed(lng, 3).encode_utf16());
    } else {
        result.extend_from_slice(place);
        result.extend("_M".encode_utf16());
        result.extend_from_slice(trim_id_text(
            magnitude.or(alternate_magnitude).unwrap_or_default(),
        ));
    }
    result
}

/// # Safety
/// `scratch` is exclusively borrowed for `capacity` UTF-16 units. Each text
/// has a low/high length prefix. All ones means null, distinct from empty.
/// The result overwrites the input only after the last read.
#[no_mangle]
pub unsafe extern "C" fn rq_wolfx_cenc_list_id(
    scratch: *mut u16,
    used: usize,
    capacity: usize,
    lat: f64,
    lng: f64,
) -> isize {
    if scratch.is_null() || used > capacity || capacity > isize::MAX as usize / 2 {
        return -1;
    }
    let mut input = unsafe { std::slice::from_raw_parts(scratch, used) };
    let mut fields = [None; 12];
    for field in &mut fields {
        let [low, high, rest @ ..] = input else {
            return -1;
        };
        let len = u32::from(*low) | (u32::from(*high) << 16);
        input = rest;
        if len != u32::MAX {
            let Some((value, rest)) = input.split_at_checked(len as usize) else {
                return -1;
            };
            *field = Some(value);
            input = rest;
        }
    }
    if !input.is_empty() {
        return -1;
    }
    let result = cenc_list_id(fields, lat, lng);
    if result.len() > capacity {
        return -1;
    }
    unsafe { std::ptr::copy_nonoverlapping(result.as_ptr(), scratch, result.len()) };
    result.len() as isize
}

// The prefix holds the event ID length, so a report ID cannot collide with
// a different split of the same UTF-16 units. Store each key only once.
#[derive(Default)]
pub(crate) struct DetailHistory {
    seen: std::collections::HashSet<std::sync::Arc<[u16]>>,
    order: std::collections::VecDeque<std::sync::Arc<[u16]>>,
}

impl DetailHistory {
    pub(crate) fn contains(&self, key: &[u16]) -> bool {
        self.seen.contains(key)
    }

    pub(crate) fn add(&mut self, key: &[u16]) -> bool {
        if self.seen.contains(key) {
            return false;
        }
        let owned = std::sync::Arc::<[u16]>::from(key);
        self.seen.insert(owned.clone());
        self.order.push_back(owned);
        true
    }

    pub(crate) fn finish(&mut self) {
        // No eviction during the report callbacks, including reentrant stop.
        while self.order.len() > 1024 {
            if let Some(key) = self.order.pop_front() {
                self.seen.remove(&key);
            }
        }
    }
}

#[no_mangle]
pub extern "C" fn rq_wolfx_detail_open() -> *mut std::ffi::c_void {
    Box::into_raw(Box::<DetailHistory>::default()).cast()
}

/// # Safety
/// Consume the feed's handle once after all synchronous operations finish.
#[no_mangle]
pub unsafe extern "C" fn rq_wolfx_detail_close(handle: *mut std::ffi::c_void) {
    if !handle.is_null() {
        drop(unsafe { Box::from_raw(handle.cast::<DetailHistory>()) });
    }
}

/// # Safety
/// The feed owns `handle` exclusively. The borrowed key must be readable for
/// `len` UTF-16 units, except on finish where no key is read.
#[no_mangle]
pub unsafe extern "C" fn rq_wolfx_detail_history(
    handle: *mut std::ffi::c_void,
    key: *const u16,
    len: usize,
    action: u32,
    live: bool,
    previous: bool,
    lpgm: bool,
) -> i32 {
    let Some(history) = (unsafe { handle.cast::<DetailHistory>().as_mut() }) else {
        return -1;
    };
    if action == 2 {
        history.finish();
        return 0;
    }
    if key.is_null() || len < 2 || len > isize::MAX as usize / 2 {
        return -1;
    }
    let key = unsafe { std::slice::from_raw_parts(key, len) };
    match action {
        0 => {
            if live && !history.seen.contains(key) {
                2 // Convert and consider publication.
            } else if previous || lpgm {
                0 // Already cached, or no ordinary map observation to build.
            } else {
                1 // Convert for manual map use only.
            }
        }
        1 => i32::from(history.add(key)),
        _ => -1,
    }
}

#[no_mangle]
pub extern "C" fn rq_wolfx_detail_fresh(age_us: i64) -> bool {
    age_us < 10_000_000
}

#[no_mangle]
pub extern "C" fn rq_wolfx_detail_lpgm_current(age_us: i64, canceled: bool, max_lg: i64) -> bool {
    age_us <= 60_000_000 && (canceled || max_lg >= 1)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cenc_list_preserves_empty_aliases_raw_time_and_dart_rounding() {
        let units = |text: &str| text.encode_utf16().collect::<Vec<_>>();
        let alternate = units("\u{feff} X \u{3000}");
        let stamp = units(" s ");
        let location = units(" 震中 ");
        let magnitude = units(" 3.20 ");
        let checksum = units("  1 ");
        let mut fields = [None; 12];
        fields[1] = Some(alternate.as_slice());
        fields[4] = Some(&stamp);
        fields[7] = Some(&location);
        fields[9] = Some(&magnitude);
        fields[10] = Some(&checksum);
        assert_eq!(cenc_list_id(fields, 0.0, 0.0), units("X"));
        fields[0] = Some(&[]);
        assert_eq!(
            cenc_list_id(fields, -0.0, 1.0625),
            units("cenc_ s _-0.000_1.063")
        );
        assert_eq!(cenc_list_id(fields, 0.0, 0.0), units("cenc_ s _震中_M3.20"));
        fields[3] = Some(&[]);
        assert_eq!(cenc_list_id(fields, 0.0, 0.0), checksum);
    }

    #[test]
    fn detail_history_evicts_only_after_publication_in_insertion_order() {
        let mut history = DetailHistory::default();
        for i in 0..1025 {
            assert!(history.add(&[1, 0, i, 0]));
        }
        assert!(!history.add(&[1, 0, 0, 0]));
        history.finish();
        assert_eq!(history.seen.len(), 1024);
        assert!(history.add(&[1, 0, 0, 0]));
        assert!(!history.add(&[1, 0, 1, 0]));
        assert!(history.add(&[2, 0, 1, 0]));
        assert!(rq_wolfx_detail_lpgm_current(60_000_000, true, 0));
        assert!(!rq_wolfx_detail_lpgm_current(60_000_001, true, 0));
        assert!(!rq_wolfx_detail_lpgm_current(0, false, 0));
        assert!(rq_wolfx_detail_lpgm_current(-1, false, 1));
    }

    #[test]
    fn catalogue_shindo_filters_only_unknown_rows_and_preserves_other_text() {
        for (raw, location, expected) in [
            ("5強級", "熊本県", "5+"),
            ("6−", "熊本県", "6-"),
            (" 7級 ", "熊本県", " 7級 "),
            ("4", "\u{feff}調査中 ", ""),
            ("Unknown", "熊本県", ""),
            ("", "熊本県", ""),
        ] {
            let mut units: Vec<_> = raw.encode_utf16().collect();
            let split = units.len();
            units.extend(location.encode_utf16());
            let size = unsafe { rq_wolfx_jma_list_row(units.as_mut_ptr(), units.len(), split) };
            assert_eq!(
                String::from_utf16(&units[..size as usize]).unwrap(),
                expected
            );
        }
    }

    #[test]
    fn catalogue_review_does_not_trim_or_reclassify_other_types() {
        for (raw, expected) in [
            ("正式测定", 1),
            ("reviewed", 1),
            ("自动测定", 2),
            ("automatic", 0),
            (" reviewed ", 0),
            ("formal", 0),
        ] {
            let units: Vec<_> = raw.encode_utf16().collect();
            assert_eq!(
                unsafe { rq_wolfx_cenc_list_review(units.as_ptr(), units.len()) },
                expected
            );
        }
    }

    #[test]
    fn late_callbacks_and_duplicate_failures_do_not_own_the_retry_timer() {
        let first = rq_wolfx_transition(Connection::default(), START);
        let second = rq_wolfx_transition(first, START);
        assert!(!rq_wolfx_can_fail(second, first.generation));
        assert!(rq_wolfx_can_fail(second, second.generation));
        let reserved = rq_wolfx_transition(second, CLAIM_FAILURE);
        assert!(!rq_wolfx_can_fail(reserved, second.generation));
        let waiting = rq_wolfx_transition(reserved, HANDSHAKE_FAILED);
        assert!(rq_wolfx_current(waiting, second.generation));
        let stopped = rq_wolfx_transition(waiting, STOP);
        assert!(!rq_wolfx_current(stopped, second.generation));
        assert!(!rq_wolfx_current(stopped, stopped.generation));
        let resumed = rq_wolfx_transition(stopped, START);
        assert_eq!((resumed.retry.endpoint, resumed.retry.failures), (1, 0));
        assert!(rq_wolfx_can_fail(resumed, resumed.generation));
    }

    #[test]
    fn only_handshake_failure_rotates_and_recovery_keeps_endpoint() {
        let mut plan = rq_wolfx_retry_plan(0, 2, true, false);
        assert_eq!((plan.endpoint, plan.delay_seconds), (0, 3));
        for expected in [4, 5, 6, 7, 8, 9, 10, 10, 10] {
            plan = rq_wolfx_retry_plan(plan.failures, plan.endpoint, false, true);
            assert_eq!((plan.endpoint, plan.delay_seconds), (0, expected));
        }
        let failed = rq_wolfx_retry_plan(plan.failures, plan.endpoint, true, false);
        let reset = rq_wolfx_retry_plan(failed.failures, failed.endpoint, false, false);
        assert_eq!(
            (reset.endpoint, reset.failures, reset.delay_seconds),
            (1, 0, 0)
        );
    }
}
