//! Hosted notification local intensity selection and calculation.
//!
//! Mirrors `backgroundLocalIntensityForEvent` exactly: KMA EEW uses the popup
//! formula and never substitutes the reported maximum; other events use the
//! user distance calculation when both the position and event coordinates are
//! present, otherwise fall back to the parsed `maxIntensity` string.
use crate::mobile_eew_popup::popup_local_intensity;
use crate::unified_event_policy::{b, number, s};
use serde_json::Value;
use std::f64::consts::{LN_10, PI};

fn event_double(event: &Value, key: &str) -> Option<f64> {
    let value = event.get(key)?;
    if value.is_null() {
        return None;
    }
    number(value)
}

fn usable_coordinate(lat: f64, lng: f64) -> bool {
    lat.is_finite() && lng.is_finite() && lat.abs() <= 90.0 && lng.abs() <= 180.0
}

fn kma_local_intensity(event: &Value, position: Option<(f64, f64)>) -> Option<f64> {
    let (user_lat, user_lon) = position?;
    let lat = event_double(event, "lat")?;
    let lng = event_double(event, "lng")?;
    let magnitude = event_double(event, "magnitude").unwrap_or(f64::NAN);
    if b(event, "isAssumption")
        || !magnitude.is_finite()
        || magnitude <= 0.0
        || !usable_coordinate(user_lat, user_lon)
        || !usable_coordinate(lat, lng)
        || (lat.abs() < 1e-5 && lng.abs() < 1e-5)
    {
        return None;
    }
    let value = popup_local_intensity(magnitude, user_lat, user_lon, lat, lng);
    value.is_finite().then_some(value)
}

/// Match `QuakeCalculator.haversineDistance`.
fn haversine_distance(lat1: f64, lon1: f64, lat2: f64, lon2: f64) -> f64 {
    let d_lat = (lat2 - lat1) * PI / 180.0;
    let d_lon = (lon2 - lon1) * PI / 180.0;
    let a = (d_lat / 2.0).sin() * (d_lat / 2.0).sin()
        + (lat1 * PI / 180.0).cos()
            * (lat2 * PI / 180.0).cos()
            * (d_lon / 2.0).sin()
            * (d_lon / 2.0).sin();
    let c = 2.0 * a.sqrt().atan2((1.0 - a).sqrt());
    6371.0 * c
}

/// Match `IntensityCalculator.calculate`.
fn calculate_intensity(magnitude: f64, distance: f64) -> f64 {
    if magnitude.is_nan() || magnitude.is_infinite() {
        return 0.0;
    }
    if distance.is_nan() || distance.is_infinite() {
        return 0.0;
    }
    let distance = if distance < 1.0 { 1.0 } else { distance };
    let intensity =
        0.92 + (1.63 * magnitude) - (3.49 * (distance + 7.0).ln() / LN_10);
    if intensity.is_nan() || intensity.is_infinite() {
        return 0.0;
    }
    intensity.max(0.0)
}

/// Match Dart `double.tryParse` for reported intensity strings closely enough
/// to preserve its trim, sign, decimal, exponent and special-value behavior.
fn parse_intensity(text: &str) -> Option<f64> {
    let text = text.trim();
    if text.is_empty() {
        return None;
    }
    match text {
        "NaN" => return Some(f64::NAN),
        "Infinity" | "+Infinity" => return Some(f64::INFINITY),
        "-Infinity" => return Some(f64::NEG_INFINITY),
        _ => {}
    }
    let bytes = text.as_bytes();
    let mut index = 0;
    if matches!(bytes.get(index), Some(b'+') | Some(b'-')) {
        index += 1;
    }
    let mut digits = 0;
    while matches!(bytes.get(index), Some(b'0'..=b'9')) {
        index += 1;
        digits += 1;
    }
    if matches!(bytes.get(index), Some(b'.')) {
        index += 1;
        while matches!(bytes.get(index), Some(b'0'..=b'9')) {
            index += 1;
            digits += 1;
        }
    }
    if digits == 0 {
        return None;
    }
    if matches!(bytes.get(index), Some(b'e') | Some(b'E')) {
        index += 1;
        if matches!(bytes.get(index), Some(b'+') | Some(b'-')) {
            index += 1;
        }
        let exponent_start = index;
        while matches!(bytes.get(index), Some(b'0'..=b'9')) {
            index += 1;
        }
        if index == exponent_start {
            return None;
        }
    }
    if index != bytes.len() {
        return None;
    }
    text.parse::<f64>().ok()
}

fn max_intensity_fallback(event: &Value) -> f64 {
    let parsed = event
        .get("maxIntensity")
        .and_then(Value::as_str)
        .and_then(parse_intensity);
    match parsed {
        Some(value) if value > 0.0 => value,
        _ => 0.0,
    }
}

fn ordinary_local_intensity(event: &Value, position: Option<(f64, f64)>) -> f64 {
    if let Some((user_lat, user_lon)) = position {
        if let (Some(lat), Some(lng)) = (
            event_double(event, "lat"),
            event_double(event, "lng"),
        ) {
            let magnitude = event_double(event, "magnitude").unwrap_or(f64::NAN);
            let distance = haversine_distance(user_lat, user_lon, lat, lng);
            return calculate_intensity(magnitude, distance);
        }
    }
    max_intensity_fallback(event)
}

/// Local intensity supplied to the hosted notification policy. KMA uses its
/// own formula (missing data becomes negative infinity, never the reported
/// maximum); other events fall back to the reported maximum only when no
/// usable position/event coordinate pair is available.
pub(crate) fn local_intensity(event: &Value, position: Option<(f64, f64)>) -> f64 {
    if s(event, "source") == "kmaEew" {
        kma_local_intensity(event, position).unwrap_or(f64::NEG_INFINITY)
    } else {
        ordinary_local_intensity(event, position)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn kma_uses_popup_formula_and_never_falls_back_to_reported_maximum() {
        let event = json!({
            "source": "kmaEew",
            "isEew": true,
            "lat": 35.0,
            "lng": 139.0,
            "magnitude": 6.0,
            "maxIntensity": "7",
        });
        let near = local_intensity(&event, Some((35.0, 139.0)));
        let expected = popup_local_intensity(6.0, 35.0, 139.0, 35.0, 139.0);
        assert!((near - expected).abs() < 1e-12);
        assert!(near > 4.0);
        assert_eq!(local_intensity(&event, None), f64::NEG_INFINITY);
        assert_eq!(
            local_intensity(&event, Some((35.0, 140.0))),
            popup_local_intensity(6.0, 35.0, 140.0, 35.0, 139.0)
        );
        // Missing coordinates, assumption events, uninitialized coordinates
        // and non-positive magnitude all reject instead of using "7".
        let mut missing = event.clone();
        missing["lat"] = Value::Null;
        assert_eq!(
            local_intensity(&missing, Some((35.0, 139.0))),
            f64::NEG_INFINITY
        );
        let mut assumed = event.clone();
        assumed["isAssumption"] = json!(true);
        assert_eq!(
            local_intensity(&assumed, Some((35.0, 139.0))),
            f64::NEG_INFINITY
        );
        let mut zero_coord = event.clone();
        zero_coord["lat"] = json!(0.0);
        zero_coord["lng"] = json!(0.0);
        assert_eq!(
            local_intensity(&zero_coord, Some((35.0, 139.0))),
            f64::NEG_INFINITY
        );
        let mut zero_mag = event.clone();
        zero_mag["magnitude"] = json!(0.0);
        assert_eq!(
            local_intensity(&zero_mag, Some((35.0, 139.0))),
            f64::NEG_INFINITY
        );
        let mut bad_user = Some((95.0, 139.0));
        assert_eq!(local_intensity(&event, bad_user), f64::NEG_INFINITY);
        bad_user = Some((f64::NAN, 139.0));
        assert_eq!(local_intensity(&event, bad_user), f64::NEG_INFINITY);
    }

    #[test]
    fn ordinary_uses_distance_when_present_and_reported_maximum_when_missing() {
        let event = json!({
            "source": "jmaEew",
            "isEew": true,
            "lat": 36.1,
            "lng": 140.2,
            "magnitude": 5.0,
            "maxIntensity": "3",
        });
        let distance = haversine_distance(35.0, 139.0, 36.1, 140.2);
        let expected = calculate_intensity(5.0, distance);
        let actual = local_intensity(&event, Some((35.0, 139.0)));
        assert!((actual - expected).abs() < 1e-12);
        // Present position ignores a reported maximum that disagrees.
        let mut reported = event.clone();
        reported["maxIntensity"] = json!("7");
        assert!(
            (local_intensity(&reported, Some((35.0, 139.0))) - expected).abs()
                < 1e-12
        );
        assert_eq!(local_intensity(&event, None), 3.0);
        let mut missing_coord = event.clone();
        missing_coord["lat"] = Value::Null;
        assert_eq!(local_intensity(&missing_coord, None), 3.0);
        assert_eq!(local_intensity(&missing_coord, Some((35.0, 139.0))), 3.0);
        let mut missing_max = event.clone();
        missing_max["maxIntensity"] = json!("-");
        assert_eq!(local_intensity(&missing_max, None), 0.0);
        let mut blank_max = event.clone();
        blank_max["maxIntensity"] = json!("  ");
        assert_eq!(local_intensity(&blank_max, None), 0.0);
        let mut nan_mag = event.clone();
        nan_mag["magnitude"] = json!({"$rqF64": "7ff8000000000000"});
        assert_eq!(
            local_intensity(&nan_mag, Some((35.0, 139.0))),
            0.0,
            "non-finite magnitude with position does not fall back to maxIntensity"
        );
    }

    #[test]
    fn reported_intensity_parser_matches_dart_try_parse_cases() {
        assert_eq!(parse_intensity("5"), Some(5.0));
        assert_eq!(parse_intensity(" 5 "), Some(5.0));
        assert_eq!(parse_intensity("+5"), Some(5.0));
        assert_eq!(parse_intensity("5.0"), Some(5.0));
        assert_eq!(parse_intensity(".5"), Some(0.5));
        assert_eq!(parse_intensity("5."), Some(5.0));
        assert_eq!(parse_intensity("1e2"), Some(100.0));
        assert_eq!(parse_intensity("-"), None);
        assert_eq!(parse_intensity("5-"), None);
        assert_eq!(parse_intensity("5+"), None);
        assert_eq!(parse_intensity("inf"), None);
        assert_eq!(parse_intensity("5abc"), None);
        assert_eq!(parse_intensity(""), None);
        assert!(parse_intensity("NaN").unwrap().is_nan());
        assert_eq!(parse_intensity("Infinity"), Some(f64::INFINITY));
        assert_eq!(parse_intensity("-Infinity"), Some(f64::NEG_INFINITY));
    }
}
