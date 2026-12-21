use serde_json::{json, Value};

pub(super) fn project(wire: &Value) -> Option<Value> {
    let raw = &wire["data"];
    if !raw.is_object() {
        return None;
    }
    let source = wire["source"].as_str()?;
    let title = match source {
        "hko" => {
            let suffix = match raw["verify"].as_str() {
                Some("Y" | "已核实") => "已核实",
                Some("N" | "待核实") => "待核实",
                _ => "",
            };
            format!("香港天文台地震情报{suffix}")
        }
        "emsc" => "EMSC 地震情报".into(),
        "bcsf" => "BCSF 地震情报".into(),
        "gfz" => "GFZ 地震信息".into(),
        "usp" => "USP 地震信息".into(),
        "beijing" => "北京地震局地震信息".into(),
        "yunnan" => "云南地震局地震信息".into(),
        "ningxia" => "宁夏地震局地震信息".into(),
        _ => return None,
    };
    // These old source adapters share the non-EEW EMSC catalog field
    // contract, apart from their title/source and the public host.
    let mut out = super::project_emsc_catalog(raw);
    out["title"] = json!(title);
    out["source"] = json!(source);
    for (selector, key) in [("originKey", "originTime"), ("reportKey", "reportTime")] {
        let clock = out[selector]
            .as_str()
            .map(|field| Value::String(super::jma53_text(&raw[field])))
            .and_then(|text| super::generic_clock::parse(&text))
            .unwrap_or(Value::Null);
        out[key] = clock;
    }
    Some(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn specialized_clock_keeps_first_nonnull_even_if_invalid() {
        let input = json!({"source": "hko", "data": {
            "verify":"Y", "originTime": "", "shockTime":"2026-09-17",
            "createTime": "bad", "updateTime": "2026-09-17"
        }});
        let result = project(&input).unwrap();
        assert_eq!(result["title"], "香港天文台地震情报已核实");
        assert_eq!(result["originTime"], Value::Null);
        assert_eq!(result["reportTime"], Value::Null);
        assert!(project(&json!({"source":"invalid","data":{}})).is_none());
    }
}
