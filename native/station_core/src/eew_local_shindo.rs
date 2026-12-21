#[path="cwa_township_prediction.rs"]
mod cwa_township_prediction;

use crate::{epicenter_regions, japan_sea_regions::Regions};
use serde_json::Value;
use std::{
    collections::HashMap,
    f64::consts::{LN_10, PI},
    sync::OnceLock,
};

fn region(kind: u32, lat: f64, lon: f64) -> Option<&'static str> {
    match kind {
        1 if (24.0..=46.0).contains(&lat) && (122.0..=154.0).contains(&lon) => {
            static JAPAN: OnceLock<Regions> = OnceLock::new();
            JAPAN
                .get_or_init(|| {
                    Regions::new(include_bytes!(
                        "../../../assets/regions/jma_eew_regions.bin"
                    ))
                })
                .lookup(lat, lon)
        }
        2 if (21.0..=27.0).contains(&lat) && (117.0..=123.0).contains(&lon) => {
            let name = epicenter_regions::admin().lookup_by_source_order(lat, lon)?;
            // Join the existing precise township polygons to the original
            // county + town names used by the CWA forecasting model.
            static TOWNS: OnceLock<HashMap<String, String>> = OnceLock::new();
            TOWNS
                .get_or_init(|| {
                    let manifest: Value = serde_json::from_str(include_str!(
                        "../../../assets/regions/taiwan_regions.provenance.json"
                    ))
                    .expect("valid bundled Taiwan region manifest");
                    manifest["names"]
                        .as_array()
                        .unwrap()
                        .iter()
                        .map(|row| {
                            (
                                row["displayName"].as_str().unwrap().to_owned(),
                                format!(
                                    "{}{}",
                                    row["COUNTYNAME"].as_str().unwrap(),
                                    row["TOWNNAME"].as_str().unwrap()
                                ),
                            )
                        })
                        .collect()
                })
                .get(name)
                .map(String::as_str)
        }
        _ => None,
    }
}

/// Caller owns length. Returned UTF-8 lives for the lifetime of the library.
#[no_mangle]
pub unsafe extern "C" fn rq_eew_local_shindo_region(
    kind: u32,
    lat: f64,
    lon: f64,
    length: *mut usize,
) -> *const u8 {
    if length.is_null() {
        return std::ptr::null();
    }
    unsafe { *length = 0 };
    if let Ok(Some(name)) = std::panic::catch_unwind(|| region(kind, lat, lon)) {
        unsafe { *length = name.len() };
        return name.as_ptr();
    }
    std::ptr::null()
}

const LABELS: [&str; 10] = ["0", "1", "2", "3", "4", "5-", "5+", "6-", "6+", "7"];

fn reported_jma_rank(warn_area: &str, name: &str) -> Option<i32> {
    let rows = serde_json::from_str::<Vec<Value>>(warn_area).ok()?;
    rows.iter()
        .filter(|row| row["name"].as_str() == Some(name))
        .filter_map(|row| {
            let value = row["intensity"].as_str()?.trim();
            let label = match value {
                "5弱" | "5−" => "5-",
                "5強" | "5强" | "5＋" => "5+",
                "6弱" | "6−" => "6-",
                "6強" | "6强" | "6＋" => "6+",
                _ => value,
            };
            LABELS
                .iter()
                .position(|candidate| *candidate == label)
                .map(|rank| rank as i32)
        })
        .max()
}

/// Both inputs are immutable UTF-8 buffers owned by the caller during the call.
#[no_mangle]
pub unsafe extern "C" fn rq_jma_local_reported_rank(
    warn_area: *const u8,
    warn_area_len: usize,
    name: *const u8,
    name_len: usize,
) -> i32 {
    if warn_area.is_null() || name.is_null() {
        return -1;
    }
    let warn_area =
        std::str::from_utf8(unsafe { std::slice::from_raw_parts(warn_area, warn_area_len) });
    let name = std::str::from_utf8(unsafe { std::slice::from_raw_parts(name, name_len) });
    match (warn_area, name) {
        (Ok(warn_area), Ok(name)) => reported_jma_rank(warn_area, name).unwrap_or(-1),
        _ => -1,
    }
}

#[no_mangle]
pub extern "C" fn rq_jma_predict_shindo(
    mj: f64,
    dep: f64,
    hypo_lat: f64,
    hypo_lon: f64,
    loc_lat: f64,
    loc_lon: f64,
    arv: f64,
) -> f64 {
    if !mj.is_finite() || mj < 0.0 || !(0.0..=150.0).contains(&dep) {
        return -3.0;
    }
    let mw = mj - 0.171;
    let fault_length = 10_f64.powf(0.5 * mw - 1.85) / 2.0;
    let dlat = (loc_lat - hypo_lat) * PI / 180.0;
    let dlon = (loc_lon - hypo_lon) * PI / 180.0;
    let a = (dlat / 2.0).sin().powi(2)
        + (hypo_lat * PI / 180.0).cos() * (loc_lat * PI / 180.0).cos() * (dlon / 2.0).sin().powi(2);
    let theta = 2.0 * a.sqrt().atan2((1.0 - a).sqrt());
    let radius = 6371.0;
    let source_radius = radius - dep;
    let line = (source_radius * source_radius + radius * radius
        - 2.0 * source_radius * radius * theta.cos())
    .sqrt();
    let hypo_dist = line - fault_length;
    if hypo_dist.is_nan() {
        return f64::NAN;
    }
    let x = hypo_dist.max(3.0);
    let pgv600 = 10_f64.powf(
        0.58 * mw + 0.0038 * dep
            - 1.29
            - (x + 0.0028 * 10_f64.powf(0.5 * mw)).ln() / LN_10
            - 0.002 * x,
    );
    let pgv = pgv600 * 1.307 * arv;
    if pgv <= 0.0 {
        return -3.0;
    }
    2.68 + 1.72 * pgv.ln() / LN_10
}

#[no_mangle]
pub extern "C" fn rq_cwa_predict_pga(
    amplitude: f64,
    depth_squared: f64,
    lat: f64,
    lon: f64,
    target_lat: f64,
    target_lon: f64,
    site: f64,
) -> f64 {
    let mean = (lat + target_lat) / 2.0;
    let lat_scale =
        ((-0.000003885162 * mean + 0.0005279958) * mean - 0.004162794) * mean + 110.60424;
    let lon_scale = ((0.0000614022 * mean - 0.0204) * mean + 0.091614) * mean + 110.44248;
    let dy = (lat - target_lat) * lat_scale;
    let dx = (lon - target_lon) * lon_scale;
    let surface = (dx * dx + dy * dy).sqrt();
    amplitude * (surface * surface + depth_squared).sqrt().powf(-1.607) * site
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn region_is_the_actual_forecast_polygon() {
        assert_eq!(region(1, 35.6762, 139.6503), Some("東京都２３区"));
        assert_eq!(region(1, 38.1, 142.0), None);
        assert_eq!(region(2, 25.033, 121.5654), Some("臺北市信義區"));
        assert_eq!(region(2, 24.433, 118.317), Some("金門縣金城鎮"));
        assert_eq!(region(2, 24.4, 119.5), None);
        assert_eq!(region(2, 24.4798, 118.0894), None);
        assert_eq!(region(1, 25.033, 121.5654), None);
    }
}
