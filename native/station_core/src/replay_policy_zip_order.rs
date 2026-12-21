//! Stable indexed report ordering during ZIP package construction, not playback.
use serde_json::Value;

pub(super) fn order(input: &Value) -> Result<Value, String> {
    let bad = || String::from("Invalid ZIP report ordering request");
    let rows = input["rows"].as_array().ok_or_else(bad)?;
    if rows.is_empty() || rows.len() > 1_000 {
        return Err(bad());
    }
    let mut keyed = Vec::with_capacity(rows.len());
    for (i, row) in rows.iter().enumerate() {
        let row = row.as_array().filter(|row| row.len() == 3).ok_or_else(bad)?;
        keyed.push((
            row[0].as_i64().ok_or_else(bad)?,
            row[1].as_bool().ok_or_else(bad)?,
            row[2].as_i64().ok_or_else(bad)?,
            i,
        ));
    }
    keyed.sort_unstable();
    Ok(Value::Array(
        keyed.into_iter().map(|(_, _, _, i)| Value::from(i)).collect(),
    ))
}

#[cfg(test)]
mod tests {
    use super::order;
    use serde_json::json;

    #[test]
    fn report_order_prioritizes_time_cancel_sequence_then_original_index() {
        let request = json!({"rows": [
            [10, true, 1], [10, false, 2], [9, true, 9],
            [10, false, 2], [10, false, 1], [10, false, 0]
        ]});
        assert_eq!(order(&request).unwrap(), json!([2, 5, 4, 1, 3, 0]));
        assert!(order(&json!({"rows": []})).is_err());
        assert!(order(&json!({"rows": [[10, true, "1"]]})).is_err());
    }
}
