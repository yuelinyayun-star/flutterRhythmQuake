//! Isolated restartable publication journal; not a production NIED binding.
use sha2::{Digest, Sha256};
use std::{
    collections::BTreeMap,
    fs::{self, File, OpenOptions},
    io::{self, Read, Write},
    path::{Path, PathBuf},
};

const HEADER: u64 = 48;
type Entry = (PathBuf, u64);

pub(in crate::station_runtime) struct Journal {
    dir: PathBuf,
    _owner_lock: File,
    epoch: u64,
    quota: u64,
    bytes: u64,
    acked: u64,
    pending: BTreeMap<u64, Entry>,
    closed: bool,
}

fn failure(msg: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, msg)
}

fn atomic(dir: &Path, name: &str, bytes: &[u8]) -> io::Result<()> {
    let tmp = dir.join(format!("{name}.tmp"));
    let mut f = OpenOptions::new().create_new(true).write(true).open(&tmp)?;
    let result = (|| {
        f.write_all(bytes)?;
        f.sync_all()?;
        drop(f);
        fs::rename(&tmp, dir.join(name))
    })();
    if result.is_err() {
        let _ = fs::remove_file(tmp);
    }
    result
}

impl Journal {
    pub(in crate::station_runtime) fn open(
        root: &Path,
        epoch: u64,
        quota: u64,
    ) -> io::Result<Self> {
        // Experimental journal must not be able to access formal archives.
        let temp = fs::canonicalize(std::env::temp_dir())?;
        let root = fs::canonicalize(root)?;
        if epoch == 0 || root == temp || !root.starts_with(&temp) {
            return Err(failure(
                "NIED journal requires an isolated system-temp root and nonzero epoch",
            ));
        }
        let dir = root.join(format!("{epoch:016x}"));
        match fs::create_dir(&dir) {
            Ok(()) => (),
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => (),
            Err(e) => return Err(e),
        }
        if fs::canonicalize(&dir)? != dir {
            return Err(failure("NIED journal path redirected"));
        }
        let lock = OpenOptions::new()
            .create(true)
            .truncate(false)
            .read(true)
            .write(true)
            .open(dir.join("owner.lock"))?;
        lock.try_lock()
            .map_err(|_| failure("NIED journal already has an owner"))?;
        if dir.join("closed").exists() {
            return Err(failure("NIED journal epoch closed"));
        }
        let acked = match fs::read(dir.join("ack")) {
            Ok(v) => u64::from_le_bytes(v.try_into().map_err(|_| failure("bad NIED journal ACK"))?),
            Err(e) if e.kind() == io::ErrorKind::NotFound => 0,
            Err(e) => return Err(e),
        };
        let mut j = Self {
            dir,
            _owner_lock: lock,
            epoch,
            quota,
            bytes: 0,
            acked,
            pending: BTreeMap::new(),
            closed: false,
        };
        for item in fs::read_dir(&j.dir)? {
            let item = item?;
            let name = item.file_name();
            let name = name
                .to_str()
                .ok_or_else(|| failure("bad NIED journal filename"))?;
            if name == "ack" || name == "owner.lock" {
                continue;
            }
            if !item.file_type()?.is_file() {
                return Err(failure("NIED journal contains a non-file"));
            }
            if name.ends_with(".tmp") {
                // Interrupted, uncommitted append/ACK. Fail explicitly rather
                // than infer that the publication was never accepted.
                return Err(failure("interrupted NIED journal transaction"));
            }
            let seq = name
                .strip_suffix(".frame")
                .and_then(|s| s.parse::<u64>().ok())
                .ok_or_else(|| failure("unknown NIED journal entry"))?;
            let path = item.path();
            if seq <= acked {
                fs::remove_file(path)?;
                continue;
            }
            let n = item.metadata()?.len();
            j.bytes = j
                .bytes
                .checked_add(n)
                .ok_or_else(|| failure("NIED journal size overflow"))?;
            if j.bytes > quota || n < HEADER || j.pending.insert(seq, (path, n)).is_some() {
                return Err(failure(
                    "invalid size, duplicate slot or NIED journal quota exceeded",
                ));
            }
        }
        let mut expected = acked;
        for &seq in j.pending.keys() {
            expected = expected
                .checked_add(1)
                .ok_or_else(|| failure("NIED journal sequence exhausted"))?;
            if seq != expected {
                return Err(failure("NIED journal sequence gap"));
            }
        }
        Ok(j)
    }

    pub(in crate::station_runtime) fn enqueue(
        &mut self,
        epoch: u64,
        payload: &[u8],
    ) -> io::Result<u64> {
        if self.closed || epoch != self.epoch {
            return Err(failure("stale NIED publication epoch"));
        }
        let n = HEADER
            .checked_add(payload.len() as u64)
            .ok_or_else(|| failure("NIED publication size overflow"))?;
        if n > self.quota.saturating_sub(self.bytes) {
            return Err(io::Error::other("NIED journal quota exhausted"));
        }
        let seq = self
            .pending
            .last_key_value()
            .map_or(self.acked, |(&seq, _)| seq)
            .checked_add(1)
            .ok_or_else(|| failure("NIED journal sequence exhausted"))?;
        let name = format!("{seq:020}.frame");
        let mut data = Vec::with_capacity(n as usize);
        data.extend_from_slice(&epoch.to_le_bytes());
        data.extend_from_slice(&seq.to_le_bytes());
        data.extend_from_slice(&Sha256::digest(payload));
        data.extend_from_slice(payload);
        atomic(&self.dir, &name, &data)?;
        self.pending.insert(seq, (self.dir.join(name), n));
        self.bytes += n;
        Ok(seq)
    }

    pub(in crate::station_runtime) fn head(
        &self,
        epoch: u64,
    ) -> io::Result<Option<(u64, Vec<u8>)>> {
        if self.closed || epoch != self.epoch {
            return Err(failure("stale NIED consumer epoch"));
        }
        let Some((&seq, (path, n))) = self.pending.first_key_value() else {
            return Ok(None);
        };
        let mut f = File::open(path)?.take(n + 1);
        let mut bytes = Vec::new();
        f.read_to_end(&mut bytes)?;
        if bytes.len() as u64 != *n
            || bytes[..8] != epoch.to_le_bytes()
            || bytes[8..16] != seq.to_le_bytes()
            || bytes[16..48] != Sha256::digest(&bytes[48..])[..]
        {
            return Err(failure("corrupt NIED journal record"));
        }
        Ok(Some((seq, bytes.split_off(48))))
    }

    pub(in crate::station_runtime) fn ack(&mut self, epoch: u64, seq: u64) -> io::Result<()> {
        if self.closed || epoch != self.epoch {
            return Err(failure("stale NIED acknowledgement epoch"));
        }
        let Some((&head, _)) = self.pending.first_key_value() else {
            return Err(failure("empty NIED journal"));
        };
        if head != seq {
            return Err(failure("out-of-order NIED acknowledgement"));
        }
        atomic(&self.dir, "ack", &seq.to_le_bytes())?;
        let (path, n) = self.pending.remove(&seq).unwrap();
        self.acked = seq;
        self.bytes -= n;
        fs::remove_file(path)
    }

    pub(in crate::station_runtime) fn close(&mut self, epoch: u64) -> io::Result<()> {
        if self.closed || epoch != self.epoch {
            return Err(failure("stale NIED close epoch"));
        }
        // Require caller to explicitly drain or keep the epoch recoverable.
        if !self.pending.is_empty() {
            return Err(failure("NIED close has unacknowledged publications"));
        }
        atomic(&self.dir, "closed", &epoch.to_le_bytes())?;
        self.closed = true;
        Ok(())
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn quota_reopen_ack_and_epoch_fencing() {
        let root = std::env::temp_dir().join(format!(
            "rq_nied_journal_{}_{:?}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir(&root).unwrap();
        let a = b"old production observation and archive intents A";
        let b = b"old production observation and archive intents B";
        let quota = 2 * (HEADER + a.len() as u64);
        {
            let mut j = Journal::open(&root, 1, quota).unwrap();
            assert!(Journal::open(&root, 1, quota).is_err());
            assert_eq!(j.enqueue(1, a).unwrap(), 1);
            assert_eq!(j.enqueue(1, b).unwrap(), 2);
            assert!(j.enqueue(1, b).unwrap_err().to_string().contains("quota"));
            assert!(j.ack(1, 2).is_err());
            assert!(j.close(1).is_err());
        }
        {
            let mut j = Journal::open(&root, 1, quota).unwrap();
            assert_eq!(j.head(1).unwrap(), Some((1, a.to_vec())));
            assert!(j.ack(2, 1).is_err());
            j.ack(1, 1).unwrap();
            assert_eq!(j.enqueue(1, a).unwrap(), 3);
        }
        let mut j = Journal::open(&root, 1, quota).unwrap();
        assert_eq!(j.head(1).unwrap(), Some((2, b.to_vec())));
        j.ack(1, 2).unwrap();
        assert_eq!(j.head(1).unwrap(), Some((3, a.to_vec())));
        j.ack(1, 3).unwrap();
        j.close(1).unwrap();
        assert!(Journal::open(&root, 1, quota).is_err());
        let mut fresh = Journal::open(&root, 2, quota).unwrap();
        assert!(fresh.enqueue(1, b).is_err());
        assert!(fresh.ack(1, 1).is_err());
        assert_eq!(fresh.enqueue(2, a).unwrap(), 1);
        assert_eq!(fresh.head(2).unwrap(), Some((1, a.to_vec())));
        fs::write(
            fresh.dir.join("00000000000000000002.frame.tmp"),
            b"truncated",
        )
        .unwrap();
        assert!(Journal::open(&root, 2, quota).is_err());
        drop(fresh);
        drop(j);
        fs::remove_dir_all(root).unwrap();
    }
}
use std::{
    sync::mpsc::{self, Receiver, SyncSender, TrySendError},
    thread::{self, JoinHandle},
};

#[derive(Debug)]
pub(in crate::station_runtime) enum Operation {
    Append { epoch: u64, bytes: Box<[u8]> },
    Head { epoch: u64 },
    Ack { epoch: u64, sequence: u64 },
    Barrier { epoch: u64 },
    Stop { epoch: u64, seal: bool },
}

#[derive(Debug, PartialEq, Eq)]
pub(in crate::station_runtime) enum ResultValue {
    Sequence(u64),
    Head(Option<(u64, Vec<u8>)>),
    Applied,
}
type Completion = Receiver<io::Result<ResultValue>>;
type Task = (Operation, SyncSender<io::Result<ResultValue>>);

#[derive(Debug)]
pub(in crate::station_runtime) enum SubmitError {
    Full(Operation),
    Disconnected(Operation),
}

pub(in crate::station_runtime) struct Writer {
    epoch: u64,
    stopping: bool,
    tx: SyncSender<Task>,
    thread: Option<JoinHandle<()>>,
}

impl Writer {
    // Startup reports fs/open failures asynchronously. Producers must observe
    // this before admitting effects, but never wait for it on their actor.
    pub(in crate::station_runtime) fn start(
        root: PathBuf,
        epoch: u64,
        quota: u64,
        mailbox: usize,
    ) -> io::Result<(Self, Receiver<io::Result<()>>)> {
        Self::start_gated(root, epoch, quota, mailbox, false, || {}, || {})
    }

    fn start_gated(
        root: PathBuf,
        epoch: u64,
        quota: u64,
        mailbox: usize,
        fail_closed: bool,
        before_loop: impl FnOnce() + Send + 'static,
        wake: impl Fn() + Send + 'static,
    ) -> io::Result<(Self, Receiver<io::Result<()>>)> {
        if !(1..=64).contains(&mailbox) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "invalid NIED writer mailbox size",
            ));
        }
        let (tx, rx) = mpsc::sync_channel::<Task>(mailbox);
        let (ready, startup) = mpsc::sync_channel(1);
        let thread = thread::Builder::new()
            .name("nied-delivery-journal".into())
            .spawn(move || {
                let mut j = match Journal::open(&root, epoch, quota) {
                    Ok(j) => j,
                    Err(e) => {
                        let _ = ready.send(Err(e));
                        wake();
                        return;
                    }
                };
                if ready.send(Ok(())).is_err() {
                    return;
                }
                wake();
                before_loop();
                let mut append_failed = false;
                while let Ok((op, reply)) = rx.recv() {
                    let stop = matches!(op, Operation::Stop { epoch: e, .. } if e == epoch);
                    let result = match op {
                        Operation::Append {
                            epoch: requested,
                            bytes,
                        } => {
                            if requested == epoch && append_failed {
                                Err(failure("NIED journal append rejected after failed prefix"))
                            } else {
                                let result =
                                    j.enqueue(requested, &bytes).map(ResultValue::Sequence);
                                if fail_closed && requested == epoch && result.is_err() {
                                    append_failed = true;
                                }
                                result
                            }
                        }
                        Operation::Head { epoch } => j.head(epoch).map(ResultValue::Head),
                        Operation::Ack { epoch, sequence } => {
                            j.ack(epoch, sequence).map(|()| ResultValue::Applied)
                        }
                        Operation::Barrier { epoch: e } if e == epoch => Ok(ResultValue::Applied),
                        Operation::Stop {
                            epoch: e,
                            seal: false,
                        } if e == epoch => Ok(ResultValue::Applied),
                        Operation::Stop {
                            epoch: e,
                            seal: true,
                        } if e == epoch => j.close(e).map(|()| ResultValue::Applied),
                        _ => Err(failure("stale NIED worker epoch")),
                    };
                    if stop {
                        // Drop the OS lock before acknowledging shutdown. A
                        // receiver may reopen the same epoch immediately.
                        drop(j);
                        let _ = reply.send(result);
                        wake();
                        return;
                    }
                    let _ = reply.send(result);
                    wake();
                }
            })?;
        Ok((
            Self {
                epoch,
                stopping: false,
                tx,
                thread: Some(thread),
            },
            startup,
        ))
    }

    fn start_notifying(
        root: PathBuf,
        epoch: u64,
        quota: u64,
        mailbox: usize,
        wake: impl Fn() + Send + 'static,
    ) -> io::Result<(Self, Receiver<io::Result<()>>)> {
        Self::start_gated(root, epoch, quota, mailbox, true, || {}, wake)
    }

    // The actor cannot block on either I/O or a slow receiver. Returns the
    // original operation intact when mailbox admission has not happened.
    pub(in crate::station_runtime) fn submit(
        &mut self,
        op: Operation,
    ) -> Result<Completion, SubmitError> {
        if self.stopping {
            return Err(SubmitError::Disconnected(op));
        }
        let stop = matches!(op, Operation::Stop { epoch, .. } if epoch == self.epoch);
        let (reply, completion) = mpsc::sync_channel(1);
        self.tx.try_send((op, reply)).map_err(|e| match e {
            TrySendError::Full((op, _)) => SubmitError::Full(op),
            TrySendError::Disconnected((op, _)) => SubmitError::Disconnected(op),
        })?;
        self.stopping = stop;
        Ok(completion)
    }

    // NOT for the capture thread. Run only after a Stop completion or after
    // closing all handles. An ordinary Drop detaches; it never waits on disk.
    pub(in crate::station_runtime) fn join(mut self) -> io::Result<()> {
        drop(self.tx);
        self.thread
            .take()
            .unwrap()
            .join()
            .map_err(|_| io::Error::other("NIED journal writer panicked"))
    }
}
#[cfg(test)]
mod async_tests {
    use super::*;
    use std::time::Duration;
    #[test]
    fn nied_gif_async_writer_backpressure_and_epoch_stop_barrier() {
        let root = std::env::temp_dir().join(format!(
            "rq_nied_async_{}_{:?}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir(&root).unwrap();
        let a =
            include_bytes!("../../../test/fixtures/nied_recovery/20260610180120.lmoni.jma_s.gif");
        let b =
            include_bytes!("../../../test/fixtures/nied_recovery/20260610180121.lmoni.jma_s.gif");
        let quota = HEADER + a.len().max(b.len()) as u64;
        let (go, held) = mpsc::channel();
        let (mut writer, ready) = Writer::start_gated(
            root.clone(),
            11,
            quota,
            1,
            false,
            move || {
                held.recv().unwrap();
            },
            || {},
        )
        .unwrap();
        let wait = |c: Completion| c.recv_timeout(Duration::from_secs(6)).unwrap();
        ready.recv_timeout(Duration::from_secs(6)).unwrap().unwrap();
        let first = writer
            .submit(Operation::Append {
                epoch: 11,
                bytes: a.to_vec().into_boxed_slice(),
            })
            .unwrap();
        assert!(matches!(first.try_recv(), Err(mpsc::TryRecvError::Empty)));
        let dropped = writer
            .submit(Operation::Append {
                epoch: 11,
                bytes: b.to_vec().into_boxed_slice(),
            })
            .unwrap_err();
        let SubmitError::Full(retry) = dropped else {
            panic!("must return unsent payload")
        };
        assert!(matches!(&retry, Operation::Append {epoch: 11, bytes} if bytes.as_ref() == b));
        go.send(()).unwrap();
        assert_eq!(wait(first).unwrap(), ResultValue::Sequence(1));
        assert!(
            wait(writer.submit(retry).unwrap())
                .unwrap_err()
                .to_string()
                .contains("quota")
        );
        assert_eq!(
            wait(writer.submit(Operation::Head { epoch: 11 }).unwrap()).unwrap(),
            ResultValue::Head(Some((1, a.to_vec())))
        );
        assert!(
            wait(
                writer
                    .submit(Operation::Ack {
                        epoch: 12,
                        sequence: 1
                    })
                    .unwrap()
            )
            .is_err()
        );
        assert_eq!(
            wait(
                writer
                    .submit(Operation::Ack {
                        epoch: 11,
                        sequence: 1
                    })
                    .unwrap()
            )
            .unwrap(),
            ResultValue::Applied
        );
        assert_eq!(
            wait(
                writer
                    .submit(Operation::Append {
                        epoch: 11,
                        bytes: b.to_vec().into_boxed_slice()
                    })
                    .unwrap()
            )
            .unwrap(),
            ResultValue::Sequence(2)
        );
        assert_eq!(
            wait(writer.submit(Operation::Barrier { epoch: 11 }).unwrap()).unwrap(),
            ResultValue::Applied
        );
        let stop = writer
            .submit(Operation::Stop {
                epoch: 11,
                seal: false,
            })
            .unwrap();
        assert!(matches!(
            writer.submit(Operation::Head { epoch: 11 }),
            Err(SubmitError::Disconnected(Operation::Head { epoch: 11 }))
        ));
        assert_eq!(wait(stop).unwrap(), ResultValue::Applied);
        let (mut restored, ready) = Writer::start(root.clone(), 11, quota, 2).unwrap();
        ready.recv_timeout(Duration::from_secs(6)).unwrap().unwrap();
        writer.join().unwrap();
        assert_eq!(
            wait(restored.submit(Operation::Head { epoch: 11 }).unwrap()).unwrap(),
            ResultValue::Head(Some((2, b.to_vec())))
        );
        wait(
            restored
                .submit(Operation::Ack {
                    epoch: 11,
                    sequence: 2,
                })
                .unwrap(),
        )
        .unwrap();
        wait(
            restored
                .submit(Operation::Stop {
                    epoch: 11,
                    seal: true,
                })
                .unwrap(),
        )
        .unwrap();
        restored.join().unwrap();
        let (mut fresh, ready) = Writer::start(root.clone(), 12, quota, 2).unwrap();
        ready.recv_timeout(Duration::from_secs(6)).unwrap().unwrap();
        assert!(
            wait(
                fresh
                    .submit(Operation::Append {
                        epoch: 11,
                        bytes: b.to_vec().into_boxed_slice()
                    })
                    .unwrap()
            )
            .is_err()
        );
        assert_eq!(
            wait(fresh.submit(Operation::Head { epoch: 12 }).unwrap()).unwrap(),
            ResultValue::Head(None)
        );
        wait(
            fresh
                .submit(Operation::Stop {
                    epoch: 12,
                    seal: true,
                })
                .unwrap(),
        )
        .unwrap();
        fresh.join().unwrap();
        fs::remove_dir_all(root).unwrap();
    }
}
pub(in crate::station_runtime) struct Bridge {
    epoch: u64,
    writer: Writer,
    startup: Option<Receiver<io::Result<()>>>,
    appends: std::collections::VecDeque<Completion>,
    head_read: Option<Completion>,
    ack_write: Option<Completion>,
    stop_write: Option<Completion>,
    ready: Option<(u64, std::sync::Arc<Vec<u8>>, bool)>,
    committed: u64,
    acknowledged: u64,
    archive: Option<crate::replay_log::NiedArchiveProducer>,
    archive_pending: Option<(
        u64,
        serde_json::Value,
        Receiver<Result<crate::replay_log::NiedArchiveCommit, String>>,
    )>,
    wake: std::sync::Arc<dyn Fn() + Send + Sync>,
    pub(in crate::station_runtime) error: Option<String>,
}

impl Bridge {
    pub(in crate::station_runtime) fn open(
        root: PathBuf,
        epoch: u64,
        wake: impl Fn() + Send + Sync + 'static,
    ) -> io::Result<Self> {
        Self::open_archive(root, epoch, None, wake)
    }

    pub(in crate::station_runtime) fn open_archive(
        root: PathBuf,
        epoch: u64,
        archive: Option<crate::replay_log::NiedArchiveProducer>,
        wake: impl Fn() + Send + Sync + 'static,
    ) -> io::Result<Self> {
        let wake: std::sync::Arc<dyn Fn() + Send + Sync> = std::sync::Arc::new(wake);
        let notify = wake.clone();
        let (writer, startup) =
            Writer::start_notifying(root, epoch, 64 * 1024 * 1024, 64, move || notify())?;
        Ok(Self {
            epoch,
            writer,
            startup: Some(startup),
            appends: Default::default(),
            head_read: None,
            ack_write: None,
            stop_write: None,
            ready: None,
            committed: 0,
            acknowledged: 0,
            archive,
            archive_pending: None,
            wake,
            error: None,
        })
    }

    pub(in crate::station_runtime) fn append(&mut self, packed: &[u8]) {
        if self.error.is_some() {
            return;
        }
        if self.appends.len() >= 64 {
            self.error = Some("NIED journal append completion window full".into());
            return;
        }
        match self.writer.submit(Operation::Append {
            epoch: self.epoch,
            bytes: packed.into(),
        }) {
            Ok(c) => self.appends.push_back(c),
            Err(e) => {
                self.error = Some(
                    match e {
                        SubmitError::Full(_) => "NIED journal mailbox full",
                        SubmitError::Disconnected(_) => "NIED journal writer disconnected",
                    }
                    .into(),
                )
            }
        }
    }

    pub(in crate::station_runtime) fn take(&mut self) -> Option<std::sync::Arc<Vec<u8>>> {
        let (_, bytes, consumed) = self.ready.as_mut()?;
        *consumed = true;
        Some(bytes.clone())
    }

    pub(in crate::station_runtime) fn ack(&mut self, epoch: u64, sequence: u64) -> bool {
        if epoch != self.epoch
            || self.ack_write.is_some()
            || !self
                .ready
                .as_ref()
                .is_some_and(|(seq, _, taken)| *seq == sequence && *taken)
        {
            return false;
        }
        let Ok(done) = self.writer.submit(Operation::Ack { epoch, sequence }) else {
            return false;
        };
        self.ack_write = Some(done);
        true
    }

    /// Called only after the host has fenced the old source generation.
    /// No more delivery, but wait asynchronously for accepted archive
    /// effects and disk operations to settle before acknowledging stop.
    pub(in crate::station_runtime) fn poll_stop(&mut self) -> Option<Result<(), String>> {
        if let Some((seq, frame, receipt)) = self.archive_pending.take() {
            match receipt.try_recv() {
                Err(mpsc::TryRecvError::Empty) => {
                    self.archive_pending = Some((seq, frame, receipt));
                    return None;
                }
                Ok(Ok(
                    crate::replay_log::NiedArchiveCommit::Committed
                    | crate::replay_log::NiedArchiveCommit::AlreadyCommitted,
                )) => (),
                Ok(Err(error)) => {
                    self.error = Some(error);
                }
                _ => {
                    self.error = Some("NIED archive did not confirm before stop".into());
                }
            }
        }
        if let Some(stop) = &self.stop_write {
            return match stop.try_recv() {
                Err(mpsc::TryRecvError::Empty) => None,
                Ok(Ok(ResultValue::Applied)) => Some(self.error.take().map_or(Ok(()), Err)),
                Ok(Err(error)) => Some(Err(error.to_string())),
                _ => Some(Err("NIED journal lost stop completion".into())),
            };
        }
        match self.writer.submit(Operation::Stop {
            epoch: self.epoch,
            seal: false,
        }) {
            Ok(stop) => {
                self.stop_write = Some(stop);
                None
            }
            Err(SubmitError::Full(_)) => None,
            Err(SubmitError::Disconnected(_)) => {
                Some(Err("NIED journal disconnected while stopping".into()))
            }
        }
    }

    pub(in crate::station_runtime) fn drive(&mut self) -> bool {
        use mpsc::TryRecvError::{Disconnected, Empty};
        let mut changed = false;
        if let Some(startup) = &self.startup {
            match startup.try_recv() {
                Err(Empty) => return false,
                Ok(Ok(())) => (),
                Ok(Err(e)) => {
                    self.error = Some(e.to_string());
                    changed = true;
                }
                Err(Disconnected) => {
                    self.error = Some("NIED journal failed startup".into());
                    changed = true;
                }
            }
            self.startup = None;
        }
        while let Some(result) = self.appends.front() {
            match result.try_recv() {
                Err(Empty) => break,
                Ok(Ok(ResultValue::Sequence(n))) => self.committed = n,
                Ok(Err(e)) => {
                    self.error = Some(e.to_string());
                    changed = true;
                }
                _ => {
                    self.error = Some("NIED journal lost append completion".into());
                    changed = true;
                }
            }
            self.appends.pop_front();
        }
        if let Some(ack) = &self.ack_write {
            match ack.try_recv() {
                Err(Empty) => return changed,
                Ok(Ok(ResultValue::Applied)) => self.acknowledged = self.ready.take().unwrap().0,
                Ok(Err(e)) => {
                    self.error = Some(e.to_string());
                    changed = true;
                }
                _ => {
                    self.error = Some("NIED journal lost ACK completion".into());
                    changed = true;
                }
            }
            self.ack_write = None;
        }
        if let Some((seq, mut frame, receipt)) = self.archive_pending.take() {
            use crate::replay_log::NiedArchiveCommit::{AlreadyCommitted, Committed, Stale};
            match receipt.try_recv() {
                Err(Empty) => {
                    self.archive_pending = Some((seq, frame, receipt));
                    return changed;
                }
                Ok(Ok(Committed | AlreadyCommitted)) => {
                    if let Some(lab) = frame.get_mut("niedDetectionLab") {
                        let n = lab["archiveIntents"].as_array().map_or(0, Vec::len);
                        lab["niedArchiveQueued"] = serde_json::json!(n);
                    }
                    let packed = crate::station_json::pack_value(&frame);
                    self.ready = Some((seq, std::sync::Arc::new(packed), false));
                    changed = true;
                }
                Ok(Err(error)) => {
                    self.error = Some(error);
                    return true;
                }
                Ok(Ok(Stale)) | Err(Disconnected) => {
                    self.error =
                        Some("NIED archive lease changed before publication commit".into());
                    return true;
                }
            }
        }
        if let Some(q) = &self.head_read {
            match q.try_recv() {
                Err(Empty) => return changed,
                Ok(Ok(ResultValue::Head(Some((seq, buf))))) if seq == self.acknowledged + 1 => {
                    let Ok(mut frame) = crate::station_json::unpack_value(&buf, 0) else {
                        self.error = Some("NIED journal read invalid prepared format".into());
                        self.head_read = None;
                        return true;
                    };
                    frame["niedJournalSequence"] = serde_json::json!(seq);
                    frame["niedJournalEpoch"] = serde_json::json!(self.epoch);
                    if let Some(logger) = &self.archive {
                        let records = frame["niedDetectionLab"]["archiveIntents"]
                            .as_array()
                            .map_or(&[][..], Vec::as_slice);
                        match logger.commit_type3_notify(
                            self.epoch,
                            seq,
                            records,
                            Some(self.wake.clone()),
                        ) {
                            Ok(receipt) => {
                                self.archive_pending = Some((seq, frame, receipt));
                            }
                            Err(error) => {
                                self.error = Some(error.into());
                                changed = true;
                            }
                        }
                    } else {
                        let packed = crate::station_json::pack_value(&frame);
                        self.ready = Some((seq, std::sync::Arc::new(packed), false));
                        changed = true;
                    }
                }
                Ok(Err(e)) => {
                    self.error = Some(e.to_string());
                    changed = true;
                }
                _ => {
                    self.error = Some("NIED journal lost expected head".into());
                    changed = true;
                }
            }
            self.head_read = None;
        }
        if self.ready.is_none()
            && self.archive_pending.is_none()
            && self.error.is_none()
            && self.acknowledged < self.committed
        {
            match self.writer.submit(Operation::Head { epoch: self.epoch }) {
                Ok(q) => self.head_read = Some(q),
                Err(SubmitError::Full(_)) => (), // a queued completion will wake the actor
                Err(SubmitError::Disconnected(_)) => {
                    if self.error.is_none() {
                        self.error = Some("NIED journal disconnected before head read".into());
                        changed = true;
                    }
                }
            }
        }
        changed
    }
}
#[cfg(test)]
#[test]
fn nied_gif_bridge_writer_rejects_suffix_after_joint_intent_failure() {
    let root = std::env::temp_dir().join(format!(
        "rq_nied_async_fault_{}_{:?}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    fs::create_dir(&root).unwrap();
    let pair = |revision| {
        crate::station_json::pack_value(&serde_json::json!({
            "niedPublicationRevision": revision,
            "niedDetectionLab": {"archiveIntents": [revision], "notificationIntents": [revision]}
        }))
    };
    let first = pair(1);
    let second = pair(2);
    let quota = HEADER + first.len() as u64;
    let (mut writer, ready) = Writer::start_notifying(root.clone(), 90, quota, 8, || {}).unwrap();
    ready
        .recv_timeout(std::time::Duration::from_secs(6))
        .unwrap()
        .unwrap();
    let mut run = |op| {
        writer
            .submit(op)
            .unwrap()
            .recv_timeout(std::time::Duration::from_secs(6))
            .unwrap()
    };
    assert_eq!(
        run(Operation::Append {
            epoch: 90,
            bytes: first.clone().into_boxed_slice()
        })
        .unwrap(),
        ResultValue::Sequence(1)
    );
    assert!(
        run(Operation::Append {
            epoch: 90,
            bytes: second.clone().into_boxed_slice()
        })
        .unwrap_err()
        .to_string()
        .contains("quota")
    );
    assert_eq!(
        run(Operation::Head { epoch: 90 }).unwrap(),
        ResultValue::Head(Some((1, first)))
    );
    assert_eq!(
        run(Operation::Ack {
            epoch: 90,
            sequence: 1
        })
        .unwrap(),
        ResultValue::Applied
    );
    assert!(
        run(Operation::Append {
            epoch: 90,
            bytes: second.into_boxed_slice()
        })
        .unwrap_err()
        .to_string()
        .contains("failed prefix")
    );
    assert_eq!(
        run(Operation::Head { epoch: 90 }).unwrap(),
        ResultValue::Head(None)
    );
    assert_eq!(
        run(Operation::Stop {
            epoch: 90,
            seal: true
        })
        .unwrap(),
        ResultValue::Applied
    );
    writer.join().unwrap();
    fs::remove_dir_all(root).unwrap();
}
#[cfg(test)]
#[test]
fn nied_gif_async_journal_process_recovery() {
    use std::{
        process::{self, Command},
        time::{Duration, SystemTime, UNIX_EPOCH},
    };
    let key = "RQ_TEST_NIED_JOURNAL_PROCESS";
    let saved = "RQ_TEST_NIED_JOURNAL_ROOT";
    let a = include_bytes!("../../../test/fixtures/nied_recovery/20260610180120.lmoni.jma_s.gif");
    let b = include_bytes!("../../../test/fixtures/nied_recovery/20260610180121.lmoni.jma_s.gif");
    if let Some(mode) = std::env::var_os(key) {
        let root = PathBuf::from(std::env::var_os(saved).unwrap());
        let (mut writer, startup) = Writer::start(root, 38, 1024 * 1024, 4).unwrap();
        startup
            .recv_timeout(Duration::from_secs(6))
            .unwrap()
            .unwrap();
        let mut run = |op| {
            writer
                .submit(op)
                .unwrap()
                .recv_timeout(Duration::from_secs(6))
                .unwrap()
                .unwrap()
        };
        if mode == "produce" {
            assert_eq!(
                run(Operation::Append {
                    epoch: 38,
                    bytes: a.to_vec().into_boxed_slice()
                }),
                ResultValue::Sequence(1)
            );
            assert_eq!(
                run(Operation::Append {
                    epoch: 38,
                    bytes: b.to_vec().into_boxed_slice()
                }),
                ResultValue::Sequence(2)
            );
            assert_eq!(
                run(Operation::Ack {
                    epoch: 38,
                    sequence: 1
                }),
                ResultValue::Applied
            );
            // No destructor or Stop: emulate process disappearance only
            // after explicitly confirmed persistence (not hard power loss).
            process::exit(0);
        }
        assert_eq!(mode, "recover");
        assert_eq!(
            run(Operation::Head { epoch: 38 }),
            ResultValue::Head(Some((2, b.to_vec())))
        );
        assert_eq!(
            run(Operation::Ack {
                epoch: 38,
                sequence: 2
            }),
            ResultValue::Applied
        );
        assert_eq!(
            run(Operation::Stop {
                epoch: 38,
                seal: true
            }),
            ResultValue::Applied
        );
        writer.join().unwrap();
        return;
    }
    let root = std::env::temp_dir().join(format!(
        "rq_nied_subproc_{}_{:?}",
        process::id(),
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    fs::create_dir(&root).unwrap();
    let binary = std::env::current_exe().unwrap();
    let test = "station_runtime::nied_gif_owner_shadow::delivery_journal::nied_gif_async_journal_process_recovery";
    for mode in ["produce", "recover"] {
        let output = Command::new(&binary)
            .args(["--exact", test])
            .env(key, mode)
            .env(saved, &root)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "child {mode}: {}",
            String::from_utf8_lossy(&output.stdout)
        );
        let path = root.join(format!("{:016x}", 38));
        if mode == "produce" {
            assert!(path.join("00000000000000000002.frame").is_file());
            assert!(!path.join("00000000000000000001.frame").exists());
        } else {
            assert!(path.join("closed").is_file());
        }
    }
    fs::remove_dir_all(root).unwrap();
}
#[cfg(test)]
#[test]
#[ignore = "requires freshly captured local legacy NIED type-3 oracle"]
fn nied_gif_coordinate_real_replay_writer_and_async_publication() {
    use crate::replay_log::{
        DartObject, NiedArchiveCommit, NiedArchiveProducer, rq_replay_free, rq_replay_open,
        rq_replay_query, rq_replay_release, rq_replay_send,
    };
    use serde_json::{Value, json};
    use std::{
        ptr,
        time::{Duration, SystemTime, UNIX_EPOCH},
    };
    const WAIT: Duration = Duration::from_secs(6);
    unsafe extern "C" fn ignore(_: i64, _: *mut DartObject) -> bool {
        true
    }
    fn send(id: u64, op: u32, data: &Value) {
        let data = serde_json::to_vec(data).unwrap();
        assert_eq!(
            unsafe { rq_replay_send(id, op, data.as_ptr(), data.len(), ptr::null(), 0, 0) },
            0
        );
    }
    fn query(id: u64, field: u32) -> Value {
        let (mut n, mut allocation) = (0, ptr::null_mut());
        let p = unsafe { rq_replay_query(id, field, &mut n, &mut allocation) };
        assert!(!p.is_null());
        let value = serde_json::from_slice(unsafe { std::slice::from_raw_parts(p, n) }).unwrap();
        unsafe {
            rq_replay_free(allocation);
        }
        value
    }
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../tmp/rust_perf_baseline_20261216/nied_selection_shadow/detection_lab/old_overflow_type3_oracle.json");
    let expected: Vec<Value> = serde_json::from_slice(&fs::read(fixture).unwrap()).unwrap();
    assert_eq!(expected.len(), 16);
    let root = std::env::temp_dir().join(format!(
        "rq_nied_commit_{}_{:?}",
        std::process::id(),
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    fs::create_dir(&root).unwrap();
    let old_dir = root.join("original");
    let next_dir = root.join("coordinated");
    let queue_dir = root.join("queue");
    let fail_dir = root.join("fail");
    for dir in [&old_dir, &next_dir, &queue_dir, &fail_dir] {
        fs::create_dir(dir).unwrap();
    }
    let start = |owner, dir: &Path, stamp| {
        send(
            owner,
            1,
            &json!({
                "session_start":"2026-06-10T18:01:20.000", "stamp":stamp,"out_dir":dir,"write_to_disk":true,
            }),
        )
    };
    let archived = |dir: &Path, stamp| {
        let v: Value = serde_json::from_slice(
            &fs::read(dir.join(format!("nied_replay_{stamp}.json"))).unwrap(),
        )
        .unwrap();
        v["frames"].clone()
    };

    // ReplayLog's actual legacy op 3 independently produces the comparison.
    let old = rq_replay_open(0, ignore);
    start(old, &old_dir, "20260610_180120");
    for record in &expected {
        send(old, 3, record);
    }
    send(old, 7, &Value::Null);
    assert_eq!(query(old, 1), json!(expected));
    let baseline = archived(&old_dir, "20260610_180120");
    rq_replay_release(old);

    let owner = rq_replay_open(0, ignore);
    start(owner, &next_dir, "20260610_180121");
    let generation = query(owner, 2).as_u64().unwrap();
    let lease = NiedArchiveProducer::bind(owner, generation).unwrap();

    fn journal_command(w: &mut Writer, op: Operation) -> ResultValue {
        w.submit(op).unwrap().recv_timeout(WAIT).unwrap().unwrap()
    }
    let (mut source, ready) = Writer::start(queue_dir.clone(), 55, 4 * 1024 * 1024, 8).unwrap();
    ready.recv_timeout(WAIT).unwrap().unwrap();
    let first = json!({"archive":[expected[0]],"fakeNotice":1});
    journal_command(
        &mut source,
        Operation::Append {
            epoch: 55,
            bytes: serde_json::to_vec(&first).unwrap().into_boxed_slice(),
        },
    );
    journal_command(
        &mut source,
        Operation::Stop {
            epoch: 55,
            seal: false,
        },
    );
    source.join().unwrap();
    // Source exit before dispatch leaves the real Logger untouched.
    assert_eq!(query(owner, 1), json!([]));

    let (mut source, ready) = Writer::start(queue_dir.clone(), 55, 4 * 1024 * 1024, 8).unwrap();
    ready.recv_timeout(WAIT).unwrap().unwrap();
    let mut fake_sent = std::collections::BTreeSet::new();
    for (i, original) in expected.iter().enumerate() {
        let seq = i as u64 + 1;
        if i > 0 {
            let bytes =
                serde_json::to_vec(&json!({"archive":[original],"fakeNotice":seq})).unwrap();
            assert_eq!(
                journal_command(
                    &mut source,
                    Operation::Append {
                        epoch: 55,
                        bytes: bytes.into_boxed_slice()
                    }
                ),
                ResultValue::Sequence(seq)
            );
        }
        let ResultValue::Head(Some((head, payload))) =
            journal_command(&mut source, Operation::Head { epoch: 55 })
        else {
            panic!("empty journal");
        };
        assert_eq!(head, seq);
        let envelope: Value = serde_json::from_slice(&payload).unwrap();
        let records = envelope["archive"].as_array().unwrap();
        if i == 0 {
            // Lose actual ReplayLog receipt; mailbox order makes query a barrier.
            drop(lease.commit_type3(55, seq, records).unwrap());
            assert_eq!(query(owner, 1), json!([original]));
            assert_eq!(
                lease
                    .commit_type3(55, seq, records)
                    .unwrap()
                    .recv_timeout(WAIT)
                    .unwrap()
                    .unwrap(),
                NiedArchiveCommit::AlreadyCommitted
            );
            assert!(
                lease
                    .commit_type3(55, seq, &[expected[1].clone()])
                    .unwrap()
                    .recv_timeout(WAIT)
                    .unwrap()
                    .is_err()
            );
        } else {
            assert_eq!(
                lease
                    .commit_type3(55, seq, records)
                    .unwrap()
                    .recv_timeout(WAIT)
                    .unwrap()
                    .unwrap(),
                NiedArchiveCommit::Committed
            );
        }
        assert!(fake_sent.insert((55, envelope["fakeNotice"].as_u64().unwrap())));
        if i == 0 {
            // Simulate missing publication ACK after fake dispatch, then retry.
            assert_eq!(
                journal_command(&mut source, Operation::Head { epoch: 55 }),
                ResultValue::Head(Some((seq, payload)))
            );
            assert_eq!(
                lease
                    .commit_type3(55, seq, records)
                    .unwrap()
                    .recv_timeout(WAIT)
                    .unwrap()
                    .unwrap(),
                NiedArchiveCommit::AlreadyCommitted
            );
            assert!(!fake_sent.insert((55, seq)));
        }
        journal_command(
            &mut source,
            Operation::Ack {
                epoch: 55,
                sequence: seq,
            },
        );
    }
    assert_eq!(fake_sent.len(), 16);
    assert_eq!(archived(&next_dir, "20260610_180121"), baseline);
    journal_command(
        &mut source,
        Operation::Stop {
            epoch: 55,
            seal: true,
        },
    );
    source.join().unwrap();
    send(owner, 7, &Value::Null);
    start(owner, &next_dir, "20260610_180122");
    let new_generation = query(owner, 2).as_u64().unwrap();
    assert!(new_generation > generation);
    assert_eq!(
        lease
            .commit_type3(55, 17, &expected[..1])
            .unwrap()
            .recv_timeout(WAIT)
            .unwrap()
            .unwrap(),
        NiedArchiveCommit::Stale
    );
    assert_eq!(query(owner, 1), json!([]));

    // Real file-write rejection at the Logger sink, not a simulated mailbox error.
    send(owner, 7, &Value::Null);
    start(owner, &fail_dir, "20260610_180123");
    let failure_lease =
        NiedArchiveProducer::bind(owner, query(owner, 2).as_u64().unwrap()).unwrap();
    let locked = fail_dir.join("nied_replay_20260610_180123.json");
    fs::create_dir(&locked).unwrap(); // a file open at the exact sink path must fail
    let before = fake_sent.len();
    let (mut failed_source, ready) = Writer::start(queue_dir, 56, 4 * 1024 * 1024, 8).unwrap();
    ready.recv_timeout(WAIT).unwrap().unwrap();
    let bytes = serde_json::to_vec(&first).unwrap();
    journal_command(
        &mut failed_source,
        Operation::Append {
            epoch: 56,
            bytes: bytes.clone().into_boxed_slice(),
        },
    );
    assert!(
        failure_lease
            .commit_type3(56, 1, &expected[..1])
            .unwrap()
            .recv_timeout(WAIT)
            .unwrap()
            .is_err()
    );
    assert_eq!(fake_sent.len(), before);
    assert_eq!(
        journal_command(&mut failed_source, Operation::Head { epoch: 56 }),
        ResultValue::Head(Some((1, bytes)))
    );
    fs::remove_dir(locked).unwrap();
    assert!(
        failure_lease
            .commit_type3(56, 1, &expected[..1])
            .unwrap()
            .recv_timeout(WAIT)
            .unwrap()
            .is_err()
    );
    journal_command(
        &mut failed_source,
        Operation::Stop {
            epoch: 56,
            seal: false,
        },
    );
    failed_source.join().unwrap();
    // A normal user stop may salvage already appended prefix, but it cannot
    // authorize retry or signal the failed transaction as successful.
    send(owner, 7, &Value::Null);
    let _ = query(owner, 1);
    rq_replay_release(owner);
    fs::remove_dir_all(root).unwrap();
}
