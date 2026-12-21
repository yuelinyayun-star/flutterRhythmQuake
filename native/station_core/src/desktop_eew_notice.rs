//! Windows foreground payloads for EEW and ordinary seismic observations.
//! The old path uses hard-coded Chinese here, not Flutter's localization.
//! Android and other information paths remain distinct.

use crate::unified_event_policy::{b, instant, iso_utc, n, s};
use base64::{
    engine::general_purpose::{STANDARD, STANDARD_NO_PAD},
    Engine as _,
};
use serde_json::{json, Value};

#[cfg(test)]
fn windows_payload(event: &Value) -> Option<Value> {
    windows_payload_for_receiver(event, None)
}

pub(super) fn windows_payload_for_receiver(
    event: &Value,
    receiver: Option<(f64, f64)>,
) -> Option<Value> {
    if !b(event, "isEew") {
        return ordinary_observation_payload(event);
    }
    if s(event, "source") == "kmaEqlist" {
        return None;
    }
    let canceled = b(event, "isCanceled");
    if s(event, "source") == "kmaEew" {
        let (title, body) = if canceled {
            (
                format!("{}取消", kma_title(event)),
                "本次地震预警已取消。".to_owned(),
            )
        } else {
            let place = kma_notice_place(event);
            let depth = event["depthText"].as_str()?;
            let magnitude_value = n(event, "magnitude");
            let magnitude = dart_fixed_tenth(magnitude_value)?;
            let mut body = format!("震源 {place}，M{magnitude}，{depth}。");
            if let Some(local) = kma_notice_local_intensity(event, receiver, magnitude_value) {
                body.push_str(&format!("本地预估烈度 {}。", dart_fixed_tenth(local)?));
            }
            (kma_title(event), body)
        };
        return Some(json!({"title":title,"body":body,"subtitle":"","silent":false,"actions":[]}));
    }
    let (title, body) = if canceled {
        ("地震预警取消", "本次地震预警已取消。".to_owned())
    } else {
        // Non-KMA displayHypocenter is the original hypocenter string and
        // depthText is carried unchanged by the accepted view. The foreground
        // legacyActiveQuakePipelineDisabled flag fixes estimatedIntensity at
        // 0, so do not add the old optional local estimate to this contract.
        let place = event["hypocenter"].as_str()?;
        let depth = event["depthText"].as_str()?;
        let magnitude = dart_fixed_tenth(n(event, "magnitude"))?;
        ("地震预警", format!("震源 {place}，M{magnitude}，{depth}。"))
    };
    // Windows LocalNotification's old _show branch always uses these UI-
    // independent defaults; the instance UUID remains owned by that plugin.
    Some(json!({"title":title,"body":body,"subtitle":"","silent":false,"actions":[]}))
}

fn ordinary_observation_payload(event: &Value) -> Option<Value> {
    let source = s(event, "source");
    let shindo = b(event, "useShindo");
    let is_jma = shindo && matches!(source, "jmaEqlist" | "p2pJmaEqlist");
    let is_cenc = !shindo && source == "cencEqlist";
    if !(is_jma || is_cenc)
        || b(event, "isJmaLpgm")
        || !event["volcanoEvent"].is_null()
        || s(event, "titleText").contains("遠地噴火")
    {
        return None;
    }
    let place = s(event, "hypocenter");
    let clean_place = dart_trim(place);
    let primary = if clean_place.is_empty()
        || clean_place.contains("調査中")
        || clean_place.contains("调查中")
        || matches!(clean_place, "不明" | "不詳")
        || clean_place.eq_ignore_ascii_case("unknown")
    {
        "震源 調査中"
    } else {
        place
    };
    let magnitude = n(event, "magnitude");
    let assumption = b(event, "isAssumption");
    let magnitude_text = if magnitude < 0.0 {
        "規模 調査中".to_owned()
    } else if assumption {
        "仮定震源要素".to_owned()
    } else if magnitude >= 0.0 {
        format!("M{}", dart_fixed_tenth(magnitude)?)
    } else {
        "M--".to_owned()
    };
    let depth = n(event, "depth");
    let reported_depth = s(event, "depthText");
    let secondary = if magnitude < 0.0 || assumption {
        magnitude_text
    } else {
        let depth_text = if !reported_depth.is_empty() {
            reported_depth.to_owned()
        } else if depth >= 0.0 {
            // The legacy toInt() throws for positive infinity. Do not turn
            // that malformed report into a successful notification.
            if !depth.is_finite() {
                return None;
            }
            format!("深度 {}km", depth.trunc() as i64)
        } else {
            "深度 --".to_owned()
        };
        format!("{magnitude_text}  ·  {depth_text}")
    };
    let time = if event["originTime"].is_null() {
        "--:--:--".to_owned()
    } else {
        let us = instant(event, "originTime")?;
        let offset = event["$originLocalOffsetUs"].as_i64()?;
        let clock = iso_utc(us.checked_add(offset)?).replace('T', " ");
        let (clock, _) = clock.split_once('.')?;
        let minutes = offset / 60_000_000;
        let sign = if minutes < 0 { '-' } else { '+' };
        let abs = minutes.unsigned_abs();
        let zone = if abs % 60 == 0 {
            format!("UTC{sign}{}", abs / 60)
        } else {
            format!("UTC{sign}{}:{:02}", abs / 60, abs % 60)
        };
        format!("{clock} ({zone})")
    };
    let raw_report = s(event, "reportNumText");
    let raw_title = if is_cenc {
        "中国地震台网地震信息"
    } else {
        s(event, "titleText")
    };
    let report = if is_jma {
        jma_observation_status(raw_report)
    } else if dart_trim(raw_report).eq_ignore_ascii_case("reviewed") {
        ""
    } else {
        dart_trim(raw_report)
    };
    let title = if report.is_empty() {
        raw_title.to_owned()
    } else {
        format!("{raw_title} {report}")
    };
    let intensity = if is_jma {
        format!("震度 {}", s(event, "maxIntensity"))
    } else {
        format!(
            "烈度 {}",
            cenc_observation_intensity(event, magnitude, depth)?
        )
    };
    let body = [
        primary,
        &secondary,
        &intensity,
        &time,
        s(event, "apiTypeLabel"),
    ]
    .into_iter()
    .filter(|text| !dart_trim(text).is_empty())
    .collect::<Vec<_>>()
    .join(
        "
",
    );
    Some(json!({"title":title,"body":body,"subtitle":"","silent":false,"actions":[]}))
}

fn cenc_observation_intensity(event: &Value, magnitude: f64, depth: f64) -> Option<&str> {
    const ROMAN: [&str; 12] = [
        "I", "II", "III", "IV", "V", "VI", "VII", "VIII", "IX", "X", "XI", "XII",
    ];
    let raw = s(event, "maxIntensity");
    let Ok(mut value) = dart_trim(raw).parse::<f64>() else {
        return Some(raw);
    };
    // Only WHEWS's explicitly reported zero is replaced by the old CSIS
    // estimate. Unknown, zero from other feeds, and explicit values differ.
    let whews = event["origin"].as_i64() == Some(3)
        || dart_trim(s(event, "apiTypeLabel")).eq_ignore_ascii_case("WHEWS");
    if value == 0.0
        && whews
        && !b(event, "isCanceled")
        && !b(event, "isAssumption")
        && magnitude.is_finite()
        && magnitude > 0.0
        && depth.is_finite()
        && depth >= 0.0
    {
        value = cenc_notice_csis(magnitude, depth);
    }
    if !value.is_finite() {
        return None; // legacy Dart round() rejects non-finite intensity
    }
    Some(ROMAN[value.round().clamp(1.0, 12.0) as usize - 1])
}

/// Windows information text previously called IntensityCalculator.calcCsisLevel
/// at distance 0. That legacy routine uses *hypocentral* distance for the
/// first attenuation term at the epicenter, not the generic Rust CSIS helper.
fn cenc_notice_csis(magnitude: f64, depth: f64) -> f64 {
    let earth = 6371_f64;
    let a = earth - depth.max(10.0);
    let line = (a * a + earth * earth - 2.0 * a * earth).sqrt();
    let length = 10_f64.powf((magnitude - 3.821) / 1.86);
    let hypo = [line - 10.0 - length, -length, 0.2 * (line - 10.0), 0.0]
        .into_iter()
        .reduce(|one, other| if one > other { one } else { other })
        .unwrap();
    let attenuation =
        |d: f64| 1.297 * magnitude - 4.368 * (d + 15.0).ln() / std::f64::consts::LN_10 + 5.363;
    let estimate = (attenuation(line) + attenuation(hypo)) / 2.0;
    if estimate.is_nan() {
        12.0
    } else {
        estimate.clamp(0.0, 12.0).round()
    }
}

fn dart_trim(s: &str) -> &str {
    s.trim_matches(|c: char| c.is_whitespace() || c == '\u{feff}')
}

fn jma_observation_status(text: &str) -> &str {
    let text = dart_trim(text);
    if text.eq_ignore_ascii_case("reviewed") {
        return "";
    }
    let Some(number) = text.strip_prefix('第') else {
        return text;
    };
    let number = dart_trim(number);
    let tail =
        number.trim_start_matches(|c: char| c.is_ascii_digit() || ('０'..='９').contains(&c));
    if tail.len() == number.len() {
        return text;
    }
    let tail = dart_trim(tail);
    let Some(status) = tail.strip_prefix(['報', '报']) else {
        return text;
    };
    let status = dart_trim(status);
    if let Some(wrapped) = status
        .strip_prefix(['（', '('])
        .and_then(|value| value.strip_suffix(['）', ')']))
        .filter(|value| !value.is_empty() && !value.contains(['）', ')']))
    {
        return dart_trim(wrapped);
    }
    status
}

fn kma_notice_fe_name(lat: f64, lng: f64) -> Option<&'static str> {
    crate::epicenter_regions::kma_fe_name(lat, lng, true)
}

fn kma_notice_place(event: &Value) -> String {
    if let Some(detail) = event["$kmaOriginalDetailBase64"]
        .as_str()
        .filter(|raw| raw.encode_utf16().count() <= 65536)
        .and_then(kma_notice_decode_detail)
    {
        if let Some(place) = detail["info_zh"].as_str().and_then(kma_notice_chinese_area) {
            return place;
        }
    }
    if let Some(place) =
        kma_notice_chinese_area(s(event, "hypocenter")).filter(|place| place != "韩国附近")
    {
        return place;
    }
    kma_notice_fe_name(n(event, "lat"), n(event, "lng"))
        .map_or_else(|| "震源未知".to_owned(), |name| format!("{name}附近"))
}

fn kma_notice_decode_detail(raw: &str) -> Option<Value> {
    // Dart's base64 decoder accepts URL-safe spelling, valid percent escapes,
    // and omitted padding; it rejects whitespace and invalid escape bytes.
    let bytes = raw.as_bytes();
    let mut normalized = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        let b = if bytes[i] == b'%' {
            let hi = char::from(*bytes.get(i + 1)?).to_digit(16)?;
            let lo = char::from(*bytes.get(i + 2)?).to_digit(16)?;
            i += 3;
            let decoded = (hi * 16 + lo) as u8;
            if decoded == b'%' {
                return None;
            }
            decoded
        } else {
            let b = bytes[i];
            i += 1;
            b
        };
        normalized.push(match b {
            b'-' => b'+',
            b'_' => b'/',
            b => b,
        });
    }
    let data = STANDARD
        .decode(&normalized)
        .or_else(|_| STANDARD_NO_PAD.decode(&normalized))
        .ok()?;
    serde_json::from_slice(&data).ok()
}

fn kma_notice_chinese_area(raw: &str) -> Option<String> {
    let name = dart_trim(raw);
    let compact = name
        .chars()
        .filter(|&c| !c.is_whitespace() && !matches!(c, '·' | '・' | ',' | '、' | '/'))
        .collect::<String>();
    let known = match compact.as_str() {
        "서울" => Some("首尔"),
        "서울특별시" => Some("首尔"),
        "전남광주" => Some("全罗南道、光州"),
        "전남" => Some("全罗南道"),
        "전라남도" => Some("全罗南道"),
        "광주" => Some("光州"),
        "광주광역시" => Some("光州"),
        "부산" => Some("釜山"),
        "부산광역시" => Some("釜山"),
        "대구" => Some("大邱"),
        "대구광역시" => Some("大邱"),
        "인천" => Some("仁川"),
        "인천광역시" => Some("仁川"),
        "대전" => Some("大田"),
        "대전광역시" => Some("大田"),
        "울산" => Some("蔚山"),
        "울산광역시" => Some("蔚山"),
        "세종" => Some("世宗"),
        "세종특별자치시" => Some("世宗"),
        "경기" => Some("京畿道"),
        "경기도" => Some("京畿道"),
        "강원" => Some("江原道"),
        "강원도" => Some("江原道"),
        "강원특별자치도" => Some("江原道"),
        "충북" => Some("忠清北道"),
        "충청북도" => Some("忠清北道"),
        "충남" => Some("忠清南道"),
        "충청남도" => Some("忠清南道"),
        "전북" => Some("全罗北道"),
        "전라북도" => Some("全罗北道"),
        "전북특별자치도" => Some("全罗北道"),
        "경북" => Some("庆尚北道"),
        "경상북도" => Some("庆尚北道"),
        "경남" => Some("庆尚南道"),
        "경상남도" => Some("庆尚南道"),
        "제주" => Some("济州"),
        "제주도" => Some("济州岛"),
        "제주특별자치도" => Some("济州特别自治道"),
        _ => None,
    };
    if let Some(known) = known {
        return Some(known.to_owned());
    }
    let has_han = name
        .chars()
        .any(|c| matches!(c, '\u{3400}'..='\u{4dbf}' | '\u{4e00}'..='\u{9fff}'));
    let has_hangul = name.chars().any(|c| matches!(c, '\u{1100}'..='\u{11ff}' | '\u{3130}'..='\u{318f}' | '\u{a960}'..='\u{a97f}' | '\u{ac00}'..='\u{d7ff}'));
    if !has_han || has_hangul {
        return None;
    }
    Some(
        name.chars()
            .map(|c| match c {
                '韓' => '韩',
                '國' => '国',
                '慶' => '庆',
                '濟' => '济',
                '羅' => '罗',
                '廣' => '广',
                '島' => '岛',
                '區' => '区',
                '陸' => '陆',
                '東' => '东',
                '臺' => '台',
                '爾' => '尔',
                '龍' => '龙',
                '縣' => '县',
                '灣' => '湾',
                '嶺' => '岭',
                '寧' => '宁',
                '鐵' => '铁',
                '義' => '义',
                '壽' => '寿',
                '陰' => '阴',
                '陽' => '阳',
                '榮' => '荣',
                '連' => '连',
                '邊' => '边',
                '風' => '风',
                '澤' => '泽',
                '門' => '门',
                '馬' => '马',
                '發' => '发',
                '裡' => '里',
                '鄰' => '邻',
                '後' => '后',
                c => c,
            })
            .collect(),
    )
}

fn kma_notice_local_intensity(
    event: &Value,
    receiver: Option<(f64, f64)>,
    magnitude: f64,
) -> Option<f64> {
    let (user_lat, user_lng) = receiver?;
    let lat = n(event, "lat");
    let lng = n(event, "lng");
    let usable = |lat: f64, lng: f64| {
        lat.is_finite() && lng.is_finite() && lat.abs() <= 90.0 && lng.abs() <= 180.0
    };
    if b(event, "isAssumption")
        || !magnitude.is_finite()
        || magnitude <= 0.0
        || !usable(lat, lng)
        || !usable(user_lat, user_lng)
        || (lat.abs() < 1e-5 && lng.abs() < 1e-5)
    {
        return None;
    }
    let local = crate::mobile_eew_popup::rq_mobile_eew_popup_local_intensity(
        magnitude, user_lat, user_lng, lat, lng,
    );
    (local.is_finite() && local > 0.0).then_some(local)
}

fn kma_title(event: &Value) -> String {
    let product = match s(event, "$kmaWireProduct").trim() {
        "지진속보" => Some("rapidReport"),
        "지진조기경보" => Some("earlyWarning"),
        _ => match s(event, "$kmaSavedProduct") {
            "rapidReport" => Some("rapidReport"),
            "earlyWarning" => Some("earlyWarning"),
            _ if event["origin"].as_i64() == Some(8)
                || matches!(s(event, "apiTypeLabel"), "KMA-PEWS" | "Rhythm") =>
            {
                None
            }
            _ => match s(event, "titleText").trim() {
                "지진속보" | "기상청 지진속보" => Some("rapidReport"),
                "지진조기경보" | "기상청 지진조기경보" => Some("earlyWarning"),
                _ => None,
            },
        },
    };
    let title = match product {
        Some("rapidReport") => "韩国气象厅地震速报",
        Some("earlyWarning") => "韩国气象厅地震预警",
        _ => "韩国气象厅地震信息",
    };
    let report = match s(event, "reportNumText").trim() {
        "" => "第1報",
        text => text,
    };
    format!("{title} {report}")
}

fn dart_fixed_tenth(value: f64) -> Option<String> {
    if value.is_nan() {
        return Some("NaN".to_owned());
    }
    if value.is_infinite() {
        return Some(
            if value.is_sign_negative() {
                "-Infinity"
            } else {
                "Infinity"
            }
            .to_owned(),
        );
    }
    // Dart switches to shortest exponential representation at 1e21.
    // Such finite values cannot be earthquake magnitudes; never pass them
    // off as an exact native payload for this isolated contract.
    if value.abs() >= 1e21 {
        return None;
    }
    // Match Dart's nearest rounding of the exact IEEE-754 double, with ties
    // away from zero. Rust Display ties-to-even; multiplying by 10 as f64
    // first can erase which side of the midpoint the input was on.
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
    let sign = if value.is_sign_negative() { "-" } else { "" };
    Some(format!("{sign}{}.{}", rounded / 10, rounded % 10))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn jma_observation_keeps_reported_zero_depth_labels_and_legacy_missing_values() {
        let mut event = json!({
            "source":"jmaEqlist","useShindo":true,"titleText":"震源・震度情報",
            "reportNumText":"第 ０３ 報（訂正）","hypocenter":"東京湾",
            "magnitude":1.25,"depth":0.0,"maxIntensity":"0","apiTypeLabel":"WHEWS",
            "originTime":"2026-09-17T01:12:30.000Z","timeZone":9,
            "$originLocalOffsetUs": 19_800_000_000i64
        });
        let payload = windows_payload(&event).unwrap();
        assert_eq!(payload["title"], "震源・震度情報 訂正");
        assert_eq!(
            payload["body"],
            "東京湾\nM1.3  ·  深度 0km\n震度 0\n2026-09-16 21:42:30 (UTC+5:30)\nWHEWS"
        );
        event["reportNumText"] = json!("reviewed");
        event["hypocenter"] = json!(" 不明 ");
        event["depth"] = json!(-1);
        event["maxIntensity"] = json!("");
        event["originTime"] = Value::Null;
        let missing = windows_payload(&event).unwrap();
        assert_eq!(missing["title"], "震源・震度情報");
        assert_eq!(
            missing["body"],
            "震源 調査中\nM1.3  ·  深度 --\n震度 \n--:--:--\nWHEWS"
        );
        event["depthText"] = json!("ごく浅い");
        assert!(windows_payload(&event).unwrap()["body"]
            .as_str()
            .unwrap()
            .contains("ごく浅い"));
        event["source"] = json!("p2pJmaEqlist");
        event["reportNumText"] = json!("第1報");
        assert_eq!(windows_payload(&event).unwrap()["title"], "震源・震度情報");
        event["source"] = json!("kmaEqlist");
        assert!(windows_payload(&event).is_none());
    }

    #[test]
    fn cenc_observation_keeps_review_and_feed_specific_zero_rules() {
        let mut event = json!({"source":"cencEqlist","origin":0,"titleText":"ignored",
            "reportNumText":" 正式测定 ","hypocenter":"吉尔吉斯斯坦","magnitude":5.0,
            "depth":10,"depthText":"深度 10km","maxIntensity":"0","apiTypeLabel":"Wolfx"});
        let plain = windows_payload(&event).unwrap();
        assert_eq!(plain["title"], "中国地震台网地震信息 正式测定");
        assert_eq!(
            plain["body"],
            "吉尔吉斯斯坦\nM5.0  ·  深度 10km\n烈度 I\n--:--:--\nWolfx"
        );
        event["origin"] = json!(3);
        let whews = windows_payload(&event).unwrap();
        assert!(whews["body"].as_str().unwrap().contains("烈度 VI"));
        event["isCanceled"] = json!(true);
        assert!(windows_payload(&event).unwrap()["body"]
            .as_str()
            .unwrap()
            .contains("烈度 I"));
        event["maxIntensity"] = json!("-");
        assert!(windows_payload(&event).unwrap()["body"]
            .as_str()
            .unwrap()
            .contains("烈度 -"));
        event["reportNumText"] = json!("reviewed");
        assert_eq!(
            windows_payload(&event).unwrap()["title"],
            "中国地震台网地震信息"
        );
    }

    #[test]
    fn active_kma_prefers_original_chinese_and_only_uses_valid_local_coordinates() {
        let mut e = json!({"source":"kmaEew","origin":8,"isEew":true,"hypocenter":"濟州近海島嶼",
            "magnitude":5.3,"depthText":"深度: 0km","lat":33.15,"lng":126.24,"maxIntensity":"0",
            "$kmaWireProduct":"지진조기경보"});
        let plain = windows_payload(&e).unwrap();
        assert_eq!(plain["title"], "韩国气象厅地震预警 第1報");
        assert_eq!(plain["body"], "震源 济州近海岛嶼，M5.3，深度: 0km。");
        let nearby = windows_payload_for_receiver(&e, Some((33.15, 126.24))).unwrap();
        assert!(nearby["body"].as_str().unwrap().contains("本地预估烈度 "));
        assert_eq!(
            windows_payload_for_receiver(&e, Some((91.0, 0.0))).unwrap(),
            plain
        );
        e["isAssumption"] = json!(true);
        assert_eq!(
            windows_payload_for_receiver(&e, Some((33.15, 126.24))).unwrap(),
            plain
        );
        e["hypocenter"] = json!("韩国附近");
        let fallback = windows_payload(&e).unwrap();
        assert_eq!(
            fallback["body"],
            format!(
                "震源 {}附近，M5.3，深度: 0km。",
                kma_notice_fe_name(33.15, 126.24).unwrap()
            )
        );
        // Authoritative detail wins even if the plain field is broad or different.
        e["$kmaOriginalDetailBase64"] = json!(STANDARD_NO_PAD.encode(r#"{"info_zh":"全羅南道"}"#));
        assert!(windows_payload(&e).unwrap()["body"]
            .as_str()
            .unwrap()
            .contains("全罗南道"));
        e["$kmaOriginalDetailBase64"] = json!("corrupt%%");
        assert_eq!(windows_payload(&e).unwrap(), fallback);
    }

    #[test]
    fn kma_fe_handles_grid_and_outside_domain_without_guessing() {
        assert_eq!(kma_notice_fe_name(-12.5, -130.25), Some("南太平洋"));
        assert_eq!(kma_notice_fe_name(0.0, -0.0), None);
        assert_eq!(kma_notice_fe_name(90.00001, 126.98), None);
        assert_eq!(kma_notice_fe_name(35.0, -180.00001), None);
        assert_eq!(kma_notice_fe_name(f64::NAN, 126.98), None);
        assert!(kma_notice_fe_name(-90.0, -180.0).is_some());
        assert!(kma_notice_fe_name(90.0, 180.0).is_some());
    }

    #[test]
    fn rounding_uses_binary_value_and_dart_ties() {
        for (value, expected) in [
            (0.0, "0.0"),
            (-0.0, "-0.0"),
            (-0.01, "-0.0"),
            (-0.05, "-0.1"),
            (0.05, "0.1"),
            (0.125, "0.1"),
            (0.25, "0.3"),
            (-0.25, "-0.3"),
            (1.15, "1.1"),
            (1.25, "1.3"),
            (1.35, "1.4"),
            (2.675, "2.7"),
            (9.95, "9.9"),
            (-10.05, "-10.1"),
            (1e20, "100000000000000000000.0"),
            (f64::NAN, "NaN"),
            (f64::INFINITY, "Infinity"),
            (f64::NEG_INFINITY, "-Infinity"),
        ] {
            assert_eq!(dart_fixed_tenth(value).as_deref(), Some(expected));
        }
        assert!(dart_fixed_tenth(1e21).is_none());
    }

    #[test]
    fn uses_original_place_and_depth_uncensored_for_supported_branch() {
        let mut e = json!({"source":"jmaEew","isEew":true,
            "hypocenter":"  石川県能登地方　", "magnitude":1.25,"depthText":"ごく浅い"});
        assert_eq!(
            windows_payload(&e).unwrap()["body"],
            "震源   石川県能登地方　，M1.3，ごく浅い。"
        );
        e["isCanceled"] = json!(true);
        e["magnitude"] = Value::Null;
        assert_eq!(windows_payload(&e).unwrap()["title"], "地震预警取消");
        assert_eq!(windows_payload(&e).unwrap()["body"], "本次地震预警已取消。");
        e["source"] = json!("kmaEew");
        assert_eq!(
            windows_payload(&e).unwrap()["title"],
            "韩国气象厅地震信息 第1報取消"
        );
        e["$kmaWireProduct"] = json!(" 지진속보 ");
        e["$kmaSavedProduct"] = json!("earlyWarning");
        e["reportNumText"] = json!(" 第3報 ");
        assert_eq!(
            windows_payload(&e).unwrap()["title"],
            "韩国气象厅地震速报 第3報取消"
        );
        e["$kmaWireProduct"] = Value::Null;
        assert_eq!(
            windows_payload(&e).unwrap()["title"],
            "韩国气象厅地震预警 第3報取消"
        );
        e["$kmaSavedProduct"] = Value::Null;
        e["titleText"] = json!("기상청 지진조기경보");
        assert_eq!(
            windows_payload(&e).unwrap()["title"],
            "韩国气象厅地震预警 第3報取消"
        );
        e["origin"] = json!(8);
        assert_eq!(
            windows_payload(&e).unwrap()["title"],
            "韩国气象厅地震信息 第3報取消"
        );
        e["isCanceled"] = json!(false);
        e["hypocenter"] = json!("韩国附近");
        assert!(windows_payload(&e).unwrap()["body"]
            .as_str()
            .unwrap()
            .contains("震源未知"));
        e["source"] = json!("kmaEqlist");
        assert!(windows_payload(&e).is_none());
        e["source"] = json!("jmaEqlist");
        e["isEew"] = json!(false);
        assert!(windows_payload(&e).is_none());
    }
}
