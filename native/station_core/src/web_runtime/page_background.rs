//! Page-background preference policy for Web. UI retains only display name/pixels.
use base64::{engine::general_purpose::STANDARD, Engine as _};
use std::cell::RefCell;
use std::collections::HashMap;
const LIMIT: usize = 2 * 1024 * 1024;
const SET: u8 = 1;
const RESTORE: u8 = 2;
const ENABLE: u8 = 3;
const CLEAR: u8 = 4;
const SET_STEPS: &[u8] = &[1, 2, 3, 4, 10];
const RESTORE_STEPS: &[u8] = &[1, 5, 11];
const ENABLE_STEPS: &[u8] = &[1, 4, 11];
const CLEAR_STEPS: &[u8] = &[1, 6, 7, 5, 12];
struct Tx {
    plan: u8,
    next: usize,
}
#[derive(Default)]
struct State {
    enabled: bool,
    has: bool,
    rev: u64,
    cursor: u32,
    work: HashMap<u32, Tx>,
}
impl State {
    fn begin(&mut self, op: u8, size: usize) -> u32 {
        match op {
            SET if (1..=LIMIT).contains(&size) => {}
            RESTORE => {
                self.enabled = false;
            }
            ENABLE if self.has => {
                self.enabled = true;
            }
            CLEAR => {}
            _ => return 0,
        }
        loop {
            self.cursor = self.cursor.wrapping_add(1).max(1);
            if !self.work.contains_key(&self.cursor) {
                break;
            }
        }
        self.work.insert(self.cursor, Tx { plan: op, next: 0 });
        self.cursor
    }
    fn advance(&mut self, t: u32) -> u32 {
        let Some(tx) = self.work.get_mut(&t) else {
            return u32::MAX;
        };
        let seq = match tx.plan {
            SET => SET_STEPS,
            RESTORE => RESTORE_STEPS,
            ENABLE => ENABLE_STEPS,
            CLEAR => CLEAR_STEPS,
            _ => return u32::MAX,
        };
        let op = seq[tx.next];
        tx.next += 1;
        if tx.next == seq.len() {
            match op {
                10 => {
                    self.enabled = true;
                    self.has = true;
                }
                12 => {
                    self.enabled = false;
                    self.has = false;
                }
                _ => {}
            }
            self.rev = self.rev.wrapping_add(1);
            self.work.remove(&t);
        }
        op.into()
    }
    fn failure(&mut self, t: u32) -> bool {
        self.work
            .remove(&t)
            .is_some_and(|x| x.plan == SET && x.next > 1)
    }
    fn loaded(&mut self, len: usize) {
        self.has = len != 0;
        if !self.has {
            self.enabled = false;
        }
        self.rev = self.rev.wrapping_add(1)
    }
}
#[derive(Default)]
struct Registry {
    ids: u32,
    a: HashMap<u32, State>,
}
thread_local! {static M:RefCell<Registry>=RefCell::new(Registry::default());}
#[no_mangle]
pub extern "C" fn rq_pagebg_open_v1() -> u32 {
    M.with(|m| {
        let mut r = m.borrow_mut();
        loop {
            r.ids = r.ids.wrapping_add(1).max(1);
            let id = r.ids;
            if let std::collections::hash_map::Entry::Vacant(e) = r.a.entry(id) {
                e.insert(State::default());
                return id;
            }
        }
    })
}
#[no_mangle]
pub extern "C" fn rq_pagebg_close_v1(id: u32) {
    M.with(|m| {
        m.borrow_mut().a.remove(&id);
    });
}
/// 0 read flags, 1 begin mutation, 2 next command, 3 release failed mutation,
/// 4 loaded enabled preference, 5 finish load, 6 count pending. Missing handle = explicit error.
#[no_mangle]
pub extern "C" fn rq_pagebg_op_v1(id: u32, phase: u32, a: u32, b: u32) -> u32 {
    M.with(|m| {
        let mut r = m.borrow_mut();
        let Some(s) = r.a.get_mut(&id) else {
            return u32::MAX;
        };
        match phase {
            0 => (s.enabled as u32) | ((s.has as u32) << 1),
            1 => s.begin(a as u8, b as usize),
            2 => s.advance(a),
            3 => s.failure(a) as u32,
            4 => {
                s.enabled = a != 0;
                0
            }
            5 => {
                s.loaded(a as usize);
                0
            }
            6 => s.work.len() as u32,
            _ => u32::MAX,
        }
    })
}
#[no_mangle]
pub extern "C" fn rq_pagebg_revision_v1(id: u32) -> u64 {
    M.with(|m| m.borrow().a.get(&id).map_or(u64::MAX, |x| x.rev))
}
#[repr(C)]
struct Out {
    ptr: u32,
    len: u32,
}
thread_local! {static CODEC:RefCell<(Vec<u8>,Vec<u8>,Out)>=const{RefCell::new((Vec::new(),Vec::new(),Out{ptr:0,len:0}))};}
#[no_mangle]
pub extern "C" fn rq_pagebg_reserve_v1(len: usize) -> *mut u8 {
    CODEC.with(|r| {
        let mut a = r.borrow_mut();
        let b = &mut a.0;
        let extra = len.saturating_sub(b.len());
        if extra != 0 && b.try_reserve_exact(extra).is_err() {
            return std::ptr::null_mut();
        }
        b.resize(len, 0);
        b.as_mut_ptr()
    })
}
fn decode_saved(s: &[u8]) -> Option<Vec<u8>> {
    // Dart's Base64Decoder accepts URL-safe aliases and percent-escaped padding.
    let mut buf = Vec::new();
    let mut data = s;
    if s.iter().any(|b| matches!(b, b'%' | b'-' | b'_')) {
        buf.reserve(s.len());
        let mut i = 0;
        while i < s.len() {
            match s[i] {
                b'-' => buf.push(b'+'),
                b'_' => buf.push(b'/'),
                b'%' => {
                    if i + 2 >= s.len() || s[i + 1] != b'3' || !matches!(s[i + 2], b'D' | b'd') {
                        return None;
                    }
                    buf.push(b'=');
                    i += 2;
                }
                b => buf.push(b),
            }
            i += 1
        }
        data = &buf;
    }
    STANDARD.decode(data).ok()
}
#[no_mangle]
pub extern "C" fn rq_pagebg_codec_v1(enc: u32) -> *const u8 {
    CODEC.with(|r| {
        let mut cell = r.borrow_mut();
        let (input, out, meta) = &mut *cell;
        match enc {
            1 => *out = STANDARD.encode(&*input).into_bytes(),
            0 => match decode_saved(input) {
                Some(x) => *out = x,
                None => return std::ptr::null(),
            },
            _ => return std::ptr::null(),
        };
        *meta = Out {
            ptr: out.as_ptr() as usize as u32,
            len: out.len() as u32,
        };
        (meta as *const Out).cast()
    })
}
#[no_mangle]
pub extern "C" fn rq_pagebg_release_v1() {
    CODEC.with(|r| {
        let mut x = r.borrow_mut();
        let (a, b, c) = &mut *x;
        for t in [a, b] {
            if t.capacity() > 32768 {
                *t = Vec::new()
            } else {
                t.clear()
            }
        }
        *c = Out { ptr: 0, len: 0 };
    });
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn boundaries_do_not_limit_loading() {
        let mut s = State::default();
        assert_eq!(s.begin(SET, 0), 0);
        assert_ne!(s.begin(SET, LIMIT), 0);
        assert_eq!(s.begin(SET, LIMIT + 1), 0);
        s.loaded(LIMIT + 1);
        assert!(s.has);
    }
    #[test]
    fn individual_events_run_to_completion_in_real_order() {
        let mut s = State::default();
        let a = s.begin(SET, 2);
        assert_eq!(s.advance(a), 1);
        let b = s.begin(RESTORE, 0);
        for x in RESTORE_STEPS {
            assert_eq!(s.advance(b), u32::from(*x))
        }
        assert!(!s.enabled);
        for x in &SET_STEPS[1..] {
            assert_eq!(s.advance(a), u32::from(*x))
        }
        assert!(s.enabled && s.has);
        assert_eq!(s.rev, 2);
        assert!(s.work.is_empty());
    }
    #[test]
    fn acquisition_errors_are_not_suppressed() {
        let mut s = State::default();
        let t = s.begin(SET, 1);
        s.advance(t);
        assert!(!s.failure(t));
        let t = s.begin(SET, 1);
        s.advance(t);
        s.advance(t);
        assert!(s.failure(t));
        assert_eq!(s.rev, 0);
        assert!(s.work.is_empty());
    }
    #[test]
    fn enable_is_immediate_even_if_prefs_fails() {
        let mut s = State::default();
        s.loaded(3);
        let t = s.begin(ENABLE, 0);
        assert!(s.enabled);
        s.advance(t);
        s.advance(t);
        assert!(!s.failure(t));
        assert!(s.enabled);
        assert_eq!(s.rev, 1);
    }
    #[test]
    fn clear_retires_after_three_operations() {
        let mut s = State::default();
        s.loaded(3);
        s.enabled = true;
        let t = s.begin(CLEAR, 0);
        for &n in &CLEAR_STEPS[..4] {
            assert_eq!(s.advance(t), u32::from(n));
            assert!(s.has && s.enabled)
        }
        assert_eq!(s.advance(t), 12);
        assert!(!s.has && !s.enabled);
        assert_eq!(s.work.len(), 0);
    }
}

const STORAGE_KEYS: &[u8] =
    b"page_background_use_custom\npage_background_custom_name\npage_background_custom_bytes_web";
#[no_mangle]
pub extern "C" fn rq_pagebg_keys_v1() -> *const u8 {
    STORAGE_KEYS.as_ptr()
}
#[no_mangle]
pub extern "C" fn rq_pagebg_keys_len_v1() -> usize {
    STORAGE_KEYS.len()
}
