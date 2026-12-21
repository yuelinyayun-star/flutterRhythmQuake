//! Ordered native actor. The Dart port carries prepared display/effect batches.
use crate::{station_json::pack_value, unified_event_state::Engine};
use serde_json::Value;
use std::{
    collections::VecDeque,
    ffi::c_void,
    ptr,
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc, Condvar, Mutex,
    },
    thread,
    time::{Duration, Instant},
};
static SESSIONS: AtomicU64 = AtomicU64::new(0);
static WORKERS: AtomicU64 = AtomicU64::new(0);
const INPUT_LIMIT: usize = 256;
const OUTPUT_LIMIT: usize = 128;
// Original recorded overload lost five critical messages. Reserve sixteen of
// the existing 256 positions, never reordering jobs or adding a second FIFO.
const EEW_RESERVE: usize = 16; // Protected from catalog traffic, not from other critical work.
const ORDINARY_LIMIT: usize = INPUT_LIMIT - EEW_RESERVE;
#[repr(C)]
struct DartObject {
    kind: i32,
    value: [i64; 5],
}
type Post = unsafe extern "C" fn(i64, *mut DartObject) -> bool;
struct State {
    engine: Engine,
    jobs: VecDeque<(Vec<u8>, i64)>,
    output: VecDeque<Vec<u8>>,
    // Only opt-in V2 submissions can own an item here; V1 keeps its exact ABI/return contract.
    held: VecDeque<(Vec<u8>, Instant)>,
    held_bytes: usize,
    recovered: u64,
    rejected_held: u64,
    silenced: u64,
    closed: bool,
    ready: bool,
    deferred: VecDeque<(Value, i64)>,
    commands: u64,
    processing_us: u64,
    max_command_us: u64,
    deadline_wakes: u64,
    input_peak: usize,
    output_peak: usize,
    reserve_rejected: u64,
    full_rejected: u64,
    critical_rejected: u64,
    cancellation_slot_uses: u64,
}
impl State {
    fn execute(&mut self, c: &Value, clock: i64) -> Value {
        let start = Instant::now();
        let result = self.engine.execute(c, clock);
        let elapsed = start.elapsed().as_micros() as u64;
        self.commands += 1;
        self.processing_us += elapsed;
        self.max_command_us = self.max_command_us.max(elapsed);
        result
    }
}
struct Shared {
    state: Mutex<State>,
    wake: Condvar,
    clock: WorkerClock,
    port: i64,
    post: Option<Post>,
    manual: bool,
}

pub(crate) struct WorkerClock {
    #[cfg(not(target_os = "android"))]
    start: Instant,
    #[cfg(target_os = "android")]
    start_us: i64,
}

impl WorkerClock {
    pub(crate) fn new() -> Self {
        Self {
            #[cfg(not(target_os = "android"))]
            start: Instant::now(),
            #[cfg(target_os = "android")]
            start_us: Self::boot_time_us(),
        }
    }

    #[cfg(not(target_os = "android"))]
    pub(crate) fn elapsed_us(&self) -> i64 {
        self.start.elapsed().as_micros() as i64
    }

    #[cfg(target_os = "android")]
    pub(crate) fn elapsed_us(&self) -> i64 {
        Self::boot_time_us() - self.start_us
    }

    #[cfg(target_os = "android")]
    fn boot_time_us() -> i64 {
        let mut time = std::mem::MaybeUninit::<libc::timespec>::uninit();
        // Unlike Instant on Android, CLOCK_BOOTTIME includes system suspend.
        // It is supported on every Android API level the app targets.
        let result = unsafe { libc::clock_gettime(libc::CLOCK_BOOTTIME, time.as_mut_ptr()) };
        assert_eq!(result, 0, "CLOCK_BOOTTIME is unavailable");
        let time = unsafe { time.assume_init() };
        time.tv_sec as i64 * 1_000_000 + time.tv_nsec as i64 / 1_000
    }
}

struct Owner {
    shared: Arc<Shared>,
    thread: Option<thread::JoinHandle<()>>,
    delivered: Vec<u8>,
}
fn notify(s: &Shared) {
    if let Some(post) = s.post {
        let mut o = DartObject {
            kind: 3,
            value: [1, 0, 0, 0, 0],
        };
        unsafe {
            post(s.port, &mut o);
        }
    }
}
fn push(s: &Shared, state: &mut State, value: Value) {
    let empty = state.output.is_empty();
    state.output.push_back(pack_value(&value));
    state.output_peak = state.output_peak.max(state.output.len());
    if empty {
        notify(s);
    }
}
fn run(s: Arc<Shared>) {
    WORKERS.fetch_add(1, Ordering::Relaxed);
    let mut state = s.state.lock().unwrap();
    loop {
        if state.closed {
            break;
        }
        if let Some(due) = state.engine.accepted_checkpoint_deadline() {
            let clock = s.clock.elapsed_us();
            if due <= clock {
                // Storage is independent of the UI/output queue: a due
                // checkpoint must not starve behind continuously arriving
                // reports or a full presentation queue.
                state.engine.dispatch_accepted_checkpoint(clock);
            }
        }
        if state.output.len() >= OUTPUT_LIMIT {
            if let Some(due) = state.engine.accepted_checkpoint_deadline() {
                let delay = Duration::from_micros((due - s.clock.elapsed_us()).max(1) as u64);
                state = s.wake.wait_timeout(state, delay).unwrap().0;
            } else {
                state = s.wake.wait(state).unwrap();
            }
            continue;
        }
        if state.ready {
            if let Some((command, clock)) = state.deferred.pop_front() {
                let response = state.execute(&command, clock);
                push(&s, &mut state, response);
                continue;
            }
        }
        if let Some((bytes, clock)) = state.jobs.pop_front() {
            let response = match serde_json::from_slice::<Value>(&bytes) {
                Ok(c) => {
                    let op = crate::unified_event_policy::s(&c, "op");
                    if !state.ready && matches!(op, "admit" | "replay" | "savedReplay") {
                        state.deferred.push_back((c, clock));
                        continue;
                    }
                    let response = state.execute(&c, clock);
                    if op == "ready" {
                        state.ready = true;
                    }
                    response
                }
                Err(e) => serde_json::json!({"error":e.to_string()}),
            };
            push(&s, &mut state, response);
            continue;
        }
        let clock = s.clock.elapsed_us();
        let pulse_due = state.engine.next_deadline();
        if pulse_due.is_some_and(|v| v <= clock) {
            state.deadline_wakes += 1;
            let response = state.engine.pulse(clock);
            push(&s, &mut state, response);
            continue;
        }
        // A storage-only timeout does not emit a pulse or notify the UI.
        let due = pulse_due
            .into_iter()
            .chain(state.engine.accepted_checkpoint_deadline())
            .min();
        if let Some(due) = due {
            let duration = Duration::from_micros((due - clock).max(1) as u64);
            state = s.wake.wait_timeout(state, duration).unwrap().0;
        } else {
            state = s.wake.wait(state).unwrap();
        }
    }
    WORKERS.fetch_sub(1, Ordering::Relaxed);
}
#[no_mangle]
pub unsafe extern "C" fn rq_unified_event_create(
    port: i64,
    post: *const c_void,
    manual: u8,
) -> *mut c_void {
    std::panic::catch_unwind(|| {
        let shared = Arc::new(Shared {
            state: Mutex::new(State {
                engine: Engine::default(),
                jobs: VecDeque::new(),
                output: VecDeque::new(),
                held: VecDeque::new(),
                held_bytes: 0,
                recovered: 0,
                rejected_held: 0,
                silenced: 0,
                closed: false,
                ready: manual != 0,
                deferred: VecDeque::new(),
                commands: 0,
                processing_us: 0,
                max_command_us: 0,
                deadline_wakes: 0,
                input_peak: 0,
                output_peak: 0,
                reserve_rejected: 0,
                full_rejected: 0,
                critical_rejected: 0,
                cancellation_slot_uses: 0,
            }),
            wake: Condvar::new(),
            clock: WorkerClock::new(),
            port,
            post: if post.is_null() {
                None
            } else {
                Some(unsafe { std::mem::transmute::<*const c_void, Post>(post) })
            },
            manual: manual != 0,
        });
        let worker = if manual != 0 {
            None
        } else {
            let s = shared.clone();
            match thread::Builder::new()
                .name("rq-unified-events".into())
                .stack_size(512 * 1024)
                .spawn(move || run(s))
            {
                Ok(v) => Some(v),
                Err(_) => return ptr::null_mut(),
            }
        };
        SESSIONS.fetch_add(1, Ordering::Relaxed);
        Box::into_raw(Box::new(Owner {
            shared,
            thread: worker,
            delivered: vec![],
        }))
        .cast()
    })
    .unwrap_or(ptr::null_mut())
}
#[no_mangle]
pub unsafe extern "C" fn rq_unified_event_send(
    owner: *mut c_void,
    bytes: *const u8,
    len: usize,
    clock: i64,
) -> i32 {
    if owner.is_null() || bytes.is_null() || len > 16 * 1024 * 1024 {
        return 1;
    }
    let owner = unsafe { &*owner.cast::<Owner>() };
    let shared = &owner.shared;
    let mut state = shared.state.lock().unwrap();
    if state.closed {
        return 2;
    }
    let bytes = unsafe { std::slice::from_raw_parts(bytes, len) };
    submit_locked(shared, &mut state, bytes, clock)
}

fn submit_locked(shared: &Shared, state: &mut State, bytes: &[u8], clock: i64) -> i32 {
    let queued = state.jobs.len() + state.deferred.len();
    let manual_blocked = shared.manual && state.output.len() >= OUTPUT_LIMIT;
    if queued >= ORDINARY_LIMIT || manual_blocked {
        // Normal submits need no extra decode. This classification controls
        // admission only; the worker still consumes its original FIFO.
        let command = serde_json::from_slice::<Value>(bytes).ok();
        let op = command.as_ref().and_then(|v| v["op"].as_str());
        let critical = op == Some("admit")
            && command.as_ref().is_some_and(|v| v["event"]["isEew"] == true);
        let bootstrap = !state.ready && op == Some("ready") && queued <= INPUT_LIMIT;
        // Bootstrap already has one physical slot above the ordinary input
        // limit. Once ready was consumed, only an EEW cancellation can borrow
        // it. The two uses are mutually exclusive. No evictions or reordering.
        let cancellation_slot = state.ready
            && !shared.manual
            && queued == INPUT_LIMIT
            && critical
            && command.as_ref().is_some_and(|v| v["event"]["isCanceled"] == true);
        // Reserve against catalog backlog only. Replay, history, setup, ACK
        // and other existing traffic retain all of their original capacity.
        let hard_full = queued >= INPUT_LIMIT || manual_blocked;
        let catalog_throttled = op == Some("catalog") && queued >= ORDINARY_LIMIT;
        if cancellation_slot {
            state.cancellation_slot_uses = state.cancellation_slot_uses.saturating_add(1);
        } else if manual_blocked || (!bootstrap && (hard_full || catalog_throttled)) {
            if hard_full {
                state.full_rejected = state.full_rejected.saturating_add(1);
            } else {
                state.reserve_rejected = state.reserve_rejected.saturating_add(1);
            }
            if critical {
                state.critical_rejected = state.critical_rejected.saturating_add(1);
            }
            return 3;
        }
    }
    if shared.manual {
        let Ok(c) = serde_json::from_slice::<Value>(bytes) else {
            return 4;
        };
        let response = state.execute(&c, clock);
        push(shared, state, response);
    } else {
        state
            .jobs
            .push_back((bytes.to_vec(), shared.clock.elapsed_us()));
        state.input_peak = state.input_peak.max(queued + 1);
        shared.wake.notify_one();
    }
    0
}
const HELD_LIMIT: usize = 16;
const HELD_BYTE_LIMIT: usize = 512 * 1024;
const WITHDRAWAL_EFFECT_WINDOW: Duration = Duration::from_secs(20);
const HELD_RECEIPT: i32 = 5; // owns original token; exactly one ACK, only after FIFO consumption.

fn live_withdrawal(c: &Value) -> bool {
    let e = &c["event"];
    c["op"] == "admit" && e["isEew"] == true && e["isCanceled"] == true
        && e["isHistory"] == false && e["isSnapshot"] == false && e["$replaySessionId"].is_null()
}

// Flush only at the historical retry boundaries (new submit, or after host drain).
// A full presentation queue must not promote late withdrawals while the UI is stalled.
fn flush_held(shared: &Shared, state: &mut State, now: Instant) -> i32 {
    while let Some((original, since)) = state.held.pop_front() {
        let late = now.saturating_duration_since(since) >= WITHDRAWAL_EFFECT_WINDOW;
        let silenced;
        let bytes = if late {
            // Items entered only after parsing as live withdrawals; never mutate their token.
            let Ok(mut c) = serde_json::from_slice::<Value>(&original) else {
                state.held.push_front((original,since)); return 4;
            };
            c["suppressEffects"] = true.into();
            let Ok(bytes) = serde_json::to_vec(&c) else {
                state.held.push_front((original,since)); return 4;
            };
            silenced = bytes; silenced.as_slice()
        } else { original.as_slice() };
        let result = submit_locked(shared,state,bytes,0);
        if result != 0 {
            state.held.push_front((original,since));
            return if result == 3 { 0 } else { result };
        }
        state.held_bytes -= original.len();
        state.recovered = state.recovered.saturating_add(1);
        if late {state.silenced = state.silenced.saturating_add(1);}
    }
    0
}

#[no_mangle]
pub unsafe extern "C" fn rq_unified_event_flush_withdrawals_v2(owner: *mut c_void) -> i32 {
    if owner.is_null() {return 1;}
    let owner = unsafe { &*owner.cast::<Owner>() };
    let shared=&owner.shared;
    let mut state=shared.state.lock().unwrap();
    if state.closed {return 2;}
    flush_held(shared,&mut state,Instant::now())
}

#[no_mangle]
pub unsafe extern "C" fn rq_unified_event_send_v2(owner: *mut c_void, bytes: *const u8,
    len: usize, clock: i64, from_admit: u8) -> i32 {
    if owner.is_null() || bytes.is_null() || len>16*1024*1024 {return 1;}
    let owner=unsafe { &*owner.cast::<Owner>() };
    let bytes=unsafe { std::slice::from_raw_parts(bytes,len) };
    let shared=&owner.shared;
    let mut state=shared.state.lock().unwrap();
    if state.closed {return 2;}
    if !state.held.is_empty() {
        let result=flush_held(shared,&mut state,Instant::now());
        if result!=0 {return result;}
    }
    let mut decoded=None;
    let may_submit=state.held.is_empty() || {
        decoded=serde_json::from_slice::<Value>(bytes).ok();
        decoded.as_ref().is_some_and(|v|v["op"]=="ready")
    };
    if may_submit {
        let result=submit_locked(shared,&mut state,bytes,clock);
        if result!=3 {return result;}
    }
    if from_admit!=0 && !shared.manual
        && decoded.or_else(||serde_json::from_slice(bytes).ok()).as_ref().is_some_and(live_withdrawal) {
        if state.held.len()<HELD_LIMIT && len<=HELD_BYTE_LIMIT-state.held_bytes {
            state.held.push_back((bytes.to_vec(),Instant::now()));
            state.held_bytes+=len;
            return HELD_RECEIPT;
        }
        state.rejected_held=state.rejected_held.saturating_add(1);
    }
    3
}
#[no_mangle]
pub unsafe extern "C" fn rq_unified_event_query(
    owner: *mut c_void,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    if owner.is_null() || bytes.is_null() || size.is_null() || len > 16 * 1024 * 1024 {
        return ptr::null();
    }
    let owner = unsafe { &mut *owner.cast::<Owner>() };
    let Ok(c) = serde_json::from_slice::<Value>(unsafe { std::slice::from_raw_parts(bytes, len) })
    else {
        return ptr::null();
    };
    let mut state = owner.shared.state.lock().unwrap();
    let response = match crate::unified_event_policy::s(&c, "op") {
        "runtimeStats" => {
            serde_json::json!({"commands":state.commands,"processingUs":state.processing_us,"maxCommandUs":state.max_command_us,"deadlineWakes":state.deadline_wakes,"queued":state.jobs.len(),"deferred":state.deferred.len(),"outstanding":state.output.len(),
                "inputPeak":state.input_peak,"outputPeak":state.output_peak,"inputLimit":INPUT_LIMIT,
                "ordinaryLimit":ORDINARY_LIMIT,"eewReserve":EEW_RESERVE,
                "reserveRejected":state.reserve_rejected,"fullRejected":state.full_rejected,
                "criticalRejected":state.critical_rejected,
                "physicalInputLimit":INPUT_LIMIT + 1,
                "cancellationSlotUses":state.cancellation_slot_uses,
                "heldCancellations":state.held.len(),"heldCancellationBytes":state.held_bytes,
                "recoveredCancellations":state.recovered,"rejectedCancellations":state.rejected_held,"silencedCancellations":state.silenced,
                "ordinaryWritable":state.held.is_empty() && state.jobs.len()+state.deferred.len()<ORDINARY_LIMIT
                    && (!owner.shared.manual || state.output.len()<OUTPUT_LIMIT)})
        }
        "wakeDeadlines" => {
            // The condition-variable timeout need not count Android suspend.
            // Recheck with the worker clock without occupying a command slot.
            owner.shared.wake.notify_one();
            Value::Null
        }
        _ => state.engine.query(&c),
    };
    owner.delivered = pack_value(&response);
    unsafe {
        *size = owner.delivered.len();
    }
    owner.delivered.as_ptr()
}
#[no_mangle]
pub unsafe extern "C" fn rq_unified_event_take(owner: *mut c_void, size: *mut usize) -> *const u8 {
    if owner.is_null() || size.is_null() {
        return ptr::null();
    }
    let owner = unsafe { &mut *owner.cast::<Owner>() };
    let Some(bytes) = owner.shared.state.lock().unwrap().output.pop_front() else {
        unsafe {
            *size = 0;
        }
        return ptr::null();
    };
    owner.delivered = bytes;
    unsafe {
        *size = owner.delivered.len();
    }
    owner.shared.wake.notify_one();
    owner.delivered.as_ptr()
}
#[no_mangle]
pub unsafe extern "C" fn rq_unified_event_destroy(owner: *mut c_void) {
    if owner.is_null() {
        return;
    }
    let mut owner = unsafe { Box::from_raw(owner.cast::<Owner>()) };
    owner.shared.state.lock().unwrap().closed = true;
    owner.shared.wake.notify_one();
    if let Some(thread) = owner.thread.take() {
        let _ = thread.join();
    }
    let flush = owner
        .shared
        .state
        .lock()
        .unwrap()
        .engine
        .flush_accepted_event_store();
    if let Err(error) = flush {
        eprintln!("[AcceptedEvents] shutdown checkpoint failed: {error}");
    }
    SESSIONS.fetch_sub(1, Ordering::Relaxed);
}
#[no_mangle]
pub extern "C" fn rq_unified_event_sessions() -> u64 {
    SESSIONS.load(Ordering::Relaxed)
}
#[no_mangle]
pub extern "C" fn rq_unified_event_workers() -> u64 {
    WORKERS.load(Ordering::Relaxed)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    struct Session(*mut c_void);

    impl Drop for Session {
        fn drop(&mut self) {
            unsafe { rq_unified_event_destroy(self.0) };
        }
    }

    #[test]
    fn opt_in_rust_accepted_reports_flush_on_owner_stop_without_changing_effects() {
        use crate::accepted_event_store::{wall_now_ms, AcceptedEventStore};

        struct Temp(std::path::PathBuf);
        impl Drop for Temp {
            fn drop(&mut self) {
                let _ = std::fs::remove_dir_all(&self.0);
            }
        }
        let tmp = Temp(std::env::temp_dir().join(format!(
            "rq-opt-in-accepted-reports-{}-{}",
            std::process::id(),
            wall_now_ms()
        )));
        std::fs::create_dir(&tmp.0).unwrap();
        let baseline = Session(unsafe { rq_unified_event_create(0, ptr::null(), 1) });
        let opted_in = Session(unsafe { rq_unified_event_create(0, ptr::null(), 1) });
        assert!(!baseline.0.is_null() && !opted_in.0.is_null());
        unsafe { &*opted_in.0.cast::<Owner>() }
            .shared
            .state
            .lock()
            .unwrap()
            .engine
            .attach_accepted_event_store(AcceptedEventStore::open(&tmp.0, wall_now_ms()).unwrap());

        // Use the exact real WHEWS/JMA report captured by the running Dart
        // buffer. Its replay clock is independent of the storage wall clock.
        let fixture: Value = serde_json::from_str(include_str!(
            "../../../test/fixtures/accepted_event_buffer_whews_parity.json"
        ))
        .unwrap();
        let report = fixture["atRestore"][0].clone();
        let event_clock = crate::unified_event_policy::instant(&report, "originTime").unwrap();
        let context = json!({
            "nowUs":event_clock, "sourceNowUs":event_clock,
            "eewNowUs":event_clock, "localOffsetMinutes":0
        });
        let mut tokened = report.clone();
        tokened["$token"] = json!(1);
        let mut source_snapshot = report.clone();
        source_snapshot["$token"] = json!(2);
        source_snapshot["isSnapshot"] = json!(true);
        let mut blocked = context.clone();
        blocked["blockedSources"] = json!(["jmaEew"]);
        let commands = [
            json!({"op":"admit", "event":tokened, "context":context}),
            json!({"op":"admit", "event":source_snapshot, "context":context, "suppressEffects":true}),
            json!({"op":"admit", "event":tokened, "context":blocked}),
        ];
        let execute = |session: &Session, command: &Value| {
            let bytes = serde_json::to_vec(command).unwrap();
            let mut size = 0;
            let reply = unsafe {
                assert_eq!(
                    rq_unified_event_send(session.0, bytes.as_ptr(), bytes.len(), 0),
                    0
                );
                let bytes = rq_unified_event_take(session.0, &mut size);
                assert!(!bytes.is_null());
                std::slice::from_raw_parts(bytes, size)
            };
            let mut batch = crate::station_json::unpack_value(reply, 0).unwrap();
            // Retained tokens are an unordered membership set. All actual
            // action, active, and view ordering is compared verbatim.
            if let Some(tokens) = batch["retained"].as_array_mut() {
                tokens.sort_by_key(|token| token.as_i64().unwrap());
            }
            batch
        };
        for (i, command) in commands.iter().enumerate() {
            let expected = execute(&baseline, command);
            let actual = execute(&opted_in, command);
            assert_eq!(actual, expected, "changed an active/effect batch: {i}");
            if i == 0 {
                assert!(actual["actions"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .any(|a| a[0] == "accepted"));
                assert!(actual["actions"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .any(|a| a[0] == "effects"));
            }
        }
        assert!(!tmp.0.join("accepted-events.rqae").exists());
        drop(opted_in); // Existing native owner stop hook flushes the buffer.
        let mut reopened = AcceptedEventStore::open(&tmp.0, wall_now_ms()).unwrap();
        let restored: Vec<Value> = reopened
            .snapshot(wall_now_ms())
            .map(|row| serde_json::from_str(row).unwrap())
            .collect();
        assert_eq!(restored, [report]);
    }

    #[test]
    fn dirty_checkpoint_timer_runs_even_with_full_output_and_does_not_emit_a_pulse() {
        use crate::accepted_event_store::{wall_now_ms, AcceptedEventStore};
        struct Temp(std::path::PathBuf);
        impl Drop for Temp {
            fn drop(&mut self) {
                let _ = std::fs::remove_dir_all(&self.0);
            }
        }
        for full in [false, true] {
            let root = Temp(std::env::temp_dir().join(format!(
                "rq-accepted-timer-{}-{}-{full}",
                std::process::id(),
                wall_now_ms()
            )));
            std::fs::create_dir(&root.0).unwrap();
            let session = Session(unsafe { rq_unified_event_create(0, ptr::null(), 0) });
            assert!(!session.0.is_null());
            let shared = unsafe { (*session.0.cast::<Owner>()).shared.clone() };
            let mut store = AcceptedEventStore::open(&root.0, wall_now_ms()).unwrap();
            let wall = wall_now_ms();
            let event = json!({"eventId":"restored-source"});
            let output_len = if full { OUTPUT_LIMIT } else { 0 };
            {
                let mut state = shared.state.lock().unwrap();
                state.output.resize_with(output_len, Vec::new);
                let mono = shared.clock.elapsed_us();
                store.enable_checkpointing(mono, 15_000, Duration::from_millis(30));
                assert_eq!(store.next_checkpoint(), None);
                store.record_at(&event, || wall, mono).unwrap();
                state.engine.attach_accepted_event_store(store);
            }
            shared.wake.notify_one();
            let checkpoint = root.0.join("accepted-events.rqae");
            let until = Instant::now() + Duration::from_secs(5);
            while !checkpoint.exists() {
                assert!(
                    Instant::now() < until,
                    "dirty queue must persist, with output full={full}"
                );
                thread::sleep(Duration::from_millis(2));
            }
            for _ in 0..2 {
                let state = shared.state.lock().unwrap();
                assert_eq!(state.engine.accepted_checkpoint_deadline(), None);
                assert_eq!(state.deadline_wakes, 0);
                assert_eq!(state.output.len(), output_len);
                assert_eq!(state.commands, 0);
                drop(state);
                thread::sleep(Duration::from_millis(18));
            }
            drop(session);
            drop(shared);
            let mut reopened = AcceptedEventStore::open(&root.0, wall).unwrap();
            let restored: Vec<Value> = reopened
                .snapshot(wall)
                .map(|row| serde_json::from_str(row).unwrap())
                .collect();
            assert_eq!(restored, [event]);
        }
    }

    #[test]
    fn native_worker_checkpoints_an_admitted_source_before_its_session_closes() {
        use crate::accepted_event_store::{wall_now_ms, AcceptedEventStore};
        struct Temp(std::path::PathBuf);
        impl Drop for Temp {
            fn drop(&mut self) {
                let _ = std::fs::remove_dir_all(&self.0);
            }
        }
        let root = Temp(std::env::temp_dir().join(format!(
            "rq-accepted-running-owner-{}-{}",
            std::process::id(),
            wall_now_ms(),
        )));
        std::fs::create_dir(&root.0).unwrap();
        let session = Session(unsafe { rq_unified_event_create(0, ptr::null(), 0) });
        assert!(!session.0.is_null());
        let shared = unsafe { (*session.0.cast::<Owner>()).shared.clone() };
        let mut store = AcceptedEventStore::open(&root.0, wall_now_ms()).unwrap();
        store.enable_checkpointing(shared.clock.elapsed_us(), 15_000, Duration::from_millis(30));
        shared
            .state
            .lock()
            .unwrap()
            .engine
            .attach_accepted_event_store(store);

        let fixture: Value = serde_json::from_str(include_str!(
            "../../../test/fixtures/accepted_event_buffer_whews_parity.json"
        ))
        .unwrap();
        let report = fixture["atRestore"][0].clone();
        let mut event = report.clone();
        event["$token"] = json!(1);
        let wall = crate::unified_event_policy::instant(&report, "originTime").unwrap();
        let ctx = json!({"nowUs":wall,"sourceNowUs":wall,"eewNowUs":wall,"localOffsetMinutes":0});
        for c in [
            json!({"op":"ready"}),
            json!({"op":"admit","event":event,"context":ctx}),
        ] {
            let bytes = serde_json::to_vec(&c).unwrap();
            assert_eq!(
                unsafe { rq_unified_event_send(session.0, bytes.as_ptr(), bytes.len(), 0) },
                0
            );
        }
        let checkpoint = root.0.join("accepted-events.rqae");
        let until = Instant::now() + Duration::from_secs(5);
        while !checkpoint.exists() {
            assert!(
                Instant::now() < until,
                "live admitted report must persist before owner closes"
            );
            thread::sleep(Duration::from_millis(2));
        }
        let batches = shared.state.lock().unwrap().output.clone();
        assert!(batches.iter().any(|batch| {
            let value = crate::station_json::unpack_value(batch, 0).unwrap();
            value["actions"]
                .as_array()
                .is_some_and(|a| a.iter().any(|action| action[0] == "accepted"))
        }));
        drop(session);
        drop(shared);
        let wall = wall_now_ms();
        let mut reopened = AcceptedEventStore::open(&root.0, wall).unwrap();
        let restored: Vec<Value> = reopened
            .snapshot(wall)
            .map(|row| serde_json::from_str(row).unwrap())
            .collect();
        assert_eq!(restored, [report]);
    }

    #[test]
    fn full_live_fifo_lends_the_bootstrap_slot_only_to_one_eew_cancellation() {
        let session = Session(unsafe { rq_unified_event_create(0, ptr::null(), 0) });
        let owner = session.0;
        assert!(!owner.is_null());
        let shared = unsafe { (*owner.cast::<Owner>()).shared.clone() };
        let send = |command: &Value| {
            let bytes = serde_json::to_vec(command).unwrap();
            unsafe { rq_unified_event_send(owner, bytes.as_ptr(), bytes.len(), 0) }
        };
        {
            let mut state = shared.state.lock().unwrap();
            state.ready = true;
            // A stalled consumer leaves the worker unable to pop input jobs.
            state.output.resize_with(OUTPUT_LIMIT, Vec::new);
        }
        let report = json!({"op":"admit","event":{"isEew":true}});
        for _ in 0..INPUT_LIMIT {
            assert_eq!(send(&report), 0);
        }
        assert_eq!(send(&report), 3);
        assert_eq!(send(&json!({"op":"ready"})), 3);
        assert_eq!(send(&json!({"op":"admit","event":{"isCanceled":true}})), 3);
        assert_eq!(send(&json!({"op":"replay","event":{"isEew":true,"isCanceled":true}})), 3);
        let cancel = json!({"op":"admit","event":{"isEew":true,"isCanceled":true}});
        assert_eq!(send(&cancel), 0);
        assert_eq!(send(&cancel), 3);
        let state = shared.state.lock().unwrap();
        assert_eq!(state.jobs.len(), INPUT_LIMIT + 1);
        assert_eq!(state.cancellation_slot_uses, 1);
        assert_eq!(state.output.len(), OUTPUT_LIMIT);
        assert_eq!(state.jobs.back().unwrap().0, serde_json::to_vec(&cancel).unwrap());
    }

    #[test]
    fn full_startup_queue_accepts_ready_and_flushes_in_order_with_bounded_output() {
        let session = Session(unsafe { rq_unified_event_create(0, ptr::null(), 0) });
        let owner = session.0;
        assert!(!owner.is_null());
        let shared = unsafe { (*owner.cast::<Owner>()).shared.clone() };
        let send = |command: &Value| {
            let bytes = serde_json::to_vec(command).unwrap();
            unsafe { rq_unified_event_send(owner, bytes.as_ptr(), bytes.len(), 0) }
        };
        let wait = |condition: &dyn Fn(&State) -> bool| {
            let until = Instant::now() + Duration::from_secs(5);
            loop {
                if condition(&shared.state.lock().unwrap()) {
                    return;
                }
                assert!(Instant::now() < until, "native worker timed out");
                thread::sleep(Duration::from_millis(2));
            }
        };

        let limit = 256_i64;
        let admit = |now| json!({"op":"admit","context":{"nowUs":now,"blockedSources":[""]}});
        for now in 1..limit {
            assert_eq!(send(&admit(now)), 0);
            if now == ORDINARY_LIMIT as i64 {
                assert_eq!(send(&json!({"op":"catalog"})), 3);
            }
        }
        let setup = json!({"op":"startupHistory","context":{"nowUs":-1}});
        assert_eq!(send(&setup), 0);
        wait(&|s| s.deferred.len() == (limit - 1) as usize && s.output.len() == 1);
        // The final admission consumes the remaining input slot after setup.
        assert_eq!(send(&admit(limit)), 0);
        wait(&|s| s.deferred.len() == limit as usize);
        assert_eq!(send(&admit(limit + 1)), 3);
        let ready = json!({"op":"ready","context":{"nowUs":0}});
        assert_eq!(send(&ready), 0, "ready must be admitted at capacity");
        wait(&|s| s.output.len() >= 128);
        assert_eq!(shared.state.lock().unwrap().output.len(), 128);
        let later = json!({"op":"startupHistory","context":{"nowUs":limit+1}});
        assert_eq!(send(&later), 0);

        let mut reference = Engine::default();
        let commands = [setup, ready]
            .into_iter()
            .chain((1..=limit).map(admit))
            .chain(std::iter::once(later));
        for command in commands {
            let batch = pack_value(&reference.execute(&command, 0));
            wait(&|s| !s.output.is_empty());
            let mut size = 0;
            let bytes = unsafe { rq_unified_event_take(owner, &mut size) };
            assert_eq!(unsafe { std::slice::from_raw_parts(bytes, size) }, batch);
        }
        wait(&|s| s.jobs.is_empty() && s.deferred.is_empty() && s.output.is_empty());
    }
}
