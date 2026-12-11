//! Opaque immutable latest-frame transport. The Dart codec owns the schema.
use std::{
    ffi::c_void,
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc, Mutex,
    },
    time::{Duration, Instant},
};

const MAX_BYTES: usize = 16 * 1024 * 1024;

#[derive(Default)]
struct Bridge {
    registration: u64,
    next_registration: u64,
    latest: Option<Snapshot>,
    lease: Lease,
}

static BRIDGE: Mutex<Bridge> = Mutex::new(Bridge {
    registration: 0,
    next_registration: 0,
    latest: None,
    lease: Lease::EMPTY,
});
static VERSION: AtomicU64 = AtomicU64::new(0);

#[no_mangle]
pub extern "C" fn rq_nied_latest_register() -> u64 {
    let mut bridge = BRIDGE.lock().unwrap_or_else(|e| e.into_inner());
    let Some(registration) = bridge.next_registration.checked_add(1) else {
        return 0;
    };
    bridge.next_registration = registration;
    bridge.registration = registration;
    bridge.latest = None;
    bridge.lease = Lease::EMPTY;
    registration
}

#[no_mangle]
pub extern "C" fn rq_nied_latest_unregister(registration: u64) {
    let mut bridge = BRIDGE.lock().unwrap_or_else(|e| e.into_inner());
    if bridge.registration == registration {
        bridge.registration = 0;
        bridge.latest = None;
        bridge.lease = Lease::EMPTY;
    }
}

#[no_mangle]
pub extern "C" fn rq_nied_latest_available() -> i32 {
    i32::from(
        BRIDGE
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .registration
            != 0,
    )
}

#[no_mangle]
pub extern "C" fn rq_nied_latest_version() -> u64 {
    VERSION.load(Ordering::Acquire)
}

#[no_mangle]
pub unsafe extern "C" fn rq_nied_latest_publish(bytes: *const u8, len: usize) -> i32 {
    unsafe { rq_nied_latest_publish_keyed(bytes, len, 0, 0) }
}

#[no_mangle]
pub unsafe extern "C" fn rq_nied_latest_publish_keyed(
    bytes: *const u8,
    len: usize,
    generation: u64,
    source: u32,
) -> i32 {
    if bytes.is_null() || len == 0 || len > MAX_BYTES {
        return 0;
    }
    let snapshot: Arc<[u8]> = unsafe { std::slice::from_raw_parts(bytes, len) }.into();
    let mut bridge = BRIDGE.lock().unwrap_or_else(|e| e.into_inner());
    if bridge.registration == 0 {
        return 0;
    }
    let Some(version) = VERSION.load(Ordering::Relaxed).checked_add(1) else {
        return 0;
    };
    let key = key(generation, source);
    if bridge.latest.as_ref().is_some_and(|old| old.key != key) {
        bridge.lease.request = None;
        bridge.lease.read = None;
        bridge.lease.ack = None;
        bridge.lease.pending_since = None;
    }
    let now = Instant::now();
    if bridge.lease.ack.is_some() {
        bridge.lease.pending_since.get_or_insert(now);
    }
    bridge.latest = Some(Snapshot {
        version,
        key,
        at: now,
        bytes: snapshot,
    });
    VERSION.store(version, Ordering::Release);
    1
}

/// Size query uses a null output. A replacement between query and copy returns
/// zero, so a reader never combines bytes from two different versions.
#[no_mangle]
pub unsafe extern "C" fn rq_nied_latest_read(
    registration: u64,
    version: u64,
    out: *mut c_void,
    capacity: usize,
) -> usize {
    let snapshot = {
        let mut bridge = BRIDGE.lock().unwrap_or_else(|e| e.into_inner());
        if registration == 0 || bridge.registration != registration {
            return 0;
        }
        match &bridge.latest {
            Some(frame) if frame.version == version => {
                let bytes = Arc::clone(&frame.bytes);
                let key = frame.key;
                if !out.is_null() && capacity >= bytes.len() {
                    bridge.lease.read = key.map(|key| (version, key));
                }
                bytes
            }
            _ => return 0,
        }
    };
    if !out.is_null() {
        if capacity < snapshot.len() {
            return 0;
        }
        unsafe { std::ptr::copy_nonoverlapping(snapshot.as_ptr(), out.cast(), snapshot.len()) };
    }
    snapshot.len()
}

/// A lease reserves only the replaceable display stream, never alerts or raw
/// frames. All freshness uses process monotonic time, not station timestamps.
const HEARTBEAT_TTL: Duration = Duration::from_millis(1800);
const PENDING_TTL: Duration = Duration::from_millis(1800);
const MAX_PENDING_VERSIONS: u64 = 4;
type Key = (u64, u32);

#[derive(Clone)]
struct Snapshot {
    version: u64,
    key: Option<Key>,
    at: Instant,
    bytes: Arc<[u8]>,
}

#[derive(Default)]
struct Lease {
    request: Option<Key>,
    heartbeat: Option<Instant>,
    read: Option<(u64, Key)>,
    ack: Option<u64>,
    pending_since: Option<Instant>,
}

impl Lease {
    const EMPTY: Self = Self {
        request: None,
        heartbeat: None,
        read: None,
        ack: None,
        pending_since: None,
    };

    fn fresh(at: Option<Instant>, now: Instant, ttl: Duration) -> bool {
        at.is_some_and(|at| now.saturating_duration_since(at) < ttl)
    }

    fn active(&self, key: Key, snapshot: Option<&Snapshot>, now: Instant) -> bool {
        self.request == Some(key)
            && Self::fresh(self.heartbeat, now, HEARTBEAT_TTL)
            && snapshot.is_some_and(|snapshot| {
                snapshot.key == Some(key)
                    && self.ack.is_some_and(|version| {
                        snapshot.version == version
                            || (snapshot.version.saturating_sub(version) <= MAX_PENDING_VERSIONS
                                && snapshot.version > version
                                && Self::fresh(self.pending_since, now, PENDING_TTL))
                    })
            })
    }
}

fn key(generation: u64, source: u32) -> Option<Key> {
    (generation > 0 && matches!(source, 1..=3)).then_some((generation, source))
}

#[no_mangle]
pub extern "C" fn rq_nied_latest_touch(registration: u64, visible: i32) {
    let mut bridge = BRIDGE.lock().unwrap_or_else(|e| e.into_inner());
    if registration == 0 || bridge.registration != registration {
        return;
    }
    if visible == 0 {
        bridge.lease = Lease::EMPTY;
    } else {
        // Delay alone is not a lifecycle event. can_bypass still denies
        // while this pulse is stale, but a late visible pulse preserves ACK.
        bridge.lease.heartbeat = Some(Instant::now());
    }
}

#[no_mangle]
pub extern "C" fn rq_nied_latest_request(registration: u64, generation: u64, source: u32) -> i32 {
    let Some(key) = key(generation, source) else {
        return 0;
    };
    let mut bridge = BRIDGE.lock().unwrap_or_else(|e| e.into_inner());
    if registration == 0
        || bridge.registration != registration
        || !Lease::fresh(bridge.lease.heartbeat, Instant::now(), HEARTBEAT_TTL)
    {
        return 0;
    }
    if bridge.lease.request != Some(key) {
        bridge.lease.request = Some(key);
        bridge.lease.ack = None;
        bridge.lease.pending_since = None;
    }
    1
}

#[no_mangle]
pub extern "C" fn rq_nied_latest_ack(
    registration: u64,
    version: u64,
    generation: u64,
    source: u32,
) -> i32 {
    let Some(key) = key(generation, source) else {
        return 0;
    };
    let mut bridge = BRIDGE.lock().unwrap_or_else(|e| e.into_inner());
    let now = Instant::now();
    if registration == 0
        || bridge.registration != registration
        || bridge.lease.request != Some(key)
        || !Lease::fresh(bridge.lease.heartbeat, now, HEARTBEAT_TTL)
        || bridge.lease.read != Some((version, key))
        || (bridge.lease.ack.is_none()
            && !bridge
                .latest
                .as_ref()
                .is_some_and(|latest| latest.version == version))
        || bridge.lease.ack.is_some_and(|ack| version <= ack)
    {
        return 0;
    }
    bridge.lease.ack = Some(version);
    bridge.lease.pending_since = bridge
        .latest
        .as_ref()
        .filter(|latest| latest.version > version)
        .map(|latest| latest.at);
    1
}

#[no_mangle]
pub extern "C" fn rq_nied_latest_release(registration: u64) {
    let mut bridge = BRIDGE.lock().unwrap_or_else(|e| e.into_inner());
    // 0 denotes a producer revocation (mode/source/recording transition).
    if registration == 0 || bridge.registration == registration {
        bridge.lease = Lease::EMPTY;
    }
}

#[no_mangle]
pub extern "C" fn rq_nied_latest_can_bypass(generation: u64, source: u32) -> i32 {
    let Some(key) = key(generation, source) else {
        return 0;
    };
    let mut bridge = BRIDGE.lock().unwrap_or_else(|e| e.into_inner());
    let now = Instant::now();
    let active = bridge.lease.active(key, bridge.latest.as_ref(), now);
    if !active
        && bridge.lease.request == Some(key)
        && Lease::fresh(bridge.lease.heartbeat, now, HEARTBEAT_TTL)
    {
        bridge.lease.ack = None;
        bridge.lease.pending_since = None;
    }
    i32::from(active)
}

/// Non-mutating diagnostics for opt-in Perfetto health markers.
#[no_mangle]
pub extern "C" fn rq_nied_latest_health(generation: u64, source: u32) -> i32 {
    let Some(key) = key(generation, source) else {
        return 1;
    };
    let bridge = BRIDGE.lock().unwrap_or_else(|e| e.into_inner());
    if bridge.registration == 0 {
        return 2;
    }
    let now = Instant::now();
    if !Lease::fresh(bridge.lease.heartbeat, now, HEARTBEAT_TTL) {
        return 3;
    }
    if bridge.lease.request != Some(key) {
        return 4;
    }
    let Some(ack) = bridge.lease.ack else {
        return 5;
    };
    let Some(snapshot) = &bridge.latest else {
        return 6;
    };
    if snapshot.key != Some(key) || snapshot.version < ack {
        return 6;
    }
    if snapshot.version == ack {
        return 0;
    }
    if snapshot.version - ack > MAX_PENDING_VERSIONS {
        return 7;
    }
    if !Lease::fresh(bridge.lease.pending_since, now, PENDING_TTL) {
        return 8;
    }
    0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_latest_version_is_readable_and_stale_owners_cannot_clear_it() {
        let first = rq_nied_latest_register();
        assert_eq!(unsafe { rq_nied_latest_publish([1u8].as_ptr(), 1) }, 1);
        let old = rq_nied_latest_version();
        let second = rq_nied_latest_register();
        assert_ne!(first, second);
        rq_nied_latest_unregister(first);
        assert_eq!(rq_nied_latest_available(), 1);
        assert_eq!(unsafe { rq_nied_latest_publish([2u8, 3].as_ptr(), 2) }, 1);
        let current = rq_nied_latest_version();
        assert!(current > old);
        assert_eq!(
            unsafe { rq_nied_latest_read(second, old, std::ptr::null_mut(), 0) },
            0
        );
        assert_eq!(
            unsafe { rq_nied_latest_read(first, current, std::ptr::null_mut(), 0) },
            0
        );
        assert_eq!(
            unsafe { rq_nied_latest_read(second, current, std::ptr::null_mut(), 0) },
            2
        );
        let mut bytes = [0u8; 2];
        assert_eq!(
            unsafe { rq_nied_latest_read(second, current, bytes.as_mut_ptr().cast(), 1) },
            0
        );
        assert_eq!(
            unsafe { rq_nied_latest_read(second, current, bytes.as_mut_ptr().cast(), 2) },
            2
        );
        assert_eq!(bytes, [2, 3]);
        rq_nied_latest_unregister(second);
        assert_eq!(rq_nied_latest_available(), 0);
        assert_eq!(unsafe { rq_nied_latest_publish([4u8].as_ptr(), 1) }, 0);
        let r = rq_nied_latest_register();
        let payload = [32u8, 0, 255];
        let publish = |generation, source| unsafe {
            rq_nied_latest_publish_keyed(payload.as_ptr(), payload.len(), generation, source)
        };
        assert_eq!(publish(7, 1), 1);
        let version = rq_nied_latest_version();
        assert_eq!(rq_nied_latest_request(r, 7, 1), 0);
        rq_nied_latest_touch(r, 1);
        assert_eq!(rq_nied_latest_request(r, 7, 4), 0);
        assert_eq!(rq_nied_latest_request(r, 7, 1), 1);
        assert_eq!(rq_nied_latest_can_bypass(7, 1), 0);
        assert_eq!(rq_nied_latest_ack(r, version, 7, 1), 0);
        let mut buffer = [0u8; 3];
        assert_eq!(
            unsafe { rq_nied_latest_read(r, version, buffer.as_mut_ptr().cast(), 3) },
            3
        );
        assert_eq!(rq_nied_latest_ack(r, version, 7, 2), 0);
        assert_eq!(rq_nied_latest_ack(r, version, 7, 1), 1);
        assert_eq!(rq_nied_latest_ack(r, version, 7, 1), 0);
        assert_eq!(rq_nied_latest_can_bypass(7, 1), 1);
        assert_eq!(rq_nied_latest_can_bypass(8, 1), 0);
        assert_eq!(rq_nied_latest_request(r, 7, 1), 1);
        assert_eq!(rq_nied_latest_can_bypass(7, 1), 1);
        {
            let mut bridge = BRIDGE.lock().unwrap();
            bridge.latest.as_mut().unwrap().at = Instant::now() - Duration::from_secs(10);
        }
        assert_eq!(rq_nied_latest_can_bypass(7, 1), 1);
        assert_eq!(publish(7, 1), 1);
        assert_eq!(rq_nied_latest_can_bypass(7, 1), 1);
        {
            let mut bridge = BRIDGE.lock().unwrap();
            bridge.lease.pending_since = Some(Instant::now() - PENDING_TTL);
        }
        // New publications cannot extend the original unapplied deadline.
        assert_eq!(publish(7, 1), 1);
        assert_eq!(rq_nied_latest_can_bypass(7, 1), 0);
        let stale = rq_nied_latest_version();
        assert_eq!(
            unsafe { rq_nied_latest_read(r, stale, buffer.as_mut_ptr().cast(), 3) },
            3
        );
        assert_eq!(publish(7, 1), 1);
        assert_eq!(rq_nied_latest_ack(r, stale, 7, 1), 0);
        let read_after_timeout = rq_nied_latest_version();
        assert_eq!(
            unsafe { rq_nied_latest_read(r, read_after_timeout, buffer.as_mut_ptr().cast(), 3) },
            3
        );
        assert_eq!(rq_nied_latest_ack(r, read_after_timeout, 7, 1), 1);
        assert_eq!(rq_nied_latest_can_bypass(7, 1), 1);
        for _ in 0..MAX_PENDING_VERSIONS {
            assert_eq!(publish(7, 1), 1);
            assert_eq!(rq_nied_latest_can_bypass(7, 1), 1);
        }
        assert_eq!(publish(7, 1), 1);
        assert_eq!(rq_nied_latest_can_bypass(7, 1), 0);
        let after_bound = rq_nied_latest_version();
        assert_eq!(
            unsafe { rq_nied_latest_read(r, after_bound, buffer.as_mut_ptr().cast(), 3) },
            3
        );
        assert_eq!(rq_nied_latest_ack(r, after_bound, 7, 1), 1);
        assert_eq!(rq_nied_latest_can_bypass(7, 1), 1);
        {
            let mut bridge = BRIDGE.lock().unwrap();
            bridge.lease.heartbeat = Some(Instant::now() - HEARTBEAT_TTL);
        }
        assert_eq!(rq_nied_latest_can_bypass(7, 1), 0);
        rq_nied_latest_touch(r, 1);
        assert_eq!(rq_nied_latest_can_bypass(7, 1), 1);
        rq_nied_latest_touch(r, 0);
        rq_nied_latest_touch(r, 1);
        assert_eq!(rq_nied_latest_can_bypass(7, 1), 0);
        assert_eq!(publish(8, 2), 1);
        let version = rq_nied_latest_version();
        assert_eq!(
            unsafe { rq_nied_latest_read(r, version, buffer.as_mut_ptr().cast(), 3) },
            3
        );
        assert_eq!(rq_nied_latest_request(r, 8, 2), 1);
        assert_eq!(rq_nied_latest_ack(r, version, 8, 2), 1);
        assert_eq!(rq_nied_latest_can_bypass(8, 2), 1);
        assert_eq!(rq_nied_latest_can_bypass(8, 3), 0);
        assert_eq!(publish(8, 3), 1);
        let yahoo_version = rq_nied_latest_version();
        assert_eq!(rq_nied_latest_can_bypass(8, 2), 0);
        assert_eq!(rq_nied_latest_can_bypass(8, 3), 0);
        assert_eq!(rq_nied_latest_request(r, 8, 3), 1);
        assert_eq!(rq_nied_latest_ack(r, version, 8, 3), 0);
        assert_eq!(
            unsafe { rq_nied_latest_read(r, yahoo_version, buffer.as_mut_ptr().cast(), 3) },
            3
        );
        assert_eq!(rq_nied_latest_ack(r, yahoo_version, 8, 1), 0);
        assert_eq!(rq_nied_latest_ack(r, yahoo_version, 8, 2), 0);
        assert_eq!(rq_nied_latest_ack(r, yahoo_version, 8, 3), 1);
        assert_eq!(rq_nied_latest_can_bypass(8, 3), 1);
        assert_eq!(rq_nied_latest_can_bypass(8, 1), 0);
        assert_eq!(rq_nied_latest_can_bypass(8, 2), 0);
        assert_eq!(rq_nied_latest_can_bypass(9, 3), 0);
        rq_nied_latest_release(0);
        assert_eq!(rq_nied_latest_can_bypass(8, 3), 0);
        assert_eq!(rq_nied_latest_can_bypass(8, 2), 0);
        rq_nied_latest_touch(r, 0);
        assert_eq!(rq_nied_latest_request(r, 8, 2), 0);
        rq_nied_latest_unregister(r);
    }
}
