use std::ffi::c_void;

struct Cursor {
    total: u64,
    manual: bool,
    played: u64,
    reading: bool,
}

impl Cursor {
    fn step(&mut self, op: u8) -> u64 {
        match op {
            0 if self.reading => 0,
            0 => {
                self.reading = true;
                1
            }
            // The old controller releases the read gate *before* its callback.
            1 => {
                self.reading = false;
                0
            }
            2 => self.played,
            // The old controller advances after onReport if the owner is
            // still current. Do not clamp at total: reentrant legacy callbacks
            // historically see the unadvanced index and may advance twice.
            3 => {
                self.played = self.played.wrapping_add(1);
                self.played
            }
            4 if self.played == self.total => 1, // final hold
            4 if !self.manual => 2,              // schedule ordinary timer
            4 => 0,                              // wait for next
            5 => u64::from(self.manual && self.played != self.total),
            _ => u64::MAX,
        }
    }
}

#[no_mangle]
pub extern "C" fn rq_legacy_replay_report_cursor_open(total: u64, manual: u8) -> *mut c_void {
    Box::into_raw(Box::new(Cursor {
        total,
        manual: manual != 0,
        played: 0,
        reading: false,
    }))
    .cast()
}

#[no_mangle]
pub unsafe extern "C" fn rq_legacy_replay_report_cursor_step(owner: *mut c_void, op: u8) -> u64 {
    if owner.is_null() {
        return u64::MAX;
    }
    unsafe { (&mut *owner.cast::<Cursor>()).step(op) }
}

#[no_mangle]
pub unsafe extern "C" fn rq_legacy_replay_report_cursor_close(owner: *mut c_void) {
    if !owner.is_null() {
        unsafe {
            drop(Box::from_raw(owner.cast::<Cursor>()));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn manual_blocks_only_read_phase_and_holds_at_exact_total() {
        let mut state = Cursor {
            total: 2,
            manual: true,
            played: 0,
            reading: false,
        };
        assert_eq!(state.step(5), 1);
        assert_eq!(state.step(0), 1);
        assert_eq!(state.step(0), 0);
        assert_eq!(state.step(2), 0);
        assert_eq!(state.step(1), 0);
        assert_eq!(state.step(0), 1); // reentrant callback can read again
        assert_eq!(state.step(2), 0);
        assert_eq!(state.step(1), 0);
        assert_eq!(state.step(3), 1);
        assert_eq!(state.step(4), 0);
        assert_eq!(state.step(3), 2);
        assert_eq!(state.step(4), 1);
        assert_eq!(state.step(5), 0);
        // Diagnostic only: preserve the old unconstrained post-callback ACK.
        assert_eq!(state.step(3), 3);
        assert_eq!(state.step(5), 1);
    }

    #[test]
    fn automatic_schedules_until_ack_and_sessions_are_independent() {
        let mut a = Cursor {
            total: 1,
            manual: false,
            played: 0,
            reading: false,
        };
        let mut b = Cursor {
            total: 2,
            manual: false,
            played: 0,
            reading: false,
        };
        assert_eq!(a.step(5), 0);
        assert_eq!(a.step(4), 2);
        assert_eq!(a.step(0), 1);
        assert_eq!(b.step(0), 1);
        assert_eq!(a.step(1), 0);
        assert_eq!(a.step(3), 1);
        assert_eq!(a.step(4), 1);
        assert_eq!(b.step(2), 0);
        assert_eq!(b.step(4), 2);
    }
}

/// Relative microseconds only; host samples its existing clock in the original
/// order. Invalid selectors return a sentinel deliberately outside duration
/// policies' nonnegative result domain.
#[no_mangle]
pub extern "C" fn rq_legacy_replay_report_delay_micros(op: u8, relative: i64) -> i64 {
    match op {
        0 => relative.max(0),
        1 => relative.max(30_000_000),
        _ => -1,
    }
}

#[cfg(test)]
mod delay_tests {
    use super::*;
    #[test]
    fn preserves_relative_clock_boundaries() {
        for micros in [i64::MIN, -1, 0, 1, 29_999_999, 30_000_000, 30_000_001, i64::MAX] {
            assert_eq!(rq_legacy_replay_report_delay_micros(0, micros), micros.max(0));
            assert_eq!(rq_legacy_replay_report_delay_micros(1, micros), micros.max(30_000_000));
        }
        assert_eq!(rq_legacy_replay_report_delay_micros(255, 0), -1);
    }
}