//! Ordered Windows OBS wire plans; Dart executes requests and decodes the
//! tagged UTF-16 arguments without changing their meaning or field order.
use serde_json::{Value, json};

fn units(input: &Value) -> Result<Vec<u16>, String> {
    input
        .as_array()
        .ok_or("Expected OBS UTF-16 argument")?
        .iter()
        .map(|unit| {
            unit.as_u64()
                .and_then(|n| u16::try_from(n).ok())
                .ok_or_else(|| "Invalid OBS UTF-16 unit".into())
        })
        .collect()
}

fn text(input: &Value) -> Result<Value, String> {
    Ok(json!({"utf16":units(input)?}))
}

fn request(name: &str, rows: Value) -> Value {
    json!({"effect":"request","request":name,"rows":rows})
}

fn parse_scene_id(raw: &Value) -> Option<i64> {
    match raw["kind"].as_str()? {
        "int" => raw["value"].as_i64(),
        "double" => raw["value"].as_f64().map(|v| v as i64),
        "text" => {
            let units = units(&raw["value"]).ok()?;
            let source = String::from_utf16(super::obs_template_refs::trim(&units)).ok()?;
            let (negative, body) = if let Some(text) = source.strip_prefix('-') {
                (true, text)
            } else {
                (false, source.strip_prefix('+').unwrap_or(&source))
            };
            if let Some(hex) = body.strip_prefix("0x").or_else(|| body.strip_prefix("0X")) {
                if hex.is_empty() || !hex.bytes().all(|c| c.is_ascii_hexdigit()) {
                    return None;
                }
                let parsed = u64::from_str_radix(hex, 16).ok()?;
                return if negative {
                    (parsed <= (1_u64 << 63)).then_some((parsed as i64).wrapping_neg())
                } else {
                    Some(parsed as i64)
                };
            }
            if body.is_empty() || !body.bytes().all(|c| c.is_ascii_digit()) {
                return None;
            }
            source.parse().ok()
        }
        _ => None,
    }
}

pub(super) fn plan(root: &Value) -> Result<Value, String> {
    match root["action"].as_str() {
        Some("split") => Ok(request("SplitRecordFile", Value::Null)),
        Some("chapter") => {
            let chapter = if root["name"].is_null() {
                Vec::new()
            } else {
                units(&root["name"])?
            };
            let trimmed = super::obs_template_refs::trim(&chapter);
            Ok(request(
                "CreateRecordChapter",
                if trimmed.is_empty() {
                    json!([])
                } else {
                    json!([["chapterName",{"utf16":trimmed}]])
                },
            ))
        }
        Some("text") => Ok(request(
            "SetInputSettings",
            json!([
                ["inputName",text(&root["input"])?],
                ["inputSettings",{"rows":[["text",text(&root["text"])?]]}],
                ["overlay",true]
            ]),
        )),
        Some("programScene") => Ok(request(
            "SetCurrentProgramScene",
            json!([["sceneName", text(&root["name"])?]]),
        )),
        Some("lookupSceneItem") => Ok(request(
            "GetSceneItemId",
            json!([
                ["sceneName", text(&root["scene"])?],
                ["sourceName", text(&root["source"])?]
            ]),
        )),
        Some("setSceneItem") => {
            if root["id"]["kind"] == "nonfinite" {
                return Ok(json!({"effect":"unsupported","request":"GetSceneItemId",
                    "comment":"Infinity or NaN toInt"}));
            }
            let Some(id) = parse_scene_id(&root["id"]) else {
                return Ok(
                    json!({"effect":"error","request":"GetSceneItemId","code":600,
                    "comment":"OBS did not return a scene item ID."}),
                );
            };
            let enabled = root["enabled"]
                .as_bool()
                .ok_or("Missing OBS scene-item flag")?;
            Ok(request(
                "SetSceneItemEnabled",
                json!([
                    ["sceneName", text(&root["scene"])?],
                    ["sceneItemId", id],
                    ["sceneItemEnabled", enabled]
                ]),
            ))
        }
        _ => Err("Unknown OBS output wire action".into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn u(s: &str) -> Value {
        json!(s.encode_utf16().collect::<Vec<_>>())
    }

    #[test]
    fn text_and_chapter_preserve_exact_shape_and_utf16() {
        assert_eq!(
            plan(&json!({"action":"split"})).unwrap()["rows"],
            Value::Null
        );
        assert_eq!(
            plan(&json!({"action":"chapter","name":u("\u{FEFF} \t")})).unwrap()["rows"],
            json!([])
        );
        assert_eq!(
            plan(&json!({"action":"chapter","name":u(" \u{00a0}标题\n ")})).unwrap()["rows"],
            json!([["chapterName",{"utf16":u("标题")}]])
        );
        assert_eq!(
            plan(&json!({"action":"text","input":u("  OCR "), "text":[0xd800,0,0xdc00]})).unwrap()
                ["rows"],
            json!([["inputName",{"utf16":u("  OCR ")}],["inputSettings",{"rows":[["text",{"utf16":[0xd800,0,0xdc00]}]]}],["overlay",true]])
        );
    }

    #[test]
    fn scene_id_compatibility_matches_dart_integer_edges() {
        for (raw, expected) in [
            (
                json!({"kind":"text","value":u(" +0xFFFFFFFFFFFFFFFF ")}),
                Some(-1),
            ),
            (
                json!({"kind":"text","value":u("-0x8000000000000000")}),
                Some(i64::MIN),
            ),
            (
                json!({"kind":"text","value":u("-0x8000000000000001")}),
                None,
            ),
            (
                json!({"kind":"text","value":u("9223372036854775808")}),
                None,
            ),
            (json!({"kind":"text","value":u("0X2a")}), Some(42)),
            (json!({"kind":"double","value":-42.98}), Some(-42)),
            (json!({"kind":"double","value":f64::MAX}), Some(i64::MAX)),
            (json!({"kind":"empty"}), None),
        ] {
            let result = plan(&json!({"action":"setSceneItem","id":raw,"scene":u("scene"),
                "enabled":false}))
            .unwrap();
            match expected {
                Some(id) => assert_eq!(
                    result["rows"],
                    json!([["sceneName",{"utf16":u("scene")}],["sceneItemId",id],["sceneItemEnabled",false]])
                ),
                None => assert_eq!(result["code"], 600),
            }
        }
    }
}
