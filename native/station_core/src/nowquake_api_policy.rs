//! NowQuake API admission policy. All elapsed times are signed microseconds.
//! HTTP/WS, timers, DTOs and ordered map effects remain in the host.
#[no_mangle]
pub extern "C" fn rq_nowquake_api_policy_v1(op: u8, a: i64, b: i64) -> i64 {
    match op {
        0 => (a == b) as i64,
        1 => (a < 120_000_000) as i64,
        2 => (a == 200) as i64,
        3 => (a < 86_400_000_000) as i64,
        4 => (a > if b == 0 { 20 } else { 16 }) as i64,
        5 => (a > 90_000_000) as i64,
        6 => a.saturating_add(1).clamp(3, 10),
        8 => if a == 0 { 10 } else { 15 },
        9 => (a == 1 && b == 1) as i64,
        // Six 4-bit presence masks, one per station field. Output the first
        // present alias (0..3), or 7 for no value, packed into 3-bit fields.
        10 => (0..6).fold(0i64, |packed, field| {
            let present = (a >> (field * 4)) & 15;
            let index = if present == 0 { 7 } else { present.trailing_zeros() as i64 };
            packed | (index << (field * 3))
        }),
        255 => 1,
        _ => -1,
    }
}

#[no_mangle]
pub unsafe extern "C" fn rq_nowquake_summary_name_v1(
    location: *const u8, loc_len: usize, magnitude: *const u8, mag_len: isize,
    output: *mut u8, cap: usize,
) -> isize {
    if location.is_null() || magnitude.is_null() || output.is_null()
        || loc_len > isize::MAX as usize || mag_len < -1 {
        return -1;
    }
    let Ok(location) = std::str::from_utf8(unsafe { std::slice::from_raw_parts(location, loc_len) }) else {
        return -1;
    };
    let value = if location.is_empty() {
        "CENC 烈度速报".to_owned()
    } else if mag_len < 0 {
        location.to_owned()
    } else {
        let Ok(magnitude) = std::str::from_utf8(unsafe { std::slice::from_raw_parts(magnitude, mag_len as usize) }) else {
            return -1;
        };
        format!("{location}{magnitude}级地震")
    };
    if value.len() > cap || value.len() > isize::MAX as usize {
        return -1;
    }
    unsafe { std::ptr::copy_nonoverlapping(value.as_ptr(), output, value.len()) };
    value.len() as isize
}

#[no_mangle]
pub unsafe extern "C" fn rq_nowquake_station_max_v1(values: *const f64, len: usize) -> f64 {
    if values.is_null() || len > isize::MAX as usize / std::mem::size_of::<f64>() {
        return f64::NAN;
    }
    let mut max = f64::NAN;
    for &x in unsafe { std::slice::from_raw_parts(values, len) } {
        // Retain the first value on ties (including signed zero).
        if x.is_finite() && (max.is_nan() || x > max) {
            max = x;
        }
    }
    max
}

/// Data packets require a report ID and at least one usable station coordinate.
#[no_mangle]
pub unsafe extern "C" fn rq_nowquake_packet_admission_v1(
    id_present: u8,
    coords: *const f64,
    len: usize,
) -> u8 {
    if id_present == 0 || coords.is_null() || len % 2 != 0 ||
        len > isize::MAX as usize / std::mem::size_of::<f64>() {
        return 0;
    }
    let coords = unsafe { std::slice::from_raw_parts(coords, len) };
    coords.chunks_exact(2).any(|pair| {
        let (lat, lon) = (pair[0], pair[1]);
        (-90.0..=90.0).contains(&lat) &&
            (-180.0..=180.0).contains(&lon) &&
            (lat != 0.0 || lon != 0.0)
    }) as u8
}
