//! Pure output-status projection supplement; no save owner or socket state.
use serde_json::{Value, json};

fn payload_path(value: &Value) -> Result<Option<Vec<u16>>, String> {
    if value.is_null() {
        return Ok(None);
    }
    let units = value
        .as_array()
        .ok_or("Invalid OBS output path wire")?
        .iter()
        .map(|unit| {
            unit.as_u64()
                .and_then(|n| u16::try_from(n).ok())
                .ok_or("Invalid OBS output path unit")
        })
        .collect::<Result<Vec<_>, _>>()?;
    let trimmed = super::obs_template_refs::trim(&units);
    Ok((!trimmed.is_empty()).then(|| trimmed.to_vec()))
}

pub(super) fn project(root: &Value) -> Result<Value, String> {
    match root["command"].as_str() {
        Some("probe") => Ok(json!({"effect":"probe","version":1})),
        Some("recordFile" | "replaySaved" | "lastReplay") => {
            let path = payload_path(&root["path"])?;
            let effect = match (path.is_some(), root["command"].as_str()) {
                (true, Some("replaySaved")) => "publishSaved",
                (true, _) => "publishPath",
                (false, Some("lastReplay")) => "requiredPathMissing",
                _ => "ignore",
            };
            Ok(json!({"effect":effect,"path":path}))
        }
        Some("recordStopped") => Ok(
            json!({"effect":"recordStopped","active":false,"paused":false,
            "outputState":"OBS_WEBSOCKET_OUTPUT_STOPPED","path":payload_path(&root["path"])?}),
        ),
        Some("replayQuery") => {
            Ok(json!({"effect":"publishReplay","active":root["active"] == true}))
        }
        Some("replayEvent") => Ok(
            json!({"effect":"publishReplay","active":root["active"] == true,
            "outputState":root["outputState"].as_array().cloned().unwrap_or_default()}),
        ),
        _ => Err("Unknown OBS output projection command".into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn path_preserve_and_blank_are_effect_specific() {
        let raw = json!([0xfeff, 0xd800, 0x20, 0xdc00, 0xa0]);
        let expected = json!([0xd800, 0x20, 0xdc00]);
        for (command, effect) in [
            ("recordFile", "publishPath"),
            ("replaySaved", "publishSaved"),
            ("lastReplay", "publishPath"),
            ("recordStopped", "recordStopped"),
        ] {
            let result = project(&json!({"command":command,"path":raw})).unwrap();
            assert_eq!(result["effect"], effect);
            assert_eq!(result["path"], expected);
        }
        for (command, effect) in [
            ("recordFile", "ignore"),
            ("replaySaved", "ignore"),
            ("lastReplay", "requiredPathMissing"),
            ("recordStopped", "recordStopped"),
        ] {
            let result = project(&json!({"command":command,"path":[0x85,0xa0,0xfeff]})).unwrap();
            assert_eq!(result["effect"], effect);
            assert!(result["path"].is_null());
        }
    }

    #[test]
    fn strict_replay_active_and_optional_state() {
        let query =
            project(&json!({"command":"replayQuery","active":1,"outputState":"unused"})).unwrap();
        assert_eq!(query, json!({"effect":"publishReplay","active":false}));
        let event = project(&json!({"command":"replayEvent","active":true})).unwrap();
        assert_eq!(
            event,
            json!({"effect":"publishReplay","active":true,"outputState":[]})
        );
    }
}
