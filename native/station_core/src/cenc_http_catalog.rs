//! HTTP-only Wolfx CENC catalogue policy; independent of its websocket.
#[no_mangle]
pub extern "C" fn rq_cenc_http_catalog_gate_v1(phase: u8, fact: i64) -> u8 {
    u8::from(match phase {
        0 => fact == 200,
        1 => fact == 1, // decoded Map
        2 => fact > 0, // converted output is publishable
        _ => false,
    })
}

#[no_mangle]
pub extern "C" fn rq_cenc_http_catalog_schedule_v1(phase: u8, state: u8, age_us: i64) -> i64 {
    match phase {
        0 => i64::from(state == 0), // ignore second start while timer is active
        1 => i64::from(state == 0 || age_us >= 120_000_000),
        2 => 120_000_000, // default periodic tick
        3 => 15_000_000,  // HTTP timeout
        _ => -1,
    }
}

fn cenc_catalogue_number(value: &serde_json::Value) -> Option<f64> {
    if let Some(bits) = value.get("f64").and_then(serde_json::Value::as_i64) {
        return Some(f64::from_bits(bits as u64));
    }
    if let Some(n) = value.as_f64() {
        return Some(n);
    }
    let s = value
        .as_str()?
        .trim_matches(|c: char| c.is_whitespace() || c == '\u{feff}');
    match s {
        "NaN" | "+NaN" | "-NaN" => Some(f64::NAN),
        "Infinity" | "+Infinity" => Some(f64::INFINITY),
        "-Infinity" => Some(f64::NEG_INFINITY),
        _ if s
            .bytes()
            .any(|b| b.is_ascii_alphabetic() && b != b'e' && b != b'E') =>
        {
            None
        }
        _ => s.parse().ok(),
    }
}

fn cenc_catalogue_rows(input: &serde_json::Value) -> serde_json::Value {
    use serde_json::json;
    let mut result = Vec::new();
    for row in input.as_array().into_iter().flatten() {
        let Some(key) = row[0].as_str().filter(|key| key.starts_with("No")) else {
            continue;
        };
        if !row[1].is_object() {
            continue;
        }
        let fields = &row[1]["fields"];
        let texts = &row[1]["texts"];
        let choose = |a: &str, b: &str| {
            if fields[a].is_null() {
                &fields[b]
            } else {
                &fields[a]
            }
        };
        let location = if fields["location"].is_null() {
            &texts["placeName"]
        } else {
            &texts["location"]
        };
        let review = if fields["type"].is_null() {
            &texts["reviewType"]
        } else {
            &texts["type"]
        };
        let origin_text = choose("originTime", "time");
        let report_text = &fields["ReportTime"];
        let bits = |value: f64| value.to_bits() as i64;
        let magnitude = cenc_catalogue_number(choose("magnitude", "Magnitude")).unwrap_or(-1.0);
        let depth = cenc_catalogue_number(choose("depth", "Depth")).unwrap_or(-1.0);
        let lat = cenc_catalogue_number(choose("latitude", "Latitude")).unwrap_or(0.0);
        let lon = cenc_catalogue_number(choose("longitude", "Longitude")).unwrap_or(0.0);
        let intensity = cenc_catalogue_number(choose("intensity", "maxIntensity"));
        if (!origin_text.is_null() && !origin_text.is_string())
            || (!report_text.is_null() && !report_text.is_string())
            || intensity.is_some_and(|n| !n.is_finite())
        {
            let failure = if !origin_text.is_null() && !origin_text.is_string() {
                "origin"
            } else if intensity.is_some_and(|n| !n.is_finite()) {
                "intensity"
            } else {
                "report"
            };
            return json!({"failure":failure,"key":key,"intensity":intensity.map(bits)});
        }
        let clock = |text: &serde_json::Value| {
            let wire = json!({"clockTexts":{"time":text.as_str().map(|v| v.encode_utf16().collect::<Vec<_>>())}});
            crate::whews_ingress::generic_clock::typed_wire(&wire, "time", 480)
        };
        result.push(json!({
            "key":key,"location":location.as_str().unwrap_or_default(),"rawReview":review.as_str().unwrap_or_default(),
            "magnitude":bits(magnitude),"depth":bits(depth),"latitude":bits(lat),"longitude":bits(lon),
            "maxIntensity":intensity.map_or(0, |n| n.round() as i64),
            "origin":clock(origin_text),"report":clock(report_text)
        }));
    }
    json!({"rows":result})
}

/// Ordered HTTP-only
/// # Safety
/// Input must be readable for input_len bytes; non-null nonoverlapping output
/// must be writable for output_cap bytes.
#[no_mangle]
pub unsafe extern "C" fn rq_cenc_http_catalog_rows_v1(
    input: *const u8,
    input_len: usize,
    output: *mut u8,
    output_cap: usize,
) -> isize {
    if input.is_null() || input_len > isize::MAX as usize {
        return -1;
    }
    let wire = unsafe { std::slice::from_raw_parts(input, input_len) };
    let Ok(data) = serde_json::from_slice::<serde_json::Value>(wire) else {
        return -1;
    };
    let Ok(encoded) = serde_json::to_vec(&cenc_catalogue_rows(&data)) else {
        return -1;
    };
    let Ok(len) = isize::try_from(encoded.len()) else {
        return -1;
    };
    if !output.is_null() && output_cap >= encoded.len() {
        unsafe {
            std::ptr::copy_nonoverlapping(encoded.as_ptr(), output, encoded.len());
        }
    }
    len
}
