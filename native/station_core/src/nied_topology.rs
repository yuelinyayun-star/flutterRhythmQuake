//! Complete NIED neighbour preparation from original directory coordinates.
//! Preserve distance/ID ordering, sparse fallback and four-direction coverage.
#[path = "nied_live_policy.rs"]
mod nied_live_policy;
#[path = "srev_projection_state.rs"]
mod srev_projection_state;

use serde_json::{json, Value};
use std::f64::consts::PI;
use std::ffi::c_void;

fn distance(a: &[f64], b: &[f64]) -> f64 {
    let dlat = (b[0] - a[0]) * PI / 180.0;
    let dlon = (b[1] - a[1]) * PI / 180.0;
    let lat1 = a[0] * PI / 180.0;
    let lat2 = b[0] * PI / 180.0;
    let x = (dlat / 2.0).sin();
    let y = (dlon / 2.0).sin();
    let value = x * x + lat1.cos() * lat2.cos() * y * y;
    let value = if value.is_nan() {
        1.0
    } else {
        value.clamp(0.0, 1.0)
    };
    6371.0 * 2.0 * value.sqrt().atan2((1.0 - value).sqrt())
}
fn direction(a: &[f64], b: &[f64]) -> usize {
    let phi1 = a[0] * PI / 180.0;
    let phi2 = b[0] * PI / 180.0;
    let delta = (b[1] - a[1]) * PI / 180.0;
    let y = delta.sin() * phi2.cos();
    let x = phi1.cos() * phi2.sin() - phi1.sin() * phi2.cos() * delta.cos();
    let bearing = (y.atan2(x) * 180.0 / PI + 360.0).rem_euclid(360.0);
    (((bearing + 45.0).rem_euclid(360.0) / 90.0) as usize) % 4
}
fn build(ids: &[i64], xy: &[f64], codes: &[String]) -> Result<Vec<u8>, ()> {
    let count = ids.len();
    let mut rows = Vec::<Value>::with_capacity(count);
    let mut distances = vec![0.0; count];
    let mut indices = vec![0u32; count];
    for i in 0..count {
        let first = &xy[i * 2..i * 2 + 2];
        for (j, value) in distances.iter_mut().enumerate() {
            *value = distance(first, &xy[j * 2..j * 2 + 2]);
        }
        let used = unsafe {
            crate::topology_sort::rq_topology_sort(
                distances.as_ptr(),
                ids.as_ptr(),
                count,
                indices.as_mut_ptr(),
            )
        };
        if used < 0 {
            return Err(());
        }
        let sorted = &indices[..used as usize];
        let mut nearby = Vec::new();
        let mut nearby_count = 0;
        for &j in sorted {
            let j = j as usize;
            if distances[j] > 30.0 {
                break;
            }
            nearby_count += 1;
            if nearby.len() < 6 {
                nearby.push(codes[j].clone());
            }
        }
        if nearby_count <= 1 {
            if let Some(&j) = sorted
                .iter()
                .find(|&&j| distances[j as usize] > 30.0 && distances[j as usize] <= 40.0)
            {
                if nearby.len() < 6 {
                    nearby.push(codes[j as usize].clone());
                }
            }
        }
        let mut selected = Vec::new();
        let mut covered = [false; 4];
        for &j in sorted {
            let j = j as usize;
            if distances[j] > 30.0 {
                break;
            }
            selected.push(ids[j]);
            if ids[j] != ids[i] {
                covered[direction(first, &xy[j * 2..j * 2 + 2])] = true;
            }
        }
        for &j in sorted {
            if covered.iter().all(|&v| v) {
                break;
            }
            let j = j as usize;
            if ids[j] == ids[i] || distances[j] <= 30.0 {
                continue;
            }
            let d = direction(first, &xy[j * 2..j * 2 + 2]);
            if !covered[d] {
                covered[d] = true;
                selected.push(ids[j]);
            }
        }
        rows.push(json!([ids[i].to_string(), codes[i], selected, nearby]));
    }
    Ok(crate::station_json::pack_value(&Value::Array(rows)))
}
/// Caller owns original ids[count], coordinates[count*2] and UTF-8 codes array.
/// The returned immutable tree owns its bytes and retains no caller pointers.
#[no_mangle]
pub unsafe extern "C" fn rq_nied_topology_build(
    ids: *const i64,
    coordinates: *const f64,
    count: usize,
    codes: *const u8,
    codes_len: usize,
) -> *mut c_void {
    if ids.is_null()
        || coordinates.is_null()
        || codes.is_null()
        || count > 1048576
        || codes_len > 64 * 1024 * 1024
    {
        return std::ptr::null_mut();
    }
    std::panic::catch_unwind(|| unsafe {
        let Ok(codes) =
            serde_json::from_slice::<Vec<String>>(std::slice::from_raw_parts(codes, codes_len))
        else {
            return std::ptr::null_mut();
        };
        if codes.len() != count {
            return std::ptr::null_mut();
        }
        match build(
            std::slice::from_raw_parts(ids, count),
            std::slice::from_raw_parts(coordinates, count * 2),
            &codes,
        ) {
            Ok(bytes) => Box::into_raw(Box::new(bytes)).cast(),
            Err(()) => std::ptr::null_mut(),
        }
    })
    .unwrap_or(std::ptr::null_mut())
}
#[no_mangle]
pub unsafe extern "C" fn rq_nied_topology_bytes(
    handle: *const c_void,
    len: *mut usize,
) -> *const u8 {
    if handle.is_null() || len.is_null() {
        return std::ptr::null();
    }
    let bytes = unsafe { &*handle.cast::<Vec<u8>>() };
    unsafe {
        *len = bytes.len();
    }
    bytes.as_ptr()
}
#[no_mangle]
pub unsafe extern "C" fn rq_nied_topology_free(handle: *mut c_void) {
    if !handle.is_null() {
        unsafe {
            drop(Box::from_raw(handle.cast::<Vec<u8>>()));
        }
    }
}

/// The display detector intentionally uses its original distance-only sort
/// (including equal-distance ordering), rather than the HYP distance/ID sort.
pub(crate) fn display_detector(xy: &[f64]) -> crate::ka_detector::Detector {
    fn km(a: &[f64], b: &[f64]) -> f64 {
        let r = 0.017453292519943295;
        let lat = (b[0] - a[0]) * r;
        let lng = (b[1] - a[1]) * r;
        let lat1 = a[0] * r;
        let lat2 = b[0] * r;
        let x = (lat / 2.0).sin();
        let y = (lng / 2.0).sin();
        2.0 * 6371.0 * (x * x + y * y * lat1.cos() * lat2.cos()).sqrt().asin()
    }
    let count = xy.len() / 2;
    let mut adjacency = Vec::with_capacity(count);
    for i in 0..count {
        let mut near = vec![];
        let mut fallback: Option<(usize, f64)> = None;
        for j in 0..count {
            let d = if i == j {
                0.0
            } else {
                km(&xy[i * 2..i * 2 + 2], &xy[j * 2..j * 2 + 2])
            };
            if d <= 30.0 {
                near.push((j, d));
            } else if d <= 40.0 && fallback.is_none_or(|(_, old)| d <= old) {
                fallback = Some((j, d));
            }
        }
        if near.len() <= 1 {
            if let Some(v) = fallback {
                near.push(v);
            }
        }
        crate::palert_distance_sort::sort(&mut near);
        near.truncate(6);
        adjacency.push(near.into_iter().map(|(i, _)| i).collect::<Vec<_>>());
    }
    let mut distances = std::collections::HashMap::new();
    for row in &adjacency {
        for (a, &first) in row.iter().enumerate() {
            for &second in &row[a + 1..] {
                distances
                    .entry((first as u32, second as u32))
                    .or_insert_with(|| {
                        km(
                            &xy[first * 2..first * 2 + 2],
                            &xy[second * 2..second * 2 + 2],
                        )
                    });
            }
        }
    }
    crate::ka_detector::Detector::from_topology(&adjacency, distances)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn immutable_result_keeps_directory_order_unicode_and_equal_distance_id_order() {
        // Codec/tie boundary inputs, not earthquake fixtures or measurements.
        let ids = [2, 1];
        let xy = [35.0, 140.0, 35.0, 140.0];
        let codes = vec!["日本\0".to_owned(), "站点".to_owned()];
        let encoded = serde_json::to_vec(&codes).unwrap();
        unsafe {
            let owner = rq_nied_topology_build(
                ids.as_ptr(),
                xy.as_ptr(),
                2,
                encoded.as_ptr(),
                encoded.len(),
            );
            assert!(!owner.is_null());
            let mut size = 0;
            let bytes = rq_nied_topology_bytes(owner, &mut size);
            let value =
                crate::station_json::unpack_value(std::slice::from_raw_parts(bytes, size), 0)
                    .unwrap();
            assert_eq!(
                value,
                json!([
                    ["2", "日本\0", [1, 2], ["站点", "日本\0"]],
                    ["1", "站点", [1, 2], ["站点", "日本\0"]]
                ])
            );
            rq_nied_topology_free(owner);
            assert_eq!(ids, [2, 1]);
            assert_eq!(xy, [35.0, 140.0, 35.0, 140.0]);
            assert!(rq_nied_topology_build(
                ids.as_ptr(),
                xy.as_ptr(),
                1,
                encoded.as_ptr(),
                encoded.len()
            )
            .is_null());
            rq_nied_topology_free(std::ptr::null_mut());
        }
    }
}
 
// 0 reject, 1 unchanged, 2 rebuild. Wire coordinates preserve infinities and
// encode NaN as null (NaN must not match another NaN).
fn array_directory(v: &Value) -> i32 {
    let Some(next) = v["coordinates"].as_array() else { return 0 };
    let Some(old) = v["old"].as_array() else { return 0 };
    if next.is_empty() { return 3; }
    if v["values"].as_u64() != Some(next.len() as u64) { return 0; }
    let jian = v["jian"].as_bool() == Some(true);
    let keys = ["codes", "names", "regions", "types"];
    if jian && (keys.iter().any(|k| v[*k].as_array().map(Vec::len) != Some(next.len()))
        || v["codes"].as_array().unwrap().iter().any(|x| x.as_str().is_none_or(str::is_empty))) {
        return 0;
    }
    if old.len() != next.len() { return 2; }
    let coord_eq = |a: &Value, b: &Value| match (a.as_f64(), b.as_f64()) {
        (Some(a), Some(b)) => a == b,
        _ => a.as_str().is_some() && a.as_str() == b.as_str(),
    };
    for (i, (new, old)) in next.iter().zip(old).enumerate() {
        if !coord_eq(&new[0], &old[0]) || !coord_eq(&new[1], &old[1]) { return 2; }
        if jian {
            for (j, key) in keys.iter().enumerate() {
                let incoming = v[*key][i].as_str().unwrap_or("");
                if (j == 0 || !incoming.is_empty()) && old[2+j].as_str() != Some(incoming) {
                    return 2;
                }
            }
        }
    }
    1
}

#[no_mangle]
pub unsafe extern "C" fn rq_nied_array_directory_v1(input: *const u8, bytes: usize) -> i32 {
    if input.is_null() || bytes > isize::MAX as usize { return 0; }
    let data = unsafe { std::slice::from_raw_parts(input, bytes) };
    serde_json::from_slice(data).ok().as_ref().map_or(0, array_directory)
}

#[test]
fn array_directory_preserves_jian_optional_metadata() {
    let mut v = json!({"jian": true, "values": 1, "coordinates": [[-0.0,2.0]],
        "old": [[0.0,2.0,"A","name","region","type"]], "codes":["A"], "names":[""],
        "regions":[""], "types":[""]});
    assert_eq!(array_directory(&v), 1);
    v["regions"][0] = json!("new");
    assert_eq!(array_directory(&v), 2);
    v["codes"][0] = json!("");
    assert_eq!(array_directory(&v), 0);
    v["coordinates"] = json!([]);
    assert_eq!(array_directory(&v), 3);
}

const NO_STAMP: i64 = i64::MIN;
fn frame_output(rows: &[[i64; 6]], choose_receipt: bool) -> (i64, i64, Vec<[i64; 5]>) {
    let (mut data, mut receipt) = (-1, -1);
    let (mut newest_data, mut newest_receipt) = (NO_STAMP, NO_STAMP);
    let mut obs = Vec::new();
    for (index, &[stamp, received, update, active, ka, detect]) in rows.iter().enumerate() {
        let index = index as i64;
        if stamp > newest_data { data = index; newest_data = stamp; }
        if choose_receipt && received > newest_receipt { receipt = index; newest_receipt = received; }
        if active != 0 {
            let level = match ka {
                ..=7 => 0, 8..=9 => 1, 10..=11 => 2, 12..=13 => 3, 14..=15 => 4,
                16 => 5, 17 => 6, 18 => 7, 19 => 8, _ => 9,
            };
            let quarters = match ka { ..=0 => -12, 20.. => 26, _ => ka * 2 - 13 };
            let kind = if stamp != NO_STAMP { 0 } else if update != NO_STAMP { 1 } else { 2 };
            obs.push([index, kind, level, quarters, i64::from(detect == 1) | (i64::from(detect >= 6) << 1)]);
        }
    }
    (data, receipt, obs)
}

#[no_mangle]
pub unsafe extern "C" fn rq_nied_frame_output_v1(
    input: *const [i64; 6], count: usize, receipt: i32, out: *mut i64,
) -> i32 {
    if input.is_null() || out.is_null() || count > isize::MAX as usize / 48 - 1 { return 0; }
    let rows = unsafe { std::slice::from_raw_parts(input, count) };
    let (stamp, arrival, obs) = frame_output(rows, receipt != 0);
    unsafe {
        *out = stamp; *out.add(1) = arrival; *out.add(2) = obs.len() as i64;
        for (i, row) in obs.iter().enumerate() {
            std::ptr::copy_nonoverlapping(row.as_ptr(), out.add(3 + i*5), 5);
        }
    }
    1
}

#[test]
fn frame_output_uses_first_tied_stamp_and_preserves_obs_ka() {
    let rows = [[4, 1, 9, 1, 16, 1], [4, 9, 1, 0, 17, 6],
        [NO_STAMP, 9, 3, 1, -3, 6], [NO_STAMP, NO_STAMP, NO_STAMP, 1, 30, 0]];
    let (data, receipt, obs) = frame_output(&rows, true);
    assert_eq!((data, receipt), (0, 1));
    assert_eq!(obs, [[0, 0, 5, 19, 1], [2, 1, 0, -12, 2], [3, 2, 9, 26, 0]]);
    assert_eq!(frame_output(&rows, false).1, -1);
}
