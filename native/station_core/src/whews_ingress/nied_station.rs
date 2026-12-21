use serde_json::{json, Value};

fn number(value: &Value) -> Option<f64> {
    let number = value.as_f64().or_else(|| {
        let text = super::trim(value.as_str()?);
        if !text
            .bytes()
            .all(|b| b.is_ascii_digit() || b".+-eE".contains(&b))
        {
            return None;
        }
        text.parse::<f64>().ok()
    })?;
    number.is_finite().then_some(number)
}

fn values(frame: &Value, count: usize, low: f64, high: f64) -> Option<Vec<f64>> {
    let items = frame.as_array()?;
    if items.len() != count {
        return None;
    }
    items
        .iter()
        .map(|value| {
            let n = number(value)?;
            (n >= low && n <= high).then_some(n)
        })
        .collect()
}

pub(super) fn project(input: &Value, kma: bool) -> Value {
    if input["mode"] == "clearPublished" {
        return json!({"clear": !kma && input["hasTime"] == true && input["published"] == true});
    }
    if input["mode"] == "metadataGenerationCapability" {
        return json!({"version": 1});
    }
    if input["mode"] == "metadata" {
        let rows = input["stations"]
            .as_array()
            .filter(|rows| !rows.is_empty())
            .and_then(|rows| {
                rows.iter()
                    .map(|row| {
                        let lat = number(&row["latitude"])?;
                        let lng = number(&row["longitude"])?;
                        ((-90.0..=90.0).contains(&lat) && (-180.0..=180.0).contains(&lng))
                            .then_some([lat, lng])
                    })
                    .collect::<Option<Vec<_>>>()
            });
        return rows.map_or(Value::Null, |rows| {
            let same = input["previous"].as_array().is_some_and(|old| {
                old.len() == rows.len()
                    && old
                        .iter()
                        .zip(&rows)
                        .all(|(a, b)| a[0].as_f64() == Some(b[0]) && a[1].as_f64() == Some(b[1]))
            });
            json!({"coordinates": rows, "changed": !same})
        });
    }
    if input["mode"] != "observation" {
        return Value::Null;
    }
    let obs = &input["data"];
    let result = || {
        let count = usize::try_from(input["count"].as_u64()?).ok()?;
        if count == 0 {
            return None;
        }
        let text = match &obs["timestamp"] {
            Value::String(s) => s.to_owned(),
            Value::Number(n) => n.to_string(),
            _ => return None,
        };
        let date = super::generic_clock::station_instant(&text, if kma { 540 } else { 480 })?;
        let primary = if kma {
            values(&obs["mmi"], count, -3.0, 11.0)
        } else {
            values(&obs["shindo"], count, -3.0, 7.0)
        }?;
        let pga = values(&obs["pga"], count, 0.0, f64::INFINITY).unwrap_or_default();
        let pgv = values(&obs["pgv"], count, 0.0, f64::INFINITY).unwrap_or_default();
        Some(json!({"time":date,"values":primary,"pga":pga,"pgv":pgv}))
    };
    result().unwrap_or(Value::Null)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn optional_fault_does_not_delete_valid_nied_primary_values() {
        let data = json!({"mode":"observation","count":1,"data":{
            "timestamp":"2026-09-08T19:47:11+09:00","shindo":["-3"],"pga":[-1],"pgv":[34]
        }});
        let v = project(&data, false);
        assert_eq!(v["values"], json!([-3.0]));
        assert_eq!(v["pga"], json!([]));
        assert_eq!(v["pgv"], json!([34.0]));
        assert_eq!(v["time"]["sourceMinutes"], json!(0));
    }
}

/// NIED observation watchdog clock policy. Operation zero is an ordinary arm;
/// operation one is the timer callback. A positive result is the next delay in
/// microseconds; zero is the old clear-and-reconnect outcome.
#[no_mangle]
pub extern "C" fn rq_whews_nied_observation_watch_clock_v1(
    operation: u8,
    now_us: i64,
    deadline_us: i64,
) -> i64 {
    match operation {
        0 => 90_000_000,
        1 if now_us.saturating_sub(deadline_us) > 5_000_000 => 20_000_000,
        1 => 0,
        _ => -1,
    }
}

#[cfg(test)]
#[test]
fn watchdog_late_callback_boundary_keeps_legacy_retry() {
    assert_eq!(
        rq_whews_nied_observation_watch_clock_v1(0, 0, 0),
        90_000_000
    );
    assert_eq!(
        rq_whews_nied_observation_watch_clock_v1(1, 95_000_000, 90_000_000),
        0
    );
    assert_eq!(
        rq_whews_nied_observation_watch_clock_v1(1, 95_000_001, 90_000_000),
        20_000_000
    );
}

#[no_mangle]
pub extern "C" fn rq_whews_station_ingress_after_v1(
    candidate_us: i64,
    previous_us: i64,
    has_previous: u8,
) -> u8 {
    u8::from(has_previous == 0 || candidate_us > previous_us)
}
