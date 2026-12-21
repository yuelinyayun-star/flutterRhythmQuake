//! Directory replay storage. A serial storage isolate lends original JSON bytes;
//! Rust owns paths, immutable files, SHA-256, gzip streams and durable commits.
//! No report/frame JSON is reserialized or retained by the native owner.
use flate2::{read::MultiGzDecoder, Compression, GzBuilder};
use sha2::{Digest, Sha256};
use std::{
    collections::{HashMap, VecDeque},
    ffi::c_void,
    fs::{self, File, OpenOptions},
    io::{self, BufWriter, Read, Write},
    path::{Path, PathBuf},
    ptr,
    sync::{
        atomic::{AtomicUsize, Ordering},
        Arc, Condvar, Mutex,
    },
    thread::{self, JoinHandle},
};

#[path = "replay_files_history_commit.rs"]
mod history_commit;
#[path = "replay_files_history_manifest.rs"]
mod history_manifest;
#[path = "replay_files_legacy_station.rs"]
pub(crate) mod legacy_station;
#[path = "replay_files_legacy_table.rs"]
pub(crate) mod legacy_table;
#[path = "replay_files_legacy_preferences.rs"]
mod legacy_preferences;
#[path = "replay_files_report_projection.rs"]
mod report_projection;
#[path = "replay_files_zip_bounded_original.rs"]
mod zip_bounded_original;
#[path = "replay_files_zip_large_payload.rs"]
mod zip_large_payload;
#[path = "saved_replay_zip.rs"]
mod wide_zip_index;
#[path = "saved_replay_legacy.rs"]
mod wide_legacy_index;
#[cfg(all(any(windows, target_os = "android"), feature = "replay-zip-standard-candidate"))]
#[path = "replay_zip_standard_candidate.rs"]
mod zip_standard_candidate;
#[path = "replay_files_zip_gzip_frame.rs"]
mod zip_gzip_frame;
#[path = "replay_files_zip_arrivals.rs"]
mod zip_arrivals;
#[cfg(target_os = "windows")]
#[path = "replay_files_history_lifecycle.rs"]
mod history_lifecycle;

const LIMIT: usize = 128 * 1024 * 1024;
static SESSIONS: AtomicUsize = AtomicUsize::new(0);
static RESULTS: AtomicUsize = AtomicUsize::new(0);
static CALLS: AtomicUsize = AtomicUsize::new(0);

struct Store {
    root: PathBuf,
    gate: Mutex<()>,
    writer: Mutex<Option<Writer>>,
    paged_zip_report: Mutex<Option<zip_large_payload::LargeZipPayload<File>>>,
    paged_zip_index: Mutex<Option<(Vec<u8>, usize)>>,
    paged_zip_raw_report: Mutex<Option<zip_large_payload::RawZipOriginal<File>>>,
    paged_zip_gzip_frame: Mutex<Option<zip_gzip_frame::GzipFrame<File>>>,
    #[cfg(target_os = "windows")]
    history_clock: Mutex<Option<history_lifecycle::Scheduler>>,
}
// Only encoded bytes cross this boundary. A slow disk cannot retain an
// unbounded queue of Dart observation graphs (or an unbounded native queue).
const QUEUE_LIMIT: usize = 8 * 1024 * 1024;
struct Job {
    file: PathBuf,
    bytes: Vec<u8>,
    gzip: bool,
}
#[derive(Default)]
struct Queue {
    jobs: VecDeque<Job>,
    bytes: usize, // includes the job currently being written
    peak_bytes: usize,
    count: usize,
    error: Option<String>,
    closing: bool,
}
struct Writer {
    state: Arc<(Mutex<Queue>, Condvar)>,
    thread: Option<JoinHandle<()>>,
}
impl Writer {
    fn new() -> io::Result<Self> {
        let state = Arc::new((Mutex::new(Queue::default()), Condvar::new()));
        let worker = state.clone();
        let thread = thread::Builder::new()
            .name("replay-file-writer".into())
            .spawn(move || {
                let (lock, wake) = &*worker;
                loop {
                    let job = {
                        let mut q = lock.lock().unwrap();
                        while q.jobs.is_empty() && !q.closing {
                            q = wake.wait(q).unwrap();
                        }
                        match q.jobs.pop_front() {
                            Some(job) => job,
                            None => break,
                        }
                    };
                    let result = commit_immutable(&job.file, &job.bytes, job.gzip);
                    let mut q = lock.lock().unwrap();
                    match result {
                        Ok(()) => {
                            q.bytes -= job.bytes.len();
                            q.count -= 1;
                        }
                        Err(error) => {
                            // Keep this job and the rest for explicit retry.
                            // Never report a failed write as committed.
                            q.error = Some(error.to_string());
                            q.jobs.push_front(job);
                            wake.notify_all();
                            while q.error.is_some() && !q.closing {
                                q = wake.wait(q).unwrap();
                            }
                            if q.closing {
                                break;
                            }
                        }
                    }
                    wake.notify_all();
                }
            })?;
        Ok(Self { state, thread: Some(thread) })
    }
    fn submit(&self, file: PathBuf, bytes: &[u8], gzip: bool) -> io::Result<()> {
        let (lock, wake) = &*self.state;
        let mut q = lock.lock().map_err(|_| invalid("Replay queue lock poisoned"))?;
        // A single valid large frame is allowed, alone. All other producers
        // apply backpressure instead of allocating more queued payloads.
        while q.count > 0 && q.bytes.saturating_add(bytes.len()) > QUEUE_LIMIT {
            if let Some(error) = &q.error {
                return Err(io::Error::other(error.clone()));
            }
            q = wake.wait(q).map_err(|_| invalid("Replay queue lock poisoned"))?;
        }
        if let Some(error) = &q.error {
            return Err(io::Error::other(error.clone()));
        }
        q.bytes += bytes.len();
        q.peak_bytes = q.peak_bytes.max(q.bytes);
        q.count += 1;
        q.jobs.push_back(Job { file, bytes: bytes.to_vec(), gzip });
        wake.notify_all();
        Ok(())
    }
    fn status(&self) -> io::Result<Vec<u8>> {
        let q = self.state.0.lock().map_err(|_| invalid("Replay queue lock poisoned"))?;
        if let Some(error) = &q.error {
            return Err(io::Error::other(error.clone()));
        }
        Ok(serde_json::to_vec(&serde_json::json!({
            "pending": q.count, "bytes": q.bytes,
            "peakBytes": q.peak_bytes, "limitBytes": QUEUE_LIMIT,
        }))?)
    }
    fn retry(&self) {
        let mut q = self.state.0.lock().unwrap();
        q.error = None;
        self.state.1.notify_all();
    }
}
impl Drop for Writer {
    fn drop(&mut self) {
        {
            let mut q = self.state.0.lock().unwrap();
            q.closing = true;
            self.state.1.notify_all();
        }
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}
struct Reply {
    code: i32,
    bytes: Vec<u8>,
}
impl Drop for Reply {
    fn drop(&mut self) {
        RESULTS.fetch_sub(1, Ordering::Relaxed);
    }
}
impl Drop for Store {
    fn drop(&mut self) {
        SESSIONS.fetch_sub(1, Ordering::Relaxed);
    }
}
fn invalid(message: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}
fn hash(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}
fn digest_file(file: &Path) -> io::Result<String> {
    let mut input = File::open(file)?;
    let mut digest = Sha256::new();
    let mut buffer = [0u8; 32768];
    loop {
        let count = input.read(&mut buffer)?;
        if count == 0 {
            break;
        }
        digest.update(&buffer[..count]);
    }
    Ok(format!("{:x}", digest.finalize()))
}
fn valid_digest(value: &str) -> io::Result<()> {
    if value.len() != 64
        || !value
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    {
        return Err(invalid("Invalid report file identity"));
    }
    Ok(())
}
fn read_bounded(mut reader: impl Read, limit: usize) -> io::Result<Vec<u8>> {
    let mut bytes = Vec::new();
    reader
        .by_ref()
        .take(limit as u64 + 1)
        .read_to_end(&mut bytes)?;
    if bytes.len() > limit {
        return Err(invalid("Replay file exceeds expanded size limit"));
    }
    Ok(bytes)
}
fn same_expanded(file: &Path, expected: &[u8]) -> io::Result<bool> {
    let mut input = MultiGzDecoder::new(File::open(file)?);
    let mut buffer = [0u8; 32768];
    let mut offset = 0;
    loop {
        let count = input.read(&mut buffer)?;
        if count == 0 {
            return Ok(offset == expected.len());
        }
        let end = offset + count;
        if expected.get(offset..end) != Some(&buffer[..count]) {
            return Ok(false);
        }
        offset = end;
    }
}
fn commit_immutable(file: &Path, bytes: &[u8], gzip: bool) -> io::Result<()> {
    if file.try_exists()? {
        let matches = if gzip {
            same_expanded(file, bytes)?
        } else {
            digest_file(file)? == hash(bytes)
        };
        if !matches {
            return Err(invalid("Conflicting or corrupted replay file identity"));
        }
        return Ok(());
    }
    atomic(file, bytes, gzip)
}
fn atomic(file: &Path, bytes: &[u8], gzip: bool) -> io::Result<()> {
    fs::create_dir_all(
        file.parent()
            .ok_or_else(|| invalid("Missing replay parent"))?,
    )?;
    let mut pending_name = file.as_os_str().to_os_string();
    pending_name.push(".pending");
    let pending = PathBuf::from(pending_name);
    let target = OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .open(&pending)?;
    let mut writer = if gzip {
        let mut encoder = GzBuilder::new()
            .mtime(0)
            .write(BufWriter::new(target), Compression::fast());
        encoder.write_all(bytes)?;
        encoder.finish()?
    } else {
        let mut output = BufWriter::new(target);
        output.write_all(bytes)?;
        output
    };
    writer.flush()?;
    writer.get_ref().sync_all()?;
    drop(writer);
    fs::rename(pending, file)
}
impl Store {
    fn event(&self, key: &str) -> PathBuf {
        self.root.join("events").join(hash(key.as_bytes()))
    }
    fn record(&self, key: &str) -> PathBuf {
        if key.contains("_event_") {
            self.event(key).join("event.json")
        } else {
            self.root
                .join("index")
                .join(format!("{}.json", hash(key.as_bytes())))
        }
    }
    fn frame(&self, key: &str) -> PathBuf {
        self.root
            .join("frames")
            .join(format!("{}.json.gz", hash(key.as_bytes())))
    }
    fn report(&self, key: &str, digest: &str) -> io::Result<PathBuf> {
        valid_digest(digest)?;
        Ok(self
            .event(key)
            .join("reports")
            .join(format!("{digest}.json")))
    }
    fn commit_frame(&self, key: &str, bytes: &[u8]) -> io::Result<()> {
        let file = self.frame(key);
        if file.try_exists()? {
            // Old Dart gzip and native gzip need not have identical headers
            // or deflate bytes. Preserve the file if its full JSON matches.
            if !same_expanded(&file, bytes)? {
                return Err(invalid("Conflicting station frame identity"));
            }
        } else {
            atomic(&file, bytes, true)?;
        }
        Ok(())
    }
    fn read_report_bytes(&self, key: &str, digest: &str) -> io::Result<Vec<u8>> {
        let saved = read_bounded(File::open(self.report(key, digest)?)?, LIMIT)?;
        if hash(&saved) != digest {
            return Err(invalid("Saved report checksum mismatch"));
        }
        Ok(saved)
    }
    fn apply(&self, op: u32, key: &str, digest: &str, bytes: &[u8]) -> io::Result<Option<Vec<u8>>> {
        if (8..=13).contains(&op) {
            let mut writer = self.writer.lock().map_err(|_| invalid("Replay writer lock poisoned"))?;
            if writer.is_none() {
                *writer = Some(Writer::new()?);
            }
            let writer = writer.as_ref().unwrap();
            return match op {
                8 => {
                    writer.submit(self.frame(key), bytes, true)?;
                    Ok(Some(Vec::new()))
                }
                9 => {
                    let checksum = hash(bytes);
                    writer.submit(self.report(key, &checksum)?, bytes, false)?;
                    Ok(Some(checksum.into_bytes()))
                }
                10 => Ok(Some(writer.status()?)),
                11 => { writer.retry(); Ok(Some(Vec::new())) }
                12 | 13 => {
                    // Collector-relative directories, never an arbitrary path.
                    if key.is_empty() || key.split('/').any(|s| s.is_empty() || s == "." || s == ".."
                        || s.contains('\\') || s.contains(':'))
                        || !digest.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')
                    {
                        return Err(invalid("Invalid collector file identity"));
                    }
                    let compressed;
                    let (bytes, suffix) = if op == 13 {
                        let mut encoder = GzBuilder::new().mtime(0)
                            .write(Vec::new(), Compression::fast());
                        encoder.write_all(bytes)?;
                        compressed = encoder.finish()?;
                        (compressed.as_slice(), ".json.gz")
                    } else {
                        (bytes, ".json")
                    };
                    let name = format!("{digest}{}{suffix}", hash(bytes));
                    writer.submit(self.root.join(key).join(&name), bytes, false)?;
                    Ok(Some(name.into_bytes()))
                }
                _ => unreachable!(),
            };
        }
        let _guard = self
            .gate
            .lock()
            .map_err(|_| invalid("Replay store lock poisoned"))?;
        match op {
            0 => {
                let input = match File::open(self.record(key)) {
                    Ok(input) => input,
                    Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
                    Err(error) => return Err(error),
                };
                let saved = read_bounded(input, LIMIT)?;
                let fields: HashMap<&str, &serde_json::value::RawValue> =
                    serde_json::from_slice(&saved).map_err(|_| invalid("Invalid replay record"))?;
                let actual: String = serde_json::from_str(
                    fields
                        .get("key")
                        .ok_or_else(|| invalid("Missing replay key"))?
                        .get(),
                )
                .map_err(|_| invalid("Invalid replay key"))?;
                if actual != key {
                    return Err(invalid("History key mismatch"));
                }
                Ok(Some(saved))
            }
            1 => {
                atomic(&self.record(key), bytes, false)?;
                Ok(Some(Vec::new()))
            }
            2 => {
                let checksum = hash(bytes);
                let file = self.report(key, &checksum)?;
                if file.try_exists()? {
                    if digest_file(&file)? != checksum {
                        return Err(invalid("Saved report file is corrupted"));
                    }
                } else {
                    atomic(&file, bytes, false)?;
                }
                Ok(Some(checksum.into_bytes()))
            }
            3 => Ok(Some(self.read_report_bytes(key, digest)?)),
            4 => { self.commit_frame(key, bytes)?; Ok(Some(Vec::new())) }
            5 => Ok(Some(read_bounded(
                MultiGzDecoder::new(File::open(self.frame(key))?),
                LIMIT,
            )?)),
            6 | 7 => {
                let file = if op == 7 {
                    self.frame(key)
                } else {
                    self.record(key)
                };
                let result = if op == 6 && key.contains("_event_") {
                    fs::remove_dir_all(self.event(key))
                } else {
                    fs::remove_file(file)
                };
                match result {
                    Ok(()) => (),
                    Err(error) if error.kind() == io::ErrorKind::NotFound => (),
                    Err(error) => return Err(error),
                }
                Ok(Some(Vec::new()))
            }
            14 => Ok(Some(history_commit::plan(bytes)?)),
            15 => {
                let (digest, record) = history_manifest::encode(key, bytes)?;
                atomic(&self.record(key), &record, false)?;
                Ok(Some(digest.into_bytes()))
            }
            16 => {
                let input = match File::open(self.record(key)) {
                    Ok(input) => input,
                    Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
                    Err(error) => return Err(error),
                };
                history_manifest::read_snapshot(key, &read_bounded(input, LIMIT)?)
            }
            17 => {
                if let Some((frame_key, frame)) = legacy_station::standalone(key, bytes)? {
                    self.commit_frame(&frame_key, &frame)?;
                    Ok(Some(Vec::new()))
                } else {
                    Ok(None)
                }
            }
            18 => {
                if legacy_table::migrate(self, key, bytes, digest != "table-only")? {
                    Ok(Some(Vec::new()))
                } else {
                    Ok(None)
                }
            }
            19 => Ok(Some(legacy_preferences::plan(bytes)?)),
            20..=23 => Ok(Some(report_projection::project(&self.read_report_bytes(key,digest)?,bytes,matches!(op, 21 | 22),matches!(op, 22 | 23))?)),
            24..=30 => Ok(Some(report_projection::project_imported(bytes,key.as_bytes(),digest,op == 25,op == 26,op == 27,op == 28,op == 29,op == 30)?)),
            31 => Ok(Some(zip_expanded_budget(key, digest)?.to_string().into_bytes())),
            35 => {
                let mut state = self.paged_zip_report.lock().map_err(|_| invalid("Invalid report page state"))?;
                *state = None;
                check_zip_entry_type(key, true)?;
                if !key.starts_with("reports/") {
                    return Err(invalid("回放压缩包含有无效路径或文件类型"));
                }
                let path = self.root.join(key);
                let root = self.root.canonicalize()?;
                let scoped = path.canonicalize()?;
                if scoped != root.join(key) || !fs::symlink_metadata(&path)?.file_type().is_file() {
                    return Err(invalid("回放压缩包含有无效路径或文件类型"));
                }
                let file = File::open(scoped)?;
                let len = file.metadata()?.len();
                let legacy = br#"{"projection":"needsLegacy"}"#.to_vec();
                let Some((skeleton, payload)) = zip_large_payload::authenticated_skeleton(file, len, digest)? else {
                    return Ok(Some(legacy));
                };
                let dto = report_projection::project_imported(
                    &skeleton, bytes, &hash(&skeleton), false, false, false, true, false, false,
                )?;
                let mut parsed: serde_json::Value = serde_json::from_slice(&dto)
                    .map_err(|_| invalid("Invalid paged replay projection"))?;
                if parsed["projection"].as_str() != Some("shakealert-eew-v1") {
                    return Ok(Some(legacy));
                }
                parsed["bodyBytes"] = payload.byte_length.into();
                // Only an already canonical-validated ordinary ShakeAlert
                // envelope can create this capability. The handle closes
                // with this single-report owner, including on failure.
                *state = Some(payload);
                Ok(Some(serde_json::to_vec(&parsed).map_err(|_| invalid("Invalid paged replay projection"))?))
            }
            #[cfg(all(any(windows, target_os = "android"), feature = "replay-zip-standard-candidate"))]
            50 => {
                let source = std::str::from_utf8(bytes)
                    .map_err(|_| invalid("Invalid UTF-8 replay ZIP path"))?;
                let path = Path::new(source);
                if !path.is_absolute() {
                    return Err(invalid("回放导入需要绝对路径"));
                }
                let extracted = zip_standard_candidate::extract_standard_candidate(path, &self.root)
                    .map_err(|error| match error {
                        zip_standard_candidate::CandidateError::Rejected(message) => invalid(message),
                        zip_standard_candidate::CandidateError::Zip(error) => invalid(&error.to_string()),
                        zip_standard_candidate::CandidateError::Io(error)
                            if error.kind() == io::ErrorKind::InvalidData => invalid(&error.to_string()),
                        zip_standard_candidate::CandidateError::Io(error) => error,
                    })?;
                Ok(Some(vec![u8::from(extracted)]))
            }
            #[cfg(all(windows, feature = "replay-zip-standard-candidate"))]
            51 => {
                let destination = std::str::from_utf8(bytes)
                    .map_err(|_| invalid("Invalid UTF-8 replay ZIP output path"))?;
                let path = Path::new(destination);
                if !path.is_absolute() {
                    return Err(invalid("回放导出需要绝对路径"));
                }
                zip_standard_candidate::write_from_manifest(path, &self.root)
                    .map_err(|error| match error {
                        zip_standard_candidate::CandidateError::Rejected(message) => invalid(message),
                        zip_standard_candidate::CandidateError::Zip(error) => invalid(&error.to_string()),
                        zip_standard_candidate::CandidateError::Io(error) => error,
                    })?;
                Ok(Some(Vec::new()))
            }
            #[cfg(all(target_os = "android", feature = "replay-zip-standard-candidate"))]
            52 => {
                let cap = key.parse::<u64>().map_err(|_| invalid("移动回放导出限额无效"))?;
                let destination = std::str::from_utf8(bytes)
                    .map_err(|_| invalid("Invalid UTF-8 replay ZIP output path"))?;
                let path = Path::new(destination);
                if !path.is_absolute() {
                    return Err(invalid("回放导出需要绝对路径"));
                }
                let written = zip_standard_candidate::write_mobile_proven(path, &self.root, cap)
                    .map_err(|error| match error {
                        zip_standard_candidate::CandidateError::Rejected(message) => invalid(message),
                        zip_standard_candidate::CandidateError::Zip(error) => invalid(&error.to_string()),
                        zip_standard_candidate::CandidateError::Io(error) => error,
                    })?;
                Ok(Some(vec![written as u8]))
            }
            49 => {
                let mut state = self.paged_zip_gzip_frame.lock()
                    .map_err(|_| invalid("Invalid ZIP station frame page state"))?;
                if !digest.is_empty() {
                    *state = None;
                    check_zip_entry_type(key, true)?;
                    if !key.starts_with("frames/") || !key.ends_with(".json.gz") {
                        return Err(invalid("回放压缩包含有无效路径或文件类型"));
                    }
                    let path = self.root.join(key);
                    let root = self.root.canonicalize()?;
                    let scoped = path.canonicalize()?;
                    if scoped != root.join(key) || !fs::symlink_metadata(&path)?.file_type().is_file() {
                        return Err(invalid("回放压缩包含有无效路径或文件类型"));
                    }
                    let gz = zip_gzip_frame::GzipFrame::verify(File::open(scoped)?, digest)?;
                    let (expanded, length) = gz.descriptor();
                    if length != 0 { *state = Some(gz); }
                    Ok(Some(format!("{}:{length}", if expanded { "gzip" } else { "legacy" }).into_bytes()))
                } else {
                    let offset = key.parse().map_err(|_| invalid("Invalid ZIP station frame page"))?;
                    let current = state.as_mut().ok_or_else(|| invalid("Missing ZIP station frame page"))?;
                    let (bytes, done) = current.page(offset)?;
                    if done { *state = None; }
                    Ok(Some(bytes))
                }
            }
            48 => {
                let mut state = self.paged_zip_raw_report.lock()
                    .map_err(|_| invalid("Invalid ZIP report page state"))?;
                if !digest.is_empty() {
                    *state = None;
                    check_zip_entry_type(key, true)?;
                    if !key.starts_with("reports/") {
                        return Err(invalid("回放压缩包含有无效路径或文件类型"));
                    }
                    let path = self.root.join(key);
                    let root = self.root.canonicalize()?;
                    let scoped = path.canonicalize()?;
                    if scoped != root.join(key) || !fs::symlink_metadata(&path)?.file_type().is_file() {
                        return Err(invalid("回放压缩包含有无效路径或文件类型"));
                    }
                    let file = File::open(scoped)?;
                    let length = file.metadata()?.len();
                    let original = zip_large_payload::RawZipOriginal::authenticate(file, length, digest)?;
                    if length != 0 {
                        *state = Some(original);
                    }
                    Ok(Some(length.to_string().into_bytes()))
                } else {
                    let offset = key.parse().map_err(|_| invalid("Invalid ZIP report page"))?;
                    let current = state.as_mut().ok_or_else(|| invalid("Missing ZIP report page view"))?;
                    let (page, done) = current.next(offset)?;
                    if done { *state = None; }
                    Ok(Some(page))
                }
            }
            44 | 47 => {
                const PAGE: usize = 1024 * 1024;
                let mut state = self.paged_zip_index.lock().map_err(|_| invalid("Invalid ZIP directory page state"))?;
                if key.is_empty() {
                    *state = None;
                    let prepared = if op == 47 {
                        let path = std::str::from_utf8(bytes)
                            .map_err(|_| invalid("Invalid UTF-8 legacy replay path"))?;
                        let file = File::open(path)?;
                        if file.metadata()?.len() > LIMIT as u64 {
                            return Err(invalid("旧 JSON 回放包超过 128 MiB"));
                        }
                        let mut source = Vec::new();
                        file.take(LIMIT as u64 + 1).read_to_end(&mut source)?;
                        if source.len() > LIMIT {
                            return Err(invalid("旧 JSON 回放包超过 128 MiB"));
                        }
                        wide_legacy_index::index_wide(&source, &self.root.join(".legacy-station-body.json"))?
                    } else {
                        wide_zip_index::index_scoped(&self.root)?
                    };
                    let bytes = serde_json::to_vec(&prepared)
                        .map_err(|_| invalid("Invalid native replay directory index"))?;
                    let length = bytes.len();
                    *state = Some((bytes, 0));
                    Ok(Some(length.to_string().into_bytes()))
                } else {
                    let offset: usize = key.parse().map_err(|_| invalid("Invalid ZIP directory page"))?;
                    let (bytes, next) = state.as_mut().ok_or_else(|| invalid("Missing ZIP directory page"))?;
                    if offset != *next || offset >= bytes.len() {
                        return Err(invalid("Invalid ZIP directory page"));
                    }
                    let end = bytes.len().min(offset.saturating_add(PAGE));
                    let page = bytes[offset..end].to_vec();
                    *next = end;
                    if end == bytes.len() {
                        *state = None;
                    }
                    Ok(Some(page))
                }
            }

            45 => Ok(Some(report_projection::project_imported_expanded(bytes, key.as_bytes(), digest)?)),
            46 => Ok(Some(report_projection::project_imported_lpgm(bytes, key.as_bytes(), digest)?)),
            43 => Ok(Some(serde_json::to_vec(&zip_arrivals::import_zoned_micros(key))
                .map_err(|_| invalid("Invalid native ZIP metadata clock"))?)),
            42 => Ok(Some(zip_arrivals::project_wide(bytes)?)),
            41 => Ok(Some(zip_station_frame_order_wide(bytes)?)),
            40 => Ok(Some(serde_json::to_vec(&zip_arrivals::canonical_micros(key))
                .map_err(|_| invalid("Invalid native ZIP metadata clock"))?)),
            39 => Ok(Some(zip_arrivals::project(bytes)?)),
            38 => Ok(Some(zip_station_frame_order(bytes)?)),
            37 => {
                check_zip_member_cardinality(key, digest)?;
                Ok(Some(Vec::new()))
            }
            36 => {
                let offset = key.parse().map_err(|_| invalid("Invalid report page"))?;
                let limit = digest.parse().map_err(|_| invalid("Invalid report page"))?;
                let mut state = self.paged_zip_report.lock().map_err(|_| invalid("Invalid report page state"))?;
                let view = state.as_mut().ok_or_else(|| invalid("Missing report page view"))?;
                Ok(Some(view.original_bytes(offset, limit)?))
            }
            34 => {
                // Only the ZIP scratch report path admitted by the writer schema.
                check_zip_entry_type(key, true)?;
                if !key.starts_with("reports/") {
                    return Err(invalid("回放压缩包含有无效路径或文件类型"));
                }
                let path = self.root.join(key);
                let root = self.root.canonicalize()?;
                let scoped = path.canonicalize()?;
                if scoped != root.join(key) || !fs::symlink_metadata(&path)?.file_type().is_file() {
                    return Err(invalid("回放压缩包含有无效路径或文件类型"));
                }
                let original = zip_bounded_original::read_bounded_original(File::open(scoped)?, digest)?;
                let legacy = br#"{"projection":"needsLegacy"}"#.to_vec();
                if let zip_bounded_original::BoundedZipOriginal::Document(body) = original {
                    let shape = report_projection::project_imported(
                        &body, bytes, &hash(&body), false, false, false, true, false, false,
                    )?;
                    if shape.starts_with(br#"{"projection":"shakealert-eew-v1","#) {
                        return Ok(Some(shape));
                    }
                }
                Ok(Some(legacy))
            }
            33 => {
                check_zip_entry_type(key, digest == "regular")?;
                Ok(Some(Vec::new()))
            }
            32 => {
                check_extracted_zip_member(&self.root, key, digest)?;
                Ok(Some(Vec::new()))
            }
            _ => Err(invalid("Unknown replay file operation")),
        }
    }
}
fn zip_station_frame_order_wide(bytes: &[u8]) -> io::Result<Vec<u8>> {
    let fail = || invalid("Invalid ZIP station order input");
    let times: Vec<i64> = serde_json::from_slice(bytes).map_err(|_| fail())?;
    if times.len() > 1_001_001 { return Err(fail()); }
    // Existing Dart-index sorter is descending; reversed fixed-width keys
    // invert the comparator and preserve the original equal-key partitions.
    let keys: Vec<_> = times.iter().map(|&v| format!("{:020}", i64::MAX as i128 - v as i128)).collect();
    let order = crate::hinet_aqua_dart_sort::permutation(&keys);
    serde_json::to_vec(&order).map_err(|_| fail())
}

fn zip_station_frame_order(bytes: &[u8]) -> io::Result<Vec<u8>> {
    const NATIVE_ZIP_INDEX_LIMIT: usize = 8192;
    let fail = || invalid("Invalid ZIP station order input");
    // A source timestamp is a signed epoch microsecond integer. Do not
    // convert floating-point numbers or pass report/frame payloads.
    let times: Vec<i64> = serde_json::from_slice(bytes).map_err(|_| fail())?;
    if times.len() > NATIVE_ZIP_INDEX_LIMIT {
        return Err(fail());
    }
    let mut order: Vec<usize> = (0..times.len()).collect();
    order.sort_unstable_by_key(|&i| times[i]);
    // Dart List.sort has no stability guarantee for equal values. Do not
    // change observable same-instant order without a matching old rule.
    if order.windows(2).any(|p| times[p[0]] == times[p[1]]) {
        return Ok(b"null".to_vec());
    }
    serde_json::to_vec(&order).map_err(|_| fail())
}

#[cfg(test)]
#[test]
fn zip_station_frame_order_uses_signed_time_and_preserves_legacy_ties() {
    assert_eq!(zip_station_frame_order(b"[5,-1,0]").unwrap(), b"[1,2,0]");
    assert_eq!(zip_station_frame_order(b"[9,9]").unwrap(), b"null");
    assert!(zip_station_frame_order(b"[1.2]").is_err());
}

fn check_zip_member_cardinality(raw_headers: &str, distinct_members: &str) -> io::Result<()> {
    const MAX_ENTRIES: u64 = 1_001_001;
    let fail = || invalid("回放压缩包包含重复文件或文件过多");
    let headers: u64 = raw_headers.parse().map_err(|_| fail())?;
    let members: u64 = distinct_members.parse().map_err(|_| fail())?;
    if headers != members || members > MAX_ENTRIES {
        return Err(fail());
    }
    Ok(())
}

#[cfg(test)]
#[test]
fn zip_member_cardinality_preserves_old_error_priority_and_bounds() {
    assert!(check_zip_member_cardinality("0", "0").is_ok());
    assert!(check_zip_member_cardinality("1001001", "1001001").is_ok());
    assert!(check_zip_member_cardinality("1001002", "1001002").is_err());
    let e = check_zip_member_cardinality("3", "2").unwrap_err();
    assert_eq!(e.to_string(), "回放压缩包包含重复文件或文件过多");
}

fn check_zip_entry_type(name: &str, regular: bool) -> io::Result<()> {
    let allowed = || -> Option<()> {
        if !regular {
            return None;
        }
        if name == "manifest.json" {
            return Some(());
        }
        let (folder, leaf) = name.split_once('/')?;
        let digits = |s: &str| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit());
        let (stem, counts) = if folder == "reports" {
            (leaf.strip_suffix(".json")?, 2)
        } else if folder == "frames" {
            (leaf.strip_suffix(".json").or_else(|| leaf.strip_suffix(".json.gz"))?, 3)
        } else {
            return None;
        };
        let mut pieces = stem.split('_');
        let number = pieces.next()?;
        if !digits(number) || (counts == 2 && number.len() != 4) {
            return None;
        }
        if counts == 3 && !matches!(pieces.next()?, "nied" | "snet" | "kma" | "cwa" | "seisjs" | "palert" | "lpgm") {
            return None;
        }
        valid_digest(pieces.next()?).ok()?;
        if pieces.next().is_some() {
            return None;
        }
        Some(())
    };
    allowed().ok_or_else(|| invalid("回放压缩包含有无效路径或文件类型"))
}

#[cfg(test)]
#[test]
fn zip_entry_type_keeps_existing_regular_member_schema() {
    let sha = "a".repeat(64);
    for name in [
        "manifest.json".to_owned(),
        format!("reports/0000_{sha}.json"),
        format!("frames/0_palert_{sha}.json.gz"),
        format!("frames/12_lpgm_{sha}.json"),
    ] {
        assert!(check_zip_entry_type(&name, true).is_ok());
        assert!(check_zip_entry_type(&name, false).is_err());
    }
    for name in [
        "unrecognized.json".to_owned(),
        format!("reports/000_{sha}.json"),
        format!("reports/0000_{sha}.json.gz"),
        format!("frames/1_unknown_{sha}.json"),
    ] {
        assert!(check_zip_entry_type(&name, true).is_err());
    }
}

fn check_extracted_zip_member(root: &Path, name: &str, size: &str) -> io::Result<()> {
    let bad_path = || invalid("回放压缩包含有无效路径或文件类型");
    let bad_size = || invalid("回放文件大小不一致");
    let size = zip_expanded_budget("0", size)?;
    let expected = if name == "manifest.json" {
        None
    } else {
        let (bucket, leaf) = name.split_once('/').ok_or_else(bad_path)?;
        if !matches!(bucket, "reports" | "frames")
            || !leaf.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.'))
        {
            return Err(bad_path());
        }
        let stem = leaf.strip_suffix(".json").or_else(|| leaf.strip_suffix(".json.gz"))
            .ok_or_else(bad_path)?;
        let (_, checksum) = stem.rsplit_once('_').ok_or_else(bad_path)?;
        valid_digest(checksum).map_err(|_| bad_path())?;
        Some(checksum)
    };
    let path = root.join(name);
    let canonical_root = root.canonicalize()?;
    let canonical_file = path.canonicalize()?;
    if canonical_file != canonical_root.join(name)
        || !fs::symlink_metadata(&path)?.file_type().is_file() {
        return Err(bad_path());
    }
    let mut file = File::open(canonical_file)?;
    if file.metadata()?.len() != size {
        return Err(bad_size());
    }
    if let Some(checksum) = expected {
        let mut read = (&mut file).take(size + 1);
        let mut digest = Sha256::new();
        let mut buffer = [0u8; 32768];
        let mut count = 0u64;
        loop {
            let n = read.read(&mut buffer)?;
            if n == 0 { break; }
            count += n as u64;
            digest.update(&buffer[..n]);
        }
        if count != size {
            return Err(bad_size());
        }
        if format!("{:x}", digest.finalize()) != checksum {
            return Err(invalid("回放文件校验失败"));
        }
    }
    Ok(())
}

fn zip_expanded_budget(previous: &str, entry: &str) -> io::Result<u64> {
    const MEMBER_LIMIT: u64 = 128 * 1024 * 1024;
    const ARCHIVE_LIMIT: u64 = 64 * 1024 * 1024 * 1024;
    let error = || invalid("回放解压大小超过限制");
    let previous: u64 = previous.parse().map_err(|_| error())?;
    let entry: u64 = entry.parse().map_err(|_| error())?;
    previous
        .checked_add(entry)
        .filter(|&total| entry <= MEMBER_LIMIT && total <= ARCHIVE_LIMIT)
        .ok_or_else(error)
}

#[cfg(test)]
#[test]
fn ordered_zip_budget_enforces_inclusive_limits() {
    let member = 128_u64 * 1024 * 1024;
    let archive = 64_u64 * 1024 * 1024 * 1024;
    let check = |a: u64, b: u64| zip_expanded_budget(&a.to_string(), &b.to_string());
    assert_eq!(check(archive - member, member).unwrap(), archive);
    assert!(check(archive - member + 1, member).is_err());
    assert!(check(0, member + 1).is_err());
    assert!(check(u64::MAX, 1).is_err());
}

fn reply(code: i32, bytes: Vec<u8>) -> *mut c_void {
    RESULTS.fetch_add(1, Ordering::Relaxed);
    Box::into_raw(Box::new(Reply { code, bytes })).cast()
}
unsafe fn input<'a>(data: *const u8, len: usize, limit: usize) -> io::Result<&'a [u8]> {
    if len > limit || (data.is_null() && len != 0) {
        return Err(invalid("Invalid replay input size"));
    }
    if len == 0 {
        return Ok(&[]);
    }
    Ok(unsafe { std::slice::from_raw_parts(data, len) })
}
/// Pure capability check for on-demand ZIP/legacy import. No owner, file
/// open, or global history initialization is needed to query these bits.
#[no_mangle]
pub extern "C" fn rq_replay_files_import_caps_v1() -> u32 {
    (1 << 0) | // 41-43: wide ZIP clocks/order
    (1 << 1) | // 44: wide ZIP directory index/pages
    (1 << 2) | // 45-46: expanded ZIP report projections
    (1 << 3) | // 47: wide legacy archive import/pages
    (1 << 4) | // 48: original ZIP report pages
    (1 << 5) | // 49: ZIP GZIP frame read/pages
    (if cfg!(all(any(windows, target_os = "android"), feature = "replay-zip-standard-candidate")) { 1 << 6 } else { 0 }) |
    (if cfg!(all(windows, feature = "replay-zip-standard-candidate")) { 1 << 7 } else { 0 }) |
    (if cfg!(all(target_os = "android", feature = "replay-zip-standard-candidate")) { 1 << 8 } else { 0 })
}

#[no_mangle]
pub unsafe extern "C" fn rq_replay_files_open(data: *const u8, len: usize) -> *mut c_void {
    let result = std::panic::catch_unwind(|| {
        let root = std::str::from_utf8(unsafe { input(data, len, 65536) }.ok()?).ok()?;
        let root = PathBuf::from(root);
        if !root.is_absolute() {
            return None;
        }
        SESSIONS.fetch_add(1, Ordering::Relaxed);
        Some(
            Box::into_raw(Box::new(Store {
                root,
                gate: Mutex::new(()),
                writer: Mutex::new(None),
                paged_zip_report: Mutex::new(None),
                paged_zip_index: Mutex::new(None),
                paged_zip_raw_report: Mutex::new(None),
                paged_zip_gzip_frame: Mutex::new(None),
                #[cfg(target_os = "windows")]
                history_clock: Mutex::new(None),
            }))
            .cast(),
        )
    });
    result.ok().flatten().unwrap_or(ptr::null_mut())
}
/// Private lifecycle channel: payloads and every physical write still use the
/// existing file Store. A callback is a one-way work ticket, not a file API.
#[cfg(target_os = "windows")]
#[no_mangle]
pub unsafe extern "C" fn rq_replay_files_history_lifecycle(
    owner: *const c_void,
    op: u32,
    generation: u64,
    ticket: u64,
    notify: Option<extern "C" fn(u64, u64)>,
) -> i32 {
    use history_lifecycle::{Scheduler, Signal::*};
    if owner.is_null() {
        return -1;
    }
    let result = std::panic::catch_unwind(|| -> io::Result<bool> {
        let store = unsafe { &*owner.cast::<Store>() };
        let mut clock = store.history_clock.lock().map_err(|_| invalid("History clock lock poisoned"))?;
        if op == 0 {
            if clock.is_none() {
                *clock = Some(Scheduler::new(notify.ok_or_else(|| invalid("Missing history callback"))?)?);
            }
            clock.as_ref().unwrap().open(generation)?;
            return Ok(false);
        }
        let clock = clock.as_ref().ok_or_else(|| invalid("History clock unavailable"))?;
        let signal = match op {
            1 => Report,
            2 => Station,
            3 => Now { cancel_timer: false, blocked: false },
            4 => Now { cancel_timer: true, blocked: false },
            5 => Ack { id: ticket, saved: true },
            6 => Ack { id: ticket, saved: false },
            7 => Close { blocked: false },
            _ => return Err(invalid("Invalid history clock operation")),
        };
        clock.command(generation, signal)
    });
    match result {
        Ok(Ok(active)) => i32::from(active),
        _ => -1,
    }
}

#[no_mangle]
pub unsafe extern "C" fn rq_replay_files_apply(
    owner: *const c_void,
    op: u32,
    key: *const u8,
    key_len: usize,
    digest: *const u8,
    digest_len: usize,
    data: *const u8,
    len: usize,
) -> *mut c_void {
    CALLS.fetch_add(1, Ordering::Relaxed);
    let result = std::panic::catch_unwind(|| -> io::Result<Option<Vec<u8>>> {
        if owner.is_null() {
            return Err(invalid("Closed replay store"));
        }
        let key = std::str::from_utf8(unsafe { input(key, key_len, 65536)? })
            .map_err(|_| invalid("Invalid UTF-8 replay key"))?;
        let digest = std::str::from_utf8(unsafe { input(digest, digest_len, 64)? })
            .map_err(|_| invalid("Invalid report digest"))?;
        let data = unsafe { input(data, len, LIMIT)? };
        unsafe { &*owner.cast::<Store>() }.apply(op, key, digest, data)
    });
    match result {
        Ok(Ok(Some(bytes))) => reply(0, bytes),
        Ok(Ok(None)) => reply(1, Vec::new()),
        Ok(Err(error)) => reply(
            if error.kind() == io::ErrorKind::InvalidData {
                2
            } else {
                3
            },
            error.to_string().into_bytes(),
        ),
        Err(_) => reply(9, b"Native replay file operation panicked".to_vec()),
    }
}
#[no_mangle]
pub unsafe extern "C" fn rq_replay_files_result(
    owner: *const c_void,
    len: *mut usize,
    code: *mut i32,
) -> *const u8 {
    if owner.is_null() || len.is_null() || code.is_null() {
        return ptr::null();
    }
    let result = unsafe { &*owner.cast::<Reply>() };
    unsafe {
        *len = result.bytes.len();
        *code = result.code;
    }
    result.bytes.as_ptr()
}
#[no_mangle]
pub unsafe extern "C" fn rq_replay_files_result_free(owner: *mut c_void) {
    if !owner.is_null() {
        drop(unsafe { Box::from_raw(owner.cast::<Reply>()) });
    }
}
#[no_mangle]
pub unsafe extern "C" fn rq_replay_files_close(owner: *mut c_void) {
    if !owner.is_null() {
        drop(unsafe { Box::from_raw(owner.cast::<Store>()) });
    }
}
#[no_mangle]
pub extern "C" fn rq_replay_files_sessions() -> usize {
    SESSIONS.load(Ordering::Relaxed)
}
#[no_mangle]
pub extern "C" fn rq_replay_files_results() -> usize {
    RESULTS.load(Ordering::Relaxed)
}
#[no_mangle]
pub extern "C" fn rq_replay_files_calls() -> usize {
    CALLS.load(Ordering::Relaxed)
}

#[cfg(test)]
mod tests {
    use super::*;
    fn temporary() -> PathBuf {
        use std::time::{SystemTime, UNIX_EPOCH};
        std::env::temp_dir().join(format!(
            "rq-native-files-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ))
    }
    fn store(root: PathBuf) -> Store {
        SESSIONS.fetch_add(1, Ordering::Relaxed);
        Store {
            root,
            gate: Mutex::new(()),
            writer: Mutex::new(None),
                paged_zip_report: Mutex::new(None),
                paged_zip_index: Mutex::new(None),
                paged_zip_raw_report: Mutex::new(None),
                paged_zip_gzip_frame: Mutex::new(None),
            #[cfg(target_os = "windows")]
            history_clock: Mutex::new(None),
        }
    }
    #[test]
    fn exact_json_and_immutable_reports() {
        let root = temporary();
        let store = store(root.clone());
        // Original retained report document, unchanged; this is a storage test.
        let original = include_bytes!("../../../test/fixtures/history_replay/cwa_1150074.rqreplay");
        let digest = String::from_utf8(
            store
                .apply(2, "ns_event_中文日本語", "", original)
                .unwrap()
                .unwrap(),
        )
        .unwrap();
        assert_eq!(
            store
                .apply(3, "ns_event_中文日本語", &digest, &[])
                .unwrap()
                .unwrap(),
            original
        );
        store.apply(2, "ns_event_中文日本語", "", original).unwrap();
        fs::write(
            store.report("ns_event_中文日本語", &digest).unwrap(),
            b"corrupt",
        )
        .unwrap();
        assert!(store.apply(3, "ns_event_中文日本語", &digest, &[]).is_err());
        assert!(store.apply(2, "ns_event_中文日本語", "", original).is_err());
        assert!(store.report("ns_event_中文日本語", "../outside").is_err());
        store.apply(6, "ns_event_中文日本語", "", &[]).unwrap();
        fs::remove_dir_all(root).unwrap();
    }
    #[test]
    fn frames_stream_and_detect_conflicts_and_limits() {
        let root = temporary();
        let store = store(root.clone());
        // Explicit JSON serialization values, not earthquake observations.
        let bytes = "{\"中文\":\"日本語\",\"int\":9223372036854775807,\"float\":-0.0}".as_bytes();
        store.apply(4, "frame", "", bytes).unwrap();
        let before = fs::read(store.frame("frame")).unwrap();
        store.apply(4, "frame", "", bytes).unwrap();
        assert_eq!(fs::read(store.frame("frame")).unwrap(), before);
        assert_eq!(store.apply(5, "frame", "", &[]).unwrap().unwrap(), bytes);
        assert!(store.apply(4, "frame", "", b"{}").is_err());
        assert!(read_bounded(MultiGzDecoder::new(before.as_slice()), 3).is_err());
        store.apply(7, "frame", "", &[]).unwrap();
        fs::remove_dir_all(root).unwrap();
    }
    #[test]
    fn missing_records_and_failed_commits_do_not_replace_committed_data() {
        let root = temporary();
        let store = store(root.clone());
        assert!(store.apply(0, "ns", "", &[]).unwrap().is_none());
        store
            .apply(1, "ns", "", br#"{"key":"ns","value":1}"#)
            .unwrap();
        let file = store.record("ns");
        fs::create_dir(file.with_extension("json.pending")).unwrap();
        assert!(store
            .apply(1, "ns", "", br#"{"key":"ns","value":2}"#)
            .is_err());
        assert_eq!(
            store.apply(0, "ns", "", &[]).unwrap().unwrap(),
            br#"{"key":"ns","value":1}"#
        );
        fs::remove_dir(file.with_extension("json.pending")).unwrap();
        store.apply(1, "ns", "", br#"{"key":"other"}"#).unwrap();
        assert!(store.apply(0, "ns", "", &[]).is_err());
        fs::remove_dir_all(root).unwrap();
    }
    fn wait(writer: &Writer) {
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
        loop {
            let status: serde_json::Value = serde_json::from_slice(&writer.status().unwrap()).unwrap();
            if status["pending"] == 0 { break; }
            assert!(std::time::Instant::now() < deadline);
            std::thread::sleep(std::time::Duration::from_millis(1));
        }
    }
    #[test]
    fn live_writer_is_byte_bounded_and_close_drains_every_file() {
        let root = temporary();
        let writer = Writer::new().unwrap();
        // Queue mechanics fixture, not earthquake/station data.
        let bytes = vec![b'x'; 1024 * 1024];
        for n in 0..40 {
            writer.submit(root.join(format!("{n}.json")), &bytes, false).unwrap();
        }
        wait(&writer);
        let q = writer.state.0.lock().unwrap();
        assert!(q.peak_bytes <= QUEUE_LIMIT);
        assert_eq!(q.bytes, 0);
        assert_eq!(q.count, 0);
        drop(q);
        let original = include_bytes!("../../../test/fixtures/history_replay/cwa_1150074.rqreplay");
        writer.submit(root.join("original.json"), original, false).unwrap();
        drop(writer); // must join and drain, not abandon pending originals
        assert_eq!(fs::read(root.join("original.json")).unwrap(), original);
        assert_eq!(fs::read_dir(&root).unwrap().count(), 41);
        fs::remove_dir_all(root).unwrap();
    }
    #[test]
    fn failed_live_write_stays_owned_until_explicit_retry() {
        let root = temporary();
        fs::create_dir_all(root.join("original.json.pending")).unwrap();
        let writer = Writer::new().unwrap();
        let original = include_bytes!("../../../test/fixtures/history_replay/cwa_1150074.rqreplay");
        writer.submit(root.join("original.json"), original, false).unwrap();
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
        while writer.status().is_ok() {
            assert!(std::time::Instant::now() < deadline);
            std::thread::sleep(std::time::Duration::from_millis(1));
        }
        {
            let q = writer.state.0.lock().unwrap();
            assert_eq!(q.bytes, original.len());
            assert_eq!(q.count, 1);
        }
        assert!(writer.submit(root.join("later.json"), original, false).is_err());
        fs::remove_dir(root.join("original.json.pending")).unwrap();
        writer.retry();
        wait(&writer);
        assert_eq!(fs::read(root.join("original.json")).unwrap(), original);
        drop(writer);
        fs::remove_dir_all(root).unwrap();
    }
}
