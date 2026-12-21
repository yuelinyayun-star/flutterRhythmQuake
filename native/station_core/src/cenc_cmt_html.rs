//! Independent CENC auto/review moment-tensor HTML catalogue.
use serde_json::{json, Value};
use std::collections::HashMap;

fn elements<'a>(mut text: &'a str, start: &str, end: &str) -> Vec<&'a str> {
    let mut result = Vec::new();
    while let Some((_, tail)) = text.split_once(start) {
        let Some((_, contents)) = tail.split_once('>') else { break };
        let Some((body, rest)) = contents.split_once(end) else { break };
        result.push(body);
        text = rest;
    }
    result
}

fn decode_entities(s: &str) -> String {
    s.replace("&nbsp;", " ").replace("&amp;", "&").replace("&lt;", "<")
        .replace("&gt;", ">").replace("&quot;", "\"").replace("&#39;", "'")
}
fn strip_tags(mut s: &str) -> String {
    let mut out = String::new();
    while let Some((prefix, tail)) = s.split_once('<') {
        let Some((_, rest)) = tail.split_once('>') else { break };
        out.push_str(prefix);
        s = rest;
    }
    out.push_str(s);
    decode_entities(&out).trim_matches(|c: char| c.is_whitespace() || c == '\u{feff}').to_owned()
}

fn number(s: &str) -> Option<f64> {
    match s {
        "Infinity" | "+Infinity" => Some(f64::INFINITY),
        "-Infinity" => Some(f64::NEG_INFINITY),
        "NaN" | "+NaN" | "-NaN" => Some(f64::NAN),
        s if s.bytes().any(|c| c.is_ascii_digit()) => s.parse().ok(),
        _ => None,
    }
}

fn numeric(n: Option<f64>) -> Value {
    match n {
        Some(v) if v.is_nan() => json!("NaN"),
        Some(v) if v == f64::INFINITY => json!("Infinity"),
        Some(v) if v == f64::NEG_INFINITY => json!("-Infinity"),
        Some(v) => json!(v),
        None => Value::Null,
    }
}

fn digits(bytes: &[u8], cursor: &mut usize, min: usize, max: usize) -> Option<i64> {
    let start = *cursor;
    let mut value = 0;
    while *cursor - start < max && bytes.get(*cursor).is_some_and(u8::is_ascii_digit) {
        value = value * 10 + i64::from(bytes[*cursor] - b'0');
        *cursor += 1;
    }
    (*cursor - start >= min).then_some(value)
}

fn take(bytes: &[u8], cursor: &mut usize, ch: u8) -> Option<()> {
    if bytes.get(*cursor) == Some(&ch) {
        *cursor += 1;
        Some(())
    } else {
        None
    }
}
fn dashed_date(bytes: &[u8], cursor: &mut usize) -> Option<[i64; 3]> {
    let y = digits(bytes, cursor, 4, 4)?;
    take(bytes, cursor, b'-')?;
    let m = digits(bytes, cursor, 1, 2)?;
    take(bytes, cursor, b'-')?;
    let d = digits(bytes, cursor, 1, 2)?;
    Some([y,m,d])
}
fn parse_at(bytes: &[u8], mut cursor: usize) -> Option<[i64; 6]> {
    let [year, month, day] = dashed_date(bytes, &mut cursor)?;
    match bytes.get(cursor) {
        Some(b' ' | b'T') => cursor += 1,
        _ => return None,
    }
    let hour = digits(bytes, &mut cursor, 1, 2)?;
    take(bytes, &mut cursor, b':')?;
    let minute = digits(bytes, &mut cursor, 1, 2)?;
    take(bytes, &mut cursor, b':')?;
    let second = digits(bytes, &mut cursor, 1, 2)?;
    Some([year, month, day, hour, minute, second])
}

fn leap(y: i64) -> bool { y.rem_euclid(4)==0 && (y.rem_euclid(100)!=0 || y.rem_euclid(400)==0) }
fn year_start(y: i64) -> i64 {
    // Days relative to the start of proleptic Gregorian year zero.
    365*y+(y+3).div_euclid(4)-(y+99).div_euclid(100)+(y+399).div_euclid(400)
}
fn month_lengths(y: i64) -> [i64;12] {
    [31, if leap(y){29}else{28}, 31,30,31,30,31,31,30,31,30,31]
}

fn beijing_to_utc([year,month,day,hour,minute,second]: [i64;6]) -> String {
    // Dart DateTime.utc normalizes rather than rejecting finite out-of-range
    // civil fields, then subtracts eight hours. Preserve that behavior.
    let month_zero = year * 12 + month - 1;
    let mut y = month_zero.div_euclid(12);
    let mut m = month_zero.rem_euclid(12) as usize;
    let elapsed = (hour-8)*3600+minute*60+second;
    let mut d = day - 1 + elapsed.div_euclid(86_400);
    let t = elapsed.rem_euclid(86_400);
    let absolute = year_start(y) + month_lengths(y)[..m].iter().sum::<i64>() + d;
    while absolute < year_start(y) { y -= 1; }
    while absolute >= year_start(y+1) { y += 1; }
    d = absolute - year_start(y);
    m = 0;
    for span in month_lengths(y) {
        if d < span { break; }
        d -= span;
        m += 1;
    }
    let year = if (0..=9999).contains(&y) {
        format!("{y:04}")
    } else if (-9999..0).contains(&y) {
        format!("-{:04}", -y)
    } else if y >= 0 {
        format!("+{y:06}")
    } else {
        format!("-{:06}", -y)
    };
    format!("{year}-{:02}-{:02}T{:02}:{:02}:{:02}.000Z",m+1,d+1,t/3600,(t/60)%60,t%60)
}

fn parse_html(html: &str, review: &str) -> Value {
    let mut output = Vec::new();
    for row in elements(html, "<tr", "</tr>") {
        let c: Vec<_> = elements(row, "<td", "</td>").into_iter().map(strip_tags).collect();
        if c.len() < 13 { continue; }
        let raw=c[0].as_bytes();
        if !(0..raw.len()).any(|mut at|dashed_date(raw,&mut at).is_some()) { continue; }
        let decoded=decode_entities(&c[0]).replace('/', "-");
        let b=decoded.as_bytes();
        let (Some(t),Some(lat),Some(lng))=(
            (0..b.len()).find_map(|i|parse_at(b,i)), number(&c[1]), number(&c[2])
        ) else {continue};
        let utc=beijing_to_utc(t);
        output.push(json!({"eventId":format!("cenc_cmt_{utc}"),"originTime":utc,
            "latitude":numeric(Some(lat)),"longitude":numeric(Some(lng)),
            "depth":numeric(number(&c[3]).or(Some(-1.))),
            "magnitude":numeric(number(&c[4]).or(Some(-1.))),
            "centroidDepth":numeric(number(&c[6])),
            "nodalPlane1":format!("{}/{}/{}",c[7],c[8],c[9]),
            "nodalPlane2":format!("{}/{}/{}",c[10],c[11],c[12]),
            "reviewType":review}));
    }
    json!(output)
}

fn merge_indices(auto: Vec<String>, reviewed: Vec<String>) -> Value {
    let mut slots = Vec::new();
    let mut order = HashMap::new();
    for (kind, ids) in [auto, reviewed].into_iter().enumerate() {
        for (index,id) in ids.into_iter().enumerate() {
            if id.is_empty() { continue; }
            let entry=(kind,index);
            if let Some(&slot)=order.get(&id) {
                slots[slot]=entry;
            } else {
                order.insert(id,slots.len());
                slots.push(entry);
            }
        }
    }
    json!(slots)
}

#[no_mangle]
pub unsafe extern "C" fn rq_cenc_cmt_html_v1(
    phase:u8, input:*const u8,len:usize, output:*mut u8,cap:usize
) -> isize {
    if input.is_null() || len>16*1024*1024 { return -1; }
    let Ok(s)=std::str::from_utf8(unsafe{std::slice::from_raw_parts(input,len)}) else{return -1};
    let result=match phase {
        0 => {
            let Ok((html, review))=serde_json::from_str::<(String,String)>(s) else{return -1};
            parse_html(&html,&review)
        },
        1 => {
            let Ok((auto, review))=serde_json::from_str::<(Vec<String>,Vec<String>)>(s) else{return -1};
            merge_indices(auto,review)
        },
        2 => json!([
            ["https://data.earthquake.cn/datashare/report.shtml?PAGEID=earthquake_dzzyjz&cmtype=auto","auto","automatic"],
            ["https://data.earthquake.cn/datashare/report.shtml?PAGEID=earthquake_dzzyjz&cmtype=review","review","reviewed"]
        ]),
        3 => {
            let Ok((active,requested))=serde_json::from_str::<(i64,i64)>(s) else{return -1};
            json!(active==requested)
        },
        4 => {
            let Ok((op,generation,initialized))=serde_json::from_str::<(u8,i64,bool)>(s) else{return -1};
            match op {
                0 => json!([generation,initialized]),
                1 => json!([generation.wrapping_add(1),false]),
                2 => json!([generation,true]),
                _ => return -1,
            }
        },
        5 => json!(300_000),
        6 => json!(15_000),
        7 => {
            let Ok(status)=serde_json::from_str::<i32>(s) else{return -1};
            json!(status==200)
        },
        8 => {
            let Ok(active)=serde_json::from_str::<bool>(s) else{return -1};
            json!(!active)
        },
        9 => json!(1),
        _ => return -1,
    };
    let Ok(bytes)=serde_json::to_vec(&result) else{return -1};
    if output.is_null(){return bytes.len() as isize;}
    if cap<bytes.len(){return -1;}
    unsafe{std::ptr::copy_nonoverlapping(bytes.as_ptr(),output,bytes.len());}
    bytes.len() as isize
}
