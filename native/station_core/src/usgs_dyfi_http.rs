//! USGS DYFI API decisions, separate from transport and DTO projections.
#[no_mangle]
pub extern "C" fn rq_usgs_dyfi_http_v1(op: u8, a: i64, b: i64) -> i64 {
    match op {
        0 => (a == 200) as i64,
        1 => (a >= b) as i64,
        2 => (a == b) as i64,
        3 => 50,
        4 => 3,
        5 => 20,
        6 => ((-1000..=1000).contains(&a)) as i64,
        255 => 1,
        _ => -1,
    }
}

#[no_mangle]
pub extern "C" fn rq_usgs_dyfi_compare_v1(op: u8, a: f64, b: f64) -> u8 {
    match op {
        0 => (b >= 0.0 && (b == 0.0 || a >= b)) as u8,
        1 => ((a - b).abs() <= 0.011) as u8,
        _ => 0,
    }
}

#[no_mangle]
pub extern "C" fn rq_usgs_dyfi_product_cmp_v1(a: f64, b: f64) -> i8 {
    use std::cmp::Ordering::*;
    let order = match (a.is_nan(), b.is_nan()) {
        (true, true) => Equal,
        (true, false) => Greater,
        (false, true) => Less,
        (false, false) => a.total_cmp(&b),
    };
    match order {
        Less => -1,
        Equal => 0,
        Greater => 1,
    }
}

#[no_mangle]
pub extern "C" fn rq_usgs_dyfi_product_values_v1(max: f64, has_max: u8, count: i64) -> u8 {
    ((has_max == 0 || (max.is_finite() && (max == 0.0 || max >= 1.0) && max <= 12.0))
        && count >= 0) as u8
}
