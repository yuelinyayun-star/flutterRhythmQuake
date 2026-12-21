//! Policy for the official EMSC catalog, not the WHEWS transport.

#[no_mangle]
pub extern "C" fn rq_emsc_retry_delay_v1(base_ms: i64, failed_attempts: u64) -> i64 {
    let multiplier = 1_i64 << failed_attempts.min(5);
    base_ms.wrapping_mul(multiplier).min(60_000)
}
#[no_mangle]
pub extern "C" fn rq_emsc_admit_v1(
    magnitude: f64,
    existing: u8,
    live: u8,
    seen_live: u8,
    old_has_clock: u8,
    old_clock: i64,
    new_has_clock: u8,
    new_clock: i64,
    shallow_equal: u8,
) -> u8 {
    if magnitude < 3.0 {
        return 0;
    }
    if existing == 0 {
        return 1;
    }
    if live == 0 && seen_live != 0 {
        return 0;
    }
    if old_has_clock != 0 && (new_has_clock == 0 || new_clock < old_clock) {
        return 0;
    }
    u8::from(shallow_equal == 0)
}

const RETAIN_COUNT: usize = 50;

/// # Safety
/// Read count aligned clocks and write up to min(count, 50) aligned indices;
/// the two caller-owned buffers cannot overlap or outlive this call.
#[no_mangle]
pub unsafe extern "C" fn rq_emsc_retained_order_v1(
    clocks: *const i64,
    count: usize,
    output: *mut u32,
) -> i64 {
    if count == 0 { return 0; }
    if clocks.is_null() || output.is_null()
        || count > u32::MAX as usize || count > isize::MAX as usize / 32
    { return -1; }
    std::panic::catch_unwind(|| {
        let clocks = unsafe { std::slice::from_raw_parts(clocks, count) };
        let mut entries: Vec<_> = clocks.iter().enumerate()
            .map(|(i, &stamp)| (i, -i128::from(stamp)))
            .collect();
        // Preserve how the existing Dart SDK sorts equal timestamp rows.
        // Stable sorting would select different rows at the cutoff.
        crate::unified_event_sort::sort(&mut entries);
        let kept = count.min(RETAIN_COUNT);
        let result = unsafe { std::slice::from_raw_parts_mut(output, kept) };
        for (slot, &(index, _)) in result.iter_mut().zip(&entries) {
            *slot = index as u32;
        }
        kept as i64
    }).unwrap_or(-2)
}

fn project_feature(data: &serde_json::Value) -> Option<serde_json::Value> {
    use crate::whews_ingress::{
        generic_clock::{station_instant, wire_time_text}, projected_number, trim_utf16,
    };
    use serde_json::json;
    let field = |key: &'static str| projected_number(data, &[key]).filter(|n| n.is_finite());
    let lon = field("longitude")?;
    let lat = field("latitude")?;
    let magnitude = field("magnitude")?;
    let depth = field("depth")?;
    if lon.abs() > 180.0 || lat.abs() > 90.0 { return None; }
    let id = ["unid", "featureId"].into_iter().find_map(|key| {
        let units = data[key].as_array()?.iter()
            .map(|unit| u16::try_from(unit.as_u64()?).ok()).collect::<Option<Vec<_>>>()?;
        let trimmed = trim_utf16(&units);
        (!trimmed.is_empty()).then(|| trimmed.to_vec())
    })?;
    let origin = station_instant(&wire_time_text(&data["origin"])?, 0)?;
    let updated = wire_time_text(&data["updated"]).and_then(|text| station_instant(&text, 0));
    Some(json!({"id":id,"origin":origin,"updated":updated,"longitude":lon,
        "latitude":lat,"magnitude":magnitude,"depth":depth}))
}

/// # Safety
/// input has len readable bytes and size points to an aligned writable usize.
/// A non-null result belongs to this ABI and must be freed with the exact size.
#[no_mangle]
pub unsafe extern "C" fn rq_emsc_project_feature_v1(
    input: *const u8,
    len: usize,
    size: *mut usize,
) -> *mut u8 {
    unsafe { project_json(input, len, size, project_feature) }
}

unsafe fn project_json<T: serde::Serialize>(
    input: *const u8,
    len: usize,
    size: *mut usize,
    project: fn(&serde_json::Value) -> T,
) -> *mut u8 {
    if input.is_null() || size.is_null() || len > isize::MAX as usize {
        return std::ptr::null_mut();
    }
    unsafe { size.write(0); }
    std::panic::catch_unwind(|| {
        let raw = unsafe { std::slice::from_raw_parts(input, len) };
        let Ok(data) = serde_json::from_slice(raw) else { return std::ptr::null_mut() };
        let projection = project(&data);
        let Ok(out) = serde_json::to_vec(&projection) else { return std::ptr::null_mut() };
        let bytes = out.into_boxed_slice();
        unsafe { size.write(bytes.len()); }
        Box::into_raw(bytes).cast()
    }).unwrap_or(std::ptr::null_mut())
}

/// # Safety
/// data and size must be an unfreed EMSC feature or display projection buffer.
#[no_mangle]
pub unsafe extern "C" fn rq_emsc_project_feature_free_v1(data: *mut u8, size: usize) {
    if !data.is_null() {
        drop(unsafe { Box::from_raw(std::ptr::slice_from_raw_parts_mut(data, size)) });
    }
}

/// Accept only the official GeoJSON history collection member. An empty list
/// is still a valid collection and must publish the current catalogue.
#[no_mangle]
pub extern "C" fn rq_emsc_accept_history_envelope_v1(features_is_list: u8) -> u8 {
    u8::from(features_is_list != 0)
}

/// # Safety
/// If considered, action must point to len readable caller-owned UTF-8 bytes.
#[no_mangle]
pub unsafe extern "C" fn rq_emsc_accept_live_envelope_v1(
    action: *const u8,
    len: usize,
    data_is_map: u8,
) -> u8 {
    // Both admitted commands are exactly six ASCII letters.
    if data_is_map == 0 || action.is_null() || len != 6 {
        return 0;
    }
    let action = unsafe { std::slice::from_raw_parts(action, len) };
    u8::from(action.eq_ignore_ascii_case(b"create") || action.eq_ignore_ascii_case(b"update"))
}

fn project_display(data: &serde_json::Value) -> Option<serde_json::Value> {
    use crate::epicenter_regions::{epicenter, global_fe_base};
    use crate::whews_ingress::whews_catalog_csis_zero_distance;

    let coordinates = (data["latitude"].as_f64()?, data["longitude"].as_f64()?);
    let magnitude = data["magnitude"].as_f64()?;
    let depth = data["depth"].as_f64()?;
    let text = |key: &str| -> Option<Vec<u16>> {
        data[key].as_array()?.iter()
            .map(|unit| u16::try_from(unit.as_u64()?).ok()).collect()
    };

    let native_ready = data["nativeDetailReady"].as_bool()?;
    let detail = if native_ready {
        epicenter(coordinates.0, coordinates.1)
            .map(|name| name.encode_utf16().collect::<Vec<_>>())
    } else {
        text("customDetail")
    };
    let local = detail.filter(|name| !name.is_empty()).or_else(|| {
        global_fe_base(coordinates.0, coordinates.1)
            .map(|name| name.encode_utf16().collect())
    });
    let location = if let Some(mut name) = local {
        name.extend("附近".encode_utf16());
        name
    } else {
        // Null coalescing, not trimming or testing for empty wire names.
        text("flynnRegion").or_else(|| text("region")).unwrap_or_default()
    };
    Some(serde_json::json!({
        "location": location,
        "intensity": whews_catalog_csis_zero_distance(magnitude, depth)
    }))
}

/// # Safety
/// input has len readable bytes and size points to an aligned writable usize.
/// Free an owned result with rq_emsc_project_feature_free_v1 and its exact size.
#[no_mangle]
pub unsafe extern "C" fn rq_emsc_project_display_v1(
    input: *const u8,
    len: usize,
    size: *mut usize,
) -> *mut u8 {
    unsafe { project_json(input, len, size, project_display) }
}


// Browser adapter for the existing EMSC policy only. The browser still owns
// fetch, WebSocket, timestamps, the catalogue record map and model binding.
#[cfg(target_arch = "wasm32")]
mod web_emsc {
    use super::*;
    use serde_json::{json, Value};

    struct Wire {
        input: Vec<u8>,
        output: Vec<u8>,
    }

    fn flag(value: &Value, key: &str) -> u8 {
        u8::from(value[key] == true)
    }

    fn response(v: &Value) -> Option<Value> {
        Some(match v["op"].as_str()? {
            "ready" => json!(1),
            "retry" => json!(rq_emsc_retry_delay_v1(
                v["base"].as_i64()?, v["failures"].as_u64()?
            )),
            "admit" => {
                let old = v["old"].as_i64();
                let new = v["new"].as_i64();
                json!(rq_emsc_admit_v1(
                    v["magnitude"].as_f64()?, flag(v,"existing"), flag(v,"live"),
                    flag(v,"seenLive"), u8::from(old.is_some()), old.unwrap_or(0),
                    u8::from(new.is_some()), new.unwrap_or(0), flag(v,"shallowEqual")
                ) == 1)
            }
            "order" => {
                let clocks: Vec<i64> = serde_json::from_value(v["clocks"].clone()).ok()?;
                let mut output = vec![0u32; clocks.len().min(RETAIN_COUNT)];
                let used = unsafe {
                    rq_emsc_retained_order_v1(clocks.as_ptr(), clocks.len(), output.as_mut_ptr())
                };
                if used < 0 || used as usize > output.len() { return None; }
                output.truncate(used as usize);
                json!(output)
            }
            "feature" => project_feature(&v["fields"]).unwrap_or(Value::Null),
            "display" => project_display(&v["fields"])?,
            "historyEnvelope" => json!(rq_emsc_accept_history_envelope_v1(flag(v,"hasList")) == 1),
            "liveEnvelope" => {
                let action = v["action"].as_str().unwrap_or_default();
                json!(unsafe { rq_emsc_accept_live_envelope_v1(
                    action.as_ptr(), action.len(), flag(v,"hasMap")
                ) } == 1)
            }
            "httpStatus" => json!(v["status"].as_i64() == Some(200)),
            "timeoutMs" => json!(15_000),
            "active" => json!(v["running"] == true && v["generation"].as_i64()? == v["owner"].as_i64()?),
            _ => return None,
        })
    }

    #[no_mangle]
    pub extern "C" fn rq_emsc_web_open_v1() -> *mut std::ffi::c_void {
        Box::into_raw(Box::new(Wire { input: Vec::new(), output: Vec::new() })).cast()
    }

    #[no_mangle]
    pub unsafe extern "C" fn rq_emsc_web_close_v1(handle: *mut std::ffi::c_void) {
        if !handle.is_null() { drop(unsafe { Box::from_raw(handle.cast::<Wire>()) }); }
    }

    #[no_mangle]
    pub unsafe extern "C" fn rq_emsc_web_reserve_v1(handle: *mut std::ffi::c_void, size: usize) -> *mut u8 {
        let Some(owner) = (unsafe { handle.cast::<Wire>().as_mut() }) else { return std::ptr::null_mut() };
        if size == 0 || size > isize::MAX as usize
            || owner.input.try_reserve(size.saturating_sub(owner.input.len())).is_err() {
            return std::ptr::null_mut();
        }
        owner.input.resize(size, 0);
        owner.input.as_mut_ptr()
    }

    #[no_mangle]
    pub unsafe extern "C" fn rq_emsc_web_command_v1(handle: *mut std::ffi::c_void) -> *const u8 {
        let Some(owner) = (unsafe { handle.cast::<Wire>().as_mut() }) else { return std::ptr::null() };
        owner.output.clear();
        let Ok(input) = serde_json::from_slice(&owner.input) else { return std::ptr::null() };
        let Some(body) = response(&input) else { return std::ptr::null() };
        let Ok(out) = serde_json::to_vec(&body) else { return std::ptr::null() };
        owner.output = out;
        owner.output.as_ptr()
    }

    #[no_mangle]
    pub unsafe extern "C" fn rq_emsc_web_output_len_v1(handle: *const std::ffi::c_void) -> usize {
        unsafe { handle.cast::<Wire>().as_ref() }.map_or(0, |owner| owner.output.len())
    }
}
