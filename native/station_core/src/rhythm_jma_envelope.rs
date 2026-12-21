//! Business classification for ordinary Rhythm JMA envelopes. No connection policy.
#[no_mangle]
pub unsafe extern "C" fn rq_rhythm_jma_envelope_class_v1(
    fields: *const u8,
    len: usize,
    channel: u8,
) -> u8 {
    if fields.is_null() || len > isize::MAX as usize || channel > 1 {
        return 0;
    }
    let bytes = unsafe { std::slice::from_raw_parts(fields, len) };
    let mut fields = bytes.split(|byte| *byte == 0);
    let (Some(kind), Some(product), Some(classification), None) =
        (fields.next(), fields.next(), fields.next(), fields.next())
    else {
        return 0;
    };
    if kind != b"data" {
        return 0;
    }
    let is_eew = product == b"VXSE42" || product == b"VXSE44" || product == b"VXSE45"
        || classification == b"eew.forecast";
    match (channel, is_eew) {
        (0, true) => 2,
        (1, false) => 1,
        _ => 0,
    }
}
