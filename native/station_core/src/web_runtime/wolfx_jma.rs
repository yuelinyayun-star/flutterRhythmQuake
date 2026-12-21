use serde_json::{json, Value};

use crate::{jma_eew::rq_jma_eew_is_plum, unified_event_policy::iso_utc};

use super::wolfx_cwa::{dart_text, first, number, palette, shindo, source_wall, wire, Frame};

fn wire_text(value: &Value) -> String {
    if value.is_null() {
        "".into()
    } else {
        dart_text(value)
    }
}

fn dynamic_time(value: &Value) -> Option<String> {
    if let Some(text) = value.as_str() {
        return source_wall(text, 9);
    }
    let number = value.as_f64()?;
    let ms = if number.abs() >= 100_000_000_000.0 {
        number
    } else {
        number * 1000.0
    };
    if !ms.is_finite() || ms.abs() > 8_000_000_000_000_000.0 {
        return None;
    }
    Some(
        iso_utc(ms as i64 * 1000 + 32_400_000_000)
            .trim_end_matches('Z')
            .into(),
    )
}

fn normalize_intensity(intensity: &str) -> (String, f64) {
    let t = intensity.trim();
    let (label, level) = shindo(t);
    // The old adapter canonicalizes recognized labels but returns the actual
    // string for unknown, non-sentinel text, including its whitespace.
    if label == t
        && !matches!(
            t,
            "0" | "1" | "2" | "3" | "4" | "5" | "6" | "7" | "5-" | "5+" | "6-" | "6+"
        )
    {
        (intensity.into(), level)
    } else {
        (label, level)
    }
}

fn warn_area(raw: &Value) -> String {
    let (Some(names), Some(intensities)) = (raw["Chiiki"].as_array(), raw["Shindo1"].as_array())
    else {
        // Existing Wolfx Dart path accepts the parallel-array map only.
        return "".into();
    };
    let mut rows = vec![];
    for (name, intensity) in names.iter().zip(intensities) {
        let name = wire_text(name);
        if name.is_empty() {
            continue;
        }
        let intensity = wire_text(intensity);
        let (_, level) = normalize_intensity(&intensity);
        let name = serde_json::to_string(&name).unwrap();
        let intensity = serde_json::to_string(&intensity).unwrap();
        rows.push(format!(
            r#"{{"name":{name},"intensity":{intensity},"className":"{}"}}"#,
            palette(false, level)
        ));
    }
    if rows.is_empty() {
        "".into()
    } else {
        format!("[{}]", rows.join(","))
    }
}

pub(super) fn project(raw: Value, token: i64) -> Frame {
    if raw["isTraining"] == true {
        return Frame::Ignored;
    }
    let cancel = raw["isCancel"] == true;
    let origin_time = if cancel {
        dynamic_time(first(&raw, &["OriginTime", "originTime", "shockTime"]))
    } else {
        let v = first(&raw, &["OriginTime", "originTime"]);
        if !v.is_null() && !v.is_string() {
            return Frame::Invalid;
        }
        v.as_str().and_then(|s| source_wall(s, 9))
    };
    let report_time = dynamic_time(first(
        &raw,
        &[
            "ReportTime",
            "reportTime",
            "AnnouncedTime",
            "updateTime",
            "createTime",
        ],
    ));
    let source_shindo = first(&raw, &["MaxIntensity", "jmaShindo"]);
    if !cancel && !source_shindo.is_null() && !source_shindo.is_string() {
        return Frame::Invalid;
    }
    let (max_intensity, level) = normalize_intensity(source_shindo.as_str().unwrap_or(""));
    let depth = if cancel {
        -1.0
    } else {
        number(&raw, &["Depth", "depth"]).unwrap_or(-1.0)
    };
    if !depth.is_finite() && !(depth < 0.0) {
        return Frame::Invalid;
    }
    let warn = !cancel && raw["isWarn"] == true;
    let final_report = !cancel && raw["isFinal"] == true;
    let title = if cancel {
        "緊急地震速報（キャンセル）".into()
    } else if !raw["Title"].is_null() {
        dart_text(&raw["Title"])
    } else if warn {
        "緊急地震速報（警報）".into()
    } else {
        "緊急地震速報".into()
    };
    let duration_flags = 3
        | if raw["isAssumption"] == true { 4 } else { 0 }
        | if raw["isPLUM"] == true { 8 } else { 0 };
    Frame::Report(json!({
        "$token": token, "source": "jmaEew", "origin": 0,
        "eventId": wire_text(if cancel { first(&raw, &["EventID","eventId"]) } else { &raw["EventID"] }),
        "isEew": true, "timeZone": 9, "apiTypeLabel": "Wolfx",
        "titleText": title,
        "reportNumText": format!("第{}報{}", dart_text(&raw["Serial"]), if final_report {"（最終）"} else {""}),
        "useShindo": true, "maxIntensity": if cancel {"なし".into()} else {max_intensity},
        "className": if cancel {"dark-gray"} else {palette(source_shindo.is_null(), level)},
        "hypocenter": if cancel {"取り消されました".into()} else {wire_text(first(&raw, &["Hypocenter","location"]))},
        "originTime": origin_time, "reportTime": report_time,
        "magnitude": wire(Some(number(&raw, &["Magunitude","magnitude"]).unwrap_or(-1.0))),
        "depth": wire(Some(depth)),
        "depthText": if depth < 0.0 {"".into()} else if depth == 0.0 {"深さ: ごく浅い".into()} else {format!("深さ: {}km", depth as i64)},
        "lat": wire(if cancel { None } else { Some(number(&raw, &["Latitude","latitude"]).unwrap_or(0.0)) }),
        "lng": wire(if cancel { None } else { Some(number(&raw, &["Longitude","longitude"]).unwrap_or(0.0)) }),
        "isWarn": warn, "isFinal": final_report, "isCanceled": cancel, "isAssumption": rq_jma_eew_is_plum(duration_flags) != 0,
        "warnArea": if cancel {"".into()} else {warn_area(&raw["WarnArea"])},
        "hasReportSequence": true, "sourcePayload": raw, "$payloadAbsent": false,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn wolfx_jma_legacy_training_warn_area_and_cancel() {
        assert!(matches!(
            project(json!({"isTraining":true}), 1),
            Frame::Ignored
        ));
        assert!(matches!(
            project(json!({"MaxIntensity":4}), 1),
            Frame::Invalid
        ));
        let Frame::Report(data) = project(
            json!({
                "EventID":"test", "Serial":3, "MaxIntensity":"5＋", "Depth":0, "isPLUM":true,
                "isFinal":true, "WarnArea":{"Chiiki":["area",""],"Shindo1":["5−","2"]},
                "OriginTime":"2026-10-13T02:27:27Z",
            }),
            1,
        ) else {
            panic!("missing report");
        };
        assert_eq!(data["reportNumText"], "第3報（最終）");
        assert_eq!(data["className"], "dark-orange");
        assert_eq!(data["originTime"], "2026-10-13T11:27:27.000");
        assert_eq!(data["depthText"], "深さ: ごく浅い");
        assert_eq!(data["isAssumption"], true);
        assert_eq!(
            data["warnArea"],
            r#"[{"name":"area","intensity":"5−","className":"orange"}]"#
        );
        let Frame::Report(cancel) = project(
            json!({"eventId":"test","Serial":4,"isCancel":true,"isFinal":true,"isWarn":true,"Depth":12}),
            2,
        ) else {
            panic!("missing cancel");
        };
        assert_eq!(cancel["reportNumText"], "第4報");
        assert_eq!(cancel["eventId"], "test");
        assert_eq!(cancel["isWarn"], false);
        assert_eq!(cancel["depth"], -1.0);
        assert_eq!(cancel["lat"], Value::Null);
    }
}
