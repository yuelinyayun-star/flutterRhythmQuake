use serde_json::{json, Value};

fn text<'a>(v: &'a Value, key: &str) -> &'a str {
    v[key].as_str().unwrap_or_default()
}
fn trim(s: &str) -> &str {
    s.trim_matches(|c: char| c.is_whitespace() || c == '\u{feff}')
}
fn dart_int(s: &str) -> Option<i32> {
    let s = trim(s);
    let (n, rest) = if let Some(v) = s.strip_prefix('-') {
        (-1, v)
    } else if let Some(v) = s.strip_prefix('+') {
        (1, v)
    } else {
        (1, s)
    };
    if let Some(x) = rest.strip_prefix("0x").or_else(|| rest.strip_prefix("0X")) {
        return i32::from_str_radix(x, 16).ok().map(|x| n * x);
    }
    s.parse().ok()
}
fn civil(s: &str) -> Option<Vec<i32>> {
    let s = s.encode_utf16().collect::<Vec<_>>();
    if s.len() != 14 {
        return None;
    }
    let splits = [(0, 4), (4, 6), (6, 8), (8, 10), (10, 12), (12, 14)];
    splits
        .into_iter()
        .map(|(a, b)| dart_int(&String::from_utf16(&s[a..b]).ok()?))
        .collect()
}
fn command(v: &Value) -> Option<Value> {
    Some(match text(v, "op") {
        "metadata" => {
            let decoded: Value = match serde_json::from_str(text(v, "body")) {
                Ok(x) => x,
                Err(_) => return Some(Value::Null),
            };
            let Some(value) = decoded["latest_time"].as_str() else {
                return Some(Value::Null);
            };
            json!(trim(value)
                .chars()
                .filter(|c| !matches!(c, '/' | ' ' | ':'))
                .collect::<String>())
        }
        "stamp" => json!(civil(text(v, "stamp"))),
        "format" => {
            let fields = v["civil"].as_array()?;
            if fields.len() != 6 {
                return None;
            }
            let mut key = String::new();
            for (i, n) in fields.iter().enumerate() {
                let n = n.as_i64()?.to_string();
                let count = (if i == 0 { 4_usize } else { 2 }).saturating_sub(n.len());
                key.push_str(&"0".repeat(count));
                key.push_str(&n);
            }
            json!(key)
        }
        "imageUrl" => {
            let s = text(v, "stamp");
            let head = s.encode_utf16().take(8).collect::<Vec<_>>();
            if head.len() != 8 {
                return Some(Value::Null);
            }
            let day = String::from_utf16_lossy(&head);
            json!(format!("https://www.lmoni.bosai.go.jp/monitor/data/data/map_img/RealTimeImg/abrspmx_s/{day}/{s}.abrspmx_s.gif"))
        }
        "metadataUrl" => json!(format!(
            "https://www.lmoni.bosai.go.jp/img_svr/webservice/server/pros/latest.json?_={}",
            v["millis"].as_i64()?
        )),
        "refresh" => json!(
            v["hasAnchor"] != true
                || v["clockRunning"] != true
                || v["elapsed"].as_i64().unwrap_or(0) >= 60_000_000
        ),
        "project" => json!(v["elapsed"].as_i64().unwrap_or(0) / 1_000_000),
        "newAnchor" => json!(v["old"].as_i64().is_none_or(|old| v["incoming"]
            .as_i64()
            .is_some_and(|incoming| incoming > old))),
        "generation" => json!(v["running"] == true && v["old"] == v["incoming"]),
        "sameStamp" => json!(v["first"] == v["second"]),
        "http" => json!({"admitted":v["status"]==200,"metadataSeconds":3,"imageSeconds":3}),
        _ => return None,
    })
}

#[no_mangle]
pub unsafe extern "C" fn rq_lmoni_lpgm_feed_v1(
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
