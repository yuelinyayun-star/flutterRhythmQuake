use std::{collections::HashSet, ffi::c_void, slice, str};

type Code = u32;
const FORMAT: Code = 1;
const CARDINALITY: Code = 2;
const ARRIVALS: Code = 3;
const ROW: Code = 4;
const ARGUMENT: Code = 5;
const MAX_REPORTS: usize = 1000;
const REPORT_LIST: u32 = 1;
const NAME_STRING: u32 = 2;
const FRAME_COUNT_INT: u32 = 4;
const OMITTED_INT: u32 = 8;

fn header(
    format: &str,
    layout: &str,
    version: f64,
    shapes: u32,
    count: usize,
    arrivals: isize,
) -> Code {
    const NEEDED: u32 = REPORT_LIST | NAME_STRING | FRAME_COUNT_INT | OMITTED_INT;
    if format != "rhythmquake-replay"
        || layout != "files-v1"
        || version != 3.0
        || (shapes & NEEDED) != NEEDED
    {
        return FORMAT;
    }
    if !(1..=MAX_REPORTS).contains(&count) {
        return CARDINALITY;
    }
    if arrivals != count as isize {
        return ARRIVALS;
    }
    0
}

#[derive(Default)]
struct ReportIndex(HashSet<String>);
impl ReportIndex {
    fn admit(&mut self, file: &str, expected: &str) -> Code {
        let file_bytes = file.as_bytes();
        if file_bytes.len() != 82
            || &file_bytes[..8] != b"reports/"
            || !file_bytes[8..12].iter().all(u8::is_ascii_digit)
            || file_bytes[12] != b'_'
            || &file_bytes[77..] != b".json"
        {
            return ROW;
        }
        let digest = &file_bytes[13..77];
        if digest != expected.as_bytes()
            || !digest
                .iter()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(b))
            || !self.0.insert(file.to_owned())
        {
            return ROW;
        }
        0
    }
}

// FFI callers own two byte spans for the duration of each call; no pointer
// survives the call. Null and non-UTF8 are invalid transport, not admission.
unsafe fn text<'a>(p: *const u8, len: usize) -> Option<&'a str> {
    if p.is_null() || len > isize::MAX as usize {
        return None;
    }
    str::from_utf8(unsafe { slice::from_raw_parts(p, len) }).ok()
}

#[no_mangle]
pub unsafe extern "C" fn rq_replay_directory_report_index_header(
    format: *const u8,
    format_len: usize,
    layout: *const u8,
    layout_len: usize,
    version: f64,
    shapes: u32,
    count: usize,
    arrivals: isize,
) -> Code {
    let (Some(format), Some(layout)) = (unsafe { text(format, format_len) }, unsafe {
        text(layout, layout_len)
    }) else {
        return ARGUMENT;
    };
    header(format, layout, version, shapes, count, arrivals)
}

#[no_mangle]
pub extern "C" fn rq_replay_directory_report_index_open() -> *mut c_void {
    Box::into_raw(Box::<ReportIndex>::default()).cast()
}

#[no_mangle]
pub unsafe extern "C" fn rq_replay_directory_report_index_admit(
    owner: *mut c_void,
    file: *const u8,
    file_len: usize,
    digest: *const u8,
    digest_len: usize,
) -> Code {
    if owner.is_null() {
        return ARGUMENT;
    }
    let (Some(file), Some(digest)) = (unsafe { text(file, file_len) }, unsafe {
        text(digest, digest_len)
    }) else {
        return ARGUMENT;
    };
    unsafe { (&mut *owner.cast::<ReportIndex>()).admit(file, digest) }
}

#[no_mangle]
pub unsafe extern "C" fn rq_replay_directory_report_index_close(owner: *mut c_void) {
    if !owner.is_null() {
        unsafe {
            drop(Box::from_raw(owner.cast::<ReportIndex>()));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn header_preserves_failure_precedence_and_maximum() {
        let h = |version, shapes, count, arrivals| {
            header(
                "rhythmquake-replay",
                "files-v1",
                version,
                shapes,
                count,
                arrivals,
            )
        };
        assert_eq!(h(2.0, 15, 0, -1), FORMAT);
        assert_eq!(h(3.0, 7, 0, -1), FORMAT);
        assert_eq!(h(3.0, 15, 0, -1), CARDINALITY);
        assert_eq!(h(3.0, 15, 1001, 1001), CARDINALITY);
        assert_eq!(h(3.0, 15, 1000, 999), ARRIVALS);
        assert_eq!(h(3.0, 15, 1000, 1000), 0);
    }

    #[test]
    fn exact_ascii_path_digest_and_identity_are_required() {
        let mut index = ReportIndex::default();
        let sha = "a0".repeat(32);
        let file = |n: &str, hash: &str| format!("reports/{n}_{hash}.json");
        assert_eq!(index.admit(&file("0012", &sha), &sha), 0);
        assert_eq!(index.admit(&file("0012", &sha), &sha), ROW);
        assert_eq!(index.admit(&file("0000", &sha), &sha), 0);
        assert_eq!(index.admit(&file("0000", &sha), ""), ROW);
        assert_eq!(index.admit(&file("12345", &sha), &sha), ROW);
        assert_eq!(index.admit(&file("１２", &sha), &sha), ROW);
        assert_eq!(
            index.admit(&file("9999", &sha.to_uppercase()), &sha.to_uppercase()),
            ROW
        );
        assert_eq!(index.admit(&(file("9999", &sha) + "\n"), &sha), ROW);
    }
}
