//! Verified built-in agency report waits; arbitrary OBS scripts stay in Dart.
use super::{parse_double, s, Result, Rule};
use serde_json::{json, Value};

#[derive(Clone)]
pub(super) struct AgencyReportRule {
    pub(super) trigger: String,
    stop_source: &'static str,
    reviewed: bool,
    jma_detail: bool,
    timeout: i64,
    max_seconds: f64,
    max_distance: f64,
}

pub(super) struct ReportWait {
    rule: AgencyReportRule,
    origin_us: Option<i64>,
    location: Option<(f64, f64)>,
}

impl ReportWait {
    pub(super) fn new(rule: AgencyReportRule, event: &Value) -> Self {
        Self {
            rule,
            origin_us: event["originUtcUs"].as_i64(),
            location: coords(event),
        }
    }

    pub(super) fn timeout_ms(&self) -> i64 {
        self.rule.timeout
    }

    pub(super) fn matches(&self, event: &Value) -> bool {
        if event["isEew"] != false
            || event["eventType"] != "earthquake"
            || event["source"].as_str().is_none_or(|source| {
                let source = source.trim();
                source != self.rule.stop_source
                    && !(self.rule.jma_detail && source == "p2pJmaEqlist")
            })
        {
            return false;
        }
        if self.rule.jma_detail
            && event["titleText"]
                .as_str()
                .is_none_or(|title| !title.contains("各地") || !title.contains("震度"))
        {
            return false;
        }
        if self.rule.reviewed && !has_reviewed_marker(event) {
            return false;
        }
        let (Some(left_time), Some(right_time), Some((lat1, lon1)), Some((lat2, lon2))) = (
            event["originUtcUs"].as_i64(),
            self.origin_us,
            coords(event),
            self.location,
        ) else {
            return false;
        };
        if ((left_time.abs_diff(right_time) / 1000) as f64) / 1000. > self.rule.max_seconds {
            return false;
        }
        let dlat = (lat2 - lat1).to_radians();
        let dlon = (lon2 - lon1).to_radians();
        let angle = (dlat / 2.).sin().powi(2)
            + lat1.to_radians().cos() * lat2.to_radians().cos() * (dlon / 2.).sin().powi(2);
        (2. * 6371.0088 * angle.clamp(0., 1.).sqrt().asin()) <= self.rule.max_distance
    }
}

fn has_reviewed_marker(event: &Value) -> bool {
    let text = [
        "rawReviewType",
        "rawInfoTypeName",
        "reportNumText",
        "titleText",
    ]
    .into_iter()
    .filter_map(|key| event[key].as_str())
    .collect::<Vec<_>>()
    .join(" ")
    .to_lowercase();
    text.contains("reviewed") || text.contains("正式")
}

fn coords(event: &Value) -> Option<(f64, f64)> {
    let lat = event["lat"].as_f64()?;
    let lon = event["lng"].as_f64()?;
    ((-90. ..=90.).contains(&lat) && (-180. ..=180.).contains(&lon) && (lat != 0. || lon != 0.))
        .then_some((lat, lon))
}

fn positive(value: &Value, fallback: f64) -> f64 {
    value
        .as_str()
        .and_then(parse_double)
        .filter(|x| x.is_finite() && *x > 0.)
        .unwrap_or(fallback)
}

fn delay(value: &Value, fallback: f64) -> Result<i64> {
    let ms = (positive(value, fallback) * 1000.).round();
    if !ms.is_finite() || !(1. ..9_007_199_254_740_992.).contains(&ms) {
        return Err("Agency recording interval outside supported positive-ms range".into());
    }
    Ok(ms as i64)
}

pub(super) fn read(
    preset: &Value,
    stack: &Value,
    allow_sasmex: bool,
    allow_cea: bool,
    allow_cwa: bool,
    allow_jma: bool,
    allow_other_builtin: bool,
) -> Result<Rule> {
    let raw = stack["blocks"]
        .as_array()
        .ok_or("Missing OBS recording blocks")?;
    let trigger = raw
        .get(3)
        .and_then(|row| row["parameters"]["value"].as_str())
        .ok_or("Missing agency")?;
    let (stop, stop_source, reviewed) = match trigger {
        "jma" if allow_jma => ("jma", "jmaEqlist", false),
        "cwa" if allow_cwa => ("cwa", "cwaEqlist", false),
        "sasmex" if allow_sasmex => ("ssn", "whews_ssn", false),
        "kma" if allow_other_builtin => ("kma", "kmaEqlist", false),
        "shakeAlert" if allow_other_builtin => ("usgs", "usgsEqlist", false),
        "icl" if allow_other_builtin => ("cenc", "cencEqlist", true),
        "cea" | "sichuan" | "fujian" | "chongqing" if allow_cea => ("cenc", "cencEqlist", true),
        _ => return Err("Not an enabled migrated OBS agency".into()),
    };
    let jma_detail = trigger == "jma";
    let blocks: Vec<_> = if jma_detail {
        if raw.len() != 17 || !["各地","震度"].into_iter().enumerate().all(|(i,value)| {
            raw[11+i]["type"] == "inputFieldCondition"
            && raw[11+i]["parameters"] == json!({"family":"unified","field":"title","operator":"contains","value":value})
        }) {
            return Err("Not the built-in detailed JMA stop".into());
        }
        raw.iter()
            .enumerate()
            .filter_map(|(index, row)| (!(11..=12).contains(&index)).then_some(row))
            .collect()
    } else if reviewed {
        if raw.len() != 16
            || raw[11]["type"] != "informationReviewType"
            || raw[11]["parameters"] != json!({"operator":"equals","value":"reviewed"})
        {
            return Err("Not the built-in reviewed CENC stop".into());
        }
        raw.iter()
            .enumerate()
            .filter_map(|(index, row)| (index != 11).then_some(row))
            .collect()
    } else {
        raw.iter().collect()
    };
    let kinds = [
        "unifiedEvent",
        "unifiedPhase",
        "isEew",
        "eewAgency",
        "setValueVariable",
        "setEventVariable",
        "startRecord",
        "waitForUnifiedEvent",
        "isInformation",
        "eventType",
        "informationAgency",
        "sameEarthquakeAsVariable",
        "wait",
        "stopRecord",
        "stopScript",
    ];
    if blocks.len() != kinds.len()
        || blocks
            .iter()
            .zip(kinds)
            .any(|(row, kind)| row["type"] != kind)
    {
        return Err("Not a supported built-in agency rule".into());
    }
    let params = |i: usize| &blocks[i]["parameters"];
    let empty = |i: usize| params(i).is_null() || params(i) == &json!({});
    if ![0, 2, 6, 8, 13, 14].into_iter().all(empty)
        || params(1) != &json!({"operator":"equals","value":"added"})
        || params(3) != &json!({"operator":"equals","value":trigger})
        || params(4) != &json!({"field":"agency","name":"EEW发报机构"})
        || params(5) != &json!({"name":"目标EEW"})
        || params(7)["onTimeout"] != "stopRecord"
        || params(9) != &json!({"operator":"equals","value":"earthquake"})
        || params(10) != &json!({"operator":"equals","value":stop})
        || params(11)["variable"] != "目标EEW"
    {
        return Err("Modified agency rules still belong to the Dart runner".into());
    }
    let mut start = blocks[6].clone();
    start["parameters"] = json!({});
    let mut stop = blocks[13].clone();
    stop["parameters"] = json!({});
    Ok(Rule {
        preset: s(preset, "id")?.into(),
        stack: s(stack, "id")?.into(),
        minimum: 0.,
        duration_ms: delay(&params(12)["seconds"], 1.)?,
        start,
        stop,
        report_wait: Some(AgencyReportRule {
            trigger: trigger.into(),
            stop_source,
            reviewed,
            jma_detail,
            timeout: delay(&params(7)["timeoutSeconds"], 1800.)?,
            max_seconds: positive(&params(11)["maxSeconds"], 300.),
            max_distance: positive(&params(11)["maxDistanceKm"], 300.),
        }),
    })
}
