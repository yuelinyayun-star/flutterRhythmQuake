//! Replay archive owner. A single ordered worker owns caches, journals, counters
//! and files. UI producers enqueue new records; accumulated JSON never returns
//! to Dart during automatic saving. Journals retain original record bytes.
#![cfg(any(windows, target_os = "android"))]
use serde_json::{json, Value};
use std::{
    collections::{HashMap, HashSet, VecDeque},
    ffi::c_void,
    fs::{self, File, OpenOptions},
    io::{self, BufWriter, Read, Seek, SeekFrom, Write},
    path::{Component, Path, PathBuf},
    ptr,
    sync::{
        atomic::{AtomicU64, AtomicUsize, Ordering},
        mpsc, Arc, Mutex, OnceLock,
    },
    thread,
    time::{SystemTime, UNIX_EPOCH},
};
#[repr(C)]
pub struct DartObject {
    kind: i32,
    value: [i64; 5],
}
type Post = unsafe extern "C" fn(i64, *mut DartObject) -> bool;
struct Notice {
    serial: u64,
    bytes: Vec<u8>,
}
struct Session {
    sender: mpsc::Sender<Command>,
    notices: Mutex<VecDeque<Notice>>,
    port: i64,
    post: Post,
    queued: AtomicUsize,
    peak: AtomicUsize,
}
impl Session {
    fn notify(&self, serial: u64, bytes: Vec<u8>) {
        let mut q = self.notices.lock().unwrap();
        let notify = q.is_empty();
        q.push_back(Notice { serial, bytes });
        if notify {
            let mut object = DartObject {
                kind: 3,
                value: [1, 0, 0, 0, 0],
            };
            unsafe {
                (self.post)(self.port, &mut object);
            }
        }
    }
}
enum Command {
    Apply {
        op: u32,
        json: Vec<u8>,
        blob: Vec<u8>,
        serial: u64,
    },
    Query {
        records: bool,
        reply: mpsc::Sender<Vec<u8>>,
    },
    #[cfg(all(windows, debug_assertions))]
    NiedArchiveTicket(mpsc::Sender<u64>),
    #[cfg(all(windows, debug_assertions))]
    NiedDetection {
        generation: u64,
        record: Vec<u8>,
    },
    #[cfg(all(windows, debug_assertions))]
    NiedDetectionCommit {
        generation: u64,
        source_epoch: u64,
        sequence: u64,
        records: Vec<Vec<u8>>,
        bytes: usize,
        reply: mpsc::SyncSender<Result<NiedArchiveCommit, String>>,
        wake: Option<Arc<dyn Fn() + Send + Sync>>,
    },
    Barrier(mpsc::Sender<()>),
    Shutdown,
}
static NEXT: AtomicU64 = AtomicU64::new(1);
static OWNERS: OnceLock<Mutex<HashMap<u64, Arc<Session>>>> = OnceLock::new();
static WORKERS: AtomicUsize = AtomicUsize::new(0);
fn owners() -> &'static Mutex<HashMap<u64, Arc<Session>>> {
    OWNERS.get_or_init(Default::default)
}
fn owner(id: u64) -> Option<Arc<Session>> {
    owners().lock().unwrap().get(&id).cloned()
}
fn invalid(message: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}
fn number() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_micros() as i64
}
#[repr(C)]
#[cfg(windows)]
struct FileTime {
    low: u32,
    high: u32,
}
#[repr(C)]
#[derive(Default)]
#[cfg(windows)]
struct SysTime {
    year: u16,
    month: u16,
    week: u16,
    day: u16,
    hour: u16,
    minute: u16,
    second: u16,
    millis: u16,
}
#[link(name = "kernel32")]
#[cfg(windows)]
extern "system" {
    fn GetSystemTimePreciseAsFileTime(time: *mut FileTime);
    fn FileTimeToLocalFileTime(utc: *const FileTime, local: *mut FileTime) -> i32;
    fn FileTimeToSystemTime(file: *const FileTime, time: *mut SysTime) -> i32;
}
#[cfg(windows)]
fn local_iso() -> String {
    let mut utc = FileTime { low: 0, high: 0 };
    let mut local = FileTime { low: 0, high: 0 };
    let mut t = SysTime::default();
    unsafe {
        GetSystemTimePreciseAsFileTime(&mut utc);
        FileTimeToLocalFileTime(&utc, &mut local);
        FileTimeToSystemTime(&local, &mut t);
    }
    let ticks = ((utc.high as u64) << 32) | utc.low as u64;
    let micros = (ticks % 10_000_000) / 10;
    let base = format!(
        "{:04}-{:02}-{:02}T{:02}:{:02}:{:02}.{:03}",
        t.year,
        t.month,
        t.day,
        t.hour,
        t.minute,
        t.second,
        micros / 1000
    );
    if micros % 1000 == 0 {
        base
    } else {
        format!("{base}{:03}", micros % 1000)
    }
}
#[cfg(target_os = "android")]
use crate::android_platform::local_iso;
/// Length-prefixed spool supports original pretty JSON as well as compact JSON.
struct Journal {
    path: PathBuf,
    writer: Option<BufWriter<File>>,
    memory: Vec<Vec<u8>>,
    count: u64,
}
impl Journal {
    fn new(id: u64, kind: &str, disk: bool) -> io::Result<Self> {
        #[cfg(windows)]
        let temporary = std::env::temp_dir();
        #[cfg(target_os = "android")]
        let temporary = crate::android_platform::cache()?.clone();
        let path = temporary.join(format!(
            "rq-replay-{}-{id}-{}-{kind}.journal",
            std::process::id(),
            number()
        ));
        let writer = if disk {
            Some(BufWriter::with_capacity(
                64 * 1024,
                OpenOptions::new()
                    .create_new(true)
                    .write(true)
                    .open(&path)?,
            ))
        } else {
            None
        };
        Ok(Self {
            path,
            writer,
            memory: vec![],
            count: 0,
        })
    }
    fn append(&mut self, bytes: Vec<u8>) -> io::Result<()> {
        if let Some(w) = self.writer.as_mut() {
            w.write_all(&(bytes.len() as u64).to_le_bytes())?;
            w.write_all(&bytes)?;
        } else {
            self.memory.push(bytes);
        }
        self.count += 1;
        Ok(())
    }
    fn flush(&mut self) -> io::Result<()> {
        if let Some(w) = self.writer.as_mut() {
            w.flush()?;
        }
        Ok(())
    }
    fn copy_from(&self, offset: u64, w: &mut impl Write, mut count: u64) -> io::Result<(u64, u64)> {
        let mut f = File::open(&self.path)?;
        f.seek(SeekFrom::Start(offset))?;
        let mut size = [0u8; 8];
        let mut buffer = vec![0u8; 32 * 1024];
        loop {
            let start = f.stream_position()?;
            if f.read(&mut size[..1])? == 0 {
                return Ok((start, count));
            }
            f.read_exact(&mut size[1..])?;
            let mut remaining = u64::from_le_bytes(size);
            if remaining > 64 * 1024 * 1024 {
                return Err(invalid("oversized replay record"));
            }
            if count != 0 {
                w.write_all(b",\n")?;
            }
            while remaining != 0 {
                let n = (remaining as usize).min(buffer.len());
                f.read_exact(&mut buffer[..n])?;
                w.write_all(&buffer[..n])?;
                remaining -= n as u64;
            }
            count += 1;
        }
    }
    fn records(&mut self) -> io::Result<Vec<u8>> {
        self.flush()?;
        let mut bytes = vec![b'['];
        if self.writer.is_some() {
            self.copy_from(0, &mut bytes, 0)?;
        } else {
            for (i, row) in self.memory.iter().enumerate() {
                if i != 0 {
                    bytes.push(b',');
                }
                bytes.extend(row);
            }
        }
        bytes.push(b']');
        Ok(bytes)
    }
}
impl Drop for Journal {
    fn drop(&mut self) {
        self.writer.take();
        let _ = fs::remove_file(&self.path);
    }
}
struct JsonSink {
    path: PathBuf,
    anchor: u64,
    cursor: u64,
    count: u64,
    initialized: bool,
}
impl JsonSink {
    fn new(path: PathBuf) -> Self {
        Self {
            path,
            anchor: 11,
            cursor: 0,
            count: 0,
            initialized: false,
        }
    }
    fn write(
        &mut self,
        records: &Journal,
        tail: impl FnOnce(&mut File) -> io::Result<()>,
    ) -> io::Result<()> {
        let mut f = OpenOptions::new()
            .create(true)
            .truncate(false)
            .write(true)
            .open(&self.path)?;
        if !self.initialized {
            f.set_len(0)?;
            f.write_all(b"{\"frames\":[")?;
        } else {
            f.seek(SeekFrom::Start(self.anchor))?;
        }
        let (cursor, count) = records.copy_from(self.cursor, &mut f, self.count)?;
        let anchor = f.stream_position()?;
        f.write_all(b"],")?;
        tail(&mut f)?;
        f.write_all(b"}")?;
        let length = f.stream_position()?;
        f.set_len(length)?;
        f.flush()?;
        self.anchor = anchor;
        self.cursor = cursor;
        self.count = count;
        self.initialized = true;
        Ok(())
    }
}
struct Gif {
    jst: String,
    url: String,
    layer: String,
    file_name: String,
    bytes: Vec<u8>,
}
struct State {
    id: u64,
    enabled: bool,
    disk: bool,
    start: String,
    stamp: String,
    out: PathBuf,
    records: Option<Journal>,
    gifs: Option<Journal>,
    pending: VecDeque<Gif>,
    keys: HashSet<String>,
    log: Option<JsonSink>,
    package: Option<JsonSink>,
    manifest: Option<JsonSink>,
    capture_dir: Option<PathBuf>,
    frames: u64,
    detections: u64,
    epicenters: u64,
    last_saved: u64,
    last_auto_at: Option<i64>,
    error: Option<String>,
    #[cfg(all(windows, debug_assertions))]
    nied_archive_generation: u64,
    #[cfg(all(windows, debug_assertions))]
    nied_archive_bound: bool,
    #[cfg(all(windows, debug_assertions))]
    nied_archive_open: bool,
    #[cfg(all(windows, debug_assertions))]
    nied_coordinated_cursor: Option<(u64, u64, [u8; 32])>,
}
impl State {
    fn new(id: u64) -> Self {
        Self {
            id,
            enabled: false,
            disk: true,
            start: String::new(),
            stamp: String::new(),
            out: PathBuf::new(),
            records: None,
            gifs: None,
            pending: VecDeque::new(),
            keys: HashSet::new(),
            log: None,
            package: None,
            manifest: None,
            capture_dir: None,
            frames: 0,
            detections: 0,
            epicenters: 0,
            last_saved: 0,
            last_auto_at: None,
            error: None,
            #[cfg(all(windows, debug_assertions))]
            nied_archive_generation: 0,
            #[cfg(all(windows, debug_assertions))]
            nied_archive_bound: false,
            #[cfg(all(windows, debug_assertions))]
            nied_archive_open: false,
            #[cfg(all(windows, debug_assertions))]
            nied_coordinated_cursor: None,
        }
    }
    fn status(&self, session: &Session) -> Vec<u8> {
        serde_json::to_vec(&json!({"enabled":self.enabled,"records":self.records.as_ref().map_or(0,|j|j.count),"frames":self.frames,"detections":self.detections,"epicenters":self.epicenters,"gif_count":self.gifs.as_ref().map_or(0,|j|j.count),"log_path":self.log.as_ref().filter(|s|s.initialized).map(|s|s.path.to_string_lossy()),"capture_dir":self.capture_dir.as_ref().map(|p|p.to_string_lossy()),"error":self.error,"queued_bytes":session.queued.load(Ordering::Relaxed),"peak_queued_bytes":session.peak.load(Ordering::Relaxed)})).unwrap()
    }
    fn start(&mut self, data: &[u8]) -> io::Result<()> {
        // A rejected start must not leave a previous producer able to write.
        #[cfg(all(windows, debug_assertions))]
        {
            self.nied_archive_bound = false;
            self.nied_archive_open = false;
        }
        // Complete the preceding session before dropping its journals.
        if self.enabled {
            self.save()?;
        }
        let config: Value =
            serde_json::from_slice(data).map_err(|_| invalid("invalid replay configuration"))?;
        let text = |key: &str| {
            config[key]
                .as_str()
                .map(str::to_owned)
                .ok_or_else(|| invalid("missing replay configuration"))
        };
        let start = text("session_start")?;
        let stamp = if let Some(civil) = config.get("civil") {
            civil_stamp(civil, true)?
        } else {
            text("stamp")?
        };
        let out = text("out_dir")?;
        if stamp.is_empty() || !stamp.bytes().all(|b| b.is_ascii_digit() || b == b'_') {
            return Err(invalid("invalid session stamp"));
        }
        self.enabled = false;
        self.records.take();
        self.gifs.take();
        self.start = start;
        self.stamp = stamp;
        self.out = PathBuf::from(out);
        self.disk = config["write_to_disk"].as_bool().unwrap_or(true);
        self.frames = 0;
        self.detections = 0;
        self.epicenters = 0;
        self.last_saved = 0;
        self.last_auto_at = None;
        self.keys.clear();
        self.log = None;
        self.package = None;
        self.manifest = None;
        self.capture_dir = None;
        self.error = None;
        self.records = Some(Journal::new(self.id, "records", self.disk)?);
        self.gifs = Some(Journal::new(self.id, "gifs", self.disk)?);
        self.enabled = true;
        self.flush_pending()?;
        #[cfg(all(windows, debug_assertions))]
        {
            self.nied_archive_generation = self.nied_archive_generation
                .checked_add(1).ok_or_else(|| invalid("NIED archive generation exhausted"))?;
            self.nied_archive_open = true;
            self.nied_coordinated_cursor = None;
        }
        Ok(())
    }

    #[cfg(all(windows, debug_assertions))]
    fn nied_archive_ticket(&mut self) -> u64 {
        use std::path::Path;
        // Check canonical paths to reject non-temp roots and temp junctions
        // that point at a user's real archive. No ordinary archive gets bound.
        fn is_temp_descendant(root: &Path) -> bool {
            let Ok(root) = root.canonicalize() else { return false; };
            let Ok(temp) = std::env::temp_dir().canonicalize() else { return false; };
            root != temp && root.starts_with(temp)
        }
        if !self.enabled || !self.nied_archive_open || !self.disk
            || self.error.is_some() || !is_temp_descendant(&self.out) {
            return 0;
        }
        self.nied_archive_bound = true;
        self.nied_archive_generation
    }

    #[cfg(all(windows, debug_assertions))]
    fn append_nied_detection(&mut self, generation: u64, record: Vec<u8>) -> io::Result<bool> {
        if !self.enabled || !self.nied_archive_bound || generation != self.nied_archive_generation {
            return Ok(false);
        }
        self.append(3, record)
    }

    #[cfg(all(windows, debug_assertions))]
    fn append_nied_coordinated(
        &mut self,
        generation: u64,
        source_epoch: u64,
        sequence: u64,
        records: Vec<Vec<u8>>,
    ) -> io::Result<NiedArchiveCommit> {
        use sha2::{Digest, Sha256};
        if !self.enabled || !self.nied_archive_open || !self.nied_archive_bound
            || generation != self.nied_archive_generation {
            return Ok(NiedArchiveCommit::Stale);
        }
        if source_epoch == 0 || self.error.is_some() {
            return Err(invalid("NIED coordinated writer is invalid or failed closed"));
        }
        let mut digest = Sha256::new();
        for record in &records {
            digest.update((record.len() as u64).to_le_bytes());
            digest.update(record);
        }
        let digest: [u8; 32] = digest.finalize().into();
        if let Some((epoch, last, committed)) = self.nied_coordinated_cursor {
            if source_epoch != epoch { return Ok(NiedArchiveCommit::Stale); }
            if sequence == last {
                return if digest == committed {
                    Ok(NiedArchiveCommit::AlreadyCommitted)
                } else { Err(invalid("NIED commit key reused for different records")) };
            }
            if last.checked_add(1) != Some(sequence) { return Ok(NiedArchiveCommit::Stale); }
        } else if sequence != 1 {
            return Ok(NiedArchiveCommit::Stale);
        }
        // The writer alone updates both the archive and its commit cursor.
        // A failed save may have partial bytes, so the caller gets no ACK and
        // cannot retry through the poisoned generation.
        for record in records {
            if let Err(err) = self.append(3, record) {
                self.error = Some(err.to_string());
                return Err(err);
            }
        }
        if let Err(err) = self.save() {
            self.error = Some(err.to_string());
            return Err(err);
        }
        self.nied_coordinated_cursor = Some((source_epoch, sequence, digest));
        Ok(NiedArchiveCommit::Committed)
    }

    fn append(&mut self, op: u32, bytes: Vec<u8>) -> io::Result<bool> {
        if !self.enabled {
            return Ok(false);
        }
        // Validate but do not parse numbers or rewrite original field literals.
        let _: &serde_json::value::RawValue =
            serde_json::from_slice(&bytes).map_err(|_| invalid("invalid replay JSON record"))?;
        self.records.as_mut().unwrap().append(bytes)?;
        match op {
            2 => self.frames += 1,
            3 => self.detections += 1,
            4 => self.epicenters += 1,
            _ => {}
        }
        let count = self.records.as_ref().unwrap().count;
        let now = number();
        if self.disk
            && count - self.last_saved >= 80
            && self
                .last_auto_at
                .is_none_or(|last| now - last >= 15_000_000)
        {
            self.last_saved = count;
            self.last_auto_at = Some(now);
            // Match the original retry cadence even if saving fails. A locked
            // or full disk must not cause a save attempt on every new record.
            self.save()?;
            return Ok(true);
        }
        Ok(false)
    }
    fn capture(&mut self, data: &[u8], bytes: Vec<u8>) -> io::Result<()> {
        let v: Value = serde_json::from_slice(data).map_err(|_| invalid("invalid GIF metadata"))?;
        let get = |key: &str| {
            v[key]
                .as_str()
                .map(str::to_owned)
                .ok_or_else(|| invalid("missing GIF metadata"))
        };
        let url = get("url")?;
        let layer = get("layer")?;
        let fallback = if let Some(civil) = v.get("civil") {
            format!("{}.{layer}.gif", civil_stamp(civil, false)?)
        } else {
            get("fallback_name")?
        };
        let path = url.split(['?', '#']).next().unwrap_or("");
        let name = path.rsplit('/').next().unwrap_or("");
        let decoded = percent_decode(name);
        let file_name = if decoded.to_lowercase().ends_with(".gif") {
            decoded
        } else {
            fallback
        };
        let gif = Gif {
            jst: get("jst")?,
            url,
            layer,
            file_name,
            bytes,
        };
        self.pending.push_back(gif);
        while self.pending.len() > 30 {
            self.pending.pop_front();
        }
        if self.enabled {
            let gif = self.pending.back().unwrap();
            Self::write_gif(
                &self.out,
                &self.stamp,
                self.disk,
                &mut self.capture_dir,
                &mut self.keys,
                self.gifs.as_mut().unwrap(),
                gif,
            )?;
        }
        Ok(())
    }
    fn flush_pending(&mut self) -> io::Result<()> {
        if !self.enabled {
            return Ok(());
        }
        for gif in &self.pending {
            Self::write_gif(
                &self.out,
                &self.stamp,
                self.disk,
                &mut self.capture_dir,
                &mut self.keys,
                self.gifs.as_mut().unwrap(),
                gif,
            )?;
        }
        Ok(())
    }
    fn write_gif(
        out: &Path,
        stamp: &str,
        disk: bool,
        dir: &mut Option<PathBuf>,
        keys: &mut HashSet<String>,
        journal: &mut Journal,
        gif: &Gif,
    ) -> io::Result<()> {
        if !disk {
            return Ok(());
        }
        for component in [&gif.layer, &gif.file_name] {
            let mut c = Path::new(component).components();
            if !matches!(c.next(), Some(Component::Normal(_))) || c.next().is_some() {
                return Err(invalid("invalid GIF path component"));
            }
        }
        let key = format!("{}/{}", gif.layer, gif.file_name);
        if keys.contains(&key) {
            return Ok(());
        }
        let capture = dir.get_or_insert_with(|| out.join(format!("nied_capture_{stamp}")));
        let layer = capture.join("raw").join(&gif.layer);
        fs::create_dir_all(&layer)?;
        fs::write(layer.join(&gif.file_name), &gif.bytes)?;
        let row=serde_json::to_vec(&json!({"jst":gif.jst,"layer":gif.layer,"url":gif.url,"path":format!("raw/{key}"),"bytes":gif.bytes.len()})).unwrap();
        journal.append(row)?;
        keys.insert(key);
        Ok(())
    }
    fn save(&mut self) -> io::Result<()> {
        let Some(records) = self.records.as_mut() else {
            return Ok(());
        };
        if !self.disk || records.count == 0 {
            return Ok(());
        }
        records.flush()?;
        let gifs = self.gifs.as_mut().unwrap();
        gifs.flush()?;
        fs::create_dir_all(&self.out)?;
        let log_path = self.out.join(format!("nied_replay_{}.json", self.stamp));
        let now = local_iso();
        let metadata=serde_json::to_vec(&json!({"session_start":self.start,"written_at":now,"frame_count":self.frames,"detection_count":self.detections,"epicenter_count":self.epicenters,"gif_capture_count":gifs.count,"capture_directory":self.capture_dir.as_ref().map(|p|p.to_string_lossy())})).unwrap();
        let tail = |f: &mut File| -> io::Result<()> {
            f.write_all(&metadata[1..metadata.len() - 1])?;
            f.write_all(b",\"captured_gifs\":[")?;
            gifs.copy_from(0, f, 0)?;
            f.write_all(b"]")
        };
        self.log
            .get_or_insert_with(|| JsonSink::new(log_path.clone()))
            .write(records, tail)?;
        if let Some(dir) = self.capture_dir.as_ref() {
            self.package
                .get_or_insert_with(|| JsonSink::new(dir.join("nied_replay.json")))
                .write(records, tail)?;
            let m=serde_json::to_vec(&json!({"schemaVersion":"nied_capture_v1","createdAt":local_iso(),"sessionStart":self.start,"sourceReplayPath":log_path.to_string_lossy(),"gifCount":gifs.count})).unwrap();
            self.manifest
                .get_or_insert_with(|| JsonSink::new(dir.join("capture_manifest.json")))
                .write(gifs, |f| f.write_all(&m[1..m.len() - 1]))?;
        }
        Ok(())
    }
    fn apply(&mut self, op: u32, data: Vec<u8>, blob: Vec<u8>) -> io::Result<bool> {
        match op {
            1 => {
                self.start(&data)?;
                Ok(true)
            }
            2..=5 => self.append(op, data),
            9 => self.append(3, detection_record_from_source(&data)?),
            10 => self.append(2, frame_record_from_source(&data)?),
            11 => self.append(4, epicenter_record_from_source(&data)?),
            12 => self.append(5, trigger_record_from_source(&data)?),
            6 => {
                let had_directory = self.capture_dir.is_some();
                self.capture(&data, blob)?;
                Ok(!had_directory && self.capture_dir.is_some())
            }
            7 => {
                // Keep the old save/error contract, but stop any direct source
                // submissions even if the user's explicit save hits an error.
                #[cfg(all(windows, debug_assertions))]
                {
                    self.nied_archive_bound = false;
                    self.nied_archive_open = false;
                }
                self.save()?;
                self.enabled = false;
                Ok(true)
            }
            8 => {
                self.save()?;
                Ok(true)
            }
            _ => Err(invalid("unknown replay operation")),
        }
    }
}
fn detection_record_from_source(data: &[u8]) -> io::Result<Vec<u8>> {
    let input: Value = serde_json::from_slice(data).map_err(|_| invalid("invalid NIED detection snapshot"))?;
    let fields = input["source"].as_array().filter(|v| v.len() == 6)
        .ok_or_else(|| invalid("invalid NIED source snapshot fields"))?;
    let stage = fields[0].as_u64()
        .and_then(|n| ["idle","weak","detected","strong"].get(n as usize).copied())
        .ok_or_else(|| invalid("invalid NIED source detection stage"))?;
    let [weak, detected, strong, max] = [1, 2, 3, 4].map(|i| fields[i].as_i64());
    let (Some(weak), Some(detected), Some(strong), Some(max)) = (weak,detected,strong,max) else {
        return Err(invalid("invalid NIED source detection totals"));
    };
    let rows = fields[5].as_array().filter(|r| r.len() <= 20_000)
        .ok_or_else(|| invalid("invalid NIED source detection stations"))?;
    let mut stations = Vec::with_capacity(rows.len());
    for row in rows {
        let r = row.as_array().filter(|r| r.len() == 6)
            .ok_or_else(|| invalid("invalid NIED source station fields"))?;
        let (Some(code), Some(pref), Some(level), Some(shindo), Some(state), Some(reason)) =
            (r[0].as_str(),r[1].as_str(),r[2].as_i64(),r[3].as_i64(),r[4].as_i64(),r[5].as_str())
        else { return Err(invalid("invalid NIED source station values")); };
        stations.push(json!({"code":code,"pref":pref,"level":level,"shindo":shindo,"state":state,"reason":reason}));
    }
    // Build the full row before committing it to the only logger.
    serde_json::to_vec(&json!({"type":"detection","stage":stage,"weak":weak,"detected":detected,
        "strong":strong,"max_shindo":max,"stations":stations})).map_err(io::Error::other)
}

#[no_mangle]
pub extern "C" fn rq_replay_detection_source_v1() -> u32 { 1 }


fn frame_record_from_source(data: &[u8]) -> io::Result<Vec<u8>> {
    let input: Value = serde_json::from_slice(data).map_err(|_| invalid("invalid NIED frame source"))?;
    let fields = input["source"].as_array().filter(|v| v.len() == 8)
        .ok_or_else(|| invalid("invalid NIED frame source fields"))?;
    let (Some(jst), Some(url), Some(success)) =
        (fields[0].as_str(), fields[1].as_str(), fields[2].as_bool())
    else { return Err(invalid("invalid NIED frame source identity")); };
    let [Some(width), Some(height), Some(count), Some(level)] = [3, 4, 5, 6].map(|i| fields[i].as_i64())
    else { return Err(invalid("invalid NIED frame source dimensions/counts")); };
    let mut record = json!({
        "type": "frame", "jst": jst, "gif_url": url, "success": success,
        "img_w": width, "img_h": height, "parsed_stations": count, "max_raw_level": level,
    });
    if !fields[7].is_null() {
        let stations = fields[7].as_object().filter(|rows| rows.values().all(|value| value.as_i64().is_some()))
            .ok_or_else(|| invalid("invalid NIED frame source stations"))?;
        record["station_levels"] = Value::Object(stations.clone());
    }
    serde_json::to_vec(&record).map_err(|_| invalid("cannot serialize NIED frame record"))
}

#[cfg(test)]
#[test]
fn frame_source_preserves_absent_empty_and_populated_station_levels() {
    let project = |station| {
        let fields = json!({"source": [
            "2026-08-02T01:07:15.000", "original.gif", false, 0, 0, 0, -1, station,
        ]});
        frame_record_from_source(&serde_json::to_vec(&fields).unwrap())
            .map(|bytes| serde_json::from_slice::<Value>(&bytes).unwrap())
    };
    let without = project(Value::Null).unwrap();
    assert!(without.get("station_levels").is_none());
    assert_eq!(without["type"], "frame");
    assert_eq!(without["max_raw_level"], -1);
    assert_eq!(project(json!({})).unwrap()["station_levels"], json!({}));
    assert_eq!(project(json!({"HKD091": 4})).unwrap()["station_levels"], json!({"HKD091": 4}));
    assert!(project(json!({"HKD091": "4"})).is_err());
}

/// Same writer and op=2 counter; only schema projection moved into the writer.
#[no_mangle]
pub extern "C" fn rq_replay_frame_source_v1() -> u32 {
    1
}

fn epicenter_record_from_source(data: &[u8]) -> io::Result<Vec<u8>> {
    use serde_json::value::RawValue;
    let input: HashMap<&str, &RawValue> = serde_json::from_slice(data)
        .map_err(|_| invalid("invalid NIED epicenter source"))?;
    let fields: Vec<&RawValue> = input.get("source")
        .and_then(|raw| serde_json::from_str(raw.get()).ok())
        .filter(|v: &Vec<_>| v.len() == 4)
        .ok_or_else(|| invalid("invalid NIED epicenter source fields"))?;
    let active_count = serde_json::from_str::<i64>(fields[3].get())
        .map_err(|_| invalid("invalid NIED epicenter supporting station count"))?;
    if !fields[..3].iter().all(|raw| {
        serde_json::from_str::<Value>(raw.get())
            .is_ok_and(|v| v.is_number() || v.is_null())
    }) {
        return Err(invalid("invalid NIED epicenter source coordinates or confidence"));
    }
    // Preserve the exact Dart-emitted numeric literals (including signed zero
    // and decimal round-trips), nulls and the original explicit field order.
    Ok(format!(
        r#"{{"type":"epicenter","lat":{},"lng":{},"confidence":{},"active_count":{}}}"#,
        fields[0].get(), fields[1].get(), fields[2].get(), active_count,
    ).into_bytes())
}

#[no_mangle]
pub extern "C" fn rq_replay_epicenter_source_v1() -> u32 {
    1
}

#[cfg(test)]
#[test]
fn epicenter_source_preserves_old_nulls_and_numeric_values() {
    let record = epicenter_record_from_source(
        br#"{"source":[null,-0.0,0.125,5]}"#,
    ).unwrap();
    assert_eq!(std::str::from_utf8(&record).unwrap(),
        r#"{"type":"epicenter","lat":null,"lng":-0.0,"confidence":0.125,"active_count":5}"#);
    assert!(epicenter_record_from_source(br#"{"source":[0.0,123.0,"0.2",0]}"#).is_err());
}

fn trigger_record_from_source(data: &[u8]) -> io::Result<Vec<u8>> {
    use serde_json::value::RawValue;
    let input: HashMap<&str, &RawValue> = serde_json::from_slice(data)
        .map_err(|_| invalid("invalid NIED source trigger"))?;
    let fields: Vec<&RawValue> = input.get("source")
        .and_then(|raw| serde_json::from_str(raw.get()).ok())
        .filter(|v: &Vec<_>| v.len() == 4)
        .ok_or_else(|| invalid("invalid NIED source trigger fields"))?;
    if !serde_json::from_str::<Value>(fields[0].get()).is_ok_and(|v| v.is_null() || v.is_string())
        || !fields[1..3].iter().all(|raw|
            serde_json::from_str::<Value>(raw.get()).is_ok_and(|v| v.is_string()))
        || !serde_json::from_str::<Value>(fields[3].get()).is_ok_and(|v| v.is_object()) {
        return Err(invalid("invalid NIED source trigger identity or metadata"));
    }
    // Preserve original escaped strings and nested metadata decimal spellings
    // and order, as well as the ordinary logger's explicit envelope order.
    Ok(format!(
        r#"{{"type":"source_trigger","event_id":{},"observed_at":{},"stage":{},"metadata":{}}}"#,
        fields[0].get(), fields[1].get(), fields[2].get(), fields[3].get(),
    ).into_bytes())
}

/// The host retains lifecycle/UI notification and submits to the same writer.
#[no_mangle]
pub extern "C" fn rq_replay_source_trigger_policy_v1(flags: u32) -> u32 {
    if flags & 1 == 0 { 0 } else if flags & 2 != 0 { 1 } else { 2 }
}

#[cfg(test)]
#[test]
fn source_trigger_projection_keeps_wire_and_auto_recording_gate() {
    assert_eq!((0..4).map(|flags| rq_replay_source_trigger_policy_v1(flags)).collect::<Vec<_>>(),
        [0, 2, 0, 1]);
    let json = trigger_record_from_source(
        br#"{"source":[null,"clock","weak",{"z":-0.0,"a":{"x":2.000001}}]}"#,
    ).unwrap();
    assert_eq!(std::str::from_utf8(&json).unwrap(),
        r#"{"type":"source_trigger","event_id":null,"observed_at":"clock","stage":"weak","metadata":{"z":-0.0,"a":{"x":2.000001}}}"#);
    assert!(trigger_record_from_source(br#"{"source":[0,"clock","weak",{}]}"#).is_err());
    assert!(trigger_record_from_source(br#"{"source":["test","clock","weak",[]]}"#).is_err());
}

fn civil_stamp(value: &Value, session: bool) -> io::Result<String> {
    let fields = value.as_array().filter(|row| row.len() == 6)
        .ok_or_else(|| invalid("invalid replay civil-stamp fields"))?;
    let [Some(year), Some(month), Some(day), Some(hour), Some(minute), Some(second)] =
        [0, 1, 2, 3, 4, 5].map(|i| fields[i].as_i64())
    else { return Err(invalid("noninteger replay civil-stamp field")); };
    if !(1..=12).contains(&month) || !(1..=31).contains(&day) || !(0..=23).contains(&hour)
        || !(0..=59).contains(&minute) || !(0..=59).contains(&second) {
        return Err(invalid("invalid replay civil-stamp ranges"));
    }
    // Dart used text padLeft(4, '0'), not sign-aware numeric formatting.
    let year = year.to_string();
    let pad = "0".repeat(4usize.saturating_sub(year.len()));
    let separator = if session { "_" } else { "" };
    Ok(format!("{pad}{year}{month:02}{day:02}{separator}{hour:02}{minute:02}{second:02}"))
}

#[no_mangle]
pub extern "C" fn rq_replay_civil_names_v1() -> u32 {
    1
}

#[cfg(test)]
#[test]
fn archive_civil_stamp_preserves_legacy_filename_text() {
    assert_eq!(civil_stamp(&json!([2026, 8, 2, 1, 7, 5]), true).unwrap(), "20260802_010705");
    assert_eq!(civil_stamp(&json!([2026, 8, 2, 1, 7, 5]), false).unwrap(), "20260802010705");
    assert_eq!(civil_stamp(&json!([-1, 1, 1, 0, 0, 0]), false).unwrap(), "00-10101000000");
    assert!(civil_stamp(&json!([2026, 99, 1, 0, 0, 0]), true).is_err());
}

fn percent_decode(s: &str) -> String {
    let b = s.as_bytes();
    let mut result = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'%' && i + 2 < b.len() {
            if let Some(v) = std::str::from_utf8(&b[i + 1..i + 3])
                .ok()
                .and_then(|s| u8::from_str_radix(s, 16).ok())
            {
                result.push(v);
                i += 3;
                continue;
            }
        }
        result.push(b[i]);
        i += 1;
    }
    String::from_utf8(result).unwrap_or_else(|_| s.into())
}
#[no_mangle]
pub extern "C" fn rq_replay_open(port: i64, post: Post) -> u64 {
    let id = NEXT.fetch_add(1, Ordering::Relaxed);
    let (sender, receiver) = mpsc::channel();
    let session = Arc::new(Session {
        sender,
        notices: Mutex::new(VecDeque::new()),
        port,
        post,
        queued: AtomicUsize::new(0),
        peak: AtomicUsize::new(0),
    });
    let target = session.clone();
    if thread::Builder::new()
        .name("rq-replay-archive".into())
        .stack_size(256 * 1024)
        .spawn(move || {
            WORKERS.fetch_add(1, Ordering::Relaxed);
            let mut state = State::new(id);
            while let Ok(command) = receiver.recv() {
                match command {
                    Command::Apply {
                        op,
                        json,
                        blob,
                        serial,
                    } => {
                        let length = json.len() + blob.len();
                        let result = state.apply(op, json, blob);
                        target.queued.fetch_sub(length, Ordering::Relaxed);
                        match result {
                            Ok(notify) => {
                                state.error = None;
                                if notify || serial != 0 {
                                    target.notify(serial, state.status(&target));
                                }
                            }
                            Err(e) => {
                                state.error = Some(e.to_string());
                                target.notify(serial, state.status(&target));
                            }
                        }
                    }
                    Command::Query { records, reply } => {
                        let bytes = if records {
                            state
                                .records
                                .as_mut()
                                .map_or_else(|| Ok(b"[]".to_vec()), Journal::records)
                                .unwrap_or_else(|e| {
                                    serde_json::to_vec(
                                        &json!({"error":e.to_string(),"records_unavailable":true}),
                                    )
                                    .unwrap()
                                })
                        } else {
                            state.status(&target)
                        };
                        let _ = reply.send(bytes);
                    }
                    #[cfg(all(windows, debug_assertions))]
                    Command::NiedArchiveTicket(reply) => {
                        let _ = reply.send(state.nied_archive_ticket());
                    }
                    #[cfg(all(windows, debug_assertions))]
                    Command::NiedDetectionCommit {
                        generation, source_epoch, sequence, records, bytes, reply, wake,
                    } => {
                        let result = state.append_nied_coordinated(generation, source_epoch, sequence, records);
                        target.queued.fetch_sub(bytes, Ordering::Relaxed);
                        if state.error.is_some() {
                            target.notify(0, state.status(&target));
                        }
                        let _ = reply.send(result.map_err(|e| e.to_string()));
                        if let Some(wake) = wake { wake(); }
                    }
                    #[cfg(all(windows, debug_assertions))]
                    Command::NiedDetection { generation, record } => {
                        let length = record.len();
                        let result = state.append_nied_detection(generation, record);
                        target.queued.fetch_sub(length, Ordering::Relaxed);
                        match result {
                            Ok(true) => target.notify(0, state.status(&target)),
                            Ok(false) => {}
                            Err(e) => {
                                state.error = Some(e.to_string());
                                target.notify(0, state.status(&target));
                            }
                        }
                    }
                    Command::Barrier(reply) => {
                        let _ = reply.send(());
                    }
                    Command::Shutdown => {
                        let _ = state.save();
                        break;
                    }
                }
            }
            WORKERS.fetch_sub(1, Ordering::Relaxed);
        })
        .is_err()
    {
        return 0;
    }
    owners().lock().unwrap().insert(id, session);
    id
}
#[no_mangle]
pub unsafe extern "C" fn rq_replay_send(
    id: u64,
    op: u32,
    json: *const u8,
    length: usize,
    blob: *const u8,
    blob_length: usize,
    serial: u64,
) -> u32 {
    if (length != 0 && json.is_null())
        || (blob_length != 0 && blob.is_null())
        || length > 64 * 1024 * 1024
        || blob_length > 64 * 1024 * 1024
    {
        return 1;
    }
    let Some(session) = owner(id) else {
        return 2;
    };
    let json = if length == 0 {
        vec![]
    } else {
        unsafe { std::slice::from_raw_parts(json, length) }.to_vec()
    };
    let blob = if blob_length == 0 {
        vec![]
    } else {
        unsafe { std::slice::from_raw_parts(blob, blob_length) }.to_vec()
    };
    let size = json.len() + blob.len();
    let queued = session.queued.fetch_add(size, Ordering::Relaxed) + size;
    session.peak.fetch_max(queued, Ordering::Relaxed);
    if session
        .sender
        .send(Command::Apply {
            op,
            json,
            blob,
            serial,
        })
        .is_err()
    {
        session.queued.fetch_sub(size, Ordering::Relaxed);
        return 2;
    }
    0
}
#[cfg(all(windows, debug_assertions))]
fn query_nied_archive_ticket(session: &Session) -> u64 {
    let (tx, rx) = mpsc::channel();
    if session.sender.send(Command::NiedArchiveTicket(tx)).is_err() {
        return 0;
    }
    rx.recv().unwrap_or(0)
}

#[cfg(all(windows, debug_assertions))]
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum NiedArchiveCommit {
    Committed,
    AlreadyCommitted,
    Stale,
}

/// A borrow of the existing replay worker. No allocator, start or stop here;
/// the ordinary logger remains the only caller that creates an archive.
#[cfg(all(windows, debug_assertions))]
pub(crate) struct NiedArchiveProducer {
    session: Arc<Session>,
    generation: u64,
}

#[cfg(all(windows, debug_assertions))]
impl NiedArchiveProducer {
    pub(crate) fn bind(id: u64, generation: u64) -> Option<Self> {
        let session = owner(id)?;
        if generation == 0 || query_nied_archive_ticket(&session) != generation {
            return None;
        }
        Some(Self { session, generation })
    }

    /// Non-blocking ticket binding; apply validates the exact lease on the
    /// original Logger worker before attempting to write anything.
    pub(crate) fn from_ticket(id: u64, generation: u64) -> Option<Self> {
        if generation == 0 { return None; }
        Some(Self { session: owner(id)?, generation })
    }

    /// A single acquired Logger lease receives one ordered transaction at a
    /// time. Receipt means the existing Logger completed save; not fsync of
    /// the published JSON, and not portable to a new Logger process/session.
    pub(crate) fn commit_type3(
        &self, source_epoch: u64, sequence: u64, values: &[Value],
    ) -> Result<mpsc::Receiver<Result<NiedArchiveCommit, String>>, &'static str> {
        self.commit_type3_notify(source_epoch, sequence, values, None)
    }

    pub(crate) fn commit_type3_notify(
        &self, source_epoch: u64, sequence: u64, values: &[Value],
        wake: Option<Arc<dyn Fn() + Send + Sync>>,
    ) -> Result<mpsc::Receiver<Result<NiedArchiveCommit, String>>, &'static str> {
        if source_epoch == 0 || sequence == 0 || values.len() > 128 {
            return Err("invalid coordinated NIED keys or batch");
        }
        let mut records = Vec::with_capacity(values.len());
        let mut bytes = 0usize;
        for value in values {
            if value["type"] != "detection" { return Err("invalid coordinated NIED record type"); }
            let record = serde_json::to_vec(value).map_err(|_| "invalid coordinated NIED record")?;
            bytes += record.len();
            if bytes > 4 * 1024 * 1024 { return Err("coordinated NIED batch too large"); }
            records.push(record);
        }
        let (reply, completion) = mpsc::sync_channel(1);
        let n = self.session.queued.fetch_add(bytes, Ordering::Relaxed) + bytes;
        self.session.peak.fetch_max(n, Ordering::Relaxed);
        if self.session.sender.send(Command::NiedDetectionCommit {
            generation: self.generation, source_epoch, sequence, records, bytes, reply, wake,
        }).is_err() {
            self.session.queued.fetch_sub(bytes, Ordering::Relaxed);
            return Err("coordinated NIED writer disconnected");
        }
        Ok(completion)
    }

    pub(crate) fn append_type3(&self, value: &Value) -> bool {
        if value["type"] != "detection" {
            return false;
        }
        let Ok(record) = serde_json::to_vec(value) else { return false; };
        let size = record.len();
        if size > 64 * 1024 * 1024 {
            return false;
        }
        let n = self.session.queued.fetch_add(size, Ordering::Relaxed) + size;
        self.session.peak.fetch_max(n, Ordering::Relaxed);
        if self.session.sender.send(Command::NiedDetection {
            generation: self.generation, record,
        }).is_err() {
            self.session.queued.fetch_sub(size, Ordering::Relaxed);
            return false;
        }
        true
    }
}

#[no_mangle]
pub unsafe extern "C" fn rq_replay_query(
    id: u64,
    records: u32,
    length: *mut usize,
    allocation: *mut *mut c_void,
) -> *const u8 {
    if length.is_null() || allocation.is_null() {
        return ptr::null();
    }
    let Some(session) = owner(id) else {
        return ptr::null();
    };
    fn ordinary_query(session: &Session, records: u32) -> Option<Vec<u8>> {
        let (tx, rx) = mpsc::channel();
        session.sender.send(Command::Query { records: records != 0, reply: tx }).ok()?;
        rx.recv().ok()
    }
    #[cfg(all(windows, debug_assertions))]
    let bytes = if records == 2 {
        let generation = query_nied_archive_ticket(&session);
        serde_json::to_vec(&json!(generation)).ok()
    } else {
        ordinary_query(&session, records)
    };
    #[cfg(not(all(windows, debug_assertions)))]
    let bytes = ordinary_query(&session, records);
    let Some(bytes) = bytes else { return ptr::null(); };
    let bytes = Box::new(bytes);
    let p = bytes.as_ptr();
    unsafe {
        *length = bytes.len();
        *allocation = Box::into_raw(bytes).cast();
    }
    p
}
#[no_mangle]
pub unsafe extern "C" fn rq_replay_take(
    id: u64,
    length: *mut usize,
    serial: *mut u64,
    allocation: *mut *mut c_void,
) -> *const u8 {
    if length.is_null() || serial.is_null() || allocation.is_null() {
        return ptr::null();
    }
    let Some(session) = owner(id) else {
        return ptr::null();
    };
    let Some(notice) = session.notices.lock().unwrap().pop_front() else {
        return ptr::null();
    };
    let bytes = Box::new(notice.bytes);
    let p = bytes.as_ptr();
    unsafe {
        *length = bytes.len();
        *serial = notice.serial;
        *allocation = Box::into_raw(bytes).cast();
    }
    p
}
#[no_mangle]
pub unsafe extern "C" fn rq_replay_free(allocation: *mut c_void) {
    if !allocation.is_null() {
        drop(unsafe { Box::from_raw(allocation as *mut Vec<u8>) });
    }
}
#[no_mangle]
pub extern "C" fn rq_replay_barrier(id: u64) {
    if let Some(s) = owner(id) {
        let (tx, rx) = mpsc::channel();
        let _ = s.sender.send(Command::Barrier(tx));
        let _ = rx.recv();
    }
}
#[no_mangle]
pub extern "C" fn rq_replay_release(id: u64) {
    let mut owners = owners().lock().unwrap();
    if let Some(session) = owners.remove(&id) {
        let _ = session.sender.send(Command::Shutdown);
    }
    if owners.is_empty() {
        owners.shrink_to_fit();
    }
}
#[no_mangle]
pub extern "C" fn rq_replay_finalizer(id: *mut c_void) {
    rq_replay_release(id as u64);
}
#[no_mangle]
pub extern "C" fn rq_replay_workers() -> usize {
    WORKERS.load(Ordering::Relaxed)
}

#[cfg(all(test, windows, debug_assertions))]
mod nied_archive_tests {
    use super::*;

    unsafe extern "C" fn ignore(_: i64, _: *mut DartObject) -> bool { true }

    fn command(id: u64, op: u32, value: Value) {
        let json = serde_json::to_vec(&value).unwrap();
        assert_eq!(unsafe {
            rq_replay_send(id, op, json.as_ptr(), json.len(), ptr::null(), 0, 0)
        }, 0);
    }

    fn read(id: u64) -> Value {
        let (mut n, mut allocation) = (0, ptr::null_mut());
        let p = unsafe { rq_replay_query(id, 1, &mut n, &mut allocation) };
        assert!(!p.is_null());
        let value = serde_json::from_slice(unsafe { std::slice::from_raw_parts(p, n) }).unwrap();
        unsafe { rq_replay_free(allocation); }
        value
    }

    #[test]
    fn nied_archive_generation_drops_stale_producer_records_without_opening_writer() {
        let temp = std::env::temp_dir().join(format!(
            "rq_nied_writer_epoch_{}_{}", std::process::id(), number()
        ));
        fs::create_dir(&temp).unwrap();
        let id = rq_replay_open(0, ignore);
        assert_ne!(id, 0);
        let session = owner(id).unwrap();
        assert_eq!(query_nied_archive_ticket(&session), 0);
        let start = |stamp| command(id, 1, json!({
            "session_start":"2026-06-10T18:01:20.000", "stamp": stamp,
            "out_dir":temp, "write_to_disk":true,
        }));
        let record = |seq| json!({"type":"detection","seq":seq});
        start("20260610_180120");
        let a = query_nied_archive_ticket(&session);
        assert!(a > 0);
        let p = NiedArchiveProducer::bind(id, a).unwrap();
        assert!(Arc::ptr_eq(&session, &p.session));
        assert!(p.append_type3(&record(1)));
        command(id, 2, json!({"type":"frame","seq":2}));
        command(id, 7, Value::Null);
        assert_eq!(query_nied_archive_ticket(&session), 0);
        assert!(p.append_type3(&record(3)));
        assert_eq!(read(id), json!([record(1), {"type":"frame","seq":2}]));
        start("20260610_180121");
        let b = query_nied_archive_ticket(&session);
        assert!(b > a);
        assert!(NiedArchiveProducer::bind(id, a).is_none());
        let q = NiedArchiveProducer::bind(id, b).unwrap();
        assert!(Arc::ptr_eq(&session, &q.session));
        // A delayed old command arriving after the new recording is enabled
        // is accepted by the mailbox but cannot enter that new journal.
        assert!(p.append_type3(&record(4)));
        assert!(q.append_type3(&record(5)));
        command(id, 7, Value::Null);
        assert_eq!(read(id), json!([record(5)]));
        assert_eq!(query_nied_archive_ticket(&session), 0);
        rq_replay_release(id);
        assert!(temp.join("nied_replay_20260610_180120.json").is_file());
        assert!(temp.join("nied_replay_20260610_180121.json").is_file());
    }

    #[test]
    fn nied_archive_ticket_rejects_general_archive_destination() {
        let mut state = State::new(1);
        state.enabled = true;
        state.disk = true;
        state.nied_archive_generation = 1;
        state.nied_archive_open = true;
        state.out = std::env::current_dir().unwrap();
        assert_eq!(state.nied_archive_ticket(), 0);
        state.out = std::env::temp_dir();
        assert_eq!(state.nied_archive_ticket(), 0);
        assert!(!state.nied_archive_bound);
    }
}
