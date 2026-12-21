// Dart 3.13.5 same-time sort compatibility: BSD notice in legacy_replay_clock_SORT_LICENSE.
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};

fn report_plan(v: &Value) -> Option<Value> {
    let cursor = v["start"].as_i64()?;
    let groups = v["groups"].as_array()?;
    // Ordered append index is the second sorting key, including restored
    // reports appended after the group's ordinary reports.
    let mut records: Vec<(i64, usize, usize, bool)> = Vec::new();
    for (group, rows) in groups.iter().enumerate() {
        let mut by_slot: HashMap<i64, usize> = HashMap::new();
        let mut restored: Vec<usize> = Vec::new();
        for (index, row) in rows.as_array()?.iter().enumerate() {
            let at = row[0].as_i64()?;
            let slot = row[1].as_i64()?;
            if group != 0 && at <= cursor {
                if let Some(pos) = by_slot.get(&slot) {
                    restored[*pos] = index;
                } else {
                    by_slot.insert(slot, restored.len());
                    restored.push(index);
                }
            } else {
                records.push((at, group, index, false));
            }
        }
        records.extend(restored.into_iter().map(|i| (cursor, group, i, true)));
    }
    records.sort_by_key(|r| r.0); // stable, matches old explicit ordinal tie key
    Some(json!(records
        .into_iter()
        .map(|(_, g, i, r)| json!([g, i, r]))
        .collect::<Vec<_>>()))
}
fn station_order(v: &Value) -> Option<Value> {
    let mut rows = v["times"]
        .as_array()?
        .iter()
        .enumerate()
        .map(|(i, t)| Some((t.as_i64()?, i as i64)))
        .collect::<Option<Vec<_>>>()?;
    let last = rows.len() as isize - 1;
    // Legacy Dart List.sort is not always stable for equal station times.
    sdk_rank_sort(&mut rows, 0, last);
    Some(json!(rows.into_iter().map(|(_, i)| i).collect::<Vec<_>>()))
}
fn prepared_selection(v: &Value) -> Option<Value> {
    let anchor = v["anchor"].as_i64()?;
    let allowed = v["selected"]
        .as_array()?
        .iter()
        .filter_map(Value::as_i64)
        .collect::<HashSet<_>>();
    let selected = v["identities"]
        .as_array()?
        .iter()
        .enumerate()
        .filter_map(|(i, id)| {
            let id = id.as_i64()?;
            (id != anchor && allowed.contains(&id)).then_some(i)
        })
        .collect::<Vec<_>>();
    Some(json!(selected))
}
fn command(v: &Value) -> Option<Value> {
    Some(match v["op"].as_str()? {
        "basis" => json!(if v["arrival"] == true {
            "arrival"
        } else if v["manual"] != true {
            "report"
        } else {
            "manual"
        }),
        "overlap" => json!(
            v["candidateStart"].as_i64()? < v["anchorEnd"].as_i64()?
                && v["candidateEnd"].as_i64()? > v["anchorStart"].as_i64()?
        ),
        "endIndex" => {
            let mut best = v["anchorEnd"].as_i64()?;
            let mut selected = None;
            for (i, x) in v["times"].as_array()?.iter().enumerate() {
                let expiry = x.as_i64()?;
                if expiry > best {
                    best = expiry;
                    selected = Some(i);
                }
            }
            json!(selected)
        }
        "reports" => return report_plan(v),
        "stations" => return station_order(v),
        "loadGroupOrder" => return prepared_selection(v),
        "stationChoice" => json!(if v["already"] != true {
            0
        } else if v["sameKnownIdentity"] == true {
            1
        } else if v["eitherFile"] == true {
            3
        } else {
            2
        }),
        "stationEqual" => json!(v["left"] == v["right"]),
        "session" => json!(v["current"] == v["expected"]),
        "finish" => json!(v["pending"] != true && v["inferenceIdle"] == true),
        "window" => {
            let tail = v["ends"]
                .as_array()?
                .iter()
                .filter_map(Value::as_i64)
                .max()?;
            json!(tail.wrapping_sub(v["start"].as_i64()?))
        }
        _ => return None,
    })
}

#[no_mangle]
pub unsafe extern "C" fn rq_legacy_replay_runtime_v1(
    input: *const u8,
    size: usize,
    output: *mut u8,
    capacity: usize,
) -> isize {
    if input.is_null() || size > 128 * 1024 * 1024 {
        return -1;
    }
    std::panic::catch_unwind(|| {
        let input = unsafe { std::slice::from_raw_parts(input, size) };
        let value: Value = serde_json::from_slice(input).ok()?;
        let response = serde_json::to_vec(&command(&value)?).ok()?;
        let len = response.len();
        if !output.is_null() && capacity >= len {
            unsafe { std::ptr::copy_nonoverlapping(response.as_ptr(), output, len) };
        }
        Some(len as isize)
    })
    .ok()
    .flatten()
    .unwrap_or(-1)
}

type RankTime = (i64, i64);

// In-place sort only compares rank, never arrival time or source order.
fn sdk_rank_sort(a: &mut [RankTime], left: isize, right: isize) {
    if right <= left {
        return;
    }
    let get = |a: &[RankTime], i: isize| a[i as usize];
    macro_rules! set {
        ($a:expr,$i:expr,$x:expr) => {{
            let value = $x;
            $a[$i as usize] = value;
        }};
    }
    if right - left <= 32 {
        for i in left + 1..=right {
            let e = get(a, i);
            let mut j = i;
            while j > left && get(a, j - 1).0 > e.0 {
                set!(a, j, get(a, j - 1));
                j -= 1;
            }
            set!(a, j, e);
        }
        return;
    }
    let step = (right - left + 1) / 6;
    let mid = (left + right) / 2;
    let ix = [left + step, mid - step, mid, mid + step, right - step];
    let mut e = ix.map(|i| get(a, i));
    for (p, q) in [
        (0, 1),
        (3, 4),
        (0, 2),
        (1, 2),
        (0, 3),
        (2, 3),
        (1, 4),
        (1, 2),
        (3, 4),
    ] {
        if e[p].0 > e[q].0 {
            e.swap(p, q);
        }
    }
    let (p, q) = (e[1], e[3]);
    for i in [0, 2, 4] {
        set!(a, ix[i], e[i]);
    }
    set!(a, ix[1], get(a, left));
    set!(a, ix[3], get(a, right));
    let (mut low, mut high) = (left + 1, right - 1);
    let mut k = low;
    while k <= high {
        let x = get(a, k);
        if x.0 < p.0 {
            if k != low {
                set!(a, k, get(a, low));
                set!(a, low, x);
            }
            low += 1;
        } else if x.0 > q.0 {
            loop {
                let y = get(a, high);
                if y.0 > q.0 {
                    high -= 1;
                    if p.0 != q.0 && high < k {
                        break;
                    }
                    continue;
                }
                if y.0 < p.0 {
                    set!(a, k, get(a, low));
                    set!(a, low, y);
                    low += 1;
                } else {
                    set!(a, k, y);
                }
                set!(a, high, x);
                high -= 1;
                break;
            }
        }
        k += 1;
    }
    set!(a, left, get(a, low - 1));
    set!(a, low - 1, p);
    set!(a, right, get(a, high + 1));
    set!(a, high + 1, q);
    sdk_rank_sort(a, left, low - 2);
    sdk_rank_sort(a, high + 2, right);
    if p.0 == q.0 {
        return;
    }
    if low < ix[0] && high > ix[4] {
        while get(a, low).0 == p.0 {
            low += 1;
        }
        while get(a, high).0 == q.0 {
            high -= 1;
        }
        let mut k = low;
        while k <= high {
            let x = get(a, k);
            if x.0 == p.0 {
                if k != low {
                    set!(a, k, get(a, low));
                    set!(a, low, x);
                }
                low += 1;
            } else if x.0 == q.0 {
                loop {
                    let y = get(a, high);
                    if y.0 == q.0 {
                        high -= 1;
                        if high < k {
                            break;
                        }
                        continue;
                    }
                    // SDK compares this value with pivot one using <, not ==.
                    if y.0 < p.0 {
                        set!(a, k, get(a, low));
                        set!(a, low, y);
                        low += 1;
                    } else {
                        set!(a, k, y);
                    }
                    set!(a, high, x);
                    high -= 1;
                    break;
                }
            }
            k += 1;
        }
    }
    sdk_rank_sort(a, low, high);
}
