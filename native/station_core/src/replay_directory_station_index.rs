use std::{collections::HashSet, ffi::c_void, slice, str};

#[derive(Default)]
struct Index {
    identities: HashSet<(String, u8)>,
    count: usize,
}
const KINDS: [&str; 7] = ["nied", "snet", "kma", "cwa", "seisjs", "palert", "lpgm"];
const OUTPUT_BYTES: usize = 8 + 1 + 64;
const FORMAT: u32 = 1;
const INTEGER: u32 = 2;
const ARGUMENT: u32 = 3;

impl Index {
    fn push(&mut self, name: &str, out: &mut [u8]) -> Result<(), u32> {
        let base = name
            .strip_suffix(".json.gz")
            .or_else(|| name.strip_suffix(".json"))
            .ok_or(FORMAT)?;
        let mut parts = base.split('_');
        let digits = parts.next().ok_or(FORMAT)?;
        let model = parts.next().ok_or(FORMAT)?;
        let digest = parts.next().ok_or(FORMAT)?;
        let kind = KINDS.iter().position(|n| *n == model).ok_or(FORMAT)? as u8;
        if parts.next().is_some()
            || digits.is_empty()
            || !digits.bytes().all(|b| b.is_ascii_digit())
            || digest.len() != 64
            || !digest
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        {
            return Err(FORMAT);
        }
        // The old identity used the original digits, not the parsed timestamp.
        // Different zero padding still indexes distinct directory entries.
        if !self.identities.insert((digits.to_owned(), kind)) {
            return Err(FORMAT);
        }
        let micros = digits.parse::<i64>().map_err(|_| INTEGER)?;
        out[..8].copy_from_slice(&micros.to_le_bytes());
        out[8] = kind;
        out[9..].copy_from_slice(digest.as_bytes());
        self.count += 1;
        Ok(())
    }
}

#[no_mangle]
pub extern "C" fn rq_replay_directory_station_index_open() -> *mut c_void {
    Box::into_raw(Box::<Index>::default()).cast()
}

#[no_mangle]
pub unsafe extern "C" fn rq_replay_directory_station_index_push(
    owner: *mut c_void,
    name: *const u8,
    len: usize,
    out: *mut u8,
    out_len: usize,
) -> u32 {
    if owner.is_null() || name.is_null() || out.is_null() || out_len != OUTPUT_BYTES {
        return ARGUMENT;
    }
    let owner = unsafe { &mut *owner.cast::<Index>() };
    let Ok(name) = str::from_utf8(unsafe { slice::from_raw_parts(name, len) }) else {
        return FORMAT;
    };
    let out = unsafe { slice::from_raw_parts_mut(out, OUTPUT_BYTES) };
    owner.push(name, out).err().unwrap_or(0)
}

#[no_mangle]
pub unsafe extern "C" fn rq_replay_directory_station_index_count(owner: *mut c_void) -> usize {
    if owner.is_null() {
        return usize::MAX;
    }
    unsafe { (*owner.cast::<Index>()).count }
}

#[no_mangle]
pub unsafe extern "C" fn rq_replay_directory_station_index_close(owner: *mut c_void) {
    if !owner.is_null() {
        unsafe {
            drop(Box::from_raw(owner.cast::<Index>()));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_names_and_keeps_the_textual_identity() {
        let mut i = Index::default();
        let mut out = [0; OUTPUT_BYTES];
        let name = |key: &str, kind: &str, extension: &str| {
            format!("{key}_{kind}_{}.{extension}", "a0".repeat(32))
        };
        assert_eq!(i.push(&name("001", "nied", "json.gz"), &mut out), Ok(()));
        assert_eq!(i64::from_le_bytes(out[..8].try_into().unwrap()), 1);
        assert_eq!(out[8], 0);
        assert_eq!(&out[9..], "a0".repeat(32).as_bytes());
        assert_eq!(i.push(&name("001", "nied", "json"), &mut out), Err(FORMAT));
        assert_eq!(i.push(&name("1", "nied", "json"), &mut out), Ok(()));
        assert_eq!(i.push(&name("1", "kma", "json"), &mut out), Ok(()));
        assert_eq!(i.push(&name("1", "NIED", "json"), &mut out), Err(FORMAT));
        assert_eq!(i.push(&name("1", "nied", "json\n"), &mut out), Err(FORMAT));
        assert_eq!(
            i.push(&name("9223372036854775808", "nied", "json"), &mut out),
            Err(INTEGER)
        );
        assert_eq!(i.count, 3);
    }
}
