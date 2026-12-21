use super::{sync_directory, write_checkpoint};
use std::{
    io,
    path::{Path, PathBuf},
    sync::{Arc, Condvar, Mutex},
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};

pub(super) struct Image {
    pub(super) revision: u64,
    pub(super) rows: Vec<Arc<String>>,
    pub(super) legacy_imported: bool,
}

#[derive(Default)]
struct Queue {
    // At most one pending image behind the write already in progress.
    // A newer complete image subsumes any failed/older image.
    pending: Option<Image>,
    stopped: bool,
    confirmed: Option<u64>,
    #[cfg(test)]
    failures: u64,
}

pub(super) struct Writer {
    shared: Arc<(Mutex<Queue>, Condvar)>,
    handle: Option<JoinHandle<()>>,
}

impl Writer {
    pub(super) fn start(root: &Path, retry: Duration) -> io::Result<Self> {
        let shared = Arc::new((Mutex::new(Queue::default()), Condvar::new()));
        let worker = shared.clone();
        let root = root.to_path_buf();
        let handle = thread::Builder::new()
            .name("rq-accepted-checkpoint".into())
            .stack_size(128 * 1024)
            .spawn(move || run(&worker, root, retry))?;
        Ok(Self {
            shared,
            handle: Some(handle),
        })
    }

    pub(super) fn submit(&self, snapshot: Image) {
        let (queue, wake) = &*self.shared;
        queue.lock().unwrap().pending = Some(snapshot);
        wake.notify_one();
    }

    /// Join any in-flight write and report the last fully durable image.
    pub(super) fn finish(mut self) -> Option<u64> {
        self.stop();
        self.shared.0.lock().unwrap().confirmed
    }

    fn stop(&mut self) {
        let (queue, wake) = &*self.shared;
        queue.lock().unwrap().stopped = true;
        wake.notify_one();
        if let Some(handle) = self.handle.take() {
            let _ = handle.join();
        }
    }

    #[cfg(test)]
    pub(super) fn failures(&self) -> u64 {
        self.shared.0.lock().unwrap().failures
    }
}

impl Drop for Writer {
    fn drop(&mut self) {
        self.stop();
        // Stop may discard a pending image: the store still owns every live
        // row and writes its newest checkpoint synchronously before shutdown.
    }
}

fn run(shared: &(Mutex<Queue>, Condvar), root: PathBuf, retry: Duration) {
    let (lock, wake) = shared;
    let mut retry_after: Option<Instant> = None;
    loop {
        let mut queue = lock.lock().unwrap();
        let image = loop {
            if queue.stopped {
                return;
            }
            if queue.pending.is_none() {
                queue = wake.wait(queue).unwrap();
                continue;
            }
            if let Some(wait) =
                retry_after.and_then(|due| due.checked_duration_since(Instant::now()))
            {
                if !wait.is_zero() {
                    queue = wake.wait_timeout(queue, wait).unwrap().0;
                    continue;
                }
            }
            break queue.pending.take().unwrap();
        };
        drop(queue);
        let result = write_checkpoint(
            &root,
            image.rows.iter().map(|row| row.as_str()),
            image.legacy_imported,
        )
        .and_then(|()| sync_directory(&root));
        match result {
            Ok(()) => {
                retry_after = None;
                lock.lock().unwrap().confirmed = Some(image.revision);
            }
            Err(error) => {
                retry_after = Instant::now().checked_add(retry);
                let mut queue = lock.lock().unwrap();
                queue.pending.get_or_insert(image);
                #[cfg(test)]
                {
                    queue.failures += 1;
                }
                drop(queue);
                eprintln!("[AcceptedEvents] checkpoint will retry: {error}");
            }
        }
    }
}
