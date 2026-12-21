use serde_json::{json, Value};

fn contours(raw: &Value) -> Result<Value, &'static str> {
    let features = raw["features"]
        .as_array()
        .filter(|_| raw["type"].as_str() == Some("FeatureCollection"))
        .ok_or("USGS MMI FeatureCollection")?;
    let mut out = Vec::with_capacity(features.len());
    for feature in features {
        if !feature.is_object() || feature["type"].as_str() != Some("Feature") {
            return Err("USGS MMI feature");
        }
        let (properties, geometry) = (&feature["properties"], &feature["geometry"]);
        if !properties.is_object() || !geometry.is_object() {
            return Err("USGS MMI properties/geometry");
        }
        let value = properties["value"]
            .as_f64()
            .filter(|v| (0.0..=12.0).contains(v));
        let weight = properties["weight"]
            .as_f64()
            .filter(|w| w.is_finite() && *w > 0.0);
        let color = properties["color"]
            .as_str()
            .filter(|c| {
                c.starts_with('#')
                    && c.len() == 7
                    && c.as_bytes()[1..].iter().all(u8::is_ascii_hexdigit)
            })
            .and_then(|c| u32::from_str_radix(&c[1..], 16).ok());
        let (Some(value), Some(weight), Some(color)) = (value, weight, color) else {
            return Err("USGS MMI style/value");
        };
        if properties["units"].as_str() != Some("mmi") {
            return Err("USGS MMI style/value");
        }
        let Some(coordinates) = geometry["coordinates"].as_array() else {
            return Err("USGS MMI lines");
        };
        let raw_lines: &[Value] = match geometry["type"].as_str() {
            Some("MultiLineString") => coordinates,
            Some("LineString") => std::slice::from_ref(&geometry["coordinates"]),
            _ => return Err("USGS MMI lines"),
        };
        let mut lines = Vec::with_capacity(raw_lines.len());
        for raw_line in raw_lines {
            let line = raw_line
                .as_array()
                .filter(|p| p.len() >= 2)
                .ok_or("USGS MMI line")?;
            let mut points = Vec::with_capacity(line.len());
            for point in line {
                let xy = point
                    .as_array()
                    .filter(|p| p.len() >= 2)
                    .ok_or("USGS MMI coordinate")?;
                let lng = xy[0]
                    .as_f64()
                    .filter(|p| p.abs() <= 360.)
                    .ok_or("USGS MMI coordinate")?;
                let lat = xy[1]
                    .as_f64()
                    .filter(|p| p.abs() <= 90.)
                    .ok_or("USGS MMI coordinate")?;
                points.push([lat, lng]);
            }
            lines.push(points);
        }
        out.push(json!({"value":value,"weight":weight,"colorArgb":color|0xFF000000,"lines":lines}));
    }
    Ok(json!(out))
}

#[no_mangle]
pub unsafe extern "C" fn rq_usgs_shakemap_contours_v1(
    input: *const u8,
    len: usize,
    output: *mut u8,
    cap: usize,
) -> isize {
    if input.is_null() || len > 64 * 1024 * 1024 {
        return -1;
    }
    let raw = unsafe { std::slice::from_raw_parts(input, len) };
    let parsed = serde_json::from_slice(raw)
        .map_err(|_| "USGS MMI FeatureCollection")
        .and_then(|v| contours(&v));
    let result = match parsed {
        Ok(lines) => json!({"contours":lines}),
        Err(error) => json!({"error":error}),
    };
    let Ok(bytes) = serde_json::to_vec(&result) else {
        return -1;
    };
    if output.is_null() {
        return bytes.len() as isize;
    }
    if cap < bytes.len() {
        return -1;
    }
    unsafe { std::ptr::copy_nonoverlapping(bytes.as_ptr(), output, bytes.len()) };
    bytes.len() as isize
}

/// Pure selection rules, independent of the contour parsing switch. Numeric
/// facts cross as IEEE-754 or UTC integer microseconds, never JSON floats.
#[no_mangle]
pub extern "C" fn rq_usgs_shakemap_select_gate_v1(threshold: f64, magnitude: f64) -> u8 {
    u8::from(threshold >= 0.0 && (threshold == 0.0 || magnitude >= threshold))
}

#[no_mangle]
pub unsafe extern "C" fn rq_usgs_shakemap_select_match_v1(
    known_id: *const u16,
    known_len: usize,
    wanted_id: *const u16,
    wanted_len: usize,
    known_us: i64,
    wanted_us: i64,
    known_lat: f64,
    wanted_lat: f64,
    known_lon: f64,
    wanted_lon: f64,
) -> u8 {
    if known_id.is_null()
        || wanted_id.is_null()
        || known_len > 16 * 1024 * 1024
        || wanted_len > known_len
    {
        return 0;
    }
    let known = unsafe { std::slice::from_raw_parts(known_id, known_len) };
    let wanted = unsafe { std::slice::from_raw_parts(wanted_id, wanted_len) };
    let difference = (i128::from(known_us) - i128::from(wanted_us)) / 1000;
    u8::from(
        known.ends_with(wanted)
            && difference.abs() <= 1000
            && (known_lat - wanted_lat).abs() <= 0.011
            && (known_lon - wanted_lon).abs() <= 0.011,
    )
}
