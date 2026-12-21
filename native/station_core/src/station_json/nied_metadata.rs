//! Ordinary NIED metadata selects only latest_time using the same generic
//! UTF-16 JSON kernel as the previous host. Calendar construction remains the
//! host's local civil-time operation (including normalizing out-of-range fields).
use super::{palert_values::field, Tree, LIMIT};

fn trim_unit(c: u16) -> bool {
    matches!(c, 9..=13 | 32 | 0x85 | 0xa0 | 0x1680 | 0x2000..=0x200a | 0x2028 | 0x2029 | 0x202f | 0x205f | 0x3000 | 0xfeff)
}

fn latest(input: &[u16]) -> Option<[u16; 6]> {
    let mut tree = Tree::default();
    tree.decode_input::<_, false>(input).ok()?;
    let index = field(&tree, Some(0), b"latest_time")?;
    let node = tree.nodes[index as usize];
    if !matches!(node.tag, 5 | 11) {
        return None;
    }
    let offset = node.aux as usize;
    let end = offset + node.bits as usize;
    let tmp;
    let text = match node.tag {
        5 => tree.strings.get(offset..end)?,
        11 => {
            tmp = std::str::from_utf8(tree.strings8.get(offset..end)?)
                .ok()?
                .encode_utf16()
                .collect::<Vec<_>>();
            &tmp
        }
        _ => return None,
    };
    let first = text.iter().position(|&unit| !trim_unit(unit))?;
    let last = text.iter().rposition(|&unit| !trim_unit(unit))? + 1;
    let s = &text[first..last];
    if s.len() != 19
        || [(4, b'/'), (7, b'/'), (10, b' '), (13, b':'), (16, b':')]
            .iter()
            .any(|&(i, c)| s[i] != c as u16)
    {
        return None;
    }
    let digits = |start, end| {
        s.get(start..end)?.iter().try_fold(0u16, |n, &c| {
            (48..=57).contains(&c).then(|| n * 10 + (c - 48))
        })
    };
    Some([
        digits(0, 4)?,
        digits(5, 7)?,
        digits(8, 10)?,
        digits(11, 13)?,
        digits(14, 16)?,
        digits(17, 19)?,
    ])
}

/// On success writes exactly six civil fields into caller's buffer.
#[no_mangle]
pub unsafe extern "C" fn rq_nied_live_metadata_time_v1(
    input: *const u16,
    length: usize,
    output: *mut u16,
) -> i32 {
    if input.is_null() || output.is_null() || length == 0 || length > LIMIT / 2 {
        return 0;
    }
    std::panic::catch_unwind(|| {
        let input = unsafe { std::slice::from_raw_parts(input, length) };
        let Some(fields) = latest(input) else {
            return 0;
        };
        unsafe { std::ptr::copy_nonoverlapping(fields.as_ptr(), output, fields.len()) };
        1
    })
    .unwrap_or(0)
}

fn url(kmoni: bool, nonce: i64) -> String {
    let prefix = if kmoni {
        "http://www.kmoni.bosai.go.jp"
    } else {
        "https://www.lmoni.bosai.go.jp/img_svr"
    };
    format!("{prefix}/webservice/server/pros/latest.json?_={nonce}")
}

/// Writes ASCII bytes without a terminator; returns length or zero on failure.
#[no_mangle]
pub unsafe extern "C" fn rq_nied_live_metadata_route_v1(
    source: i32,
    nonce: i64,
    out: *mut u8,
    capacity: usize,
) -> usize {
    let route = url(source == 1, nonce);
    if out.is_null() || route.len() > capacity {
        return 0;
    }
    unsafe { std::ptr::copy_nonoverlapping(route.as_ptr(), out, route.len()) };
    route.len()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn generic_json_and_wall_clock_are_projected_without_reinterpretation() {
        let parse = |s: &str| latest(&s.encode_utf16().collect::<Vec<_>>());
        assert_eq!(
            parse(
                r#"{"other":"\ud800","latest_time":7,"latest_tim\u0065":"\uFEFF2026/12/99 18:01:20\u3000"}"#
            ),
            Some([2026, 12, 99, 18, 1, 20])
        );
        assert!(parse(r#"{"latest_time":"2026/12/17 18:01:20","latest_time":null}"#).is_none());
        assert!(parse(r#"{"latest_time":"2026/12/17 18:01:20"} {}"#).is_none());
        assert!(parse(r#"{"latest_time":"２０２６/12/17 18:01:20"}"#).is_none());
        assert!(parse(r#"[{"latest_time":"2026/12/17 18:01:20"}]"#).is_none());
        assert_eq!(
            url(true, 456),
            "http://www.kmoni.bosai.go.jp/webservice/server/pros/latest.json?_=456"
        );
        assert_eq!(
            url(false, -1),
            "https://www.lmoni.bosai.go.jp/img_svr/webservice/server/pros/latest.json?_=-1"
        );
    }
}
