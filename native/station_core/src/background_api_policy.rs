const REGIONS: u32 = 0b111;
const RETRYING: u32 = 1 << 3;
const UNKNOWN_READY_MS: u32 = 15_001;

#[derive(Clone, Copy)]
struct Candidate {
    regions: u32,
    feeds: u32,
    ready_ms: u32,
}

impl Candidate {
    fn usable_regions(self) -> u32 {
        if self.regions & RETRYING == 0 {
            self.regions & REGIONS
        } else {
            0
        }
    }
}

fn select(rows: &[Candidate]) -> u32 {
    if !rows.iter().any(|row| row.regions & REGIONS != 0) {
        // A single supplementary EEW API is useful when no configured API
        // covers the priority regions. Catalog-only sources have no feeds.
        return rows
            .iter()
            .enumerate()
            .filter(|(_, row)| row.feeds != 0)
            .max_by_key(|(index, row)| {
                (
                    row.regions & RETRYING == 0,
                    row.feeds.count_ones(),
                    std::cmp::Reverse(row.ready_ms.min(UNKNOWN_READY_MS)),
                    std::cmp::Reverse(*index),
                )
            })
            .map_or(0, |(index, _)| 1 << index);
    }
    let mut best_score = None;
    let mut best_mask = 0;
    for (i, &first) in rows.iter().enumerate() {
        let first_regions = first.regions & REGIONS;
        if first_regions == 0 {
            continue;
        }
        for j in i..rows.len() {
            let second = (i != j).then(|| rows[j]);
            if second.is_some_and(|row| row.regions & REGIONS == 0) {
                continue;
            }
            let first_usable = first.usable_regions();
            let second_usable = second.map_or(0, Candidate::usable_regions);
            let coverage = first_usable | second_usable;
            let usable_feeds = if first_usable == 0 { 0 } else { first.feeds }
                | second
                    .filter(|_| second_usable != 0)
                    .map_or(0, |row| row.feeds);
            let ready_ms = first.ready_ms.min(UNKNOWN_READY_MS)
                + second.map_or(0, |row| row.ready_ms.min(UNKNOWN_READY_MS));
            let score = (
                (first_usable | second_usable).count_ones(),
                coverage.count_ones(),
                (first_usable & second_usable).count_ones(),
                usable_feeds.count_ones(),
                second.is_none(),
                std::cmp::Reverse(ready_ms),
            );
            if best_score.is_none_or(|best| score > best) {
                best_score = Some(score);
                best_mask = (1 << i) | (1 << j);
            }
        }
    }
    best_mask
}

/// `rows` is `count * 3` aligned words: region/retry mask, feed mask, readiness
/// in milliseconds (u32::MAX when unavailable). No pointer is retained.
#[no_mangle]
pub unsafe extern "C" fn rq_background_api_select(rows: *const u32, count: usize) -> u32 {
    if rows.is_null() || count == 0 || count > u32::BITS as usize {
        return 0;
    }
    let rows = unsafe { std::slice::from_raw_parts(rows, count * 3) };
    let candidates: Vec<_> = rows
        .chunks_exact(3)
        .map(|row| Candidate {
            regions: row[0],
            feeds: row[1],
            ready_ms: row[2],
        })
        .collect();
    select(&candidates)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn api(regions: u32, feeds: u32, ready_ms: u32) -> Candidate {
        Candidate {
            regions,
            feeds,
            ready_ms,
        }
    }

    #[test]
    fn chooses_joint_priority_coverage_before_speed_and_supplementary_feeds() {
        assert_eq!(
            select(&[api(1, 1, 10), api(6, 6, 900), api(0, 8, 1)]),
            0b011
        );
        assert_eq!(select(&[api(7, 7, 10), api(0, 8, 1)]), 0b001);
        assert_eq!(select(&[api(0, 0, 1)]), 0);
        assert_eq!(select(&[api(0, 8, 1), api(0, 24, 3), api(0, 0, 1)]), 0b010);
    }

    #[test]
    fn prefers_feed_breadth_then_observed_latency_at_equal_coverage() {
        assert_eq!(
            select(&[api(7, 15, 500), api(7, 7, u32::MAX), api(7, 7, 20)]),
            0b101
        );
        assert_eq!(
            select(&[api(7, 7, 5), api(7, 7, 10), api(7, 15, 500)]),
            0b101
        );
    }

    #[test]
    fn replaces_an_unusable_api_but_keeps_retrying_unique_coverage() {
        let failed_full = api(7 | RETRYING, 7, 5);
        let healthy_full = api(7, 7, 500);
        let healthy_partial = api(1, 1, 50);
        assert_eq!(select(&[failed_full, healthy_full]), 0b10);
        assert_eq!(select(&[failed_full, healthy_partial]), 0b10);
        assert_eq!(select(&[failed_full]), 0b1);
    }
}

/// Reload policy receives only changed preference key names. Values stay in
/// the platform preferences host; the Dart equality semantics are unchanged.
fn reload_mask(keys: &[String]) -> u32 {
    keys.iter().fold(0, |mask, key| {
        mask | match key.as_str() {
            "nied_data_source" | "api_source_nied_monitor_enabled" => 1,
            "kma_data_source" | "api_source_kma_pews_enabled" => 2,
            "snet_data_source" | "api_source_snet_enabled" => 4,
            "trem_station_enabled" => 8,
            "api_source_wolfx_seisjs_enabled" => 16,
            "api_source_palert_enabled" => 32,
            "background_station_nied_enabled"
            | "background_station_kma_enabled"
            | "background_station_snet_enabled"
            | "background_station_trem_enabled"
            | "background_station_seisjs_enabled"
            | "background_station_palert_enabled"
            | "background_station_lpgm_enabled"
            | "background_station_fdsn_enabled"
            | "background_station_fssn_enabled"
            | "background_api_automatic"
            | "background_api_manual_selection"
            | "mobile_weather_map_layers_v1"
            | "mobile_weather_map_station_mode"
            | "wauth_user_info"
            | "unified_eew_history"
            | "map_preferred_view_mode"
            | "cma_weather_anchor_lat"
            | "cma_weather_anchor_lng"
            | "cma_weather_station_id"
            | "cma_weather_station_name"
            | "cma_weather_station_lat"
            | "cma_weather_station_lng"
            | "seen_usgs_info_body_keys"
            | "seen_emsc_info_body_keys"
            | "seen_cwa_info_body_keys"
            | "seen_no_update_info_events"
            | "background_seen_unified_info_events"
            | "background_accepted_eew_report_nums"
            | "jian_retry_after_ms" => 0,
            _ => 64,
        }
    })
}

/// The caller supplies a UTF-8 JSON array of changed preference key names.
/// Bad input conservatively requests the established full reload.
#[no_mangle]
pub unsafe extern "C" fn rq_background_source_reload_mask(input: *const u8, len: usize) -> u32 {
    if input.is_null() || len == 0 || len > 1024 * 1024 {
        return 64;
    }
    let bytes = unsafe { std::slice::from_raw_parts(input, len) };
    serde_json::from_slice::<Vec<String>>(bytes).map_or(64, |keys| reload_mask(&keys))
}

fn reload_values_equal(left: &serde_json::Value, right: &serde_json::Value) -> bool {
    use serde_json::Value;
    if left.is_null() || right.is_null() {
        return left.is_null() && right.is_null();
    }
    let (Some(l), Some(r)) = (left.as_array(), right.as_array()) else {
        return false;
    };
    let (Some(lt), Some(rt), Some(lv), Some(rv)) = (
        l.first().and_then(Value::as_str),
        r.first().and_then(Value::as_str),
        l.get(1),
        r.get(1),
    ) else {
        return false;
    };
    fn double(v: &Value) -> Option<f64> {
        match v.as_str()? {
            "Infinity" => Some(f64::INFINITY),
            "-Infinity" => Some(f64::NEG_INFINITY),
            v => v.parse().ok(),
        }
    }
    fn int_double(i: &Value, d: &Value) -> bool {
        match (i.as_i64(), double(d)) {
            (Some(i), Some(d)) => (i as f64) == d,
            _ => false,
        }
    }
    match (lt, rt) {
        ("i", "d") => int_double(lv, rv),
        ("d", "i") => int_double(rv, lv),
        ("d", "d") => matches!((double(lv), double(rv)), (Some(a), Some(b)) if a == b),
        ("l", "l") => matches!((lv.as_array(), rv.as_array()), (Some(a), Some(b))
            if a.len() == b.len() && a.iter().zip(b).all(|(a, b)| reload_values_equal(a, b))),
        ("i", "i") | ("b", "b") | ("s", "s") => lv == rv,
        _ => false,
    }
}

/// The caller owns the JSON buffer for this synchronous comparison. The
/// snapshots are not retained or logged; the result is only a decision mask.
#[no_mangle]
pub unsafe extern "C" fn rq_background_source_reload_snapshots(
    input: *const u8,
    len: usize,
) -> u32 {
    use serde_json::Value;
    if input.is_null() || len == 0 {
        return u32::MAX;
    }
    let bytes = unsafe { std::slice::from_raw_parts(input, len) };
    let Ok([before, after]) = serde_json::from_slice::<[serde_json::Map<String, Value>; 2]>(bytes)
    else {
        return u32::MAX;
    };
    before.keys().chain(after.keys()).fold(0, |mask, key| {
        let classification = reload_mask(std::slice::from_ref(key));
        if classification == 0 || (mask & classification) != 0 {
            return mask;
        }
        let a = before.get(key).unwrap_or(&Value::Null);
        let b = after.get(key).unwrap_or(&Value::Null);
        if reload_values_equal(a, b) {
            mask
        } else {
            mask | classification
        }
    })
}

/// Ordered start commands for the three edition-specific background sources.
/// Each nonzero two-bit field is a command (global=1, Jian=2, China=3).
#[no_mangle]
pub extern "C" fn rq_background_edition_start_plan(edition: u32, enabled: u32) -> u32 {
    let eligible = (edition & 1) | if edition & 2 != 0 { 6 } else { 0 };
    let mut plan = 0;
    let mut shift = 0;
    for index in 0..3 {
        if eligible & enabled & (1 << index) != 0 {
            plan |= (index + 1) << shift;
            shift += 2;
        }
    }
    plan
}

/// Decide whether a registered source should auto-start and how it is staged.
#[no_mangle]
pub extern "C" fn rq_background_start_step(flags: u32, slot: usize, stagger_zero: u32) -> u32 {
    if flags & 3 != 3 {
        0
    } else if slot == 0 || stagger_zero != 0 {
        1
    } else {
        2
    }
}

#[no_mangle]
pub extern "C" fn rq_background_start_delay_ms(slot: i64, stagger_ms: i64) -> i64 {
    slot.wrapping_mul(stagger_ms)
}

/// A delayed/reentrant start is accepted only for the current running
/// generation and a still registered, enabled source which has not started.
#[no_mangle]
pub extern "C" fn rq_background_start_admit(facts: u32) -> u32 {
    u32::from(facts & 31 == 31)
}

#[path = "background_action_clock.rs"]
mod background_action_clock;

/// One deadline owner for all staggered starts in a background session.
pub struct BackgroundStartClock {
    tx: std::sync::mpsc::Sender<StartClockCommand>,
    worker: std::thread::JoinHandle<()>,
}

enum StartClockCommand {
    Schedule(u64, std::time::Instant),
    Cancel(u64),
    Stop,
}

#[no_mangle]
pub extern "C" fn rq_background_start_clock_create(
    callback: Option<extern "C" fn(u64)>,
) -> *mut BackgroundStartClock {
    use std::collections::BTreeSet;
    use std::sync::mpsc::{self, RecvTimeoutError};
    use std::time::Instant;
    let Some(callback) = callback else {
        return std::ptr::null_mut();
    };
    let (tx, rx) = mpsc::channel();
    let worker = std::thread::Builder::new()
        .name("background-start-clock".into())
        .spawn(move || {
            let mut queue = BTreeSet::<(Instant, u64)>::new();
            loop {
                let command = match queue.first().copied() {
                    Some((deadline, id)) => {
                        match rx.recv_timeout(deadline.saturating_duration_since(Instant::now())) {
                            Ok(command) => command,
                            Err(RecvTimeoutError::Timeout) => {
                                queue.remove(&(deadline, id));
                                callback(id);
                                continue;
                            }
                            Err(RecvTimeoutError::Disconnected) => break,
                        }
                    }
                    None => match rx.recv() {
                        Ok(command) => command,
                        Err(_) => break,
                    },
                };
                match command {
                    StartClockCommand::Schedule(id, deadline) => {
                        queue.insert((deadline, id));
                    }
                    StartClockCommand::Cancel(id) => {
                        queue.retain(|&(_, token)| token != id);
                    }
                    StartClockCommand::Stop => break,
                }
            }
        });
    match worker {
        Ok(worker) => Box::into_raw(Box::new(BackgroundStartClock { tx, worker })),
        Err(_) => std::ptr::null_mut(),
    }
}

#[no_mangle]
pub unsafe extern "C" fn rq_background_start_clock_schedule(
    clock: *mut BackgroundStartClock,
    id: u64,
    delay_ms: i64,
) -> u32 {
    use std::time::{Duration, Instant};
    let Some(clock) = (unsafe { clock.as_ref() }) else {
        return 0;
    };
    let Some(deadline) = Instant::now().checked_add(Duration::from_millis(delay_ms.max(0) as u64))
    else {
        return 0;
    };
    u32::from(
        clock
            .tx
            .send(StartClockCommand::Schedule(id, deadline))
            .is_ok(),
    )
}

const BACKGROUND_SOURCE_RETRY_DELAY_MS: i64 = 30_000;

#[no_mangle]
pub unsafe extern "C" fn rq_background_start_clock_schedule_source_retry(
    clock: *mut BackgroundStartClock,
    id: u64,
) -> u32 {
    // Same ownership and pointer validity as the startup clock scheduling ABI.
    unsafe { rq_background_start_clock_schedule(clock, id, BACKGROUND_SOURCE_RETRY_DELAY_MS) }
}

const BACKGROUND_RELOAD_DEBOUNCE_MS: i64 = 50;

#[no_mangle]
pub unsafe extern "C" fn rq_background_start_clock_debounce_reload(
    clock: *mut BackgroundStartClock,
    id: u64,
    pending_force: u8,
    requested_force: u8,
) -> u32 {
    // Same ownership and pointer validity as the startup clock scheduling ABI.
    if unsafe { rq_background_start_clock_schedule(clock, id, BACKGROUND_RELOAD_DEBOUNCE_MS) } == 0 {
        return 0;
    }
    if pending_force != 0 || requested_force != 0 { 2 } else { 1 }
}

#[no_mangle]
pub unsafe extern "C" fn rq_background_start_clock_cancel(
    clock: *mut BackgroundStartClock,
    id: u64,
) {
    if let Some(clock) = unsafe { clock.as_ref() } {
        let _ = clock.tx.send(StartClockCommand::Cancel(id));
    }
}

#[no_mangle]
pub unsafe extern "C" fn rq_background_start_clock_close(clock: *mut BackgroundStartClock) {
    if !clock.is_null() {
        let clock = unsafe { Box::from_raw(clock) };
        let _ = clock.tx.send(StartClockCommand::Stop);
        let _ = clock.worker.join();
    }
}

#[derive(Default)]
pub struct NtpClockAnchor {
    offset_ms: i64,
    sample: Option<(i64, bool)>,
    synced: bool,
    retry_due: Option<i64>,
    period_due: Option<i64>,
}

const NTP_UNSET: i64 = i64::MIN;
const NTP_MAX_AGE_US: i64 = 6 * 60 * 60 * 1_000_000;

pub(crate) fn ntp_sample_is_usable(now_us: i64, sample_us: i64) -> bool {
    i128::from(now_us) - i128::from(sample_us) <= i128::from(NTP_MAX_AGE_US)
}

#[no_mangle]
pub extern "C" fn rq_ntp_clock_create() -> *mut NtpClockAnchor {
    Box::into_raw(Box::<NtpClockAnchor>::default())
}

#[no_mangle]
pub unsafe extern "C" fn rq_ntp_clock_close(anchor: *mut NtpClockAnchor) {
    if !anchor.is_null() {
        drop(unsafe { Box::from_raw(anchor) });
    }
}

#[no_mangle]
pub unsafe extern "C" fn rq_ntp_clock_update(
    anchor: *mut NtpClockAnchor,
    mode: u8,
    offset_ms: i64,
    sample_us: i64,
    utc: u8,
    synced: u8,
) {
    if let Some(anchor) = unsafe { anchor.as_mut() } {
        match mode {
            0 => {
                anchor.offset_ms = offset_ms;
                anchor.sample = (sample_us != NTP_UNSET).then_some((sample_us, utc != 0));
                anchor.synced = synced != 0;
            }
            1 => {
                anchor.offset_ms = offset_ms;
                anchor.sample = Some((sample_us, utc != 0));
                anchor.synced = true;
            }
            2 => anchor.synced = false,
            _ => (),
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn rq_ntp_clock_read(
    anchor: *const NtpClockAnchor,
    field: u8,
    now_us: i64,
) -> i64 {
    let Some(anchor) = (unsafe { anchor.as_ref() }) else {
        return NTP_UNSET;
    };
    let usable = || {
        anchor.sample.is_some_and(|(sample, _)| ntp_sample_is_usable(now_us, sample))
    };
    match field {
        0 => anchor.offset_ms,
        1 => anchor.sample.map_or(NTP_UNSET, |(sample, _)| sample),
        2 => i64::from(anchor.sample.is_some_and(|(_, utc)| utc)),
        3 if !usable() => 0,
        3 if anchor.synced => 1,
        3 => 2,
        4 if usable() => anchor.offset_ms,
        4 => 0,
        _ => NTP_UNSET,
    }
}

const NTP_RETRY_US: i64 = 30_000_000;
const NTP_PERIOD_US: i64 = 3_600_000_000;

#[no_mangle]
pub unsafe extern "C" fn rq_ntp_clock_schedule(
    anchor: *mut NtpClockAnchor,
    op: u8,
    now_us: i64,
) -> i64 {
    let Some(anchor) = (unsafe { anchor.as_mut() }) else {
        return NTP_UNSET;
    };
    match op {
        // One host wake at the next due instant, never at each time sample.
        0 => match (anchor.retry_due, anchor.period_due) {
            (None, None) => NTP_UNSET,
            (Some(due), None) | (None, Some(due)) => due,
            (Some(retry), Some(period)) => retry.min(period),
        },
        1 => {
            anchor.retry_due = None;
            0
        }
        2 => {
            if anchor.retry_due.is_none() {
                anchor.retry_due = Some(now_us.saturating_add(NTP_RETRY_US));
            }
            0
        }
        3 => {
            if anchor.period_due.is_none() {
                anchor.period_due = Some(now_us.saturating_add(NTP_PERIOD_US));
            }
            0
        }
        4 => {
            let retry = anchor.retry_due.filter(|&due| due <= now_us);
            let period = anchor.period_due.filter(|&due| due <= now_us);
            if let Some(period) = period.filter(|&due| retry.is_none_or(|retry| due <= retry)) {
                // Preserve the original periodic phase, skipping ticks missed
                // while the owning isolate was unable to accept callbacks.
                let since = now_us.saturating_sub(period);
                anchor.period_due =
                    Some(now_us.saturating_add(NTP_PERIOD_US - since % NTP_PERIOD_US));
                1
            } else if retry.is_some() {
                anchor.retry_due = None;
                2
            } else {
                0
            }
        }
        5 => i64::from(anchor.period_due.is_some()),
        _ => NTP_UNSET,
    }
}

const NTP_SERVERS: [&[u8]; 4] = [
    b"pool.ntp.org\0",
    b"ntp.aliyun.com\0",
    b"time.apple.com\0",
    b"time.windows.com\0",
];

// Low nibbles: 1 is the caller-provided host, 2-5 are built-ins, 0 ends.
// High word: UDP timeout in milliseconds. The caller's string stays in Dart;
// using exact UTF-16 here preserves Dart String equality, without DNS folding.
#[no_mangle]
pub unsafe extern "C" fn rq_ntp_server_plan(requested: *const u16, length: usize) -> u64 {
    let mut plan = (5_000u64 << 32) | 1;
    let mut shift = 4;
    for (index, name) in NTP_SERVERS.iter().enumerate() {
        let duplicate = length == name.len() - 1
            && !requested.is_null()
            && unsafe { std::slice::from_raw_parts(requested, length) }
                .iter()
                .copied()
                .eq(name[..name.len() - 1].iter().copied().map(u16::from));
        if !duplicate {
            plan |= (index as u64 + 2) << shift;
            shift += 4;
        }
    }
    plan
}

#[no_mangle]
pub extern "C" fn rq_ntp_server_label(id: u8) -> *const u8 {
    NTP_SERVERS
        .get(usize::from(id).wrapping_sub(2))
        .map_or(std::ptr::null(), |name| name.as_ptr())
}

const NTP_PACKET_BYTES: usize = 48;
const NTP_EPOCH_SECONDS: f64 = 2_208_988_800.0;

#[no_mangle]
pub unsafe extern "C" fn rq_ntp_packet_request(
    unix_ms: i64,
    legacy_extra_byte: u8,
    output: *mut u8,
    length: usize,
) -> u8 {
    if output.is_null() || length != NTP_PACKET_BYTES {
        return 0;
    }
    let packet = unsafe { std::slice::from_raw_parts_mut(output, length) };
    packet.fill(0);
    packet[0] = 0x1b; // NTP v3 unicast client.
    // On the old wire this extra byte landed in the root-delay field,
    // outside the transmit timestamp. Do not change that during migration.
    packet[7] = legacy_extra_byte;
    let mut seconds = unix_ms as f64 / 1_000.0 + NTP_EPOCH_SECONDS;
    // Big-endian fixed point. Keep the previous byte-by-byte rounding;
    // the old encoder did not implement NTP era unfolding.
    let mut weight = 16_777_216.0;
    for byte in &mut packet[40..48] {
        let digit = (seconds / weight).trunc() as i64;
        *byte = digit as u8;
        let contribution = if digit & 0x80 != 0 {
            digit & 0xff
        } else {
            digit
        };
        seconds -= contribution as f64 * weight;
        weight /= 256.0;
    }
    1
}

fn ntp_timestamp(bytes: &[u8]) -> f64 {
    let mut weight = 16_777_216.0;
    let mut value = 0.0;
    for &byte in bytes {
        value += f64::from(byte) * weight;
        weight /= 256.0;
    }
    value
}

#[no_mangle]
pub unsafe extern "C" fn rq_ntp_packet_offset(
    packet: *const u8,
    length: usize,
    unix_received_ms: i64,
    offset_ms: *mut i64,
) -> u8 {
    if packet.is_null() || length < NTP_PACKET_BYTES || offset_ms.is_null() {
        return 0;
    }
    // Only the fixed prefix is interpreted by the previous transport.
    let bytes = unsafe { std::slice::from_raw_parts(packet, NTP_PACKET_BYTES) };
    let originate = ntp_timestamp(&bytes[24..32]);
    let receive = ntp_timestamp(&bytes[32..40]);
    let transmit = ntp_timestamp(&bytes[40..48]);
    let destination = unix_received_ms as f64 / 1_000.0 + NTP_EPOCH_SECONDS;
    let offset = ((receive - originate) + (transmit - destination)) / 2.0;
    unsafe { *offset_ms = (offset * 1_000.0).trunc() as i64 };
    1
}

const BACKGROUND_STATION_COUNT: u8 = 9;

// Station IDs are 1..9 in enum wire order; 0 terminates a packed list.
// Keep the previous order for resumed feeds, then enum order for newly
// paused feeds, as the two original ordered Set differences did.
#[no_mangle]
pub extern "C" fn rq_background_station_visibility(
    previous_order: u64,
    retained: u16,
    visible: u8,
) -> u64 {
    const MASK: u16 = (1 << BACKGROUND_STATION_COUNT) - 1;
    let next = if visible != 0 { 0 } else { !retained & MASK };
    let mut previous = 0u16;
    let mut changed = 0u64;
    let mut out = 0;
    for slot in 0..BACKGROUND_STATION_COUNT {
        let id = ((previous_order >> (slot * 4)) & 0xf) as u8;
        if id == 0 {
            break;
        }
        if id > BACKGROUND_STATION_COUNT || (previous & (1 << (id - 1))) != 0 {
            return u64::MAX;
        }
        let bit = 1 << (id - 1);
        previous |= bit;
        if (next & bit) == 0 {
            changed |= u64::from(id) << out;
            out += 4;
        }
    }
    for id in 1..=BACKGROUND_STATION_COUNT {
        let bit = 1 << (id - 1);
        if (next & !previous & bit) != 0 {
            changed |= u64::from(id) << out;
            out += 4;
        }
    }
    (u64::from(next) << 40) | changed
}
