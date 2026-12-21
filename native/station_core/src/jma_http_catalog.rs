//! P2PQuake 551 HTTP catalogue only; not the live socket or Wolfx.
#[no_mangle]
pub extern "C" fn rq_jma_http_catalog_gate_v1(phase: u8, fact: i64) -> i32 {
    match phase {
        0 => i32::from(fact == 200),
        1 if fact >= 1 => 2, // a non-empty list
        1 if fact >= -1 => 1, // empty list or null
        1 => 0, // another JSON root
        2 => i32::from(fact > 0),
        _ => -1,
    }
}

#[no_mangle]
pub unsafe extern "C" fn rq_jma_http_catalog_rows_v1(
    phase: u8, name: *const u16, len: usize, latitude: f64,
    longitude: f64, scale: i64, fact: usize,
) -> i32 {
    match phase {
        0 => i32::from(fact != 0), // observed output has non-empty area text
        1 => i32::from(fact == 1), // report row is a host Map
        2 => {
            if name.is_null() || len > isize::MAX as usize / 2 { return -1; }
            let units = unsafe { std::slice::from_raw_parts(name, len) };
            let place = String::from_utf16_lossy(crate::whews_ingress::trim_utf16(units));
            if matches!(place.to_lowercase().as_str(), "" | "調査中" | "调查中" | "不明" | "不詳" | "unknown")
                || (latitude == 0.0 && longitude == 0.0) { return -1; }
            match scale {
                ..=0 if fact != 0 => 10, // Foreign unknown intensity remains publishable
                ..=0 => -1,
                1..=4 => 0, 5..=14 => 1, 15..=24 => 2, 25..=34 => 3, 35..=44 => 4,
                45..=49 => 5, 50..=54 => 6, 55..=59 => 7, 60..=64 => 8, _ => 9,
            }
        }
        _ => -1,
    }
}

#[no_mangle]
pub extern "C" fn rq_jma_http_catalog_schedule_v1(phase: u8, has_push: u8, age_us: i64) -> i64 {
    match phase {
        0 => i64::from(has_push == 0 || age_us >= 120_000_000),
        1 => 30_000_000,
        2 => 15_000_000,
        _ => -1,
    }
}

#[no_mangle]
pub unsafe extern "C" fn rq_jma_http_catalog_title_v1(data: *const u8, len: usize) -> i32 {
    if data.is_null() || len > isize::MAX as usize { return -1; }
    let wire = unsafe { std::slice::from_raw_parts(data, len) };
    let Ok([issue, free, forecast, quake]) = serde_json::from_slice::<[Vec<u16>; 4]>(wire)
    else { return -1; };
    let text = |u: &[u16]| String::from_utf16_lossy(u);
    match text(&issue).as_str() {
        "ScalePrompt" => 1,
        "Destination" => 2,
        "ScaleAndDestination" => 3,
        "DetailScale" => 4,
        "Other" => 5,
        "Foreign" => {
            // Unlike P2P WS, HTTP combines all three comment fields before matching.
            let joined = format!("{} {} {}", text(&free), text(&forecast), text(&quake));
            if joined.contains("大規模な噴火") ||
                (joined.contains("噴火") && (joined.contains("火山") || joined.contains("VAAC"))) {
                7
            } else { 6 }
        }
        _ => 0,
    }
}

#[no_mangle]
pub unsafe extern "C" fn rq_jma_http_catalog_clocks_v1(
    earthquake: *mut u16, earthquake_len: usize,
    issue: *mut u16, issue_len: usize, result: *mut i64,
) -> u8 {
    if earthquake.is_null() || issue.is_null() || result.is_null()
        || earthquake_len > isize::MAX as usize / 2 || issue_len > isize::MAX as usize / 2 {
        return 0;
    }
    let output = unsafe { std::slice::from_raw_parts_mut(result, 18) };
    output.fill(0);
    for (i, (ptr, len)) in [(earthquake, earthquake_len), (issue, issue_len)].into_iter().enumerate() {
        let text = unsafe { std::slice::from_raw_parts_mut(ptr, len) };
        for c in text.iter_mut() {
            if *c == u16::from(b'/') { *c = u16::from(b'-'); }
        }
        let value = String::from_utf16_lossy(text);
        let Some(clock) = crate::whews_ingress::generic_clock::station_instant(&value, 0)
        else { continue; };
        let Some(parts) = clock["civil"].as_array().filter(|v| v.len() == 7) else { return 0; };
        let offset = i * 9;
        output[offset] = 1;
        output[offset + 1] = i64::from(clock["isUtc"].as_bool().unwrap_or(false));
        for (index, part) in parts.iter().enumerate() {
            let Some(n) = part.as_i64() else { return 0; };
            output[offset + index + 2] = n;
        }
    }
    1
}

fn jma_dart_number(value: &str) -> f64 {
    let value = value.trim_matches(|c: char| c == '\u{feff}' || c.is_whitespace());
    match value {
        "Infinity" | "+Infinity" => f64::INFINITY,
        "-Infinity" => f64::NEG_INFINITY,
        "+NaN" => f64::from_bits(0x7ff8_0000_0000_0000),
        "NaN" | "-NaN" => f64::from_bits(0xfff8_0000_0000_0000),
        v if v.bytes().all(|b| matches!(b, b'0'..=b'9' | b'.' | b'e' | b'E' | b'+' | b'-')) =>
            v.parse().unwrap_or(0.0),
        _ => 0.0,
    }
}

#[no_mangle]
pub unsafe extern "C" fn rq_jma_http_catalog_numbers_v1(
    data: *const u8, len: usize, result: *mut u64,
) -> u8 {
    if data.is_null() || result.is_null() || len > isize::MAX as usize { return 0; }
    let wire = unsafe { std::slice::from_raw_parts(data, len) };
    let Ok(values) = serde_json::from_slice::<[(bool, Vec<u16>); 4]>(wire) else { return 0; };
    for (i, (num, units)) in values.into_iter().enumerate() {
        let text = String::from_utf16_lossy(&units);
        let trim = |ch: char| ch == '\u{feff}' || ch.is_whitespace();
        let v = if num {
            jma_dart_number(&text)
        } else if i == 3 {
            let depth = text.to_lowercase();
            match depth.trim_matches(trim) {
                "ごく浅い" | "very shallow" => 0.0,
                "不明" | "unknown" => -1.0,
                d => jma_dart_number(&d.replace("km", "")),
            }
        } else {
            let value = text.trim_matches(trim);
            match value.as_bytes().first() {
                Some(b'N' | b'n' | b'E' | b'e') => jma_dart_number(&value[1..]),
                Some(b'S' | b's' | b'W' | b'w') => -jma_dart_number(&value[1..]),
                _ => jma_dart_number(value),
            }
        };
        unsafe { result.add(i).write(v.to_bits()); }
    }
    1
}

#[no_mangle]
pub unsafe extern "C" fn rq_jma_http_catalog_max_scale_v1(text: *const u16, len: usize) -> i64 {
    if text.is_null() || len > isize::MAX as usize / 2 { return 0; }
    let units = unsafe { std::slice::from_raw_parts(text, len) };
    let text = String::from_utf16_lossy(crate::whews_ingress::trim_utf16(units));
    let (negative, body) = if let Some(s) = text.strip_prefix('-') {
        (true, s)
    } else { (false, text.strip_prefix('+').unwrap_or(&text)) };
    if let Some(hex) = body.strip_prefix("0x").or_else(|| body.strip_prefix("0X")) {
        if hex.is_empty() || !hex.bytes().all(|c| c.is_ascii_hexdigit()) { return 0; }
        return u64::from_str_radix(hex, 16).ok().map_or(0, |n|
            if negative { (n as i64).wrapping_neg() } else { n as i64 });
    }
    text.parse::<i64>().unwrap_or(0)
}


#[cfg(target_arch = "wasm32")]
thread_local! {
    // Explicit alignment for existing UTF-16 and i64/usize FFI arguments.
    static JMA_551_WEB_WIRE: std::cell::RefCell<Vec<u64>> =
        const { std::cell::RefCell::new(Vec::new()) };
}

#[cfg(target_arch = "wasm32")]
#[no_mangle]
pub extern "C" fn rq_jma_551_web_scratch(words: usize) -> *mut u64 {
    if words == 0 || words > (isize::MAX as usize) / 8 {
        return std::ptr::null_mut();
    }
    JMA_551_WEB_WIRE.with_borrow_mut(|s| {
        if s.try_reserve_exact(words.saturating_sub(s.len())).is_err() {
            return std::ptr::null_mut();
        }
        s.resize(words, 0);
        s.as_mut_ptr()
    })
}

#[cfg(target_arch = "wasm32")]
#[no_mangle]
pub extern "C" fn rq_jma_551_web_release() {
    JMA_551_WEB_WIRE.with_borrow_mut(|s| *s = Vec::new());
}
