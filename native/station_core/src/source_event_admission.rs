//! Per-SourceManager state for the legacy QuakeMessage stream only.
use std::collections::HashMap;
use std::ffi::c_void;

#[derive(Default)]
struct Admission {
    seen: HashMap<(u32, Vec<u16>, i64), i64>,
}

fn trim_unit(unit: u16) -> bool {
    unit == 0xfeff || char::from_u32(unit.into()).is_some_and(char::is_whitespace)
}

impl Admission {
    fn accept(
        &mut self,
        source: u32,
        mut id: &[u16],
        report: Option<i64>,
        history: bool,
        information: bool,
        now_us: i64,
    ) -> bool {
        if !history && !information {
            while id.first().is_some_and(|&u| trim_unit(u)) {
                id = &id[1..];
            }
            while id.last().is_some_and(|&u| trim_unit(u)) {
                id = &id[..id.len() - 1];
            }
            if !id.is_empty() {
                let key = (source, id.to_vec(), report.unwrap_or(-1));
                match self.seen.entry(key) {
                    std::collections::hash_map::Entry::Occupied(_) => return false,
                    std::collections::hash_map::Entry::Vacant(slot) => {
                        slot.insert(now_us);
                    }
                }
            }
        }
        // Dart's inHours > 1 truncates to whole hours. A rejected duplicate
        // never pruned the cache, even at the two-hour boundary.
        const TWO_HOURS_US: i64 = 7_200_000_000;
        self.seen
            .retain(|_, time| now_us.saturating_sub(*time) < TWO_HOURS_US);
        true
    }
}

#[no_mangle]
pub extern "C" fn rq_source_admission_open() -> *mut c_void {
    Box::into_raw(Box::<Admission>::default()).cast()
}

/// # Safety
/// The calling isolate owns the handle exclusively. `id` borrows `len`
/// UTF-16 units for this call only, preserving embedded NULs and surrogates.
#[no_mangle]
pub unsafe extern "C" fn rq_source_admission_accept(
    handle: *mut c_void,
    source: u32,
    id: *const u16,
    len: usize,
    report: i64,
    has_report: bool,
    history: bool,
    information: bool,
    now_us: i64,
) -> i32 {
    if handle.is_null() || id.is_null() || len > isize::MAX as usize / 2 {
        return -1;
    }
    let owner = unsafe { &mut *handle.cast::<Admission>() };
    let units = unsafe { std::slice::from_raw_parts(id, len) };
    owner.accept(
        source,
        units,
        has_report.then_some(report),
        history,
        information,
        now_us,
    ) as i32
}

/// # Safety
/// Consume an open handle exactly once, after the last synchronous call.
#[no_mangle]
pub unsafe extern "C" fn rq_source_admission_close(handle: *mut c_void) {
    if !handle.is_null() {
        drop(unsafe { Box::from_raw(handle.cast::<Admission>()) });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn source_report_trim_and_bypasses_match_legacy_keys() {
        let mut gate = Admission::default();
        let id = [0x41];
        let padded = [0xfeff, 0x41, 0x3000];
        assert!(gate.accept(1, &padded, None, false, false, 0));
        assert!(!gate.accept(1, &id, Some(-1), false, false, 1));
        assert!(gate.accept(1, &id, Some(2), false, false, 2));
        assert!(gate.accept(2, &id, None, false, false, 3));
        for _ in 0..2 {
            assert!(gate.accept(1, &id, None, true, false, 4));
            assert!(gate.accept(1, &id, None, false, true, 4));
            assert!(gate.accept(1, &[0x20, 0xfeff], None, false, false, 4));
        }
        assert_eq!(gate.seen.len(), 3);
    }

    #[test]
    fn only_an_admitted_message_prunes_after_two_whole_hours() {
        let mut gate = Admission::default();
        let id = [0x41];
        assert!(gate.accept(1, &id, None, false, false, 0));
        assert!(gate.accept(1, &[], None, false, true, 7_199_999_999));
        assert!(!gate.accept(1, &id, None, false, false, 7_200_000_000));
        assert!(!gate.accept(1, &id, None, false, false, 7_200_000_001));
        assert!(gate.accept(1, &[], None, true, false, 7_200_000_002));
        assert!(gate.accept(1, &id, None, false, false, 7_200_000_003));
    }
}
#[path="source_connection_lifecycle_v1.rs"] mod source_connection_lifecycle_v1;
#[cfg(target_arch="wasm32")] #[path="source_admission_wasm_v1.rs"] mod web_transport;
