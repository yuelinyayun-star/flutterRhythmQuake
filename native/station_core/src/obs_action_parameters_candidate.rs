//! OBS action parameters after the existing template renderer. Ordered rows
//! preserve the Dart insertion/replace rules and malformed UTF-16 code units.
use serde_json::{Value, json};

fn code_units(value: &Value) -> Result<Vec<u16>, String> {
    value
        .as_array()
        .ok_or("Missing OBS action parameter text")?
        .iter()
        .map(|unit| {
            unit.as_u64()
                .and_then(|n| u16::try_from(n).ok())
                .ok_or_else(|| "Invalid OBS action parameter text unit".into())
        })
        .collect()
}

fn name(s: &str) -> Vec<u16> {
    s.encode_utf16().collect()
}

type Rows = Vec<(Vec<u16>, Vec<u16>)>;
fn rows(value: &Value) -> Result<Rows, String> {
    value
        .as_array()
        .ok_or("Missing OBS action parameters")?
        .iter()
        .map(|row| {
            let row = row
                .as_array()
                .filter(|v| v.len() == 2)
                .ok_or("Invalid OBS action parameter row")?;
            Ok((code_units(&row[0])?, code_units(&row[1])?))
        })
        .collect()
}

fn field(rows: &Rows, key: &str) -> Option<Vec<u16>> {
    let key = name(key);
    rows.iter()
        .find(|(name, _)| name == &key)
        .map(|(_, value)| value.clone())
}

fn insert(rows: &mut Rows, key: &str, value: Vec<u16>) {
    let key = name(key);
    if let Some((_, previous)) = rows.iter_mut().find(|(name, _)| name == &key) {
        *previous = value;
    } else {
        rows.push((key, value));
    }
}

pub(super) fn plan(root: &Value) -> Result<Value, String> {
    let mut rows = rows(&root["rows"])?;
    let action = root["action"].as_str().unwrap_or("");
    if rows.is_empty() {
        return Ok(json!({"effect":"return","rows":rows}));
    }
    match (root["step"].as_str(), action) {
        (Some("plan"), "setTextSourceText" | "setSceneItemEnabled") => {
            let (kind, value) = if action == "setTextSourceText" {
                (
                    field(&rows, "textKind").unwrap_or_else(|| name("literal")),
                    field(&rows, "textValue")
                        .or_else(|| field(&rows, "text"))
                        .unwrap_or_default(),
                )
            } else {
                (
                    field(&rows, "enabledKind").unwrap_or_else(|| name("literal")),
                    field(&rows, "enabledValue").unwrap_or_else(|| name("true")),
                )
            };
            Ok(json!({"effect":"resolve","kind":kind,"value":value}))
        }
        (Some("plan"), _) => Ok(json!({"effect":"return","rows":rows})),
        (Some("finish"), "setTextSourceText") => {
            insert(&mut rows, "text", code_units(&root["valueText"])?);
            Ok(json!({"effect":"return","rows":rows}))
        }
        (Some("finish"), "setSceneItemEnabled") => {
            let decision = super::obs_stack_plan::scene_item_enabled(&root["value"])?;
            let enabled = decision["enabled"]
                .as_bool()
                .ok_or("Missing OBS scene action decision")?;
            insert(
                &mut rows,
                "enabled",
                name(if enabled { "true" } else { "false" }),
            );
            Ok(json!({"effect":"return","rows":rows}))
        }
        _ => Err("Unsupported OBS action parameter step".into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn row(k: &str, v: &str) -> (Vec<u16>, Vec<u16>) {
        (name(k), name(v))
    }
    #[test]
    fn text_defaults_empty_override_and_preserves_positions() {
        let orig = vec![
            row("text", "fallback"),
            row("inputName", "i"),
            row("textValue", ""),
            row("textKind", ""),
        ];
        let plan_result =
            plan(&json!({"step":"plan","action":"setTextSourceText","rows":orig})).unwrap();
        assert_eq!(
            plan_result,
            json!({"effect":"resolve","kind":[],"value":[]})
        );
        let mut expected = orig.clone();
        expected[0].1 = vec![0xd800];
        assert_eq!(plan(&json!({"step":"finish","action":"setTextSourceText","rows":orig,"valueText":[0xd800]})).unwrap()["rows"],json!(expected));
    }

    #[test]
    fn enabled_defaults_ignore_existing_enabled_unless_resolved() {
        let base = vec![row("enabled", "false"), row("sceneName", "scene")];
        assert_eq!(
            plan(&json!({"step":"plan","action":"setSceneItemEnabled","rows":base})).unwrap()["value"],
            json!(name("true"))
        );
        let expected = vec![row("enabled", "true"), row("sceneName", "scene")];
        assert_eq!(plan(&json!({"step":"finish","action":"setSceneItemEnabled","rows":base,"value":{"text":[0xfeff,84,114,85,101,0xa0]}})).unwrap()["rows"],json!(expected));
        assert_eq!(
            plan(&json!({"step":"plan","action":"setSceneItemEnabled","rows":[]})).unwrap(),
            json!({"effect":"return","rows":[]})
        );
    }
}
