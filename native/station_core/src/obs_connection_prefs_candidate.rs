//! Shape-only OBS connection preferences policy. No addresses, URIs,
//! password material, preference-store APIs, or connection side effects.
use serde_json::{Value, json};
const DEFAULT_PORT: i64 = 4455;

fn flag(root: &Value, key: &str) -> Result<bool, String> {
    root[key]
        .as_bool()
        .ok_or_else(|| format!("Missing OBS connection policy flag: {key}"))
}

pub(super) fn plan(root: &Value) -> Result<Value, String> {
    match root["stage"].as_str() {
        Some("save") => {
            let enabled = flag(root, "enabled")?;
            let port = root["port"].as_i64().ok_or("Missing OBS connection port")?;
            Ok(json!({
                "effect": if enabled {"connect"} else {"disconnect"},
                "useDefaultHost": flag(root,"trimmedHostEmpty")?,
                "port": port.clamp(1,65535),
                "enabled": enabled,
                "autoReconnect": flag(root,"autoReconnect")?,
                "passwordIntent": if flag(root,"passwordPresent")? {"write"} else {"delete"}
            }))
        }
        Some("load") => {
            let enabled = root["enabled"].as_bool().unwrap_or(false);
            Ok(json!({
                "effect": if enabled {"connect"} else {"ignore"},
                "useDefaultHost": !flag(root,"hostPresent")?,
                // Old load path deliberately does not use save-time clamping.
                "port": root["port"].as_i64().unwrap_or(DEFAULT_PORT),
                "enabled": enabled,
                "autoReconnect": root["autoReconnect"].as_bool().unwrap_or(true)
            }))
        }
        _ => Err("Unknown OBS connection preferences policy stage".into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn save_clamps_and_selects_host_and_storage_intent() {
        let p = plan(&json!({"stage":"save","enabled":false,"port":-9,
            "trimmedHostEmpty":true,"autoReconnect":false,"passwordPresent":true}))
        .unwrap();
        assert_eq!(
            p,
            json!({"effect":"disconnect","useDefaultHost":true,"port":1,
            "enabled":false,"autoReconnect":false,"passwordIntent":"write"})
        );
        let p = plan(
            &json!({"stage":"save","enabled":true,"port":9223372036854775807_i64,
            "trimmedHostEmpty":false,"autoReconnect":true,"passwordPresent":false}),
        )
        .unwrap();
        assert_eq!(
            p,
            json!({"effect":"connect","useDefaultHost":false,"port":65535,
            "enabled":true,"autoReconnect":true,"passwordIntent":"delete"})
        );
    }

    #[test]
    fn load_preserves_present_but_invalid_old_values() {
        let defaults = plan(&json!({"stage":"load","hostPresent":false})).unwrap();
        assert_eq!(
            defaults,
            json!({"effect":"ignore","useDefaultHost":true,"port":4455,
            "enabled":false,"autoReconnect":true})
        );
        let preserved = plan(&json!({"stage":"load","hostPresent":true,"port":-17,
            "enabled":true,"autoReconnect":false}))
        .unwrap();
        assert_eq!(
            preserved,
            json!({"effect":"connect","useDefaultHost":false,"port":-17,
            "enabled":true,"autoReconnect":false})
        );
    }
}
