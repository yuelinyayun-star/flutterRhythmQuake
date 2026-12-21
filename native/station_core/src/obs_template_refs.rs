//! Preserve OBS variable/template semantics over Dart UTF-16 code units.
use serde_json::{json, Value};

#[cfg(test)]
mod tests {
    use super::*;

    fn u(s: &str) -> Value {
        json!(s.encode_utf16().collect::<Vec<_>>())
    }

    #[test]
    fn old_templates_preserve_typed_exact_and_unmatched_chunks() {
        let request = |mode: &str, source: &str| {
            json!({
                "mode":mode,"source":u(source),"names":[u("name"),u(""),u("nullPresent")],
            })
        };
        assert_eq!(
            plan(&request("literal", "\u{feff}{{ name }} ")).unwrap(),
            json!({"kind":"value","index":0})
        );
        assert_eq!(
            plan(&request("literal", "{{ missing }}")).unwrap(),
            json!({"kind":"value","index":null})
        );
        assert_eq!(
            plan(&request("variable", "\n name\u{a0}")).unwrap(),
            json!({"kind":"value","index":0})
        );
        assert_eq!(
            plan(&request(
                "action",
                "{{{name}}}:{{missing}}:{{ }}:{{}}:{{nullPresent}}"
            ))
            .unwrap(),
            json!({"kind":"render","slots":[{"index":0},{"field":u("missing")},{"index":1},{"index":2}]})
        );
        assert_eq!(
            render(&json!({"source":u("{{{name}}}:{{missing}}:{{ }}:{{}}"),
            "values":[u("{{not recursive}}"),null,u("")]}))
            .unwrap(),
            json!({"text":u("{{{not recursive}}}:{{missing}}::{{}}")})
        );
    }
}

fn units(v: &Value) -> Result<Vec<u16>, String> {
    v.as_array()
        .ok_or("Missing OBS reference text")?
        .iter()
        .map(|v| {
            v.as_u64()
                .and_then(|n| u16::try_from(n).ok())
                .ok_or_else(|| "Invalid OBS reference unit".into())
        })
        .collect()
}

pub(super) fn trim(text: &[u16]) -> &[u16] {
    let non_space =
        |&unit: &u16| char::from_u32(unit.into()).is_none_or(|c| !super::condition_space(c));
    let Some(start) = text.iter().position(non_space) else {
        return &[];
    };
    let end = text.iter().rposition(non_space).unwrap_or(start);
    &text[start..=end]
}

struct Reference<'a> {
    start: usize,
    end: usize,
    name: &'a [u16],
}

fn references(text: &[u16]) -> Vec<Reference<'_>> {
    const OPEN: u16 = b'{' as u16;
    const CLOSE: u16 = b'}' as u16;
    let mut i = 0;
    let mut output = Vec::new();
    while i + 1 < text.len() {
        if text[i..].starts_with(&[OPEN, OPEN]) {
            let start = i + 2;
            let end = start
                + text[start..]
                    .iter()
                    .position(|c| *c == OPEN || *c == CLOSE)
                    .unwrap_or(text.len() - start);
            if end > start && text[end..].starts_with(&[CLOSE, CLOSE]) {
                output.push(Reference {
                    start: i,
                    end: end + 2,
                    name: trim(&text[start..end]),
                });
                i = end + 2;
                continue;
            }
        }
        i += 1;
    }
    output
}

pub(super) fn plan(root: &Value) -> Result<Value, String> {
    let source = units(&root["source"])?;
    let names: Vec<Vec<u16>> = root["names"]
        .as_array()
        .ok_or("Missing OBS variable names")?
        .iter()
        .map(units)
        .collect::<Result<_, _>>()?;
    let index = |name: &[u16]| names.iter().position(|row| row == name);
    match root["mode"].as_str() {
        Some("variable") => Ok(json!({"kind":"value","index":index(trim(&source))})),
        Some(mode @ ("literal" | "action")) => {
            if mode == "literal" {
                let trimmed = trim(&source);
                let refs = references(trimmed);
                if let [whole] = refs.as_slice() {
                    if whole.start == 0 && whole.end == trimmed.len() {
                        return Ok(json!({"kind":"value","index":index(whole.name)}));
                    }
                }
            }
            let slots: Vec<_> = references(&source)
                .into_iter()
                .map(|slot| {
                    if let Some(i) = index(slot.name) {
                        json!({"index":i})
                    } else if mode == "action" {
                        json!({"field":slot.name})
                    } else {
                        Value::Null
                    }
                })
                .collect();
            Ok(json!({"kind":"render","slots":slots}))
        }
        _ => Err("Invalid OBS reference mode".into()),
    }
}

pub(super) fn render(root: &Value) -> Result<Value, String> {
    let source = units(&root["source"])?;
    let values = root["values"]
        .as_array()
        .ok_or("Missing OBS replacement values")?;
    let refs = references(&source);
    if refs.len() != values.len() {
        return Err("Mismatched OBS replacement slots".into());
    }
    let mut output = Vec::with_capacity(source.len());
    let mut cursor = 0;
    for (item, value) in refs.into_iter().zip(values) {
        output.extend_from_slice(&source[cursor..item.start]);
        if value.is_null() {
            output.extend_from_slice(&source[item.start..item.end]);
        } else {
            output.extend(units(value)?);
        }
        cursor = item.end;
    }
    output.extend_from_slice(&source[cursor..]);
    Ok(json!({"text":output}))
}
