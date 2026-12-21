//! Windows OBS bulk admission plan; independent until explicitly registered.
use serde_json::{json, Value};

/// Prepare a replacement plan without touching the active broker or executions.
/// The caller applies it to a listening session; refreshing enabled presets must
/// not tear down an older waiting execution, even when every new stack is off.
pub(super) fn prepare(root: &Value) -> Result<Value, String> {
    let listening = root["listening"]
        .as_bool()
        .ok_or("Missing OBS listening state")?;
    let presets = root["presets"].as_array().ok_or("Missing OBS presets")?;
    let picked = super::select(root)?;
    let selected = picked.as_array().ok_or("Invalid OBS preset selection")?;
    let mut rows = Vec::with_capacity(selected.len());
    let mut probe_event_wait = false;
    let mut probe_fixed_wait = false;
    for selection in selected {
        let preset_index = to_index(&selection["presetIndex"])?;
        let preset = presets
            .get(preset_index)
            .ok_or("Invalid OBS preset index")?;
        let stacks = preset["stacks"].as_array().ok_or("Missing OBS rules")?;
        let stack_indices = selection["stackIndices"]
            .as_array()
            .ok_or("Invalid OBS stack selection")?;
        let mut stack_rows = Vec::with_capacity(stack_indices.len());
        for stack_index in stack_indices {
            let index = to_index(stack_index)?;
            let stack = stacks.get(index).ok_or("Invalid OBS stack index")?;
            let blocks = stack["blocks"].as_array().ok_or("Missing OBS blocks")?;
            let types: Vec<_> = blocks
                .iter()
                .map(|block| block["type"].as_str().ok_or("Invalid OBS block type"))
                .collect::<Result<_, _>>()?;
            let parameters: Vec<_> = blocks
                .iter()
                .map(|block| block.get("parameters").unwrap_or(&Value::Null))
                .collect();
            // The preceding host checked configured blocks before a valid
            // layout, so keep these probes even for a syntactically invalid rule.
            let event_wait = types
                .iter()
                .any(|kind| matches!(*kind, "waitForInput" | "waitForUnifiedEvent"));
            let fixed_wait = types.contains(&"wait");
            probe_event_wait |= event_wait;
            probe_fixed_wait |= fixed_wait;
            let once_per_event = blocks
                .first()
                .is_some_and(|block| block["parameters"]["oncePerEvent"] == "true");
            let compiled = super::obs_stack_plan::compile(&json!({
                "types": types,
                "parameters": parameters,
            }))?;
            stack_rows.push(json!({
                "index": index,
                "layout": compiled["layout"],
                "requiresEventWait": event_wait,
                "requiresFixedWait": fixed_wait,
                "oncePerEvent": once_per_event,
            }));
        }
        rows.push(json!({"index":preset_index,"stacks":stack_rows}));
    }
    let action = if rows.is_empty() {
        // This also clears state when already idle, like _stopListening().
        "stop"
    } else if listening {
        "retainSession"
    } else {
        "start"
    };
    Ok(json!({
        "action": action,
        "presets": rows,
        "probeEventWait": probe_event_wait,
        "probeFixedWait": probe_fixed_wait,
    }))
}

fn to_index(value: &Value) -> Result<usize, String> {
    value
        .as_u64()
        .and_then(|n| usize::try_from(n).ok())
        .ok_or_else(|| "Invalid OBS selection index".to_owned())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keeps_source_order_enabled_empty_presets_and_invalid_layouts() {
        let plan = prepare(&json!({
            "listening": true,
            "presets": [
                {"enabled": false, "stacks": []},
                {"id":"duplicate-id", "enabled": true, "stacks": [
                    {"enabled": false, "blocks":[{"type":"wait"}]},
                    {"blocks":[{"type":"unifiedEvent","parameters":{"oncePerEvent":"true"}},{"type":"setCurrentProgramScene"}]},
                    {"blocks":[{"type":"waitForInput"},{"type":"startRecord"}]},
                ]},
                {"id":"duplicate-id", "enabled": true, "stacks": [
                    {"enabled": false, "blocks":[{"type":"wait"}]},
                ]},
                {"id":"duplicate-id", "enabled": true, "stacks": [
                    {"blocks":[{"type":"stationChange"},{"type":"wait"},{"type":"stopScript"}]},
                ]},
            ],
        }))
        .unwrap();
        assert_eq!(plan["action"], "retainSession");
        let presets = plan["presets"].as_array().unwrap();
        assert_eq!(
            presets
                .iter()
                .map(|p| p["index"].as_u64().unwrap())
                .collect::<Vec<_>>(),
            vec![1, 2, 3]
        );
        assert_eq!(presets[0]["stacks"][0]["index"], 1);
        assert_eq!(presets[0]["stacks"][0]["oncePerEvent"], true);
        assert_eq!(presets[0]["stacks"][1]["oncePerEvent"], false);
        assert_eq!(
            presets[0]["stacks"][0]["layout"]["instructions"]["1"]["next"],
            2
        );
        assert_eq!(presets[0]["stacks"][1]["index"], 2);
        assert!(presets[0]["stacks"][1]["layout"].is_null());
        assert_eq!(presets[1]["stacks"], json!([]));
        assert_eq!(presets[2]["stacks"][0]["requiresFixedWait"], true);
        assert_eq!(presets[0]["stacks"][1]["requiresEventWait"], true);
        assert_eq!(plan["probeEventWait"], true);
        assert_eq!(plan["probeFixedWait"], true);
    }

    #[test]
    fn heat_reload_retains_existing_executions_but_disabling_all_stops() {
        let enabled = json!([{"enabled":true,"stacks":[]}]);
        for (listening, presets, expected) in [
            (false, enabled.clone(), "start"),
            (true, enabled, "retainSession"),
            (true, json!([{"enabled":false,"stacks":[]}]), "stop"),
            (false, json!([]), "stop"),
        ] {
            let plan = prepare(&json!({"listening":listening,"presets":presets})).unwrap();
            assert_eq!(plan["action"], expected);
            assert_eq!(plan["probeEventWait"], false);
            assert_eq!(plan["probeFixedWait"], false);
        }
    }
}
