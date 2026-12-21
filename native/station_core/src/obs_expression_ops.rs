//! Generic OBS value operations. Host supplies typed leaves and random draws.
use serde_json::{json, Value};

#[cfg(test)]
mod tests {
    use super::*;

    fn u(s: &str) -> Value {
        json!(s.encode_utf16().collect::<Vec<_>>())
    }
    fn operand(s: &str) -> Value {
        json!({"text":u(s)})
    }

    #[test]
    fn expression_ops_keep_legacy_result_shapes_and_request_random_entropy_only_when_needed() {
        let call = |op: &str, left: &str, right: &str, mode: Option<&str>| {
            eval(&json!({"operation":u(op),"operator":mode.map(u),
                "left":operand(left),"right":operand(right)}))
            .unwrap()["value"]
                .clone()
        };
        assert_eq!(call("round", "-0.5", "", None), -1);
        assert_eq!(
            call("round", "Infinity", "", None)["error"],
            "Infinity or NaN toInt"
        );
        assert_eq!(call("modulo", "-8.5", "2", None)["double"], "1.5");
        assert!(call("arithmetic", "5", "0", Some("divide")).is_null());
        assert_eq!(call("boolean", " TrUe ", "FALSE", Some("or")), true);
        assert_eq!(call("contains", "hello", "", None), true);
        assert_eq!(call("length", "😀", "", None), 1);
        assert_eq!(call("random", "-0.0", "0.0", None)["double"], "-0");
        assert_eq!(call("random", "3", "5", None)["drawIntBelow"], 3);
        assert_eq!(call("random", "3", "5.5", None)["drawUnit"], true);
        assert_eq!(
            eval(&json!({"operation":u("random"),"left":operand("3"),
            "right":operand("5"),"drawInt":2}))
            .unwrap()["value"],
            5
        );
    }
}

fn units(v: &Value) -> Vec<u16> {
    v.as_array()
        .into_iter()
        .flatten()
        .filter_map(|v| v.as_u64().and_then(|n| u16::try_from(n).ok()))
        .collect()
}

fn decoded(v: &Value) -> String {
    String::from_utf16(&units(v)).unwrap_or_default()
}

fn operand_number(v: &Value) -> Option<f64> {
    if let Some(raw) = v["number"].as_str() {
        return super::condition_number(raw);
    }
    String::from_utf16(&units(&v["text"]))
        .ok()
        .as_deref()
        .and_then(super::condition_number)
}

fn operand_bool(v: &Value) -> Option<bool> {
    if let Some(value) = v["boolean"].as_bool() {
        return Some(value);
    }
    let text = super::obs_dynamic_compare::trim_lower(&units(&v["text"]));
    match String::from_utf16(&text).ok()?.as_str() {
        "true" => Some(true),
        "false" => Some(false),
        _ => None,
    }
}

fn double(value: f64) -> Value {
    let text = if value.is_nan() {
        "NaN".to_owned()
    } else if value == f64::INFINITY {
        "Infinity".to_owned()
    } else if value == f64::NEG_INFINITY {
        "-Infinity".to_owned()
    } else {
        value.to_string()
    };
    json!({"double":text})
}

fn integer(value: f64) -> Value {
    if value.is_finite() {
        json!(value as i64)
    } else {
        json!({"error":"Infinity or NaN toInt"})
    }
}

fn dart_min_max(a: f64, b: f64) -> (f64, f64) {
    if a.is_nan() || b.is_nan() {
        (f64::NAN, f64::NAN)
    } else if a == 0.0 && b == 0.0 {
        let min = if a.is_sign_negative() || b.is_sign_negative() {
            -0.0
        } else {
            0.0
        };
        let max = if a.is_sign_positive() || b.is_sign_positive() {
            0.0
        } else {
            -0.0
        };
        (min, max)
    } else if a < b {
        (a, b)
    } else {
        (b, a)
    }
}

fn random(root: &Value, a: Option<f64>, b: Option<f64>) -> Result<Value, String> {
    let (Some(a), Some(b)) = (a, b) else {
        return Ok(Value::Null);
    };
    let (low, high) = dart_min_max(a, b);
    if low == high {
        return Ok(double(low));
    }
    if low == low.round() && high == high.round() {
        if !low.is_finite() || !high.is_finite() {
            return Ok(json!({"error":"Infinity or NaN toInt"}));
        }
        let min = low as i64;
        let span = (high as i64).wrapping_sub(min).wrapping_add(1);
        return match root["drawInt"].as_i64() {
            Some(draw) if span > 0 && draw >= 0 && draw < span => Ok(json!(min.wrapping_add(draw))),
            Some(_) => Err("Invalid OBS integer random draw".into()),
            None => Ok(json!({"drawIntBelow":span})),
        };
    }
    match root["drawUnit"].as_str().and_then(super::condition_number) {
        Some(draw) if (0.0..1.0).contains(&draw) => Ok(double(low + draw * (high - low))),
        Some(_) => Err("Invalid OBS fractional random draw".into()),
        None => Ok(json!({"drawUnit":true})),
    }
}

pub(super) fn eval(root: &Value) -> Result<Value, String> {
    let op = decoded(&root["operation"]);
    let tag = decoded(&root["operator"]);
    let has_tag = !root["operator"].is_null();
    let default = |value| if has_tag { tag.as_str() } else { value };
    let first = &root["left"];
    let second = &root["right"];
    let left = || operand_number(first);
    let right = || operand_number(second);
    let result = match op.as_str() {
        "arithmetic" => match (left(), right()) {
            (Some(a), Some(b)) => match default("add") {
                "add" => double(a + b),
                "subtract" => double(a - b),
                "multiply" => double(a * b),
                "divide" if b != 0.0 => double(a / b),
                _ => Value::Null,
            },
            _ => Value::Null,
        },
        "modulo" => match (left(), right()) {
            (Some(a), Some(b)) if b != 0.0 => {
                let rem = a % b;
                double(if rem == 0.0 {
                    0.0
                } else if rem < 0.0 {
                    rem + b.abs()
                } else {
                    rem
                })
            }
            _ => Value::Null,
        },
        "round" => left().map_or(Value::Null, |n| integer(n.round())),
        "math" => left().map_or(Value::Null, |n| match default("abs") {
            "abs" => double(n.abs()),
            "floor" => integer(n.floor()),
            "ceil" => integer(n.ceil()),
            "sqrt" if !(n < 0.0) => double(n.sqrt()),
            "sin" => double((n * std::f64::consts::PI / 180.0).sin()),
            "cos" => double((n * std::f64::consts::PI / 180.0).cos()),
            "tan" => double((n * std::f64::consts::PI / 180.0).tan()),
            "ln" if !(n <= 0.0) => double(n.ln()),
            "log10" if !(n <= 0.0) => double(n.ln() / std::f64::consts::LN_10),
            "pow10" => double(10.0_f64.powf(n)),
            _ => Value::Null,
        }),
        "random" => random(root, left(), right())?,
        "join" => {
            let mut text = units(&first["text"]);
            text.extend(units(&second["text"]));
            json!({"text":text})
        }
        "length" => json!(char::decode_utf16(units(&first["text"])).count()),
        "contains" if !first.is_null() && !second.is_null() => {
            let hay = units(&first["text"]);
            let needle = units(&second["text"]);
            json!(needle.is_empty() || hay.windows(needle.len()).any(|part| part == needle))
        }
        "boolean" => match (operand_bool(first), operand_bool(second)) {
            (Some(a), Some(b)) => match default("and") {
                "and" => json!(a && b),
                "or" => json!(a || b),
                _ => Value::Null,
            },
            _ => Value::Null,
        },
        "not" => operand_bool(first).map_or(Value::Null, |b| json!(!b)),
        _ => Value::Null,
    };
    Ok(json!({"value":result}))
}
