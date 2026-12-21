// Derives same-rank sorting from Dart 3.13.5, see legacy_replay_clock_SORT_LICENSE.
use serde_json::{json, Value};
fn trim(s: &str) -> &str {
    s.trim_matches(|c: char| c.is_whitespace() || c == '\u{feff}')
}
fn field<'a>(v: &'a Value, key: &str) -> &'a str {
    v[key].as_str().unwrap_or_default()
}
fn escaped(s: &str) -> String {
    trim(
        &s.replace("&lt;", "<")
            .replace("&gt;", ">")
            .replace("&amp;", "&")
            .replace("&quot;", "\"")
            .replace("&apos;", "'"),
    )
    .to_owned()
}

fn is_prefix(s: &str) -> bool {
    !s.is_empty() && s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')
}
fn is_tag(name: &str, tag: &str) -> bool {
    name == tag
        || name
            .split_once(':')
            .is_some_and(|(p, n)| is_prefix(p) && n == tag)
}
// This intentionally follows the original loose tag matcher, not strict XML
// parsing, to retain prefixes, direct text/CDATA and nested text behavior.
fn section<'a>(xml: &'a str, tag: &str) -> Option<&'a str> {
    for (open, _) in xml.match_indices('<') {
        let Some((head, body)) = xml[open + 1..].split_once('>') else {
            break;
        };
        let name = head
            .split(|c: char| c.is_whitespace() || c == '\u{feff}')
            .next()
            .unwrap_or_default();
        if !is_tag(name, tag) {
            continue;
        }
        for (close, _) in body.match_indices("</") {
            let tail = &body[close + 2..];
            if let Some((name, _)) = tail.split_once('>') {
                if is_tag(name, tag) {
                    return Some(&body[..close]);
                }
            }
        }
    }
    None
}
fn tag<'a>(xml: &'a str, name: &str) -> &'a str {
    section(xml, name).unwrap_or_default()
}
fn atom_href(block: &str) -> Option<&str> {
    // [^>]* preceding href in the original expression is greedy.
    block.match_indices("<link").find_map(|(i, _)| {
        let (inside, _) = block[i + 5..].split_once('>')?;
        inside.rmatch_indices("href=\"").find_map(|(a, _)| {
            let (href, _) = inside[a + 6..].split_once('"')?;
            (!href.is_empty()).then_some(href)
        })
    })
}
fn feed(xml: &str) -> Value {
    let mut rest = xml;
    let mut rows = vec![];
    while let Some((_, after)) = rest.split_once("<entry>") {
        let Some((block, tail)) = after.split_once("</entry>") else {
            break;
        };
        rest = tail;
        let id = trim(tag(block, "id"));
        let href = atom_href(block).map(trim).unwrap_or_default();
        if id.is_empty() || href.is_empty() {
            continue;
        }
        rows.push(json!({
          "id":id,"href":href,"title":escaped(tag(block,"title")),
          "content":escaped(tag(block,"content")),"updated":trim(tag(block,"updated")),
        }));
    }
    json!(rows)
}

fn finite(text: &str) -> Option<f64> {
    trim(text).parse::<f64>().ok().filter(|n| n.is_finite())
}
fn integer(s: &str) -> Option<i64> {
    let s = trim(s);
    let (neg, x) = if let Some(x) = s.strip_prefix('-') {
        (true, x)
    } else if let Some(x) = s.strip_prefix('+') {
        (false, x)
    } else {
        (false, s)
    };
    if let Some(x) = x.strip_prefix("0x").or_else(|| x.strip_prefix("0X")) {
        let n = u64::from_str_radix(x, 16).ok()? as i64;
        Some(if neg { n.wrapping_neg() } else { n })
    } else {
        s.parse().ok()
    }
}
fn label(i: &str) -> &str {
    match trim(i) {
        "5-" | "5−" => "5弱",
        "5+" => "5强",
        "6-" | "6−" => "6弱",
        "6+" => "6强",
        s => s,
    }
}
fn is_lpgm(x: &str) -> bool {
    x.contains("長周期地震動に関する観測情報")
}
fn section_matches<'a>(xml: &'a str, tag: &str, band: bool) -> Vec<(&'a str, &'a str)> {
    let mut cursor = xml;
    let mut rows = Vec::new();
    loop {
        let maybe = cursor.match_indices('<').find_map(|(i, _)| {
            let (head, body) = cursor[i + 1..].split_once('>')?;
            let name_end = if band {
                let prefix = head.split(':').next()?;
                let start = if let Some((_, n)) = head.split_once(':') {
                    if is_prefix(prefix) && n.starts_with(tag) {
                        prefix.len() + 1
                    } else {
                        0
                    }
                } else {
                    0
                };
                let tail = head.get(start..)?.strip_prefix(tag)?;
                if tail
                    .chars()
                    .next()
                    .is_some_and(|c| c.is_ascii_alphanumeric() || c == '_')
                {
                    return None;
                }
                start + tag.len()
            } else {
                let name = head
                    .split(|c: char| c.is_whitespace() || c == '\u{feff}')
                    .next()?;
                if !is_tag(name, tag) {
                    return None;
                }
                name.len()
            };
            for (close, _) in body.match_indices("</") {
                if let Some((name, after)) = body[close + 2..].split_once('>') {
                    if is_tag(name, tag) {
                        return Some((&head[name_end..], &body[..close], after));
                    }
                }
            }
            None
        });
        let Some((attributes, body, rest)) = maybe else {
            break;
        };
        rows.push((attributes, body));
        cursor = rest;
    }
    rows
}
fn syntax_attr<'a>(attrs: &'a str, name: &str) -> Option<&'a str> {
    let needle = format!("{name}=\"");
    attrs
        .split_once(&needle)?
        .1
        .split_once('"')
        .map(|(x, _)| trim(x))
}
fn periods(xml: &str, name: &str) -> Value {
    json!(section_matches(xml, name, true)
        .into_iter()
        .enumerate()
        .filter_map(|(i, (a, b))| {
            let value = finite(b)?;
            let band = syntax_attr(a, "PeriodicBand")
                .and_then(integer)
                .unwrap_or(i as i64 + 1);
            Some(json!({"band":band,"value":value}))
        })
        .collect::<Vec<_>>())
}
fn coordinate(xml: &str) -> (Option<f64>, Option<f64>, Option<f64>) {
    fn number(s: &str) -> Option<(&str, &str)> {
        if !s.starts_with('+') && !s.starts_with('-') {
            return None;
        }
        let b = s.as_bytes();
        let mut end = 1;
        while end < b.len() && b[end].is_ascii_digit() {
            end += 1;
        }
        if end == 1 {
            return None;
        }
        if b.get(end) == Some(&b'.') && b.get(end + 1).is_some_and(u8::is_ascii_digit) {
            end += 1;
            while end < b.len() && b[end].is_ascii_digit() {
                end += 1;
            }
        }
        Some((&s[..end], &s[end..]))
    }
    let s = trim(xml);
    for (i, c) in s.char_indices() {
        if c != '+' && c != '-' {
            continue;
        }
        let Some((lat, r)) = number(&s[i..]) else {
            continue;
        };
        let Some((lng, r)) = number(r) else {
            continue;
        };
        let (dep, r) = if let Some((dep, r)) = number(r) {
            (Some(dep), r)
        } else {
            (None, r)
        };
        if !r.starts_with('/') {
            continue;
        }
        if let (Some(lat), Some(lng)) = (finite(lat), finite(lng)) {
            return (
                Some(lat),
                Some(lng),
                dep.and_then(finite).map(|x| x.abs() / 1000.0),
            );
        }
        break; // Dart firstMatch then rejects a nonfinite lat/lng; no later match.
    }
    (None, None, None)
}
fn headline_class(name: &str) -> i64 {
    name.match_indices("階級")
        .find_map(|(i, t)| match trim(&name[i + t.len()..]).chars().next()? {
            '1' | '１' => Some(1),
            '2' | '２' => Some(2),
            '3' | '３' => Some(3),
            '4' | '４' => Some(4),
            _ => None,
        })
        .unwrap_or(0)
}
fn detail(v: &Value) -> Value {
    let xml = field(v, "xml");
    let control = tag(xml, "Control");
    let Some(head) = section(xml, "Head") else {
        return Value::Null;
    };
    let status = escaped(tag(control, "Status"));
    if ["訓練", "试验", "試験"].iter().any(|t| status.contains(*t)) {
        return Value::Null;
    }
    if !is_lpgm(&escaped(tag(control, "Title"))) && !is_lpgm(&escaped(tag(head, "Title"))) {
        return Value::Null;
    }
    let event = trim(tag(head, "EventID"));
    if event.is_empty() {
        return Value::Null;
    }
    let info = escaped(tag(head, "InfoType"));
    let headline = tag(head, "Headline");
    let headline_text = escaped(tag(headline, "Text"));
    let report = trim(tag(head, "ReportDateTime"));
    let published = trim(tag(control, "DateTime"));
    let serial = integer(tag(head, "Serial")).unwrap_or(1);
    let url = field(v, "detailUrl");
    if info.contains("取消") {
        return json!({"eventId":event,"serial":serial,"infoType":info,"headline":headline_text,
      "maxInt":"","maxLgInt":0,"lgCategory":"","reportTime":report,"publishedAt":published,"detailUrl":url});
    }
    let body = tag(xml, "Body");
    let eq = tag(body, "Earthquake");
    let obs = tag(tag(body, "Intensity"), "Observation");
    let area = tag(tag(eq, "Hypocenter"), "Area");
    let (lat, lng, depth) = coordinate(tag(area, "Coordinate"));
    let mut regions = vec![];
    let mut stations = vec![];
    for (_, pref) in section_matches(obs, "Pref", false) {
        let pref_name = escaped(tag(pref, "Name"));
        for (_, region) in section_matches(pref, "Area", false) {
            let name = escaped(tag(region, "Name"));
            let lg = integer(tag(region, "MaxLgInt")).unwrap_or(0);
            if !name.is_empty() && lg >= 1 {
                regions.push(json!({"name":name,"code":trim(tag(region,"Code")),"maxLgInt":lg,"maxInt":label(tag(region,"MaxInt"))}));
            }
            for (_, station) in section_matches(region, "IntensityStation", false) {
                let st = escaped(tag(station, "Name"));
                let class = integer(tag(station, "LgInt")).unwrap_or(0);
                if st.is_empty() || class < 1 {
                    continue;
                }
                stations.push(json!({"name":st,"code":trim(tag(station,"Code")),"intensity":label(tag(station,"Int")),
          "lgInt":class,"sva":finite(tag(station,"Sva")),"lgIntPerPeriod":periods(station,"LgIntPerPeriod"),
          "svaPerPeriod":periods(station,"SvaPerPeriod"),"prefecture":pref_name,"area":name}));
            }
        }
    }
    if regions.is_empty() {
        for (_, info) in section_matches(headline, "Information", false) {
            for (_, item) in section_matches(info, "Item", false) {
                let lg = headline_class(&escaped(tag(tag(item, "Kind"), "Name")));
                if lg < 1 {
                    continue;
                }
                for (_, region) in section_matches(item, "Area", false) {
                    let name = escaped(tag(region, "Name"));
                    if !name.is_empty() {
                        regions.push(
                            json!({"name":name,"code":trim(tag(region,"Code")),"maxLgInt":lg}),
                        );
                    }
                }
            }
        }
    }
    let url = if url.is_empty() {
        escaped(tag(body, "URI"))
    } else {
        url.to_owned()
    };
    json!({"eventId":event,"serial":serial,"infoType":info,"headline":headline_text,
    "maxInt":label(tag(obs,"MaxInt")),"maxLgInt":integer(tag(obs,"MaxLgInt")).unwrap_or(0),
    "lgCategory":trim(tag(obs,"LgCategory")),"originTime":trim(tag(eq,"OriginTime")),
    "reportTime":report,"publishedAt":published,"hypocenter":escaped(tag(area,"Name")),
    "latitude":lat,"longitude":lng,"depthKm":depth,"magnitude":finite(tag(eq,"Magnitude")),"detailUrl":url,
    "regions":regions,"stations":stations})
}

fn order(v: &Value) -> Value {
    let Some(rows) = v["rows"].as_array() else {
        return json!([]);
    };
    let mut picks = vec![];
    for (i, row) in rows.iter().enumerate() {
        if field(row, "id").to_uppercase().contains("VXSE62")
            || is_lpgm(&format!(
                "{} {}",
                field(row, "title"),
                field(row, "content")
            ))
        {
            picks.push((row["micros"].as_i64().unwrap_or(0).wrapping_neg(), i as i64));
        }
    }
    if v["sort"] == true {
        let last = picks.len() as isize - 1;
        sdk_rank_sort(&mut picks, 0, last);
    }
    json!(picks.into_iter().map(|(_, i)| i).collect::<Vec<_>>())
}
const AGE: i64 = 60_000_000;
fn freshness(v: &Value) -> Option<i64> {
    let report = v["report"].as_i64();
    if let Some(pub_at) = v["publish"].as_i64() {
        if report.is_none_or(|r| pub_at > r) {
            return Some(pub_at);
        }
    }
    report.or_else(|| v["origin"].as_i64())
}
fn expiry(v: &Value) -> Value {
    let time = freshness(v);
    let age = time.map(|t| v["now"].as_i64().unwrap_or(0).wrapping_sub(t));
    let active = v["cancel"] != true
        && v["class"].as_i64().unwrap_or(0) >= 1
        && age.is_none_or(|a| a <= AGE);
    json!({"active":active,"wait":if active{age.map(|a|AGE.wrapping_sub(a).max(0))}else{None}})
}
fn command(v: &Value) -> Option<Value> {
    Some(match field(v, "op") {
        "feed" => feed(field(v, "xml")),
        "order" => order(v),
        "detail" => detail(v),
        "http" => {
            json!({"admitted":v["status"]==200,"timeoutSeconds":15,"maxEntries":5,"cacheOverflow":v["count"].as_i64().unwrap_or(0)>200})
        }
        "newer" => json!(if v["event"] == v["oldEvent"] {
            v["serial"].as_i64().unwrap_or(1) >= v["oldSerial"].as_i64().unwrap_or(1)
        } else {
            let candidate = v["origin"].as_i64().or_else(|| v["report"].as_i64());
            let existing = v["oldOrigin"].as_i64().or_else(|| v["oldReport"].as_i64());
            match (candidate, existing) {
                (Some(a), Some(b)) => a > b,
                (Some(_), None) => true,
                _ => false,
            }
        }),
        "expiry" => expiry(v),
        "fingerprint" => json!([
            field(v, "id"),
            field(v, "updated"),
            field(v, "url"),
            field(v, "title"),
            field(v, "content")
        ]
        .join("|")),
        "equal" => json!(v["first"] == v["second"]),
        _ => return None,
    })
}

#[no_mangle]
pub unsafe extern "C" fn rq_jma_lpgm_http_v1(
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

#[cfg(target_arch = "wasm32")]
thread_local! {
    // Disjoint Rust-owned buffers are scoped to a synchronous browser call.
    static JMA_PUBLIC_BULLETIN_WIRE: std::cell::RefCell<[Vec<u8>; 2]> =
        const { std::cell::RefCell::new([Vec::new(), Vec::new()]) };
}

#[cfg(target_arch = "wasm32")]
#[no_mangle]
pub extern "C" fn rq_jma_public_bulletin_wasm_reserve(kind: u32, len: usize) -> *mut u8 {
    const MAX_INPUT: usize = 128 * 1024 * 1024;
    if len == 0 || match kind {
        0 => len > MAX_INPUT,
        // The shared command returns a positive Wasm isize output length.
        1 => len > isize::MAX as usize,
        _ => true,
    } {
        return std::ptr::null_mut();
    }
    JMA_PUBLIC_BULLETIN_WIRE.with_borrow_mut(|buffers| {
        let buffer = &mut buffers[kind as usize];
        if buffer.try_reserve_exact(len.saturating_sub(buffer.len())).is_err() {
            return std::ptr::null_mut();
        }
        buffer.resize(len, 0);
        buffer.as_mut_ptr()
    })
}

#[cfg(target_arch = "wasm32")]
#[no_mangle]
pub extern "C" fn rq_jma_public_bulletin_wasm_release() {
    JMA_PUBLIC_BULLETIN_WIRE.with_borrow_mut(|buffers| {
        *buffers = [Vec::new(), Vec::new()];
    });
}
