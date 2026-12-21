/// Lifecycle policy for WHEWS on-demand official ashfall supplementation.
/// Dart retains typed cache payloads, futures, publication and socket I/O.
#[no_mangle]
pub extern "C" fn rq_whews_ashfall_enrichment_v1(phase: u8, a: i64, b: i64, c: i64) -> i64 {
    let outcome = match phase {
        0 => a != 0 && b != 0 && c == 0, // eligibility
        1 => a != 0,                     // cached payload
        2 => a == 0,                     // admit new fetch after base publication
        3 => a != 0,                     // clear a matching pending future
        4 => a != 0 && b == c,           // publish nonempty same-generation correction
        5 => a > 128,                    // evict oldest after writing
        _ => return -1,
    };
    i64::from(outcome)
}

#[cfg(test)]
mod tests {
    use super::rq_whews_ashfall_enrichment_v1 as choose;

    #[test]
    fn preview_preserves_eligibility_pending_generation_and_eviction_boundaries() {
        for volcano in 0..=1 {
            for ashfall in 0..=1 {
                for canceled in 0..=1 {
                    assert_eq!(
                        choose(0, volcano, ashfall, canceled),
                        volcano & ashfall & (1 - canceled)
                    );
                }
            }
        }
        for present in 0..=1 {
            assert_eq!(choose(1, present, 0, 0), present);
            assert_eq!(choose(2, present, 0, 0), 1 - present);
            assert_eq!(choose(3, present, 0, 0), present);
            assert_eq!(choose(4, present, 6, 6), present);
            assert_eq!(choose(4, present, 6, 7), 0);
        }
        assert_eq!(choose(5, 128, 0, 0), 0);
        assert_eq!(choose(5, 129, 0, 0), 1);
    }
}
