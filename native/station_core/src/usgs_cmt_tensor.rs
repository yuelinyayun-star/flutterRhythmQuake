use serde_json::Value;

#[derive(Clone, Copy)]
enum Weight {
    Int(i64),
    Float(f64),
}

fn weight(tensor: &Value) -> Option<Weight> {
    match tensor.as_object()?.get("preferredWeight") {
        None | Some(Value::Null) => Some(Weight::Int(0)),
        Some(Value::Number(n)) => n
            .as_i64()
            .map(Weight::Int)
            .or_else(|| n.as_f64().map(Weight::Float)),
        _ => None,
    }
}

fn at_least(a: Weight, b: Weight) -> bool {
    match (a, b) {
        (Weight::Int(a), Weight::Int(b)) => a >= b,
        (Weight::Float(a), Weight::Float(b)) => a >= b,
        (Weight::Int(a), Weight::Float(b)) => {
            if b >= 9_223_372_036_854_775_808.0 {
                return false;
            }
            if b <= -9_223_372_036_854_775_808.0 {
                return true;
            }
            let n = b as i64;
            a > n || (a == n && b.fract() <= 0.0)
        }
        (Weight::Float(a), Weight::Int(b)) => {
            if a >= 9_223_372_036_854_775_808.0 {
                return true;
            }
            if a < -9_223_372_036_854_775_808.0 {
                return false;
            }
            let n = a as i64;
            n > b || (n == b && a.fract() >= 0.0)
        }
    }
}

/// Nonnegative return: packed source row index and reviewed bit.
/// -1 is absent, -2 malformed. In Dart a singleton never enters reduce.
fn choose(tensors: &Value) -> i64 {
    let Some(rows) = tensors.as_array() else {
        return -2;
    };
    if rows.is_empty() {
        return -1;
    }
    let mut selected = 0;
    for index in 1..rows.len() {
        let (Some(current), Some(next)) = (weight(&rows[selected]), weight(&rows[index])) else {
            return -2;
        };
        if !at_least(current, next) {
            selected = index;
        }
    }
    let Some(tensor) = rows[selected].as_object() else {
        return -2;
    };
    let properties = match tensor.get("properties") {
        None | Some(Value::Null) => return -1,
        Some(Value::Object(properties)) => properties,
        _ => return -2,
    };
    let read = |name: &str| {
        properties
            .get(name)
            .and_then(Value::as_str)
            .unwrap_or_default()
    };
    let reviewed = read("review-status").eq_ignore_ascii_case("reviewed")
        || read("evaluation-status").eq_ignore_ascii_case("reviewed")
        || read("evaluation-status").eq_ignore_ascii_case("confirmed");
    let Ok(index) = i64::try_from(selected) else {
        return -2;
    };
    index
        .checked_mul(2)
        .map_or(-2, |n| n + if reviewed { 1 } else { 0 })
}

#[no_mangle]
pub unsafe extern "C" fn rq_usgs_cmt_tensor_policy_v1(bytes: *const u8, len: usize) -> i64 {
    if bytes.is_null() || len == 0 || len > isize::MAX as usize {
        return -2;
    }
    std::panic::catch_unwind(|| {
        let body = unsafe { std::slice::from_raw_parts(bytes, len) };
        serde_json::from_slice::<Value>(body).map_or(-2, |v| choose(&v))
    })
    .unwrap_or(-2)
}

/// Independent USGS CMT scheduler and admission policy.
/// Known callers pass only valid phases; negative means invalid protocol.
#[no_mangle]
pub extern "C" fn rq_usgs_cmt_lifecycle_v1(phase: u8, a: i64, b: i64) -> i64 {
    match phase {
        0 | 3 => (a == 0) as i64, // inactive timer / not in flight
        1 => 300_000,
        2 => 15_000,
        4 => (a == b) as i64, // generation is still valid
        5 => (a == 200) as i64,
        6 => (a > 0) as i64, // directory nonempty / detail rows to publish
        _ => -1,
    }
}

#[cfg(test)]
mod lifecycle_tests {
    use super::rq_usgs_cmt_lifecycle_v1 as rule;

    #[test]
    fn old_cmt_schedule_and_status_contract() {
        assert_eq!(rule(0, 0, 0), 1);
        assert_eq!(rule(0, 1, 0), 0);
        assert_eq!(rule(1, 0, 0), 300_000);
        assert_eq!(rule(2, 0, 0), 15_000);
        assert_eq!(rule(3, 1, 0), 0);
        assert_eq!(rule(3, 0, 0), 1);
        assert_eq!(rule(4, 1, 0), 0);
        assert_eq!(rule(4, 1, 1), 1);
        assert_eq!(rule(5, 201, 0), 0);
        assert_eq!(rule(5, 200, 0), 1);
        assert_eq!(rule(6, 0, 0), 0);
        assert_eq!(rule(6, 1, 0), 1);
        assert_eq!(rule(99, 0, 0), -1);
    }
}
