//! JMA CMT catalogue HTML grammar, kept separate from earthquake-list HTTP.
//! Detail pages have their own format and are not handled here.

fn elements<'a>(mut html: &'a str, name: &'static str) -> impl Iterator<Item = &'a str> {
    let open = format!("<{name}");
    let close = format!("</{name}>");
    std::iter::from_fn(move || {
        let start = html.find(&open)?;
        let body = html[start + open.len()..].split_once('>')?.1;
        let (item, remaining) = body.split_once(&close)?;
        html = remaining;
        Some(item)
    })
}

fn entities(s: &str) -> String {
    s.replace("&nbsp;", " ")
        .replace("&amp;", "&")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&#39;", "'")
}

fn cell(raw: &str) -> String {
    let mut remaining = raw;
    let mut visible = String::new();
    while let Some(start) = remaining.find('<') {
        let Some(relative_end) = remaining[start + 1..].find('>') else {
            break;
        };
        visible.push_str(&remaining[..start]);
        remaining = &remaining[start + relative_end + 2..];
    }
    visible.push_str(remaining);
    entities(&visible)
        .trim_matches(|c: char| c.is_whitespace() || c == '\u{feff}')
        .to_owned()
}

fn detail_path(raw: &str) -> Option<String> {
    let lower = raw.to_ascii_lowercase();
    for (start, _) in lower.match_indices("<a") {
        let after_a = raw.get(start + 2..)?;
        if !after_a.chars().next()?.is_whitespace() {
            continue;
        }
        let end = after_a.find('>')?;
        let tag = &after_a[..end];
        let low = tag.to_ascii_lowercase();
        for (href, _) in low.match_indices("href=") {
            let tail = &tag[href + 5..];
            let Some(quote @ ('"' | '\'')) = tail.chars().next() else {
                continue;
            };
            let Some((path, _)) = tail[1..].split_once(quote) else {
                continue;
            };
            if !path.to_ascii_lowercase().ends_with(".html") || path.contains(['"', '\'']) {
                continue;
            }
            let path = path.trim();
            return (path.starts_with("./fig/cmt") && path.ends_with(".html"))
                .then(|| path.to_owned());
        }
    }
    None
}

/// Structural candidates in source order. The first table row in the retained
/// document contains a nested table; matching the first closing tag is intentional
/// because the existing parser uses a non-greedy, case-sensitive expression.
pub(crate) fn row_candidates(
    html: &str,
) -> impl Iterator<Item = (Vec<String>, Option<String>)> + '_ {
    elements(html, "tr").filter_map(|row| {
        let cells: Vec<_> = elements(row, "td").map(cell).collect();
        (cells.len() >= 13).then(|| (cells, detail_path(row)))
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn official_list_candidates_keep_original_link_and_japanese_cells() {
        let html = include_str!("../../../test/fixtures/jma_cmt_20261110/top.original.html");
        let dated: Vec<_> = row_candidates(html)
            .filter(|(cells, _)| cells[0].starts_with("2026-"))
            .collect();
        assert_eq!(dated.len(), 10);
        assert_eq!(dated[0].0[0], "2026-11-08 18:23:36.3");
        assert_eq!(dated[0].0[5], "三陸沖");
        assert_eq!(dated[0].1.as_deref(), Some("./fig/cmt20261108182336.html"));
        assert_eq!(dated[9].0[5], "日向灘");
    }

    #[test]
    fn entities_and_first_link_legacy_order() {
        assert_eq!(cell(" <b>&amp;lt;</b> &nbsp; 秋 "), "<   秋");
        assert_eq!(
            detail_path(r#"<a href="./other.html">old</a><a href="./fig/cmt_1.html">later</a>"#),
            None
        );
        assert_eq!(
            detail_path(r#"<A HREF='./fig/cmt31.html'>detail</A>"#).as_deref(),
            Some("./fig/cmt31.html")
        );
    }
}

#[derive(Debug, PartialEq)]
pub(crate) struct ListItem {
    event_id: String,
    origin_time: String,
    latitude: f64,
    longitude: f64,
    depth: f64,
    magnitude: f64,
    nodal_plane_1: String,
    nodal_plane_2: String,
    location: String,
    detail_path: Option<String>,
}

fn digits(input: &mut &str, max: usize) -> Option<i32> {
    let count = input
        .bytes()
        .take(max)
        .take_while(u8::is_ascii_digit)
        .count();
    let (number, rest) = input.split_at(count);
    *input = rest;
    number.parse().ok()
}

fn consume(input: &mut &str, separator: char) -> Option<()> {
    *input = input.strip_prefix(separator)?;
    Some(())
}

fn date(input: &mut &str) -> Option<(i32, i32, i32)> {
    let year_start = *input;
    let y = digits(input, 4)?;
    if year_start.len() - input.len() != 4 {
        return None;
    }
    consume(input, '-')?;
    let m = digits(input, 2)?;
    consume(input, '-')?;
    Some((y, m, digits(input, 2)?))
}

fn date_candidates(input: &str) -> impl Iterator<Item = &str> {
    input
        .char_indices()
        .filter_map(move |(i, c)| c.is_ascii_digit().then(|| &input[i..]))
}

fn month_days(y: i32, m: i32) -> i32 {
    match m {
        2 if y % 4 == 0 && (y % 100 != 0 || y % 400 == 0) => 29,
        2 => 28,
        4 | 6 | 9 | 11 => 30,
        _ => 31,
    }
}

fn iso_utc(text: &str) -> Option<String> {
    let decoded = entities(text).replace('/', "-");
    for mut rest in date_candidates(&decoded) {
        let Some((mut y, mut m, mut d)) = date(&mut rest) else {
            continue;
        };
        let Some(clock) = rest.strip_prefix([' ', 'T']) else {
            continue;
        };
        let read_clock = || {
            let mut cursor = clock;
            let h = digits(&mut cursor, 2)?;
            consume(&mut cursor, ':')?;
            let min = digits(&mut cursor, 2)?;
            consume(&mut cursor, ':')?;
            Some(h * 3600 + min * 60 + digits(&mut cursor, 2)? - 9 * 3600)
        };
        let Some(second) = read_clock() else { continue };
        // DateTime.utc in the old parser normalizes out-of-range calendar
        // fields before converting JST, and subsecond input is ignored.
        y += (m - 1).div_euclid(12);
        m = (m - 1).rem_euclid(12) + 1;
        d += second.div_euclid(86_400);
        while d < 1 {
            m -= 1;
            if m == 0 {
                m = 12;
                y -= 1;
            }
            d += month_days(y, m);
        }
        while d > month_days(y, m) {
            d -= month_days(y, m);
            m += 1;
            if m == 13 {
                m = 1;
                y += 1;
            }
        }
        let time = second.rem_euclid(86_400);
        let year = if y > 9999 {
            format!("+{y:06}")
        } else if y < 0 {
            format!("-{:04}", -y)
        } else {
            format!("{y:04}")
        };
        return Some(format!(
            "{year}-{m:02}-{d:02}T{:02}:{:02}:{:02}.000Z",
            time / 3600,
            time / 60 % 60,
            time % 60
        ));
    }
    None
}

fn decimal_prefix(value: &str) -> Option<(&str, &str)> {
    let digits = value.bytes().take_while(u8::is_ascii_digit).count();
    if digits == 0 {
        return None;
    }
    let mut end = digits;
    if let Some(fraction) = value[digits..].strip_prefix('.') {
        end += 1 + fraction.bytes().take_while(u8::is_ascii_digit).count();
    }
    Some(value.split_at(end))
}

fn decimal(value: &str) -> Option<f64> {
    match value {
        "NaN" | "+NaN" | "-NaN" => Some(f64::NAN),
        "Infinity" | "+Infinity" => Some(f64::INFINITY),
        "-Infinity" => Some(f64::NEG_INFINITY),
        _ if value
            .bytes()
            .any(|b| b.is_ascii_alphabetic() && b != b'e' && b != b'E') =>
        {
            None
        }
        _ => value.parse().ok(),
    }
}

fn dms(value: &str) -> Option<f64> {
    for start in date_candidates(value) {
        let degree_len = start.bytes().take_while(u8::is_ascii_digit).count();
        let Some(minutes) = start[degree_len..].strip_prefix('度') else {
            continue;
        };
        let Some((min, rest)) = decimal_prefix(minutes) else {
            continue;
        };
        let Some(hemi @ ('N' | 'S' | 'E' | 'W')) =
            rest.strip_prefix('分').and_then(|s| s.chars().next())
        else {
            continue;
        };
        let degrees: f64 = start[..degree_len].parse().ok()?;
        let value = degrees + min.parse::<f64>().ok()? / 60.0;
        return Some(if hemi == 'S' || hemi == 'W' {
            -value
        } else {
            value
        });
    }
    decimal(value)
}

pub(crate) fn parse_list(html: &str) -> Vec<ListItem> {
    row_candidates(html)
        .filter_map(|(c, detail_path)| {
            if !date_candidates(&c[0]).any(|mut tail| date(&mut tail).is_some()) {
                return None;
            }
            let origin_time = iso_utc(&c[0])?;
            let latitude = dms(&c[1])?;
            let longitude = dms(&c[2])?;
            let depth = date_candidates(&c[3])
                .find_map(|s| decimal_prefix(s).and_then(|(n, _)| decimal(n)))
                .unwrap_or(-1.0);
            let magnitude = decimal(&c[6]).or_else(|| decimal(&c[4])).unwrap_or(-1.0);
            let location = c[5].clone();
            let event_id = format!(
                "jma_cmt_{origin_time}_{}_{}",
                coordinate_key(latitude),
                coordinate_key(longitude)
            );
            Some(ListItem {
                event_id,
                origin_time,
                latitude,
                longitude,
                depth,
                magnitude,
                nodal_plane_1: c[7..10].join("/"),
                nodal_plane_2: c[10..13].join("/"),
                location,
                detail_path,
            })
        })
        .collect()
}

fn coordinate_key(value: f64) -> String {
    if value == 0.0 {
        return if value.is_sign_negative() {
            "-0.000"
        } else {
            "0.000"
        }
        .into();
    }
    if value.is_nan() {
        return "NaN".into();
    }
    if value.is_infinite() {
        return if value.is_sign_negative() {
            "-Infinity"
        } else {
            "Infinity"
        }
        .into();
    }
    if value.abs() >= 1e21 {
        let repr = format!("{value:e}");
        if let Some((mantissa, exponent)) = repr.split_once('e') {
            return format!("{mantissa}e+{exponent}");
        }
    }
    // Dart toStringAsFixed rounds exact decimal ties away from zero.
    // At three places, a binary float is exactly halfway only at an odd
    // multiple of 1/16. Check that identity before doing any decimal scaling.
    let numerator = value.abs() * 16.0;
    if numerator.fract() == 0.0 && numerator.rem_euclid(2.0) == 1.0 {
        let thousandths = (numerator as u128 * 125 + 1) / 2;
        let sign = if value.is_sign_negative() { "-" } else { "" };
        return format!("{sign}{}.{:03}", thousandths / 1000, thousandths % 1000);
    }
    format!("{value:.3}")
}

#[cfg(test)]
mod list_tests {
    use super::*;

    #[test]
    fn first_official_report_and_rollover() {
        let html = include_str!("../../../test/fixtures/jma_cmt_20261110/top.original.html");
        let rows = parse_list(html);
        assert_eq!(rows.len(), 10);
        let first = &rows[0];
        assert_eq!(
            first.event_id,
            "jma_cmt_2026-11-08T09:23:36.000Z_39.745_143.708"
        );
        assert_eq!(first.nodal_plane_1, "28/58/98");
        assert_eq!(first.nodal_plane_2, "193/33/77");
        assert_eq!(first.magnitude, 4.5);
        assert_eq!(first.depth, 16.0);
        assert_eq!(rows[1].origin_time, "2026-11-07T16:04:34.000Z");
        assert_eq!(
            iso_utc("2000-03-01T00:00:00").as_deref(),
            Some("2000-02-29T15:00:00.000Z")
        );
    }
}

/// UTF-8 HTML in; a compact JSON array out. The four numeric fields are
/// signed IEEE-754 bit patterns so NaN, infinities and negative zero do not
/// become JSON null or lose sign. Call with a null output to query its length.
///
/// # Safety
/// The input must be readable for input_len bytes; a non-null output must
/// be writable for output_cap bytes and must not overlap the input.
#[no_mangle]
pub unsafe extern "C" fn rq_jma_cmt_catalog_list_v1(
    input: *const u8,
    input_len: usize,
    output: *mut u8,
    output_cap: usize,
) -> isize {
    if input.is_null() || input_len > isize::MAX as usize {
        return -1;
    }
    let bytes = unsafe { std::slice::from_raw_parts(input, input_len) };
    let Ok(html) = std::str::from_utf8(bytes) else {
        return -1;
    };
    let rows: Vec<_> = parse_list(html)
        .into_iter()
        .map(|row| {
            serde_json::json!([
                row.event_id,
                row.origin_time,
                row.latitude.to_bits() as i64,
                row.longitude.to_bits() as i64,
                row.depth.to_bits() as i64,
                row.magnitude.to_bits() as i64,
                row.nodal_plane_1,
                row.nodal_plane_2,
                row.location,
                row.detail_path
            ])
        })
        .collect();
    let Ok(encoded) = serde_json::to_vec(&rows) else {
        return -1;
    };
    let Ok(required) = isize::try_from(encoded.len()) else {
        return -1;
    };
    if !output.is_null() && output_cap >= encoded.len() {
        unsafe { std::ptr::copy_nonoverlapping(encoded.as_ptr(), output, encoded.len()) };
    }
    required
}

/// List-only polling decisions. The owner retains Timer/HTTP as system I/O;
/// flags and wire status supplied here are raw host facts.
#[no_mangle]
pub extern "C" fn rq_jma_cmt_catalog_plan_v1(phase: u8, fact: i64) -> i64 {
    match phase {
        0 => i64::from(fact == 0), // start when there is no active timer
        1 => 300_000,              // periodic polling interval in milliseconds
        2 => 15_000,               // list HTTP timeout in milliseconds
        3 => i64::from(fact == 200),
        4 => i64::from(fact > 0), // nonempty list publishes and initializes
        _ => -1,
    }
}

#[cfg(test)]
mod plan_tests {
    use super::*;

    #[test]
    fn list_poll_and_publish_match_existing_service() {
        assert_eq!(rq_jma_cmt_catalog_plan_v1(0, 0), 1);
        assert_eq!(rq_jma_cmt_catalog_plan_v1(0, 1), 0);
        assert_eq!(rq_jma_cmt_catalog_plan_v1(1, 0), 300_000);
        assert_eq!(rq_jma_cmt_catalog_plan_v1(2, 0), 15_000);
        for status in [199, 200, 201, 304, 503] {
            assert_eq!(
                rq_jma_cmt_catalog_plan_v1(3, status),
                i64::from(status == 200)
            );
        }
        for report_count in [0, 1, 10] {
            assert_eq!(
                rq_jma_cmt_catalog_plan_v1(4, report_count),
                i64::from(report_count > 0)
            );
        }
    }
}

#[no_mangle]
pub extern "C" fn rq_jma_cmt_catalog_current_v1(expected: i64, observed: i64) -> u8 {
    u8::from(expected == observed)
}

#[no_mangle]
pub extern "C" fn rq_jma_cmt_catalog_detail_action_v1(path_len: usize, cached: u8) -> u8 {
    match (path_len, cached) {
        (0, _) => 0,
        (_, 1) => 1,
        _ => 2,
    }
}

fn cache_victims(active: Vec<String>, cached: Vec<String>) -> Vec<String> {
    let active: std::collections::HashSet<_> = active.into_iter().collect();
    cached
        .into_iter()
        .filter(|path| !active.contains(path))
        .collect()
}

/// # Safety
/// Input must be readable for input_len bytes. If present, output must be
/// writable for output_cap bytes and not overlap input.
#[no_mangle]
pub unsafe extern "C" fn rq_jma_cmt_catalog_detail_evict_v1(
    input: *const u8,
    input_len: usize,
    output: *mut u8,
    output_cap: usize,
) -> isize {
    if input.is_null() || input_len > isize::MAX as usize {
        return -1;
    }
    let bytes = unsafe { std::slice::from_raw_parts(input, input_len) };
    let Ok((active, cached)) = serde_json::from_slice::<(Vec<String>, Vec<String>)>(bytes) else {
        return -1;
    };
    let Ok(encoded) = serde_json::to_vec(&cache_victims(active, cached)) else {
        return -1;
    };
    unsafe { copy_wire(&encoded, output, output_cap) }
}

unsafe fn copy_wire(encoded: &[u8], output: *mut u8, output_cap: usize) -> isize {
    let Ok(required) = isize::try_from(encoded.len()) else {
        return -1;
    };
    if !output.is_null() && output_cap >= encoded.len() {
        unsafe { std::ptr::copy_nonoverlapping(encoded.as_ptr(), output, encoded.len()) };
    }
    required
}

fn detail_tables(mut html: &str) -> impl Iterator<Item = &str> {
    std::iter::from_fn(move || loop {
        let start = html.find("<table")?;
        let after_open = &html[start + "<table".len()..];
        html = after_open;
        let attributes = after_open.trim_start_matches(char::is_whitespace);
        if attributes.len() == after_open.len() {
            continue;
        }
        if let Some(body) = attributes.strip_prefix("class=\"mech mtx data\">") {
            let (item, remaining) = body.split_once("</table>")?;
            html = remaining;
            return Some(item);
        }
    })
}

fn detail_cells(mut table: &str) -> Vec<String> {
    let mut found = Vec::new();
    while let Some(start) = table.find("<t") {
        table = &table[start + 2..];
        if !table.starts_with(['h', 'd']) {
            continue;
        }
        let Some((_, body)) = table.split_once('>') else {
            break;
        };
        let end = match (body.find("</th>"), body.find("</td>")) {
            (Some(a), Some(b)) => a.min(b),
            (Some(a), None) | (None, Some(a)) => a,
            (None, None) => break,
        };
        found.push(cell(&body[..end]));
        table = &body[end + "</td>".len()..];
    }
    found
}

fn integer_cell(text: &str) -> Option<i64> {
    let (sign, unsigned) = if let Some(rest) = text.strip_prefix('-') {
        (-1, rest)
    } else {
        (1, text.strip_prefix('+').unwrap_or(text))
    };
    if let Some(hex) = unsigned
        .strip_prefix("0x")
        .or_else(|| unsigned.strip_prefix("0X"))
    {
        let bits = u64::from_str_radix(hex, 16).ok()? as i64;
        return Some(if sign < 0 { bits.wrapping_neg() } else { bits });
    }
    text.parse().ok()
}

fn first_digits(text: &str) -> Option<&str> {
    let start = date_candidates(text).next()?;
    let length = start.bytes().take_while(u8::is_ascii_digit).count();
    start.get(..length)
}

fn parse_detail(html: &str) -> Option<serde_json::Value> {
    let tables = detail_tables(html).collect::<Vec<_>>();
    if tables.len() < 3 {
        return None;
    }
    let centroid = detail_cells(tables[1]);
    let tensor = detail_cells(tables[2]);
    let quality = tables
        .get(4)
        .map(|table| detail_cells(table))
        .unwrap_or_default();
    if centroid.len() < 10
        || tensor.len() < 20
        || tensor[11..17].iter().any(|value| decimal(value).is_none())
    {
        return None;
    }
    let bits = |value: Option<f64>| value.map(|value| value.to_bits() as i64);
    let station_count = quality
        .get(1)
        .and_then(|value| first_digits(value))
        .and_then(integer_cell);
    let variance = quality
        .get(3)
        .and_then(|value| date_candidates(value).next())
        .and_then(decimal_prefix)
        .and_then(|(number, _)| decimal(number));
    Some(serde_json::json!({
        "centroidDepth": bits(date_candidates(&centroid[8]).next().and_then(decimal_prefix).and_then(|(n, _)| decimal(n))),
        "momentTensor": {
            "mrr": tensor[11], "mtt": tensor[12], "mff": tensor[13],
            "mrt": tensor[14], "mrf": tensor[15], "mtf": tensor[16]
        },
        "momentTensorConvention": "rtp",
        "cmtMetadata": {
            "centroidTime": centroid[5],
            "centroidLatitude": bits(dms(&centroid[6])),
            "centroidLongitude": bits(dms(&centroid[7])),
            "scalarMoment": tensor[10],
            "scalarMomentExponent": integer_cell(&tensor[17]),
            "scalarMomentUnit": tensor[18],
            "nonDoubleCoupleRatio": bits(decimal(&tensor[19])),
            "stationCount": station_count,
            "varianceReduction": bits(variance)
        }
    }))
}

/// Returns zero for an unparseable detail, negative for invalid ABI input.
/// # Safety
/// Input must be readable for input_len bytes. Non-null output must be
/// writable for output_cap bytes and must not overlap input.
#[no_mangle]
pub unsafe extern "C" fn rq_jma_cmt_catalog_detail_v1(
    input: *const u8,
    input_len: usize,
    output: *mut u8,
    output_cap: usize,
) -> isize {
    if input.is_null() || input_len > isize::MAX as usize {
        return -1;
    }
    let bytes = unsafe { std::slice::from_raw_parts(input, input_len) };
    let Ok(html) = std::str::from_utf8(bytes) else {
        return -1;
    };
    let Some(detail) = parse_detail(html) else {
        return 0;
    };
    let Ok(encoded) = serde_json::to_vec(&detail) else {
        return -1;
    };
    unsafe { copy_wire(&encoded, output, output_cap) }
}

#[cfg(test)]
mod extra_tests {
    use super::*;

    #[test]
    fn cache_eviction_preserves_exact_path_identity() {
        assert_eq!(
            cache_victims(
                vec!["./same.html".into()],
                vec!["./old.html".into(), "./same.html".into()]
            ),
            vec!["./old.html"]
        );
        assert_eq!(rq_jma_cmt_catalog_detail_action_v1(0, 1), 0);
        assert_eq!(rq_jma_cmt_catalog_detail_action_v1(18, 1), 1);
        assert_eq!(rq_jma_cmt_catalog_detail_action_v1(18, 0), 2);
        assert_eq!(rq_jma_cmt_catalog_current_v1(4, 5), 0);
    }

    #[test]
    fn malformed_or_truncated_detail_is_not_hydrated() {
        assert!(parse_detail("").is_none());
        let truncated = "<table class=\"mech mtx data\"><tr><td>one</td></tr></table>".repeat(3);
        assert!(parse_detail(&truncated).is_none());
    }
}

fn product_number(v: &serde_json::Value) -> Option<f64> {
    if let Some(bits) = v.get("$cmtF64").and_then(serde_json::Value::as_i64) {
        return Some(f64::from_bits(bits as u64));
    }
    v.as_f64().or_else(|| {
        v.as_str()
            .and_then(|s| decimal(s.trim_matches(|c: char| c.is_whitespace() || c == '\u{feff}')))
    })
}

fn product_text(v: &serde_json::Value) -> Option<String> {
    if v.is_null() {
        return None;
    }
    if let Some(s) = v.as_str() {
        return Some(s.to_owned());
    }
    if let Some(n) = v.get("$cmtF64").and_then(serde_json::Value::as_i64) {
        return Some(f64::from_bits(n as u64).to_string());
    }
    Some(v.to_string())
}

fn real_bits(value: Option<f64>) -> Option<i64> {
    value.map(|value| value.to_bits() as i64)
}

fn cmt_tensor(raw: &serde_json::Value, convention: Option<&str>) -> Option<[i64; 6]> {
    let get = |key: &str| product_number(&raw[key]).filter(|n| n.is_finite());
    let alias = |primary: &str, other: &str| {
        if raw[primary].is_null() {
            get(other)
        } else {
            get(primary)
        }
    };
    let ned = match convention {
        Some("rtp") => [
            get("mtt")?,
            alias("mpp", "mff")?,
            get("mrr")?,
            -alias("mtp", "mtf")?,
            get("mrt")?,
            -alias("mrp", "mrf")?,
        ],
        Some("ned") => [
            get("mnn")?,
            get("mee")?,
            get("mdd")?,
            get("mne")?,
            get("mnd")?,
            get("med")?,
        ],
        _ => return None,
    };
    Some(ned.map(|value| value.to_bits() as i64))
}

fn cmt_metadata(map: &serde_json::Value) -> serde_json::Value {
    use serde_json::{json, Value};
    let raw = &map["cmtMetadata"];
    let tensor = map["momentTensor"]
        .as_object()
        .or_else(|| raw["rawMomentTensor"].as_object());
    let convention = if map["momentTensor"].is_object() {
        product_text(&map["momentTensorConvention"])
    } else {
        product_text(&raw["momentTensorConvention"])
    };
    let tensor = tensor
        .map(|map| {
            map.iter()
                .filter_map(|(name, value)| {
                    let name = name.trim();
                    let value = product_text(value)?;
                    let value = value.trim();
                    (!name.is_empty() && !value.is_empty())
                        .then(|| (name.to_owned(), value.to_owned()))
                })
                .collect::<std::collections::BTreeMap<_, _>>()
        })
        .filter(|map| !map.is_empty());
    let integer = |value: &Value| {
        value.as_i64().or_else(|| {
            if value.is_number() || value.get("$cmtF64").is_some() {
                product_number(value).map(|v| v as i64)
            } else {
                product_text(value).and_then(|v| integer_cell(v.trim()))
            }
        })
    };
    let result = json!({
        "centroidTime": product_text(&raw["centroidTime"]),
        "centroidLatitude": real_bits(product_number(&raw["centroidLatitude"])),
        "centroidLongitude": real_bits(product_number(&raw["centroidLongitude"])),
        "scalarMoment": product_text(&raw["scalarMoment"]),
        "scalarMomentExponent": integer(&raw["scalarMomentExponent"]),
        "scalarMomentUnit": product_text(&raw["scalarMomentUnit"]),
        "varianceReduction": real_bits(product_number(&raw["varianceReduction"])),
        "stationCount": integer(&raw["stationCount"]),
        "nonDoubleCoupleRatio": real_bits(product_number(&raw["nonDoubleCoupleRatio"])),
        "doubleCoupleRatio": real_bits(product_number(&raw["doubleCoupleRatio"])),
        "rawMomentTensor": tensor,
        "momentTensorConvention": convention,
    });
    if result
        .as_object()
        .is_some_and(|fields| fields.values().all(Value::is_null))
    {
        Value::Null
    } else {
        result
    }
}

fn cmt_product(data: &serde_json::Value) -> serde_json::Value {
    use serde_json::json;
    let depth = product_number(&data["depth"]).unwrap_or(-1.0);
    let bad_depth = !depth.is_finite() && !(depth < 0.0);
    let depth_text = if depth < 0.0 || bad_depth {
        String::new()
    } else if depth == 0.0 {
        "深さ: ごく浅い".into()
    } else {
        format!("深さ: {}km", depth as i64)
    };
    let time_wire = json!({"clockTexts": {"origin": data["originTime"]
        .as_str().map(|text| text.encode_utf16().collect::<Vec<_>>())}});
    let clock = crate::whews_ingress::generic_clock::typed_wire(&time_wire, "origin", 540);
    let convention = product_text(&data["momentTensorConvention"]);
    json!({
        "eventId": product_text(&data["eventId"]).unwrap_or_default(),
        "clock": clock,
        "timeZone": 9,
        "titleText": "JMA 地震矩心矩张量解",
        "reportNumText": "",
        "isEew": false,
        "useShindo": false,
        "maxIntensity": "-",
        "className": "gray",
        "hypocenter": product_text(&data["location"]).unwrap_or_default(),
        "magnitude": real_bits(Some(product_number(&data["magnitude"]).unwrap_or(-1.0))),
        "depth": real_bits(Some(depth)),
        "depthText": depth_text,
        "legacyBadDepth": bad_depth,
        "latitude": real_bits(Some(product_number(&data["latitude"]).unwrap_or(0.0))),
        "longitude": real_bits(Some(product_number(&data["longitude"]).unwrap_or(0.0))),
        "nodalPlane1": product_text(&data["nodalPlane1"]),
        "nodalPlane2": product_text(&data["nodalPlane2"]),
        "centroidDepth": real_bits(product_number(&data["centroidDepth"])),
        "tensorNed": cmt_tensor(&data["momentTensor"], convention.as_deref()),
        "metadata": cmt_metadata(data),
    })
}

/// # Safety
/// Pointers must designate non-overlapping readable/writable buffers of their stated lengths.
#[no_mangle]
pub unsafe extern "C" fn rq_jma_cmt_catalog_product_v1(
    input: *const u8,
    input_len: usize,
    output: *mut u8,
    output_cap: usize,
) -> isize {
    if input.is_null() || input_len > isize::MAX as usize {
        return -1;
    }
    let bytes = unsafe { std::slice::from_raw_parts(input, input_len) };
    let Ok(data) = serde_json::from_slice::<serde_json::Value>(bytes) else {
        return -1;
    };
    let Ok(encoded) = serde_json::to_vec(&cmt_product(&data)) else {
        return -1;
    };
    unsafe { copy_wire(&encoded, output, output_cap) }
}

// Tie compatibility for the old Dart List.sort followed by .first.
// The left partition uses the Dart project's BSD-licensed sort.dart
// (copyright 2011 Dart project authors; redistribution notice in
// docs/rust_jma_cmt_dart_sort_license.txt). Middle and right recursion
// cannot affect the first index, so this only descends the left range.
fn dart_newest_index(clocks: &[i64]) -> usize {
    let mut indices: Vec<usize> = (0..clocks.len()).collect();
    let cmp = |a: usize, b: usize| clocks[b].cmp(&clocks[a]);
    let mut end = indices.len();
    while end > 33 {
        let right = end - 1;
        let sixth = end / 6;
        let mid = right / 2;
        let sample = [sixth, mid - sixth, mid, mid + sixth, right - sixth];
        let mut pivot_sample = sample.map(|i| indices[i]);
        for (a, b) in [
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
            if cmp(pivot_sample[a], pivot_sample[b]).is_gt() {
                pivot_sample.swap(a, b);
            }
        }
        let [one, low, three, high, five] = pivot_sample;
        indices[sample[0]] = one;
        indices[sample[2]] = three;
        indices[sample[4]] = five;
        indices[sample[1]] = indices[0];
        indices[sample[3]] = indices[right];
        let same_pivot = cmp(low, high).is_eq();
        let mut less = 1;
        let mut great = right - 1;
        let mut pos = 1;
        while pos <= great {
            let at = indices[pos];
            if cmp(at, low).is_lt() {
                indices.swap(pos, less);
                less += 1;
            } else if cmp(at, high).is_gt() {
                loop {
                    let other = indices[great];
                    if cmp(other, high).is_gt() {
                        great -= 1;
                        if !same_pivot && great < pos {
                            break;
                        }
                        continue;
                    }
                    if cmp(other, low).is_lt() {
                        indices[pos] = indices[less];
                        indices[less] = other;
                        less += 1;
                    } else {
                        indices[pos] = other;
                    }
                    indices[great] = at;
                    great -= 1;
                    break;
                }
            }
            pos += 1;
        }
        if less == 1 {
            return low;
        }
        indices[0] = indices[less - 1];
        end = less - 1;
    }
    // For Dart insertion-size ranges only the first maximum can win.
    let mut newest = indices[0];
    for &i in &indices[1..end] {
        if cmp(i, newest).is_lt() {
            newest = i;
        }
    }
    newest
}

/// A JMA page returns its newest solution by the same epoch order as the provider.
/// Exact legacy first-row tie handling is also kept for larger input lists.
/// # Safety
/// A non-null pointer must designate count readable i64 elements.
#[no_mangle]
pub unsafe extern "C" fn rq_jma_cmt_catalog_latest_v1(clocks: *const i64, count: usize) -> isize {
    if clocks.is_null() || count == 0 || count > isize::MAX as usize / std::mem::size_of::<i64>() {
        return -1;
    }
    let clocks = unsafe { std::slice::from_raw_parts(clocks, count) };
    dart_newest_index(clocks) as isize
}

#[no_mangle]
pub extern "C" fn rq_jma_cmt_catalog_publish_action_v1(has_row: u8, first_load: u8) -> u8 {
    if has_row == 0 {
        0
    } else if first_load == 1 {
        1
    } else {
        2
    }
}
