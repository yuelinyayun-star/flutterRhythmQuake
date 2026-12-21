use super::invalid;
use serde_json::value::RawValue;
use std::{collections::HashMap, io};

type Fields<'a> = HashMap<String, &'a RawValue>;

/// Select and normalize only the unindexed preferences envelope. Reports
/// remain the exact JSON DTOs; model/timezone conversion is a separate layer.
pub(super) fn plan(input: &[u8]) -> io::Result<Vec<u8>> {
    let selected: &RawValue = serde_json::from_slice(input)
        .map_err(|_| invalid("Invalid legacy preference transport"))?;
    if selected.get() == "null" {
        return Ok(br#"{"state":"readAlias"}"#.to_vec());
    }
    let Ok(text) = serde_json::from_str::<String>(selected.get()) else {
        return Ok(format!(r#"{{"state":"notText","value":{selected}}}"#).into_bytes());
    };
    if text.is_empty() {
        return Ok(br#"{"state":"empty"}"#.to_vec());
    }
    let Ok(root) = serde_json::from_str::<&RawValue>(&text) else {
        return Ok(format!(r#"{{"state":"badJson","value":{selected}}}"#).into_bytes());
    };
    let Ok(groups) = serde_json::from_str::<Vec<&RawValue>>(root.get()) else {
        return Ok(format!(r#"{{"state":"notList","value":{root}}}"#).into_bytes());
    };
    let mut output = String::from(r#"{"state":"groups","items":["#);
    for (position, group) in groups.into_iter().enumerate() {
        if position != 0 {
            output.push(',');
        }
        let Ok(fields) = serde_json::from_str::<Fields>(group.get()) else {
            output.push_str(&format!(r#"{{"state":"notGroupMap","value":{group}}}"#));
            continue;
        };
        let reports = fields
            .get("reports")
            .and_then(|v| serde_json::from_str::<Vec<&RawValue>>(v.get()).ok())
            .unwrap_or_default();
        // Dart whereType<Map>() accepts object entries and skips every
        // other JSON type without reordering any usable record.
        let accepted: Vec<_> = reports
            .into_iter()
            .filter(|r| r.get().starts_with('{'))
            .collect();
        let Some(last) = accepted.last() else {
            output.push_str(r#"{"state":"noReports"}"#);
            continue;
        };
        let last_report: Fields = serde_json::from_str(last.get())
            .map_err(|_| invalid("Invalid legacy report transport"))?;
        let event = fields
            .get("eventId")
            .filter(|v| v.get() != "null")
            .copied()
            .or_else(|| {
                last_report
                    .get("eventId")
                    .filter(|v| v.get() != "null")
                    .copied()
            })
            .map(|v| v.get())
            .unwrap_or(r#""""#);
        output.push_str(&format!(
            r#"{{"state":"group","value":{{"eventId":{event},"reports":["#
        ));
        for (i, report) in accepted.into_iter().enumerate() {
            if i != 0 {
                output.push(',');
            }
            output.push_str(report.get());
        }
        output.push(']');
        for field in ["firstArrivedAt", "captureEndedAt", "stationFrames"] {
            if let Some(value) = fields.get(field) {
                output.push_str(&format!(r#","{field}":{value}"#));
            }
        }
        output.push_str("}}");
    }
    output.push_str("]}");
    // The same reply boundary applies as for other file control operations.
    // Do not return a potentially truncated but apparently valid projection.
    if output.len() > super::LIMIT {
        return Err(invalid("Legacy history projection too large"));
    }
    Ok(output.into_bytes())
}
