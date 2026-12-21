use crate::unified_event_policy::{b, n, s};
use serde_json::Value;
use std::collections::HashMap;

include!(concat!(env!("OUT_DIR"), "/jma_voice_locations.rs"));

pub(super) fn trim_dart(text: &str) -> &str {
    text.trim_matches(|c: char| c.is_whitespace() || c == '\u{feff}')
}

fn translated(part: &str) -> Option<&'static str> {
    let part = trim_dart(part);
    JMA_VOICE_LOCATIONS
        .binary_search_by(|(ja, _)| ja.cmp(&part))
        .ok()
        .map(|index| JMA_VOICE_LOCATIONS[index].1)
}

fn location(official: &str) -> String {
    let official = trim_dart(official);
    if matches!(official, "" | "-" | "--") {
        return "震源待定".into();
    }
    if let Some(exact) = translated(official) {
        return exact.into();
    }
    let mut output = String::new();
    let mut start = 0;
    for (index, character) in official.char_indices() {
        if matches!(character, '、' | ',' | '，' | '／' | '/' | '\n') {
            let part = &official[start..index];
            output.push_str(translated(part).unwrap_or(part));
            output.push(character);
            start = index + character.len_utf8();
        }
    }
    let tail = &official[start..];
    output.push_str(translated(tail).unwrap_or(tail));
    output
}

fn reading(value: &str) -> &str {
    match value {
        "5-" | "5弱" => "5弱",
        "5+" | "5強" | "5强" => "5强",
        "6-" | "6弱" => "6弱",
        "6+" | "6強" | "6强" => "6强",
        "I" | "Ⅰ" => "1",
        "II" | "Ⅱ" => "2",
        "III" | "Ⅲ" => "3",
        "IV" | "Ⅳ" => "4",
        "V" | "Ⅴ" => "5",
        "VI" | "Ⅵ" => "6",
        "VII" | "Ⅶ" => "7",
        "VIII" | "Ⅷ" => "8",
        "IX" | "Ⅸ" => "9",
        "X" | "Ⅹ" => "10",
        "XI" | "Ⅺ" => "11",
        "XII" | "Ⅻ" => "12",
        _ => value,
    }
}

fn report_text(raw: &str) -> String {
    if let Some(start) = raw.find(|ch: char| ch.is_ascii_digit()) {
        let digits = &raw[start..];
        let end = digits
            .find(|ch: char| !ch.is_ascii_digit())
            .unwrap_or(digits.len());
        return format!("第{}报", &digits[..end]);
    }
    if raw.contains("最终") || raw.contains("Final") {
        "最终报".into()
    } else {
        String::new()
    }
}

fn fixed_tenth(value: f64) -> String {
    if value.is_nan() {
        return "NaN".into();
    }
    if value.is_infinite() {
        return "Infinity".into(); // negative magnitudes are omitted
    }
    if value >= 1e21 {
        let repr = format!("{value:e}");
        return repr.replacen('e', "e+", 1);
    }
    // Round the exact IEEE-754 value, ties away from zero (Dart).
    let bits = value.to_bits();
    let ex = ((bits >> 52) & 0x7ff) as i32;
    let frac = bits & ((1 << 52) - 1);
    let mantissa = if ex == 0 { frac } else { frac | (1 << 52) };
    let times_ten = (mantissa as u128) * 10;
    let exponent = ex.max(1) - 1023 - 52;
    let rounded = if exponent >= 0 {
        times_ten << exponent
    } else if exponent <= -64 {
        0
    } else {
        let shift = -exponent;
        (times_ten + (1u128 << (shift - 1))) >> shift
    };
    format!("{}.{}", rounded / 10, rounded % 10)
}

fn magnitude(fields: &Value) -> String {
    let mag = match fields["magnitude"].as_str() {
        Some("Infinity") => f64::INFINITY,
        Some("-Infinity") => f64::NEG_INFINITY,
        _ => n(fields, "magnitude"),
    };
    if mag <= 0.0 {
        String::new()
    } else {
        format!("震级{}", fixed_tenth(mag))
    }
}

pub(super) fn sasmex_body(event: &Value, fields: &Value, is_warn: bool) -> String {
    // Keep exactly the old source token and its distinct alert/detection types.
    const SOURCE: &str = "sasmex";
    if b(event, "isCanceled") {
        return format!("{SOURCE}，紧急地震速报已取消。");
    }
    let loc = trim_dart(s(fields, "hypocenter"));
    let loc = if matches!(loc, "" | "-" | "--") {
        "震源待定"
    } else {
        loc
    };
    let headline = if is_warn {
        "地震警报"
    } else {
        "地震检出"
    };
    let mag = magnitude(fields);
    let maximum = trim_dart(s(fields, "maxIntensity"));
    let intensity = if matches!(maximum, "" | "-" | "--") {
        String::new()
    } else {
        let scale = if b(fields, "useShindo") {
            "震度"
        } else {
            "烈度"
        };
        format!("预计最大{scale}{}", reading(maximum))
    };
    let report = report_text(s(event, "reportNumText"));
    let final_report = if b(event, "isFinal") && !report.contains("最终") {
        "最终报"
    } else {
        ""
    };
    sentence(&[headline, loc, &mag, &intensity]) + &sentence(&[SOURCE, &report, final_report])
}

fn sentence(parts: &[&str]) -> String {
    let words: Vec<&str> = parts
        .iter()
        .map(|word| trim_dart(word.trim_end_matches(['。', '，', ',', '.'])))
        .filter(|word| !word.is_empty())
        .collect();
    format!("{}。", words.join("，"))
}

pub(super) fn jma_body(event: &Value, fields: &Value, is_warn: bool) -> Result<String, String> {
    if b(event, "isCanceled") {
        return Ok("日本气象厅，紧急地震速报已取消。".into());
    }
    if !b(fields, "useShindo") {
        return Err("Missing JMA EEW shindo scale".into());
    }
    let headline = if is_warn {
        "紧急地震警报"
    } else {
        "紧急地震速报"
    };
    let location = location(s(fields, "hypocenter"));
    let mag = magnitude(fields);
    let maximum = trim_dart(s(fields, "maxIntensity"));
    let intensity = if matches!(maximum, "" | "-" | "--") {
        String::new()
    } else {
        format!("预计最大震度{}", reading(maximum))
    };
    let report = report_text(s(event, "reportNumText"));
    let final_report = if b(event, "isFinal") && !report.contains("最终") {
        "最终报"
    } else {
        ""
    };
    Ok(sentence(&[headline, &location, &mag, &intensity])
        + &sentence(&["日本气象厅", &report, final_report]))
}

fn unknown_jma_location(name: &str) -> bool {
    matches!(
        trim_dart(name).to_lowercase().as_str(),
        "" | "-"
            | "--"
            | "不明"
            | "不詳"
            | "調査中"
            | "调查中"
            | "震源調査中"
            | "震源调查中"
            | "震源待定"
            | "unknown"
    )
}

fn jma_information_title(title: &str) -> &'static str {
    match trim_dart(title) {
        "震度速報" | "震度速报" => "震度速报",
        "震源に関する情報" => "震源信息",
        "震度・震源に関する情報" | "震源・震度に関する情報" => "震源震度信息",
        "各地の震度に関する情報" | "各地の震度情報" => "各地震度信息",
        "遠地地震に関する情報" | "遠地地震情報" => "远地地震信息",
        "遠地噴火に関する情報" => "远地火山喷发信息",
        _ => "地震信息",
    }
}

fn jma_observation_bulletin(title: &str) -> bool {
    matches!(
        trim_dart(title),
        "震度速報" | "震度速报" | "各地の震度に関する情報" | "各地の震度情報"
    )
}

fn jma_hypocenter_intensity_bulletin(title: &str) -> bool {
    matches!(
        trim_dart(title),
        "震源・震度に関する情報" | "震度・震源に関する情報"
    )
}

/// Legacy JMA report wording: hide `第N報`, keep only a parenthesized status.
fn jma_parenthesized_status(text: &str) -> Option<String> {
    let mut rest = text;
    while let Some(open) = rest.find('（') {
        let after = &rest[open + '（'.len_utf8()..];
        if let Some(close) = after.find('）') {
            if close > 0 {
                return Some(trim_dart(&after[..close]).to_string());
            }
        }
        rest = after;
    }
    None
}

fn info_report_text(report: &str, title: &str, hide_serial: bool) -> String {
    let text = trim_dart(report).replace('報', "报");
    if text.is_empty() {
        for status in ["正式测定", "自动测定", "已核实", "待核实"] {
            if title.contains(status) {
                return status.to_string();
            }
        }
        return String::new();
    }
    if hide_serial && text.starts_with('第') {
        let tail = &text['第'.len_utf8()..];
        let digits = tail
            .find(|ch: char| !ch.is_ascii_digit())
            .unwrap_or(tail.len());
        if digits > 0 && tail[digits..].starts_with('报') {
            return jma_parenthesized_status(&text).unwrap_or_default();
        }
    }
    text
}

fn json_scalar_text(value: Option<&Value>) -> String {
    match value {
        None | Some(Value::Null) => String::new(),
        Some(Value::String(text)) => text.clone(),
        Some(Value::Number(number)) => {
            if let Some(integer) = number.as_i64() {
                integer.to_string()
            } else if let Some(unsigned) = number.as_u64() {
                unsigned.to_string()
            } else {
                let float = number.as_f64().unwrap_or(f64::NAN);
                let mut text = format!("{float}");
                if !text.contains(['.', 'e', 'E']) {
                    text.push_str(".0");
                }
                text
            }
        }
        Some(Value::Bool(flag)) => flag.to_string(),
        Some(_) => String::new(),
    }
}

fn jma_observed_areas(encoded: &str, maximum: &str) -> (String, bool) {
    const LEVELS: [&str; 10] = ["0", "1", "2", "3", "4", "5弱", "5强", "6弱", "6强", "7"];
    let encoded = trim_dart(encoded);
    if encoded.is_empty() {
        return (String::new(), false);
    }
    let Ok(decoded) = serde_json::from_str::<Value>(encoded) else {
        return (String::new(), false);
    };
    let Some(items) = decoded.as_array() else {
        return (String::new(), false);
    };
    let mut areas: Vec<(String, i32, usize)> = Vec::new();
    let mut lookup: HashMap<String, usize> = HashMap::new();
    for item in items {
        let Some(object) = item.as_object() else {
            continue;
        };
        let Some(Value::String(name)) = object.get("name") else {
            continue;
        };
        if unknown_jma_location(name) {
            continue;
        }
        let raw_intensity = json_scalar_text(object.get("intensity"));
        let intensity = reading(trim_dart(&raw_intensity));
        let rank = LEVELS
            .iter()
            .position(|level| *level == intensity)
            .map(|index| index as i32)
            .unwrap_or(-1);
        let key = trim_dart(name).to_string();
        if let Some(&position) = lookup.get(&key) {
            if rank > areas[position].1 {
                areas[position].1 = rank;
            }
        } else {
            let order = areas.len();
            lookup.insert(key.clone(), order);
            areas.push((key, rank, order));
        }
    }
    areas.sort_by(|a, b| b.1.cmp(&a.1).then(a.2.cmp(&b.2)));
    let mut groups: Vec<(i32, Vec<String>)> = Vec::new();
    for (key, rank, _) in &areas {
        let name = location(key);
        if let Some((_, names)) = groups.iter_mut().find(|(group_rank, _)| group_rank == rank) {
            names.push(name);
        } else {
            groups.push((*rank, vec![name]));
        }
    }
    let phrases: Vec<String> = groups
        .iter()
        .map(|(rank, names)| {
            let joined = names.join("、");
            if *rank < 0 {
                format!("震度尚未明确的报告地区：{joined}")
            } else {
                format!("观测到震度{}的地区：{joined}", LEVELS[*rank as usize])
            }
        })
        .collect();
    let maximum_rank = LEVELS
        .iter()
        .position(|level| *level == reading(trim_dart(maximum)))
        .map(|index| index as i32)
        .unwrap_or(-1);
    let includes_maximum =
        maximum_rank >= 0 && groups.iter().any(|(rank, _)| *rank == maximum_rank);
    (phrases.join("。"), includes_maximum)
}

fn request_number(request: &Value, key: &str) -> f64 {
    match request.get(key).and_then(Value::as_str) {
        Some("Infinity") => f64::INFINITY,
        Some("-Infinity") => f64::NEG_INFINITY,
        Some("NaN") => f64::NAN,
        _ => n(request, key),
    }
}

/// Android ordinary JMA information wording: first/update titles, report
/// status, observation areas, JMA place readings and source label. Every JMA
/// information class stays eligible, unlike the Windows contract.
pub(super) fn jma_information_body(request: &Value) -> Result<String, String> {
    let source = s(request, "source");
    if !matches!(source, "jmaEqlist" | "jmaLpgm") {
        return Err("Unsupported JMA ordinary information source".into());
    }
    let first = request["first"]
        .as_bool()
        .ok_or("Missing information phase")?;
    if let Some(volcano) = request.get("volcano").filter(|value| !value.is_null()) {
        let action = if b(request, "isCanceled") {
            "已取消"
        } else if first {
            "发布"
        } else {
            "更新"
        };
        return Ok(format!(
            "日本气象厅，{action}火山情报。{}。",
            s(volcano, "displayLocation")
        ));
    }
    let source_label = if source == "jmaEqlist" {
        "日本气象厅"
    } else {
        source
    };
    let title_text = s(request, "title");
    if b(request, "isCanceled") {
        return Ok(format!("{source_label}，地震信息已取消。"));
    }
    let title = if b(request, "isJmaLpgm") {
        "长周期地震动情报"
    } else if title_text.contains("矩心矩张量") {
        "震源机制解"
    } else if source == "jmaEqlist" {
        jma_information_title(title_text)
    } else {
        "地震信息"
    };
    let report = info_report_text(s(request, "report"), title_text, source == "jmaEqlist");
    let observation_bulletin = source == "jmaEqlist" && jma_observation_bulletin(title_text);
    let intensity_areas = source == "jmaEqlist"
        && (observation_bulletin || jma_hypocenter_intensity_bulletin(title_text));
    let hypocenter = s(request, "hypocenter");
    let observation_location = source == "jmaEqlist" && unknown_jma_location(hypocenter);
    let (observed, includes_maximum) = if observation_location || intensity_areas {
        jma_observed_areas(s(request, "warnArea"), s(request, "maxIntensity"))
    } else {
        (String::new(), false)
    };
    let spot = if observation_location {
        observed.clone()
    } else if source == "jmaEqlist" {
        location(hypocenter)
    } else {
        let fallback = trim_dart(hypocenter);
        if matches!(fallback, "" | "-" | "--") {
            "震源待定".to_string()
        } else {
            fallback.to_string()
        }
    };
    let mag = magnitude(request);
    let depth = request_number(request, "depth");
    let depth_text = if (observation_bulletin && depth == 0.0) || !depth.is_finite() || depth < 0.0
    {
        String::new()
    } else {
        format!("深度{}公里", depth.round() as i64)
    };
    let maximum = trim_dart(s(request, "maxIntensity"));
    let intensity = if matches!(maximum, "" | "-" | "--") {
        String::new()
    } else {
        let scale = if b(request, "useShindo") {
            "震度"
        } else {
            "烈度"
        };
        format!("最大{scale}{}", reading(maximum))
    };
    let headline = if first {
        title.to_string()
    } else {
        format!("{title}更新")
    };
    let intensity_part = if !intensity.is_empty() && !(observation_location && includes_maximum) {
        intensity.as_str()
    } else {
        ""
    };
    let mut result = sentence(&[&headline, &spot, &mag, intensity_part, &depth_text]);
    if !observation_location && !observed.is_empty() {
        result += &sentence(&[&observed]);
    }
    result += &sentence(&[source_label, &report]);
    Ok(result)
}

/// Android LPGM information wording for the two supported entries:
/// `jmaEqlist` carrying `isJmaLpgm` and the standalone `jmaLpgm` source.
/// Reuses the same legacy wording rules as ordinary JMA information; the
/// source label, report serial visibility and place reading follow the source.
pub(super) fn jma_lpgm_body(request: &Value) -> Result<String, String> {
    let source = s(request, "source");
    let supported = source == "jmaLpgm" || (source == "jmaEqlist" && b(request, "isJmaLpgm"));
    if !supported {
        return Err("Unsupported JMA LPGM information source".into());
    }
    if request.get("volcano").is_some_and(|value| !value.is_null())
        || s(request, "title").contains("遠地噴火")
    {
        return Err("Unsupported JMA LPGM information class".into());
    }
    jma_information_body(request)
}

/// Android JMA distant-eruption information (`遠地噴火`) from `jmaEqlist`.
/// Reuses the legacy JMA information wording while rejecting the adjacent
/// local-volcano, LPGM, non-`jmaEqlist` and non-eruption classes.
pub(super) fn jma_far_eruption_body(request: &Value) -> Result<String, String> {
    if s(request, "source") != "jmaEqlist" {
        return Err("Unsupported JMA far eruption information source".into());
    }
    if !s(request, "title").contains("遠地噴火") {
        return Err("Unsupported JMA far eruption information class".into());
    }
    if b(request, "isJmaLpgm") || request.get("volcano").is_some_and(|value| !value.is_null()) {
        return Err("Unsupported JMA far eruption information class".into());
    }
    jma_information_body(request)
}

fn fallback_location(value: &str) -> String {
    let trimmed = trim_dart(value);
    if matches!(trimmed, "" | "-" | "--") {
        "震源待定".into()
    } else {
        trimmed.to_string()
    }
}

fn catalog_source_label(source: &str) -> Option<&'static str> {
    Some(match source {
        "whews_bmkg" => "印度尼西亚气象气候与地球物理局",
        "whews_geonet" => "新西兰地球科学局",
        "whews_tmd" => "泰国气象局",
        "whews_ingv" => "意大利国家地球物理与火山学研究所",
        "whews_nrcan" => "加拿大自然资源部",
        "whews_mmd" => "马来西亚气象局",
        "whews_phivolcs" => "菲律宾火山与地震研究所",
        "whews_sgc" => "哥伦比亚地质局",
        "whews_ga" => "澳大利亚地质局",
        "whews_cenais" => "古巴国家地震研究中心",
        "whews_gsras" => "俄罗斯地球物理局",
        "whews_bgs" => "英国地质调查局",
        "whews_ipma" => "葡萄牙气象局",
        "whews_ssn" => "墨西哥国家地震局",
        "whews_afad" => "土耳其灾害与应急管理局",
        "whews_sed" => "瑞士地震服务中心",
        "whews_noa" => "希腊国家天文台",
        "whews_scsn" => "南加州地震台网",
        "whews_iag" => "蒙古地球物理与天文研究所",
        "whews_igp" => "秘鲁地球物理研究所",
        "whews_nepal" => "尼泊尔地震信息",
        "whews_funvisis" => "委内瑞拉地震研究基金会 (FUNVISIS)",
        "ipgp" => "巴黎地球物理研究所",
        "infp" => "罗马尼亚国家地球物理研究所",
        "isc" => "国际地震中心",
        "knmi" => "荷兰皇家气象研究所",
        "ncedc" => "北加州地震数据中心",
        "lmu" => "慕尼黑大学地震服务",
        "koeri" => "坎迪利天文台地震研究所",
        "csn" => "智利国家地震中心",
        "igepn" => "厄瓜多尔地球物理研究所",
        "earlyEst" => "INGV Early-est 快速定位",
        _ => return None,
    })
}

fn unadapted_source_label(source: &str) -> String {
    let is_unadapted = source.starts_with("unadapted_")
        || (source.starts_with("whews_") && catalog_source_label(source).is_none());
    if !is_unadapted {
        return if source.is_empty() {
            "地震信息源".into()
        } else {
            source.to_string()
        };
    }
    if let Some(rest) = source.strip_prefix("unadapted_") {
        let rest = trim_dart(rest);
        return if rest.is_empty() {
            "地震信息源".into()
        } else {
            rest.to_string()
        };
    }
    if let Some(rest) = source.strip_prefix("whews_") {
        let rest = trim_dart(rest);
        return if rest.is_empty() {
            "地震信息源".into()
        } else {
            rest.to_string()
        };
    }
    if source.is_empty() {
        "地震信息源".into()
    } else {
        source.to_string()
    }
}

/// Legacy `AlertVoiceHelper._sourceLabel`: unified catalog display names
/// first, then the explicit legacy switch, then the unadapted fallback.
pub(super) fn source_label(source: &str) -> String {
    if let Some(label) = catalog_source_label(source) {
        return label.into();
    }
    let label = match source {
        "jmaEew" | "jmaEqlist" => Some("日本气象厅"),
        "cwaEew" | "cwaEqlist" => Some("中央气象署"),
        "ceaEew" => Some("中国地震预警网"),
        "scEew" => Some("四川省地震局"),
        "fjEew" => Some("福建省地震局"),
        "cqEew" => Some("重庆市地震局"),
        "kmaEew" | "kmaEqlist" => Some("韩国气象厅"),
        "cencEqlist" | "nowQuakeCencIr" => Some("中国地震台网"),
        "usgsEqlist" => Some("美国地质调查局"),
        "sa" => Some("美国ShakeAlert地震预警"),
        "globalQuake" | "globalQuakeEew" => Some("GlobalQuake"),
        "fssnEqlist" | "fssnCmt" => Some("FSSN"),
        "emscEqlist" | "emsc" => Some("欧洲地中海地震中心"),
        "hko" => Some("香港天文台"),
        "bcsf" => Some("法国中央地震研究所"),
        "gfz" => Some("德国地学研究中心"),
        "usp" => Some("巴西圣保罗大学"),
        "ningxia" => Some("宁夏自治区地震局"),
        "guangxi" => Some("广西壮族自治区地震局"),
        "shanxi" => Some("山西省地震局"),
        "beijing" => Some("北京市地震局"),
        "yunnan" => Some("云南省地震局"),
        "geonet" => Some("新西兰地球科学局"),
        _ => None,
    };
    match label {
        Some(label) => label.into(),
        None => unadapted_source_label(source),
    }
}

/// Android `_generateInfoText` wording for every source outside the dedicated
/// JMA ordinary/LPGM/far-eruption contracts. Local volcanoes keep the shared
/// legacy volcano sentence for any source.
pub(super) fn android_information_body(request: &Value) -> Result<String, String> {
    let first = request["first"]
        .as_bool()
        .ok_or("Missing information phase")?;
    if let Some(volcano) = request.get("volcano").filter(|value| !value.is_null()) {
        let action = if b(request, "isCanceled") {
            "已取消"
        } else if first {
            "发布"
        } else {
            "更新"
        };
        return Ok(format!(
            "日本气象厅，{action}火山情报。{}。",
            s(volcano, "displayLocation")
        ));
    }
    let source = s(request, "source");
    if matches!(source, "jmaEqlist" | "jmaLpgm") {
        return jma_information_body(request);
    }
    let label = source_label(source);
    if b(request, "isCanceled") {
        return Ok(format!("{label}，地震信息已取消。"));
    }
    let title_text = s(request, "title");
    let title = if b(request, "isJmaLpgm") {
        "长周期地震动情报"
    } else if title_text.contains("矩心矩张量") {
        "震源机制解"
    } else if source == "nowQuakeCencIr" {
        "烈度速报"
    } else {
        "地震信息"
    };
    let report = info_report_text(s(request, "report"), title_text, false);
    let spot = fallback_location(s(request, "hypocenter"));
    let mag = magnitude(request);
    let depth = request_number(request, "depth");
    let depth_text = if !depth.is_finite() || depth < 0.0 {
        String::new()
    } else {
        format!("深度{}公里", depth.round() as i64)
    };
    let maximum = trim_dart(s(request, "maxIntensity"));
    let intensity = if matches!(maximum, "" | "-" | "--") {
        String::new()
    } else {
        let scale = if b(request, "useShindo") {
            "震度"
        } else {
            "烈度"
        };
        format!("最大{scale}{}", reading(maximum))
    };
    let headline = if first {
        title.to_string()
    } else {
        format!("{title}更新")
    };
    Ok(sentence(&[&headline, &spot, &mag, &intensity, &depth_text])
        + &sentence(&[&label, &report]))
}

/// Legacy `_generateEewText` wording for Android EEW reports. `phase` mirrors
/// the old caller's phase string; only the volcano branch depends on it.
pub(super) fn android_eew_body(
    request: &Value,
    fields: &Value,
    phase: &str,
) -> Result<String, String> {
    let event = &request["event"];
    let source = s(fields, "source");
    if let Some(volcano) = fields.get("volcano").filter(|value| !value.is_null()) {
        let action = if b(event, "isCanceled") {
            "已取消"
        } else if phase == "first" {
            "发布"
        } else {
            "更新"
        };
        return Ok(format!(
            "日本气象厅，{action}火山情报。{}。",
            s(volcano, "displayLocation")
        ));
    }
    let label = source_label(source);
    if b(event, "isCanceled") {
        return Ok(format!("{label}，紧急地震速报已取消。"));
    }
    let headline = if source == "jmaEew" {
        if b(fields, "isWarn") {
            "紧急地震警报"
        } else {
            "紧急地震速报"
        }
    } else if source == "sasmex" {
        if b(fields, "isWarn") {
            "地震警报"
        } else {
            "地震检出"
        }
    } else {
        "地震预警"
    };
    let raw_hypocenter = s(fields, "hypocenter");
    let spot = if source == "jmaEew" {
        location(raw_hypocenter)
    } else {
        fallback_location(raw_hypocenter)
    };
    let mag = magnitude(fields);
    let intensity_value = trim_dart(s(request, "intensity"));
    let intensity = if matches!(intensity_value, "" | "-" | "--") {
        String::new()
    } else {
        let scale = if b(fields, "useShindo") {
            "震度"
        } else {
            "烈度"
        };
        format!("预计最大{scale}{}", reading(intensity_value))
    };
    let report = report_text(s(event, "reportNumText"));
    let final_report = if b(event, "isFinal") && !report.contains("最终") {
        "最终报"
    } else {
        ""
    };
    Ok(sentence(&[headline, &spot, &mag, &intensity])
        + &sentence(&[&label, &report, final_report]))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn sasmex_keeps_source_token_detection_and_warning_without_jma_translation() {
        let fields = json!({"hypocenter":"Santa María Huazolotitlán, Oax.","maxIntensity":"-","magnitude":-1});
        assert_eq!(
            sasmex_body(&json!({}), &fields, false),
            "地震检出，Santa María Huazolotitlán, Oax。sasmex。"
        );
        assert_eq!(
            sasmex_body(
                &json!({"reportNumText":"第2报","isFinal":true}),
                &fields,
                true
            ),
            "地震警报，Santa María Huazolotitlán, Oax。sasmex，第2报，最终报。"
        );
        assert_eq!(
            sasmex_body(&json!({"isCanceled":true}), &fields, false),
            "sasmex，紧急地震速报已取消。"
        );
    }

    #[test]
    fn original_jma_words_from_fields_only() {
        let event = json!({"reportNumText":"第 03報","isFinal":true});
        let mut fields = json!({
            "useShindo":true,"maxIntensity":" 5強 ","magnitude":1.25,
            "hypocenter":"東京湾／不明かな、千葉県"
        });
        let first = jma_body(&event, &fields, true).unwrap();
        assert_eq!(first, "紧急地震警报，东京湾／不明かな、千叶县，震级1.3，预计最大震度5强。日本气象厅，第03报，最终报。");
        fields["hypocenter"] = json!("--");
        fields["maxIntensity"] = json!("0");
        fields["magnitude"] = json!(0);
        assert_eq!(
            jma_body(&json!({}), &fields, false).unwrap(),
            "紧急地震速报，震源待定，预计最大震度0。日本气象厅。"
        );
        assert_eq!(
            jma_body(&json!({"isCanceled":true}), &Value::Null, false).unwrap(),
            "日本气象厅，紧急地震速报已取消。"
        );
    }

    const AREAS: &str = r#"[{"name":"大分県中部","intensity":"3"},{"name":"宮崎県北部平野部","intensity":"5-"},{"name":"大分県中部","intensity":"4"},{"name":"不明","intensity":"7"},{"name":"熊本県熊本","intensity":"3"},{"name":"震源調査中","intensity":"6+"},{"name":"千葉県北東部","intensity":"3"}]"#;

    fn ordinary(
        source: &str,
        first: bool,
        report: &str,
        title: &str,
        max: &str,
        hypocenter: &str,
    ) -> Value {
        json!({
            "source": source, "title": title, "report": report,
            "hypocenter": hypocenter, "magnitude": 4.8, "depth": 30.0,
            "maxIntensity": max, "useShindo": true, "isJmaLpgm": false,
            "isCanceled": false, "first": first, "warnArea": AREAS,
        })
    }

    #[test]
    fn jma_information_body_matches_legacy_android_wording() {
        let title = "各地の震度に関する情報";
        let first =
            jma_information_body(&ordinary("jmaEqlist", true, "第1報", title, "4", "日向灘"))
                .unwrap();
        assert_eq!(
            first,
            "各地震度信息，日向滩，震级4.8，最大震度4，深度30公里。观测到震度5弱的地区：宫崎县北部平原部。观测到震度4的地区：大分县中部。观测到震度3的地区：熊本県熊本、千叶县北东部。日本气象厅。"
        );
        let update = jma_information_body(&ordinary(
            "jmaEqlist",
            false,
            "第2報",
            title,
            "5+",
            "日向灘",
        ))
        .unwrap();
        assert_eq!(
            update,
            "各地震度信息更新，日向滩，震级4.8，最大震度5强，深度30公里。观测到震度5弱的地区：宫崎县北部平原部。观测到震度4的地区：大分县中部。观测到震度3的地区：熊本県熊本、千叶县北东部。日本气象厅。"
        );

        let status = jma_information_body(&ordinary(
            "jmaEqlist",
            true,
            "第1報（取消）",
            title,
            "3",
            "日向灘",
        ))
        .unwrap();
        assert!(status.ends_with("日本气象厅，取消。"), "{status}");
        let plain =
            jma_information_body(&ordinary("jmaEqlist", true, "第3報", title, "3", "日向灘"))
                .unwrap();
        assert!(plain.ends_with("日本气象厅。"), "{plain}");
        let wrong_paren = jma_information_body(&ordinary(
            "jmaEqlist",
            true,
            "第1報（）?",
            title,
            "3",
            "日向灘",
        ))
        .unwrap();
        assert!(wrong_paren.ends_with("日本气象厅。"), "{wrong_paren}");

        let unknown =
            jma_information_body(&ordinary("jmaEqlist", true, "第1報", title, "3", "")).unwrap();
        assert_eq!(
            unknown,
            "各地震度信息，观测到震度5弱的地区：宫崎县北部平原部。观测到震度4的地区：大分县中部。观测到震度3的地区：熊本県熊本、千叶县北东部，震级4.8，深度30公里。日本气象厅。"
        );
        let unknown_max_5 =
            jma_information_body(&ordinary("jmaEqlist", true, "第1報", title, "5-", "")).unwrap();
        assert!(!unknown_max_5.contains("最大震度5弱"), "{unknown_max_5}");
        assert!(
            unknown_max_5.ends_with("震级4.8，深度30公里。日本气象厅。"),
            "{unknown_max_5}"
        );

        let mut lpgm = ordinary(
            "jmaEqlist",
            true,
            "第1報",
            "長周期地震動に関する情報",
            "3",
            "日向灘",
        );
        lpgm["isJmaLpgm"] = json!(true);
        assert_eq!(
            jma_information_body(&lpgm).unwrap(),
            "长周期地震动情报，日向滩，震级4.8，最大震度3，深度30公里。日本气象厅。"
        );
        let mut lpgm_source = ordinary(
            "jmaLpgm",
            true,
            "第1報",
            "長周期地震動に関する情報",
            "3",
            "日向灘",
        );
        lpgm_source["isJmaLpgm"] = json!(true);
        assert_eq!(
            jma_information_body(&lpgm_source).unwrap(),
            "长周期地震动情报，日向灘，震级4.8，最大震度3，深度30公里。jmaLpgm，第1报。"
        );
        let mut non_shindo = ordinary("jmaEqlist", true, "第1報", title, "IV", "日向灘");
        non_shindo["useShindo"] = json!(false);
        assert!(jma_information_body(&non_shindo)
            .unwrap()
            .contains("最大烈度4"));
        let far = ordinary(
            "jmaEqlist",
            true,
            "第1報",
            "遠地噴火に関する情報",
            "3",
            "日向灘",
        );
        assert_eq!(
            jma_information_body(&far).unwrap(),
            "远地火山喷发信息，日向滩，震级4.8，最大震度3，深度30公里。日本气象厅。"
        );
        let mut canceled = ordinary("jmaEqlist", true, "第2報", title, "3", "日向灘");
        canceled["isCanceled"] = json!(true);
        assert_eq!(
            jma_information_body(&canceled).unwrap(),
            "日本气象厅，地震信息已取消。"
        );
        let mut volcano = ordinary("jmaEqlist", true, "第1報", "日本气象厅火山情报", "", "桜島");
        volcano["volcano"] = json!({"displayLocation": "桜島"});
        assert_eq!(
            jma_information_body(&volcano).unwrap(),
            "日本气象厅，发布火山情报。桜島。"
        );
        volcano["first"] = json!(false);
        volcano["isCanceled"] = json!(true);
        assert_eq!(
            jma_information_body(&volcano).unwrap(),
            "日本气象厅，已取消火山情报。桜島。"
        );
        assert!(
            jma_information_body(&ordinary("usgsEqlist", true, "第1報", title, "3", "日向灘"))
                .is_err()
        );
    }

    #[test]
    fn jma_information_areas_status_and_unknown_groups_follow_legacy_rules() {
        let mut brief = ordinary("jmaEqlist", true, "第1報", "震度速報", "-", "日向灘");
        brief["depth"] = json!(0);
        brief["warnArea"] = json!(
            r#"[{"name":"大分県中部","intensity":"不明"},{"name":"","intensity":"4"},{"name":"千葉県北東部","intensity":4}]"#
        );
        assert_eq!(
            jma_information_body(&brief).unwrap(),
            "震度速报，日向滩，震级4.8。观测到震度4的地区：千叶县北东部。震度尚未明确的报告地区：大分县中部。日本气象厅。"
        );
        let mut status = ordinary("jmaEqlist", true, "", "震度速報 已核实", "3", "日向灘");
        status["warnArea"] = json!("not json");
        assert!(jma_information_body(&status)
            .unwrap()
            .ends_with("日本气象厅，已核实。"));
        let mut corrected = ordinary(
            "jmaEqlist",
            true,
            "第2報（訂正）",
            "各地の震度に関する情報",
            "3",
            "日向灘",
        );
        corrected["title"] = json!("震源・震度に関する情報");
        let body = jma_information_body(&corrected).unwrap();
        assert!(body.starts_with("震源震度信息，"), "{body}");
        assert!(body.ends_with("日本气象厅，訂正。"), "{body}");
        assert!(jma_information_body(&json!({"source":"jmaEqlist"})).is_err());
    }

    #[test]
    fn jma_far_eruption_body_reuses_legacy_wording_and_rejects_adjacent_classes() {
        let mut first = ordinary(
            "jmaEqlist",
            true,
            "第1報",
            "遠地噴火に関する情報",
            "3",
            "日向灘",
        );
        first["warnArea"] = json!("");
        assert_eq!(
            jma_far_eruption_body(&first).unwrap(),
            "远地火山喷发信息，日向滩，震级4.8，最大震度3，深度30公里。日本气象厅。"
        );
        let mut update = first.clone();
        update["first"] = json!(false);
        update["report"] = json!("第2報");
        update["maxIntensity"] = json!("4");
        assert_eq!(
            jma_far_eruption_body(&update).unwrap(),
            "远地火山喷发信息更新，日向滩，震级4.8，最大震度4，深度30公里。日本气象厅。"
        );
        let mut canceled = update.clone();
        canceled["isCanceled"] = json!(true);
        assert_eq!(
            jma_far_eruption_body(&canceled).unwrap(),
            "日本气象厅，地震信息已取消。"
        );
        let mut non_shindo = first.clone();
        non_shindo["useShindo"] = json!(false);
        non_shindo["maxIntensity"] = json!("IV");
        assert!(jma_far_eruption_body(&non_shindo)
            .unwrap()
            .contains("最大烈度4"));
        let mut non_exact = first.clone();
        non_exact["title"] = json!("遠地噴火");
        assert!(jma_far_eruption_body(&non_exact)
            .unwrap()
            .starts_with("地震信息，"));
        non_exact["title"] = json!("遠地地震に関する情報");
        assert!(jma_far_eruption_body(&non_exact).is_err());
        let mut bad = first.clone();
        bad["source"] = json!("usgsEqlist");
        assert!(jma_far_eruption_body(&bad).is_err());
        bad["source"] = json!("jmaLpgm");
        assert!(jma_far_eruption_body(&bad).is_err());
        bad["source"] = json!("jmaEqlist");
        bad["isJmaLpgm"] = json!(true);
        assert!(jma_far_eruption_body(&bad).is_err());
        bad["isJmaLpgm"] = json!(false);
        bad["volcano"] = json!({"displayLocation": "桜島"});
        assert!(jma_far_eruption_body(&bad).is_err());
        bad["volcano"] = Value::Null;
        bad["title"] = json!("日本气象厅火山情报");
        assert!(jma_far_eruption_body(&bad).is_err());
    }

    #[test]
    fn android_source_labels_and_information_wording_follow_legacy_helper() {
        assert_eq!(source_label("whews_bmkg"), "印度尼西亚气象气候与地球物理局");
        assert_eq!(source_label("whews_geonet"), "新西兰地球科学局");
        assert_eq!(source_label("earlyEst"), "INGV Early-est 快速定位");
        assert_eq!(source_label("jmaEew"), "日本气象厅");
        assert_eq!(source_label("jmaEqlist"), "日本气象厅");
        assert_eq!(source_label("nowQuakeCencIr"), "中国地震台网");
        assert_eq!(source_label("emsc"), "欧洲地中海地震中心");
        assert_eq!(source_label("geonet"), "新西兰地球科学局");
        assert_eq!(source_label("whews_customland"), "customland");
        assert_eq!(source_label("unadapted_customnet"), "customnet");
        assert_eq!(source_label("unadapted_ net "), "net");
        assert_eq!(source_label(""), "地震信息源");

        let base = |source: &str, first: bool| {
            json!({
                "source": source, "title": "", "report": "第1報",
                "hypocenter": "Somewhere", "magnitude": 4.2, "depth": 15.0,
                "maxIntensity": "4", "useShindo": true, "isJmaLpgm": false,
                "isCanceled": false, "warnArea": "", "first": first,
            })
        };
        assert_eq!(
            android_information_body(&base("usgsEqlist", true)).unwrap(),
            "地震信息，Somewhere，震级4.2，最大震度4，深度15公里。美国地质调查局，第1报。"
        );
        let mut cenc = base("cencEqlist", true);
        cenc["title"] = json!("正式测定");
        cenc["report"] = json!("");
        cenc["hypocenter"] = json!("四川阿坝州");
        cenc["maxIntensity"] = json!("5.5");
        cenc["useShindo"] = json!(false);
        assert_eq!(
            android_information_body(&cenc).unwrap(),
            "地震信息，四川阿坝州，震级4.2，最大烈度5.5，深度15公里。中国地震台网，正式测定。"
        );
        let mut update = base("cencEqlist", false);
        update["report"] = json!("第2報（取消）");
        assert_eq!(
            android_information_body(&update).unwrap(),
            "地震信息更新，Somewhere，震级4.2，最大震度4，深度15公里。中国地震台网，第2报（取消）。"
        );
        let mut canceled = base("cencEqlist", true);
        canceled["isCanceled"] = json!(true);
        assert_eq!(
            android_information_body(&canceled).unwrap(),
            "中国地震台网，地震信息已取消。"
        );
        let mut cmt_traditional = base("fssnCmt", true);
        cmt_traditional["title"] = json!("矩心矩張量解");
        assert!(android_information_body(&cmt_traditional)
            .unwrap()
            .starts_with("地震信息，"));
        let mut cmt = base("fssnCmt", false);
        cmt["title"] = json!("矩心矩张量解");
        assert!(android_information_body(&cmt)
            .unwrap()
            .starts_with("震源机制解更新，"));
        let mut intensity_report = base("nowQuakeCencIr", true);
        intensity_report["title"] = json!("正式测定");
        assert!(android_information_body(&intensity_report)
            .unwrap()
            .starts_with("烈度速报，"));
        let mut lpgm = base("cwaEqlist", true);
        lpgm["isJmaLpgm"] = json!(true);
        assert!(android_information_body(&lpgm)
            .unwrap()
            .starts_with("长周期地震动情报，"));
        let mut empty = base("gfz", true);
        empty["hypocenter"] = json!("--");
        empty["magnitude"] = json!(0);
        empty["depth"] = json!(-1);
        empty["maxIntensity"] = json!("-");
        assert_eq!(
            android_information_body(&empty).unwrap(),
            "地震信息，震源待定。德国地学研究中心，第1报。"
        );
        let mut volcano = base("p2p", true);
        volcano["volcano"] = json!({"displayLocation": "桜島"});
        assert_eq!(
            android_information_body(&volcano).unwrap(),
            "日本气象厅，发布火山情报。桜島。"
        );
        volcano["first"] = json!(false);
        assert_eq!(
            android_information_body(&volcano).unwrap(),
            "日本气象厅，更新火山情报。桜島。"
        );
        volcano["isCanceled"] = json!(true);
        assert_eq!(
            android_information_body(&volcano).unwrap(),
            "日本气象厅，已取消火山情报。桜島。"
        );
        let mut jma = base("jmaEqlist", true);
        jma["title"] = json!("震度速報");
        jma["hypocenter"] = json!("日向灘");
        jma["maxIntensity"] = json!("4");
        assert_eq!(
            android_information_body(&jma).unwrap(),
            jma_information_body(&jma).unwrap()
        );
        let mut missing = base("usgsEqlist", true);
        missing.as_object_mut().unwrap().remove("first");
        assert!(android_information_body(&missing).is_err());
    }

    #[test]
    fn android_eew_wording_matches_legacy_eew_helper() {
        let eew = |source: &str,
                   canceled: bool,
                   final_report: bool,
                   report: &str,
                   is_warn: bool,
                   hypocenter: &str,
                   magnitude: f64,
                   intensity: &str,
                   use_shindo: bool,
                   volcano: Option<&str>| {
            json!({
                "event": {
                    "isEew": true, "isCanceled": canceled, "isFinal": final_report,
                    "reportNumText": report, "warnArea": "", "$replaySessionId": null,
                },
                "intensity": intensity,
                "androidText": {
                    "source": source, "hypocenter": hypocenter,
                    "magnitude": magnitude, "maxIntensity": intensity,
                    "useShindo": use_shindo, "intensity": intensity,
                    "isWarn": is_warn,
                    "volcano": volcano.map(|loc| json!({"displayLocation": loc})),
                },
            })
        };
        let body = |request: &Value, phase: &str| {
            android_eew_body(request, &request["androidText"], phase).unwrap()
        };
        let jma = eew(
            "jmaEew",
            false,
            false,
            "第 03報",
            true,
            "日向灘／不明かな、千葉県",
            5.1,
            "5強",
            true,
            None,
        );
        assert_eq!(
            body(&jma, "first"),
            "紧急地震警报，日向滩／不明かな、千叶县，震级5.1，预计最大震度5强。日本气象厅，第03报。"
        );
        let bare = eew("jmaEew", false, true, "", false, "--", 0.0, "", true, None);
        assert_eq!(
            body(&bare, "first"),
            "紧急地震速报，震源待定。日本气象厅，最终报。"
        );
        let canceled = eew("jmaEew", true, false, "第5報", true, "日向灘", 6.0, "6弱", true, None);
        assert_eq!(body(&canceled, "cancel"), "日本气象厅，紧急地震速报已取消。");
        let sasmex = eew(
            "sasmex",
            false,
            true,
            "第2報",
            true,
            "Santa María Huazolotitlán, Oax.",
            5.6,
            "6",
            false,
            None,
        );
        assert_eq!(
            body(&sasmex, "update"),
            "地震警报，Santa María Huazolotitlán, Oax，震级5.6，预计最大烈度6。sasmex，第2报，最终报。"
        );
        let cwa = eew("cwaEew", false, false, "第1報", false, "花蓮縣", 5.0, "5-", false, None);
        assert_eq!(
            body(&cwa, "first"),
            "地震预警，花蓮縣，震级5.0，预计最大烈度5弱。中央气象署，第1报。"
        );
        let gq = eew("globalQuakeEew", false, true, "最终", false, "Japan", 4.8, "5", true, None);
        assert_eq!(
            body(&gq, "first"),
            "地震预警，Japan，震级4.8，预计最大震度5。GlobalQuake，最终报。"
        );
        let early = eew("earlyEst", false, false, "", false, "--", -1.0, "", false, None);
        assert_eq!(
            body(&early, "first"),
            "地震预警，震源待定。INGV Early-est 快速定位。"
        );
        let volcano = eew("jmaEew", false, false, "第1報", false, "桜島", 3.2, "3", true, Some("桜島"));
        assert_eq!(body(&volcano, "first"), "日本气象厅，发布火山情报。桜島。");
        assert_eq!(body(&volcano, "update"), "日本气象厅，更新火山情报。桜島。");
        assert_eq!(body(&volcano, "warn"), "日本气象厅，更新火山情报。桜島。");
        let volcano_canceled = eew(
            "jmaEew",
            true,
            false,
            "第2報",
            false,
            "桜島",
            3.2,
            "3",
            true,
            Some("桜島"),
        );
        assert_eq!(
            body(&volcano_canceled, "first"),
            "日本气象厅，已取消火山情报。桜島。"
        );
    }
}
