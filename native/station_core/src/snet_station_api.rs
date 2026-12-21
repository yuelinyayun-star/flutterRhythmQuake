use std::slice;

const ENTRIES: [f64; 30] = [
    -3.0, -2.5, -2.0, -1.5, -1.17, -0.84, -0.5, -0.17, 0.16, 0.5, 0.83, 1.16,
    1.5, 1.83, 2.16, 2.5, 2.83, 3.16, 3.5, 3.83, 4.16, 4.5, 4.75, 5.0, 5.25,
    5.5, 5.75, 6.0, 6.25, 6.5,
];
const TILE: usize = 256 * 256 * 4;

/// Returns 0 for no admissible latest row, 1 for a new pair, and 2 for the same pair.
#[no_mangle]
pub unsafe extern "C" fn rq_snet_target_decision_v1(ptr: *const u8, len: usize) -> i32 {
    if ptr.is_null() || len == 0 || len > isize::MAX as usize {
        return -1;
    }
    let Ok(input) = serde_json::from_slice::<serde_json::Value>(unsafe { slice::from_raw_parts(ptr, len) }) else {
        return -1;
    };
    let Some(latest) = input.get(0).and_then(|v| v.as_array()).and_then(|v| v.last()) else {
        return 0;
    };
    let (Some(base), Some(valid)) = (latest["basetime"].as_str(), latest["validtime"].as_str()) else {
        return 0;
    };
    if input.get(1).and_then(|v| v.as_str()) == Some(base)
        && input.get(2).and_then(|v| v.as_str()) == Some(valid) { 2 } else { 1 }
}

#[no_mangle]
pub extern "C" fn rq_snet_poll_decision_v1(op: i32, observed: i64, current: i64) -> i32 {
    match op {
        0 => i32::from(observed == current),
        1 => i32::from(observed >= 3) | (i32::from(observed % 10 == 0) << 1),
        _ => -1,
    }
}

/// PNG decoding is host IO; Rust owns tile geometry, alpha masking and station projection.
/// Output per station is [-2,0] outside the image, [-1,0] inactive, or [level,shindo].
#[no_mangle]
pub unsafe extern "C" fn rq_snet_project_tiles_v1(
    north: *const u8, south: *const u8, xy: *const i32, count: usize, output: *mut f64
) -> i32 {
    if north.is_null() || south.is_null() || xy.is_null() || output.is_null() || count > 100_000 {
        return -1;
    }
    let tiles = unsafe { [slice::from_raw_parts(north, TILE), slice::from_raw_parts(south, TILE)] };
    let coords = unsafe { slice::from_raw_parts(xy, count * 2) };
    let out = unsafe { slice::from_raw_parts_mut(output, count * 2) };
    for (position, row) in coords.chunks_exact(2).zip(out.chunks_exact_mut(2)) {
        let (x,y) = (position[0],position[1]);
        row.copy_from_slice(&[-2.0,0.0]);
        if !(0..256).contains(&x) || !(0..512).contains(&y) { continue; }
        row.copy_from_slice(&[-1.0,0.0]);
        let i = ((y as usize % 256) * 256 + x as usize) * 4;
        let pixel = &tiles[y as usize / 256][i..i+4];
        let (r,g,b) = (pixel[0],pixel[1],pixel[2]);
        if pixel[3] < 128 || (r,g,b)==(0,0,0) { continue; }
        let shindo = super::position(r,g,b).map(|p|10.0*p-3.0).or_else(||super::palette(r,g,b));
        if let Some(value) = shindo {
            if let Some(level) = ENTRIES.iter().rposition(|entry|value>=*entry) {
                row.copy_from_slice(&[level as f64,value]);
            }
        }
    }
    0
}
