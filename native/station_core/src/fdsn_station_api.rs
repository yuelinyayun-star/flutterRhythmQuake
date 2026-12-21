use serde_json::{json, Value};
use std::{collections::HashMap, ptr, slice};

type Clock = extern "C" fn(*const u8, usize) -> i64;
const NO_DATE: i64 = i64::MIN;

fn trim(s: &str) -> &str {
    s.trim_matches(|c: char| c.is_whitespace() || c == '\u{feff}')
}

fn dart_number(s: &str) -> Option<f64> {
    match s {
        "NaN" | "+NaN" | "-NaN" => Some(f64::NAN),
        "Infinity" | "+Infinity" => Some(f64::INFINITY),
        "-Infinity" => Some(f64::NEG_INFINITY),
        _ if s
            .bytes()
            .all(|c| c.is_ascii_digit() || b"+-.eE".contains(&c)) =>
        {
            s.parse().ok()
        }
        _ => None,
    }
}

fn number(v: f64) -> String {
    if v == f64::INFINITY {
        "Infinity".into()
    } else if v == f64::NEG_INFINITY {
        "-Infinity".into()
    } else {
        v.to_string()
    }
}

fn date(s: Option<&str>, clock: Clock) -> Option<i64> {
    let s = trim(s?);
    if s.is_empty() {
        return None;
    }
    let r = clock(s.as_ptr(), s.len());
    (r != NO_DATE).then_some(r)
}

struct Row {
    output: Value,
    start: Option<i64>,
    end: Option<i64>,
}

fn decode(text: &str, clock: Clock) -> Vec<Value> {
    let mut positions = HashMap::new();
    let mut stations: Vec<Row> = vec![];
    for line in text.split(['\r', '\n']).map(trim) {
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let mut cols = line.split('|').map(trim);
        let (Some(network), Some(station), Some(lat), Some(lon)) = (
            cols.next(),
            cols.next(),
            cols.next().and_then(dart_number),
            cols.next().and_then(dart_number),
        ) else {
            continue;
        };
        // Do not replace comparisons with contains(): legacy Dart accepts NaN here.
        if network.is_empty()
            || station.is_empty()
            || lat < -90.
            || lat > 90.
            || lon < -180.
            || lon > 180.
        {
            continue;
        }
        let elevation = cols.next().and_then(dart_number).map(number);
        let site = cols.next().unwrap_or("");
        let start = date(cols.next(), clock);
        let end = date(cols.next(), clock);
        let row = Row {
            start,
            end,
            output: json!([
                network,
                station,
                number(lat),
                number(lon),
                elevation,
                site,
                start,
                end
            ]),
        };
        let key = format!("{network}.{station}");
        if let Some(&index) = positions.get(&key) {
            let previous: &Row = &stations[index];
            let now = clock(ptr::null(), 0);
            let active = end.map_or(true, |t| t > now);
            let was_active = previous.end.map_or(true, |t| t > now);
            let prefer = if active != was_active {
                active
            } else {
                start.is_some_and(|s| previous.start.map_or(true, |p| s > p))
            };
            if prefer {
                stations[index] = row;
            }
        } else {
            positions.insert(key, stations.len());
            stations.push(row);
        }
    }
    stations.into_iter().map(|r| r.output).collect()
}

fn decode_channels(
    text: &str,
    network: &str,
    selected: Option<&Vec<Value>>,
    clock: Clock,
) -> Vec<Value> {
    let mut result = Vec::new();
    for line in text.split(['\r', '\n']) {
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let cols: Vec<_> = line.split('|').take(17).map(trim).collect();
        if cols.len() != 17
            || cols[0] != network
            || selected.is_some_and(|list| !list.iter().any(|s| s.as_str() == Some(cols[1])))
        {
            continue;
        }
        let Some(scale) = dart_number(cols[11]).filter(|v| v.is_finite() && *v > 0.) else {
            continue;
        };
        let Some(start) = date(Some(cols[15]), clock) else {
            continue;
        };
        let end = date(Some(cols[16]), clock);
        if !cols[16].is_empty() && end.is_none() {
            continue;
        }
        result.push(json!([
            format!("{}.{}.{}.{}", cols[0], cols[1], cols[2], cols[3]),
            number(scale),
            cols[13].to_uppercase(),
            start,
            end,
            dart_number(cols[4]).map(number),
            dart_number(cols[5]).map(number),
            dart_number(cols[6]).map(number)
        ]));
    }
    result
}

fn choose_channel_epoch(rows: &[Value], at: i64) -> Option<usize> {
    let mut best = None;
    for (i, row) in rows.iter().enumerate() {
        let Some(start) = row[0].as_i64() else {
            continue;
        };
        if at >= start
            && row[1].as_i64().map_or(true, |end| at < end)
            && best.map_or(true, |(_, previous)| start > previous)
        {
            best = Some((i, start));
        }
    }
    best.map(|(i, _)| i)
}

struct StreamGroup<'a> {
    network: &'a str,
    station: &'a str,
    components: Vec<(&'a str, String, i64)>,
}
fn stream_catalog(text: &str, now: i64, limit: usize, clock: Clock) -> Vec<Value> {
    if limit == 0 {
        return vec![];
    }
    let mut groups: Vec<StreamGroup<'_>> = vec![];
    let mut positions = HashMap::new();
    for line in text.split(['\r', '\n']) {
        let fields: Vec<_> = trim(line)
            .split(|c: char| (c.is_whitespace() && c != '\u{0085}') || c == '\u{feff}')
            .filter(|s| !s.is_empty())
            .collect();
        let [id, _, stamp] = fields.as_slice() else {
            continue;
        };
        let Some(id) = id
            .strip_prefix("FDSN:")
            .and_then(|x| x.strip_suffix("/MSEED"))
        else {
            continue;
        };
        if id.contains('/') {
            continue;
        }
        let codes: Vec<_> = id.split('_').collect();
        let [network, station, location, band, source, subsource] = codes.as_slice() else {
            continue;
        };
        if network.is_empty()
            || station.is_empty()
            || [band, source, subsource]
                .iter()
                .any(|s| s.encode_utf16().count() != 1)
        {
            continue;
        }
        let stamp = format!("\0U{stamp}");
        let end = clock(stamp.as_ptr(), stamp.len());
        if end == NO_DATE || end > now || i128::from(now) - i128::from(end) > 180_000_000 {
            continue;
        }
        let key = format!("{network}.{station}");
        let index = *positions.entry(key).or_insert_with(|| {
            groups.push(StreamGroup {
                network,
                station,
                components: vec![],
            });
            groups.len() - 1
        });
        let group = &mut groups[index];
        group.network = network;
        group.station = station;
        group
            .components
            .push((location, format!("{band}{source}{subsource}"), end));
    }
    let mut result = vec![];
    for g in groups {
        for family in ["HN", "HL", "HH", "BH", "EH", "SH"] {
            let matches: Vec<_> = g
                .components
                .iter()
                .filter(|x| x.1.starts_with(family))
                .collect();
            let Some(best_time) = matches.iter().map(|x| x.2).max() else {
                continue;
            };
            let mut leaders = matches.iter().enumerate().filter(|(_, x)| x.2 == best_time);
            let first = leaders.next().unwrap().0;
            let best = if leaders.next().is_some() {
                // Dart List.sort does not guarantee a stable equal-key ordering.
                // Use the host sorting primitive only for these observably ambiguous ties.
                let Ok(times) =
                    serde_json::to_string(&matches.iter().map(|x| x.2).collect::<Vec<_>>())
                else {
                    continue;
                };
                let payload = format!("\0S{times}");
                let chosen = clock(payload.as_ptr(), payload.len());
                usize::try_from(chosen)
                    .ok()
                    .filter(|&i| matches.get(i).is_some_and(|x| x.2 == best_time))
                    .unwrap_or(first)
            } else {
                first
            };
            result.push(json!([
                g.network,
                g.station,
                format!("{}{family}?.D", matches[best].0)
            ]));
            break;
        }
        if result.len() >= limit {
            break;
        }
    }
    result
}

fn info_packet(packet: &[Value]) -> Value {
    if packet.len() != 520 {
        return json!([-2]);
    }
    let byte = |i: usize| packet[i].as_u64().and_then(|v| u8::try_from(v).ok());
    if !b"SLINFO"
        .iter()
        .enumerate()
        .all(|(i, b)| byte(i) == Some(*b))
    {
        return json!([-1]);
    }
    let get_pair = |i| [byte(i).unwrap_or_default(), byte(i + 1).unwrap_or_default()];
    let year = u16::from_be_bytes(get_pair(28));
    let read = if (1900..=2200).contains(&year) {
        u16::from_be_bytes
    } else {
        u16::from_le_bytes
    };
    let begin = usize::from(read(get_pair(52)));
    let count = usize::from(read(get_pair(38)));
    if begin < 48 || begin + count > 512 {
        return json!([-2]);
    }
    json!([0, 8 + begin, 8 + begin + count, byte(7) == Some(0x20)])
}

fn info_channel(channel: &str, typ: &str, time: &str, now: i64, clock: Clock) -> Value {
    let time = time.replace('/', "-");
    let end = clock(time.as_ptr(), time.len());
    if typ != "D"
        || channel.encode_utf16().count() != 3
        || end == NO_DATE
        || end > now
        || i128::from(now) - i128::from(end) > 180_000_000
    {
        json!([null])
    } else {
        json!([end])
    }
}

fn info_selector(rows: &[Value], clock: Clock) -> Value {
    for family in ["HN", "HL", "HH", "BH", "EH", "SH"] {
        let matches: Vec<_> = rows
            .iter()
            .filter_map(|r| {
                let (location, channel, end) = (r[0].as_str()?, r[1].as_str()?, r[2].as_i64()?);
                channel.starts_with(family).then_some((location, end))
            })
            .collect();
        let Some(latest) = matches.iter().map(|r| r.1).max() else {
            continue;
        };
        let mut leaders = matches.iter().enumerate().filter(|(_, r)| r.1 == latest);
        let first = leaders.next().unwrap().0;
        let best = if leaders.next().is_some() {
            let Ok(times) = serde_json::to_string(&matches.iter().map(|r| r.1).collect::<Vec<_>>())
            else {
                return json!([null]);
            };
            let payload = format!("\0S{times}");
            let chosen = clock(payload.as_ptr(), payload.len());
            usize::try_from(chosen)
                .ok()
                .filter(|&i| matches.get(i).is_some_and(|x| x.1 == latest))
                .unwrap_or(first)
        } else {
            first
        };
        return json!([format!("{}{family}?.D", matches[best].0)]);
    }
    json!([null])
}

#[derive(Clone, Copy)]
struct DiscoveryStream<'a> {
    source: &'a str,
    network: &'a str,
    station: &'a str,
    selector: &'a str,
    priority: i64,
    index: usize,
}
impl<'a> DiscoveryStream<'a> {
    fn read(row: &'a Value, index: usize) -> Option<Self> {
        Some(Self {
            source: row[0].as_str()?,
            network: row[1].as_str()?,
            station: row[2].as_str()?,
            selector: row[3].as_str()?,
            priority: row[4].as_i64()?,
            index,
        })
    }
    fn site(self) -> String {
        format!("{}.{}", self.network, self.station)
    }
    fn id(self) -> String {
        format!("{}:{}:{}", self.source, self.site(), self.selector)
    }
}
fn discovery_select(groups: &[Value], active: &[Value], limit: usize) -> Vec<usize> {
    let mut lists = Vec::new();
    let mut index = 0;
    for group in groups {
        let mut list = Vec::new();
        if let Some(rows) = group.as_array() {
            for row in rows {
                if let Some(stream) = DiscoveryStream::read(row, index) {
                    list.push(stream);
                }
                index += 1;
            }
        }
        lists.push(list);
    }
    let mut available = HashMap::new();
    let mut providers = HashMap::new();
    for stream in lists.iter().flatten().copied() {
        available.insert(stream.id(), stream);
        let best = providers.entry(stream.site()).or_insert(stream);
        if stream.priority < best.priority {
            *best = stream;
        }
    }
    let mut preferred = HashMap::new();
    for row in active {
        if let Some(old) = DiscoveryStream::read(row, 0) {
            if let Some(candidate) = available.get(&old.id()) {
                preferred.insert(old.site(), *candidate);
            }
        }
    }
    let mut cursors = vec![0; lists.len()];
    let mut seen = std::collections::HashSet::new();
    let mut output = vec![];
    while output.len() < limit {
        let len = output.len();
        for (list, cursor) in lists.iter().zip(&mut cursors) {
            if output.len() >= limit {
                break;
            }
            while let Some(&stream) = list.get(*cursor) {
                *cursor += 1;
                let key = stream.site();
                if providers[&key].source != stream.source || !seen.insert(key.clone()) {
                    continue;
                }
                let choice = preferred
                    .get(&key)
                    .filter(|p| p.source == stream.source)
                    .unwrap_or(&stream);
                output.push(choice.index);
                break;
            }
        }
        if len == output.len() {
            break;
        }
    }
    output
}
fn discovery_merge(rows: &[Value]) -> Vec<usize> {
    let mut positions = HashMap::new();
    let mut indices = Vec::new();
    for (i, row) in rows.iter().enumerate() {
        if let Some(key) = row.as_str() {
            if let Some(&idx) = positions.get(key) {
                indices[idx] = i;
            } else {
                positions.insert(key, indices.len());
                indices.push(i);
            }
        }
    }
    indices
}

#[no_mangle]
pub extern "C" fn rq_fdsn_station_gate_v1(op: i32, a: i64, b: i64, c: i64) -> i32 {
    match op {
        0 => (a != 0 && b == c) as i32,           // active run
        1 => (a != 0 && b != 0 && c == 0) as i32, // start refresh / accept supplemental
        2 => (a == 200) as i32,
        3 => (a > 0) as i32,
        4 => (a == 0 || b != 0) as i32, // load selected network or unfiltered
        5 => (a != 0 && b >= c) as i32, // retry due
        6 => (a == 0) as i32,           // remember empty result
        7 => (a < 4) as i32,
        8 => (a < b) as i32,                         // EIDA failed-until backoff
        9 => (a >= b) as i32,                        // SeedLink INFO enough stations
        10 => (a >= 520 && b == 0 && c == 0) as i32, // complete packet and still accepting
        // EIDA failed-until backoff
        // concurrent network loads
        11 => (a == 0 || i128::from(b) - i128::from(c) > 180_000_000) as i32, // cached discovery stale
        12 => (a > 0 || b != 0) as i32, // discovery successful or list complete
        13 => (a != 0 && b != 0) as i32, // official /streams supported for source
        14 => {
            if a != 0 {
                2
            } else if b != 0 {
                1
            } else {
                0
            }
        } // INFO complete or limit
        _ => -1,
    }
}

// Mode 0 constructs logical query parameters from already-decoded URI keys.
// Mode 1 decodes the complete catalogue. Rust owns returned memory until free.
#[no_mangle]
pub unsafe extern "C" fn rq_fdsn_station_api_v1(
    mode: i32,
    input: *const u8,
    len: usize,
    clock: Clock,
    out_len: *mut usize,
) -> *mut u8 {
    if input.is_null() || out_len.is_null() {
        return ptr::null_mut();
    }
    unsafe { *out_len = 0 };
    let Ok(text) = std::str::from_utf8(unsafe { slice::from_raw_parts(input, len) }) else {
        return ptr::null_mut();
    };
    let result = match mode {
        1 => Value::Array(decode(text, clock)),
        0 => {
            let Ok(Value::Array(args)) = serde_json::from_str(text) else {
                return ptr::null_mut();
            };
            let [Value::Array(base), Value::Array(overrides), Value::String(now)] = args.as_slice()
            else {
                return ptr::null_mut();
            };
            let mut entries: Vec<Value> = Vec::new();
            for entry in base
                .iter()
                .cloned()
                .chain([
                    json!(["level", "station"]),
                    json!(["format", "text"]),
                    json!(["nodata", "204"]),
                    json!(["endafter", now]),
                ])
                .chain(overrides.iter().cloned())
            {
                let (Some(key), Some(_)) = (
                    entry.get(0).and_then(Value::as_str),
                    entry.get(1).and_then(Value::as_str),
                ) else {
                    return ptr::null_mut();
                };
                if let Some(i) = entries.iter().position(|e| e[0].as_str() == Some(key)) {
                    entries[i] = entry;
                } else {
                    entries.push(entry);
                }
            }
            Value::Array(entries)
        }
        3 => {
            let Ok(Value::Array(args)) = serde_json::from_str(text) else {
                return ptr::null_mut();
            };
            let [Value::String(body), Value::String(network), selected] = args.as_slice() else {
                return ptr::null_mut();
            };
            Value::Array(decode_channels(body, network, selected.as_array(), clock))
        }
        4 => {
            let Ok(Value::Array(args)) = serde_json::from_str(text) else {
                return ptr::null_mut();
            };
            let [Value::Array(rows), at] = args.as_slice() else {
                return ptr::null_mut();
            };
            let Some(at) = at.as_i64() else {
                return ptr::null_mut();
            };
            json!([choose_channel_epoch(rows, at)])
        }
        5 => {
            let Ok(Value::Array(args)) = serde_json::from_str(text) else {
                return ptr::null_mut();
            };
            let [Value::String(network), Value::String(after)] = args.as_slice() else {
                return ptr::null_mut();
            };
            json!([
                ["network", network],
                ["channel", "HN?,HL?,HH?,BH?,EH?,SH?"],
                ["level", "channel"],
                ["format", "text"],
                ["nodata", "204"],
                ["endafter", after]
            ])
        }
        6 => {
            let Ok(Value::Array(args)) = serde_json::from_str(text) else {
                return ptr::null_mut();
            };
            let [Value::String(route), Value::String(base)] = args.as_slice() else {
                return ptr::null_mut();
            };
            json!([route != base && !(route == "geofon.gfz.de" && base == "geofon.gfz-potsdam.de")])
        }
        7 => {
            let Ok(Value::Array(args)) = serde_json::from_str(text) else {
                return ptr::null_mut();
            };
            let [before, after] = args.as_slice() else {
                return ptr::null_mut();
            };
            let sorted_set = |v: &Value| {
                v.as_array().map(|items| {
                    let mut items: Vec<_> = items
                        .iter()
                        .filter_map(Value::as_str)
                        .map(str::to_owned)
                        .collect();
                    items.sort_unstable();
                    items.dedup();
                    items
                })
            };
            json!([sorted_set(before) != sorted_set(after)])
        }
        8 => {
            let Ok(Value::Array(args)) = serde_json::from_str(text) else {
                return ptr::null_mut();
            };
            let [Value::String(network)] = args.as_slice() else {
                return ptr::null_mut();
            };
            json!([
                ["service", "station"],
                ["network", network],
                ["format", "get"]
            ])
        }
        9 => {
            let Ok(Value::Array(rows)) = serde_json::from_str(text) else {
                return ptr::null_mut();
            };
            let mut seen = std::collections::HashSet::new();
            let mut result = Vec::new();
            for (index, row) in rows.iter().enumerate() {
                let Some(
                    [Value::String(scheme), Value::String(host), Value::String(user_info), Value::String(path), Value::String(normalized)],
                ) = row.as_array().map(Vec::as_slice)
                else {
                    continue;
                };
                if matches!(scheme.as_str(), "https" | "http")
                    && !host.is_empty()
                    && user_info.is_empty()
                    && path.ends_with("/fdsnws/station/1/query")
                    && seen.insert(normalized)
                {
                    result.push(json!(index));
                }
            }
            Value::Array(result)
        }
        10 => {
            let Ok(Value::Array(args)) = serde_json::from_str(text) else {
                return ptr::null_mut();
            };
            let [Value::String(body), now, limit] = args.as_slice() else {
                return ptr::null_mut();
            };
            let (Some(now), Some(limit)) = (now.as_i64(), limit.as_i64()) else {
                return ptr::null_mut();
            };
            Value::Array(stream_catalog(
                body,
                now,
                usize::try_from(limit).unwrap_or(0),
                clock,
            ))
        }
        11 => {
            let Ok(Value::Array(packet)) = serde_json::from_str(text) else {
                return ptr::null_mut();
            };
            info_packet(&packet)
        }
        12 => {
            let Ok(Value::Array(args)) = serde_json::from_str(text) else {
                return ptr::null_mut();
            };
            let [Value::String(channel), Value::String(typ), Value::String(time), now] =
                args.as_slice()
            else {
                return ptr::null_mut();
            };
            let Some(now) = now.as_i64() else {
                return ptr::null_mut();
            };
            info_channel(channel, typ, time, now, clock)
        }
        13 => {
            let Ok(Value::Array(args)) = serde_json::from_str(text) else {
                return ptr::null_mut();
            };
            let [network, station, Value::Array(channels), Value::Bool(duplicate)] =
                args.as_slice()
            else {
                return ptr::null_mut();
            };
            if *duplicate
                || network.as_str().map_or(true, str::is_empty)
                || station.as_str().map_or(true, str::is_empty)
            {
                json!([null])
            } else {
                info_selector(channels, clock)
            }
        }
        14 => {
            let Ok(Value::Array(args)) = serde_json::from_str(text) else {
                return ptr::null_mut();
            };
            let [Value::Array(groups), Value::Array(active), limit] = args.as_slice() else {
                return ptr::null_mut();
            };
            let Some(limit) = limit.as_i64() else {
                return ptr::null_mut();
            };
            json!(discovery_select(
                groups,
                active,
                usize::try_from(limit).unwrap_or(0)
            ))
        }
        15 => {
            let Ok(Value::Array(rows)) = serde_json::from_str(text) else {
                return ptr::null_mut();
            };
            json!(discovery_merge(&rows))
        }
        16 => {
            let Ok(Value::Array(args)) = serde_json::from_str(text) else {
                return ptr::null_mut();
            };
            let [Value::Array(enabled), Value::Array(pending)] = args.as_slice() else {
                return ptr::null_mut();
            };
            let regional_pending = pending
                .iter()
                .any(|name| name.as_str() != Some("EarthScope"));
            json!(enabled
                .iter()
                .filter(|name| !pending.contains(name)
                    && (name.as_str() != Some("EarthScope") || !regional_pending))
                .collect::<Vec<_>>())
        }
        17 => {
            let Ok(Value::Array(rows)) = serde_json::from_str(text) else {
                return ptr::null_mut();
            };
            let mut positions = HashMap::new();
            let mut groups: Vec<(String, Vec<usize>)> = vec![];
            for (i, row) in rows.iter().enumerate() {
                let (Some(host), Some(port)) = (row[0].as_str(), row[1].as_i64()) else {
                    return ptr::null_mut();
                };
                let key = format!("{host}:{port}");
                let idx = *positions.entry(key.clone()).or_insert_with(|| {
                    groups.push((key, vec![]));
                    groups.len() - 1
                });
                groups[idx].1.push(i);
            }
            json!(groups)
        }
        18 => {
            let Ok(Value::Array(rows)) = serde_json::from_str(text) else {
                return ptr::null_mut();
            };
            let incomplete = rows.iter().any(|s| s.as_bool() != Some(true));
            json!([if incomplete { 1 } else { 15 }])
        }
        19 => {
            let Ok(Value::Array(args)) = serde_json::from_str(text) else {
                return ptr::null_mut();
            };
            let [Value::Array(wanted), Value::Array(existing), Value::Bool(port), Value::Bool(secure)] =
                args.as_slice()
            else {
                return ptr::null_mut();
            };
            let same = *port
                && *secure
                && wanted
                    .iter()
                    .filter_map(Value::as_str)
                    .collect::<std::collections::HashSet<_>>()
                    == existing
                        .iter()
                        .filter_map(Value::as_str)
                        .collect::<std::collections::HashSet<_>>();
            json!([same])
        }
        _ => return ptr::null_mut(),
    };
    let Ok(data) = serde_json::to_vec(&result) else {
        return ptr::null_mut();
    };
    unsafe { *out_len = data.len() };
    Box::into_raw(data.into_boxed_slice()) as *mut u8
}

#[no_mangle]
pub unsafe extern "C" fn rq_fdsn_station_free_v1(data: *mut u8, len: usize) {
    if !data.is_null() {
        drop(unsafe { Box::from_raw(ptr::slice_from_raw_parts_mut(data, len)) });
    }
}
