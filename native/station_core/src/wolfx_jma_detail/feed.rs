use super::{projection, reports, MAX_INPUT};
use crate::unified_event_sort;
use crate::wolfx_policy::{rq_wolfx_detail_fresh, rq_wolfx_detail_lpgm_current, DetailHistory};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::{ptr, slice};

type Key = Vec<u16>;

// Matches DetailRead and DetailResponse in wolfx_jma_session_portable.dart.
// Only the host owns the timer, pending Future and injected wall clock.
#[no_mangle]
pub extern "C" fn rq_wolfx_feed_read(
    manual: bool,
    running: bool,
    pending: bool,
    age_us: i64,
) -> u32 {
    if !manual && !running {
        0 // unavailable
    } else if pending {
        1 // join, even across a rapid stop/start
    } else if rq_wolfx_detail_fresh(age_us) {
        2 // snapshot
    } else if manual {
        3 // fetch
    } else {
        0
    }
}

#[no_mangle]
pub extern "C" fn rq_wolfx_feed_response(current: bool, status: i32) -> u32 {
    match (current, status) {
        (false, _) => 0,  // stale generation
        (true, 304) => 1, // refresh age only
        (true, 200) => 2, // decode and update ETag after callbacks
        _ => 3,           // leave cache untouched
    }
}

fn key(row: &Value) -> Option<Key> {
    let event = row["eventId"].as_str()?;
    let report = row["report"]["id"].as_str()?;
    let len = event.encode_utf16().count();
    let mut key = vec![len as u16, (len >> 16) as u16];
    key.extend(event.encode_utf16());
    key.extend(report.encode_utf16());
    Some(key)
}

struct Candidate {
    key: Key,
    lpgm: bool,
    canceled: bool,
    level: i64,
}

#[derive(Default)]
struct Batch {
    digest: Option<String>,
    observations: HashMap<Key, usize>,
    candidates: Vec<Candidate>,
    live: bool,
}

#[derive(Default)]
struct Feed {
    history: DetailHistory,
    observations: HashMap<Key, usize>,
    digest: Option<String>,
    initialized: bool,
    batch: Batch,
}

impl Feed {
    fn prepare(&mut self, bytes: &[u8], live: bool) -> Option<Value> {
        let root: Value = serde_json::from_slice(bytes).ok()?;
        root["events"].as_array()?;
        let digest = root["md5"].as_str().map(str::to_owned);
        if digest.as_ref().is_some_and(|s| !s.is_empty()) && digest == self.digest {
            return Some(Value::Null);
        }
        let mut batch = Batch {
            digest,
            live,
            ..Batch::default()
        };
        let mut events = Vec::new();
        // Negative references reuse the previous Dart object at !index.
        let mut refs = Vec::new();
        for row in reports(&root)?["reports"].as_array()? {
            let key = key(row)?;
            let previous = self.observations.get(&key);
            let mut observe = |index: i64| {
                let slot = *batch.observations.entry(key.clone()).or_insert(refs.len());
                if slot == refs.len() {
                    refs.push(index);
                } else {
                    refs[slot] = index;
                }
            };
            if let Some(index) = previous {
                observe(!(*index as i64));
            }
            let lpgm = row["report"]["product"] == "VXSE62";
            let publish = live && !self.history.contains(&key);
            if !publish && (previous.is_some() || lpgm) {
                continue;
            }
            let Some(event) = projection::project(row, !self.initialized).ok()? else {
                if publish {
                    self.history.add(&key);
                }
                continue;
            };
            let canceled = event["isCanceled"] == true;
            let observed = !lpgm && !canceled && event["warnArea"] != "";
            if observed {
                observe(events.len() as i64);
            }
            if publish || observed {
                batch.candidates.push(Candidate {
                    key,
                    lpgm,
                    canceled,
                    level: event["jmaLpgmBulletin"]["maxLgInt"].as_i64().unwrap_or(0),
                });
                events.push(event);
            }
        }
        self.batch = batch;
        Some(json!({"events": events, "observations": refs, "digest": self.batch.digest}))
    }

    // DateTime is local for ordinary bulletins and may be UTC for VXSE62.
    // The host supplies the decoded instants and the injected clock per row.
    fn order(&mut self, times: &mut [i64]) -> Option<usize> {
        if times.len() != self.batch.candidates.len() * 2 {
            return None;
        }
        let mut pending = Vec::new();
        for (index, item) in self.batch.candidates.iter().enumerate() {
            if !self.batch.live || self.history.contains(&item.key) {
                continue;
            }
            let stamp = times[index * 2];
            let now = times[index * 2 + 1];
            if item.lpgm
                && (stamp == i64::MIN
                    || !rq_wolfx_detail_lpgm_current(
                        now.saturating_sub(stamp),
                        item.canceled,
                        item.level,
                    ))
            {
                self.history.add(&item.key);
            } else {
                pending.push((index, i128::from(stamp)));
            }
        }
        self.observations = std::mem::take(&mut self.batch.observations);
        unified_event_sort::sort(&mut pending);
        for (out, (index, _)) in times.iter_mut().zip(&pending) {
            *out = *index as i64;
        }
        Some(pending.len())
    }
}

/// # Safety
/// A reused feed can supply its retained snapshot keys after the old history
/// was released. The optional buffer is borrowed for this call only.
#[no_mangle]
pub unsafe extern "C" fn rq_wolfx_feed_open_v1(
    input: *const u8,
    len: usize,
) -> *mut std::ffi::c_void {
    let mut feed = Feed::default();
    if len != 0 {
        if input.is_null() || len > isize::MAX as usize {
            return ptr::null_mut();
        }
        let bytes = unsafe { slice::from_raw_parts(input, len) };
        let Ok((initialized, digest, rows)) =
            serde_json::from_slice::<(bool, Option<String>, Vec<Value>)>(bytes)
        else {
            return ptr::null_mut();
        };
        feed.initialized = initialized;
        feed.digest = digest;
        for (index, row) in rows.iter().enumerate() {
            let Some(key) = key(row) else {
                return ptr::null_mut();
            };
            feed.observations.insert(key, index);
        }
    }
    Box::into_raw(Box::new(feed)).cast()
}

/// # Safety
/// Consume a live feed once, outside any active FFI call.
#[no_mangle]
pub unsafe extern "C" fn rq_wolfx_feed_close(handle: *mut std::ffi::c_void) {
    if !handle.is_null() {
        drop(unsafe { Box::from_raw(handle.cast::<Feed>()) });
    }
}

/// # Safety
/// The feed is exclusively borrowed. Input is readable for len bytes, out_len
/// is writable. Release the returned bytes with rq_wolfx_jma_detail_free.
#[no_mangle]
pub unsafe extern "C" fn rq_wolfx_feed_prepare(
    handle: *mut std::ffi::c_void,
    input: *const u8,
    len: usize,
    live: bool,
    out_len: *mut usize,
) -> *mut u8 {
    if input.is_null() || out_len.is_null() || len == 0 || len > MAX_INPUT {
        return ptr::null_mut();
    }
    std::panic::catch_unwind(|| {
        let feed = unsafe { handle.cast::<Feed>().as_mut() }?;
        let data = feed.prepare(unsafe { slice::from_raw_parts(input, len) }, live)?;
        let bytes = serde_json::to_vec(&data).ok()?.into_boxed_slice();
        unsafe { *out_len = bytes.len() };
        Some(Box::into_raw(bytes).cast::<u8>())
    })
    .ok()
    .flatten()
    .unwrap_or(ptr::null_mut())
}

/// # Safety
/// The feed and len signed timestamps are exclusively borrowed for this call.
#[no_mangle]
pub unsafe extern "C" fn rq_wolfx_feed_order(
    handle: *mut std::ffi::c_void,
    times: *mut i64,
    len: usize,
) -> isize {
    let Some(feed) = (unsafe { handle.cast::<Feed>().as_mut() }) else {
        return -1;
    };
    if times.is_null() || len > isize::MAX as usize / 8 {
        return -1;
    }
    feed.order(unsafe { slice::from_raw_parts_mut(times, len) })
        .map_or(-1, |n| n as isize)
}

/// # Safety
/// Borrow the feed only for the claim. A callback can synchronously dispose it.
#[no_mangle]
pub unsafe extern "C" fn rq_wolfx_feed_claim(handle: *mut std::ffi::c_void, index: usize) -> bool {
    let Some(feed) = (unsafe { handle.cast::<Feed>().as_mut() }) else {
        return false;
    };
    feed.batch
        .candidates
        .get(index)
        .is_some_and(|item| feed.history.add(&item.key))
}

/// # Safety
/// Called once per changed batch while the feed is still alive. A final
/// callback can stop the generation after delivery but before digest commit.
#[no_mangle]
pub unsafe extern "C" fn rq_wolfx_feed_end(
    handle: *mut std::ffi::c_void,
    delivered: bool,
    commit: bool,
) {
    if let Some(feed) = unsafe { handle.cast::<Feed>().as_mut() } {
        let batch = std::mem::take(&mut feed.batch);
        if delivered {
            feed.history.finish();
        }
        if commit {
            feed.digest = batch.digest;
            feed.initialized = true;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn read_and_response_follow_the_original_poll_boundaries() {
        assert_eq!(rq_wolfx_feed_read(false, false, true, 0), 0);
        assert_eq!(rq_wolfx_feed_read(false, true, true, i64::MAX), 1);
        assert_eq!(rq_wolfx_feed_read(true, false, true, 0), 1);
        assert_eq!(rq_wolfx_feed_read(false, true, false, 9_999_999), 2);
        assert_eq!(rq_wolfx_feed_read(false, true, false, 10_000_000), 0);
        assert_eq!(rq_wolfx_feed_read(true, false, false, 10_000_000), 3);
        assert_eq!(rq_wolfx_feed_response(false, 200), 0);
        assert_eq!(rq_wolfx_feed_response(false, 304), 0);
        assert_eq!(rq_wolfx_feed_response(true, 304), 1);
        assert_eq!(rq_wolfx_feed_response(true, 200), 2);
        assert_eq!(rq_wolfx_feed_response(true, 503), 3);
    }

    #[test]
    fn manual_snapshot_reuses_the_original_objects_after_interruption() {
        let bytes = include_bytes!("../../../../test/fixtures/wolfx_jma_detail_20261119/jma_earthquake_detail.original.json");
        let mut feed = Feed::default();
        let first = feed.prepare(bytes, false).unwrap();
        let observations = first["observations"].as_array().unwrap();
        assert!(!observations.is_empty());
        assert_eq!(
            first["events"].as_array().unwrap().len(),
            observations.len()
        );
        assert!(feed.order(&mut []).is_none());
        assert!(feed.observations.is_empty());
        assert_eq!(feed.order(&mut vec![0; observations.len() * 2]), Some(0));
        let retry = feed.prepare(bytes, false).unwrap();
        assert_eq!(retry["events"], json!([]));
        for (index, slot) in retry["observations"].as_array().unwrap().iter().enumerate() {
            assert_eq!(slot.as_i64(), Some(!(index as i64)));
        }
        assert_eq!(feed.order(&mut []), Some(0));
        assert_eq!(feed.observations.len(), observations.len());
    }
}
