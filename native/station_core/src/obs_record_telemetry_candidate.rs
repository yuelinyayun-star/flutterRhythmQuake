//! OBS GetRecordStatus telemetry coercion; exact Dart VM int semantics.
use serde_json::{Value, json};

fn trim_vm_space(text: &[u16]) -> &[u16] {
    let is_vm_space = |ch: u16| matches!(ch, 0x09..=0x0d | 0x20 | 0x85 | 0xa0 | 0x1680 | 0x2000..=0x200a | 0x2028 | 0x2029 | 0x202f | 0x205f | 0x3000 | 0xfeff);
    let start = text
        .iter()
        .position(|&ch| !is_vm_space(ch))
        .unwrap_or(text.len());
    let remaining = &text[start..];
    let end = remaining
        .iter()
        .rposition(|&ch| !is_vm_space(ch))
        .map_or(0, |n| n + 1);
    &remaining[..end]
}

fn parse_native(text: &[u16]) -> Option<i64> {
    let raw = trim_vm_space(text);
    let (negative, raw) = match raw {
        [0x2d, digits @ ..] => (true, digits),
        [0x2b, digits @ ..] => (false, digits),
        _ => (false, raw),
    };
    let (hex, digits) = match raw {
        [0x30, 0x58 | 0x78, digits @ ..] => (true, digits),
        _ => (false, raw),
    };
    if digits.is_empty() {
        return None;
    }
    let radix = if hex { 16 } else { 10 };
    let mut magnitude = 0u64;
    for &ch in digits {
        let digit = match ch {
            0x30..=0x39 => ch - 0x30,
            0x41..=0x46 if hex => ch - 0x41 + 10,
            0x61..=0x66 if hex => ch - 0x61 + 10,
            _ => return None,
        };
        magnitude = magnitude
            .checked_mul(radix)?
            .checked_add(u64::from(digit))?;
    }
    if negative {
        match magnitude {
            0x8000_0000_0000_0000 => Some(i64::MIN),
            _ => i64::try_from(magnitude).ok()?.checked_neg(),
        }
    } else if hex {
        Some(magnitude as i64)
    } else {
        i64::try_from(magnitude).ok()
    }
}

fn coerce(shape: &Value) -> Result<i64, String> {
    Ok(match shape["kind"].as_str() {
        Some("int") => shape["value"]
            .as_i64()
            .ok_or("Invalid OBS telemetry integer")?,
        Some("double") => shape["value"]
            .as_f64()
            .ok_or("Invalid OBS telemetry double")? as i64,
        Some("text") => {
            let units = shape["units"]
                .as_array()
                .ok_or("Invalid OBS telemetry text")?
                .iter()
                .map(|unit| {
                    unit.as_u64()
                        .and_then(|n| u16::try_from(n).ok())
                        .ok_or("Invalid OBS telemetry text unit")
                })
                .collect::<Result<Vec<_>, _>>()?;
            parse_native(&units).unwrap_or(0)
        }
        Some("other") => 0,
        _ => return Err("Invalid OBS telemetry shape".into()),
    })
}

pub(super) fn project(root: &Value) -> Result<Value, String> {
    match root["command"].as_str() {
        Some("probe") => Ok(json!({"effect":"probe","version":1})),
        Some("recordQuery")
            if root["duration"]["kind"] == "nonfinite" || root["bytes"]["kind"] == "nonfinite" =>
        {
            Ok(json!({"effect":"nonFinite"}))
        }
        Some("recordQuery") => Ok(
            json!({"effect":"recordTelemetry","durationMs":coerce(&root["duration"])?,"bytes":coerce(&root["bytes"])?}),
        ),
        _ => Err("Unknown OBS record telemetry command".into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn vm_decimal_and_hex_bounds() {
        for (value, expected) in [
            (" 42 ", Some(42)),
            ("\u{feff}42\u{85}", Some(42)),
            ("\u{a0}42\u{b}", Some(42)),
            ("\u{1c}42", None),
            ("\u{200b}42", None),
            ("٤٢", None),
            ("4_2", None),
            ("+0xFFFFFFFFFFFFFFFF", Some(-1)),
            ("-0xFFFFFFFFFFFFFFFF", None),
            ("0x10000000000000000", None),
            ("-0X8000000000000000", Some(i64::MIN)),
            ("+0x8000000000000000", Some(i64::MIN)),
            ("9223372036854775808", None),
            ("-9223372036854775808", Some(i64::MIN)),
            ("-9223372036854775809", None),
        ] {
            assert_eq!(
                parse_native(&value.encode_utf16().collect::<Vec<_>>()),
                expected,
                "{value:?}"
            );
        }
    }
    #[test]
    fn truncated_saturated_and_default_zero() {
        for (raw, expected) in [
            (json!({"kind":"double","value":42.9}), 42),
            (json!({"kind":"double","value":-42.9}), -42),
            (json!({"kind":"double","value":1e30}), i64::MAX),
            (json!({"kind":"double","value":-1e30}), i64::MIN),
            (
                json!({"kind":"int","value":-9007199254740993_i64}),
                -9007199254740993,
            ),
            (json!({"kind":"text","units":[0xd800]}), 0),
            (json!({"kind":"other"}), 0),
        ] {
            assert_eq!(coerce(&raw).unwrap(), expected);
        }
    }
}
