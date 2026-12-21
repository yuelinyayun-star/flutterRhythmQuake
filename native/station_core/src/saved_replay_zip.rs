//! files-v1 import indexing for the existing replay owner. The host's ZIP
//! extraction/byte checks remain the filesystem boundary; this module never
//! opens a path. Return exact raw summary objects for the established typed
//! fingerprint/clock codec, whose nested JSON ordering is significant.
use serde_json::{json, value::RawValue, Value};
use std::collections::{HashMap, HashSet};

type Fields = HashMap<String, Box<RawValue>>;
const FORMAT: &str = "rhythmquake-replay";
const INVALID_FORMAT: &str = "不是受支持的文件夹回放格式";
const REPORT_INDEX: &str = "报文文件索引无效";
const LIMIT_BYTES: usize = 1024 * 1024;
const LIMIT_ENTRIES: usize = 8192;

fn raw<'a>(fields: &'a Fields, name: &str) -> &'a str {
    fields.get(name).map_or("null", |v| v.get())
}
fn value(fields: &Fields, name: &str) -> Value {
    serde_json::from_str(raw(fields, name)).unwrap_or(Value::Null)
}
fn digest(s: &str) -> bool {
    s.len() == 64
        && s.bytes()
            .all(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(&c))
}
fn report_file(file: &str) -> Option<&str> {
    let name = file.strip_prefix("reports/")?.strip_suffix(".json")?;
    let (number, hash) = name.split_once('_')?;
    (number.len() == 4 && number.bytes().all(|b| b.is_ascii_digit()) && digest(hash))
        .then_some(hash)
}
fn frame_file(file: &str) -> Option<(&str, &str, &str)> {
    let name = file
        .strip_suffix(".gz")
        .unwrap_or(file)
        .strip_suffix(".json")?;
    let (at, suffix) = name.split_once('_')?;
    let (kind, hash) = suffix.split_once('_')?;
    (!at.is_empty()
        && at.bytes().all(|b| b.is_ascii_digit())
        && matches!(
            kind,
            "nied" | "snet" | "kma" | "cwa" | "seisjs" | "palert" | "lpgm"
        )
        && digest(hash))
    .then_some((at, kind, hash))
}

fn assemble(c: &Value, manifest: Fields, reports: &mut Vec<Value>) -> Result<Value, &'static str> {
    let name = value(&manifest, "name");
    let frames = value(&manifest, "frameCount");
    let omitted = value(&manifest, "omittedReports");
    let rows: Vec<Box<RawValue>> =
        serde_json::from_str(raw(&manifest, "reports")).map_err(|_| INVALID_FORMAT)?;
    if value(&manifest, "format") != FORMAT
        || value(&manifest, "version").as_f64() != Some(3.0)
        || value(&manifest, "layout") != "files-v1"
        || !name.is_string()
        || frames.as_i64().is_none()
        || omitted.as_i64().is_none()
    {
        return Err(INVALID_FORMAT);
    }
    if rows.is_empty() || rows.len() > 1000 {
        return Err("回放报文数量无效");
    }
    let arrivals = value(&manifest, "arrivalInstantsUtc");
    if arrivals.as_array().is_none_or(|v| v.len() != rows.len()) {
        return Err("报文接收时间索引无效");
    }

    let mut required = HashSet::from(["manifest.json".to_owned()]);
    for row in rows {
        let record: Fields = serde_json::from_str(row.get()).map_err(|_| REPORT_INDEX)?;
        let file = value(&record, "file");
        let hash = value(&record, "sha256");
        let Some(file) = file.as_str() else {
            return Err(REPORT_INDEX);
        };
        if report_file(file).is_none_or(|expected| hash.as_str() != Some(expected))
            || !required.insert(file.to_owned())
        {
            return Err(REPORT_INDEX);
        }
        // These prefix rows let the typed host reject a bad summary on an
        // earlier report before a later bad file index, just like the old loop.
        reports.push(
            json!({"file":file,"sha256":hash,"signature":value(&record,"signature"),
            "summaryJson":raw(&record,"summary"),"reportInstant":value(&record,"reportInstant"),
            "sasmexJson":raw(&record,"sasmexFields")}),
        );
    }
    let mut station_index = Vec::new();
    let mut stamps = HashSet::new();
    for entry in c["frames"].as_array().ok_or("测站帧索引冲突")? {
        let file = entry.as_str().ok_or("测站帧目录含非文件项")?;
        let (time, kind, hash) = frame_file(file).ok_or("测站帧索引冲突")?;
        if !stamps.insert((time, kind)) {
            return Err("测站帧索引冲突");
        }
        let path = format!("frames/{file}");
        required.insert(path.clone());
        station_index.push(json!({"file":path,"at":time,"kind":kind,"sha256":hash}));
    }
    if Some(station_index.len() as i64) != frames.as_i64() {
        return Err("测站帧数量不一致");
    }
    let mut found = HashSet::new();
    for item in c["files"].as_array().ok_or("回放缺少文件")? {
        let path = item[0].as_str().ok_or("回放缺少文件")?;
        if item[1] == "link" {
            return Err("回放目录不允许符号链接");
        }
        if item[1] == "file" {
            if !required.contains(path) {
                return Err("回放包含未索引的文件");
            }
            found.insert(path);
        }
    }
    if required.iter().any(|p| !found.contains(p.as_str())) {
        return Err("回放缺少文件");
    }
    Ok(json!({"name":name,"omitted":omitted,"arrivals":arrivals,
        "captureEndedAt":value(&manifest,"captureEndedAt"),"frames":station_index}))
}

pub(super) fn index(c: &Value) -> Value {
    if c["manifest"].as_str().is_none_or(|s| s.len() > LIMIT_BYTES)
        || c["files"]
            .as_array()
            .is_none_or(|v| v.len() > LIMIT_ENTRIES)
        || c["frames"]
            .as_array()
            .is_none_or(|v| v.len() > LIMIT_ENTRIES)
    {
        return json!({"indexVersion":1,"useLegacy":true});
    }
    // Keep the host's established parser errors for non-object/malformed
    // JSON instead of replacing their detailed FormatException text.
    let Ok(manifest) = serde_json::from_str::<Fields>(c["manifest"].as_str().unwrap_or("")) else {
        return json!({"indexVersion":1,"useLegacy":true});
    };
    index_parts(c, manifest)
}

fn index_parts(c: &Value, manifest: Fields) -> Value {
    let mut reports = Vec::new();
    match assemble(c, manifest, &mut reports) {
        Ok(mut prepared) => {
            prepared["indexVersion"] = json!(1);
            prepared["reports"] = json!(reports);
            prepared
        }
        Err(error) => json!({"indexVersion":1,"error":error,"reports":reports}),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::unified_event_state::Engine;

    #[test]
    fn owner_keeps_raw_summary_and_rejects_duplicate_station_coordinates_in_index() {
        let report = "0".repeat(64);
        let frame = "1".repeat(64);
        let duplicate = "2".repeat(64);
        let file = format!("reports/0000_{report}.json");
        let a = format!("55_palert_{frame}.json.gz");
        let b = format!("55_palert_{duplicate}.json.gz");
        let manifest = format!(
            r#"{{"format":"rhythmquake-replay","version":3,"layout":"files-v1",
            "name":"capture","frameCount":1,"omittedReports":0,"arrivalInstantsUtc":[null],
            "reports":[{{"file":"{file}","sha256":"{report}","signature":"original",
                         "summary":{{"Z":1,"A":2}}}}]}}"#
        );
        let mut command = json!({"op":"savedReplayZipIndex","indexId":5,"manifest":manifest,
            "frames":[a],"files":[["manifest.json","file"],[file,"file"],[format!("frames/{a}"),"file"]]});
        let mut owner = Engine::default();
        let result = owner.execute(&command, 0);
        assert_eq!(result["savedReplayZipIndex"]["id"], 5);
        let index = &result["savedReplayZipIndex"]["index"];
        assert_eq!(index["reports"][0]["summaryJson"], r#"{"Z":1,"A":2}"#);
        assert_eq!(index["frames"][0]["at"], "55");
        assert_eq!(index["frames"][0]["kind"], "palert");
        assert_eq!(result["active"], json!([]));
        assert_eq!(result["actions"], json!([]));

        command["frames"] = json!([a, b]);
        let error = owner.execute(&command, 1);
        assert_eq!(
            error["savedReplayZipIndex"]["index"]["error"],
            "测站帧索引冲突"
        );
        assert_eq!(
            error["savedReplayZipIndex"]["index"]["reports"]
                .as_array()
                .unwrap()
                .len(),
            1
        );
    }

    #[test]
    fn unusual_or_over_bound_json_uses_the_unchanged_legacy_parser() {
        let mut command = json!({"manifest":"[]", "frames":[], "files":[]});
        assert_eq!(index(&command)["useLegacy"], true);
        command["manifest"] = json!(" ".repeat(LIMIT_BYTES + 1));
        assert_eq!(index(&command)["useLegacy"], true);
    }
}


// Direct index for an already extracted, owned ZIP scratch directory. It
// is not a ZIP extractor; extraction/immutable member checks run first.
pub(crate) fn index_scoped(root: &std::path::Path) -> std::io::Result<Value> {
    use std::{fs::{self, File}, io::{self, Read}, path::Path};
    const MAX_ENTRIES: usize = 1_001_001;
    const MAX_MANIFEST: u64 = 128 * 1024 * 1024;
    let bad = || io::Error::new(io::ErrorKind::InvalidData, "回放压缩包含有无效路径或文件类型");
    let legacy = || json!({"indexVersion":1,"useLegacy":true});
    let root = root.canonicalize()?;
    let manifest_path = root.join("manifest.json");
    let meta = match fs::symlink_metadata(&manifest_path) {
        Ok(meta) => meta,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(legacy()),
        Err(e) => return Err(e),
    };
    if !meta.file_type().is_file() || manifest_path.canonicalize()? != manifest_path {
        return Err(bad());
    }
    let mut raw = vec![];
    File::open(manifest_path)?.take(MAX_MANIFEST + 1).read_to_end(&mut raw)?;
    if raw.len() as u64 > MAX_MANIFEST {
        // Established reader supplies the original detailed failure.
        return Ok(legacy());
    }
    let Ok(manifest) = serde_json::from_slice::<Fields>(&raw) else { return Ok(legacy()); };
    drop(raw);
    let mut frames = Vec::new();
    let frames_path = root.join("frames");
    if fs::symlink_metadata(&frames_path).is_ok_and(|m| m.file_type().is_dir()) {
        for entry in fs::read_dir(&frames_path)? {
            let entry = entry?;
            if frames.len() >= MAX_ENTRIES {
                return Err(io::Error::new(io::ErrorKind::InvalidData, "回放压缩包包含重复文件或文件过多"));
            }
            if entry.file_type()?.is_file() {
                let name = entry.file_name();
                let Some(name) = name.to_str() else { return Ok(legacy()); };
                frames.push(json!(name));
            } else {
                frames.push(Value::Null);
            }
        }
    }
    fn entries(root: &Path, dir: &Path, out: &mut Vec<Value>) -> io::Result<bool> {
        for entry in fs::read_dir(dir)? {
            let entry = entry?;
            let path = entry.path();
            let kind = entry.file_type()?;
            if kind.is_dir() {
                if !entries(root, &path, out)? { return Ok(false); }
            } else if kind.is_file() || kind.is_symlink() {
                if out.len() >= MAX_ENTRIES {
                    return Err(io::Error::new(io::ErrorKind::InvalidData, "回放压缩包包含重复文件或文件过多"));
                }
                let Ok(relative) = path.strip_prefix(root) else { return Ok(false); };
                let Some(relative) = relative.to_str() else { return Ok(false); };
                out.push(json!([relative.replace('\\', "/"), if kind.is_file() { "file" } else { "link" }]));
            }
        }
        Ok(true)
    }
    let mut files = Vec::new();
    if !entries(&root, &root, &mut files)? { return Ok(legacy()); }
    Ok(index_parts(&json!({"files":files,"frames":frames}), manifest))
}
