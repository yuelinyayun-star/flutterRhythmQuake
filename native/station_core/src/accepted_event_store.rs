//! Single native owner for accepted reports, their durable checkpoint, and
//! the one-time import of the old SharedPreferences string-list rows.
//!
//! A checkpoint publishes only after the new file has been synced. Readers
//! use the committed file, never the pending scratch file. This stores no
//! notification or presentation state.

use crate::accepted_event_buffer::{AcceptedEventBuffer, MAX_BYTES, MAX_ENTRIES};
use serde_json::Value;
use std::fs::{self, File, OpenOptions};
use std::io::{self, BufReader, BufWriter, Read, Write};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

#[path = "accepted_event_store/writer.rs"]
mod writer;
use writer::{Image, Writer};

const MAGIC: &[u8; 6] = b"RQAE\0\x01";
const STATE: &str = "accepted-events.rqae";
const PENDING: &str = "accepted-events.pending";
const LOCK: &str = "accepted-events.lock";

struct CheckpointPlan {
    merge_us: i64,
    retry: Duration,
    due: Option<i64>,
    writer: Option<Writer>,
}

pub(crate) struct AcceptedEventStore {
    root: PathBuf,
    buffer: AcceptedEventBuffer,
    legacy_imported: bool,
    dirty: bool,
    revision: u64,
    checkpoint: Option<CheckpointPlan>,
    _lock: File,
}

impl AcceptedEventStore {
    /// Open against a trusted app-owned directory; a second writer is refused.
    /// Corrupt committed state is an error, not a cue to replace it.
    pub(crate) fn open(root: &Path, now_ms: i64) -> io::Result<Self> {
        fs::create_dir_all(root)?;
        let lock = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(root.join(LOCK))?;
        lock.try_lock().map_err(io::Error::from)?;
        let (legacy_imported, rows) = match File::open(root.join(STATE)) {
            Ok(file) => read_checkpoint(BufReader::new(file))?,
            Err(error) if error.kind() == io::ErrorKind::NotFound => (false, Vec::new()),
            Err(error) => return Err(error),
        };
        Ok(Self {
            root: root.to_path_buf(),
            buffer: AcceptedEventBuffer::restore(rows, now_ms),
            legacy_imported,
            dirty: false,
            revision: 0,
            checkpoint: None,
            _lock: lock,
        })
    }

    /// Call after reading the authoritative legacy list, even when empty.
    /// Do not call if the platform could not read the old storage.
    /// An atomic checkpoint has both the rows and the marker, or neither.
    pub(crate) fn import_legacy_once(
        &mut self,
        rows: impl IntoIterator<Item = String>,
        now_ms: i64,
    ) -> io::Result<bool> {
        if self.legacy_imported {
            self.flush()?;
            return Ok(false);
        }
        // Imported rows precede any rows already accepted by Rust. Preserve
        // duplicates and arrival order; do not guess identity from the body.
        let merged = AcceptedEventBuffer::restore(
            rows.into_iter()
                .chain(self.buffer.checkpoint_rows().map(str::to_owned)),
            now_ms,
        );
        self.prepare_sync();
        write_checkpoint(&self.root, merged.checkpoint_rows(), true)?;
        self.buffer = merged;
        self.legacy_imported = true;
        self.revision = self.revision.wrapping_add(1);
        self.dirty = true;
        self.finish_sync()?;
        Ok(true)
    }

    /// Enqueue after actual admission, with no filesystem I/O.
    pub(crate) fn record(
        &mut self,
        event: &Value,
        now_ms: impl FnMut() -> i64,
    ) -> Result<bool, serde_json::Error> {
        self.record_at(event, now_ms, 0)
    }

    pub(crate) fn record_at(
        &mut self,
        event: &Value,
        now_ms: impl FnMut() -> i64,
        monotonic_us: i64,
    ) -> Result<bool, serde_json::Error> {
        let added = self.buffer.add(event, now_ms)?;
        if added {
            self.revision = self.revision.wrapping_add(1);
            self.dirty = true;
            if let Some(plan) = self.checkpoint.as_mut() {
                // An update does not push out the first unwritten report.
                plan.due
                    .get_or_insert(monotonic_us.saturating_add(plan.merge_us));
            }
        }
        Ok(added)
    }

    /// Install only on an explicitly configured native owner. The old Dart
    /// buffer had no fixed merge interval, so this is an opt-in policy.
    #[cfg(test)]
    pub(crate) fn enable_checkpointing(
        &mut self,
        monotonic_us: i64,
        merge_us: i64,
        retry: Duration,
    ) {
        assert!(merge_us >= 0 && !retry.is_zero() && retry <= Duration::from_secs(60));
        assert!(self.checkpoint.is_none());
        let due = self.dirty.then(|| monotonic_us.saturating_add(merge_us));
        self.checkpoint = Some(CheckpointPlan {
            merge_us,
            retry,
            due,
            writer: None,
        });
    }

    pub(crate) fn next_checkpoint(&self) -> Option<i64> {
        self.checkpoint.as_ref()?.due
    }

    /// Called from the event actor before handling more input. No disk work
    /// is done here, including fsync; existing accepted row bytes are shared.
    pub(crate) fn dispatch_checkpoint(&mut self, monotonic_us: i64) -> io::Result<()> {
        let Some(plan) = self
            .checkpoint
            .as_mut()
            .filter(|plan| plan.due.is_some_and(|due| due <= monotonic_us))
        else {
            return Ok(());
        };
        if plan.writer.is_none() {
            match Writer::start(&self.root, plan.retry) {
                Ok(worker) => plan.writer = Some(worker),
                Err(error) => {
                    plan.due =
                        Some(monotonic_us.saturating_add(plan.retry.as_micros().max(1) as i64));
                    return Err(error);
                }
            }
        }
        plan.writer.as_ref().unwrap().submit(Image {
            revision: self.revision,
            rows: self.buffer.shared_checkpoint_rows(),
            legacy_imported: self.legacy_imported,
        });
        plan.due = None;
        Ok(())
    }

    #[cfg(test)]
    pub(crate) fn checkpoint_failures(&self) -> u64 {
        self.checkpoint
            .as_ref()
            .and_then(|plan| plan.writer.as_ref())
            .map_or(0, Writer::failures)
    }

    /// Returns event objects only, in recorded order. Reading old reports
    /// cannot admit them again, schedule notifications, or append duplicates.
    pub(crate) fn snapshot(&mut self, now_ms: i64) -> impl Iterator<Item = &str> + '_ {
        self.buffer.snapshot(now_ms)
    }

    /// Explicit durable checkpoint. Use on graceful stop or a persistence
    /// worker, not on the notification hot path.
    pub(crate) fn flush(&mut self) -> io::Result<()> {
        self.prepare_sync();
        if self.dirty {
            write_checkpoint(
                &self.root,
                self.buffer.checkpoint_rows(),
                self.legacy_imported,
            )?;
            self.finish_sync()?;
        }
        Ok(())
    }

    fn prepare_sync(&mut self) {
        if let Some(plan) = self.checkpoint.as_mut() {
            // Stop any asynchronous write before synchronously replacing its
            // checkpoint. The owner keeps the latest full queue.
            if let Some(done) = plan.writer.take().and_then(Writer::finish) {
                if done == self.revision {
                    self.dirty = false;
                }
            }
            if self.dirty {
                plan.due.get_or_insert(0);
            } else {
                plan.due = None;
            }
        }
    }

    fn finish_sync(&mut self) -> io::Result<()> {
        if let Err(error) = sync_directory(&self.root) {
            if let Some(plan) = self.checkpoint.as_mut() {
                plan.due.get_or_insert(0);
            }
            return Err(error);
        }
        self.dirty = false;
        if let Some(plan) = self.checkpoint.as_mut() {
            plan.due = None;
        }
        Ok(())
    }
}

fn sync_directory(root: &Path) -> io::Result<()> {
    // On Unix sync the renamed directory entry as well as the file contents.
    // Windows tests cover process interruption, not hardware power loss.
    #[cfg(unix)]
    File::open(root)?.sync_all()?;
    #[cfg(not(unix))]
    let _ = root;
    Ok(())
}

pub(crate) fn wall_now_ms() -> i64 {
    match SystemTime::now().duration_since(UNIX_EPOCH) {
        Ok(duration) => i64::try_from(duration.as_millis()).unwrap_or(i64::MAX),
        Err(error) => -i64::try_from(error.duration().as_millis()).unwrap_or(i64::MAX),
    }
}

fn write_checkpoint<'a>(
    root: &Path,
    rows: impl ExactSizeIterator<Item = &'a str>,
    legacy_imported: bool,
) -> io::Result<()> {
    let temp = root.join(PENDING);
    let file = File::create(&temp)?;
    let mut out = BufWriter::new(file);
    out.write_all(MAGIC)?;
    out.write_all(&[u8::from(legacy_imported), rows.len() as u8])?;
    for row in rows {
        out.write_all(&(row.len() as u32).to_le_bytes())?;
        out.write_all(row.as_bytes())?;
    }
    out.flush()?;
    out.get_ref().sync_all()?;
    drop(out);
    fs::rename(temp, root.join(STATE))
}

fn invalid() -> io::Error {
    io::Error::new(
        io::ErrorKind::InvalidData,
        "invalid accepted-event checkpoint",
    )
}

fn read_checkpoint(mut input: impl Read) -> io::Result<(bool, Vec<String>)> {
    let mut magic = [0; MAGIC.len()];
    input.read_exact(&mut magic)?;
    if &magic != MAGIC {
        return Err(invalid());
    }
    let mut header = [0; 2];
    input.read_exact(&mut header)?;
    let imported = match header[0] {
        0 => false,
        1 => true,
        _ => return Err(invalid()),
    };
    let count = header[1] as usize;
    if count > MAX_ENTRIES {
        return Err(invalid());
    }
    let mut rows = Vec::with_capacity(count);
    let mut budget = MAX_BYTES;
    for _ in 0..count {
        let mut len = [0; 4];
        input.read_exact(&mut len)?;
        let len = u32::from_le_bytes(len) as usize;
        budget = budget.checked_sub(len).ok_or_else(invalid)?;
        let mut raw = vec![0; len];
        input.read_exact(&mut raw)?;
        rows.push(String::from_utf8(raw).map_err(|_| invalid())?);
    }
    if input.read(&mut [0; 1])? != 0 {
        return Err(invalid());
    }
    Ok((imported, rows))
}
