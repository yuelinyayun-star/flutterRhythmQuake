//! Legacy OBS dynamic comparison; Dart only supplies typed operand values.
#[path = "obs_dart_lowercase.rs"]
mod obs_dart_lowercase;

use serde_json::{json, Value};

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mixed_values_keep_legacy_number_boolean_and_utf16_domains() {
        let text = |s: &str| json!({"text":s.encode_utf16().collect::<Vec<_>>()});
        let yes = |left, right, op: &str| {
            compare(&json!({
                "left":left,"right":right,"operator":op.encode_utf16().collect::<Vec<_>>(),
            }))
            .unwrap()["matches"]
                == true
        };
        assert!(yes(text("1e12"), text("1000000000000"), "equals"));
        assert!(yes(text("NaN"), text("NaN"), "notEquals"));
        assert!(!yes(text("12"), text("2"), "contains"));
        assert!(!yes(
            json!({"text":[116,114,117,101],"boolean":true}),
            json!({"text":[116,114,117,101],"boolean":true}),
            "contains"
        ));
        assert!(yes(
            json!({"text":[116,114,117,101],"boolean":true}),
            text(" True "),
            "equals"
        ));
        assert!(yes(text("  ΟΣ "), text("οσ"), "equals"));
        assert!(!yes(text("ΟΣ"), text("ος"), "equals"));
        assert!(yes(text("İ"), text("i"), "equals"));
        assert!(!yes(text("İ"), text("i\u{307}"), "equals"));
        assert!(yes(text("😀"), json!({"text":[0xd83d]}), "contains"));
        assert!(yes(
            json!({"text":[0xd800,65]}),
            json!({"text":[0xd800,97]}),
            "equals"
        ));
        assert!(!yes(Value::Null, text("no"), "notContains"));
    }
}

struct Operand {
    number: Option<f64>,
    boolean: Option<bool>,
    text: Vec<u16>,
}

fn units(value: &Value) -> Result<Vec<u16>, String> {
    value
        .as_array()
        .ok_or("Missing OBS UTF-16 text")?
        .iter()
        .map(|value| {
            value
                .as_u64()
                .and_then(|n| u16::try_from(n).ok())
                .ok_or_else(|| "Invalid OBS UTF-16 unit".into())
        })
        .collect()
}

impl Operand {
    fn from_wire(value: &Value) -> Result<Option<Self>, String> {
        if value.is_null() {
            return Ok(None);
        }
        let text = units(&value["text"])?;
        let boolean = value["boolean"].as_bool();
        let number = match value["number"].as_str() {
            Some(raw) => Some(super::condition_number(raw).ok_or("Invalid numeric OBS operand")?),
            None => String::from_utf16(&text)
                .ok()
                .as_deref()
                .and_then(super::condition_number),
        };
        Ok(Some(Self {
            number,
            boolean,
            text,
        }))
    }
}

fn lower(code: char) -> char {
    let cp = code as u32;
    let index = obs_dart_lowercase::LOWER_RANGES.partition_point(|row| row.1 < cp);
    if let Some(&(first, last, stride, change)) = obs_dart_lowercase::LOWER_RANGES.get(index) {
        if cp >= first && cp <= last && (cp - first) % stride == 0 {
            return char::from_u32(cp.wrapping_add_signed(change)).unwrap_or(code);
        }
    }
    code
}

pub(super) fn trim_lower(units: &[u16]) -> Vec<u16> {
    let non_space =
        |unit| char::from_u32(u32::from(unit)).is_none_or(|c| !super::condition_space(c));
    let Some(start) = units.iter().position(|&unit| non_space(unit)) else {
        return Vec::new();
    };
    let end = units
        .iter()
        .rposition(|&unit| non_space(unit))
        .unwrap_or(start);
    let mut output = Vec::with_capacity(end - start + 1);
    for item in char::decode_utf16(units[start..=end].iter().copied()) {
        match item {
            Ok(code) => output.extend_from_slice(lower(code).encode_utf16(&mut [0; 2])),
            Err(unpaired) => output.push(unpaired.unpaired_surrogate()),
        }
    }
    output
}

pub(super) fn compare(root: &Value) -> Result<Value, String> {
    let operator = String::from_utf16(&units(&root["operator"])?).unwrap_or_default();
    let left = Operand::from_wire(&root["left"])?;
    let right = Operand::from_wire(&root["right"])?;
    let (Some(left), Some(right)) = (left, right) else {
        return Ok(json!({"matches":false}));
    };
    let matches = if let (Some(left), Some(right)) = (left.number, right.number) {
        match operator.as_str() {
            "equals" => left == right,
            "notEquals" => left != right,
            "greaterThan" => left > right,
            "greaterThanOrEqual" => left >= right,
            "lessThan" => left < right,
            "lessThanOrEqual" => left <= right,
            _ => false,
        }
    } else if let (Some(left), Some(right)) = (left.boolean, right.boolean) {
        match operator.as_str() {
            "equals" => left == right,
            "notEquals" => left != right,
            _ => false,
        }
    } else {
        let left = trim_lower(&left.text);
        let right = trim_lower(&right.text);
        let contains =
            || right.is_empty() || left.windows(right.len()).any(|window| window == right);
        match operator.as_str() {
            "equals" => left == right,
            "notEquals" => left != right,
            "contains" => contains(),
            "notContains" => !contains(),
            _ => false,
        }
    };
    Ok(json!({"matches":matches}))
}
