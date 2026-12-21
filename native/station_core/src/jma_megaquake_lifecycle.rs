fn priority(keyword: i64) -> i64 {
    // Stable ABI indexes defined in JmaMegaquakeKeyword and checked at call site.
    match keyword {
        0 => 30,
        1 => 50,
        2 | 6 => 40,
        3 => 10,
        4 => 20,
        5 => 12,
        _ => 0,
    }
}
#[no_mangle]
pub extern "C" fn rq_jma_megaquake_lifecycle_v1(phase: u8, a: i64, b: i64, c: i64) -> i64 {
    match phase {
        0 => i64::from(a & 1 == 0 && (a & 2 == 0 || b > c)), // canceled, optional deadline, now
        1 => i64::from(a == 0 || b >= c), // missing time allowed; existing versus incoming
        2 => i64::from(a != 0 && b != 0 && (0..=2).contains(&c)), // family, VYSE51, prior keyword
        3 => priority(a),
        4 => i64::from(a > 200),  // seen-ID capacity
        5 => 12,                  // considered-entry cap
        6 => b.saturating_sub(a), // delay, now, soonest
        7 => i64::from(b < a),    // choose earlier expiry
        _ => -1,
    }
}
