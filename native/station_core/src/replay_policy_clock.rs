// The same-rank permutation is compatibility with the Dart 3.13.5 SDK
// dart:_internal Sort. Port derived from its sort.dart; see the source
// attribution/license in legacy_replay_clock_SORT_LICENSE.
use serde_json::{json, Value};
use std::collections::HashMap;
const DAY: i128 = 86_400_000_000;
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

fn rank(units: &Value) -> Option<i64> {
    let digits = units
        .as_array()?
        .iter()
        .filter_map(Value::as_u64)
        .skip_while(|d| !(48..=57).contains(d))
        .take_while(|d| (48..=57).contains(d));
    let mut n = 0_i64;
    for d in digits {
        n = n.checked_mul(10)?.checked_add((d - 48) as i64)?;
    }
    (n > 0).then_some(n)
}

fn consistent(rows: &[Value], times: &Value) -> Result<bool, usize> {
    let mut groups: HashMap<u64, Vec<RankTime>> = HashMap::new();
    for (i, row) in rows.iter().enumerate() {
        let Some(t) = times[i].as_i64() else {
            return Ok(false);
        };
        if row[1] == true {
            return Err(i);
        }
        if let Some(o) = row[0].as_i64() {
            if !(0..=DAY).contains(&(i128::from(t) - i128::from(o))) {
                return Ok(false);
            }
        }
        if let (Some(group), Some(n)) = (row[2].as_u64(), rank(&row[3])) {
            groups.entry(group).or_default().push((n, t));
        }
    }
    Ok(groups.values_mut().all(|values| {
        let right = values.len() as isize - 1;
        sdk_rank_sort(values, 0, right);
        values.windows(2).all(|items| items[0].1 <= items[1].1)
    }))
}

pub(super) fn execute(v: &Value) -> Result<Value, String> {
    let rows = v["rows"].as_array().ok_or("Missing replay clock rows")?;
    fn require_size(rows: &[Value], times: &Value) -> Result<(), String> {
        times
            .as_array()
            .filter(|a| a.len() == rows.len())
            .map(|_| ())
            .ok_or_else(|| "Invalid replay clock vector".into())
    }
    let arrival = &v["arrival"];
    require_size(rows, arrival)?;
    let select = || -> Result<Value, usize> {
        if v["checkOnly"] == true {
            return Ok(json!({"valid":consistent(rows,arrival)?}));
        }
        let source = &v["source"];
        let stations = v["stations"] == true;
        let arrival_for_stations = stations && consistent(rows, arrival)?;
        if stations && !arrival_for_stations {
            return Ok(json!({"errorKind":"stationClock"}));
        }
        if let Some(force) = v["forced"].as_str() {
            let times = if force == "arrival" { arrival } else { source };
            return Ok(
                if force == "manual"
                    || !consistent(rows, times)?
                    || (stations && force != "arrival")
                {
                    json!({"errorKind":"linkedClock"})
                } else {
                    json!({"timing":force})
                },
            );
        }
        if !arrival_for_stations && consistent(rows, source)? {
            return Ok(json!({"timing":"report"}));
        }
        if consistent(rows, arrival)? {
            return Ok(json!({"timing":"arrival"}));
        }
        Ok(json!({"timing":"manual"}))
    };
    if v["checkOnly"] != true {
        require_size(rows, &v["source"])?;
    }
    Ok(select().unwrap_or_else(|row| json!({"hostError":row})))
}
