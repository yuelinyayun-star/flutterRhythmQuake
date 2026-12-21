//! Ordered SASMEX catalog derived from the same checked-in asset as the map.

use serde_json::Value;
use std::sync::OnceLock;

type Point = (f64, f64);
type Ring = Vec<Point>;
type Polygon = Vec<Ring>;
struct State {
    name: String,
    polygons: Vec<Polygon>,
}

fn ring_contains((lng, lat): Point, ring: &[Point]) -> bool {
    if ring.is_empty() {
        return false;
    }
    let mut inside = false;
    let mut j = ring.len() - 1;
    for (i, &(x, y)) in ring.iter().enumerate() {
        let (bx, by) = ring[j];
        if (y > lat) != (by > lat) && lng < (bx - x) * (lat - y) / (by - y) + x {
            inside = !inside;
        }
        j = i;
    }
    inside
}

fn normalize(s: &str) -> String {
    s.trim_matches(|c: char| c.is_whitespace() || c == '\u{feff}')
        .to_lowercase()
        .chars()
        .filter(|c| !matches!(c, '\u{0300}'..='\u{036f}'))
        .map(|c| match c {
            'á' => 'a',
            'é' => 'e',
            'í' => 'i',
            'ó' => 'o',
            'ú' | 'ü' => 'u',
            'ñ' => 'n',
            _ => c,
        })
        .collect()
}

fn polygon(raw: &Value) -> Option<Polygon> {
    raw.as_array()?
        .iter()
        .map(|r| {
            r.as_array()?
                .iter()
                .map(|p| Some((p.get(0)?.as_f64()?, p.get(1)?.as_f64()?)))
                .collect()
        })
        .collect()
}

fn load() -> Option<Vec<State>> {
    let raw: Value = serde_json::from_slice(include_bytes!(
        "../../../../assets/maps/mexico_states.geojson"
    ))
    .ok()?;
    raw["features"]
        .as_array()?
        .iter()
        .map(|feature| {
            let g = &feature["geometry"];
            let raw = &g["coordinates"];
            let polygons = if g["type"] == "Polygon" {
                vec![polygon(raw)?]
            } else {
                raw.as_array()?.iter().map(polygon).collect::<Option<_>>()?
            };
            Some(State {
                name: normalize(feature["properties"]["name"].as_str()?),
                polygons,
            })
        })
        .collect()
}

pub(super) fn index(payload: &Value, pos: Point) -> Option<usize> {
    static CATALOG: OnceLock<Option<Vec<State>>> = OnceLock::new();
    let states = CATALOG.get_or_init(load).as_ref()?;
    let name = normalize(
        ["region", "place", "location"]
            .into_iter()
            .find_map(|key| payload[key].as_str())
            .unwrap_or("")
            .split(',')
            .next()
            .unwrap_or(""),
    );
    if !name.is_empty() {
        if let Some(index) = states.iter().position(|state| {
            state.name == name || state.name.contains(&name) || name.contains(&state.name)
        }) {
            return Some(index);
        }
    }
    let (lng, lat) = pos;
    if lat.abs() > 90.0 || lng.abs() > 180.0 || !lng.is_finite() || !lat.is_finite() {
        return None;
    }
    states.iter().position(|state| {
        state.polygons.iter().any(|rings| {
            rings.first().is_some_and(|main| ring_contains(pos, main))
                && !rings.iter().skip(1).any(|hole| ring_contains(pos, hole))
        })
    })
}


/// Pure region/business mask for the existing 1 Hz host sample. The host
/// preserves Dart stringification of optional name fields; priority, severity,
/// timing, coordinates and catalog lookup are selected here.
#[no_mangle]
pub unsafe extern "C" fn rq_sasmex_state_mask_at(
    inputs: *const u8,
    length: usize,
    flags: u8,
    now_us: i64,
    origin_us: i64,
    replay_offset_us: i64,
    lat: f64,
    lng: f64,
) -> i32 {
    const SASMEX_EEW: u8 = 3;
    if flags & SASMEX_EEW != SASMEX_EEW || origin_us == i64::MIN {
        return 0;
    }
    if inputs.is_null() || length == 0 {
        return -1;
    }
    let Ok(payload) =
        serde_json::from_slice::<Value>(unsafe { std::slice::from_raw_parts(inputs, length) })
    else {
        return -1;
    };
    let ms = (i128::from(now_us) - i128::from(replay_offset_us) - i128::from(origin_us)) / 1000;
    let Some(severe) = super::sasmex::state_mask(
        ms as f64 / 1000.0,
        payload["severity"].as_str(),
        flags & 4 != 0,
        flags & 8 != 0,
        lat,
        lng,
    ) else {
        return 0;
    };
    index(&payload, (lng, lat)).map_or(0, |region| {
        (region as i32 + 1) | if severe { 0x100 } else { 0 }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn exact_catalog_projection_matches_dart_oracle() {
        let fixture: Value = serde_json::from_slice(include_bytes!(
            "../../../../test/fixtures/sasmex_old_catalog_20261216.json"
        )).unwrap();
        let rows = fixture.as_array().unwrap();
        assert!(rows.len() > 870);
        for (i, row) in rows.iter().enumerate() {
            let point = (row["lng"].as_f64().unwrap(), row["lat"].as_f64().unwrap());
            let expected = row["index"].as_u64().map(|x| x as usize);
            assert_eq!(index(&row["payload"], point), expected, "row {i}: {row}");
        }
    }

    #[test]
    fn same_asset_name_priority_coordinates_and_no_match() {
        assert_eq!(load().unwrap().len(), 32);
        assert_eq!(
            index(&json!({"region":"Oaxa\u{0301}ca, MX"}), (0.0, 0.0)),
            Some(12)
        );
        assert_eq!(
            index(&json!({"region":"", "place":"Oaxaca"}), (0.0, 0.0)),
            None
        );
        assert_eq!(
            index(&json!({"place":"Baja California Sur"}), (0.0, 0.0)),
            Some(29)
        );
        assert_eq!(
            index(&json!({"region":"Oaxaca", "place":"Chiapas"}), (0.0, 0.0)),
            Some(12)
        );
        assert_eq!(index(&json!({}), (-97.90988, 16.29569)), Some(12));
        assert_eq!(index(&json!({}), (-110.0, 16.0)), None);
        assert_eq!(index(&json!({}), (181.0, 0.0)), None);
    }
}
