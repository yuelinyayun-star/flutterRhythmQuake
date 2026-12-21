use serde_json::{json, Value};

use crate::unified_event_policy::fixed;

use super::wolfx_cwa::{dart_text, first, number, source_wall, wire, Frame};

fn string_or(value: &Value, fallback: &str) -> String {
    if value.is_null() {
        fallback.into()
    } else {
        dart_text(value)
    }
}

fn intensity_class(value: Option<f64>) -> &'static str {
    match value.map(|v| v.round() as i64) {
        Some(10..) => "purple",
        Some(9) => "red",
        Some(8) => "dark-orange",
        Some(7) => "orange",
        Some(6) => "yellow",
        Some(5) => "green",
        Some(4) => "blue",
        Some(3) => "sky-blue",
        Some(1) => "dark-gray",
        _ => "gray",
    }
}

/// Only Wolfx's CENC EEW event, not CENC catalog, IR, or other relay formats.
pub(super) fn project(raw: Value, token: i64) -> Frame {
    let time = first(&raw, &["OriginTime", "originTime"]);
    if !time.is_null() && !time.is_string() {
        return Frame::Invalid;
    }
    let origin = time.as_str().and_then(|s| source_wall(s, 8));
    let intensity = number(&raw, &["MaxIntensity"]);
    // Dart would fail intensity.round() on NaN/Infinity and drop the frame.
    if intensity.is_some_and(|n| !n.is_finite()) {
        return Frame::Invalid;
    }
    let intensity_text = intensity.map(|v| fixed(v, 1));
    // The old palette rounds the displayed decimal string, while warning
    // classification takes the unrounded source value.
    let display_class = intensity_class(intensity_text.as_deref().and_then(|t| t.parse().ok()));
    let depth = number(&raw, &["Depth", "depth"]).unwrap_or(-1.0);
    if !depth.is_finite() && !(depth < 0.0) {
        return Frame::Invalid;
    }
    let depth_text = if depth < 0.0 {
        String::new()
    } else {
        format!("深度: {}km", depth as i64)
    };
    Frame::Report(json!({
        "$token": token, "source": "ceaEew", "origin": 0, "apiTypeLabel": "Wolfx",
        "eventId": string_or(first(&raw, &["EventID","eventId"]), ""),
        "isEew": true, "timeZone": 8, "titleText": "中国地震预警网地震预警",
        "reportNumText": format!("第{}報", string_or(first(&raw, &["ReportNum","ReportCount"]), "1")),
        "useShindo": false, "maxIntensity": intensity_text.unwrap_or_else(|| "-".into()),
        "className": display_class,
        "hypocenter": string_or(first(&raw, &["HypoCenter","Hypocenter","location"]), ""),
        "originTime": origin,
        // Legacy Wolfx CENC never surfaces ReportTime or cancellation.
        "reportTime": null, "isCanceled": false,
        "magnitude": wire(Some(number(&raw, &["Magnitude","Magunitude","magnitude"]).unwrap_or(-1.0))),
        "depth": wire(Some(depth)), "depthText": depth_text,
        "lat": wire(Some(number(&raw, &["Latitude","latitude"]).unwrap_or(0.0))),
        "lng": wire(Some(number(&raw, &["Longitude","longitude"]).unwrap_or(0.0))),
        "isWarn": intensity.is_some_and(|v| v >= 6.5), "isFinal": raw["isFinal"] == true,
        "isAssumption": false, "hasReportSequence": true,
        "sourcePayload": raw, "$payloadAbsent": false,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn original_delinhga_and_independent_rounding_and_flag() {
        let fixture: Value = serde_json::from_str(include_str!(
            "../../../../test/fixtures/delingha_20261121/wolfx-report-1.original.json"
        ))
        .unwrap();
        let Frame::Report(row) = project(fixture["sourcePayload"].clone(), 1) else {
            panic!("retained report rejected");
        };
        for key in [
            "source",
            "eventId",
            "titleText",
            "reportNumText",
            "maxIntensity",
            "className",
            "hypocenter",
            "originTime",
            "reportTime",
            "magnitude",
            "depth",
            "depthText",
            "lat",
            "lng",
            "isWarn",
            "isFinal",
            "isCanceled",
            "isAssumption",
            "apiTypeLabel",
        ] {
            if row[key].is_number() {
                assert_eq!(row[key].as_f64(), fixture[key].as_f64(), "{key}");
            } else {
                assert_eq!(row[key], fixture[key], "{key}");
            }
        }
        let Frame::Report(row) = project(
            json!({"ReportCount":2,"MaxIntensity":6.49,"Depth":"0","ReportTime":"2026-11-21 18:45:34","isCancel":true}),
            2,
        ) else {
            panic!("derived report rejected");
        };
        assert_eq!(row["reportNumText"], "第2報");
        assert_eq!(row["maxIntensity"], "6.5");
        assert_eq!(row["className"], "orange");
        assert_eq!(row["isWarn"], false);
        assert_eq!(row["isCanceled"], false);
        assert!(row["reportTime"].is_null());
        assert!(matches!(
            project(json!({"MaxIntensity":"Infinity"}), 3),
            Frame::Invalid
        ));
        assert!(matches!(
            project(json!({"OriginTime":123}), 4),
            Frame::Invalid
        ));
    }
}
