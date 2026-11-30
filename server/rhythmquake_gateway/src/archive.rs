use chrono::{Datelike, Timelike, Utc};
use flate2::write::DeflateEncoder;
use flate2::Compression;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use tokio::sync::mpsc;

static TMP_COUNTER: AtomicU64 = AtomicU64::new(1);

pub fn sha256_hex(data: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(data);
    let digest = hasher.finalize();
    let mut out = String::with_capacity(64);
    for b in digest {
        use std::fmt::Write;
        let _ = write!(&mut out, "{:02x}", b);
    }
    out
}

pub fn atomic_write_bytes(path: &Path, data: &[u8]) -> std::io::Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    let file_name = path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("archive");
    let seq = TMP_COUNTER.fetch_add(1, Ordering::Relaxed);
    let tmp_name = format!(".{}.{}.{}.tmp", file_name, std::process::id(), seq);
    let tmp = path.with_file_name(tmp_name);
    let write_res = (|| -> std::io::Result<()> {
        let mut file = fs::File::create(&tmp)?;
        file.write_all(data)?;
        file.sync_all()?;
        Ok(())
    })();
    if let Err(err) = write_res {
        let _ = fs::remove_file(&tmp);
        return Err(err);
    }
    if let Err(err) = fs::rename(&tmp, path) {
        let _ = fs::remove_file(&tmp);
        return Err(err);
    }
    Ok(())
}

pub fn atomic_write_json(path: &Path, value: &Value) -> std::io::Result<()> {
    let bytes = serde_json::to_vec_pretty(value)
        .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))?;
    atomic_write_bytes(path, &bytes)
}

fn current_dos_datetime_utc() -> (u16, u16) {
    let now = Utc::now();
    let year = now.year();
    if year < 1980 || year > 2107 {
        // Minimum valid MS-DOS date: 1980-01-01 00:00:00
        return (0u16, 0x0021u16);
    }
    let dos_time = (((now.hour() as u16) & 0x1F) << 11)
        | (((now.minute() as u16) & 0x3F) << 5)
        | (((now.second() as u16 / 2) & 0x1F));
    let dos_date = ((((year - 1980) as u16) & 0x7F) << 9)
        | (((now.month() as u16) & 0x0F) << 5)
        | ((now.day() as u16) & 0x1F);
    (dos_time, dos_date)
}

/// Write a standard ZIP file using Deflate compression (level 3) without external C dependencies.
pub fn build_zip_bytes(entries: &[(&str, &[u8])]) -> std::io::Result<Vec<u8>> {
    let count = u16::try_from(entries.len()).map_err(|_| {
        std::io::Error::new(std::io::ErrorKind::InvalidInput, "too many ZIP entries")
    })?;
    let (dos_time, dos_date) = current_dos_datetime_utc();

    let mut buf = Vec::new();
    let mut central_dir = Vec::new();

    for &(name, data) in entries {
        let name_bytes = name.as_bytes();
        let name_len = u16::try_from(name_bytes.len()).map_err(|_| {
            std::io::Error::new(std::io::ErrorKind::InvalidInput, "ZIP entry name too long")
        })?;
        let uncomp_len = u32::try_from(data.len()).map_err(|_| {
            std::io::Error::new(std::io::ErrorKind::InvalidInput, "ZIP entry exceeds 4GiB")
        })?;

        let crc = crc32fast::hash(data);
        let mut encoder = DeflateEncoder::new(Vec::new(), Compression::new(3));
        encoder.write_all(data)?;
        let compressed = encoder.finish()?;
        let comp_len = u32::try_from(compressed.len()).map_err(|_| {
            std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "compressed ZIP entry exceeds 4GiB",
            )
        })?;

        let local_header_offset = u32::try_from(buf.len()).map_err(|_| {
            std::io::Error::new(std::io::ErrorKind::InvalidInput, "ZIP archive exceeds 4GiB")
        })?;

        // Local file header
        buf.extend_from_slice(&0x04034b50u32.to_le_bytes());
        buf.extend_from_slice(&20u16.to_le_bytes()); // version needed
        buf.extend_from_slice(&0x0800u16.to_le_bytes()); // UTF-8 flag
        buf.extend_from_slice(&8u16.to_le_bytes()); // method: deflate
        buf.extend_from_slice(&dos_time.to_le_bytes()); // mod time
        buf.extend_from_slice(&dos_date.to_le_bytes()); // mod date
        buf.extend_from_slice(&crc.to_le_bytes());
        buf.extend_from_slice(&comp_len.to_le_bytes());
        buf.extend_from_slice(&uncomp_len.to_le_bytes());
        buf.extend_from_slice(&name_len.to_le_bytes());
        buf.extend_from_slice(&0u16.to_le_bytes()); // extra len
        buf.extend_from_slice(name_bytes);
        buf.extend_from_slice(&compressed);

        // Central directory header
        central_dir.extend_from_slice(&0x02014b50u32.to_le_bytes());
        central_dir.extend_from_slice(&20u16.to_le_bytes()); // version made by
        central_dir.extend_from_slice(&20u16.to_le_bytes()); // version needed
        central_dir.extend_from_slice(&0x0800u16.to_le_bytes()); // UTF-8 flag
        central_dir.extend_from_slice(&8u16.to_le_bytes()); // method: deflate
        central_dir.extend_from_slice(&dos_time.to_le_bytes()); // mod time
        central_dir.extend_from_slice(&dos_date.to_le_bytes()); // mod date
        central_dir.extend_from_slice(&crc.to_le_bytes());
        central_dir.extend_from_slice(&comp_len.to_le_bytes());
        central_dir.extend_from_slice(&uncomp_len.to_le_bytes());
        central_dir.extend_from_slice(&name_len.to_le_bytes());
        central_dir.extend_from_slice(&0u16.to_le_bytes()); // extra len
        central_dir.extend_from_slice(&0u16.to_le_bytes()); // comment len
        central_dir.extend_from_slice(&0u16.to_le_bytes()); // disk number
        central_dir.extend_from_slice(&0u16.to_le_bytes()); // internal attrs
        central_dir.extend_from_slice(&0u32.to_le_bytes()); // external attrs
        central_dir.extend_from_slice(&local_header_offset.to_le_bytes());
        central_dir.extend_from_slice(name_bytes);
    }

    let cd_offset = u32::try_from(buf.len()).map_err(|_| {
        std::io::Error::new(std::io::ErrorKind::InvalidInput, "ZIP central dir offset exceeds 4GiB")
    })?;
    let cd_size = u32::try_from(central_dir.len()).map_err(|_| {
        std::io::Error::new(std::io::ErrorKind::InvalidInput, "ZIP central dir exceeds 4GiB")
    })?;

    buf.extend_from_slice(&central_dir);

    // End of central directory record
    buf.extend_from_slice(&0x06054b50u32.to_le_bytes());
    buf.extend_from_slice(&0u16.to_le_bytes()); // disk number
    buf.extend_from_slice(&0u16.to_le_bytes()); // cd start disk
    buf.extend_from_slice(&count.to_le_bytes());
    buf.extend_from_slice(&count.to_le_bytes());
    buf.extend_from_slice(&cd_size.to_le_bytes());
    buf.extend_from_slice(&cd_offset.to_le_bytes());
    buf.extend_from_slice(&0u16.to_le_bytes()); // comment len

    Ok(buf)
}

#[derive(Clone, Debug)]
pub struct ArchiveRecordSummary {
    pub file_name: String,
    pub prefix: String,
    pub recorded_at_utc: String,
    pub sha256: String,
    pub size_bytes: usize,
    pub summary: Value,
}

#[derive(Default)]
struct ArchiveStats {
    saved: u64,
    failed: u64,
    last_error: Option<String>,
    recent_records: Vec<ArchiveRecordSummary>,
}

#[derive(Clone)]
pub struct BoundedArchive {
    directory: Option<PathBuf>,
    max_input_bytes: usize,
    sender: Option<mpsc::Sender<(Value, BTreeMap<String, Vec<u8>>, String)>>,
    stats: Arc<Mutex<ArchiveStats>>,
}

impl BoundedArchive {
    pub fn new(
        directory: Option<PathBuf>,
        prefix: &str,
        max_input_bytes: usize,
        max_pending_bytes: u64,
    ) -> Self {
        let stats = Arc::new(Mutex::new(ArchiveStats::default()));
        let sender = if let Some(ref dir) = directory {
            let (tx, mut rx) = mpsc::channel::<(Value, BTreeMap<String, Vec<u8>>, String)>(16);
            let dir_clone = dir.clone();
            let prefix_clone = prefix.to_string();
            let stats_clone = Arc::clone(&stats);

            tokio::spawn(async move {
                while let Some((report, originals, stamp_str)) = rx.recv().await {
                    let dir_inner = dir_clone.clone();
                    let prefix_inner = prefix_clone.clone();
                    let res = tokio::task::spawn_blocking(move || {
                        write_archive_zip(
                            &dir_inner,
                            &prefix_inner,
                            report,
                            originals,
                            &stamp_str,
                            max_input_bytes,
                            max_pending_bytes,
                        )
                    })
                    .await;

                    let mut st = stats_clone.lock().unwrap();
                    match res {
                        Ok(Ok(summary)) => {
                            st.saved += 1;
                            st.recent_records.insert(0, summary);
                            if st.recent_records.len() > 50 {
                                st.recent_records.truncate(50);
                            }
                        }
                        Ok(Err(err)) => {
                            st.failed += 1;
                            st.last_error = Some(err);
                        }
                        Err(err) => {
                            st.failed += 1;
                            st.last_error = Some(format!("JoinError: {}", err));
                        }
                    }
                }
            });
            Some(tx)
        } else {
            None
        };

        Self {
            directory,
            max_input_bytes,
            sender,
            stats,
        }
    }

    pub fn submit(
        &self,
        report: Value,
        originals: BTreeMap<String, Vec<u8>>,
        stamp_compact: String,
    ) {
        let Some(ref tx) = self.sender else {
            return;
        };
        let total_orig: usize = originals.values().map(|v| v.len()).sum();
        if total_orig > self.max_input_bytes {
            let mut st = self.stats.lock().unwrap();
            st.failed += 1;
            st.last_error = Some(format!(
                "original input exceeds {} bytes; not truncated",
                self.max_input_bytes
            ));
            return;
        }
        if tx.try_send((report, originals, stamp_compact)).is_err() {
            let mut st = self.stats.lock().unwrap();
            st.failed += 1;
            st.last_error = Some("archive queue full; record was not saved".to_string());
        }
    }

    pub fn status(&self) -> Value {
        let st = self.stats.lock().unwrap();
        let queued = self
            .sender
            .as_ref()
            .map(|tx| 16usize.saturating_sub(tx.capacity()))
            .unwrap_or(0);
        json!({
            "enabled": self.directory.is_some(),
            "queued": queued,
            "savedSinceStart": st.saved,
            "failedSinceStart": st.failed,
            "lastError": st.last_error,
        })
    }

    pub fn recent_summaries(&self) -> Vec<Value> {
        let st = self.stats.lock().unwrap();
        st.recent_records
            .iter()
            .map(|r| {
                json!({
                    "fileName": r.file_name,
                    "prefix": r.prefix,
                    "recordedAtUtc": r.recorded_at_utc,
                    "sha256": r.sha256,
                    "sizeBytes": r.size_bytes,
                    "summary": r.summary,
                })
            })
            .collect()
    }
}

fn pending_directory_size(dir: &Path) -> u64 {
    let Ok(entries) = fs::read_dir(dir) else {
        return 0;
    };
    let mut total = 0u64;
    for entry in entries.flatten() {
        if let Ok(meta) = entry.metadata() {
            if meta.is_file() {
                total += meta.len();
            }
        }
    }
    total
}

fn write_archive_zip(
    dir: &Path,
    prefix: &str,
    mut report: Value,
    originals: BTreeMap<String, Vec<u8>>,
    stamp_compact: &str,
    max_input_bytes: usize,
    max_pending_bytes: u64,
) -> Result<ArchiveRecordSummary, String> {
    fs::create_dir_all(dir).map_err(|e| e.to_string())?;

    let mut orig_meta = serde_json::Map::new();
    for (name, body) in &originals {
        orig_meta.insert(
            name.clone(),
            json!({
                "size": body.len(),
                "sha256": sha256_hex(body),
            }),
        );
    }
    if let Some(obj) = report.as_object_mut() {
        obj.insert("originals".to_string(), Value::Object(orig_meta));
    }

    let report_bytes = serde_json::to_vec_pretty(&report).map_err(|e| e.to_string())?;
    let total_size: usize = originals.values().map(|v| v.len()).sum::<usize>() + report_bytes.len();
    if total_size > max_input_bytes {
        return Err("Complete report exceeds limit; no original data truncated".to_string());
    }

    let pending = pending_directory_size(dir);
    if pending + (total_size as u64) + 4096 > max_pending_bytes {
        return Err("Pending archive quota reached; existing records retained".to_string());
    }

    let mut zip_entries: Vec<(&str, &[u8])> = Vec::with_capacity(1 + originals.len());
    zip_entries.push(("report.json", &report_bytes));
    for (name, body) in &originals {
        zip_entries.push((name.as_str(), body.as_slice()));
    }

    let zip_bytes = build_zip_bytes(&zip_entries).map_err(|e| e.to_string())?;
    let digest = sha256_hex(&zip_bytes);
    let file_name = format!("{}_{}_{}.zip", prefix, stamp_compact, digest);
    let dest = dir.join(&file_name);
    atomic_write_bytes(&dest, &zip_bytes).map_err(|e| e.to_string())?;

    let recorded_at_utc = report
        .get("recordedAtUtc")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();

    Ok(ArchiveRecordSummary {
        file_name,
        prefix: prefix.to_string(),
        recorded_at_utc,
        sha256: digest,
        size_bytes: zip_bytes.len(),
        summary: json!({
            "reasons": report.get("reasons"),
            "parseStage": report.get("parseStage"),
            "eventId": report.get("eventId"),
            "transport": report.get("transport"),
        }),
    })
}
