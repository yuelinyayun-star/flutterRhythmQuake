//! Shape checks on the immutable table *after* pack_table has validated the DAG.
//! Keep the previous StationHistoryFrame.fromMap error and check order; do not
//! expand or copy observation lists or original source payloads.
use serde_json::Value;

pub(super) const CHECKED: u32 = 0x52504d01;
pub(super) const COMPATIBILITY_TIME: u32 = 0x52504d02;

fn map(node: &Value) -> Option<&[Value]> {
    node.as_array()
        .filter(|v| v.first().is_some_and(|tag| tag == "m"))
        .map(|v| &v[1..])
}
fn list(node: &Value) -> Option<&[Value]> {
    node.as_array()
        .filter(|v| v.first().is_some_and(|tag| tag == "l"))
        .map(|v| &v[1..])
}
fn deref<'a>(nodes: &'a [Value], id: &Value) -> &'a Value {
    &nodes[id.as_u64().expect("pack_table validated ref") as usize]
}
fn get<'a>(nodes: &'a [Value], node: &'a Value, key: &str) -> &'a Value {
    // PackedSourceJson.MapBase retains the last value for a repeated key.
    map(node)
        .and_then(|values| {
            values
                .chunks_exact(2)
                .rev()
                .find(|pair| deref(nodes, &pair[0]).as_str() == Some(key))
        })
        .map(|pair| deref(nodes, &pair[1]))
        .unwrap_or(&Value::Null)
}
pub(super) fn validate(nodes: &[Value], roots: &[Value]) -> Result<(), &'static str> {
    for root in roots {
        let frame = deref(nodes, root);
        let snapshot = get(nodes, frame, "snapshot");
        let original = get(nodes, frame, "originalJson");
        if map(snapshot).is_none() || (!original.is_null() && map(original).is_none()) {
            return Err("Invalid station history frame");
        }
        let kind = get(nodes, snapshot, "kind");
        if !matches!(
            kind.as_str(),
            Some("nied" | "snet" | "kma" | "cwa" | "seisjs" | "palert" | "lpgm")
        ) || list(get(
            nodes,
            snapshot,
            if kind == "lpgm" {
                "topStations"
            } else {
                "stations"
            },
        ))
        .is_none()
        {
            return Err("Invalid station history snapshot");
        }
        let detection = get(nodes, snapshot, "detection");
        if detection.is_null() {
            continue;
        }
        let ints = |node, keys: &[&str]| keys.iter().all(|key| get(nodes, node, key).is_i64());
        if !matches!(
            get(nodes, detection, "stage").as_str(),
            Some("idle" | "weak" | "detected" | "strong")
        ) || !ints(
            detection,
            &["weakCount", "detectedCount", "strongCount", "maxShindo"],
        ) || map(get(nodes, detection, "gridCells")).is_none()
            || list(get(nodes, detection, "detectedStations")).is_none()
        {
            return Err("Invalid station detection snapshot");
        }
        let mut seen = std::collections::HashSet::new();
        for pair in map(get(nodes, detection, "gridCells"))
            .unwrap()
            .chunks_exact(2)
            .rev()
        {
            if !seen.insert(
                deref(nodes, &pair[0])
                    .as_str()
                    .expect("pack_table validated key"),
            ) {
                continue;
            }
            let cell = deref(nodes, &pair[1]);
            if !["lat", "lng", "shindo"]
                .iter()
                .all(|key| get(nodes, cell, key).is_number())
                || !ints(cell, &["level"])
            {
                return Err("Invalid station detection cell");
            }
        }
        for node in list(get(nodes, detection, "detectedStations")).unwrap() {
            let station = deref(nodes, node);
            if !["code", "prefecture", "detectReason"]
                .iter()
                .all(|key| get(nodes, station, key).is_string())
                || !ints(station, &["level", "jmaShindo", "detectState"])
            {
                return Err("Invalid detected station entry");
            }
        }
    }
    Ok(())
}
