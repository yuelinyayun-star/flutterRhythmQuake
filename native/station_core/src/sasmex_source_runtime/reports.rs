//! SASMEX report identity and persisted revision state. The host canonicalizes
//! legacy Dart JSON bytes so existing SHA fingerprints remain byte-compatible.
use serde::ser::{SerializeMap, SerializeStruct};
use serde::{
    de::{self, MapAccess, Visitor},
    Deserialize, Deserializer, Serialize, Serializer,
};
use sha2::{Digest, Sha256};
use std::{collections::VecDeque, ffi::c_void, fmt, ptr, slice};

const MAX_EVENTS: usize = 64;
const MAX_BODIES: usize = 128;

struct Revision {
    number: i64,
    body: String,
    time: Option<i64>,
    seen_bodies: Vec<String>,
}
impl Serialize for Revision {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        let mut row = s.serialize_struct("Revision", 4)?;
        row.serialize_field("number", &self.number)?;
        row.serialize_field("body", &self.body)?;
        row.serialize_field("time", &self.time)?;
        row.serialize_field("seenBodies", &self.seen_bodies)?;
        row.end()
    }
}

#[derive(Default)]
struct Ordered(VecDeque<(String, Revision)>);
impl Serialize for Ordered {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        let mut map = s.serialize_map(Some(self.0.len()))?;
        for (key, value) in &self.0 {
            map.serialize_entry(key, value)?;
        }
        map.end()
    }
}
impl<'de> Deserialize<'de> for Ordered {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct Read;
        impl<'de> Visitor<'de> for Read {
            type Value = Ordered;
            fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result {
                f.write_str("ordered SASMEX report preference map")
            }
            fn visit_map<M: MapAccess<'de>>(self, mut map: M) -> Result<Self::Value, M::Error> {
                let mut out = VecDeque::new();
                while let Some(key) = map.next_key::<String>()? {
                    // Old Dart skips invalid number/body before it checks the remaining values.
                    let raw: serde_json::Value = map.next_value()?;
                    let number = raw["number"]
                        .as_i64()
                        .ok_or_else(|| de::Error::custom("invalid report number"))?;
                    let body = raw["body"]
                        .as_str()
                        .ok_or_else(|| de::Error::custom("invalid report body"))?;
                    if number < 1 || body.is_empty() {
                        continue;
                    }
                    let time = if raw["time"].is_null() {
                        None
                    } else {
                        Some(
                            raw["time"]
                                .as_i64()
                                .ok_or_else(|| de::Error::custom("invalid report time"))?,
                        )
                    };
                    let seen_bodies = serde_json::from_value(raw["seenBodies"].clone())
                        .map_err(de::Error::custom)?;
                    let mut rev = Revision {
                        number,
                        body: body.to_owned(),
                        time,
                        seen_bodies,
                    };
                    if rev.seen_bodies.len() > MAX_BODIES {
                        rev.seen_bodies.drain(..rev.seen_bodies.len() - MAX_BODIES);
                    }
                    if let Some((_, previous)) = out.iter_mut().find(|(id, _)| id == &key) {
                        *previous = rev;
                    } else {
                        out.push_back((key, rev));
                    }
                }
                while out.len() > MAX_EVENTS {
                    out.pop_front();
                }
                Ok(Ordered(out))
            }
        }
        d.deserialize_map(Read)
    }
}

struct Incoming<'a> {
    id: &'a str,
    time: Option<i64>,
    snapshot: bool,
    body: &'a str,
}
#[derive(Default)]
struct Reports {
    ordered: Ordered,
    dirty: bool,
    returned: Vec<u8>,
}
impl Reports {
    fn accept(&mut self, report: Incoming) -> Option<i64> {
        let fingerprint = format!("{:x}", Sha256::digest(report.body.as_bytes()));
        let time = report.time;
        let Some((_, state)) = self.ordered.0.iter_mut().find(|(id, _)| id == report.id) else {
            self.ordered.0.push_back((
                report.id.into(),
                Revision {
                    number: 1,
                    body: fingerprint.clone(),
                    time,
                    seen_bodies: vec![fingerprint],
                },
            ));
            if self.ordered.0.len() > MAX_EVENTS {
                self.ordered.0.pop_front();
            }
            self.dirty = true;
            return Some(1);
        };
        let newer = time.is_some_and(|incoming| state.time.is_none_or(|prior| incoming > prior));
        if let (Some(incoming), Some(prior)) = (time, state.time) {
            if incoming < prior {
                return None;
            }
        }
        if fingerprint != state.body {
            if !newer && (report.snapshot || state.seen_bodies.contains(&fingerprint)) {
                return None;
            }
            state.number = state.number.saturating_add(1);
            state.body = fingerprint.clone();
            // Dart removes the first occurrence of a restored fingerprint.
            if let Some(i) = state
                .seen_bodies
                .iter()
                .position(|body| body == &fingerprint)
            {
                state.seen_bodies.remove(i);
            }
            state.seen_bodies.push(fingerprint);
            if state.seen_bodies.len() > MAX_BODIES {
                state.seen_bodies.remove(0);
            }
            self.dirty = true;
        }
        if newer {
            state.time = time;
            self.dirty = true;
        }
        Some(state.number)
    }
    fn restore(&mut self, bytes: &[u8]) -> Result<(), serde_json::Error> {
        let decoded: Ordered = serde_json::from_slice(bytes)?;
        for (key, state) in decoded.0 {
            if let Some((_, prior)) = self.ordered.0.iter_mut().find(|(id, _)| id == &key) {
                *prior = state;
            } else {
                self.ordered.0.push_back((key, state));
            }
        }
        Ok(())
    }
}

#[no_mangle]
pub extern "C" fn rq_sasmex_reports_create() -> *mut c_void {
    Box::into_raw(Box::<Reports>::default()).cast()
}

#[no_mangle]
pub unsafe extern "C" fn rq_sasmex_reports_close(handle: *mut c_void) {
    if !handle.is_null() {
        drop(unsafe { Box::from_raw(handle.cast::<Reports>()) });
    }
}

#[no_mangle]
pub unsafe extern "C" fn rq_sasmex_reports_restore(
    handle: *mut c_void,
    data: *const u8,
    size: usize,
) -> i32 {
    let Some(state) = (unsafe { handle.cast::<Reports>().as_mut() }) else {
        return -1;
    };
    if data.is_null() {
        return -1;
    }
    if state
        .restore(unsafe { slice::from_raw_parts(data, size) })
        .is_ok()
    {
        1
    } else {
        -1
    }
}

#[no_mangle]
pub unsafe extern "C" fn rq_sasmex_reports_apply(
    handle: *mut c_void,
    data: *const u8,
    size: usize,
) -> i64 {
    let Some(state) = (unsafe { handle.cast::<Reports>().as_mut() }) else {
        return -1;
    };
    if data.is_null() {
        return -1;
    }
    let Ok(raw) =
        serde_json::from_slice::<serde_json::Value>(unsafe { slice::from_raw_parts(data, size) })
    else {
        return -1;
    };
    let (Some(id), Some(body), Some(snapshot)) = (
        raw["id"].as_str(),
        raw["body"].as_str(),
        raw["snapshot"].as_bool(),
    ) else {
        return -1;
    };
    let time = if raw["time"].is_null() {
        None
    } else {
        let Some(time) = raw["time"].as_i64() else {
            return -1;
        };
        Some(time)
    };
    state
        .accept(Incoming {
            id,
            body,
            snapshot,
            time,
        })
        .unwrap_or(0)
}

#[no_mangle]
pub unsafe extern "C" fn rq_sasmex_reports_parse(
    handle: *mut c_void,
    data: *const u8,
    size: usize,
    length: *mut usize,
) -> *const u8 {
    let Some(state) = (unsafe { handle.cast::<Reports>().as_mut() }) else {
        return ptr::null();
    };
    if data.is_null() || length.is_null() {
        return ptr::null();
    }
    let Ok(raw) =
        serde_json::from_slice::<serde_json::Value>(unsafe { slice::from_raw_parts(data, size) })
    else {
        return ptr::null();
    };
    let Some(projected) = super::parser::project(&raw) else {
        return ptr::null();
    };
    let Ok(serialized) = serde_json::to_vec(&projected) else {
        return ptr::null();
    };
    state.returned = serialized;
    unsafe {
        *length = state.returned.len();
    }
    state.returned.as_ptr()
}

#[no_mangle]
pub unsafe extern "C" fn rq_sasmex_reports_take(
    handle: *mut c_void,
    size: *mut usize,
) -> *const u8 {
    let Some(state) = (unsafe { handle.cast::<Reports>().as_mut() }) else {
        return ptr::null();
    };
    if size.is_null() || !state.dirty {
        return ptr::null();
    }
    let Ok(encoded) = serde_json::to_vec(&state.ordered) else {
        return ptr::null();
    };
    state.returned = encoded;
    state.dirty = false;
    unsafe {
        *size = state.returned.len();
    }
    state.returned.as_ptr()
}

#[cfg(test)]
mod tests {
    use super::*;
    fn report<'a>(id: &'a str, body: &'a str, time: Option<i64>, snapshot: bool) -> Incoming<'a> {
        Incoming {
            id,
            body,
            time,
            snapshot,
        }
    }
    #[test]
    fn exact_legacy_checkpoint_and_replay_chronology() {
        let mut r = Reports::default();
        assert_eq!(r.accept(report("z", "{}", None, true)), Some(1));
        let digest = "44136fa355b3678a1146ad16f7e8649e94fb4fc21fe77e8310c060f61caaff8a";
        assert_eq!(
            serde_json::to_string(&r.ordered).unwrap(),
            format!(
                r#"{{"z":{{"number":1,"body":"{digest}","time":null,"seenBodies":["{digest}"]}}}}"#
            )
        );
        assert_eq!(r.accept(report("a", "{}", None, true)), Some(1));
        assert_eq!(r.accept(report("z", "{}", Some(11), false)), Some(1));
        assert_eq!(r.accept(report("z", "null", Some(11), true)), None);
        assert_eq!(r.accept(report("z", "null", Some(11), false)), Some(2));
        assert_eq!(r.accept(report("z", "{}", Some(10), false)), None);
        assert_eq!(r.accept(report("z", "{}", Some(11), false)), None);
        let saved = serde_json::to_vec(&r.ordered).unwrap();
        let mut restored = Reports::default();
        restored.restore(&saved).unwrap();
        assert_eq!(serde_json::to_vec(&restored.ordered).unwrap(), saved);
        assert_eq!(
            restored.accept(report("z", "null", Some(11), true)),
            Some(2)
        );
        assert!(!restored.dirty);
        assert_eq!(restored.accept(report("z", "{}", Some(12), true)), Some(3));
        assert!(restored.dirty);
    }

    #[test]
    fn caps_keep_fifo_event_order_and_legacy_body_tail() {
        let mut r = Reports::default();
        for i in 0..65 {
            assert_eq!(
                r.accept(report(&format!("z{:02}", 65 - i), "{}", None, false)),
                Some(1)
            );
        }
        assert_eq!(r.ordered.0.front().unwrap().0, "z64");
        for i in 0..132 {
            r.accept(report("z64", &i.to_string(), Some(i), false));
        }
        assert_eq!(r.ordered.0.front().unwrap().1.seen_bodies.len(), 128);
        let saved = serde_json::to_vec(&r.ordered).unwrap();
        assert!(String::from_utf8_lossy(&saved).starts_with(r#"{"z64":"#.trim_end_matches('"')));
        let mut restored = Reports::default();
        restored.restore(&saved).unwrap();
        assert_eq!(restored.ordered.0.front().unwrap().0, "z64");
        assert_eq!(restored.ordered.0.len(), 64);
        assert!(restored
            .restore(br#"{"x":{"number": 1,"body":"hash","time":null,"seenBodies":[3]}}"#)
            .is_err());
        assert_eq!(restored.ordered.0.len(), 64);
    }
}
