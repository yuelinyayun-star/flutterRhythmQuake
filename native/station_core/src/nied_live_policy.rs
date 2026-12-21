//! Ordinary NIED wake cadence and fetch ordering; no network or archive I/O.
const SEC: i64 = 1_000_000;
const ABSENT: i64 = i64::MIN;

#[no_mangle]
pub extern "C" fn rq_nied_live_wait_us(elapsed: i64) -> i64 {
    ((SEC - elapsed.max(0) % SEC + 999) / 1000) * 1000
}

fn candidates(latest: i64, projected: i64, previous: i64) -> Vec<i64> {
    let target = latest.max(projected);
    let mut result = Vec::with_capacity(42);
    if previous != ABSENT {
        if latest - previous > 10 * SEC {
            result.push(latest);
        } else {
            let end = if latest > previous { latest } else { target };
            for i in 1..=30 {
                let next = previous + i * SEC;
                if next > end {
                    break;
                }
                result.push(next);
            }
        }
        return result;
    }
    result.push(latest);
    let ahead = ((target - latest) / SEC).min(12);
    for i in (1..=ahead).rev() {
        result.push(latest + i * SEC);
    }
    for i in 1..30 {
        result.push(latest - i * SEC);
    }
    result
}

/// Caller provides 43 elements. Dart supplies valid DateTime µs or ABSENT;
/// using its supported interval also prevents arithmetic overflow via FFI.
#[no_mangle]
pub unsafe extern "C" fn rq_nied_live_candidate_times_v1(
    latest: i64,
    projected: i64,
    previous: i64,
    out: *mut i64,
) -> i32 {
    const LIMIT: i64 = 8_640_000_000_000_000_000;
    let valid = |v| (-LIMIT..=LIMIT).contains(&v);
    // Dart's entire supported range can span more than i64::MAX.
    if out.is_null()
        || !valid(latest)
        || [projected, previous].iter().any(|&v| {
            v != ABSENT
                && (!valid(v) || latest.checked_sub(v).is_none() || v.checked_sub(latest).is_none())
        })
    {
        return -1;
    }
    let result = candidates(latest, projected, previous);
    // SAFETY: caller owns a valid nonoverlapping output buffer.
    unsafe {
        out.write(i64::from(
            previous == ABSENT || latest - previous > 10 * SEC,
        ));
        std::ptr::copy_nonoverlapping(result.as_ptr(), out.add(1), result.len());
    };
    result.len() as i32
}

/// Live request coordination after civil-time normalization. Outputs for plan
/// are count in the low byte and concurrent fetch with ordered consumption in
/// bit 8. The I/O host must still fence the run around every await.
#[no_mangle]
pub extern "C" fn rq_nied_live_coordination_v1(
    op: i32,
    flags: i32,
    first: i64,
    second: i64,
    third: i64,
) -> i32 {
    match op {
        0 => {
            let count = flags.clamp(0, 3);
            let forward = count >= 2 && second > first && (count < 3 || third > second);
            count | if forward { 0x100 } else { 0 }
        }
        1 => {
            // Another success or an empty/no-attempt plan leaves recovery alone.
            // Failed replay is handled separately by its original path.
            let attempted = flags & 1 != 0;
            let fetched = flags & 2 != 0;
            let previous = flags & 4 != 0;
            if attempted && !fetched {
                if previous {
                    2
                } else {
                    1
                }
            } else {
                0
            }
        }
        2 => {
            let recovering = flags & 1 != 0;
            let anchor = flags & 2 != 0;
            let prior_refresh = flags & 4 != 0;
            if recovering {
                if prior_refresh && first < 3 * SEC {
                    0
                } else {
                    3
                }
            } else if !anchor {
                1 // no anchor: wait for metadata; caller may use corrected clock fallback
            } else if !prior_refresh || first >= 15 * SEC {
                2 // existing anchor: refresh in background without interrupting GIFs
            } else {
                0
            }
        }
        _ => -1,
    }
}

#[derive(Default)]
struct LiveHealth {
    recovering: bool,
    progress_us: Option<i64>,
    anchor_us: Option<i64>,
    anchor_monotonic_us: i64,
    metadata_refresh_us: Option<i64>,
    delay_ms: i64,
}

impl LiveHealth {
    fn command(&mut self, op: i32, now: i64, value: i64, flag: i32) -> i64 {
        match op {
            0 => {
                self.recovering = false;
                self.progress_us = Some(now);
                self.anchor_us = None;
                self.metadata_refresh_us = None;
                if flag != 0 {
                    self.delay_ms = 0;
                }
                0
            }
            1 => i64::from(self.recovering),
            2 => i64::from(
                !self.recovering
                    && self
                        .progress_us
                        .is_some_and(|previous| now.saturating_sub(previous) >= 3 * SEC),
            ),
            3 if !self.recovering => {
                self.recovering = true;
                self.metadata_refresh_us = None;
                1
            }
            4 => {
                self.recovering = false;
                self.progress_us = Some(now);
                0
            }
            5 => self.delay_ms,
            6 => {
                self.delay_ms = (self.delay_ms + 100).min(5000);
                self.delay_ms
            }
            7 => {
                self.delay_ms = (self.delay_ms - 100).max(0);
                self.delay_ms
            }
            8 => {
                self.delay_ms = 0;
                0
            }
            9 => self.anchor_us.unwrap_or(ABSENT),
            10 => {
                if flag != 0 || self.anchor_us.is_none_or(|prev| value > prev) {
                    self.anchor_us = Some(value);
                    self.anchor_monotonic_us = now;
                }
                0
            }
            11 => {
                let elapsed_ms = now.saturating_sub(self.anchor_monotonic_us) / 1000;
                if elapsed_ms < 0 {
                    return ABSENT;
                }
                let projected = (elapsed_ms - self.delay_ms).max(0) * 1000;
                self.anchor_us
                    .and_then(|a| a.checked_add(projected))
                    .unwrap_or(ABSENT)
            }
            12 => {
                let prior = self.metadata_refresh_us;
                let flags = i32::from(self.recovering)
                    | (i32::from(self.anchor_us.is_some()) << 1)
                    | (i32::from(prior.is_some()) << 2);
                let action = rq_nied_live_coordination_v1(
                    2,
                    flags,
                    prior.map_or(0, |prev| now.saturating_sub(prev)),
                    0,
                    0,
                );
                if action != 0 {
                    self.metadata_refresh_us = Some(now);
                }
                i64::from(action)
            }
            _ => 0,
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn rq_nied_live_health_v1(
    owner: *mut Run,
    op: i32,
    now: i64,
    value: i64,
    flag: i32,
) -> i64 {
    unsafe { owner.as_mut() }.map_or(0, |run| run.health.command(op, now, value, flag))
}

/// Single caller-owned ordinary NIED session. The host awaits HTTP/event
/// effects; every attempt/publication goes through the explicit Rust fence.
#[derive(Default)]
pub struct Run {
    generation: u64,
    running: bool,
    tick_in_flight: bool,
    physical_in_flight: bool,
    metadata_sequence: u64,
    health: LiveHealth,
    clock: ClockSync,
    last_frame: Option<CommittedFrame>,
    source_replay: TimedReplay,
}

impl Run {
    fn command(&mut self, op: i32, generation: u64, sequence: u64) -> u64 {
        let current = self.running && generation == self.generation;
        match op {
            1 | 2 => {
                self.generation = self.generation.saturating_add(1);
                self.running = op == 1;
                if !self.running {
                    self.health.recovering = false;
                }
                self.tick_in_flight = false;
                self.physical_in_flight = false;
                self.generation
            }
            3 if self.running && !self.tick_in_flight => {
                self.tick_in_flight = true;
                self.generation
            }
            4 if current => {
                self.tick_in_flight = false;
                1
            }
            5 => u64::from(current),
            6 if current => {
                self.metadata_sequence = self.metadata_sequence.saturating_add(1);
                self.metadata_sequence
            }
            7 => u64::from(current && sequence == self.metadata_sequence),
            _ => 0,
        }
    }
}

#[no_mangle]
pub extern "C" fn rq_nied_live_run_open_v1() -> *mut Run {
    Box::into_raw(Box::new(Run::default()))
}

/// Valid NIED owner must be called serially from the originating Dart isolate.
#[no_mangle]
pub unsafe extern "C" fn rq_nied_live_run_command_v1(
    owner: *mut Run,
    op: i32,
    generation: u64,
    sequence: u64,
) -> u64 {
    unsafe { owner.as_mut() }.map_or(0, |run| run.command(op, generation, sequence))
}

#[no_mangle]
pub unsafe extern "C" fn rq_nied_live_run_drop_v1(owner: *mut Run) {
    if !owner.is_null() {
        drop(unsafe { Box::from_raw(owner) });
    }
}

/// Exactly one supplementary fetch group per run, without suppressing the
/// ordinary GIF tick. A revoked group cannot release a replacement's permit.
#[no_mangle]
pub unsafe extern "C" fn rq_nied_live_physical_lease_v1(
    owner: *mut Run,
    generation: u64,
    acquire: i32,
) -> i32 {
    let Some(run) = (unsafe { owner.as_mut() }) else {
        return 0;
    };
    if !run.running || run.generation != generation {
        return 0;
    }
    if acquire != 0 {
        if run.physical_in_flight {
            return 0;
        }
        run.physical_in_flight = true;
    } else {
        run.physical_in_flight = false;
    }
    1
}

#[derive(Default)]
struct ClockSync {
    pending: Option<u64>,
    requested_at_us: Option<i64>,
    next_ticket: u64,
}

impl ClockSync {
    fn request(&mut self, now: i64, force: bool) -> i64 {
        if self.pending.is_some() {
            return -1; // Rejoin the I/O Future held by the host, even after a run restart.
        }
        let interval = if force { 30 * SEC } else { 300 * SEC };
        if self
            .requested_at_us
            .is_some_and(|last| now.saturating_sub(last) < interval)
        {
            return 0;
        }
        self.next_ticket = if self.next_ticket >= i64::MAX as u64 {
            1
        } else {
            self.next_ticket + 1
        };
        self.pending = Some(self.next_ticket);
        self.requested_at_us = Some(now);
        self.next_ticket as i64
    }
}

#[no_mangle]
pub unsafe extern "C" fn rq_nied_live_clock_sync_v1(
    owner: *mut Run,
    op: i32,
    token: u64,
    now: i64,
    force: i32,
) -> i64 {
    let Some(run) = (unsafe { owner.as_mut() }) else {
        return 0;
    };
    match op {
        0 if run.running && run.generation == token => run.clock.request(now, force != 0),
        1 if run.clock.pending == Some(token) => {
            run.clock.pending = None;
            1
        }
        2 => {
            // Fresh Monitor.start resets the cooldown, not the in-flight effect.
            // Reconfiguration uses Run.restart only and keeps the cooldown.
            run.clock.requested_at_us = None;
            1
        }
        _ => 0,
    }
}

struct CommittedFrame {
    timestamp: i64,
    civil_second: i64,
    is_utc: bool,
}

/// The host exchanges immutable timestamps and executes sampling/publication.
/// Only the current Rust generation commits the observed frame cursor.
#[no_mangle]
pub unsafe extern "C" fn rq_nied_live_frame_v1(
    owner: *mut Run,
    op: i32,
    generation: u64,
    timestamp: i64,
    civil_second: i64,
    elapsed: i64,
    flag: i32,
) -> i64 {
    let Some(run) = (unsafe { owner.as_mut() }) else {
        return ABSENT;
    };
    match op {
        0 => run
            .last_frame
            .as_ref()
            .map_or(ABSENT, |frame| frame.timestamp),
        1 => i64::from(run.last_frame.as_ref().is_some_and(|frame| frame.is_utc)),
        2 if run.running && generation == run.generation => {
            let allowed = run.last_frame.as_ref().is_none_or(|previous| {
                civil_second != previous.civil_second
                    && (flag != 0 || timestamp > previous.timestamp)
            });
            i64::from(allowed)
        }
        3 if run.running && generation == run.generation => {
            run.last_frame = Some(CommittedFrame {
                timestamp,
                civil_second,
                is_utc: flag != 0,
            });
            run.health.command(4, elapsed, 0, 0);
            1
        }
        4 => {
            run.last_frame = None;
            1
        }
        _ => 0,
    }
}

/// Ordinary monitor physical effect policy. Input civil representation
/// flags preserve Dart DateTime equality rather than only instant equality.
#[no_mangle]
pub extern "C" fn rq_nied_live_physical_policy_v1(
    op: i32,
    flags: i32,
    requested: i64,
    visible: i64,
) -> i32 {
    let replay = flags & 1 != 0;
    match op {
        0 => {
            let enabled = flags & 2 != 0;
            let forward = flags & 4 != 0;
            let last_attempt = flags & 8 != 0;
            i32::from((!replay || enabled) && (!forward || last_attempt))
        }
        1 => {
            let initially_enabled = flags & 2 != 0;
            let still_enabled = flags & 4 != 0;
            let exact_stamp = flags & 8 != 0 && flags & 16 != 0 && requested == visible;
            if replay && !still_enabled {
                0 // No peaks or station mutation.
            } else if initially_enabled && still_enabled && exact_stamp {
                3 // Expose peaks and refresh station observations for this exact frame.
            } else {
                1 // Global peaks only, no station rewrite or extra detection pass.
            }
        }
        _ => 0,
    }
}

fn gif_route(fields: [i32; 6], source: i32, layer: usize, borehole: bool) -> Option<String> {
    const LAYERS: [&str; 10] = [
        "jma", "acmap", "vcmap", "dcmap", "rsp0125", "rsp0250", "rsp0500", "rsp1000", "rsp2000",
        "rsp4000",
    ];
    let base = if source == 1 {
        "http://www.kmoni.bosai.go.jp"
    } else {
        "https://www.lmoni.bosai.go.jp/img_svr"
    };
    let key = format!(
        "{}_{}",
        LAYERS.get(layer)?,
        if borehole { "b" } else { "s" }
    );
    let [year, month, day, hour, minute, second] = fields;
    // Dart pads the textual year, including a potential leading '-' (unlike sign-aware formatting).
    let year = year.to_string();
    let stamp = format!(
        "{}{year}{month:02}{day:02}{hour:02}{minute:02}{second:02}",
        "0".repeat(4usize.saturating_sub(year.len()))
    );
    let date = stamp.get(..8)?;
    Some(format!(
        "{base}/data/map_img/RealTimeImg/{key}/{date}/{stamp}.{key}.gif"
    ))
}

/// The input is six local civil fields, intentionally not an interpreted UTC instant.
#[no_mangle]
pub unsafe extern "C" fn rq_nied_live_gif_route_v1(
    fields: *const i32,
    source: i32,
    layer: usize,
    borehole: i32,
    output: *mut u8,
    capacity: usize,
) -> usize {
    if fields.is_null() || output.is_null() {
        return 0;
    }
    let fields = unsafe { fields.cast::<[i32; 6]>().read() };
    let Some(route) = gif_route(fields, source, layer, borehole != 0) else {
        return 0;
    };
    if route.len() > capacity {
        return 0;
    }
    unsafe { std::ptr::copy_nonoverlapping(route.as_ptr(), output, route.len()) };
    route.len()
}

/// Emits corrected UTC reexpressed with the JST civil offset, plus clamped
/// delay. The host must first construct its legacy local wall clock, and then
/// subtract delay, as the local timezone can have transitions.
#[no_mangle]
pub unsafe extern "C" fn rq_nied_live_corrected_clock_v1(
    corrected_utc_us: i64,
    delay_ms: i64,
    output: *mut i64,
) -> i32 {
    if output.is_null() {
        return 0;
    }
    let Some(jst_fields_utc) = corrected_utc_us.checked_add(9 * 3600 * SEC) else {
        return 0;
    };
    unsafe {
        output.write(jst_fields_utc);
        output.add(1).write(delay_ms.clamp(0, 5000));
    }
    1
}

#[derive(Default)]
struct TimedReplay {
    enabled: bool,
    next: Option<i64>,
    utc: bool,
    step_us: i64,
}

/// Ordinary NIED source replay requests original GIF slots. This is not
/// historical archive navigation; host UI chooses the start/step and executes I/O.
#[no_mangle]
pub unsafe extern "C" fn rq_nied_source_replay_v1(
    owner: *mut Run,
    op: i32,
    generation: u64,
    value: i64,
    options: i64,
    step: i64,
) -> i64 {
    let Some(run) = (unsafe { owner.as_mut() }) else {
        return ABSENT;
    };
    let state = &mut run.source_replay;
    match op {
        0 => {
            let enabled = options & 1 != 0;
            let has_start = options & 2 != 0;
            *state = TimedReplay {
                enabled,
                next: (enabled && has_start).then_some(value),
                utc: options & 4 != 0,
                step_us: step.clamp(1, 60) * SEC,
            };
            0
        }
        1 => i64::from(state.enabled),
        2 if run.running && run.generation == generation => {
            let Some(stamp) = state.next else {
                return ABSENT;
            };
            state.next = stamp.checked_add(state.step_us);
            stamp
        }
        2 => ABSENT,
        3 => i64::from(state.utc),
        4 => {
            if value < 1_200_000 && options != 0 {
                25
            } else {
                0
            }
        }
        _ => 0,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn source_replay_step_restart_config_and_bridge_budget_follow_legacy() {
        let mut owner = Run::default();
        let f = |owner: &mut Run, op, generation, value, flags, step| unsafe {
            rq_nied_source_replay_v1(owner, op, generation, value, flags, step)
        };
        let first = owner.command(1, 0, 0);
        assert_eq!(f(&mut owner, 2, first, 0, 0, 0), ABSENT);
        f(&mut owner, 0, 0, 5 * SEC, 7, -1);
        assert_eq!(f(&mut owner, 1, 0, 0, 0, 0), 1);
        assert_eq!(f(&mut owner, 3, 0, 0, 0, 0), 1);
        assert_eq!(f(&mut owner, 2, first, 0, 0, 0), 5 * SEC);
        owner.command(2, 0, 0);
        assert_eq!(f(&mut owner, 2, first, 0, 0, 0), ABSENT);
        let second = owner.command(1, 0, 0);
        assert_eq!(f(&mut owner, 2, second, 0, 0, 0), 6 * SEC);
        f(&mut owner, 0, 0, 0, 3, 99);
        assert_eq!(f(&mut owner, 2, second, 0, 0, 0), 0);
        assert_eq!(f(&mut owner, 2, second, 0, 0, 0), 60 * SEC);
        f(&mut owner, 0, 0, 0, 1, 0); // Replay enabled but no start uses live candidates.
        assert_eq!(f(&mut owner, 1, 0, 0, 0, 0), 1);
        assert_eq!(f(&mut owner, 2, second, 0, 0, 0), ABSENT);
        assert_eq!(f(&mut owner, 4, 0, 1_199_999, 1, 0), 25);
        assert_eq!(f(&mut owner, 4, 0, 1_200_000, 1, 0), 0);
        assert_eq!(f(&mut owner, 4, 0, 555_000, 0, 0), 0);
    }

    #[test]
    fn gif_routes_and_corrected_clock_match_legacy_wire_fields() {
        let fields = [2026, 8, 2, 1, 7, 5];
        assert_eq!(gif_route(fields, 1, 3, true).as_deref(),
            Some("http://www.kmoni.bosai.go.jp/data/map_img/RealTimeImg/dcmap_b/20260802/20260802010705.dcmap_b.gif"));
        assert_eq!(gif_route(fields, 0, 9, false).as_deref(),
            Some("https://www.lmoni.bosai.go.jp/img_svr/data/map_img/RealTimeImg/rsp4000_s/20260802/20260802010705.rsp4000_s.gif"));
        assert!(gif_route(fields, 0, 10, false).is_none());
        let mut result = [0; 2];
        for (raw, expected) in [(-1, 0), (172, 172), (5001, 5000)] {
            assert_eq!(
                unsafe { rq_nied_live_corrected_clock_v1(123, raw, result.as_mut_ptr()) },
                1
            );
            assert_eq!(result, [9 * 3600 * SEC + 123, expected]);
        }
    }

    #[test]
    fn supplemental_request_and_publication_use_legacy_gate_matrix() {
        let policy = rq_nied_live_physical_policy_v1;
        for flags in 0..16 {
            let replay = flags & 1 != 0;
            let enabled = flags & 2 != 0;
            let forward = flags & 4 != 0;
            let last = flags & 8 != 0;
            assert_eq!(
                policy(0, flags, 0, 0),
                i32::from((!replay || enabled) && (!forward || last))
            );
        }
        assert_eq!(policy(1, 2 | 4 | 8 | 16, 100, 100), 3);
        assert_eq!(policy(1, 2 | 4 | 8 | 16, 100, 101), 1);
        assert_eq!(policy(1, 2 | 4 | 8, 100, 100), 1);
        assert_eq!(policy(1, 4 | 8 | 16, 100, 100), 1);
        assert_eq!(policy(1, 2 | 8 | 16, 100, 100), 1);
        assert_eq!(policy(1, 1 | 2 | 8 | 16, 100, 100), 0);
        assert_eq!(policy(1, 1 | 2 | 4 | 8 | 16, 100, 100), 3);
    }

    #[test]
    fn committed_cursor_uses_civil_duplicate_and_live_instant_with_generation_fence() {
        let mut owner = Run::default();
        let f = |owner: &mut Run, op, generation, timestamp, civil, flag| unsafe {
            rq_nied_live_frame_v1(owner, op, generation, timestamp, civil, 42, flag)
        };
        let first = owner.command(1, 0, 0);
        assert_eq!(f(&mut owner, 0, 0, 0, 0, 0), ABSENT);
        assert_eq!(f(&mut owner, 2, first, 100, 55, 0), 1);
        assert_eq!(f(&mut owner, 3, first, 100, 55, 1), 1);
        assert_eq!(f(&mut owner, 2, first, 101, 55, 0), 0);
        assert_eq!(f(&mut owner, 2, first, 99, 54, 0), 0);
        assert_eq!(f(&mut owner, 2, first, 99, 54, 1), 1);
        assert_eq!(f(&mut owner, 2, first, 101, 56, 0), 1);
        assert_eq!(f(&mut owner, 0, 0, 0, 0, 0), 100);
        assert_eq!(f(&mut owner, 1, 0, 0, 0, 0), 1);
        let second = owner.command(1, 0, 0);
        assert_eq!(f(&mut owner, 4, 0, 0, 0, 0), 1);
        assert_eq!(f(&mut owner, 3, first, 999, 56, 0), 0);
        assert_eq!(f(&mut owner, 0, 0, 0, 0, 0), ABSENT);
        assert_eq!(f(&mut owner, 3, second, 98, 54, 0), 1);
        assert_eq!(f(&mut owner, 0, 0, 0, 0, 0), 98);
        assert_eq!(f(&mut owner, 1, 0, 0, 0, 0), 0);
    }

    #[test]
    fn clock_sync_uses_legacy_intervals_and_pending_restart_behavior() {
        let mut owner = Run::default();
        let f = |owner: &mut Run, op, token, now, force| unsafe {
            rq_nied_live_clock_sync_v1(owner, op, token, now, force)
        };
        let old = owner.command(1, 0, 0);
        let first = f(&mut owner, 0, old, 0, 0);
        assert_eq!(first, 1);
        assert_eq!(f(&mut owner, 0, old, SEC * 500, 0), -1);
        assert_eq!(f(&mut owner, 1, first as u64, 0, 0), 1);
        assert_eq!(f(&mut owner, 0, old, SEC * 30 - 1, 1), 0);
        let second = f(&mut owner, 0, old, SEC * 30, 1);
        assert_eq!(second, 2);
        assert_eq!(f(&mut owner, 1, first as u64, 0, 0), 0);
        owner.command(2, 0, 0);
        let now = owner.command(1, 0, 0);
        assert_eq!(f(&mut owner, 2, 0, 0, 0), 1);
        assert_eq!(f(&mut owner, 0, old, SEC * 31, 0), 0);
        assert_eq!(f(&mut owner, 0, now, SEC * 31, 0), -1);
        assert_eq!(f(&mut owner, 1, second as u64, 0, 0), 1);
        assert_eq!(f(&mut owner, 0, now, SEC * 31, 0), 3);
        f(&mut owner, 1, 3, 0, 0);
        let configured = owner.command(1, 0, 0);
        assert_eq!(f(&mut owner, 0, configured, SEC * 331 - 1, 0), 0);
        assert_eq!(f(&mut owner, 0, configured, SEC * 331, 0), 4);
    }

    #[test]
    fn physical_lease_is_independent_of_tick_and_fenced_by_generation() {
        let mut owner = Run::default();
        let lease = |run: &mut Run, generation, acquire| unsafe {
            rq_nied_live_physical_lease_v1(run, generation, acquire)
        };
        let first = owner.command(1, 0, 0);
        assert_eq!(lease(&mut owner, first, 1), 1);
        assert_eq!(lease(&mut owner, first, 1), 0);
        assert_eq!(owner.command(3, 0, 0), first);
        owner.command(2, 0, 0);
        let next = owner.command(1, 0, 0);
        assert_eq!(lease(&mut owner, next, 1), 1);
        assert_eq!(lease(&mut owner, first, 0), 0);
        assert_eq!(lease(&mut owner, next, 1), 0);
        assert_eq!(lease(&mut owner, next, 0), 1);
        assert_eq!(lease(&mut owner, next, 1), 1);
    }

    #[test]
    fn live_health_recovery_gates_and_delay_match_legacy() {
        let mut h = LiveHealth::default();
        h.command(0, 42, 0, 1);
        assert_eq!(h.command(2, 3 * SEC + 41, 0, 0), 0);
        assert_eq!(h.command(2, 3 * SEC + 42, 0, 0), 1);
        assert_eq!(h.command(12, 42, 0, 0), 1);
        h.command(10, 42, 18 * SEC, 0);
        assert_eq!(h.command(12, 15 * SEC + 41, 0, 0), 0);
        assert_eq!(h.command(12, 15 * SEC + 42, 0, 0), 2);
        for i in 1..=55 {
            assert_eq!(h.command(6, 0, 0, 0), (i * 100).min(5000));
        }
        assert_eq!(h.command(11, 4 * SEC + 42, 0, 0), 18 * SEC);
        assert_eq!(h.command(11, 6 * SEC + 42, 0, 0), 19 * SEC);
        for i in 1..=55 {
            assert_eq!(h.command(7, 0, 0, 0), (5000 - i * 100).max(0));
        }
        assert_eq!(h.command(3, 0, 0, 0), 1);
        assert_eq!(h.command(3, 0, 0, 0), 0);
        assert_eq!(h.command(12, 18 * SEC, 0, 0), 3);
        assert_eq!(h.command(12, 21 * SEC - 1, 0, 0), 0);
        assert_eq!(h.command(12, 21 * SEC, 0, 0), 3);
        h.command(10, 21 * SEC, 17 * SEC, 0);
        assert_eq!(h.command(9, 0, 0, 0), 18 * SEC);
        h.command(10, 21 * SEC, 17 * SEC, 1);
        assert_eq!(h.command(9, 0, 0, 0), 17 * SEC);
        h.command(4, 21 * SEC, 0, 0);
        assert_eq!(h.command(1, 0, 0, 0), 0);
        h.command(6, 0, 0, 0);
        h.command(0, 22 * SEC, 0, 0);
        assert_eq!(h.command(5, 0, 0, 0), 100); // replay reset keeps delay
        h.command(8, 0, 0, 0);
        assert_eq!(h.command(5, 0, 0, 0), 0);
        assert_eq!(h.command(9, 0, 0, 0), ABSENT);
    }

    #[test]
    fn lifecycle_fences_previous_tick_and_metadata() {
        let mut owner = Run::default();
        assert_eq!(owner.command(3, 0, 0), 0);
        let first = owner.command(1, 0, 0);
        assert_eq!(owner.command(3, 0, 0), first);
        assert_eq!(owner.command(3, 0, 0), 0);
        let first_meta = owner.command(6, first, 0);
        assert_eq!(owner.command(7, first, first_meta), 1);
        let invalidation = owner.command(6, first, 0);
        assert!(invalidation > first_meta);
        assert_eq!(owner.command(7, first, first_meta), 0);
        owner.command(2, 0, 0);
        let new = owner.command(1, 0, 0);
        assert_eq!(owner.command(3, 0, 0), new);
        assert_eq!(owner.command(4, first, 0), 0);
        assert_eq!(owner.command(3, 0, 0), 0);
        assert_eq!(owner.command(6, first, 0), 0);
        assert_eq!(owner.command(7, first, invalidation), 0);
        assert_eq!(owner.command(4, new, 0), 1);
        assert_eq!(owner.command(3, 0, 0), new);
        assert_eq!(owner.command(5, new, 0), 1);
        assert_eq!(owner.command(5, first, 0), 0);
    }

    #[test]
    fn literal_legacy_edges() {
        assert_eq!(
            candidates(10 * SEC, ABSENT, 0),
            (1..=10).map(|n| n * SEC).collect::<Vec<_>>()
        );
        assert_eq!(candidates(10 * SEC + 1, 20 * SEC, 0), vec![10 * SEC + 1]);
        assert_eq!(candidates(0, 120 * SEC, SEC).len(), 30);
        assert!(candidates(0, -2 * SEC, SEC).is_empty());
        assert_eq!(
            candidates(0, 50 * SEC, ABSENT)[..3],
            [0, 12 * SEC, 11 * SEC]
        );
        assert_eq!(candidates(0, 50 * SEC, ABSENT).len(), 42);
    }

    #[test]
    fn legacy_request_and_recovery_rules() {
        let c = rq_nied_live_coordination_v1;
        assert_eq!(c(0, 0, 0, 0, 0), 0);
        assert_eq!(c(0, 1, 0, 1, 2), 1);
        assert_eq!(c(0, 10, 0, 1, 2), 0x103);
        assert_eq!(c(0, 10, 0, 2, 1), 3);
        assert_eq!(c(0, 2, 0, 1, 0), 0x102);
        assert_eq!(c(1, 1, 0, 0, 0), 1);
        assert_eq!(c(1, 5, 0, 0, 0), 2);
        assert_eq!(c(1, 7, 0, 0, 0), 0);
        assert_eq!(c(1, 4, 0, 0, 0), 0);
        assert_eq!(c(2, 5, 3 * SEC - 1, 0, 0), 0);
        assert_eq!(c(2, 5, 3 * SEC, 0, 0), 3);
        assert_eq!(c(2, 6, 15 * SEC - 1, 0, 0), 0);
        assert_eq!(c(2, 6, 15 * SEC, 0, 0), 2);
        assert_eq!(c(2, 4, 0, 0, 0), 1);
    }

    #[test]
    fn wake_deadline_coalesces_missed_slots() {
        assert_eq!(rq_nied_live_wait_us(0), SEC);
        assert_eq!(rq_nied_live_wait_us(SEC + 1), SEC);
        assert_eq!(rq_nied_live_wait_us(7 * SEC + 400_000), 600_000);
    }
}


// Android hosted archive selection. The host retains the bytes and owns the
// ordered file sink, but never selects which live/transition/seed token to
// write. A fresh instance belongs to one hosted source generation.
#[derive(Default)]
pub struct HostedArchiveRoute {
    seed: Option<(i64, i64)>,
}

const HOSTED_ARCHIVE_MAX_AGE: i64 = 180 * SEC;
// Observation metadata flags: receipt, data timestamp, empty, transition, recording.
const HOSTED_RECEIPT: i32 = 1;
const HOSTED_DATA: i32 = 2;
const HOSTED_EMPTY: i32 = 4;
const HOSTED_TRANSITION: i32 = 8;
const HOSTED_RECORDING: i32 = 16;

impl HostedArchiveRoute {
    fn observe(&mut self, token: i64, receipt_us: i64, flags: i32) -> i64 {
        if flags & (HOSTED_RECEIPT | HOSTED_DATA) == (HOSTED_RECEIPT | HOSTED_DATA) {
            self.seed = Some((token, receipt_us));
            return if flags & HOSTED_RECORDING != 0 { 5 } else { 1 };
        }
        if flags & HOSTED_EMPTY != 0 {
            self.seed = None;
            return if flags & (HOSTED_TRANSITION | HOSTED_RECORDING)
                == (HOSTED_TRANSITION | HOSTED_RECORDING)
            {
                6
            } else {
                2
            };
        }
        0
    }

    fn seed(&self, now_us: i64, current_source_matches: bool) -> i64 {
        if !current_source_matches {
            return 0;
        }
        self.seed
            .and_then(|(token, stamp)| now_us.checked_sub(stamp).map(|age| (token, age)))
            .filter(|(_, age)| (0..=HOSTED_ARCHIVE_MAX_AGE).contains(age))
            .map_or(0, |(token, _)| token)
    }
}

#[no_mangle]
pub extern "C" fn rq_nied_hosted_archive_route_open_v1() -> *mut HostedArchiveRoute {
    Box::into_raw(Box::new(HostedArchiveRoute::default()))
}

#[no_mangle]
pub unsafe extern "C" fn rq_nied_hosted_archive_route_step_v1(
    route: *mut HostedArchiveRoute,
    op: i32,
    token: i64,
    time_us: i64,
    flags: i32,
) -> i64 {
    let Some(route) = (unsafe { route.as_mut() }) else {
        return -1;
    };
    match op {
        0 if token > 0 && (0..32).contains(&flags) => route.observe(token, time_us, flags),
        1 if flags == 0 || flags == 1 => route.seed(time_us, flags == 1),
        _ => -1,
    }
}

#[no_mangle]
pub unsafe extern "C" fn rq_nied_hosted_archive_route_close_v1(route: *mut HostedArchiveRoute) {
    if !route.is_null() {
        drop(unsafe { Box::from_raw(route) });
    }
}

#[cfg(test)]
mod hosted_archive_route_tests {
    use super::*;

    #[test]
    fn hosted_archive_route_prefers_fresh_receipt_and_keeps_exact_edges() {
        let mut route = HostedArchiveRoute::default();
        let at = 30 * SEC;
        assert_eq!(route.seed(at, true), 0);
        assert_eq!(route.observe(1, at, HOSTED_RECEIPT | HOSTED_DATA), 1);
        assert_eq!(route.seed(at - 1, true), 0);
        assert_eq!(route.seed(at, false), 0);
        assert_eq!(route.seed(at + HOSTED_ARCHIVE_MAX_AGE, true), 1);
        assert_eq!(route.seed(at + HOSTED_ARCHIVE_MAX_AGE + 1, true), 0);
        // Incomplete non-empty input neither overwrites nor clears the seed.
        assert_eq!(route.observe(2, at, HOSTED_RECEIPT | HOSTED_RECORDING), 0);
        assert_eq!(route.seed(at, true), 1);
        assert_eq!(
            route.observe(3, at + 1, HOSTED_RECEIPT | HOSTED_DATA | HOSTED_EMPTY | HOSTED_RECORDING),
            5
        );
        assert_eq!(route.seed(at + 1, true), 3);
        assert_eq!(route.observe(4, 0, HOSTED_EMPTY | HOSTED_RECORDING), 2);
        assert_eq!(route.seed(at + 1, true), 0);
        assert_eq!(route.observe(5, 0, HOSTED_EMPTY | HOSTED_TRANSITION | HOSTED_RECORDING), 6);
        assert_eq!(route.seed(at + 1, true), 0);
    }
}
