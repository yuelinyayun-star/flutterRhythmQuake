//! Standalone Jian/China public product decisions. No credential or transport operations.
#[no_mangle]
pub unsafe extern "C" fn rq_icl_product_kind_v1(ptr: *const u8, len: usize) -> u8 {
    if ptr.is_null() || len > isize::MAX as usize {
        return 0;
    }
    match unsafe { std::slice::from_raw_parts(ptr, len) } {
        b"all" => 2,
        b"" | b"icl" | b"iclEew" | b"update" => 1,
        _ => 0,
    }
}
#[no_mangle]
pub extern "C" fn rq_icl_product_admit_v1(revision: i64, lat: f64, lng: f64, fields: u8) -> u8 {
    (revision >= 1 && fields == 7 &&
     (-90.0..=90.0).contains(&lat) &&
     (-180.0..=180.0).contains(&lng) &&
     (lat != 0.0 || lng != 0.0)) as u8
}
#[no_mangle]
pub extern "C" fn rq_icl_product_intensity_v1(op: u8, a: f64, b: f64) -> f64 {
    match op {
        0 => if a.is_nan() || b > a { b } else { a },
        1 => if a.is_finite() && a > 0.0 && b.is_finite() && b >= 0.0 {
            icl_csis_level(a, b)
        } else { f64::NAN },
        2 => (a >= 6.5) as u8 as f64,
        _ => f64::NAN,
    }
}

// Current Dart zero-surface-distance behavior: the first attenuation term
// uses the hypocentral line distance, not 0 (older shared Rust convention).
fn icl_csis_level(m: f64, dep: f64) -> f64 {
    let earth = 6371.0_f64;
    let a = earth - dep.max(10.0);
    let line = (a * a + earth * earth - 2.0 * a * earth).sqrt();
    let length = 10_f64.powf((m - 3.821) / 1.86);
    let hypo = [line - 10.0 - length, -length, 0.2 * (line - 10.0), 0.0]
        .into_iter()
        .reduce(|a, b| if a > b { a } else { b })
        .unwrap();
    let cea = |d: f64| 1.297 * m - 4.368 * (d + 15.0).ln() / std::f64::consts::LN_10 + 5.363;
    let value = (cea(line) + cea(hypo)) / 2.0;
    if value.is_nan() { 12.0 } else { value.clamp(0.0, 12.0).round() }
}
