// Same-rank sort reproduces Dart 3.13.5 SDK behavior ported in replay_policy_clock.rs.
// Dart SDK BSD attribution: see legacy_replay_clock_SORT_LICENSE.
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
fn title_code(s: &str) -> &'static str {
    if s.contains("北海道・三陸沖後発") {
        "VYSE60"
    } else if s.contains("南海トラフ地震臨時情報") {
        "VYSE50"
    } else if s.contains("南海トラフ地震関連解説情報") {
        "VYSE51"
    } else {
        ""
    }
}
fn code(id: &str, url: &str, title: &str) -> &'static str {
    let hay = format!("{id} {url} {title}").to_uppercase();
    ["VYSE50", "VYSE51", "VYSE52", "VYSE60"]
        .into_iter()
        .find(|c| hay.contains(*c))
        .unwrap_or_else(|| title_code(title))
}
fn keyword(serial: &str, name: &str, title: &str, telegram: &str) -> &'static str {
    match trim(serial) {
        "120" => return "megaquakeWarning",
        "130" => return "megaquakeAdvisory",
        "190" => return "investigationEnded",
        "111" | "112" | "113" => return "investigating",
        "210" | "219" => return "extraCommentary",
        "200" => return "routineCommentary",
        _ => {}
    }
    if telegram == "VYSE52" {
        return "routineCommentary";
    }
    if telegram == "VYSE60" {
        return "subsequentQuakeWatch";
    }
    let text = format!("{name} {title}");
    if text.contains("巨大地震警戒") {
        "megaquakeWarning"
    } else if text.contains("巨大地震注意") {
        "megaquakeAdvisory"
    } else if text.contains("調査終了") || text.contains("调查结束") {
        "investigationEnded"
    } else if text.contains("調査中") || text.contains("调查中") {
        "investigating"
    } else if text.contains("後発") || text.contains("后续") {
        "subsequentQuakeWatch"
    } else if text.contains("定例") {
        "routineCommentary"
    } else if telegram == "VYSE51" {
        "extraCommentary"
    } else {
        "unknown"
    }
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
fn feed_order(req: &Value) -> Value {
    let Some(rows) = req["rows"].as_array() else {
        return json!([]);
    };
    let mut selected = vec![];
    for (i, row) in rows.iter().enumerate() {
        let title = field(row, "title");
        let content = field(row, "content");
        if code(
            field(row, "id"),
            field(row, "url"),
            &format!("{title} {content}"),
        )
        .is_empty()
        {
            continue;
        }
        selected.push((row["micros"].as_i64().unwrap_or(0).wrapping_neg(), i as i64));
    }
    if req["sort"] == true {
        let last = selected.len() as isize - 1;
        sdk_rank_sort(&mut selected, 0, last);
    }
    json!(selected.into_iter().map(|(_, i)| i).collect::<Vec<_>>())
}
fn detail(req: &Value) -> Value {
    let xml = field(req, "xml");
    let control = tag(xml, "Control");
    let Some(head) = section(xml, "Head") else {
        return Value::Null;
    };
    let status = escaped(tag(control, "Status"));
    if ["訓練", "试验", "試験"].iter().any(|s| status.contains(*s)) {
        return Value::Null;
    }
    let title = escaped(tag(control, "Title"));
    let head_title = escaped(tag(head, "Title"));
    let combined = format!("{title} {head_title}");
    let hint = if req["fromFeed"] == true {
        code(
            field(req, "id"),
            field(req, "detailUrl"),
            field(req, "hint"),
        )
    } else {
        field(req, "hint")
    };
    let telegram = code(
        field(req, "id"),
        field(req, "detailUrl"),
        &format!("{combined} {hint}"),
    );
    if telegram.is_empty() && title_code(&combined).is_empty() {
        return Value::Null;
    }
    let event = trim(tag(head, "EventID"));
    if event.is_empty() {
        return Value::Null;
    }
    let body = tag(xml, "Body");
    let ei = tag(body, "EarthquakeInfo");
    let is = tag(ei, "InfoSerial");
    let serial_code = trim(tag(is, "Code"));
    let serial_name = escaped(tag(is, "Name"));
    let mut resolved = if telegram.is_empty() {
        title_code(&combined)
    } else {
        telegram
    };
    if serial_code == "200" {
        resolved = "VYSE52";
    } else if ["210", "219"].contains(&serial_code) && ["", "VYSE52"].contains(&resolved) {
        resolved = "VYSE51";
    }
    let keyword = keyword(serial_code, &serial_name, &head_title, resolved);
    let headline = escaped(tag(tag(head, "Headline"), "Text"));
    let body_text = [
        escaped(tag(ei, "Text")),
        escaped(tag(body, "Text")),
        headline.clone(),
    ]
    .into_iter()
    .find(|x| !x.is_empty())
    .unwrap_or_default();
    let id = field(req, "id");
    let id = if id.is_empty() {
        format!("{resolved}|{event}|{serial_code}")
    } else {
        id.to_owned()
    };
    json!({"id":id,"eventId":event,"family":if resolved=="VYSE60" {"hokkaidoSanriku"} else {"nankai"},
      "telegramCode":resolved,"keyword":keyword,"ttlKind":if keyword=="investigationEnded" {3}else{2},
      "title":if title.is_empty(){&head_title}else{&title},"headTitle":head_title,
      "infoType":escaped(tag(head,"InfoType")),"serial":escaped(tag(head,"Serial")),
      "serialName":serial_name,"serialCode":serial_code,"headline":headline,
      "bodyText":body_text,"nextAdvisory":escaped(tag(body,"NextAdvisory")),
      "reportDate":trim(tag(head,"ReportDateTime")),"detailUrl":field(req,"detailUrl")})
}

fn command(v: &Value) -> Option<Value> {
    Some(match field(v, "op") {
        "feed" => feed(field(v, "xml")),
        "feedOrder" => feed_order(v),
        "detail" => detail(v),
        "http" => json!({"admitted":v["status"]==200, "timeoutSeconds":15}),
        _ => return None,
    })
}

#[no_mangle]
pub unsafe extern "C" fn rq_jma_megaquake_http_v1(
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
