use std::{ffi::c_void, slice};

struct StationCursor {
    times: Vec<i64>,
    legacy_frame_count: usize,
    next: usize,
    delivering: bool,
}

impl StationCursor {
    fn step(&mut self, op: u8, value: i64) -> i64 {
        match op {
            0 => {
                self.delivering = true;
                0
            }
            1 => {
                self.delivering = false;
                0
            }
            2 => {
                if self.times.get(self.next).is_some_and(|time| *time <= value) {
                    let index = self.next;
                    // The old loop consumes the entry before its async load.
                    self.next += 1;
                    index as i64
                } else {
                    -1
                }
            }
            3 => self.next as i64,
            // Match the old post-drain timer predicate, which used the model
            // list count rather than the descriptor-list length.
            4 => i64::from(self.next != self.legacy_frame_count),
            5 => i64::from(self.delivering || self.next < self.times.len()),
            6 => value.max(0),
            7 => 100_000,
            _ => i64::MIN,
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn rq_legacy_replay_station_cursor_open(
    times: *const i64,
    len: usize,
    legacy_frame_count: usize,
) -> *mut c_void {
    if times.is_null() || len > (isize::MAX as usize) / std::mem::size_of::<i64>() {
        return std::ptr::null_mut();
    }
    let times = unsafe { slice::from_raw_parts(times, len) }.to_vec();
    Box::into_raw(Box::new(StationCursor {
        times,
        legacy_frame_count,
        next: 0,
        delivering: false,
    }))
    .cast()
}

#[no_mangle]
pub unsafe extern "C" fn rq_legacy_replay_station_cursor_step(
    owner: *mut c_void,
    op: u8,
    value: i64,
) -> i64 {
    if owner.is_null() {
        return i64::MIN;
    }
    unsafe { (&mut *owner.cast::<StationCursor>()).step(op, value) }
}

#[no_mangle]
pub unsafe extern "C" fn rq_legacy_replay_station_cursor_close(owner: *mut c_void) {
    if !owner.is_null() {
        unsafe {
            drop(Box::from_raw(owner.cast::<StationCursor>()));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn inclusive_due_same_time_and_busy_until_scan_finishes() {
        let mut s = StationCursor {
            times: vec![100, 100, 300],
            legacy_frame_count: 3,
            next: 0,
            delivering: false,
        };
        assert_eq!(s.step(0, 0), 0);
        assert_eq!(s.step(2, 99), -1);
        assert_eq!(s.step(3, 0), 0);
        assert_eq!(s.step(2, 100), 0);
        assert_eq!(s.step(2, 100), 1);
        assert_eq!(s.step(2, 299), -1);
        assert_eq!(s.step(4, 0), 1);
        assert_eq!(s.step(2, 300), 2);
        assert_eq!(s.step(4, 0), 0);
        assert_eq!(s.step(5, 0), 1);
        assert_eq!(s.step(1, 0), 0);
        assert_eq!(s.step(5, 0), 0);
    }

    #[test]
    fn reschedule_and_tail_are_not_rounded_or_changed() {
        let mut s = StationCursor {
            times: vec![500],
            legacy_frame_count: 1,
            next: 0,
            delivering: false,
        };
        assert_eq!(s.step(5, 0), 1);
        assert_eq!(s.step(6, -1), 0);
        assert_eq!(s.step(6, 0), 0);
        assert_eq!(s.step(6, 1), 1);
        assert_eq!(s.step(7, 0), 100_000);
        assert_eq!(s.step(2, 500), 0);
        assert_eq!(s.step(4, 0), 0);
        assert_eq!(s.step(5, 0), 0);
    }
}
