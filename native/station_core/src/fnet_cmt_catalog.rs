use serde_json::{json, Value};

fn elements<'a>(html: &'a str, start: &str, end: &str) -> Vec<(&'a str, &'a str)> {
    let mut rest = html;
    let mut out = Vec::new();
    while let Some(i) = rest.find(start) {
        rest = &rest[i + start.len()..];
        let Some((attrs, tail)) = rest.split_once('>') else {
            break;
        };
        let Some((body, next)) = tail.split_once(end) else {
            break;
        };
        out.push((attrs, body));
        rest = next;
    }
    out
}
fn strip(mut s: &str) -> String {
    let mut out = String::new();
    while let Some((front, tail)) = s.split_once('<') {
        let Some((_, next)) = tail.split_once('>') else {
            break;
        };
        out.push_str(front);
        s = next;
    }
    out.push_str(s);
    entities(&out)
}
fn entities(s: &str) -> String {
    s.replace("&nbsp;", " ")
        .replace("&amp;", "&")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&#39;", "'")
}
fn number(s: &str) -> Option<f64> {
    match s.trim() {
        "Infinity" | "+Infinity" => Some(f64::INFINITY),
        "-Infinity" => Some(f64::NEG_INFINITY),
        "NaN" | "+NaN" | "-NaN" => Some(f64::NAN),
        x if x.bytes().any(|b| b.is_ascii_digit()) => x.parse().ok(),
        _ => None,
    }
}
fn numeric(x: Option<f64>) -> Value {
    match x {
        Some(f) if f.is_nan() => json!("NaN"),
        Some(f) if f == f64::INFINITY => json!("Infinity"),
        Some(f) if f == f64::NEG_INFINITY => json!("-Infinity"),
        Some(f) => json!(f),
        None => Value::Null,
    }
}
fn day(s: &str) -> Option<[i32; 5]> {
    fn digits(b: &[u8], i: &mut usize, min: usize, max: usize) -> Option<i32> {
        let start = *i;
        let mut result = 0;
        while *i < b.len() && *i - start < max && b[*i].is_ascii_digit() {
            result = result * 10 + i32::from(b[*i] - b'0');
            *i += 1;
        }
        (*i - start >= min).then_some(result)
    }
    fn take(b: &[u8], i: &mut usize, c: u8) -> Option<()> {
        if b.get(*i) == Some(&c) {
            *i += 1;
            Some(())
        } else {
            None
        }
    }
    fn at(b: &[u8], mut i: usize) -> Option<[i32; 5]> {
        let y = digits(b, &mut i, 4, 4)?;
        take(b, &mut i, b'/')?;
        let m = digits(b, &mut i, 1, 2)?;
        take(b, &mut i, b'/')?;
        let d = digits(b, &mut i, 1, 2)?;
        let start = i;
        while matches!(b.get(i), Some(b' ' | b',')) {
            i += 1
        }
        if i == start {
            return None;
        }
        let h = digits(b, &mut i, 1, 2)?;
        take(b, &mut i, b':')?;
        let n = digits(b, &mut i, 1, 2)?;
        Some([y, m, d, h, n])
    }
    let decoded = entities(s);
    (0..decoded.len()).find_map(|i| at(decoded.as_bytes(), i))
}
fn depth(s: &str) -> Option<f64> {
    if s.to_ascii_lowercase().contains("shallow") {
        return Some(0.);
    }
    let b = s.as_bytes();
    let start = b.iter().position(u8::is_ascii_digit)?;
    let mut end = start;
    while b.get(end).is_some_and(u8::is_ascii_digit) {
        end += 1
    }
    if b.get(end) == Some(&b'.') {
        end += 1;
        while b.get(end).is_some_and(u8::is_ascii_digit) {
            end += 1
        }
    }
    number(&s[start..end])
}
fn list(s: &str) -> Value {
    let mut rows = Vec::new();
    for (head, row) in elements(s, "<tr", "</tr>") {
        if !head.starts_with(char::is_whitespace) {
            continue;
        }
        let Some(tail) = head.trim_start().strip_prefix("id=\"") else {
            continue;
        };
        let Some((id, _)) = tail.split_once('"') else {
            continue;
        };
        if id.len() != 14 || !id.bytes().all(|b| b.is_ascii_digit()) {
            continue;
        }
        let cells: Vec<_> = elements(row, "<td", "</td>")
            .into_iter()
            .map(|(_, body)| strip(body).trim().to_owned())
            .collect();
        if cells.len() < 10 {
            continue;
        }
        let (Some(origin), Some(lat), Some(lng)) =
            (day(&cells[1]), number(&cells[2]), number(&cells[3]))
        else {
            continue;
        };
        let quality = number(&cells[9]);
        if quality.is_some_and(|x| x < 50.) {
            continue;
        }
        let color = row
            .match_indices("status_color_")
            .find_map(|(i, key)| {
                let rest = &row[i + key.len()..];
                let count = rest.bytes().take_while(u8::is_ascii_digit).count();
                (count > 0).then(|| &rest[..count])
            })
            .unwrap_or("2");
        rows.push(json!({"eventId":format!("fnet_cmt_{id}"),"originCivil":origin,
            "latitude":numeric(Some(lat)),"longitude":numeric(Some(lng)),
            "depth":numeric(Some(depth(&cells[5]).unwrap_or(-1.))),
            "magnitude":numeric(Some(number(&cells[8]).or_else(||number(&cells[6])).unwrap_or(-1.))),
            "centroidDepth":numeric(depth(&cells[7])),"location":cells[4],
            "quality":numeric(Some(quality.unwrap_or(0.))),"reviewType":if color=="2"{"auto"}else{"reviewed"}}));
    }
    json!(rows)
}
fn planes(s: &str, d: &str, r: &str) -> (String, String) {
    let parts = [s, d, r].map(|x| x.split(';').map(str::trim).collect::<Vec<_>>());
    if parts.iter().all(|v| v.len() >= 2) {
        let p = |i: usize| format!("{}/{}/{}", parts[0][i], parts[1][i], parts[2][i]);
        (p(0), p(1))
    } else {
        (
            format!("{}/{}/{}", s.trim(), d.trim(), r.trim()),
            String::new(),
        )
    }
}
fn detail(s: &str) -> Value {
    let cells = elements(s, "<td", "</td>");
    let deci: Vec<_> = cells
        .iter()
        .filter_map(|(head, body)| {
            (*head == " class=\"deci\"" && !body.contains('<')).then(|| body.trim())
        })
        .collect();
    let offset = if s.contains("手動メカニズム") && deci.len() >= 26 {
        13
    } else {
        0
    };
    let region = cells.iter().find_map(|(head, body)| {
        let hit = head.match_indices("class=\"").any(|(i, k)| {
            head[i + k.len()..].split_once('"').is_some_and(|(a, _)| {
                a.split(|c: char| !c.is_ascii_alphanumeric() && c != '_')
                    .any(|x| x == "region")
            })
        });
        (hit && !body.contains('<')).then(|| body.trim())
    });
    let mut out = serde_json::Map::new();
    if deci.len() >= offset + 13 {
        let d = &deci[offset..];
        let (p1, p2) = planes(d[7], d[8], d[9]);
        out.insert("nodalPlane1".into(), json!(p1));
        out.insert("nodalPlane2".into(), json!(p2));
        out.insert("centroidDepth".into(), numeric(depth(d[6])));
        out.insert("cmtMetadata".into(),json!({"centroidLatitude":numeric(number(d[4])),
            "centroidLongitude":numeric(number(d[5])),"scalarMoment":d[10],"varianceReduction":numeric(number(d[12]))}));
    }
    if let Some(r) = region.filter(|r| !r.is_empty()) {
        out.insert("location".into(), json!(r));
    }
    if out.is_empty() {
        Value::Null
    } else {
        Value::Object(out)
    }
}
fn complete(d: &Value) -> bool {
    d["location"].as_str().is_some_and(|v|!v.trim().is_empty()) &&
        ["nodalPlane1","nodalPlane2"].into_iter().any(|k|{
            let Some(s)=d[k].as_str() else{return false};
            let v:Vec<_>=s.split('/').map(number).collect();
            matches!(v.as_slice(),[Some(s),Some(d),Some(r)] if (0.0..=360.0).contains(s) && (0.0..=90.0).contains(d) && (-180.0..=180.0).contains(r))
        })
}
#[no_mangle]
pub unsafe extern "C" fn rq_fnet_cmt_catalog_v1(
    phase: u8,
    input: *const u8,
    len: usize,
    output: *mut u8,
    cap: usize,
) -> isize {
    if input.is_null() || len > 16 * 1024 * 1024 {
        return -1;
    }
    let Ok(s) = std::str::from_utf8(unsafe { std::slice::from_raw_parts(input, len) }) else {
        return -1;
    };
    let result = match phase {
        0 => list(s),
        1 => detail(s),
        3 => match serde_json::from_str::<(i32, u8)>(s) {
            Ok((year, month)) if (1..=12).contains(&month) => json!(format!("init=1&page=1&one_page_view=50&sy={year}&sm={month:02}&sd=01&sh=00&si=00&ey={year}&em={month:02}&ed=31&eh=23&ei=59&time_sort=desc&smag=&emag=&sdep=&edep=&slat=&elat=&slng=&elng=&status[]=1&status[]=2")),
            _ => return -1,
        },
        4 => json!(s.strip_prefix("fnet_cmt_").unwrap_or(s)),
        5 => match serde_json::from_str::<(String, String)>(s) {
            Ok((cached, current)) => json!(cached == current),
            Err(_) => return -1,
        },
        6 => {
            let Ok((event, generation, initialized, fetching)) =
                serde_json::from_str::<(u8, i64, bool, bool)>(s)
            else {
                return -1;
            };
            match event {
                0 if fetching => Value::Null,
                0 => json!([generation, initialized, true]),
                1 => json!([generation.wrapping_add(1), false, false]),
                2 => json!([generation, true, fetching]),
                // Preserve the legacy unconditional finally after stale completions.
                3 => json!([generation, initialized, false]),
                _ => return -1,
            }
        }
        10 => json!(1),
        11 => {
            let Ok((id, cached, incoming)) =
                serde_json::from_str::<(String, Option<String>, String)>(s)
            else { return -1 };
            let action = if id.is_empty() { 0 }
                else if cached.as_deref() == Some(incoming.as_str()) { 2 }
                else { 1 };
            json!(action)
        }
        13 => {
            let Ok((keys, current)) = serde_json::from_str::<(Vec<String>, Vec<String>)>(s)
            else { return -1 };
            let current: std::collections::HashSet<_> = current.into_iter().collect();
            let expired: Vec<_> = keys.into_iter().filter(|id| !current.contains(id)).collect();
            json!(expired)
        }
        2 => match serde_json::from_str::<Value>(s) {
            Ok(d) => json!(complete(&d)),
            Err(_) => return -1,
        },
        _ => return -1,
    };
    let Ok(bytes) = serde_json::to_vec(&result) else {
        return -1;
    };
    if output.is_null() {
        return bytes.len() as isize;
    }
    if cap < bytes.len() {
        return -1;
    }
    unsafe {
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), output, bytes.len());
    }
    bytes.len() as isize
}

/// Inputs are the host's timer, future, HTTP and typed cache facts; the
/// caller retains callback order, keeps the same generation counter and
/// performs I/O. A true slot admission never revives an old request.
#[no_mangle]
pub extern "C" fn rq_fnet_cmt_schedule_v1(phase: u8, a: i64, b: i64) -> i64 {
    match phase {
        0 => 300_000,                    // catalog poll interval
        1 => 15_000,                     // request timeout
        2 => i64::from(a == 200),        // HTTP admission
        3 => i64::from(a == b),          // stay in same generation
        4 => i64::from(a != 0 && b < 2), // incomplete first item, under two retries
        5 => i64::from(a == 0),          // inactive timer/fetch gate
        6 => i64::from(a != 0),          // matching host cache/current-ID fact
        7 => 1,
        8 => 3_000, // latest-detail retry delay
        9 => 1,     // lifecycle capability
        _ => -1,
    }
}
