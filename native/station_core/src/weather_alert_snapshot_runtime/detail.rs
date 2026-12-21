//! Independent weather-alert detail cache and normalization; the nationwide
//! list, timer, HTTP and UI fields are unchanged.

#[cfg(any(windows, target_os = "android"))]
mod http_policy;
#[cfg(target_arch = "wasm32")]
mod web_wasm;

use super::text;
use crate::json_envelope;
use serde_json::{json, Value};
use std::collections::{HashMap, VecDeque};

const LIMIT: usize = 64;

struct Entry {
    key: String,
    id: u64,
    fields: Value,
}
struct Pending {
    key: String,
    callers: Vec<u64>,
}
#[derive(Default)]
struct Owner {
    cache: VecDeque<Entry>,
    pending: HashMap<u64, Pending>,
}

impl Owner {
    fn request(&mut self, call: u64, file: &str) -> Value {
        if file.is_empty() {
            return json!({"type":"empty"});
        }
        let key = if file.ends_with(".html") {
            file.to_owned()
        } else {
            format!("{file}.html")
        };
        if let Some(index) = self.cache.iter().position(|item| item.key == key) {
            let entry = self.cache.remove(index).unwrap();
            let value = json!({"type":"hit","id":entry.id,"detail":entry.fields});
            self.cache.push_back(entry);
            return value;
        }
        if let Some(pending) = self.pending.values_mut().find(|pending| pending.key == key) {
            pending.callers.push(call);
            return json!({"type":"wait"});
        }
        self.pending.insert(
            call,
            Pending {
                key: key.clone(),
                callers: vec![call],
            },
        );
        json!({"type":"get","request":call,"key":key})
    }

    fn reply(&mut self, request: u64, status: u32, body: &[u8]) -> Value {
        let Some(pending) = self.pending.remove(&request) else {
            return json!({"callers":[]});
        };
        let details = if status == 200 {
            decode(body, &pending.key)
        } else {
            None
        };
        let Some(fields) = details else {
            return json!({"callers":pending.callers});
        };
        let evicted = if self.cache.len() == LIMIT {
            self.cache.pop_front().map(|entry| entry.id)
        } else {
            None
        };
        let value = json!({
            "callers":pending.callers,
            "id":request,
            "detail":fields,
            "evicted":evicted,
        });
        self.cache.push_back(Entry {
            key: pending.key,
            id: request,
            fields,
        });
        value
    }
}

fn decode(body: &[u8], key: &str) -> Option<Value> {
    let (start, end) = json_envelope::range(body, 5, b"").ok()?;
    let body = String::from_utf8_lossy(&body[start..end]);
    let data = serde_json::from_str::<Value>(&body).ok()?;
    if !data.is_object() {
        return None;
    }
    let fields = [
        ("head", "head"),
        ("alertId", "ALERTID"),
        ("province", "PROVINCE"),
        ("city", "CITY"),
        ("stationName", "STATIONNAME"),
        ("signalType", "SIGNALTYPE"),
        ("signalLevel", "SIGNALLEVEL"),
        ("typeCode", "TYPECODE"),
        ("levelCode", "LEVELCODE"),
        ("issueContent", "ISSUECONTENT"),
        ("relieveTime", "RELIEVETIME"),
    ];
    let mut output = serde_json::Map::new();
    for (name, source) in fields {
        output.insert(name.to_owned(), json!(text(&data[source])));
    }
    output.insert(
        "issueTime".to_owned(),
        json!(text(if data["ISSUETIME"].is_null() {
            &data["TIME"]
        } else {
            &data["ISSUETIME"]
        })),
    );
    output.insert("fileId".to_owned(), json!(key));
    Some(Value::Object(output))
}

#[cfg(any(windows, target_os = "android"))]
mod ffi {
    use super::*;
    use std::{ffi::c_void, ptr, slice};

    #[no_mangle]
    pub extern "C" fn rq_weather_detail_open() -> *mut c_void {
        Box::into_raw(Box::new(Owner::default())).cast()
    }

    #[no_mangle]
    pub unsafe extern "C" fn rq_weather_detail_close(owner: *mut c_void) {
        if !owner.is_null() {
            // SAFETY: close+finalizer share exactly one original Box.
            drop(unsafe { Box::from_raw(owner.cast::<Owner>()) });
        }
    }

    #[no_mangle]
    pub unsafe extern "C" fn rq_weather_detail_dispatch(
        owner: *mut c_void,
        op: u32,
        call: u64,
        status: u32,
        bytes: *const u8,
        len: usize,
        out_len: *mut usize,
    ) -> *mut u8 {
        if owner.is_null() || bytes.is_null() || out_len.is_null() || len > isize::MAX as usize {
            return ptr::null_mut();
        }
        // SAFETY: the creating Dart isolate serializes calls against Owner;
        // request bytes and the length out parameter live throughout dispatch.
        let (state, input) = unsafe {
            (
                &mut *owner.cast::<Owner>(),
                slice::from_raw_parts(bytes, len),
            )
        };
        let result = match op {
            1 => match std::str::from_utf8(input) {
                Ok(file) => state.request(call, file),
                Err(_) => json!({"type":"empty"}),
            },
            2 => state.reply(call, status, input),
            _ => return ptr::null_mut(),
        };
        let owned = serde_json::to_vec(&result).unwrap().into_boxed_slice();
        // SAFETY: out_len is checked and belongs to the Dart FFI caller.
        unsafe {
            *out_len = owned.len();
        }
        Box::into_raw(owned).cast::<u8>()
    }

    #[no_mangle]
    pub unsafe extern "C" fn rq_weather_detail_free(bytes: *mut u8, len: usize) {
        if !bytes.is_null() {
            // SAFETY: pointer and length come from the same dispatch above.
            drop(unsafe { Box::from_raw(ptr::slice_from_raw_parts_mut(bytes, len)) });
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pending_and_lru_use_legacy_identity_and_order() {
        let mut state = Owner::default();
        assert_eq!(state.request(1, "sample")["type"], "get");
        assert_eq!(state.request(2, "sample.html")["type"], "wait");
        assert_eq!(state.reply(1, 503, b"")["callers"], json!([1, 2]));
        assert_eq!(state.request(3, "sample")["type"], "get");
        assert_eq!(
            state.reply(3, 200, br#"var x={"TIME":"fallback"};"#)["detail"]["issueTime"],
            "fallback"
        );
        assert_eq!(state.request(4, "sample")["id"], 3);
        for id in 10..73 {
            assert_eq!(state.request(id, &id.to_string())["type"], "get");
            state.reply(id, 200, br#"var x={};"#);
        }
        assert_eq!(state.request(74, "sample")["type"], "hit");
        state.request(75, "other");
        assert_eq!(state.reply(75, 200, b"{}")["evicted"], 10);
        assert_eq!(state.request(76, "sample")["id"], 3);
        assert_eq!(state.request(77, "10")["type"], "get");
    }

    #[test]
    fn successful_malformed_detail_never_becomes_a_cached_empty_result() {
        let mut state = Owner::default();
        assert_eq!(state.request(1, "")["type"], "empty");
        assert_eq!(state.request(2, "lossy.HTML")["key"], "lossy.HTML.html");
        let invalid = b"var x={\"head\":\"foo\"};var other={};";
        assert!(state.reply(2, 200, invalid)["detail"].is_null());
        assert_eq!(state.request(3, "lossy.HTML")["type"], "get");
        let lossy = b"var x={\"head\":\"\xff\",\"ISSUETIME\":\"\",\"TIME\":23};";
        let reply = state.reply(3, 200, lossy);
        assert_eq!(reply["detail"]["head"], "\u{fffd}");
        assert_eq!(reply["detail"]["issueTime"], "");
    }
}
