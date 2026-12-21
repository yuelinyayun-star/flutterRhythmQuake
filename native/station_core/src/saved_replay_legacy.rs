//! Read-only, bounded index of existing v1/v2 report-only imports.
//! The established host handles typed payloads, compatible local clocks, the
//! legacy compressed station readers, and temporary directory materialization.
use crate::replay_files::legacy_station;
use crate::unified_event_policy::iso_utc;
use serde_json::{json, value::RawValue, Value};
use std::collections::HashMap;
use std::io::{self, Write};

#[path = "replay_files_zip_arrivals.rs"]
mod wide_clock;

type Fields = HashMap<String, Box<RawValue>>;
const LIMIT: usize = 1024 * 1024;
const FORMAT: &str = "不是受支持的 RhythmQuake 回放包";

fn raw<'a>(v: &'a Fields, key: &str) -> &'a str {
    v.get(key).map_or("null", |field| field.get())
}
fn value(v: &Fields, key: &str) -> Value {
    serde_json::from_str(raw(v, key)).unwrap_or(Value::Null)
}
fn error(label: &'static str) -> Value {
    json!({"indexVersion":1,"error":label})
}
fn legacy() -> Value {
    json!({"indexVersion":1,"useLegacy":true})
}

fn compressed_directory(value: &Value) -> Result<Option<Value>, &'static str> {
    let Some(blocks) = value.as_array().filter(|rows| rows.len() <= 8192) else {
        return Err("Invalid compressed station archive");
    };
    let mut ranked = Vec::new();
    let mut times = std::collections::HashSet::new();
    let mut compatible_only = false;
    for (block_id, block) in blocks.iter().enumerate() {
        let Some(rows) = block["frames"].as_array().filter(|_| {
            block["dataIsString"] == true
                && block["sha256"].as_str().is_some_and(|digest| {
                    digest.len() == 64
                        && digest
                            .bytes()
                            .all(|ch| matches!(ch, b'0'..=b'9' | b'a'..=b'f'))
                })
        }) else {
            return if compatible_only {
                Ok(None)
            } else {
                Err("Invalid compressed station block")
            };
        };
        if ranked.len() + rows.len() > 1_000_000 {
            return if compatible_only {
                Ok(None)
            } else {
                Err("Too many station replay frames")
            };
        }
        for (offset, row) in rows.iter().enumerate() {
            let Some(pair) = row.as_array().filter(|row| row.len() == 2) else {
                return if compatible_only {
                    Ok(None)
                } else {
                    Err("Invalid station block index")
                };
            };
            let (Some(time), Some(kind)) = (pair[0].as_str(), pair[1].as_str()) else {
                return if compatible_only {
                    Ok(None)
                } else {
                    Err("Invalid station block index")
                };
            };
            if !["nied", "snet", "kma", "cwa", "seisjs", "palert", "lpgm"].contains(&kind) {
                return if compatible_only {
                    Ok(None)
                } else {
                    Err("Invalid station block index")
                };
            }
            let Some(micros) = legacy_station::receipt(time).filter(|&us| iso_utc(us) == time)
            else {
                // Preserve Dart's DateTime spelling/error rules. Do not skip
                // ahead and mask this row with a later malformed descriptor.
                return Ok(None);
            };
            compatible_only |= !times.insert(micros);
            ranked.push((micros, block_id, offset, kind));
        }
    }
    if compatible_only {
        // The old comparison only considered time; equal-item order is not
        // promised by Dart's unstable List.sort.
        return Ok(None);
    }
    ranked.sort_unstable_by_key(|entry| entry.0);
    Ok(Some(json!(ranked)))
}

pub(super) fn index(command: &Value) -> Value {
    let Some(text) = command["manifest"]
        .as_str()
        .filter(|text| text.len() <= LIMIT)
    else {
        return legacy();
    };
    // Preserve the previous JSON parser's detailed syntax/UTF8 failures and
    // compatibility with future input shapes rather than inventing new errors.
    let Ok(v) = serde_json::from_str::<Fields>(text) else {
        return legacy();
    };
    index_parts(v, false)
}

fn index_parts(v: Fields, wide: bool) -> Value {
    // A large container never crosses the actor. The host supplies only
    // the archive header while its opaque compressed body stays in scratch.
    let station_archive = value(&v, "stationArchive");
    let projected_stations = !station_archive.is_null()
        && station_archive["format"] == "station-json-gzip-blocks-v1"
        && station_archive["projectedBody"] == true
        && station_archive.as_object().is_some_and(|fields| {
            fields.len() == 2 || (fields.len() == 3 && fields.contains_key("directory"))
        });
    if !station_archive.is_null() && !projected_stations {
        return legacy();
    }
    let station_text = raw(&v, "stationFrames");
    let plain_rows = if !projected_stations && station_text != "null" {
        let Ok(rows) = serde_json::from_str::<Vec<&RawValue>>(station_text) else {
            return legacy();
        };
        if rows.is_empty() {
            None
        } else if value(&v, "version").as_f64() == Some(2.0) {
            Some(rows)
        } else {
            return legacy();
        }
    } else {
        None
    };
    let rejected = |label| {
        let mut out = error(label);
        out["plainStationBody"] = json!(plain_rows.is_some());
        out
    };

    let name = value(&v, "name");
    let omitted = value(&v, "omittedReports");
    if value(&v, "format") != "rhythmquake-replay"
        || !matches!(value(&v, "version").as_f64(), Some(1.0) | Some(2.0))
        || !name.is_string()
        || omitted.as_i64().is_none()
    {
        return rejected(FORMAT);
    }
    let Ok(reports) = serde_json::from_str::<Vec<Box<RawValue>>>(raw(&v, "reports")) else {
        return rejected(FORMAT);
    };
    if reports.len() > 1000 {
        return rejected("回放报文过多");
    }
    let arrivals = value(&v, "arrivalInstantsUtc");
    if v.contains_key("arrivalInstantsUtc")
        && arrivals
            .as_array()
            .is_none_or(|rows| rows.len() != reports.len())
    {
        return rejected("接收时间元数据无效");
    }

    // The report codec and signed sourcePayload care about raw field/key
    // ordering, so index the report list without normalizing its contents.
    let mut station_frames = Vec::new();
    let mut station_error = None;
    let plain_station_body = plain_rows.is_some();
    for row in plain_rows.into_iter().flatten() {
        let Ok(fields) = serde_json::from_str::<legacy_station::Fields>(row.get()) else {
            station_error = Some("回放包结构或事件字段无效".to_string());
            break;
        };
        let timestamp = fields
            .get("receivedAt")
            .and_then(|v| serde_json::from_str::<String>(v.get()).ok());
        let Some((timestamp, micros)) =
            timestamp.and_then(|time| {
                let instant = if wide {
                    wide_clock::import_zoned_micros(&time)
                } else {
                    legacy_station::receipt(&time)
                };
                instant.map(|micros| (time, micros))
            })
        else {
            return legacy();
        };
        // Match the original serializer's UTC spelling only. The Dart reader
        // also accepts historical noncanonical date/time spellings.
        if !wide && timestamp != iso_utc(micros) {
            return legacy();
        }
        // In the historical inline constructor both outer fields are checked
        // before snapshot semantics/detection; the standalone helper checks the
        // payload after those semantics, so preserve the inline priority here.
        if fields.get("originalJson").is_some_and(|v| {
            v.get() != "null" && serde_json::from_str::<legacy_station::Fields>(v.get()).is_err()
        }) {
            station_error = Some("Invalid station history frame".to_string());
            break;
        }
        match if wide { legacy_station::frame_with_instant("inline", &fields, micros) }
            else { legacy_station::frame("inline", &fields) } {
            Ok((_, data)) => {
                let frame = String::from_utf8(data).expect("station frame emitted from UTF-8 JSON");
                station_frames.push(json!({"micros":micros, "frame":frame}));
            }
            Err(error) => {
                station_error = Some(error.to_string());
                break;
            }
        }
    }
    let (directory, directory_error) = if let Some(input) = station_archive.get("directory") {
        match if wide { compressed_directory_wide(input).map(Some) }
            else { compressed_directory(input) } {
            Ok(rows) => (rows, None),
            Err(error) => (None, Some(error)),
        }
    } else {
        (None, None)
    };
    json!({"indexVersion":1,"name":name,"omittedReports":omitted,
        "compressedStationDirectory":directory,"compressedStationDirectoryError":directory_error,
        "plainStationBody":plain_station_body,"plainStationFrames":station_frames,
        "plainStationError":station_error,
        "arrivalInstantsUtc":arrivals,"captureEndedAt":value(&v,"captureEndedAt"),
        "compressedStationBody":projected_stations,
        "reportsJson":reports.iter().map(|row|row.get()).collect::<Vec<_>>()})
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::unified_event_state::Engine;

    #[test]
    fn real_report_only_v2_uses_the_same_event_owner_for_ordered_raw_index() {
        let sample =
            include_str!("../../../test/fixtures/global_quake/captured_report_only_20261018.json");
        let mut owner = Engine::default();
        let row = owner.execute(
            &json!({"op":"savedReplayLegacyIndex","indexId":8,"manifest":sample}),
            0,
        );
        assert_eq!(row["savedReplayLegacyIndex"]["id"], 8);
        let index = &row["savedReplayLegacyIndex"]["index"];
        assert!(index["useLegacy"].is_null());
        assert_eq!(index["reportsJson"].as_array().unwrap().len(), 18);
        assert_eq!(
            index["arrivalInstantsUtc"][0],
            "2026-10-18T08:02:58.676548Z"
        );
        let raw: Fields = serde_json::from_str(sample).unwrap();
        let reports: Vec<Box<RawValue>> =
            serde_json::from_str(super::raw(&raw, "reports")).unwrap();
        for (i, report) in reports.iter().enumerate() {
            assert_eq!(index["reportsJson"][i].as_str(), Some(report.get()));
        }
        assert_eq!(row["actions"], json!([]));
        assert!(owner.history.is_empty());
    }

    #[test]
    fn station_archive_keeps_legacy_and_header_errors_remain_specific() {
        let manifest = r#"{"format":"rhythmquake-replay","version":2,"name":"legacy",
            "omittedReports":0,"reports":[{}],"stationArchive":{"format":"legacy"}}"#;
        assert_eq!(index(&json!({"manifest":manifest}))["useLegacy"], true);
        let manifest = r#"{"format":"rhythmquake-replay","version":2,"name":"legacy",
            "omittedReports":0,"reports":[{}],"arrivalInstantsUtc":[]}"#;
        assert_eq!(
            index(&json!({"manifest":manifest}))["error"],
            "接收时间元数据无效"
        );
    }
    #[test]
    fn projected_station_outer_index_fails_explicitly_or_marks_existing_decoder_body() {
        let manifest = r#"{"format":"rhythmquake-replay","version":2,"name":"stations",
            "omittedReports":0,"reports":[{"order":"retained"}],"arrivalInstantsUtc":[null],
            "stationArchive":{"format":"station-json-gzip-blocks-v1","projectedBody":true}}"#;
        let indexed = index(&json!({"manifest":manifest}));
        assert_eq!(indexed["compressedStationBody"], true);
        assert!(indexed["useLegacy"].is_null());
        assert_eq!(indexed["reportsJson"], json!([r#"{"order":"retained"}"#]));
        assert_eq!(indexed["arrivalInstantsUtc"], json!([null]));
        let invalid = manifest.replace("[null]", "[]");
        assert_eq!(
            index(&json!({"manifest":invalid}))["error"],
            "接收时间元数据无效"
        );
        let invalid = manifest.replace("rhythmquake-replay", "unknown");
        assert_eq!(index(&json!({"manifest":invalid}))["error"], FORMAT);
    }
}


fn compressed_directory_wide(value: &Value) -> Result<Value, &'static str> {
    let blocks = value.as_array().filter(|rows| rows.len() <= 8192)
        .ok_or("Invalid compressed station archive")?;
    let mut ranked = Vec::new();
    for (block_id, block) in blocks.iter().enumerate() {
        let rows = block["frames"].as_array().filter(|_| {
            block["dataIsString"] == true && block["sha256"].as_str().is_some_and(|s| {
                s.len() == 64 && s.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
            })
        }).ok_or("Invalid compressed station block")?;
        if ranked.len() + rows.len() > 1_000_000 {
            return Err("Too many station replay frames");
        }
        for (frame_id, row) in rows.iter().enumerate() {
            let pair = row.as_array().filter(|row| row.len() == 2).ok_or("Invalid station block index")?;
            let (time, kind) = (pair[0].as_str().ok_or("Invalid station block index")?,
                pair[1].as_str().ok_or("Invalid station block index")?);
            if !["nied", "snet", "kma", "cwa", "seisjs", "palert", "lpgm"].contains(&kind) {
                return Err("Invalid station block index");
            }
            let instant = wide_clock::import_zoned_micros(time).ok_or("Invalid station block time")?;
            ranked.push((instant, block_id, frame_id, kind));
        }
    }
    // Same observed tie order as Dart's List.sort, including large partitions.
    let keys: Vec<_> = ranked.iter().map(|r| format!("{:020}", i64::MAX as i128 - r.0 as i128)).collect();
    let order = crate::hinet_aqua_dart_sort::permutation(&keys);
    Ok(json!(order.into_iter().map(|i| ranked[i]).collect::<Vec<_>>()))
}

// Reads only bytes already admitted by the old import boundary. Numeric/date
// rules stay identical. Non-zoned inline times need the host's local clock.
// Split the named compressed archive into scratch as original JSON bytes.
pub(crate) fn index_wide(bytes: &[u8], scratch: &std::path::Path) -> io::Result<Value> {
    let Ok(mut outer) = serde_json::from_slice::<Fields>(bytes) else { return Ok(legacy()); };
    let mut table_body = None;
    let projected_body = if let Some(original) = outer.remove("stationArchive") {
        if original.get() == "null" {
            None
        } else {
            let Ok(archive) = serde_json::from_str::<Fields>(original.get()) else { return Ok(legacy()); };
            let format = value(&archive, "format");
            if format == "station-json-table-v1" {
                // An archive in the legacy value wins over any inline sibling.
                outer.remove("stationFrames");
                table_body = Some(original);
                None
            } else {
                if value(&outer, "version").as_f64() != Some(2.0) || format != "station-json-gzip-blocks-v1" {
                    return Ok(legacy());
                }
            // RawValue keeps the potentially huge base64 fields opaque. The
            // directory carries only small runtime descriptors, not bodies.
            let directory = serde_json::from_str::<Vec<&RawValue>>(raw(&archive,"blocks")).ok()
                .filter(|blocks| blocks.len() <= 8192)
                .map(|blocks| blocks.iter().map(|block| {
                    serde_json::from_str::<HashMap<String,&RawValue>>(block.get()).ok()
                        .map_or(Value::Null, |block| {
                            let field = |name| block.get(name).map_or("null", |v| v.get());
                            let sha = serde_json::from_str::<String>(field("sha256")).ok()
                                .filter(|s| s.len() == 64);
                            let frames = serde_json::from_str::<Value>(field("frames")).unwrap_or(Value::Null);
                            json!({"dataIsString":field("data").starts_with('"'),
                                   "sha256":sha, "frames":frames})
                        })
                }).collect::<Vec<_>>());
            let header = json!({"format":"station-json-gzip-blocks-v1","projectedBody":true,
                "directory":directory});
            let header = RawValue::from_string(header.to_string()).map_err(io::Error::other)?;
            outer.insert("stationArchive".into(), header);
            Some(original)
            }
        }
    } else { None };
    let mut result = index_parts(outer, true);
    if let Some(table) = table_body.filter(|_| result["error"].is_null() && result["useLegacy"] != true) {
        result["legacyTableBody"] = json!(true);
        result["plainStationBody"] = json!(true);
        match crate::replay_files::legacy_table::import_frames(table.get().as_bytes()) {
            Ok(frames) => result["plainStationFrames"] = json!(frames),
            Err(error) => result["plainStationError"] = json!(error.to_string()),
        }
    }
    if let Some(raw) = projected_body.filter(|_| {
        result["compressedStationBody"] == true && result["error"].is_null()
    }) {
        let mut file = std::fs::OpenOptions::new().write(true).create_new(true).open(scratch)?;
        file.write_all(raw.get().as_bytes())?;
        file.sync_all()?;
    }
    Ok(result)
}
