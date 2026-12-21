//! Independent China EEW ICL HTTP client decisions. Transport remains with the host.
#[no_mangle]
pub extern "C" fn rq_chinaeew_icl_http_v1(op: u8, a: i64, b: i64) -> i64 {
    match op {
        0 => (a == 200) as i64,
        1 => (a == 1 && b == 1) as i64,
        2 => (a == b) as i64,
        3 => (a >= 1 && a > b) as i64,
        4 => a.saturating_sub(200).max(0),
        5 => ((-30_000_000..=120_000_000).contains(&a)) as i64,
        6 => 15,
        7 => 30,
        255 => 1,
        _ => -1,
    }
}
