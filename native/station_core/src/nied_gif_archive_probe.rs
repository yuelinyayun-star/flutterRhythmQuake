//! Real replay-log writer, confined to a new per-test temp directory.
use crate::replay_log as archive;
use serde_json::{json, Value};
use std::{
    ffi::c_void,
    fs,
    path::PathBuf,
    ptr,
    sync::atomic::{AtomicU64, Ordering},
};

const STAMP: &str = "20260610_180120";
static SEQUENCE: AtomicU64 = AtomicU64::new(0);
unsafe extern "C" fn discard_wake(_: i64, _: *mut archive::DartObject) -> bool {
    true
}

pub(super) struct Probe {
    id: u64,
    path: PathBuf,
}

impl Probe {
    pub(super) fn open() -> Option<Self> {
        let sandbox = std::env::temp_dir().canonicalize().ok()?;
        let path = sandbox.join(format!(
            "rq_nied_archive_only_{}_{}",
            std::process::id(),
            SEQUENCE.fetch_add(1, Ordering::Relaxed)
        ));
        fs::create_dir(&path).ok()?;
        let id = archive::rq_replay_open(0, discard_wake);
        (id != 0).then_some(Self { id, path })
    }
    pub(super) fn path(&self) -> &std::path::Path {
        &self.path
    }

    fn send(&self, op: u32, body: Value, blob: &[u8]) -> bool {
        let data = serde_json::to_vec(&body).unwrap();
        unsafe {
            archive::rq_replay_send(
                self.id,
                op,
                data.as_ptr(),
                data.len(),
                blob.as_ptr(),
                blob.len(),
                0,
            ) == 0
        }
    }

    fn jst(stamp: i64) -> String {
        super::super::iso(stamp + 9 * 3600 * 1000)
            .trim_end_matches('Z')
            .into()
    }
    pub(super) fn start(&self, stamp: i64) -> bool {
        self.send(
            1,
            json!({"session_start":Self::jst(stamp),"stamp":STAMP,
               "out_dir":self.path.to_string_lossy(),"write_to_disk":true}),
            &[],
        ) && self.checked()
    }
    pub(super) fn accepted(&self, stamp: i64, url: &str, bytes: &[u8]) {
        let jst = Self::jst(stamp);
        let basename = url.rsplit('/').next().unwrap_or("fallback.jma_s.gif");
        assert!(self.send(
            6,
            json!({"jst":jst,"url":url,"layer":"jma_s","fallback_name":basename}),
            bytes
        ));
        self.log(stamp, url, true);
    }
    pub(super) fn log(&self, stamp: i64, url: &str, success: bool) {
        // Exact fields of the old monitor's default logFetchParse arguments.
        assert!(self.send(
            2,
            json!({
                "type":"frame","jst":Self::jst(stamp),"gif_url":url,"success":success,
                "img_w":if success {352} else {0},
                "img_h":if success {400} else {0},
                "parsed_stations":0,"max_raw_level":-1,
            }),
            &[]
        ));
    }
    pub(super) fn save(&self) -> bool {
        self.send(8, Value::Null, &[]) && self.checked()
    }

    fn checked(&self) -> bool {
        archive::rq_replay_barrier(self.id);
        let (mut len, mut owner) = (0, ptr::null_mut());
        let data = unsafe { archive::rq_replay_query(self.id, 0, &mut len, &mut owner) };
        if data.is_null() {
            return false;
        }
        let result =
            serde_json::from_slice::<Value>(unsafe { std::slice::from_raw_parts(data, len) });
        unsafe {
            archive::rq_replay_free(owner);
        }
        result.is_ok_and(|value| value["error"].is_null())
    }
}
impl Drop for Probe {
    fn drop(&mut self) {
        let _ = self.send(7, Value::Null, &[]);
        archive::rq_replay_barrier(self.id);
        archive::rq_replay_release(self.id);
        // The unique, test-owned temp directory is retained as evidence.
    }
}
