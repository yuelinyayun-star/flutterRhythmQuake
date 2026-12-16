//! Bounded process-local, single-producer-engine FIFO for Android hosted station frames.
//! Archive admission is deliberately not an argument to publish(). No JNI or Dart ports.
use std::{
    collections::VecDeque,
    ptr,
    sync::Mutex,
    time::{Duration, Instant},
};
const MAX_PACKET: usize = 16 * 1024 * 1024;
const MAX_TOTAL: usize = 64 * 1024 * 1024;
const MAX_COUNT: usize = 512;
struct Bus {
    epoch: u64,
    nied_physical_generation: Option<u64>,
    bytes: usize,
    frames: VecDeque<Vec<u8>>,
}
static BUS: Mutex<Bus> = Mutex::new(Bus {
    epoch: 0,
    nied_physical_generation: None,
    bytes: 0,
    frames: VecDeque::new(),
});
impl Bus {
    fn begin(&mut self) -> u64 {
        self.epoch = self.epoch.wrapping_add(1).max(1);
        self.nied_physical_generation = None;
        self.bytes = 0;
        self.frames.clear();
        self.epoch
    }
    fn publish(&mut self, e: u64, data: &[u8]) -> i32 {
        if e == 0 || e != self.epoch {
            return -1;
        }
        if data.is_empty() || data.len() > MAX_PACKET {
            return -2;
        }
        if self.frames.len() >= MAX_COUNT || self.bytes + data.len() > MAX_TOTAL {
            return -3;
        }
        self.bytes += data.len();
        self.frames.push_back(data.to_vec());
        1
    }
}
// Consumer presence is independent from station packet/recording timing. Only
// a live Dart subscriber polls read(); before that retain the latest views.
static READER: Mutex<Option<Instant>> = Mutex::new(None);
#[no_mangle]
pub extern "C" fn rq_hosted_bus_reader_recent() -> i32 {
    match READER.lock() {
        Ok(t) => i32::from(t.is_some_and(|s| s.elapsed() < Duration::from_secs(2))),
        Err(_) => -4,
    }
}
#[no_mangle]
pub extern "C" fn rq_hosted_bus_begin() -> u64 {
    BUS.lock().map(|mut b| b.begin()).unwrap_or(0)
}
#[no_mangle]
pub unsafe extern "C" fn rq_hosted_bus_publish(e: u64, src: *const u8, n: u32) -> i32 {
    if src.is_null() || n == 0 || n as usize > MAX_PACKET {
        return -2;
    }
    let data = unsafe { std::slice::from_raw_parts(src, n as usize) };
    BUS.lock().map(|mut b| b.publish(e, data)).unwrap_or(-4)
}
#[no_mangle]
pub extern "C" fn rq_hosted_bus_epoch() -> u64 {
    BUS.lock().map(|b| b.epoch).unwrap_or(0)
}
// A latest-state request from the reader to the producer. Never enqueue
// control messages in the one-way station display FIFO.
#[no_mangle]
pub extern "C" fn rq_hosted_bus_set_nied_physical(epoch: u64, generation: u64, enabled: u8) -> i32 {
    let Ok(mut bus) = BUS.lock() else { return -4 };
    if epoch == 0 || epoch != bus.epoch {
        return 0;
    }
    if enabled != 0 {
        bus.nied_physical_generation = Some(generation);
    } else if generation == 0 || bus.nied_physical_generation == Some(generation) {
        bus.nied_physical_generation = None;
    }
    1
}

#[no_mangle]
pub extern "C" fn rq_hosted_bus_nied_physical(epoch: u64, generation: u64) -> i32 {
    let Ok(bus) = BUS.lock() else { return -4 };
    i32::from(bus.epoch == epoch && bus.nied_physical_generation == Some(generation))
}

/// The epoch is copied while holding the same mutex as the bytes, including
/// empty reads. After an asynchronous decode the reader may discard an old epoch.
/// Positive value: needed/written bytes. A short buffer never consumes a frame.
#[no_mangle]
pub unsafe extern "C" fn rq_hosted_bus_read(dst: *mut u8, cap: u32, epoch: *mut u64) -> i32 {
    if let Ok(mut t) = READER.lock() {
        *t = Some(Instant::now())
    } else {
        return -4;
    }
    let Ok(mut b) = BUS.lock() else { return -4 };
    if !epoch.is_null() {
        unsafe {
            *epoch = b.epoch;
        }
    }
    let Some(head) = b.frames.front() else {
        return 0;
    };
    let n = head.len();
    if dst.is_null() || (cap as usize) < n {
        return n as i32;
    }
    unsafe { ptr::copy_nonoverlapping(head.as_ptr(), dst, n) }
    b.frames.pop_front();
    b.bytes -= n;
    n as i32
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn ordered_exact_bytes_epoch_and_short_buffer() {
        let e = rq_hosted_bus_begin();
        assert!(e > 0);
        let a = [0, 128, 255];
        let b = [99];
        unsafe {
            assert_eq!(rq_hosted_bus_publish(e, a.as_ptr(), 3), 1);
            assert_eq!(rq_hosted_bus_publish(e, b.as_ptr(), 1), 1);
            let mut dst = [0; 3];
            assert_eq!(rq_hosted_bus_read(dst.as_mut_ptr(), 2, ptr::null_mut()), 3);
            assert_eq!(dst, [0; 3]);
            assert_eq!(rq_hosted_bus_read(dst.as_mut_ptr(), 3, ptr::null_mut()), 3);
            assert_eq!(a, dst);
            assert_eq!(rq_hosted_bus_read(dst.as_mut_ptr(), 3, ptr::null_mut()), 1);
            assert_eq!(dst[0], 99);
            assert_eq!(rq_hosted_bus_read(dst.as_mut_ptr(), 3, ptr::null_mut()), 0);
            assert_eq!(rq_hosted_bus_publish(e, a.as_ptr(), 3), 1);
            let new = rq_hosted_bus_begin();
            assert_ne!(e, new);
            let mut actual = 0;
            assert_eq!(rq_hosted_bus_read(dst.as_mut_ptr(), 3, &mut actual), 0);
            assert_eq!(actual, new);
            assert_eq!(rq_hosted_bus_epoch(), new);
            assert_eq!(rq_hosted_bus_publish(e, a.as_ptr(), 3), -1);
            assert_eq!(rq_hosted_bus_publish(new, std::ptr::null(), 0), -2);
        }
    }
    #[test]
    fn overload_explicit_no_eviction() {
        let mut b = Bus {
            epoch: 1,
            nied_physical_generation: None,
            bytes: 0,
            frames: VecDeque::new(),
        };
        for _ in 0..MAX_COUNT {
            assert_eq!(b.publish(1, &[7]), 1)
        }
        assert_eq!(b.publish(1, &[3]), -3);
        assert_eq!(b.frames.len(), MAX_COUNT);
        assert_eq!(b.frames.front().unwrap(), &[7]);
    }
}
