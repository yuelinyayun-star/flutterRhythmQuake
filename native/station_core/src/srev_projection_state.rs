//! Post-HYP production SREV hold/peak/report policy, not detection or inversion.
use std::collections::{HashMap, HashSet};

#[path = "srev_legacy_dart_order.rs"]
mod srev_legacy_dart_order;

const HOLD_US: i64 = 10_000_000;
const SCRATCH: [f64; 30] = [
    -3.0, -2.5, -2.0, -1.5, -1.17, -0.84, -0.5, -0.17, 0.16, 0.5, 0.83, 1.16, 1.5, 1.83, 2.16, 2.5,
    2.83, 3.16, 3.5, 3.83, 4.16, 4.5, 4.75, 5.0, 5.25, 5.5, 5.75, 6.0, 6.25, 6.5,
];

fn convert(raw: f64) -> Option<f64> {
    if !raw.is_finite() {
        return None;
    }
    SCRATCH.into_iter().rev().find(|&level| raw >= level)
}

type MemberKey = (i64, i64, u32);

#[derive(Clone, Copy)]
struct Stamp {
    micros: i64,
    utc: bool,
}

#[derive(Clone, Copy)]
struct MemberObservation {
    first: Stamp,
    trigger_ms: i64,
    peak_at: Stamp,
    peak: f64,
    count: i64,
}

fn legacy_member_value(raw: Option<f64>, level: i64) -> f64 {
    raw.unwrap_or_else(|| {
        if level <= 0 {
            -3.0
        } else if level >= 20 {
            6.5
        } else {
            (level as f64 + 0.5 - 7.0) / 2.0
        }
    })
}

#[derive(Default)]
pub struct Projection {
    last_at: Option<i64>,
    active: HashMap<u32, Option<f64>>,
    held: HashMap<u32, (f64, i64)>,
    event_peaks: HashMap<(i64, i64), f64>,
    seen: HashSet<(i64, i64)>,
    members: HashMap<MemberKey, MemberObservation>,
    next_members: HashMap<MemberKey, MemberObservation>,
    lifecycle_active: Vec<(i64, i64)>,
    lifecycle_history_len: usize,
}

impl Projection {
    fn frame(&mut self, now: i64, rows: &[f64]) {
        if self.last_at.is_some_and(|p| now < p) {
            // Legacy rewind clears the per-station hold only.
            self.held.clear();
        }
        self.last_at = Some(now);
        self.active.clear();
        self.seen.clear();
        self.next_members.clear();
        self.held
            .retain(|_, (_, updated)| now.saturating_sub(*updated) <= HOLD_US);
        for row in rows.chunks_exact(4) {
            if row[3] == 0.0 {
                continue;
            } // inactive or realtime sample marked missing
            let ka = row[2];
            let raw = if row[1].is_finite() {
                Some(row[1])
            } else if ka >= 0.0 {
                Some(if ka == 0.0 {
                    -3.0
                } else if ka >= 20.0 {
                    6.5
                } else {
                    (ka + 0.5 - 7.0) / 2.0
                })
            } else {
                None
            };
            // Old map semantics: last participating row for a duplicate code wins.
            self.active.insert(row[0] as u32, raw);
        }
        for (&id, raw) in &self.active {
            let Some(v) = raw.and_then(convert) else {
                continue;
            };
            if self.held.get(&id).is_none_or(|(old, _)| v > *old) {
                self.held.insert(id, (v, now));
            }
        }
    }
    fn peak(&mut self, event: (i64, i64), multiple: bool, members: &[u32]) -> [f64; 2] {
        let lookup = |id| self.held.get(id).map(|row| row.0);
        let current = if multiple {
            members.iter().filter_map(lookup).reduce(f64::max)
        } else {
            self.active.keys().filter_map(lookup).reduce(f64::max)
        };
        self.seen.insert(event);
        if let Some(v) = current {
            if self.event_peaks.get(&event).is_none_or(|old| v > *old) {
                self.event_peaks.insert(event, v);
            }
        }
        [
            current.unwrap_or(f64::NAN),
            self.event_peaks.get(&event).copied().unwrap_or(f64::NAN),
        ]
    }
    fn observe_member(
        &mut self,
        key: MemberKey,
        at: Stamp,
        trigger_ms: i64,
        value: f64,
    ) -> MemberObservation {
        let previous = self.members.get(&key);
        let new_peak = previous.is_none_or(|old| value > old.peak);
        let next = MemberObservation {
            first: previous.map_or(at, |old| old.first),
            trigger_ms: if trigger_ms > 0 {
                trigger_ms
            } else {
                previous.map_or(0, |old| old.trigger_ms)
            },
            peak_at: if new_peak {
                at
            } else {
                previous.unwrap().peak_at
            },
            peak: if new_peak {
                value
            } else {
                previous.unwrap().peak
            },
            count: previous.map_or(1, |old| old.count.saturating_add(1)),
        };
        // All observations within one frame resolve against the prior frame.
        self.next_members.insert(key, next);
        next
    }
    fn end_frame(&mut self) {
        self.event_peaks
            .retain(|event, _| self.seen.contains(event));
        std::mem::swap(&mut self.members, &mut self.next_members);
    }
}

#[no_mangle]
pub extern "C" fn rq_srev_projection_hold_open_v1() -> *mut Projection {
    Box::into_raw(Box::new(Projection::default()))
}

#[no_mangle]
pub unsafe extern "C" fn rq_srev_projection_hold_drop_v1(owner: *mut Projection) {
    if !owner.is_null() {
        drop(unsafe { Box::from_raw(owner) });
    }
}

#[no_mangle]
pub unsafe extern "C" fn rq_srev_projection_hold_begin_v1(
    owner: *mut Projection,
    now: i64,
    input: *const f64,
    rows: usize,
) -> i32 {
    if rows > 100_000 || (rows != 0 && input.is_null()) {
        return 0;
    }
    let Some(owner) = (unsafe { owner.as_mut() }) else {
        return 0;
    };
    let flat = if rows == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(input, rows * 4) }
    };
    owner.frame(now, flat);
    1
}

#[no_mangle]
pub unsafe extern "C" fn rq_srev_projection_hold_peak_v1(
    owner: *mut Projection,
    start_ms: i64,
    slot: i64,
    multiple: i32,
    members: *const u32,
    count: usize,
    out: *mut f64,
) -> i32 {
    if count > 100_000 || out.is_null() || (count != 0 && members.is_null()) {
        return 0;
    }
    let Some(owner) = (unsafe { owner.as_mut() }) else {
        return 0;
    };
    let members = if count == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(members, count) }
    };
    let result = owner.peak((start_ms, slot), multiple != 0, members);
    unsafe { std::ptr::copy_nonoverlapping(result.as_ptr(), out, 2) };
    1
}

#[no_mangle]
pub unsafe extern "C" fn rq_srev_projection_hold_control_v1(owner: *mut Projection, op: i32) {
    if let Some(owner) = unsafe { owner.as_mut() } {
        if op == 0 {
            owner.end_frame();
        } else {
            *owner = Projection::default();
        }
    }
}

#[no_mangle]
pub extern "C" fn rq_srev_projection_report_v1(
    previous_report: i64,
    accepted: f64,
    observed: f64,
    previous_accepted: f64,
) -> i64 {
    if accepted.is_nan() {
        return previous_report;
    }
    let commit_now =
        accepted == observed && (previous_accepted.is_nan() || accepted > previous_accepted);
    if previous_report == 0 || commit_now {
        previous_report.saturating_add(1)
    } else {
        previous_report
    }
}

/// Complete one station observation projection for an active native SREV
/// member. The host supplies immutable station facts and receives DTO scalars.
#[no_mangle]
pub unsafe extern "C" fn rq_srev_projection_member_v1(
    owner: *mut Projection,
    start_ms: i64,
    slot: i64,
    station_id: u32,
    observed_us: i64,
    flags: i32,
    trigger_ms: i64,
    level: i64,
    detect: i64,
    raw_shindo: f64,
    times: *mut i64,
    values: *mut f64,
) -> i32 {
    if times.is_null() || values.is_null() {
        return 0;
    }
    let Some(owner) = (unsafe { owner.as_mut() }) else {
        return 0;
    };
    let observed = Stamp {
        micros: observed_us,
        utc: flags & 1 != 0,
    };
    let value = legacy_member_value((flags & 2 != 0).then_some(raw_shindo), level);
    let state = owner.observe_member((start_ms, slot, station_id), observed, trigger_ms, value);
    let timestamp_flags = i64::from(state.first.utc)
        | (i64::from(state.peak_at.utc) << 1)
        | (i64::from(observed.utc) << 2);
    let data = [
        state.first.micros,
        state.trigger_ms,
        state.peak_at.micros,
        observed_us,
        timestamp_flags,
        state.count,
        level,
        detect,
        i64::from(detect >= 6),
    ];
    unsafe {
        std::ptr::copy_nonoverlapping(data.as_ptr(), times, data.len());
        values.write(state.peak);
        values.add(1).write(value);
    }
    1
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn members_follow_prior_frame_not_same_frame_and_isolate_source_and_rewind() {
        let mut owner = Projection::default();
        let stamp = |micros, utc| Stamp { micros, utc };
        let a = (100, 1, 10);
        let b = (100, 2, 10);
        owner.frame(100, &[]);
        let p = owner.observe_member(a, stamp(100, true), 50, 2.0);
        assert_eq!(
            (p.first.micros, p.trigger_ms, p.peak, p.count),
            (100, 50, 2.0, 1)
        );
        let other = owner.observe_member(b, stamp(100, true), 0, 1.0);
        assert_eq!((other.trigger_ms, other.peak, other.count), (0, 1.0, 1));
        owner.end_frame();
        // A rewind does not reset still-present event members; it resets only
        // held magnitude station inputs elsewhere in the same owner.
        owner.frame(90, &[]);
        let updated = owner.observe_member(a, stamp(90, false), 75, 1.5);
        assert!(updated.first.utc && updated.peak_at.utc);
        assert_eq!(
            (
                updated.first.micros,
                updated.trigger_ms,
                updated.peak_at.micros,
                updated.count
            ),
            (100, 75, 100, 2)
        );
        // A duplicate station row in this same projection still uses the first frame.
        let duplicate = owner.observe_member(a, stamp(90, false), 0, 3.0);
        assert_eq!(
            (duplicate.trigger_ms, duplicate.peak, duplicate.count),
            (50, 3.0, 2)
        );
        assert!(!duplicate.peak_at.utc);
        owner.end_frame();
        owner.frame(101, &[]);
        let rejoined = owner.observe_member(b, stamp(101, true), 0, 0.0);
        assert_eq!((rejoined.first.micros, rejoined.count), (101, 1));
        assert!(legacy_member_value(Some(f64::NAN), 20).is_nan());
        assert_eq!(legacy_member_value(None, 13), 3.25);
    }

    #[test]
    fn hold_is_strictly_past_10s_does_not_renew_at_equal_and_keeps_event_peak() {
        let mut owner = Projection::default();
        let raw = |raw| [10.0, raw, 0.0, 1.0];
        let e = (10, 1);
        owner.frame(50, &raw(2.3));
        assert_eq!(owner.peak(e, false, &[]), [2.16, 2.16]);
        owner.end_frame();
        owner.frame(10_000_050, &raw(2.3));
        assert_eq!(owner.peak(e, false, &[]), [2.16, 2.16]);
        owner.end_frame();
        owner.frame(10_000_051, &raw(0.7));
        assert_eq!(owner.peak(e, false, &[]), [0.5, 2.16]);
        owner.end_frame();
        owner.frame(1, &raw(0.7)); // rewind removes held observations, but not an event kept alive
        assert_eq!(owner.peak(e, true, &[10]), [0.5, 2.16]);
        owner.end_frame();
        owner.frame(2, &raw(0.7));
        owner.end_frame(); // absent event releases its persistent peak
        owner.frame(3, &raw(0.7));
        assert_eq!(owner.peak(e, true, &[10]), [0.5, 0.5]);
    }

    #[test]
    fn merge_report_keeps_old_accepted_and_never_counts_a_stale_commit() {
        let r = rq_srev_projection_report_v1;
        assert_eq!(r(0, f64::NAN, 9.0, f64::NAN), 0);
        assert_eq!(r(0, 5.0, 9.0, f64::NAN), 1);
        assert_eq!(r(1, 5.0, 9.0, 5.0), 1);
        assert_eq!(r(1, 9.0, 9.0, 9.0), 1);
        assert_eq!(r(1, 9.0, 9.0, 5.0), 2);
        assert_eq!(r(2, 4.0, 9.0, 9.0), 2);
    }
}

// Presentation only: preserve the old Dart KA bands and per-event peak stage.
#[no_mangle]
pub extern "C" fn rq_srev_projection_stage_v1(level: i64, previous: i64) -> i64 {
    let rank = match level {
        ..=-1 => -1, 0..=7 => 0, 8..=9 => 1, 10..=11 => 2,
        12..=13 => 3, 14..=15 => 4, 16..=17 => 5, 18..=19 => 6, _ => 7,
    };
    let max = rank.max(previous);
    (max + 1) * 4 + if max >= 4 { 2 } else if max >= 1 { 1 } else { 0 }
}

fn rank_sources(rows: &[[i64; 2]], previous: Option<usize>) -> (Vec<usize>, Option<usize>) {
    let mut order: Vec<_> = (0..rows.len()).collect();
    srev_legacy_dart_order::sort_indices(&mut order, |a, b| rows[b].cmp(&rows[a]));
    let primary = match (previous, order.first().copied()) {
        (Some(old), Some(top)) if !matches!((rows[old][0], rows[top][0]), (0, 1)) => Some(old),
        (_, top) => top,
    };
    (order, primary)
}

#[no_mangle]
pub unsafe extern "C" fn rq_srev_projection_rank_v1(
    input: *const [i64; 2], count: usize, previous: i64, output: *mut i64,
) -> i32 {
    // Preserve the old ABI limit for compatibility clients.
    if count > 33 {
        return 0;
    }
    unsafe { rq_srev_projection_rank_v2(input, count, previous, output) }
}

#[no_mangle]
pub unsafe extern "C" fn rq_srev_projection_rank_v2(
    input: *const [i64; 2], count: usize, previous: i64, output: *mut i64,
) -> i32 {
    if count > isize::MAX as usize / std::mem::size_of::<[i64; 2]>()
        || input.is_null() || output.is_null()
    {
        return 0;
    }
    let rows = unsafe { std::slice::from_raw_parts(input, count) };
    let old = usize::try_from(previous).ok().filter(|&i| i < count);
    let (order, primary) = rank_sources(rows, old);
    unsafe { *output = primary.map_or(-1, |i| i as i64) };
    for (i, index) in order.into_iter().enumerate() {
        unsafe { *output.add(i + 1) = index as i64 };
    }
    1
}

#[cfg(test)]
#[test]
fn projection_legacy_rank_and_stage() {
    let rows = [[0, 0], [1, 7], [1, 7], [1, 9]];
    assert_eq!(rank_sources(&rows, Some(0)), (vec![3, 1, 2, 0], Some(3)));
    assert_eq!(rank_sources(&rows, Some(2)), (vec![3, 1, 2, 0], Some(2)));
    assert_eq!(rank_sources(&[[0, 0], [0, 0]], Some(1)), (vec![0, 1], Some(1)));
    assert_eq!(rank_sources(&[], None), (vec![], None));
    assert_eq!(rq_srev_projection_stage_v1(8, 4), 22);
    assert_eq!(rq_srev_projection_stage_v1(7, -1), 4);
}

impl Projection {
    fn lifecycle(&mut self, offered: &[(i64, i64)]) -> (Vec<bool>, Vec<bool>, usize) {
        let prior: HashSet<_> = self.lifecycle_active.iter().copied().collect();
        let mut seen = HashSet::new();
        let next: Vec<_> = offered.iter().copied().filter(|key| seen.insert(*key)).collect();
        // Old projection compares raw rows against the previous frame; two
        // identical new raw rows produce two opening intents, not one.
        let opened = offered.iter().map(|key| !prior.contains(key)).collect();
        let closed: Vec<_> = self.lifecycle_active.iter().map(|key| !seen.contains(key)).collect();
        self.lifecycle_active = next;
        let len = self.lifecycle_history_len + closed.iter().filter(|&&x| x).count();
        let trim = len.saturating_sub(100);
        self.lifecycle_history_len = len - trim;
        (opened, closed, trim)
    }
}

#[no_mangle]
pub unsafe extern "C" fn rq_srev_projection_lifecycle_v1(
    owner: *mut Projection, keys: *const i64, count: usize, prior: usize, output: *mut i64,
) -> i32 {
    if owner.is_null() || keys.is_null() || output.is_null() ||
        count > (isize::MAX as usize / (2 * std::mem::size_of::<i64>()))
    {
        return 0;
    }
    let owner = unsafe { &mut *owner };
    if prior != owner.lifecycle_active.len() {
        return 0;
    }
    let keys: Vec<_> = unsafe { std::slice::from_raw_parts(keys, count * 2) }
        .chunks_exact(2).map(|x| (x[0], x[1])).collect();
    let (opened, closed, trim) = owner.lifecycle(&keys);
    unsafe { *output = trim as i64 };
    for (i, flag) in opened.into_iter().chain(closed).enumerate() {
        unsafe { *output.add(i + 1) = i64::from(flag) };
    }
    1
}

#[cfg(test)]
#[test]
fn projection_ordered_event_lifecycle() {
    let mut state = Projection::default();
    assert_eq!(state.lifecycle(&[(0, 2), (0, 1), (0, 2)]), (vec![true; 3], vec![], 0));
    assert_eq!(state.lifecycle(&[(0, 1), (0, 2)]), (vec![false; 2], vec![false; 2], 0));
    state.lifecycle_history_len = 100;
    assert_eq!(state.lifecycle(&[]), (vec![], vec![true; 2], 2));
    assert_eq!(state.lifecycle_history_len, 100);
    assert_eq!(state.lifecycle(&[(0, 2)]), (vec![true], vec![], 0));
}

const MAGNITUDE_STATIONS: usize = 1748;
const MIN_STATION_KM: f64 = 20.0;

fn magnitude_stations() -> &'static [(f64, f64)] {
    static STATIONS: std::sync::OnceLock<Vec<(f64, f64)>> = std::sync::OnceLock::new();
    STATIONS.get_or_init(|| {
        // Same ordered Scratch dataset as the old generated Dart table.
        let detector = srev_detector::Detector::new();
        let lat = detector.list("d ten:y").expect("SREV latitude table");
        let lon = detector.list("d ten:x").expect("SREV longitude table");
        assert_eq!(lat.len(), MAGNITUDE_STATIONS);
        assert_eq!(lon.len(), MAGNITUDE_STATIONS);
        lat.iter().zip(lon).map(|(lat, lon)| (lat.num(), lon.num())).collect()
    })
}

fn calibrated_magnitude(lat: f64, lon: f64, input: f64, multiple: bool,
    stations: &[(f64, f64)]) -> Option<(usize, [f64; 7])> {
    if !lat.is_finite() || !lon.is_finite() || !input.is_finite() || stations.is_empty() {
        return None;
    }
    let lat_scaled = lat * 10.0;
    let lon_scaled = lon * 10.0;
    if !lat_scaled.is_finite() || !lon_scaled.is_finite() {
        return None;
    }
    // Dart round produces an int before division (including positive zero).
    let lat = (lat_scaled.round() as i64) as f64 / 10.0;
    let lon = (lon_scaled.round() as i64) as f64 / 10.0;
    let mut nearest = f64::INFINITY;
    let mut station_index = None;
    for (i, &(y, x)) in stations.iter().enumerate() {
        if !y.is_finite() || !x.is_finite() { continue; }
        let lat_term = (lat - y) * 111.2;
        let lon_term = 6371.0 * (lon - x) * (3.1416 / 180.0) *
            (((lat + y) / 2.0) * std::f64::consts::PI / 180.0).cos();
        let d = (lat_term * lat_term + lon_term * lon_term).sqrt();
        if d.is_finite() && d < nearest {
            nearest = d;
            station_index = Some(i);
        }
    }
    let station_index = station_index?;
    let clamped = nearest.max(MIN_STATION_KM);
    let processed = if multiple && input > 4.0 { (input - 4.0) / 2.0 + 5.0 } else { input };
    let distance_term = 1.73 * (clamped.ln() / std::f64::consts::LN_10);
    let legacy = (1.0 * processed - 0.94) + distance_term;
    let raised = 0.7016 * processed + 0.0903 + distance_term;
    let weight = (MIN_STATION_KM / clamped).min(1.0);
    let magnitude = legacy + weight * (raised - legacy);
    if !magnitude.is_finite() { return None; }
    Some((station_index, [
        if magnitude < 0.0 { 0.0 } else { magnitude }, lat, lon, nearest, clamped,
        processed, if legacy.is_sign_negative() { 0.0 } else { legacy },
    ]))
}

#[no_mangle]
pub unsafe extern "C" fn rq_srev_projection_magnitude_v1(
    lat: f64, lon: f64, intensity: f64, multiple: i32, out: *mut f64,
) -> i32 {
    if out.is_null() {
        return 0;
    }
    // The old Dart integer rounding throws for a finite coordinate whose
    // multiplication overflows. Propagate the same host error, not fallback.
    if lat.is_finite() && lon.is_finite() && intensity.is_finite() &&
        (!(lat * 10.0).is_finite() || !(lon * 10.0).is_finite()) {
        return -1;
    }
    let Some((index, result)) = calibrated_magnitude(lat, lon, intensity, multiple != 0, magnitude_stations()) else {
        return 0;
    };
    unsafe { std::ptr::copy_nonoverlapping(result.as_ptr(), out, result.len()) };
    index as i32 + 1
}

#[cfg(test)]
#[test]
fn projection_magnitude_preserves_legacy_edges() {
    let stations = [(f64::NAN, 0.0), (0.0, 0.0), (0.0, 0.0)];
    let (i, x) = calibrated_magnitude(-0.04, -0.04, 4.0, true, &stations).unwrap();
    assert_eq!(i, 1); // first equal, non-finite station skipped
    assert_eq!(x[1].to_bits(), 0); // int rounding drops signed zero
    assert_eq!(x[3], 0.0);
    assert_eq!(x[4], 20.0);
    assert_eq!(x[5], 4.0);
    assert!(calibrated_magnitude(0.0, 0.0, 4.00001, true, &stations).unwrap().1[5] > 5.0);
    assert_eq!(calibrated_magnitude(0.0, 0.0, -100.0, false, &stations).unwrap().1[0], 0.0);
    assert!(calibrated_magnitude(0.0, 0.0, f64::NAN, true, &stations).is_none());
    assert!(calibrated_magnitude(0.0, 0.0, 4.0, false, &[]).is_none());
    assert_eq!(magnitude_stations().len(), 1748);
}

fn detection_view(rows: &[[i64; 2]], primary: Option<usize>) -> (i64, i64, Vec<(usize, bool)>) {
    let (state, maximum) = primary.map_or((0, -1), |index| {
        let [estimated, max] = rows[index];
        (if max >= 4 { 3 } else if estimated == 0 { 1 } else { 2 }, max)
    });
    let publications = rows.iter().enumerate().filter_map(|(i, row)|
        (row[0] != 0).then_some((i, Some(i) == primary))
    ).collect();
    (state, maximum, publications)
}

#[no_mangle]
pub unsafe extern "C" fn rq_srev_projection_view_v1(
    rows: *const [i64; 2], count: usize, primary: i64, out: *mut i64,
) -> i32 {
    if out.is_null() || rows.is_null() || count > (isize::MAX as usize / 16 - 2) {
        return 0;
    }
    let primary = match primary {
        -1 => None,
        positive if positive >= 0 && (positive as u64) < count as u64 => Some(positive as usize),
        _ => return 0,
    };
    let rows = unsafe { std::slice::from_raw_parts(rows, count) };
    let (state, maximum, publications) = detection_view(rows, primary);
    unsafe {
        *out = state;
        *out.add(1) = maximum;
        *out.add(2) = publications.len() as i64;
        for (i, (index, selected)) in publications.into_iter().enumerate() {
            *out.add(3 + i * 2) = index as i64;
            *out.add(4 + i * 2) = i64::from(selected);
        }
    }
    1
}

#[cfg(test)]
#[test]
fn projection_detection_view_keeps_stage_priority_and_order() {
    assert_eq!(detection_view(&[], None), (0, -1, vec![]));
    let rows = [[1, 0], [0, 0], [1, 4], [0, 4], [1, -1]];
    assert_eq!(detection_view(&rows, Some(0)), (2, 0, vec![(0, true), (2, false), (4, false)]));
    assert_eq!(detection_view(&rows, Some(1)), (1, 0, vec![(0, false), (2, false), (4, false)]));
    assert_eq!(detection_view(&rows, Some(2)), (3, 4, vec![(0, false), (2, true), (4, false)]));
    assert_eq!(detection_view(&rows, Some(3)), (3, 4, vec![(0, false), (2, false), (4, false)]));
    assert_eq!(detection_view(&rows, Some(4)), (2, -1, vec![(0, false), (2, false), (4, true)]));
}
