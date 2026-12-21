use super::fallback;
use serde_json::{json, Value};
use std::collections::HashMap;

fn arr<'a>(v: &'a Value, k: &str) -> Result<&'a Vec<Value>, &'static str> {
    v[k].as_array().ok_or("invalid typhoon source plan rows")
}
fn id(v: &Value) -> Result<&str, &'static str> {
    v.as_str().ok_or("invalid typhoon identifier")
}
fn view(s: &'static str, i: usize) -> Value {
    json!([s, i])
}
fn result(rows: Vec<Value>, details: Vec<usize>, complete: bool, jian: bool) -> Value {
    json!({"do":"render","rows":rows,"details":details,"complete":complete,"jian":jian})
}

/// One compact source transaction: the asynchronous host holds only original
/// typed render objects. Index selection, completeness, prior-row retention,
/// fallback, ordering and raw-cache membership all belong to this owner.
pub(super) fn snapshot(v: &Value) -> Result<Value, &'static str> {
    let previous = arr(v, "previous")?;
    let ids = v.get("ids").and_then(Value::as_array);
    let details = arr(v, "detail")?;
    let mut refs = Vec::new();
    let mut kept = Vec::new();
    let mut published = Vec::new();
    let mut verified = Vec::new();
    let mut complete = ids.is_some();
    let mut prev_by_id = HashMap::<&str, usize>::new();
    for (i, row) in previous.iter().enumerate() {
        prev_by_id.insert(id(&row[0])?, i);
    }
    if let Some(ids) = ids {
        if ids.len() != details.len() {
            return Err("typhoon source plan length");
        }
        for (i, (wanted, row)) in ids.iter().zip(details).enumerate() {
            let wanted = id(wanted)?;
            if row.is_null() {
                complete = false;
                if let Some(&j) = prev_by_id.get(wanted) {
                    if previous[j][1].as_bool() == Some(true) {
                        refs.push(view("previous", j));
                        published.push(id(&previous[j][0])?);
                    }
                }
            } else {
                let actual = id(&row[0])?;
                if row[1].as_bool().ok_or("typhoon active flag")? {
                    refs.push(view("primary", i));
                    published.push(actual);
                    kept.push(i);
                    if let Some(raw_id) = row[2].as_str() {
                        verified.push(raw_id);
                    }
                }
            }
        }
    }
    if complete {
        return Ok(result(refs, kept, true, false));
    }
    if !v.as_object().is_some_and(|m| m.contains_key("backup")) {
        return Ok(json!({"do":"backup"}));
    }
    if v["backup"].is_null() {
        return if ids.is_some() {
            Ok(result(refs, kept, false, false))
        } else {
            Ok(json!({"do":"failure"}))
        };
    }
    let backup = arr(v, "backup")?;
    let backup_ids = backup.iter().map(id).collect::<Result<Vec<_>, _>>()?;
    let old_ids = previous
        .iter()
        .map(|r| id(&r[0]))
        .collect::<Result<Vec<_>, _>>()?;
    let primary = if ids.is_some() {
        json!({"complete":false,"activeIds":v["ids"],"rows":published,"verifiedStringIds":verified})
    } else {
        Value::Null
    };
    let decision = fallback(&json!({"previous":old_ids,"backup":backup_ids,"primary":primary}))?;
    match decision["pick"].as_str() {
        Some("primary") => Ok(result(refs, kept, false, false)),
        Some("previous") => Ok(result(
            (0..previous.len()).map(|j| view("previous", j)).collect(),
            Vec::new(),
            false,
            true,
        )),
        Some("backup") => Ok(result(
            (0..backup.len()).map(|j| view("backup", j)).collect(),
            Vec::new(),
            true,
            true,
        )),
        Some("merged") => {
            let mut merged = Vec::new();
            for loc in arr(&decision, "rows")? {
                let i = loc["index"]
                    .as_u64()
                    .and_then(|n| usize::try_from(n).ok())
                    .ok_or("typhoon fallback index")?;
                match loc["source"].as_str() {
                    Some("backup") if i < backup.len() => merged.push(view("backup", i)),
                    Some("primary") => {
                        merged.push(refs.get(i).ok_or("typhoon retained row index")?.clone())
                    }
                    _ => return Err("typhoon fallback origin"),
                }
            }
            Ok(result(
                merged,
                Vec::new(),
                decision["complete"].as_bool() == Some(true),
                true,
            ))
        }
        _ => Err("typhoon fallback command"),
    }
}
