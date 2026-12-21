//! Official USGS FeatureCollection poll. This is not WHEWS USGS.
/// Phase 0 gates the HTTP response before entering the shared JSON decoder.
/// Phase 1 applies the GeoJSON envelope and publication selection:
/// -1: reject, 0: retain the existing list with no publication,
/// positive: one-based current feature position and publish the full list.
#[no_mangle]
pub extern "C" fn rq_usgs_poll_plan_v1(
    phase: u8,
    status: u16,
    body_is_map: u8,
    features_kind: u8,
    count: usize,
) -> i32 {
    if status != 200 {
        return -1;
    }
    match phase {
        0 => 0,
        1 if body_is_map != 0 => match features_kind {
            0 => 0, // missing or null
            1 => i32::from(count != 0), // always the first item only
            _ => -1,
        },
        _ => -1,
    }
}


use crate::whews_ingress::{projected_number, trim_utf16};
use serde_json::{json, Value};

fn wire(value: &Value) -> Option<Vec<u16>> {
    value.as_array()?.iter()
        .map(|unit| u16::try_from(unit.as_u64()?).ok()).collect()
}

fn wire_i64(value: &Value) -> Option<i64> {
    let units = wire(value)?;
    let text = String::from_utf16_lossy(trim_utf16(&units));
    let (negative, unsigned) = match text.as_bytes().first() {
        Some(b'-') => (true, &text[1..]),
        Some(b'+') => (false, &text[1..]),
        _ => (false, text.as_str()),
    };
    if let Some(hex) = unsigned.strip_prefix("0x").or_else(|| unsigned.strip_prefix("0X")) {
        if hex.is_empty() || !hex.bytes().all(|c| c.is_ascii_hexdigit()) {
            return None;
        }
        let n = u64::from_str_radix(hex, 16).ok()?;
        return if negative {
            (n <= 1_u64 << 63).then(|| (n as i64).wrapping_neg())
        } else {
            Some(n as i64)
        };
    }
    text.parse::<i64>().ok()
}

fn feature_metadata(data: &Value) -> Value {
    let id = wire(&data["id"]);
    let code = wire(&data["code"]);
    let status = wire(&data["status"]).unwrap_or_default();
    let reviewed = String::from_utf16_lossy(&status).to_lowercase() == "reviewed";
    let update = wire_i64(&data["updated"]);
    if data["history"] == true {
        if data["timeType"] != "missing" && data["timeType"] != "int" {
            return json!({"invalidHistoryTime":true});
        }
        let origin = wire_i64(&data["time"]).unwrap_or(0);
        // A history ID is raw and prefers feature.id even when empty.
        let id = id.or(code).unwrap_or_else(|| format!("usgs_{origin}").encode_utf16().collect());
        json!({"id":id,"origin":origin,"updated":update,"reviewed":reviewed})
    } else {
        let id = [code, id].into_iter().flatten().find_map(|x| {
            let name = trim_utf16(&x);
            (!name.is_empty()).then(|| name.to_vec())
        });
        let origin = wire_i64(&data["time"]).filter(|t| *t > 0);
        let update = update.filter(|t| *t > 0);
        json!({"id":id,"origin":origin,"updated":update,"reviewed":reviewed})
    }
}

/// The output owns an independent UTF-8 JSON buffer.
/// # Safety
/// input has len readable bytes and output_size is an aligned writable usize.
#[no_mangle]
pub unsafe extern "C" fn rq_usgs_feature_metadata_v1(
    input: *const u8,
    len: usize,
    output_size: *mut usize,
) -> *mut u8 {
    unsafe { project_json(input, len, output_size, feature_metadata) }
}

unsafe fn project_json(
    input: *const u8,
    len: usize,
    output_size: *mut usize,
    projection: fn(&Value) -> Value,
) -> *mut u8 {
    if input.is_null() || output_size.is_null() || len > isize::MAX as usize {
        return std::ptr::null_mut();
    }
    unsafe { output_size.write(0); }
    std::panic::catch_unwind(|| {
        let raw = unsafe { std::slice::from_raw_parts(input, len) };
        let Ok(data) = serde_json::from_slice(raw) else { return std::ptr::null_mut() };
        let Ok(result) = serde_json::to_vec(&projection(&data)) else { return std::ptr::null_mut() };
        let bytes = result.into_boxed_slice();
        unsafe { output_size.write(bytes.len()); }
        Box::into_raw(bytes).cast()
    }).unwrap_or(std::ptr::null_mut())
}

/// # Safety
/// Release only a live official USGS projection result with its original length.
#[no_mangle]
pub unsafe extern "C" fn rq_usgs_feature_metadata_free_v1(ptr: *mut u8, len: usize) {
    if !ptr.is_null() {
        drop(unsafe { Box::from_raw(std::ptr::slice_from_raw_parts_mut(ptr, len)) });
    }
}


fn feature_numbers(data: &Value) -> Value {
    let history = data["history"] == true;
    Value::Array(["magnitude", "longitude", "latitude", "depth"].into_iter().map(|key| {
        let value = projected_number(data, &[key]).or_else(|| history.then_some(0.0));
        let Some(value) = value else { return Value::Null; };
        // Pass IEEE-754 bits instead of JSON numbers. This preserves signed
        // zero, infinities and the Dart VM's exact sign convention for NaN.
        let bits = if value.is_nan() {
            let units = wire(&data[key]).unwrap_or_default();
            if trim_utf16(&units).first() == Some(&u16::from(b'+')) {
                0x7ff8_0000_0000_0000
            } else {
                0xfff8_0000_0000_0000
            }
        } else {
            value.to_bits()
        };
        json!([(bits >> 32) as u32, bits as u32])
    }).collect())
}

/// # Safety
/// input has len readable bytes and output_size is an aligned writable usize.
/// Free an owned result with rq_usgs_feature_metadata_free_v1 and its length.
#[no_mangle]
pub unsafe extern "C" fn rq_usgs_feature_numbers_v1(
    input: *const u8,
    len: usize,
    output_size: *mut usize,
) -> *mut u8 {
    unsafe { project_json(input, len, output_size, feature_numbers) }
}


fn valid_geo(latitude: f64, longitude: f64) -> bool {
    (-90.0..=90.0).contains(&latitude) && (-180.0..=180.0).contains(&longitude)
}

/// Start offline region asset preparation only when old getFEName would.
#[no_mangle]
pub extern "C" fn rq_usgs_display_regions_needed_v1(latitude: f64, longitude: f64) -> u8 {
    u8::from(valid_geo(latitude, longitude))
}

fn wire_f64(value: &Value) -> Option<f64> {
    let halves = value.as_array()?;
    if halves.len() != 2 {
        return None;
    }
    let high = u32::try_from(halves[0].as_u64()?).ok()?;
    let low = u32::try_from(halves[1].as_u64()?).ok()?;
    Some(f64::from_bits((u64::from(high) << 32) | u64::from(low)))
}

fn feature_display(data: &Value) -> Value {
    use crate::epicenter_regions::{epicenter, global_fe_base};
    use crate::whews_ingress::whews_catalog_csis_zero_distance;
    let (Some(latitude), Some(longitude), Some(magnitude), Some(depth)) = (
        wire_f64(&data["latitude"]), wire_f64(&data["longitude"]),
        wire_f64(&data["magnitude"]), wire_f64(&data["depth"]),
    ) else {
        return Value::Null;
    };

    let geoname = if valid_geo(latitude, longitude) {
        let detail = if data["nativeDetailReady"] == true {
            epicenter(latitude, longitude).map(|s| s.encode_utf16().collect::<Vec<_>>())
        } else {
            wire(&data["customDetail"])
        };
        detail.filter(|s| !s.is_empty()).or_else(|| {
            global_fe_base(latitude, longitude).map(|s| s.encode_utf16().collect())
        })
    } else {
        None
    };
    let location = if let Some(mut translated) = geoname {
        translated.extend("附近".encode_utf16());
        translated
    } else {
        wire(&data["place"]).unwrap_or_else(|| "Unknown".encode_utf16().collect())
    };
    let intensity = if magnitude.is_nan() {
        0 // The older Dart CSIS routine returns before attenuation for NaN M.
    } else {
        whews_catalog_csis_zero_distance(magnitude, depth)
    };
    json!({"location":location,"intensity":intensity})
}

/// # Safety
/// input has len readable bytes and output_size is an aligned writable usize.
/// Free a non-null result with the shared USGS projection deallocator.
#[no_mangle]
pub unsafe extern "C" fn rq_usgs_feature_display_v1(
    input: *const u8,
    len: usize,
    output_size: *mut usize,
) -> *mut u8 {
    unsafe { project_json(input, len, output_size, feature_display) }
}


/// Windows official catalogue starts immediately, keeps a fixed-period host
/// timer (independent of in-flight HTTP), and uses a 15-second timeout.
/// Stopping/restarting owns only the timer and does not revoke old futures.
/// Output: interval us, request-timeout us; return 1 for immediate first poll.
/// # Safety
/// timing points to two writable, aligned i64 values.
#[no_mangle]
pub unsafe extern "C" fn rq_usgs_poll_schedule_v1(
    has_interval: u8,
    requested_us: i64,
    timing: *mut i64,
) -> u8 {
    if timing.is_null() {
        return 0;
    }
    let interval_us = if has_interval == 0 { 30_000_000 } else { requested_us.max(0) };
    unsafe {
        timing.write(interval_us);
        timing.add(1).write(15_000_000);
    }
    1
}


#[cfg(target_arch = "wasm32")]
mod web_catalogue {
    use super::*;
    use std::cell::RefCell;

    thread_local! {
        static WIRE: RefCell<(Vec<u8>, Vec<u8>)> =
            const { RefCell::new((Vec::new(), Vec::new())) };
    }

    #[no_mangle]
    pub extern "C" fn rq_usgs_web_catalogue_reserve(len: usize) -> *mut u8 {
        if len == 0 || len > isize::MAX as usize {
            return std::ptr::null_mut();
        }
        WIRE.with_borrow_mut(|(input, output)| {
            output.clear();
            if input.try_reserve_exact(len.saturating_sub(input.len())).is_err() {
                return std::ptr::null_mut();
            }
            input.resize(len, 0);
            input.as_mut_ptr()
        })
    }

    #[no_mangle]
    pub extern "C" fn rq_usgs_web_catalogue_dispatch(op: u32) -> *const u8 {
        WIRE.with_borrow_mut(|(input, output)| {
            output.clear();
            let Ok(request) = serde_json::from_slice::<Value>(input) else {
                return std::ptr::null();
            };
            let result = match op {
                0 => feature_metadata(&request),
                1 => feature_numbers(&request),
                2 => feature_display(&request),
                3 => {
                    let requested = request["requestedUs"].as_i64();
                    let mut timings = [0_i64; 2];
                    let immediate = unsafe {
                        rq_usgs_poll_schedule_v1(
                            u8::from(requested.is_some()),
                            requested.unwrap_or_default(),
                            timings.as_mut_ptr(),
                        )
                    } == 1;
                    json!([timings[0], timings[1], immediate])
                }
                _ => return std::ptr::null(),
            };
            let Ok(bytes) = serde_json::to_vec(&result) else {
                return std::ptr::null();
            };
            *output = bytes;
            output.as_ptr()
        })
    }

    #[no_mangle]
    pub extern "C" fn rq_usgs_web_catalogue_len() -> usize {
        WIRE.with_borrow(|(_, output)| output.len())
    }

    #[no_mangle]
    pub extern "C" fn rq_usgs_web_catalogue_release() {
        WIRE.with_borrow_mut(|wire| *wire = (Vec::new(), Vec::new()));
    }
}
