use crate::proxy_monitor::{compute_uptime_percent, push_health_sample, HealthSample};
use crate::state::GatewayState;
use axum::{
    extract::{
        ws::{Message, WebSocket, WebSocketUpgrade},
        State,
    },
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Response},
    Json,
};
use base64::{engine::general_purpose::STANDARD, Engine};
use chrono::Utc;
use flate2::read::GzDecoder;
use futures_util::{SinkExt, StreamExt};
use roxmltree::{Document, Node};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use std::{
    collections::{HashSet, VecDeque},
    fs::OpenOptions,
    io::{Read, Write},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, AtomicU64, Ordering},
        Arc, Mutex,
    },
    time::Duration,
};
use tokio::sync::{broadcast, Semaphore};
use tokio_tungstenite::tungstenite::{
    client::IntoClientRequest, protocol::WebSocketConfig, Message as UpMessage,
};

const MAX_WIRE: usize = 8 * 1024 * 1024;
const MAX_XML: usize = 8 * 1024 * 1024;
const SEEN_LIMIT: usize = 2048;
const CHANNEL_COUNT: usize = 4;
const CHANNEL_CAPACITY: usize = 64;
const RECENT_UPSTREAM_CAP: usize = 5;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Channel {
    Eew = 0,
    Information = 1,
    Tsunami = 2,
    Advisory = 3,
}

impl Channel {
    fn name(self) -> &'static str {
        match self {
            Channel::Eew => "jma-eew",
            Channel::Information => "jma-information",
            Channel::Tsunami => "jma-tsunami",
            Channel::Advisory => "jma-advisory",
        }
    }
}

fn product_kind(product: &str) -> Option<(Channel, &'static str)> {
    use Channel::*;
    Some(match product {
        "VXSE42" | "VXSE44" | "VXSE45" => (Eew, "eew"),
        "VXSE51" => (Information, "intensity_report"),
        "VXSE52" => (Information, "hypocenter"),
        "VXSE53" => (Information, "earthquake"),
        "VXSE56" => (Information, "earthquake_activity"),
        "VXSE60" => (Information, "earthquake_count"),
        "VXSE61" => (Information, "hypocenter_update"),
        "VXSE62" => (Information, "lpgm"),
        "IXAC41" => (Information, "intensity_grid"),
        "VTSE41" | "VTSE42" => (Tsunami, "tsunami_forecast"),
        "VTSE51" | "VTSE53" => (Tsunami, "tsunami_observation"),
        "VTSE52" => (Tsunami, "tsunami_offshore"),
        "WEPA60" => (Tsunami, "international_tsunami"),
        "VYSE50" => (Advisory, "nankai_emergency"),
        "VYSE51" | "VYSE52" => (Advisory, "nankai_commentary"),
        "VYSE60" => (Advisory, "subsequent_earthquake_advisory"),
        "VZSE40" => (Advisory, "notice"),
        _ => return None,
    })
}

#[derive(Debug, PartialEq, Eq)]
enum DecodeError {
    Invalid,
    Unsupported,
    UnsafeStatus,
    TooLarge,
}

fn child<'a, 'i>(n: Node<'a, 'i>, name: &str) -> Option<Node<'a, 'i>> {
    n.children()
        .find(|x| x.is_element() && x.tag_name().name() == name)
}
fn field<'a, 'i>(n: Node<'a, 'i>, name: &str) -> Option<&'a str> {
    child(n, name)
        .and_then(|x| x.text())
        .map(str::trim)
        .filter(|s| !s.is_empty())
}
fn number(s: Option<&str>) -> Option<f64> {
    s?.parse::<f64>().ok().filter(|n| n.is_finite())
}

// Preserve repeated elements, namespaces and attributes, without transmitting XML markup.
// This is a versioned structured detail representation, not yet the final typed domain model.
fn structured(n: Node<'_, '_>, depth: usize) -> Result<Value, DecodeError> {
    if depth > 64 {
        return Err(DecodeError::TooLarge);
    }
    let mut attrs = Map::new();
    for a in n.attributes() {
        let name = match a.namespace() {
            Some(ns) => format!("{{{ns}}}{}", a.name()),
            None => a.name().to_owned(),
        };
        attrs.insert(name, json!(a.value()));
    }
    let mut children = Map::new();
    for c in n.children().filter(|x| x.is_element()) {
        let name = c.tag_name().name();
        let entry = children.entry(name.to_owned()).or_insert_with(|| json!([]));
        entry
            .as_array_mut()
            .unwrap()
            .push(structured(c, depth + 1)?);
    }
    let text: String = n
        .children()
        .filter(|x| x.is_text())
        .filter_map(|x| x.text())
        .collect();
    Ok(
        json!({"namespace": n.tag_name().namespace(), "attributes": attrs,
        "text": if text.trim().is_empty() { None } else { Some(text.trim()) }, "children": children}),
    )
}

fn coordinate(s: &str) -> Option<(f64, f64, Option<f64>)> {
    let s = s.strip_suffix('/').unwrap_or(s);
    if !s.starts_with(['+', '-']) {
        return None;
    }
    let idx: Vec<usize> = s
        .char_indices()
        .filter(|(_, c)| *c == '+' || *c == '-')
        .map(|(i, _)| i)
        .collect();
    if !(2..=3).contains(&idx.len()) {
        return None;
    }
    let lat = number(Some(&s[..idx[1]]))?;
    let lon = number(Some(&s[idx[1]..idx.get(2).copied().unwrap_or(s.len())]))?;
    if lat.abs() > 90.0 || lon.abs() > 180.0 {
        return None;
    }
    let depth = idx
        .get(2)
        .and_then(|i| number(Some(&s[*i..])))
        .map(|m| -m / 1000.0);
    Some((lat, lon, depth))
}

fn valid_intensity(s: &str) -> bool {
    matches!(
        s,
        "0" | "1" | "2" | "3" | "4" | "5-" | "5+" | "6-" | "6+" | "7"
    )
}
fn display_intensity<'a, 'i>(n: Option<Node<'a, 'i>>) -> Option<&'a str> {
    let n = n?;
    field(n, "To")
        .filter(|s| valid_intensity(s))
        .or_else(|| field(n, "From").filter(|s| valid_intensity(s)))
}
fn display_lg(n: Option<Node<'_, '_>>) -> Option<u8> {
    let n = n?;
    let parse = |s: Option<&str>| s.and_then(|v| v.parse::<u8>().ok()).filter(|v| *v <= 4);
    parse(field(n, "To")).or_else(|| parse(field(n, "From")))
}
fn forecast_kind(code: Option<&str>) -> (Option<bool>, Option<bool>) {
    // JMA EarthquakeForecast code table, distinct from headline code 31.
    match code {
        Some("00" | "01") => (Some(false), Some(false)),
        Some("09") => (Some(false), Some(true)),
        Some("10" | "11") => (Some(true), Some(false)),
        Some("19") => (Some(true), Some(true)),
        _ => (None, None),
    }
}
fn comment_codes<'a, 'i>(n: Option<Node<'a, 'i>>) -> Vec<&'a str> {
    n.and_then(|x| field(x, "Code"))
        .unwrap_or("")
        .split_whitespace()
        .collect()
}
fn comment_group(n: Option<Node<'_, '_>>) -> Value {
    n.map(|x| json!({"text":field(x,"Text"),"codes":comment_codes(Some(x))}))
        .unwrap_or(Value::Null)
}
fn comments(body: Node<'_, '_>) -> Value {
    let Some(n) = child(body, "Comments") else {
        return Value::Null;
    };
    json!({"forecast":comment_group(child(n,"ForecastComment")),
        "warning":comment_group(child(n,"WarningComment")),
        "variable":comment_group(child(n,"VarComment")),
        "freeForm":field(n,"FreeFormComment"),
        "uri":field(n,"URI")})
}
fn tsunami_comment_status(body: Node<'_, '_>) -> (Option<&'static str>, Option<&'static str>) {
    let Some(c) = child(body, "Comments") else {
        return (None, None);
    };
    let codes: Vec<_> = ["ForecastComment", "WarningComment"]
        .iter()
        .flat_map(|k| comment_codes(child(c, k)))
        .collect();
    // Fixed-comment codes from JMA AdditionalCommentEarthquake table.
    // Unknown or absent is not equivalent to no tsunami. Warning takes priority.
    let has = |code: &str| codes.contains(&code);
    let domestic = if has("0211") {
        Some("Warning")
    } else if has("0229") {
        Some("Checking")
    } else if has("0216") {
        Some("Possible")
    } else if has("0212") || has("0213") || has("0214") {
        Some("NonEffective")
    } else if has("0215") || has("0230") {
        Some("None")
    } else {
        None
    };
    let foreign = if has("0221") {
        Some("WarningPacificWide")
    } else if has("0224") {
        Some("WarningIndianWide")
    } else if has("0222") {
        Some("WarningPacific")
    } else if has("0223") {
        Some("WarningNorthwestPacific")
    } else if has("0225") {
        Some("WarningIndian")
    } else if has("0226") {
        Some("WarningNearby")
    } else if has("0227") {
        Some("NonEffectiveNearby")
    } else if has("0228") {
        Some("Potential")
    } else {
        None
    };
    (domestic, foreign)
}
fn accuracy(eq: Option<Node<'_, '_>>) -> Value {
    let Some(n) = eq
        .and_then(|n| child(n, "Hypocenter"))
        .and_then(|n| child(n, "Accuracy"))
    else {
        return Value::Null;
    };
    let epi = child(n, "Epicenter");
    json!({"epicenterRank":epi.and_then(|x|x.attribute("rank")),
        "hypocenterRank":epi.and_then(|x|x.attribute("rank2")),
        "depthRank":child(n,"Depth").and_then(|x|x.attribute("rank")),
        "magnitudeRank":child(n,"MagnitudeCalculation").and_then(|x|x.attribute("rank")),
        "magnitudeStationCountCode":field(n,"NumberOfMagnitudeCalculation")})
}
fn headline_warning_areas(head: Node<'_, '_>) -> Vec<Value> {
    let Some(h) = child(head, "Headline") else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for info in h
        .children()
        .filter(|x| x.is_element() && x.tag_name().name() == "Information")
    {
        for item in info
            .children()
            .filter(|x| x.is_element() && x.tag_name().name() == "Item")
        {
            let kind = child(item, "Kind");
            if kind.and_then(|x| field(x, "Code")) != Some("31") {
                continue;
            }
            for group in item
                .children()
                .filter(|x| x.is_element() && x.tag_name().name() == "Areas")
            {
                for a in group
                    .children()
                    .filter(|x| x.is_element() && x.tag_name().name() == "Area")
                {
                    out.push(json!({"code":field(a,"Code"),"name":field(a,"Name"),
                        "codeType":group.attribute("codeType"),"informationType":info.attribute("type"),
                        "kind":kind_data(kind),"lastKind":kind_data(child(item,"LastKind"))}));
                }
            }
        }
    }
    out
}
fn hypocenter(eq: Node<'_, '_>) -> Value {
    let area = child(eq, "Hypocenter").and_then(|n| child(n, "Area"));
    let coord_node = area.and_then(|n| child(n, "Coordinate"));
    let mag_node = child(eq, "Magnitude");
    let coords = area
        .and_then(|n| child(n, "Coordinate"))
        .and_then(|n| n.text())
        .and_then(coordinate);
    json!({
        "name": area.and_then(|n| field(n, "Name")),
        "code": area.and_then(|n| field(n, "Code")),
        "latitude": coords.map(|x| x.0),
        "longitude": coords.map(|x| x.1),
        "depth": coords.and_then(|x| x.2),
        "magnitude": number(field(eq, "Magnitude")),
        "magnitudeType":mag_node.and_then(|n|n.attribute("type")),
        "magnitudeCondition":mag_node.and_then(|n|n.attribute("condition")).map(|c|if c=="不明" {"Ｍ不明"} else {c}),
        "magnitudeConditionOriginal":mag_node.and_then(|n|n.attribute("condition")),
        "magnitudeDescription":mag_node.and_then(|n|n.attribute("description")),
        "coordinateDescription":coord_node.and_then(|n|n.attribute("description")),
        "coordinateCondition":coord_node.and_then(|n|n.attribute("condition")),
        "coordinateDatum":coord_node.and_then(|n|n.attribute("datum")),
        "landOrSea":area.and_then(|n|field(n,"LandOrSea")),
        "reduceName":area.and_then(|n|field(n,"ReduceName")),
        "reduceCode":area.and_then(|n|field(n,"ReduceCode"))
    })
}

fn named_rows(n: Node<'_, '_>, tag: &str) -> Vec<Value> {
    n.descendants().filter(|c| c.is_element() && c.tag_name().name()==tag).map(|x| {
        let parent_code = |name: &str| x.ancestors().skip(1).find(|a|a.is_element() && a.tag_name().name()==name).and_then(|a|field(a,"Code"));
        let parent_name = |name: &str| x.ancestors().skip(1).find(|a|a.is_element() && a.tag_name().name()==name).and_then(|a|field(a,"Name"));
        let periods = |key: &str| -> Vec<Value> {
            x.children().filter(|a|a.is_element() && a.tag_name().name()==key)
                .map(|a|json!({"band":a.attribute("PeriodicBand").and_then(|s|s.parse::<u8>().ok()),"value":number(a.text()),"unit":a.attribute("unit")})).collect()
        };
        json!({"name":field(x,"Name"),"code":field(x,"Code"),
            "prefectureCode":parent_code("Pref"),"areaCode":parent_code("Area"),"cityCode":parent_code("City"),
            "prefecture":parent_name("Pref"),"area":parent_name("Area"),"city":parent_name("City"),
            "intensity":field(x,"Int").or_else(||field(x,"MaxInt")),
            "intensityNotReceived":field(x,"Int")==Some("!5-"),
            "longPeriodClass":field(x,"LgInt").or_else(||field(x,"MaxLgInt")).and_then(|s|s.parse::<u8>().ok()).filter(|v|*v<=4),
            "maxLgInt":if tag!="IntensityStation" {field(x,"MaxLgInt").and_then(|s|s.parse::<u8>().ok()).filter(|v|*v<=4)} else {None},
            "lgInt":if tag=="IntensityStation" {field(x,"LgInt").and_then(|s|s.parse::<u8>().ok()).filter(|v|*v<=4)} else {None},
            "maxInt":field(x,"MaxInt"),
            "sva":number(field(x,"Sva")),"svaUnit":child(x,"Sva").and_then(|a|a.attribute("unit")),
            "svaPerPeriod":periods("SvaPerPeriod"),"classPerPeriod":periods("LgIntPerPeriod"),"lgIntPerPeriod":periods("LgIntPerPeriod")})
    }).collect()
}
fn predicted_range(n: Option<Node<'_, '_>>) -> Value {
    n.map(|x| json!({"from":field(x,"From"),"to":field(x,"To")}))
        .unwrap_or(Value::Null)
}
fn kind_data(n: Option<Node<'_, '_>>) -> Value {
    n.map(|x| json!({"code":field(x,"Code"),"name":field(x,"Name")}))
        .unwrap_or(Value::Null)
}
fn forecast_areas(n: Node<'_, '_>) -> Vec<Value> {
    n.descendants()
        .filter(|x| x.is_element() && x.tag_name().name() == "Area")
        .map(|a| {
            let cat = child(a, "Category");
            let kind = cat.and_then(|x| child(x, "Kind"));
            let (warning,plum)=forecast_kind(kind.and_then(|k|field(k,"Code")));
            let pref=a.ancestors().skip(1).find(|x|x.is_element()&&x.tag_name().name()=="Pref");
            json!({"code":field(a,"Code"),"name":field(a,"Name"),
            "prefectureCode":pref.and_then(|x|field(x,"Code")),"prefecture":pref.and_then(|x|field(x,"Name")),
            "isWarning":warning,"isPLUM":plum,
            "displayIntensity":display_intensity(child(a,"ForecastInt")),
            "maxLgInt":display_lg(child(a,"ForecastLgInt")),
            "arrivalTimeMeaning":match plum {Some(true)=>"plum_first_prediction",Some(false)=>"predicted_arrival",None=>"unknown"},
            "intensity":predicted_range(child(a,"ForecastInt")),
            "longPeriodClass":predicted_range(child(a,"ForecastLgInt")),
            "kind":kind_data(kind),"lastKind":kind_data(cat.and_then(|x|child(x,"LastKind"))),
            "condition":field(a,"Condition"),"arrivalTime":field(a,"ArrivalTime")})
        })
        .collect()
}
fn tsunami_items(n: Node<'_, '_>) -> Vec<Value> {
    n.children().filter(|x| x.is_element() && x.tag_name().name()=="Item").map(|item| {
        let area=child(item,"Area");
        let cat=child(item,"Category");
        let first=child(item,"FirstHeight");
        let height=child(item,"MaxHeight").and_then(|x|child(x,"TsunamiHeight"));
        json!({"code":area.and_then(|x|field(x,"Code")),"name":area.and_then(|x|field(x,"Name")),
            "kind":kind_data(cat.and_then(|x|child(x,"Kind"))),
            "lastKind":kind_data(cat.and_then(|x|child(x,"LastKind"))),
            "arrivalTime":first.and_then(|x|field(x,"ArrivalTime")),
            "arrivalCondition":first.and_then(|x|field(x,"Condition")),
            "maxHeight":height.map(|x|json!({"value":number(x.text()),"unit":x.attribute("unit"),"condition":x.attribute("condition"),"description":x.attribute("description")}))})
    }).collect()
}
fn decode_xml(
    product: &str,
    test: bool,
    xml: &str,
    received: &str,
) -> Result<(Channel, Value), DecodeError> {
    let (channel, kind) = product_kind(product).ok_or(DecodeError::Unsupported)?;
    let doc = Document::parse(xml).map_err(|_| DecodeError::Invalid)?;
    if doc.descendants().take(100001).count() > 100000 {
        return Err(DecodeError::TooLarge);
    }
    let root = doc.root_element();
    if root.tag_name().name() != "Report" {
        return Err(DecodeError::Invalid);
    }
    let control = child(root, "Control").ok_or(DecodeError::Invalid)?;
    let head = child(root, "Head").ok_or(DecodeError::Invalid)?;
    let body = child(root, "Body").ok_or(DecodeError::Invalid)?;
    let status = field(control, "Status").ok_or(DecodeError::UnsafeStatus)?;
    let (training, testing) = match status {
        "通常" => (false, test || product == "VXSE42"),
        "訓練" => (true, true),
        "試験" => (false, true),
        _ => return Err(DecodeError::UnsafeStatus),
    };
    let info_type = field(head, "InfoType");
    let headline_warning = child(head, "Headline").is_some_and(|h| {
        h.descendants().any(|k| {
            k.is_element() && k.tag_name().name() == "Kind" && field(k, "Code") == Some("31")
        })
    });
    let event = field(head, "EventID");
    let serial = field(head, "Serial").and_then(|s| s.parse::<u64>().ok());
    let eq = child(body, "Earthquake");
    let observation = child(body, "Intensity").and_then(|n| child(n, "Observation"));
    let forecast = child(body, "Intensity").and_then(|n| child(n, "Forecast"));
    let is_eew = channel == Channel::Eew && product != "VXSE42" && info_type != Some("取消");
    let forecast_rows = forecast.map(forecast_areas).unwrap_or_default();
    let warning_areas = if is_eew {
        headline_warning_areas(head)
    } else {
        Vec::new()
    };
    let warning = if is_eew {
        Some(
            headline_warning
                || !warning_areas.is_empty()
                || forecast_rows.iter().any(|a| a["isWarning"] == true),
        )
    } else {
        None
    };
    let assumed = eq.map(|n| field(n, "Condition") == Some("仮定震源要素"));
    let acc = accuracy(eq);
    let rank = acc["epicenterRank"].as_str();
    let level_detection = if is_eew {
        eq.map(|n| {
            assumed != Some(true)
                && acc["magnitudeRank"] == "8"
                && field(n, "OriginTime").is_none()
                && number(field(n, "Magnitude")).is_none()
        })
    } else {
        None
    };
    let is_ipf = if is_eew && assumed != Some(true) && level_detection != Some(true) {
        match rank {
            Some("2" | "3" | "4") => Some(true),
            Some("1")
                if eq.is_some_and(|n| {
                    field(n, "OriginTime").is_some() && number(field(n, "Magnitude")).is_some()
                }) =>
            {
                Some(true)
            }
            Some("5" | "6" | "7" | "8") => Some(false),
            _ => None,
        }
    } else if is_eew && (assumed == Some(true) || level_detection == Some(true)) {
        Some(false)
    } else {
        None
    };
    let has_plum = if is_eew {
        if assumed == Some(true) || forecast_rows.iter().any(|a| a["isPLUM"] == true) {
            Some(true)
        } else if forecast_rows.iter().any(|a| a["isPLUM"].is_null()) {
            None
        } else {
            Some(false)
        }
    } else {
        None
    };
    let predicted_int = forecast.and_then(|n| child(n, "ForecastInt"));
    let predicted_lg = forecast.and_then(|n| child(n, "ForecastLgInt"));
    let appendix = forecast.and_then(|n| child(n, "Appendix"));
    let (domestic_tsunami, foreign_tsunami) = tsunami_comment_status(body);
    let mut hypocenter_value = eq.map(hypocenter).unwrap_or(Value::Null);
    let reported_hypocenter = if is_eew && (assumed == Some(true) || level_detection == Some(true))
    {
        let original = hypocenter_value.clone();
        if let Some(h) = hypocenter_value.as_object_mut() {
            // Keep the assumed position for the PLUM UI, but not a fictitious magnitude/depth.
            h.insert("magnitude".into(), Value::Null);
            h.insert("depth".into(), Value::Null);
        }
        original
    } else {
        Value::Null
    };
    let tsunami = child(body, "Tsunami");
    let tsunami_forecast = tsunami.and_then(|n| child(n, "Forecast"));
    let is_final = if channel == Channel::Eew {
        Some(
            info_type == Some("取消")
                || field(body, "NextAdvisory").is_some_and(|v| v.contains("最終報")),
        )
    } else {
        None
    };
    let mut data = json!({
        "title": field(head, "Title"),
        "headline": child(head, "Headline").and_then(|n| field(n, "Text")),
        "infoKind": field(head, "InfoKind"),
        "infoKindVersion": field(head, "InfoKindVersion"),
        "originTime": eq.and_then(|n| field(n, "OriginTime")),
        "detectionTime": eq.and_then(|n| field(n, "ArrivalTime")),
        "hypocenterCondition": eq.and_then(|n|field(n,"Condition")),
        "isAssumedHypocenter": eq.map(|n|field(n,"Condition")==Some("仮定震源要素")),
        "isWarning": warning,
        "hypocenter": hypocenter_value,
        "reportedHypocenter":reported_hypocenter,
        "isHypocenterUsable": if is_eew && (assumed==Some(true)||level_detection==Some(true)){Some(false)} else {eq.map(|_| !hypocenter_value["latitude"].is_null()&&!hypocenter_value["longitude"].is_null())},
        "isWarn":warning,
        "isPLUM":if is_eew {assumed} else {None},
        "hasPlumForecast":has_plum,
        "isIPF":is_ipf,
        "isLevelDetection":level_detection,
        "landOrSea":hypocenter_value["landOrSea"],
        "accuracy":acc,
        "warningAreas":warning_areas,
        "maxLgInt": if channel==Channel::Eew {display_lg(predicted_lg)} else {observation.and_then(|n|field(n,"MaxLgInt")).and_then(|s|s.parse::<u8>().ok()).filter(|v|*v<=4)},
        "lgCategory":observation.and_then(|n|field(n,"LgCategory")),
        "detailUrl":child(body,"Comments").and_then(|n|field(n,"URI")),
        "comments":comments(body),
        "domesticTsunami":domestic_tsunami,
        "foreignTsunami":foreign_tsunami,
        "targetTime":field(head,"TargetDateTime"),
        "editorialOffice":field(control,"EditorialOffice"),
        "publishingOffice":field(control,"PublishingOffice"),
        "maxIntChange":appendix.and_then(|n|field(n,"MaxIntChange")),
        "maxLgIntChange":appendix.and_then(|n|field(n,"MaxLgIntChange")),
        "maxIntChangeReason":appendix.and_then(|n|field(n,"MaxIntChangeReason")),
    });
    let observation_fields = json!({
        "maxIntensity": if channel==Channel::Eew {display_intensity(predicted_int)} else {observation.and_then(|n| field(n, "MaxInt"))},
        "maxLongPeriodClass": observation.and_then(|n| field(n, "MaxLgInt")).and_then(|s| s.parse::<u8>().ok()),
        "predictedIntensity": predicted_range(forecast.and_then(|n| child(n,"ForecastInt"))),
        "predictedLongPeriodClass": predicted_range(forecast.and_then(|n| child(n,"ForecastLgInt"))),
        "forecastAreas": forecast_rows,
        "prefectures": observation.map(|n|named_rows(n,"Pref")).unwrap_or_default(),
        "areas": observation.map(|n|named_rows(n,"Area")).unwrap_or_default(),
        "cities": observation.map(|n|named_rows(n,"City")).unwrap_or_default(),
        "stations": observation.map(|n|named_rows(n,"IntensityStation")).unwrap_or_default(),
        "tsunamiForecastAreas": tsunami_forecast.map(tsunami_items).unwrap_or_default(),
        "text": field(body,"Text"),
        "nextAdvisory": field(body,"NextAdvisory"),
        "forecastIntensity": forecast.map(|n| structured(n, 0)).transpose()?,
        "headDetail": structured(head, 0)?,
        "bodyDetail": structured(body, 0)?
    });
    if let Value::Object(fields) = observation_fields {
        data.as_object_mut().unwrap().extend(fields);
    }
    Ok((
        channel,
        json!({
            "type": kind, "source": "JMA", "schemaVersion": 1, "product": product,
            "eventId": event, "serial": serial, "infoType": info_type,
            "reportTime": field(head, "ReportDateTime"), "issuedAt": field(control, "DateTime"),
            "receivedAt": received, "isTraining": training, "isTest": testing, "reportStatus": if training {"training"} else if testing {"test"} else {"normal"}, "isFinal": is_final,
            "isCanceled": info_type == Some("取消"), "isSnapshot": false, "data": data
        }),
    ))
}

fn decode_frame(v: &Value) -> Result<(Channel, Value, String), DecodeError> {
    if v.get("type").and_then(Value::as_str) != Some("data") {
        return Err(DecodeError::Invalid);
    }
    let product = v
        .pointer("/head/type")
        .and_then(Value::as_str)
        .ok_or(DecodeError::Invalid)?;
    let (channel, _) = product_kind(product).ok_or(DecodeError::Unsupported)?;
    let classification = v.get("classification").and_then(Value::as_str);
    if classification
        != Some(if channel == Channel::Eew {
            "eew.forecast"
        } else {
            "telegram.earthquake"
        })
    {
        return Err(DecodeError::Invalid);
    }
    if v.get("format").and_then(Value::as_str) != Some("xml") {
        return Err(DecodeError::Unsupported);
    }
    let test = v
        .pointer("/head/test")
        .and_then(Value::as_bool)
        .ok_or(DecodeError::UnsafeStatus)?;
    let body = v
        .get("body")
        .and_then(Value::as_str)
        .ok_or(DecodeError::Invalid)?;
    if body.len() > MAX_WIRE {
        return Err(DecodeError::TooLarge);
    }
    let bytes = match v.get("encoding").and_then(Value::as_str) {
        Some("base64") => STANDARD.decode(body).map_err(|_| DecodeError::Invalid)?,
        Some("utf-8") => body.as_bytes().to_vec(),
        _ => return Err(DecodeError::Unsupported),
    };
    let mut raw = Vec::new();
    match v.get("compression").and_then(Value::as_str) {
        Some("gzip") => {
            GzDecoder::new(bytes.as_slice())
                .take((MAX_XML + 1) as u64)
                .read_to_end(&mut raw)
                .map_err(|_| DecodeError::Invalid)?;
        }
        None if v.get("compression").is_some_and(Value::is_null) => raw = bytes,
        _ => return Err(DecodeError::Unsupported),
    }
    if raw.len() > MAX_XML {
        return Err(DecodeError::TooLarge);
    }
    let xml = std::str::from_utf8(&raw).map_err(|_| DecodeError::Invalid)?;
    let (channel, payload) = decode_xml(product, test, xml, &Utc::now().to_rfc3339())?;
    let mut digest = Sha256::new();
    digest.update(product.as_bytes());
    digest.update([test as u8]);
    digest.update(&raw);
    let key = format!("{:x}", digest.finalize());
    Ok((channel, payload, key))
}

#[derive(Clone, Debug, Serialize, Deserialize, Default)]
pub struct PersistedJmaState {
    #[serde(default)]
    pub eew: Option<Value>,
    #[serde(default)]
    pub information: Option<Value>,
    #[serde(default)]
    pub tsunami: Option<Value>,
    #[serde(default)]
    pub advisory: Option<Value>,
    #[serde(default)]
    pub received: u64,
    #[serde(default)]
    pub published: u64,
    #[serde(default)]
    pub duplicates: u64,
    #[serde(default)]
    pub rejected: u64,
    #[serde(default)]
    pub unsupported: u64,
    #[serde(default)]
    pub last_frame: u64,
    #[serde(default)]
    pub seen_order: Vec<String>,
    #[serde(default)]
    pub recent_upstream_pushes: Vec<Value>,
}

struct Seen {
    order: VecDeque<String>,
    keys: HashSet<String>,
}
pub struct JmaState {
    channels: [broadcast::Sender<Arc<str>>; CHANNEL_COUNT],
    latest_payloads: Mutex<[Option<Value>; CHANNEL_COUNT]>,
    recent_upstream_pushes: Mutex<VecDeque<Value>>,
    history: Mutex<VecDeque<HealthSample>>,
    last_latency_ms: Mutex<Option<f64>>,
    last_http_status: AtomicU64,
    consecutive_failures: AtomicU64,
    retry_delay_seconds: AtomicU64,
    next_attempt_at_utc: Mutex<Option<String>>,
    seen: Mutex<Seen>,
    connected: AtomicBool,
    enabled: AtomicBool,
    received: AtomicU64,
    published: AtomicU64,
    duplicates: AtomicU64,
    rejected: AtomicU64,
    unsupported: AtomicU64,
    last_frame: AtomicU64,
    slots: Arc<Semaphore>,
    access_token: Option<String>,
}
impl JmaState {
    pub fn new() -> Arc<Self> {
        Arc::new(Self {
            channels: std::array::from_fn(|_| broadcast::channel(CHANNEL_CAPACITY).0),
            latest_payloads: Mutex::new([None, None, None, None]),
            recent_upstream_pushes: Mutex::new(VecDeque::with_capacity(RECENT_UPSTREAM_CAP + 1)),
            history: Mutex::new(VecDeque::new()),
            last_latency_ms: Mutex::new(None),
            last_http_status: AtomicU64::new(0),
            consecutive_failures: AtomicU64::new(0),
            retry_delay_seconds: AtomicU64::new(0),
            next_attempt_at_utc: Mutex::new(None),
            seen: Mutex::new(Seen {
                order: VecDeque::new(),
                keys: HashSet::new(),
            }),
            connected: AtomicBool::new(false),
            enabled: AtomicBool::new(false),
            received: AtomicU64::new(0),
            published: AtomicU64::new(0),
            duplicates: AtomicU64::new(0),
            rejected: AtomicU64::new(0),
            unsupported: AtomicU64::new(0),
            last_frame: AtomicU64::new(0),
            slots: Arc::new(Semaphore::new(64)),
            access_token: std::env::var("RQ_JMA_ACCESS_TOKEN")
                .ok()
                .filter(|s| !s.trim().is_empty()),
        })
    }

    fn is_delivery_test_telegram(val: &Value) -> bool {
        let product = val.get("product").and_then(Value::as_str).unwrap_or("");
        let title = val
            .pointer("/data/title")
            .and_then(Value::as_str)
            .unwrap_or("");
        product == "VXSE42" || title.contains("配信テスト")
    }

    fn serialize_bounded(mut payload: Value) -> Option<String> {
        let text = serde_json::to_string(&payload).ok()?;
        if text.len() <= MAX_WIRE {
            return Some(text);
        }
        // Fallback for very large nationwide intensity reports: drop verbose XML-shaped
        // detail trees while preserving all typed domain fields (stations, areas, hypocenter).
        if let Some(data) = payload.get_mut("data").and_then(Value::as_object_mut) {
            data.insert("bodyDetail".to_string(), Value::Null);
            data.insert("headDetail".to_string(), Value::Null);
            data.insert("forecastIntensity".to_string(), Value::Null);
            data.insert("detailTrimmed".to_string(), json!(true));
        }
        let trimmed = serde_json::to_string(&payload).ok()?;
        if trimmed.len() <= MAX_WIRE {
            Some(trimmed)
        } else {
            None
        }
    }

    fn ingest(&self, v: &Value) {
        self.received.fetch_add(1, Ordering::Relaxed);
        match decode_frame(v) {
            Ok((channel, payload, key)) => {
                let Some(text) = Self::serialize_bounded(payload) else {
                    self.rejected.fetch_add(1, Ordering::Relaxed);
                    return;
                };
                let mut seen = self.seen.lock().unwrap();
                if !seen.keys.insert(key.clone()) {
                    self.duplicates.fetch_add(1, Ordering::Relaxed);
                    return;
                }
                seen.order.push_back(key.clone());
                if seen.order.len() > SEEN_LIMIT {
                    if let Some(old) = seen.order.pop_front() {
                        seen.keys.remove(&old);
                    }
                }
                drop(seen);
                let cached_val = serde_json::from_str::<Value>(&text).ok();
                let is_delivery_test = cached_val
                    .as_ref()
                    .is_some_and(Self::is_delivery_test_telegram);
                if let Some(ref val) = cached_val {
                    if !is_delivery_test {
                        self.latest_payloads.lock().unwrap()[channel as usize] = Some(val.clone());
                        let entry = json!({
                            "receivedAtUtc": Utc::now().to_rfc3339(),
                            "channel": channel.name(),
                            "product": val.get("product"),
                            "eventId": val.get("eventId"),
                            "serial": val.get("serial"),
                            "reportStatus": val.get("reportStatus"),
                            "isTest": val.get("isTest"),
                            "isTraining": val.get("isTraining"),
                            "title": val.pointer("/data/title"),
                            "payload": val,
                        });
                        let mut recent = self.recent_upstream_pushes.lock().unwrap();
                        recent.push_front(entry);
                        while recent.len() > RECENT_UPSTREAM_CAP {
                            recent.pop_back();
                        }
                    }
                }
                self.published.fetch_add(1, Ordering::Relaxed);
                let _ = self.channels[channel as usize].send(Arc::from(text));
                if let Some(dir) = Self::state_dir() {
                    if !is_delivery_test {
                        if let Some(ref val) = cached_val {
                            Self::append_archive_record(&dir, channel, &key, val, v);
                        }
                    }
                    self.save_persisted_state_to_dir(&dir);
                }
            }
            Err(DecodeError::Unsupported) => {
                self.unsupported.fetch_add(1, Ordering::Relaxed);
            }
            Err(_) => {
                self.rejected.fetch_add(1, Ordering::Relaxed);
            }
        }
    }
    fn record_sample(
        &self,
        status: &str,
        latency_ms: Option<f64>,
        code: Option<u16>,
        note: Option<String>,
    ) {
        if let Some(ms) = latency_ms {
            *self.last_latency_ms.lock().unwrap() = Some(ms);
        }
        let mut h = self.history.lock().unwrap();
        push_health_sample(&mut h, status, latency_ms, code, note);
    }

    pub fn health(&self) -> Value {
        let load = |x: &AtomicU64| x.load(Ordering::Relaxed);
        let enabled = self.enabled.load(Ordering::Relaxed);
        let connected = self.connected.load(Ordering::Relaxed);
        let last = load(&self.last_frame);
        let http_code = load(&self.last_http_status);
        let fails = load(&self.consecutive_failures);
        let retry_delay = load(&self.retry_delay_seconds);
        let latency_ms = *self.last_latency_ms.lock().unwrap();
        let next_attempt = self.next_attempt_at_utc.lock().unwrap().clone();
        let (uptime_pct, history) = {
            let h = self.history.lock().unwrap();
            (
                compute_uptime_percent(&h),
                h.iter().cloned().collect::<Vec<_>>(),
            )
        };
        let age_secs = if last == 0 {
            None
        } else {
            let now_ms = Utc::now().timestamp_millis().max(0) as u64;
            Some(((now_ms.saturating_sub(last)) as f64 / 1000.0 * 10.0).round() / 10.0)
        };
        let status = if !enabled {
            "disabled"
        } else if connected {
            "ok"
        } else if fails >= 3 {
            "down"
        } else {
            "degraded"
        };
        json!({
            "source": "JMA",
            "status": status,
            "healthy": enabled && connected,
            "connected": connected,
            "latencyMs": latency_ms,
            "httpStatus": if http_code == 0 { None } else { Some(http_code as u16) },
            "consecutiveFailures": fails,
            "retryDelaySeconds": if retry_delay == 0 { None } else { Some(retry_delay) },
            "nextAttemptAtUtc": next_attempt,
            "uptimePercent": uptime_pct,
            "history": history,
            "received": load(&self.received),
            "published": load(&self.published),
            "duplicates": load(&self.duplicates),
            "rejected": load(&self.rejected),
            "unsupported": load(&self.unsupported),
            "lastFrameEpochMs": if last == 0 { None } else { Some(last) },
            "lastFrameAgeSeconds": age_secs,
        })
    }
    pub fn export_history(&self) -> (Vec<HealthSample>, Option<f64>) {
        let h = self.history.lock().unwrap().iter().cloned().collect();
        let lat = *self.last_latency_ms.lock().unwrap();
        (h, lat)
    }

    pub fn restore_history(&self, samples: Vec<HealthSample>, last_latency_ms: Option<f64>) {
        let mut h = self.history.lock().unwrap();
        h.clear();
        for s in samples {
            h.push_back(s);
            while h.len() > 60 {
                h.pop_front();
            }
        }
        if last_latency_ms.is_some() {
            *self.last_latency_ms.lock().unwrap() = last_latency_ms;
        }
    }

    fn state_dir() -> Option<PathBuf> {
        let dir = std::env::var("RQ_STATE_DIR").ok()?;
        let trimmed = dir.trim();
        if trimmed.is_empty() {
            None
        } else {
            Some(PathBuf::from(trimmed))
        }
    }

    pub fn export_persisted_state(&self) -> PersistedJmaState {
        let payloads = self.latest_payloads.lock().unwrap();
        let seen_order = self.seen.lock().unwrap().order.iter().cloned().collect();
        let recent_upstream_pushes = self
            .recent_upstream_pushes
            .lock()
            .unwrap()
            .iter()
            .take(RECENT_UPSTREAM_CAP)
            .cloned()
            .collect();
        PersistedJmaState {
            eew: payloads[Channel::Eew as usize].clone(),
            information: payloads[Channel::Information as usize].clone(),
            tsunami: payloads[Channel::Tsunami as usize].clone(),
            advisory: payloads[Channel::Advisory as usize].clone(),
            received: self.received.load(Ordering::Relaxed),
            published: self.published.load(Ordering::Relaxed),
            duplicates: self.duplicates.load(Ordering::Relaxed),
            rejected: self.rejected.load(Ordering::Relaxed),
            unsupported: self.unsupported.load(Ordering::Relaxed),
            last_frame: self.last_frame.load(Ordering::Relaxed),
            seen_order,
            recent_upstream_pushes,
        }
    }

    pub fn restore_persisted_state(&self, snap: PersistedJmaState) {
        {
            let mut payloads = self.latest_payloads.lock().unwrap();
            payloads[Channel::Eew as usize] = snap.eew.filter(|v| !Self::is_delivery_test_telegram(v));
            payloads[Channel::Information as usize] = snap.information.filter(|v| !Self::is_delivery_test_telegram(v));
            payloads[Channel::Tsunami as usize] = snap.tsunami.filter(|v| !Self::is_delivery_test_telegram(v));
            payloads[Channel::Advisory as usize] = snap.advisory.filter(|v| !Self::is_delivery_test_telegram(v));
        }
        {
            let mut recent = self.recent_upstream_pushes.lock().unwrap();
            recent.clear();
            for item in snap.recent_upstream_pushes.into_iter().take(RECENT_UPSTREAM_CAP) {
                recent.push_back(item);
            }
        }
        self.received.store(snap.received, Ordering::Relaxed);
        self.published.store(snap.published, Ordering::Relaxed);
        self.duplicates.store(snap.duplicates, Ordering::Relaxed);
        self.rejected.store(snap.rejected, Ordering::Relaxed);
        self.unsupported.store(snap.unsupported, Ordering::Relaxed);
        self.last_frame.store(snap.last_frame, Ordering::Relaxed);
        {
            let mut seen = self.seen.lock().unwrap();
            seen.order.clear();
            seen.keys.clear();
            for key in snap.seen_order {
                if seen.keys.insert(key.clone()) {
                    seen.order.push_back(key);
                    if seen.order.len() > SEEN_LIMIT {
                        if let Some(old) = seen.order.pop_front() {
                            seen.keys.remove(&old);
                        }
                    }
                }
            }
        }
    }

    pub fn save_persisted_state(&self) {
        if let Some(dir) = Self::state_dir() {
            self.save_persisted_state_to_dir(&dir);
        }
    }

    pub fn save_persisted_state_to_dir(&self, dir: &Path) {
        let _ = std::fs::create_dir_all(dir);
        let path = dir.join("jma_state.json");
        let tmp = dir.join("jma_state.json.tmp");
        let snap = self.export_persisted_state();
        if let Ok(bytes) = serde_json::to_vec(&snap) {
            if std::fs::write(&tmp, bytes).is_ok() {
                let _ = std::fs::rename(&tmp, &path);
            }
        }
    }

    pub fn restore_persisted_state_from_dir(&self, dir: &Path) {
        let path = dir.join("jma_state.json");
        let Ok(raw) = std::fs::read_to_string(&path) else {
            return;
        };
        match serde_json::from_str::<PersistedJmaState>(&raw) {
            Ok(snap) => {
                self.restore_persisted_state(snap);
                tracing::info!("Restored persisted JMA state from {:?}", path);
            }
            Err(err) => {
                tracing::warn!("Failed to parse persisted JMA state at {:?}: {}", path, err);
            }
        }
    }

    fn append_archive_record(
        dir: &Path,
        channel: Channel,
        dedupe_key: &str,
        published: &Value,
        raw: &Value,
    ) {
        let archive_dir = dir.join("jma_archive");
        if std::fs::create_dir_all(&archive_dir).is_err() {
            return;
        }
        let day = Utc::now().format("%Y-%m-%d").to_string();
        let path = archive_dir.join(format!("jma-{}.jsonl", day));
        let record = json!({
            "receivedAtUtc": Utc::now().to_rfc3339(),
            "channel": channel.name(),
            "dedupeKey": dedupe_key,
            "published": published,
            "raw": raw,
        });
        if let Ok(mut line) = serde_json::to_string(&record) {
            line.push('\n');
            if let Ok(mut file) = OpenOptions::new().create(true).append(true).open(&path) {
                let _ = file.write_all(line.as_bytes());
            }
        }
    }

    pub fn recent_upstream_pushes(&self) -> Vec<Value> {
        self.recent_upstream_pushes
            .lock()
            .unwrap()
            .iter()
            .cloned()
            .collect()
    }

    pub fn latest_payloads(&self) -> Value {
        let guard = self.latest_payloads.lock().unwrap();
        json!({
            "eew": guard[Channel::Eew as usize],
            "information": guard[Channel::Information as usize],
            "tsunami": guard[Channel::Tsunami as usize],
            "advisory": guard[Channel::Advisory as usize],
        })
    }
    pub fn health_public(&self) -> Value {
        let full = self.health();
        json!({
            "source": "JMA",
            "status": full["status"],
            "healthy": full["healthy"],
            "connected": full["connected"],
            "latencyMs": full["latencyMs"],
            "httpStatus": full["httpStatus"],
            "consecutiveFailures": full["consecutiveFailures"],
            "retryDelaySeconds": full["retryDelaySeconds"],
            "nextAttemptAtUtc": full["nextAttemptAtUtc"],
            "uptimePercent": full["uptimePercent"],
            "history": full["history"],
            "lastFrameEpochMs": full["lastFrameEpochMs"],
            "lastFrameAgeSeconds": full["lastFrameAgeSeconds"],
        })
    }
    fn authorized(&self, headers: &HeaderMap) -> bool {
        let Some(expected) = self.access_token.as_deref() else {
            return true;
        };
        let Some(actual) = headers
            .get("authorization")
            .and_then(|v| v.to_str().ok())
            .and_then(|v| v.strip_prefix("Bearer "))
        else {
            return false;
        };
        // Fixed-length digest comparison avoids early return based on matching prefix.
        let a = Sha256::digest(expected.as_bytes());
        let b = Sha256::digest(actual.as_bytes());
        a.iter()
            .zip(b.iter())
            .fold(0u8, |diff, (x, y)| diff | (x ^ y))
            == 0
    }
    pub fn spawn(self: &Arc<Self>) {
        if std::env::var("RQ_JMA_ENABLED").as_deref() != Ok("1") {
            return;
        }
        let Ok(key) = std::env::var("RQ_JMA_UPSTREAM_KEY") else {
            return;
        };
        if key.trim().is_empty() || self.enabled.swap(true, Ordering::SeqCst) {
            return;
        }
        let this = self.clone();
        tokio::spawn(async move {
            let client = match reqwest::Client::builder()
                .timeout(Duration::from_secs(15))
                .redirect(reqwest::redirect::Policy::none())
                .build()
            {
                Ok(c) => c,
                Err(_) => return,
            };
            let mut delay = 5u64;
            loop {
                let started = std::time::Instant::now();
                let result = this.run_connection(&client, &key).await;
                this.connected.store(false, Ordering::Relaxed);
                let mut rate_limited = false;
                if let Err(reason) = result {
                    let fails = this.consecutive_failures.fetch_add(1, Ordering::Relaxed) + 1;
                    if reason == "ticket request rate limited (429)" {
                        rate_limited = true;
                    }
                    let code = this.last_http_status.load(Ordering::Relaxed);
                    this.record_sample(
                        if fails >= 3 { "down" } else { "degraded" },
                        None,
                        if code == 0 { None } else { Some(code as u16) },
                        Some(reason.to_string()),
                    );
                    tracing::warn!("JMA connection ended: {reason}");
                }
                if started.elapsed() >= Duration::from_secs(120) {
                    delay = 5;
                }
                if rate_limited && delay < 60 {
                    delay = 60;
                }
                this.retry_delay_seconds.store(delay, Ordering::Relaxed);
                *this.next_attempt_at_utc.lock().unwrap() =
                    Some((Utc::now() + chrono::Duration::seconds(delay as i64)).to_rfc3339());
                tokio::time::sleep(Duration::from_secs(delay)).await;
                delay = (delay * 2).min(300);
            }
        });
    }
    async fn close_upstream_socket(client: &reqwest::Client, key: &str, socket_id: &str) {
        if socket_id.is_empty()
            || !socket_id
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
        {
            return;
        }
        let delete_url = format!("https://api.dmdata.jp/v2/socket/{socket_id}");
        let _ = tokio::time::timeout(
            Duration::from_secs(5),
            client.delete(&delete_url).basic_auth(key, Some("")).send(),
        )
        .await;
    }
    async fn run_connection(
        &self,
        client: &reqwest::Client,
        key: &str,
    ) -> Result<(), &'static str> {
        let ticket_started = std::time::Instant::now();
        let resp = client.post("https://api.dmdata.jp/v2/socket").basic_auth(key, Some(""))
            .json(&json!({"classifications":["telegram.earthquake","eew.forecast"],"test":"including","appName":"RhythmQuake Gateway","formatMode":"raw"}))
            .send().await.map_err(|_| "ticket request failed")?;
        let status_code = resp.status().as_u16();
        self.last_http_status
            .store(status_code as u64, Ordering::Relaxed);
        if !resp.status().is_success() {
            tracing::warn!("JMA ticket request rejected with HTTP {status_code}");
            if status_code == 429 {
                return Err("ticket request rate limited (429)");
            }
            return Err("ticket request rejected");
        }
        let handshake_ms = (ticket_started.elapsed().as_secs_f64() * 1000.0 * 10.0).round() / 10.0;
        let ticket: Value = resp.json().await.map_err(|_| "invalid ticket response")?;
        let socket_id = ticket.pointer("/socket/id").and_then(|v| {
            v.as_u64()
                .map(|n| n.to_string())
                .or_else(|| v.as_str().map(str::to_owned))
        });
        let run_res = self.run_ws_session(&ticket, handshake_ms).await;
        if let Some(id) = socket_id.as_deref() {
            Self::close_upstream_socket(client, key, id).await;
        }
        run_res
    }
    async fn run_ws_session(&self, ticket: &Value, handshake_ms: f64) -> Result<(), &'static str> {
        let url = ticket
            .pointer("/websocket/url")
            .and_then(Value::as_str)
            .ok_or("missing ticket URL")?;
        let parsed = url::Url::parse(url).map_err(|_| "invalid ticket URL")?;
        if parsed.scheme() != "wss"
            || !parsed
                .host_str()
                .is_some_and(|h| h.ends_with(".api.dmdata.jp"))
        {
            return Err("invalid endpoint");
        }
        let mut request = url
            .into_client_request()
            .map_err(|_| "invalid WS request")?;
        request
            .headers_mut()
            .insert("Sec-WebSocket-Protocol", "dmdata.v2".parse().unwrap());
        let config = WebSocketConfig {
            max_message_size: Some(MAX_WIRE),
            max_frame_size: Some(MAX_WIRE),
            ..Default::default()
        };
        let (mut ws, _) = tokio::time::timeout(
            Duration::from_secs(20),
            tokio_tungstenite::connect_async_with_config(request, Some(config), false),
        )
        .await
        .map_err(|_| "WS connect timeout")?
        .map_err(|_| "WS connect failed")?;
        let mut started = false;
        let start_deadline = tokio::time::Instant::now() + Duration::from_secs(30);
        let mut probe_interval = tokio::time::interval(Duration::from_secs(30));
        probe_interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        let mut ping_sent_at: Option<std::time::Instant> = None;
        loop {
            let msg = if started {
                tokio::select! {
                    _ = probe_interval.tick() => {
                        ping_sent_at = Some(std::time::Instant::now());
                        tokio::time::timeout(Duration::from_secs(5), ws.send(UpMessage::Ping(b"rq".to_vec())))
                            .await
                            .map_err(|_| "WS ping write timeout")?
                            .map_err(|_| "WS ping write failed")?;
                        continue;
                    }
                    res = tokio::time::timeout(Duration::from_secs(125), ws.next()) => {
                        res.map_err(|_| "heartbeat timeout")?
                            .ok_or("WS closed")?
                            .map_err(|_| "WS read failed")?
                    }
                }
            } else {
                tokio::time::timeout_at(start_deadline, ws.next())
                    .await
                    .map_err(|_| "heartbeat timeout")?
                    .ok_or("WS closed")?
                    .map_err(|_| "WS read failed")?
            };
            self.last_frame.store(
                Utc::now().timestamp_millis().max(0) as u64,
                Ordering::Relaxed,
            );
            let reply = match msg {
                UpMessage::Text(text) => {
                    let v: Value = serde_json::from_str(&text).map_err(|_| "invalid WS JSON")?;
                    match v.get("type").and_then(Value::as_str) {
                        Some("start") => {
                            started = true;
                            self.connected.store(true, Ordering::Relaxed);
                            self.consecutive_failures.store(0, Ordering::Relaxed);
                            self.retry_delay_seconds.store(0, Ordering::Relaxed);
                            *self.next_attempt_at_utc.lock().unwrap() = None;
                            self.record_sample("ok", Some(handshake_ms), Some(200), None);
                            None
                        }
                        Some("ping") => Some(UpMessage::Text(
                            json!({"type":"pong","pingId":v.get("pingId")}).to_string(),
                        )),
                        Some("data") if started => {
                            self.ingest(&v);
                            None
                        }
                        Some("error") => return Err("upstream protocol error"),
                        _ => None,
                    }
                }
                UpMessage::Ping(bytes) => Some(UpMessage::Pong(bytes)),
                UpMessage::Pong(_) => {
                    if let Some(sent) = ping_sent_at.take() {
                        let rtt = (sent.elapsed().as_secs_f64() * 1000.0 * 10.0).round() / 10.0;
                        self.record_sample("ok", Some(rtt), Some(200), None);
                    }
                    None
                }
                UpMessage::Close(_) => return Ok(()),
                _ => None,
            };
            if let Some(reply) = reply {
                tokio::time::timeout(Duration::from_secs(5), ws.send(reply))
                    .await
                    .map_err(|_| "WS write timeout")?
                    .map_err(|_| "WS write failed")?;
            }
        }
    }
}

async fn send(socket: &mut WebSocket, msg: Message) -> bool {
    matches!(
        tokio::time::timeout(Duration::from_secs(5), socket.send(msg)).await,
        Ok(Ok(()))
    )
}
async fn stream(
    mut socket: WebSocket,
    state: Arc<GatewayState>,
    channel: Channel,
    remote: String,
    mut rx: broadcast::Receiver<Arc<str>>,
    _permit: tokio::sync::OwnedSemaphorePermit,
) {
    let (client_id, mut kill_rx) = state.register_client(channel.name(), remote);
    let mut heartbeat = tokio::time::interval(Duration::from_secs(30));
    loop {
        tokio::select! {
            _ = kill_rx.recv() => {
                let _ = socket.close().await;
                break;
            }
            result = rx.recv() => match result {
                Ok(data) => {
                    if !send(&mut socket, Message::Text(data.to_string())).await { break; }
                    state.increment_client_messages(client_id);
                },
                Err(_) => break, // lagging clients must reconnect; no silent message gaps
            },
            result = socket.recv() => match result {
                Some(Ok(Message::Ping(bytes))) => { if !send(&mut socket, Message::Pong(bytes)).await { break; } },
                Some(Ok(Message::Close(_))) | None | Some(Err(_)) => break,
                _ => {}
            },
            _ = heartbeat.tick() => { if !send(&mut socket, Message::Ping(Vec::new())).await { break; } }
        }
    }
    state.unregister_client(client_id);
}
fn extract_jma_remote(headers: &HeaderMap, addr: Option<std::net::SocketAddr>) -> String {
    if let Some(rip) = headers.get("x-real-ip").and_then(|v| v.to_str().ok()) {
        return rip.to_string();
    }
    if let Some(xff) = headers.get("x-forwarded-for").and_then(|v| v.to_str().ok()) {
        if let Some(first) = xff.split(',').next() {
            return first.trim().to_string();
        }
    }
    addr.map(|a| a.to_string())
        .unwrap_or_else(|| "unknown".to_string())
}
async fn route(
    state: Arc<GatewayState>,
    headers: HeaderMap,
    addr: Option<axum::extract::ConnectInfo<std::net::SocketAddr>>,
    ws: WebSocketUpgrade,
    channel: Channel,
) -> Response {
    if !state.jma.authorized(&headers) {
        return (
            StatusCode::UNAUTHORIZED,
            Json(json!({"error":"unauthorized"})),
        )
            .into_response();
    }
    if !state.jma.enabled.load(Ordering::Relaxed) {
        return (
            StatusCode::SERVICE_UNAVAILABLE,
            Json(json!({"error":"unavailable"})),
        )
            .into_response();
    }
    let Ok(permit) = state.jma.slots.clone().try_acquire_owned() else {
        return StatusCode::SERVICE_UNAVAILABLE.into_response();
    };
    let rx = state.jma.channels[channel as usize].subscribe();
    let remote = extract_jma_remote(&headers, addr.map(|a| a.0));
    ws.max_message_size(4096)
        .max_frame_size(4096)
        .on_upgrade(move |s| stream(s, state, channel, remote, rx, permit))
        .into_response()
}
macro_rules! handler {
    ($name:ident,$channel:expr) => {
        pub async fn $name(
            State(state): State<Arc<GatewayState>>,
            headers: HeaderMap,
            addr: Option<axum::extract::ConnectInfo<std::net::SocketAddr>>,
            ws: WebSocketUpgrade,
        ) -> Response {
            route(state, headers, addr, ws, $channel).await
        }
    };
}
handler!(eew_ws, Channel::Eew);
handler!(information_ws, Channel::Information);
handler!(tsunami_ws, Channel::Tsunami);
handler!(advisory_ws, Channel::Advisory);
pub async fn health(State(state): State<Arc<GatewayState>>) -> Response {
    crate::json_resp(StatusCode::OK, state.jma.health())
}

#[cfg(test)]
mod tests {
    use super::*;
    const EQ: &str = include_str!(
        "../../../../test/fixtures/jma_lpgm_20261108/20261107160836_0_VXSE53_010000.xml"
    );
    const LPGM: &str = include_str!(
        "../../../../test/fixtures/jma_lpgm_20261108/20261107161354_0_VXSE62_010000.xml"
    );
    const TSUNAMI: &str = include_str!(
        "../../../../test/fixtures/jma_tsunami/32-39_11_02_250206_VTSE41.original.xml"
    );
    fn frame(product: &str, test: bool, xml: &str) -> Value {
        json!({"type":"data","head":{"type":product,"test":test},"classification":if product=="VXSE45" {"eew.forecast"} else {"telegram.earthquake"},"format":"xml","encoding":"utf-8","compression":null,"body":xml})
    }
    #[test]
    fn eew_typed_fields_and_special_hypocenters() {
        // Synthetic regression based on JMA 566 XML layout, not a live EEW capture.
        let report=EEW.replace("<Code>31</Code>","<Code>00</Code>")
            .replace("<Hypocenter><Area>","<Hypocenter><Area>")
            .replace("</Area></Hypocenter>","<LandOrSea>内陸</LandOrSea><ReduceName>試験県</ReduceName><ReduceCode>9430</ReduceCode></Area><Accuracy><Epicenter rank=\"2\" rank2=\"2\">NaN</Epicenter><Depth rank=\"2\">NaN</Depth><MagnitudeCalculation rank=\"5\">NaN</MagnitudeCalculation><NumberOfMagnitudeCalculation>2</NumberOfMagnitudeCalculation></Accuracy></Hypocenter>")
            .replace("<Pref><Area>","<Pref><Name>試験県</Name><Code>9430</Code><Area>")
            .replace("<Code>123</Code><ForecastInt>","<Code>123</Code><Category><Kind><Code>09</Code><Name>緊急地震速報（予報）</Name></Kind></Category><ForecastInt>")
            .replace("<To>5+</To>","<To>over</To>")
            .replace("<To>2</To>","<To>over</To>")
            .replace("<Pref><Name>","<Appendix><MaxIntChange>1</MaxIntChange><MaxLgIntChange>0</MaxLgIntChange><MaxIntChangeReason>9</MaxIntChangeReason></Appendix><Pref><Name>");
        let (_, e) = decode_xml("VXSE45", true, &report, "now").unwrap();
        let d = &e["data"];
        assert_eq!(d["isWarn"], false);
        assert_eq!(d["isPLUM"], false);
        assert_eq!(d["hasPlumForecast"], true);
        assert_eq!(d["isIPF"], true);
        assert_eq!(d["isHypocenterUsable"], true);
        assert_eq!(d["accuracy"]["magnitudeStationCountCode"], "2");
        assert_eq!(d["landOrSea"], "内陸");
        assert_eq!(d["maxIntensity"], "5-");
        assert_eq!(d["predictedIntensity"]["to"], "over");
        assert_eq!(d["maxLgInt"], 1);
        assert_eq!(d["forecastAreas"][0]["isPLUM"], true);
        assert_eq!(d["forecastAreas"][0]["isWarning"], false);
        assert_eq!(
            d["forecastAreas"][0]["arrivalTimeMeaning"],
            "plum_first_prediction"
        );
        assert_eq!(d["maxIntChangeReason"], "9");
        let warning = report.replace("<Code>09</Code>", "<Code>19</Code>");
        let (_, e) = decode_xml("VXSE45", true, &warning, "now").unwrap();
        assert_eq!(e["data"]["isWarn"], true);
        assert_eq!(e["data"]["forecastAreas"][0]["isWarning"], true);
        let plum = report
            .replace(
                "</OriginTime>",
                "</OriginTime><Condition>仮定震源要素</Condition>",
            )
            .replace("<Magnitude>5.1</Magnitude>", "<Magnitude>1.0</Magnitude>");
        let (_, e) = decode_xml("VXSE45", true, &plum, "now").unwrap();
        assert_eq!(e["data"]["isPLUM"], true);
        assert_eq!(e["data"]["isHypocenterUsable"], false);
        assert!(e["data"]["hypocenter"]["magnitude"].is_null());
        assert!(e["data"]["hypocenter"]["depth"].is_null());
        assert_eq!(e["data"]["reportedHypocenter"]["magnitude"], 1.0);
        let level = report
            .replace("<OriginTime>2026-01-01T00:00:00+09:00</OriginTime>", "")
            .replace("<Magnitude>5.1</Magnitude>", "<Magnitude>NaN</Magnitude>")
            .replace("rank=\"5\"", "rank=\"8\"");
        let (_, e) = decode_xml("VXSE45", true, &level, "now").unwrap();
        assert_eq!(e["data"]["isLevelDetection"], true);
        assert_eq!(e["data"]["isPLUM"], false);
        assert_eq!(e["data"]["isHypocenterUsable"], false);
        assert!(e["data"]["hypocenter"]["magnitude"].is_null());
        let final_report = report.replace(
            "</Body>",
            "<NextAdvisory>この情報をもって、緊急地震速報：最終報とします。</NextAdvisory></Body>",
        );
        assert_eq!(
            decode_xml("VXSE45", true, &final_report, "now").unwrap().1["isFinal"],
            true
        );
        let cancel="<Report><Control><Status>訓練</Status></Control><Head><EventID>test-eew</EventID><InfoType>取消</InfoType></Head><Body><Text>取消</Text></Body></Report>";
        let (_, e) = decode_xml("VXSE45", true, cancel, "now").unwrap();
        assert_eq!(e["isCanceled"], true);
        assert_eq!(e["isFinal"], true);
        assert!(e["data"]["isWarn"].is_null());
        assert!(e["data"]["maxIntensity"].is_null());
    }

    #[test]
    fn information_typed_fields_survive_full_report() {
        const FULL: &str = include_str!(
            "../../../../test/fixtures/jma_lpgm_20261108/20261107161257_0_VXSE53_010000.xml"
        );
        let (_, v) = decode_xml("VXSE53", false, FULL, "now").unwrap();
        let d = &v["data"];
        assert_eq!(d["areas"].as_array().unwrap().len(), 68);
        assert_eq!(d["cities"].as_array().unwrap().len(), 710);
        assert_eq!(d["stations"].as_array().unwrap().len(), 1343);
        assert_eq!(d["maxIntensity"], "5+");
        assert_eq!(d["domesticTsunami"], "None");
        assert!(d["foreignTsunami"].is_null());
        assert_eq!(d["comments"]["forecast"]["codes"], json!(["0215", "0241"]));
        assert_eq!(d["hypocenter"]["magnitudeType"], "Mj");
        let text = JmaState::serialize_bounded(v).expect("complete typed report fits wire bound");
        let parsed: Value = serde_json::from_str(&text).unwrap();
        assert_eq!(parsed["data"]["stations"].as_array().unwrap().len(), 1343);
        assert_eq!(
            parsed["data"]["comments"]["forecast"]["codes"],
            json!(["0215", "0241"])
        );
        let (_, v) = decode_xml("VXSE62", false, LPGM, "now").unwrap();
        let d = &v["data"];
        assert_eq!(d["maxLgInt"], 1);
        assert_eq!(d["lgCategory"], "1");
        assert_eq!(d["areas"].as_array().unwrap().len(), 3);
        assert_eq!(d["stations"].as_array().unwrap().len(), 4);
        assert_eq!(d["stations"][0]["lgInt"], 1);
        assert_eq!(d["stations"][0]["sva"], 6.4);
        assert_eq!(
            d["stations"][0]["lgIntPerPeriod"].as_array().unwrap().len(),
            7
        );
        assert!(d["stations"][0]["prefecture"].is_string());
        assert!(d["stations"][0]["area"].is_string());
        assert!(d["detailUrl"]
            .as_str()
            .unwrap()
            .contains("eventId=20261108010441"));
    }

    #[test]
    fn tsunami_comments_and_unknowns() {
        let xml="<Body><Comments><ForecastComment><Code>0221 0229</Code></ForecastComment></Comments></Body>";
        let doc = Document::parse(xml).unwrap();
        assert_eq!(
            tsunami_comment_status(doc.root_element()),
            (Some("Checking"), Some("WarningPacificWide"))
        );
        let xml="<Body><Comments><ForecastComment><Code>0212 0230 0227</Code></ForecastComment></Comments></Body>";
        let doc = Document::parse(xml).unwrap();
        assert_eq!(
            tsunami_comment_status(doc.root_element()),
            (Some("NonEffective"), Some("NonEffectiveNearby"))
        );
        let xml="<Body><Comments><ForecastComment><Code>9999</Code></ForecastComment></Comments></Body>";
        let doc = Document::parse(xml).unwrap();
        assert_eq!(tsunami_comment_status(doc.root_element()), (None, None));
        assert_eq!(forecast_kind(Some("99")), (None, None));
        assert_eq!(
            coordinate("+34.2+135.3-10000"),
            Some((34.2, 135.3, Some(10.0)))
        );
    }
    #[test]
    fn real_fixtures_and_routing() {
        let (c, e) = decode_xml("VXSE53", false, EQ, "now").unwrap();
        assert_eq!(c, Channel::Information);
        assert_eq!(e["type"], "earthquake");
        let (c, l) = decode_xml("VXSE62", false, LPGM, "now").unwrap();
        assert_eq!(c, Channel::Information);
        assert_eq!(l["type"], "lpgm");
        assert_eq!(l["eventId"], "20261108010441");
        assert_eq!(l["data"]["maxLongPeriodClass"], 1);
        assert_eq!(l["data"]["hypocenter"]["depth"], 40.0);
        assert_eq!(l["data"]["stations"][0]["sva"], 6.4);
        assert_eq!(
            l["data"]["stations"][0]["svaPerPeriod"]
                .as_array()
                .unwrap()
                .len(),
            7
        );
        let (c, t) = decode_xml("VTSE41", false, TSUNAMI, "now").unwrap();
        assert_eq!(c, Channel::Tsunami);
        assert_eq!(t["isTraining"], false);
        assert!(t["serial"].is_null());
        assert_eq!(t["data"]["tsunamiForecastAreas"][0]["kind"]["code"], "53");
        assert!(t["data"]["tsunamiForecastAreas"][0]["maxHeight"]["value"].is_null());
        assert_eq!(
            t["data"]["tsunamiForecastAreas"][0]["maxHeight"]["description"],
            "巨大"
        );
        assert!(!t.to_string().contains("<Report"));
    }
    #[test]
    fn training_and_test_never_normal() {
        for product in ["VXSE45", "VTSE41"] {
            let raw = TSUNAMI.replace("<Status>通常</Status>", "<Status>訓練</Status>");
            let (_, p) = decode_xml(product, false, &raw, "now").unwrap();
            assert_eq!(p["isTraining"], true);
            assert_eq!(p["isTest"], true);
            let (_, p) = decode_xml(product, true, TSUNAMI, "now").unwrap();
            assert_eq!(p["isTest"], true);
            assert_eq!(
                decode_xml(
                    product,
                    false,
                    &TSUNAMI.replace("<Status>通常</Status>", "<Status>unknown</Status>"),
                    "now"
                ),
                Err(DecodeError::UnsafeStatus)
            );
        }
    }
    #[test]
    fn dedup_and_isolated_channels() {
        let s = JmaState::new();
        let mut info = s.channels[Channel::Information as usize].subscribe();
        let mut tsunami = s.channels[Channel::Tsunami as usize].subscribe();
        let mut eew = s.channels[Channel::Eew as usize].subscribe();
        let v = frame("VXSE62", false, LPGM);
        s.ingest(&v);
        s.ingest(&v);
        assert!(info.try_recv().is_ok());
        assert!(info.try_recv().is_err());
        assert!(tsunami.try_recv().is_err());
        assert!(eew.try_recv().is_err());
        s.ingest(&frame("VTSE41", false, TSUNAMI));
        assert!(tsunami.try_recv().is_ok());
        s.ingest(&frame("VTSE41", true, TSUNAMI));
        assert_eq!(
            serde_json::from_str::<Value>(&tsunami.try_recv().unwrap()).unwrap()["isTest"],
            true
        );
        assert_eq!(s.health()["duplicates"], 1);
    }
    #[test]
    fn compressed_and_unsupported() {
        use std::io::Write;
        let mut gz = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
        gz.write_all(LPGM.as_bytes()).unwrap();
        let mut v = frame("VXSE62", false, LPGM);
        v["encoding"] = json!("base64");
        v["compression"] = json!("gzip");
        v["body"] = json!(STANDARD.encode(gz.finish().unwrap()));
        assert!(decode_frame(&v).is_ok());
        v["head"]["type"] = json!("IXAC41");
        v["format"] = json!("binary");
        assert_eq!(decode_frame(&v), Err(DecodeError::Unsupported));
        v["head"]["type"] = json!("VXSE62");
        v["format"] = json!("xml");
        v["head"]["test"] = Value::Null;
        assert_eq!(decode_frame(&v), Err(DecodeError::UnsafeStatus));
    }
    // Synthetic EEW/advisory messages are deliberately minimal; real fixture
    // coverage is separate. These exercise routing and non-normal flags.
    const EEW: &str = r#"<Report xmlns="http://xml.kishou.go.jp/jmaxml1/">
    <Control><Title>緊急地震速報（地震動予報）</Title><Status>訓練</Status></Control>
    <Head><Title>緊急地震速報（地震動予報）</Title><EventID>test-eew</EventID><Serial>2</Serial><InfoType>発表</InfoType>
    <Headline><Information><Item><Kind><Name>緊急地震速報（警報）</Name><Code>31</Code></Kind></Item></Information></Headline></Head>
    <Body><Earthquake><OriginTime>2026-01-01T00:00:00+09:00</OriginTime><Hypocenter><Area><Name>試験</Name><Code>001</Code><Coordinate>+35.0+140.0-10000/</Coordinate></Area></Hypocenter><Magnitude>5.1</Magnitude></Earthquake>
    <Intensity><Forecast><ForecastInt><From>5-</From><To>5+</To></ForecastInt><ForecastLgInt><From>1</From><To>2</To></ForecastLgInt>
    <Pref><Area><Name>試験区域</Name><Code>123</Code><ForecastInt><From>4</From><To>5-</To></ForecastInt><ArrivalTime>2026-01-01T00:00:20+09:00</ArrivalTime></Area></Pref>
    </Forecast></Intensity></Body></Report>"#;
    const ADVISORY: &str = r#"<Report xmlns="http://xml.kishou.go.jp/jmaxml1/"><Control><Status>通常</Status></Control><Head><Title>南海トラフ地震臨時情報</Title><EventID>test-advisory</EventID><InfoType>発表</InfoType></Head><Body><Text>synthetic sample</Text></Body></Report>"#;

    #[tokio::test]
    async fn four_ws_routes_and_training_flags() {
        let mut state = GatewayState::new(crate::state::RuntimeConfig::from_env());
        let mut jma = JmaState::new();
        Arc::get_mut(&mut jma).unwrap().access_token = Some("local-test-only".into());
        jma.enabled.store(true, Ordering::Relaxed);
        Arc::get_mut(&mut state).unwrap().jma = jma.clone();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let app = crate::build_router(state);
        let server = tokio::spawn(async move {
            axum::serve(listener, app).await.unwrap();
        });
        let mut clients = Vec::new();
        let routes = ["jma-eew", "jma-information", "jma-tsunami", "jma-advisory"];
        for route in routes {
            let url = format!("ws://{addr}/{route}");
            let denied = tokio_tungstenite::connect_async(&url).await;
            assert!(
                matches!(denied,Err(tokio_tungstenite::tungstenite::Error::Http(r)) if r.status().as_u16()==401)
            );
            let mut request = url.into_client_request().unwrap();
            request
                .headers_mut()
                .insert("Authorization", "Bearer local-test-only".parse().unwrap());
            let (ws, _) = tokio_tungstenite::connect_async(request).await.unwrap();
            clients.push(ws);
        }
        jma.ingest(&frame("VXSE45", true, EEW));
        jma.ingest(&frame("VXSE62", false, LPGM));
        jma.ingest(&frame(
            "VTSE41",
            true,
            &TSUNAMI.replace("<Status>通常</Status>", "<Status>訓練</Status>"),
        ));
        jma.ingest(&frame("VYSE50", false, ADVISORY));
        for (i, client) in clients.iter_mut().enumerate() {
            let received = tokio::time::timeout(Duration::from_secs(3), async {
                loop {
                    match client.next().await.unwrap().unwrap() {
                        UpMessage::Text(s) => break serde_json::from_str::<Value>(&s).unwrap(),
                        UpMessage::Ping(p) => client.send(UpMessage::Pong(p)).await.unwrap(),
                        _ => {}
                    }
                }
            })
            .await
            .unwrap();
            assert_eq!(received["source"], "JMA");
            assert_eq!(
                received["type"],
                ["eew", "lpgm", "tsunami_forecast", "nankai_emergency"][i]
            );
            assert_eq!(received["isTraining"], i == 0 || i == 2);
            assert_eq!(received["isTest"], i == 0 || i == 2);
            assert!(received.get("body").is_none());
            if i == 0 {
                assert_eq!(received["data"]["isWarning"], true);
                assert_eq!(received["data"]["predictedIntensity"]["from"], "5-");
                assert_eq!(received["data"]["forecastAreas"][0]["code"], "123");
            }
        }
        server.abort();
    }
    #[test]
    fn fail_closed_auth() {
        let mut s = JmaState::new();
        Arc::get_mut(&mut s).unwrap().access_token = None;
        let mut h = HeaderMap::new();
        assert!(s.authorized(&h));
        Arc::get_mut(&mut s).unwrap().access_token = Some("example".into());
        assert!(!s.authorized(&h));
        h.insert("authorization", "Bearer wrong".parse().unwrap());
        assert!(!s.authorized(&h));
        h.insert("authorization", "Bearer example".parse().unwrap());
        assert!(s.authorized(&h));
    }
    #[test]
    fn public_health_redacts_counters_and_large_payload_trims_detail() {
        let s = JmaState::new();
        let pub_h = s.health_public();
        assert_eq!(pub_h["source"], "JMA");
        assert!(pub_h.get("received").is_none());
        assert!(pub_h.get("rejected").is_none());

        let huge_detail = "x".repeat(MAX_WIRE + 1024);
        let payload = json!({
            "type": "earthquake",
            "source": "JMA",
            "data": {
                "maxIntensity": "6+",
                "stations": [{"name": "TestStation", "intensity": "6+"}],
                "bodyDetail": huge_detail,
                "headDetail": {"a": 1}
            }
        });
        let out = JmaState::serialize_bounded(payload).expect("should trim verbose details");
        let parsed: Value = serde_json::from_str(&out).unwrap();
        assert_eq!(parsed["data"]["maxIntensity"], "6+");
        assert_eq!(parsed["data"]["stations"][0]["name"], "TestStation");
        assert_eq!(parsed["data"]["detailTrimmed"], true);
        assert!(parsed["data"]["bodyDetail"].is_null());
    }

    #[test]
    fn delivery_test_ignored_but_test_and_real_reports_saved_up_to_5() {
        let s = JmaState::new();
        // 1. VXSE42 配信テスト (delivery test) must NOT be saved in latest_payloads or recent_upstream_pushes
        let delivery_test_xml = EEW
            .replace("緊急地震速報（地震動予報）", "緊急地震速報配信テスト")
            .replace("test-eew", "20261202150000")
            .replace("<Status>訓練</Status>", "<Status>試験</Status>");
        s.ingest(&frame("VXSE42", true, &delivery_test_xml));
        assert!(s.latest_payloads()["eew"].is_null());
        assert_eq!(s.recent_upstream_pushes().len(), 0);

        // 2. VXSE45 訓練報 / 测试报 MUST be saved in latest_payloads and recent_upstream_pushes
        let training_xml = EEW.replace("test-eew", "20261202151000");
        s.ingest(&frame("VXSE45", true, &training_xml));
        assert_eq!(s.latest_payloads()["eew"]["eventId"], "20261202151000");
        assert_eq!(s.recent_upstream_pushes().len(), 1);

        // 3. Push 6 more valid reports -> ring buffer capped at 5 newest
        for i in 1..=6 {
            let xml = EEW
                .replace("test-eew", &format!("2026120215{:02}00", 20 + i))
                .replace("<Status>訓練</Status>", "<Status>通常</Status>");
            s.ingest(&frame("VXSE45", false, &xml));
        }
        let recent = s.recent_upstream_pushes();
        assert_eq!(recent.len(), 5);
        assert_eq!(recent[0]["eventId"], "20261202152600");
        assert_eq!(recent[4]["eventId"], "20261202152200");
    }
}