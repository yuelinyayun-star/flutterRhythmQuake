use super::*;
use std::{collections::BTreeMap, path::PathBuf};
fn root() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../test/fixtures/jma_eew_official_20261201")
}
fn read(p: &std::path::Path) -> Value {
    serde_json::from_slice(&std::fs::read(p).unwrap()).unwrap()
}
fn rows(v: &Value) -> &[Value] {
    v.as_array().map(Vec::as_slice).unwrap_or(&[])
}
fn parse(r: &Value) -> Value {
    let p = root().join(r["xml"]["path"].as_str().unwrap());
    let xml = std::fs::read_to_string(&p).unwrap();
    let frame = json!({"type":"data","classification":"eew.forecast","head":{"type":"VXSE45","test":false},"format":"xml","encoding":"utf-8","compression":null,"body":xml});
    let (c, v, _) = decode_frame(&frame).unwrap_or_else(|e| panic!("{}: {e:?}", p.display()));
    assert_eq!(c, Channel::Eew);
    serde_json::from_str(&JmaState::serialize_bounded(v).unwrap()).unwrap()
}
fn num(v: &Value) -> Value {
    v.as_str()
        .and_then(|s| s.parse::<f64>().ok())
        .filter(|n| n.is_finite())
        .map(|n| json!(n))
        .unwrap_or(Value::Null)
}
fn display(v: &Value, long: bool) -> Value {
    for k in ["to", "from"] {
        if let Some(s) = v[k].as_str() {
            if long {
                if let Ok(n) = s.parse::<u8>() {
                    if n <= 4 {
                        return json!(n);
                    }
                }
            } else if ["0", "1", "2", "3", "4", "5-", "5+", "6-", "6+", "7"].contains(&s) {
                return json!(s);
            }
        }
    }
    Value::Null
}
#[test]
#[ignore = "requires external official fixtures; run server/rhythmquake_gateway/ops/fetch_jma_eew_official_fixtures.py first"]
fn official_dm_pairs() {
    let m = read(&root().join("manifest.json"));
    let mut errors: BTreeMap<String, (usize, String)> = BTreeMap::new();
    let mut checks = 0;
    let mut regions = 0;
    assert_eq!(rows(&m["paired"]).len(), 82);
    for r in rows(&m["paired"]) {
        let v = parse(r);
        let j = read(&root().join(r["reference"]["path"].as_str().unwrap()));
        let b = &j["body"];
        let d = &v["data"];
        let e = &b["earthquake"];
        let h = &e["hypocenter"];
        let i = &b["intensity"];
        let a = &h["accuracy"];
        let id = format!("{} #{} {}", j["eventId"], j["serialNo"], j["infoType"]);
        let mut ck = |k: &str, x: &Value, y: &Value| {
            checks += 1;
            if x != y {
                let en = errors
                    .entry(k.to_string())
                    .or_insert((0, format!("{id}: {x} != {y}")));
                en.0 += 1;
            }
        };
        for (k, s) in [
            ("eventId", "eventId"),
            ("infoType", "infoType"),
            ("reportTime", "reportDateTime"),
            ("issuedAt", "pressDateTime"),
        ] {
            ck(k, &v[k], &j[s]);
        }
        ck(
            "serial",
            &v["serial"],
            &json!(j["serialNo"].as_str().unwrap().parse::<u64>().unwrap()),
        );
        ck("isFinal", &v["isFinal"], &b["isLastInfo"]);
        ck("isCanceled", &v["isCanceled"], &b["isCanceled"]);
        ck("warning", &d["isWarn"], &b["isWarning"]);
        ck("training", &v["isTraining"], &json!(j["status"] == "訓練"));
        ck("test", &v["isTest"], &json!(j["status"] != "通常"));
        for (k, s) in [
            ("title", "title"),
            ("headline", "headline"),
            ("infoKind", "infoKind"),
            ("infoKindVersion", "infoKindVersion"),
            ("targetTime", "targetDateTime"),
            ("editorialOffice", "editorialOffice"),
        ] {
            ck(k, &d[k], &j[s]);
        }
        ck(
            "publishingOffice",
            &d["publishingOffice"],
            &j["publishingOffice"][0],
        );
        ck("originTime", &d["originTime"], &e["originTime"]);
        ck("detectionTime", &d["detectionTime"], &e["arrivalTime"]);
        ck("condition", &d["hypocenterCondition"], &e["condition"]);
        ck("text", &d["text"], &b["text"]);
        if !e.is_null() {
            let plum = e["condition"] == "仮定震源要素";
            let level = !plum && a["magnitudeCalculation"] == "8";
            ck("isPLUM", &d["isPLUM"], &json!(plum));
            ck("isLevelDetection", &d["isLevelDetection"], &json!(level));
            let ipf = match a["epicenters"][0].as_str() {
                Some("2" | "3" | "4") => json!(true),
                Some("1") => json!(!plum && !level),
                Some("5" | "6" | "7" | "8") => json!(false),
                _ => Value::Null,
            };
            ck("isIPF", &d["isIPF"], &ipf);
            let raw = if plum || level {
                ck("usable", &d["isHypocenterUsable"], &json!(false));
                ck("placeholder M", &d["hypocenter"]["magnitude"], &Value::Null);
                ck("placeholder depth", &d["hypocenter"]["depth"], &Value::Null);
                &d["reportedHypocenter"]
            } else {
                &d["hypocenter"]
            };
            for k in ["name", "code", "landOrSea"] {
                ck(k, &raw[k], &h[k]);
            }
            for k in ["latitude", "longitude"] {
                ck(k, &raw[k], &num(&h["coordinate"][k]["value"]));
            }
            ck("depth", &raw["depth"], &num(&h["depth"]["value"]));
            ck(
                "magnitude",
                &raw["magnitude"],
                &num(&e["magnitude"]["value"]),
            );
            ck(
                "magnitudeType",
                &raw["magnitudeType"],
                &e["magnitude"]["unit"],
            );
            ck(
                "magnitudeCondition",
                &raw["magnitudeCondition"],
                &e["magnitude"]["condition"],
            );
            ck(
                "datum",
                &raw["coordinateDatum"],
                &h["coordinate"]["geodeticSystem"],
            );
            ck("reduceName", &raw["reduceName"], &h["reduce"]["name"]);
            ck("reduceCode", &raw["reduceCode"], &h["reduce"]["code"]);
            ck(
                "epiRank",
                &d["accuracy"]["epicenterRank"],
                &a["epicenters"][0],
            );
            ck(
                "hypoRank",
                &d["accuracy"]["hypocenterRank"],
                &a["epicenters"][1],
            );
            for (k, s) in [
                ("depthRank", "depth"),
                ("magnitudeRank", "magnitudeCalculation"),
                ("magnitudeStationCountCode", "numberOfMagnitudeCalculation"),
            ] {
                ck(k, &d["accuracy"][k], &a[s]);
            }
            ck(
                "hasPlumForecast",
                &d["hasPlumForecast"],
                &json!(plum || rows(&i["regions"]).iter().any(|r| r["isPlum"] == true)),
            );
        }
        ck(
            "predictedIntensity",
            &d["predictedIntensity"],
            &i["forecastMaxInt"],
        );
        ck(
            "predictedLongPeriodClass",
            &d["predictedLongPeriodClass"],
            &i["forecastMaxLgInt"],
        );
        ck(
            "maxIntensity",
            &d["maxIntensity"],
            &display(&i["forecastMaxInt"], false),
        );
        ck(
            "maxLgInt",
            &d["maxLgInt"],
            &display(&i["forecastMaxLgInt"], true),
        );
        for k in ["maxIntChange", "maxLgIntChange", "maxIntChangeReason"] {
            ck(k, &d[k], &i["appendix"][k]);
        }
        ck(
            "warningComment",
            &d["comments"]["warning"],
            &b["comments"]["warning"],
        );
        let got = rows(&d["forecastAreas"]);
        let refs = rows(&i["regions"]);
        regions += refs.len();
        ck("region count", &json!(got.len()), &json!(refs.len()));
        for a in refs {
            if let Some(g) = got.iter().find(|g| g["code"] == a["code"]) {
                for (k, s) in [
                    ("name", "name"),
                    ("isPLUM", "isPlum"),
                    ("isWarning", "isWarning"),
                    ("intensity", "forecastMaxInt"),
                    ("longPeriodClass", "forecastMaxLgInt"),
                    ("kind", "kind"),
                    ("condition", "condition"),
                    ("arrivalTime", "arrivalTime"),
                ] {
                    ck(&format!("region {k}"), &g[k], &a[s]);
                }
                ck(
                    "region display",
                    &g["displayIntensity"],
                    &display(&a["forecastMaxInt"], false),
                );
                ck(
                    "region lg",
                    &g["maxLgInt"],
                    &display(&a["forecastMaxLgInt"], true),
                );
            } else {
                ck("missing region", &Value::Null, &a["code"]);
            }
        }
        let w = rows(&d["warningAreas"]);
        let expected: usize = ["zones", "prefectures", "regions"]
            .iter()
            .map(|k| rows(&b[*k]).len())
            .sum();
        ck("warning count", &json!(w.len()), &json!(expected));
        for (k, t) in [
            ("zones", "地方予報区"),
            ("prefectures", "府県予報区"),
            ("regions", "細分区域"),
        ] {
            for a in rows(&b[k]) {
                if let Some(g) = w.iter().find(|g| {
                    g["code"] == a["code"] && g["codeType"].as_str().is_some_and(|s| s.contains(t))
                }) {
                    ck("warning name", &g["name"], &a["name"]);
                    ck("warning kind", &g["kind"]["code"], &a["kind"]["code"]);
                } else {
                    ck("missing warning", &Value::Null, &a["code"]);
                }
            }
        }
    }
    eprintln!(
        "82 pairs, {checks} checks, {regions} forecast regions; {} mismatch groups",
        errors.len()
    );
    for (k, (n, s)) in &errors {
        eprintln!("{k}: {n}: {s}");
    }
    assert!(errors.is_empty(), "reference differences");
}
#[test]
#[ignore = "requires external official fixtures; run server/rhythmquake_gateway/ops/fetch_jma_eew_official_fixtures.py first"]
fn official_jma_sequence() {
    let m = read(&root().join("manifest.json"));
    let rs = rows(&m["jma"]);
    assert_eq!(rs.len(), 33);
    let mut total = 0;
    for (idx, r) in rs.iter().enumerate() {
        let v = parse(r);
        let d = &v["data"];
        assert_eq!(v["eventId"], r["eventId"]);
        assert_eq!(v["serial"], r["serial"]);
        assert_eq!(v["infoType"], r["infoType"]);
        let cancel = idx == 32;
        assert_eq!(v["isCanceled"], cancel);
        assert_eq!(v["isFinal"], cancel);
        if !cancel {
            assert_eq!(d["isWarn"], idx >= 3);
            assert_eq!(d["isIPF"], true);
            assert_eq!(d["isPLUM"], false);
            assert_eq!(d["hasPlumForecast"], idx >= 11);
            total += rows(&d["forecastAreas"]).len();
        } else {
            assert!(d["hypocenter"].is_null());
        }
    }
    eprintln!("33 JMA reports, {total} forecast regions");
}
