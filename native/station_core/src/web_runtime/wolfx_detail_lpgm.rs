use super::wolfx_cwa::{first, number};
use super::wolfx_detail_feed::{known, project, trimmed};
use crate::unified_event_policy::{absolute, dart_double, fixed, iso_utc};
use serde_json::{json, Value};

fn integer(value: &Value) -> Option<i64> {
    value
        .as_i64()
        .or_else(|| value.as_str().and_then(|s| s.trim().parse().ok()))
        .or_else(|| value.as_f64().filter(|n| n.is_finite()).map(|n| n as i64))
}
fn shindo(value: &Value) -> String {
    known(value).map(|x| x.0).unwrap_or_default()
}
fn scalar(v: &Value) -> String {
    match v {
        Value::Null => "null".into(),
        Value::String(s) => s.clone(),
        v => v.as_f64().map(dart_double).unwrap_or_else(|| v.to_string()),
    }
}

pub(super) fn project_lpgm(row: &Value, snapshot: bool, offset_min: i64) -> Option<Value> {
    let report = &row["report"];
    let obs = &report["observation"];
    let canceled = report["status"] == "cancelled";
    let level = integer(&obs["maxLongPeriod"]).unwrap_or(0);
    if !canceled && !(1..=4).contains(&level) {
        return None;
    }
    let level = if canceled { 0 } else { level };
    let mut regions = Vec::new();
    let mut stations = Vec::new();
    for (index, area) in obs["areas"].as_array().into_iter().flatten().enumerate() {
        let name = trimmed(&area["name"]);
        let rank = integer(&area["lg"]).unwrap_or(0);
        if !name.is_empty() && (1..=4).contains(&rank) {
            regions.push(json!({"name":name,"code":trimmed(&area["code"]),
                "maxLgInt":rank,"maxInt":shindo(&area["int"])}));
        }
        for station in area["stations"].as_array().into_iter().flatten() {
            let station_rank = integer(&station["lg"]).unwrap_or(0);
            let station_name = trimmed(&station["name"]);
            if station_name.is_empty() || !(1..=4).contains(&station_rank) {
                continue;
            }
            let mut classes = Vec::new();
            let mut amplitudes = Vec::new();
            for period in station["periods"].as_array().into_iter().flatten() {
                let Some(band) = number(period, &["period"])
                    .filter(|b| (1.0..=7.0).contains(b) && b.fract() == 0.0)
                else {
                    continue;
                };
                if let Some(rank) = number(period, &["class"]).filter(|n| n.is_finite()) {
                    classes.push(json!({"band":band as i64,"value":rank}));
                }
                if let Some(sva) = number(period, &["sva"]).filter(|n| n.is_finite()) {
                    amplitudes.push(json!({"band":band as i64,"value":sva}));
                }
            }
            stations.push(json!({
                "name":station_name,"code":trimmed(&station["code"]),
                "intensity":shindo(&station["int"]),"lgInt":station_rank,
                "sva":number(station,&["sva"]).filter(|n|n.is_finite()),"lgIntPerPeriod":classes,
                "svaPerPeriod":amplitudes,
                "prefecture":row["prefectures"][index].as_str().unwrap_or_default(),"area":name
            }));
        }
    }
    let mut event = project(row, snapshot);
    let parse = |v: &Value| v.as_str().and_then(|t| absolute(t, offset_min));
    let origin = parse(&report["originTime"]);
    let issued = parse(&report["issuedAt"]);
    let sent = parse(first(report, &["time", "issuedAt"]));
    let freshness = issued.max(sent).or(origin);
    let serial = integer(&report["serial"]).unwrap_or(1);
    let info = event["reportNumText"]
        .as_str()
        .unwrap_or_default()
        .to_owned();
    let headline = trimmed(&report["text"]);
    let intensity = shindo(&obs["maxIntensity"]);
    let category = trimmed(&obs["longPeriodCategory"]);
    let detail = report["comments"]["urls"]
        .get(0)
        .map(scalar)
        .unwrap_or_default();
    let depth = event["depth"].as_f64().filter(|n| *n >= 0.0);
    let mag = event["magnitude"].as_f64().filter(|n| *n > 0.0);
    let region_signature = regions
        .iter()
        .map(|r| {
            format!(
                "{}|{}|{}|{}",
                trimmed(&r["name"]),
                trimmed(&r["code"]),
                r["maxLgInt"],
                trimmed(&r["maxInt"])
            )
        })
        .collect::<Vec<_>>()
        .join(";");
    let period_signature = |v: &Value| {
        v.as_array()
            .into_iter()
            .flatten()
            .map(|p| format!("{}:{}", p["band"], scalar(&p["value"])))
            .collect::<Vec<_>>()
            .join(",")
    };
    let station_signature = stations
        .iter()
        .map(|s| {
            [
                trimmed(&s["name"]),
                trimmed(&s["code"]),
                trimmed(&s["intensity"]),
                s["lgInt"].to_string(),
                scalar(&s["sva"]),
                period_signature(&s["lgIntPerPeriod"]),
                period_signature(&s["svaPerPeriod"]),
                trimmed(&s["prefecture"]),
                trimmed(&s["area"]),
            ]
            .join("|")
        })
        .collect::<Vec<_>>()
        .join(";");
    let mut signature = vec![
        trimmed(&row["eventId"]),
        serial.to_string(),
        info.to_owned(),
        headline.clone(),
        intensity.clone(),
        level.to_string(),
        category.clone(),
        origin.map(iso_utc).unwrap_or_default(),
        sent.map(iso_utc).unwrap_or_default(),
    ];
    if let Some(t) = issued {
        signature.push(iso_utc(t));
    }
    signature.extend([
        trimmed(&event["hypocenter"]),
        scalar(&event["lat"]),
        scalar(&event["lng"]),
        scalar(&json!(depth)),
        scalar(&json!(mag)),
        region_signature,
        station_signature,
    ]);
    event["source"] = json!("jmaLpgm");
    event["titleText"] = json!("長周期地震動に関する観測情報");
    event["reportNumText"] = json!(if serial > 0 {
        format!("第{serial}报")
    } else {
        String::new()
    });
    event["isJmaLpgm"] = json!(true);
    event["useShindo"] = json!(false);
    event["maxIntensity"] = json!(level.to_string());
    event["className"] = json!(match level {
        1 => "yellow",
        2 => "orange",
        3 => "red",
        4 => "purple",
        _ => "gray",
    });
    event["originTime"] = json!(origin.map(iso_utc));
    event["reportTime"] = json!(sent.map(iso_utc));
    event["depthText"] = json!(depth
        .map(|d| format!("深度 {}km", fixed(d, 0)))
        .unwrap_or_default());
    event["warnArea"] = json!("");
    event["jmaLpgmBulletin"] = json!({
        "eventId":row["eventId"],"serial":serial,"infoType":info,"headline":headline,
        "maxInt":intensity,"maxLgInt":level,"lgCategory":category,
        "originTime":origin.map(iso_utc),"reportTime":sent.map(iso_utc),
        "publishedAt":issued.map(iso_utc),"hypocenter":event["hypocenter"],
        "latitude":event["lat"],"longitude":event["lng"],"depthKm":depth,"magnitude":mag,
        "detailUrl":detail,"regions":regions,"stations":stations,
        "signature":signature.join("|"),"hasRegions":!regions.is_empty(),
        "freshnessEpochUs":freshness,"originEpochUs":origin,
        "reportEpochUs":sent,"lat":event["lat"],"lng":event["lng"],"depth":depth
    });
    event["$webLpgmIngress"] = json!({
        "canceled":canceled,"maxClass":level,"hasStations":!stations.is_empty(),
        "reportEpochUs":sent
    });
    Some(event)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{unified_event_state::Engine, wolfx_jma_detail};
    #[test]
    fn real_vxse62_keeps_five_stations_attaches_and_derived_cancel_clears() {
        let archive = include_bytes!("../../../../test/fixtures/wolfx_jma_detail_20261119/jma_earthquake_detail.original.json");
        let rows = wolfx_jma_detail::reports(&serde_json::from_slice(archive).unwrap()).unwrap();
        let find = |product: &str| {
            rows["reports"]
                .as_array()
                .unwrap()
                .iter()
                .find(|e| e["eventId"] == "20261119022225" && e["report"]["product"] == product)
                .unwrap()
        };
        let raw = find("VXSE62");
        let mut lpgm = project_lpgm(raw, true, 0).unwrap();
        lpgm["$token"] = json!(2);
        assert_eq!(
            lpgm["jmaLpgmBulletin"]["stations"]
                .as_array()
                .unwrap()
                .len(),
            5
        );
        assert_eq!(
            lpgm["jmaLpgmBulletin"]["regions"].as_array().unwrap().len(),
            4
        );
        assert_eq!(lpgm["jmaLpgmBulletin"]["maxLgInt"], 2);
        assert_eq!(lpgm["originTime"], "2026-11-18T17:22:00.000Z");
        let mut info = project(find("VXSE53"), true);
        info["$token"] = json!(1);
        let wall = absolute("2026-11-18T17:32:05Z", 0).unwrap();
        let context =
            |wall| json!({"nowUs":wall,"sourceNowUs":wall,"eewNowUs":wall,"historyLoaded":true});
        let mut engine = Engine::default();
        engine.execute(&json!({"op":"ready","context":context(wall)}), 0);
        let ordinary = engine.execute(
            &json!({"op":"admit","event":info,"context":context(wall)}),
            1,
        );
        let show = engine.execute(
            &json!({"op":"webLpgmInput","event":lpgm,"direct":false,"context":context(wall)}),
            2,
        );
        let info_view = &ordinary["jmaLpgmDisplay"]["active"][0];
        let companion = show["active"]
            .as_array()
            .unwrap()
            .iter()
            .find(|v| *v != info_view)
            .unwrap();
        assert_eq!(show["jmaLpgmDisplay"]["active"], json!([info_view]));
        assert_eq!(
            show["jmaLpgmDisplay"]["links"],
            json!([{
                "companion":companion,"information":[info_view],"showRegions":true
            }])
        );
        assert_eq!(show["webLpgmCompanions"], json!([["20261119022225", 2]]));
        // Derived cancellation, not represented as a real saved withdrawal.
        let mut changed = raw.clone();
        changed["report"]["status"] = json!("cancelled");
        changed["report"]["issuedAt"] = json!("2026-11-18T17:32:06Z");
        let mut cancel = project_lpgm(&changed, false, 0).unwrap();
        cancel["$token"] = json!(3);
        let cleared = engine.execute(&json!({"op":"webLpgmInput","event":cancel,"direct":false,"context":context(wall+1_000_000)}),3);
        assert_eq!(cleared["jmaLpgmDisplay"]["active"], json!([info_view]));
        assert_eq!(cleared["jmaLpgmDisplay"]["links"], json!([]));
        assert_eq!(cleared["webLpgmCompanions"], json!([]));
        changed["report"]["status"] = json!("issued");
        changed["report"]["observation"]["maxLongPeriod"] = json!(5);
        assert!(project_lpgm(&changed, false, 0).is_none());
    }
}
