use serde_json::{json, Value};

const DELAY_MIN: i64 = 1200;
const DELAY_MAX: i64 = 3000;

fn lat_lng(v: &Value) -> Option<(f64, f64)> {
    let a = v.get(0)?.as_f64()?;
    let b = v.get(1)?.as_f64()?;
    (a.is_finite() && b.is_finite()).then_some((a, b))
}
fn rounded(v: (f64, f64)) -> (f64, f64) {
    ((v.0 * 10.0).round(), (v.1 * 10.0).round())
}
fn catalogue(v: &Value) -> Option<Value> {
    let input = v["items"].as_array()?;
    let db = v["db"].as_array()?;
    let mut next: usize = 0;
    let mut out = Vec::with_capacity(input.len());
    for row in input {
        let target = rounded(lat_lng(row)?);
        let mut picked = None;
        for i in next..next.saturating_add(10).min(db.len()) {
            let pos = rounded(lat_lng(&db[i])?);
            if pos == target {
                picked = Some(i);
                next = i + 1;
                break;
            }
        }
        out.push(picked);
    }
    Some(json!(out))
}
fn expected(v: &Value) -> Option<i64> {
    v["expected"].as_i64()
}
fn levels(v: &Value) -> Value {
    let Some(input) = v["units"].as_array() else {
        return json!({"kind":"missing"});
    };
    if Some(input.len() as i64) != expected(v) {
        return json!({"kind":"length"});
    }
    json!({"kind":"valid","levels":input.iter().map(|x| x.as_i64().unwrap_or(100)-100).collect::<Vec<_>>()})
}
fn civil(v: &Value) -> Value {
    let Some(s) = v["dataTime"].as_str() else {
        return Value::Null;
    };
    let s = s.trim_matches(|c: char| c.is_whitespace() || c == '\u{feff}');
    let b = s.as_bytes();
    if b.len() < 19 || !matches!(b[4], b'/' | b'-') || !matches!(b[7], b'/' | b'-') {
        return Value::Null;
    }
    let Some(date) = s.get(0..10) else {
        return Value::Null;
    };
    let Some(tail) = s.get(10..) else {
        return Value::Null;
    };
    let time = tail.trim_start_matches(|c: char| c.is_whitespace() || c == '\u{feff}');
    if time.len() == tail.len() || time.len() != 8 {
        return Value::Null;
    }
    let time_b = time.as_bytes();
    if time_b[2] != b':' || time_b[5] != b':' {
        return Value::Null;
    }
    fn parse(s: Option<&str>) -> Option<i32> {
        let s = s?;
        if !s.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        s.parse().ok()
    }
    let fields = [
        parse(date.get(0..4)),
        parse(date.get(5..7)),
        parse(date.get(8..10)),
        parse(time.get(0..2)),
        parse(time.get(3..5)),
        parse(time.get(6..8)),
    ];
    if fields.iter().any(Option::is_none) {
        return Value::Null;
    }
    json!(fields)
}
fn gap(v: &Value) -> Value {
    let Some(diff) = v["ms"].as_i64() else {
        return json!({"missing":0,"stale":false});
    };
    if diff <= 1000 {
        return json!({"missing":0,"stale":false});
    }
    let missing = ((diff as f64 / 1000.0).round() as i64 - 1)
        .max(0)
        .min(v["cap"].as_i64().unwrap_or(0));
    json!({"missing":missing,"stale":missing>0 && diff>10000})
}
fn command(v: &Value) -> Option<Value> {
    let current = v["current"].as_i64().unwrap_or(DELAY_MIN);
    Some(match v["op"].as_str()? {
        "catalogue" => return catalogue(v),
        "levels" => levels(v),
        "civil" => civil(v),
        "gap" => gap(v),
        "http" => json!({"admitted":v["status"]==200,"seconds":if v["list"]==true{10}else{5}}),
        "same" => json!(v["a"] == v["b"]),
        "run" => json!(v["running"] == true && v["generation"] == v["activeGeneration"]),
        "newer" => json!(v["previous"]
            .as_i64()
            .is_none_or(|earlier| v["stamp"].as_i64().is_some_and(|stamp| stamp > earlier))),
        "reload" => json!(v["age"].as_i64().is_none_or(|age| age >= 5_000_000)),
        "delayIncrease" => json!(if current <= DELAY_MAX - 100 {
            current + 100
        } else {
            current
        }),
        "delayDecay" => {
            let decay = v["age"].as_i64().is_none_or(|age| age >= 10_000_000);
            let next = if !decay {
                current
            } else if current <= DELAY_MIN {
                DELAY_MIN
            } else {
                (current
                    - if current <= DELAY_MAX * 2 / 3 {
                        20
                    } else {
                        100
                    })
                .clamp(DELAY_MIN, DELAY_MAX)
            };
            json!({"decay":decay,"delay":next})
        }
        "defaults" => json!({"delay":DELAY_MIN,"tickMillis":500,"utcToJstMillis":32_400_000}),
        _ => return None,
    })
}

#[no_mangle]
pub unsafe extern "C" fn rq_nied_yahoo_live_v1(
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
