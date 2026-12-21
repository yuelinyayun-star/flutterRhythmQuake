use super::*;
use crate::{
    nied_gif_sample::rq_nied_gif_sample_rgba,
    station_json::unpack_value,
    station_runtime::{
        DartObject, rq_station_runtime_input, rq_station_runtime_open, rq_station_runtime_release,
        rq_station_runtime_take,
    },
};
use std::{
    ffi::c_void,
    thread,
    time::{Duration, Instant},
};

impl Shadow {
    fn test_input(&mut self, body: &Value) -> Option<Update> {
        self.input(body, 1_781_128_880_023)
    }
}

const T0: i64 = 1_781_128_880_000;
const A: &[u8] =
    include_bytes!("../../../test/fixtures/nied_recovery/20260610180120.lmoni.jma_s.gif");
const B: &[u8] =
    include_bytes!("../../../test/fixtures/nied_recovery/20260610180121.lmoni.jma_s.gif");
const CHRONOLOGY: &[(i64, &[u8])] = &[
    (0, A),
    (1, B),
    (
        2,
        include_bytes!("../../../test/fixtures/nied_recovery/20260610180122.lmoni.jma_s.gif"),
    ),
    (
        3,
        include_bytes!("../../../test/fixtures/nied_recovery/20260610180123.lmoni.jma_s.gif"),
    ),
    (
        4,
        include_bytes!("../../../test/fixtures/nied_recovery/20260610180124.lmoni.jma_s.gif"),
    ),
    (
        5,
        include_bytes!("../../../test/fixtures/nied_recovery/20260610180125.lmoni.jma_s.gif"),
    ),
    (
        6,
        include_bytes!("../../../test/fixtures/nied_recovery/20260610180126.lmoni.jma_s.gif"),
    ),
    (
        7,
        include_bytes!("../../../test/fixtures/nied_recovery/20260610180127.lmoni.jma_s.gif"),
    ),
    (
        8,
        include_bytes!("../../../test/fixtures/nied_recovery/20260610180128.lmoni.jma_s.gif"),
    ),
    (
        9,
        include_bytes!("../../../test/fixtures/nied_recovery/20260610180129.lmoni.jma_s.gif"),
    ),
    (
        10,
        include_bytes!("../../../test/fixtures/nied_recovery/20260610180130.lmoni.jma_s.gif"),
    ),
    (
        11,
        include_bytes!("../../../test/fixtures/nied_recovery/20260610180131.lmoni.jma_s.gif"),
    ),
    (
        12,
        include_bytes!("../../../test/fixtures/nied_recovery/20260610180132.lmoni.jma_s.gif"),
    ),
    (
        13,
        include_bytes!("../../../test/fixtures/nied_recovery/20260610180133.lmoni.jma_s.gif"),
    ),
    (
        14,
        include_bytes!("../../../test/fixtures/nied_recovery/20260610180134.lmoni.jma_s.gif"),
    ),
    (
        15,
        include_bytes!("../../../test/fixtures/nied_recovery/20260610180135.lmoni.jma_s.gif"),
    ),
    (
        30,
        include_bytes!("../../../test/fixtures/nied_recovery/20260610180150.lmoni.jma_s.gif"),
    ),
    (
        31,
        include_bytes!("../../../test/fixtures/nied_recovery/20260610180151.lmoni.jma_s.gif"),
    ),
];
fn config(replay: bool) -> Value {
    json!({"kind": KIND, "testing": true, "niedGifShadow": true, "preparedTree": true,
           "niedGifReplay":replay, "niedGifCatalogue":[["inside",150,220],["outside",360,200],
                                                    ["another",167,238]]})
}
fn command(stamp: i64, generation: u64, bytes: &[u8]) -> Value {
    json!({"type":"nied_gif_surface","generation":generation,"dataTimeMs":stamp,
           "gifBase64":STANDARD.encode(bytes)})
}
fn check_rows(snapshot: &Value, gif: &[u8]) {
    let mut pixels = [0; 3];
    let mut dims = [0; 2];
    assert_eq!(
        decode_sample(gif, &[150, 220, 360, 200, 167, 238], &mut pixels, &mut dims),
        0
    );
    let mut triple = [0.; 9];
    assert_eq!(
        unsafe { rq_nied_gif_sample_rgba(pixels.as_ptr(), 3, 0, triple.as_mut_ptr()) },
        0
    );
    let station_ids = ["inside", "outside", "another"];
    for i in 0..3 {
        let [p, s, q] = [triple[3 * i], triple[3 * i + 1], triple[3 * i + 2]];
        let old_position =
            (p.is_finite() && p >= 0.0).then(|| if p == 0. { 0. } else { p.clamp(0., 1.) });
        let old_fallback = (p.is_nan() && s.is_finite() && q == 0.0).then_some(s);
        let expected_shindo = old_position.map(|p| 10.0 * p - 3.0).or(old_fallback);
        let expected_kind = if old_position.is_some() {
            1
        } else if old_fallback.is_some() {
            2
        } else {
            0
        };
        let row = &snapshot["stations"][i];
        assert_eq!(row["id"], station_ids[i]);
        assert_eq!(row["selectionKind"], expected_kind);
        assert_eq!(row["pixelQuality"], q as u8);
        assert_eq!(row["colorPosition"].as_f64(), old_position);
        assert_eq!(row["shindo"].as_f64(), expected_shindo);
        let reason = if expected_shindo.is_some() {
            None
        } else {
            Some(match q as u8 {
                1 => "pixel_transparent",
                3 => "pixel_out_of_bounds",
                _ => "pixel_undecodable",
            })
        };
        assert_eq!(row["missingReason"].as_str(), reason);
    }
}

#[test]
fn nied_gif_shadow_live_admission_and_replay_guard() {
    let mut live = Shadow::open(&config(false)).unwrap();
    assert!(matches!(
        live.test_input(&command(T0, 1, A)),
        Some(Update::Frame { stamp: T0 })
    ));
    let view = live.project();
    assert!(live.test_input(&command(T0, 1, B)).is_none());
    assert!(live.test_input(&command(T0 - 1000, 1, B)).is_none());
    assert!(
        live.test_input(&command(T0 + 9000, 1, b"GIF89a invalid payload"))
            .is_none()
    );
    assert!(live.test_input(&command(T0 + 1000, 2, B)).is_none());
    assert!(
        live.test_input(&json!({"type":"nied_gif_replay_seek","generation":2}))
            .is_none()
    );
    assert_eq!(live.project(), view);
    assert!(matches!(
        live.test_input(&command(T0 + 1000, 1, B)),
        Some(Update::Frame { .. })
    ));
    assert_eq!(live.project()["transition"], json!({"kind":"contiguous"}));
    assert!(live.test_input(&command(T0 + 11001, 1, A)).is_some());
    assert_eq!(
        live.project()["transition"],
        json!({"kind":"gap","missingFrames":9,"stale":true})
    );
    assert!(live.test_input(&command(T0 + 611001, 1, A)).is_some());
    assert_eq!(
        live.project()["transition"],
        json!({"kind":"gap","missingFrames":60,"stale":true})
    );

    let mut replay = Shadow::open(&config(true)).unwrap();
    assert!(replay.test_input(&command(T0, 1, A)).is_some());
    assert!(replay.test_input(&command(T0 - 1000, 1, B)).is_some());
    assert_eq!(
        replay.project()["transition"],
        json!({"kind":"replayRewind"})
    );
    assert!(matches!(
        replay.test_input(&json!({"type":"nied_gif_replay_seek","generation":2})),
        Some(Update::Seek)
    ));
    assert_eq!(replay.project()["stations"], json!([]));
    assert!(replay.test_input(&command(T0, 1, A)).is_none());
    assert!(replay.test_input(&command(T0 - 9000, 2, B)).is_some());
    assert_eq!(replay.project()["transition"], json!({"kind":"initial"}));
}

unsafe extern "C" fn post(_: i64, _: *mut DartObject) -> bool {
    true
}

struct Actor(u64);
impl Actor {
    fn send(&self, body: &Value, clock: i64) {
        let raw = serde_json::to_vec(body).unwrap();
        assert_eq!(
            unsafe { rq_station_runtime_input(self.0, raw.as_ptr(), raw.len(), clock) },
            0
        );
    }
    fn take(&self, route: u32) -> Option<Value> {
        let mut len = 0;
        let ptr = unsafe { rq_station_runtime_take(self.0, &mut len, route) };
        let p = ptr.cast::<c_void>();
        if p.is_null() || len == 0 {
            return None;
        }
        Some(
            unpack_value(unsafe { std::slice::from_raw_parts(ptr, len) }, 0)
                .expect("prepared tree should decode"),
        )
    }
    fn wait(&self) -> Value {
        let until = Instant::now() + Duration::from_secs(5);
        loop {
            if let Some(result) = self.take(10) {
                return result;
            }
            assert!(Instant::now() < until, "missing prepared station batch");
            thread::sleep(Duration::from_millis(1));
        }
    }
}
impl Drop for Actor {
    fn drop(&mut self) {
        rq_station_runtime_release(self.0);
    }
}

#[test]
fn nied_gif_shadow_station_worker_uses_existing_prepared_transport() {
    fn open(settings: &Value) -> u64 {
        let bytes = serde_json::to_vec(settings).unwrap();
        unsafe { rq_station_runtime_open(bytes.as_ptr(), bytes.len(), 1, post) }
    }
    for flag in ["testing", "niedGifShadow", "preparedTree"] {
        let mut disabled = config(false);
        disabled[flag] = json!(false);
        assert_eq!(open(&disabled), 0);
    }
    let mut duplicated = config(false);
    duplicated["niedGifCatalogue"] = json!([["same", 1, 2], ["same", 3, 4]]);
    assert_eq!(open(&duplicated), 0);
    let id = open(&config(false));
    assert_ne!(id, 0);
    let actor = Actor(id);
    assert_eq!(actor.wait()["stations"], json!([]));
    for (index, (offset, gif)) in CHRONOLOGY.iter().enumerate() {
        let stamp = T0 + offset * 1000;
        actor.send(&command(stamp, 1, gif), stamp + 23);
        let frame = actor.wait();
        assert_eq!(frame["kind"], KIND);
        assert_eq!(frame["status"], "connected");
        assert_eq!(frame["dataTimeMs"], stamp);
        assert_eq!(frame["frames"], index + 1);
        assert_eq!(frame["stations"].as_array().unwrap().len(), 3);
        assert_eq!(
            frame["transition"]["kind"],
            if index == 0 {
                "initial"
            } else if *offset == 30 {
                "gap"
            } else {
                "contiguous"
            }
        );
        check_rows(&frame, gif);
        assert!(actor.take(11).is_none());
        assert!(actor.take(12).is_none());
    }
}

const PGA_GIF: &[u8] =
    include_bytes!("../../../test/fixtures/nied_worker_20261017/20261003214550.acmap_s.gif");

fn physical_config(replay: bool) -> Value {
    let mut value = config(replay);
    value["niedGifPhysicalShadow"] = json!(true);
    value
}
fn policy(generation: u64, enabled: bool) -> Value {
    json!({"type":"nied_gif_physical_policy","generation":generation,"forInference":enabled})
}
fn begin(generation: u64, request: u64, stamp: i64) -> Value {
    json!({"type":"nied_gif_physical_begin","generation":generation,
           "request":request,"dataTimeMs":stamp})
}
fn end(generation: u64, request: u64, layers: [Option<&[u8]>; 3]) -> Value {
    json!({"type":"nied_gif_physical_end","generation":generation,
           "request":request,"layers":layers.map(|layer|layer.map(|gif|STANDARD.encode(gif)))})
}

#[test]
fn nied_gif_physical_late_live_only_updates_peaks_and_preserves_observations() {
    let mut live = Shadow::open(&physical_config(false)).unwrap();
    assert!(live.test_input(&command(T0, 1, A)).is_some());
    assert!(live.test_input(&policy(1, true)).is_some());
    assert!(live.test_input(&begin(1, 1, T0)).is_some());
    assert!(live.test_input(&begin(1, 2, T0)).is_none());
    assert!(live.test_input(&end(1, 2, [None; 3])).is_none());
    assert!(matches!(
        live.test_input(&end(1, 1, [Some(PGA_GIF), None, Some(b"GIF89a invalid")])),
        Some(Update::PhysicalPublish)
    ));
    let first = live.project();
    assert!(first["physical"]["motionPeaks"]["pgv"].is_null());
    assert_eq!(first["physical"]["observationPublication"], true);
    let retained = first["physical"]["stations"].clone();
    assert_eq!(
        retained[1]["pga"],
        json!({"qualityFlag":"pixel_undecodable"})
    );
    assert_eq!(retained[1]["pgv"], json!({"qualityFlag":"layer_missing"}));
    assert_eq!(retained[1]["pgd"], json!({"qualityFlag":"layer_missing"}));

    assert!(live.test_input(&command(T0 + 1000, 1, B)).is_some());
    assert!(live.test_input(&begin(1, 2, T0 + 1000)).is_some());
    assert!(live.test_input(&command(T0 + 2000, 1, A)).is_some());
    // A valid late batch may change the peak cache but may not republish the
    // current station rows or change their original observations.
    assert!(matches!(
        live.test_input(&end(1, 2, [None; 3])),
        Some(Update::PhysicalNoPublish)
    ));
    let late = live.project();
    assert_eq!(late["physical"]["motionDataTimeMs"], T0 + 1000);
    assert_eq!(
        late["physical"]["motionPeaks"],
        json!({"pga":null,"pgv":null,"pgd":null})
    );
    assert_eq!(late["physical"]["stations"], retained);
    assert_eq!(late["physical"]["observationPublication"], false);
    assert!(live.test_input(&end(1, 2, [None; 3])).is_none());
}

#[test]
fn nied_gif_physical_requires_authorization_at_both_ends_and_fences_replay() {
    let mut live = Shadow::open(&physical_config(false)).unwrap();
    assert!(live.test_input(&command(T0, 1, A)).is_some());
    assert!(live.test_input(&begin(1, 1, T0)).is_some());
    assert!(live.test_input(&policy(1, true)).is_some());
    assert!(matches!(
        live.test_input(&end(1, 1, [Some(PGA_GIF); 3])),
        Some(Update::PhysicalNoPublish)
    ));
    let fresh = live.project();
    assert_eq!(fresh["physical"]["stations"][0]["pga"], Value::Null);
    assert_eq!(fresh["physical"]["motionDataTimeMs"], T0);

    let mut replay = Shadow::open(&physical_config(true)).unwrap();
    assert!(replay.test_input(&command(T0, 1, A)).is_some());
    assert!(replay.test_input(&begin(1, 1, T0)).is_none());
    assert!(replay.test_input(&policy(1, true)).is_some());
    assert!(replay.test_input(&begin(1, 1, T0)).is_some());
    assert!(replay.test_input(&policy(1, false)).is_some());
    assert!(matches!(
        replay.test_input(&end(1, 1, [Some(PGA_GIF); 3])),
        Some(Update::PhysicalNoPublish)
    ));
    assert_eq!(
        replay.project()["physical"]["motionDataTimeMs"],
        Value::Null
    );
    assert!(replay.test_input(&policy(1, true)).is_some());
    assert!(replay.test_input(&begin(1, 2, T0)).is_some());
    assert!(matches!(
        replay.test_input(&end(1, 2, [None; 3])),
        Some(Update::PhysicalPublish)
    ));
    assert!(replay.test_input(&command(T0 - 1000, 1, B)).is_some());
    assert_eq!(replay.project()["physical"]["motionDataTimeMs"], T0);
    assert!(replay.test_input(&begin(1, 3, T0 - 1000)).is_some());
    assert!(
        replay
            .test_input(&json!({"type":"nied_gif_replay_seek","generation":2}))
            .is_some()
    );
    assert_eq!(
        replay.project()["physical"]["motionDataTimeMs"],
        Value::Null
    );
    assert!(replay.test_input(&end(1, 3, [Some(PGA_GIF); 3])).is_none());
    assert!(replay.test_input(&command(T0 - 2000, 2, A)).is_some());
    assert_eq!(
        replay.project()["physical"]["stations"][0]["pga"],
        json!({"qualityFlag":"layer_missing"})
    );
    assert!(replay.test_input(&begin(2, 1, T0 - 2000)).is_some());
    assert!(matches!(
        replay.test_input(&end(2, 1, [Some(PGA_GIF); 3])),
        Some(Update::PhysicalPublish)
    ));
}

#[test]
fn nied_gif_physical_same_worker_prepared_publish_does_not_advance_surface() {
    let cfg = serde_json::to_vec(&physical_config(false)).unwrap();
    let id = unsafe { rq_station_runtime_open(cfg.as_ptr(), cfg.len(), 1, post) };
    assert_ne!(id, 0);
    let actor = Actor(id);
    assert_eq!(actor.wait()["stations"], json!([]));
    actor.send(&command(T0, 1, A), T0 + 23);
    let surface = actor.wait();
    actor.send(&policy(1, true), T0 + 25);
    actor.send(&begin(1, 1, T0), T0 + 26);
    actor.send(&end(1, 1, [Some(PGA_GIF); 3]), T0 + 800);
    let physical = actor.wait();
    assert_eq!(physical["dataTimeMs"], T0);
    assert_eq!(physical["frames"], 1);
    assert_eq!(physical["receivedAt"], surface["receivedAt"]);
    assert_eq!(physical["stations"], surface["stations"]);
    assert_eq!(physical["physical"]["observationPublication"], true);
    assert_eq!(physical["physical"]["motionDataTimeMs"], T0);
    assert!(actor.take(11).is_none());
    assert!(actor.take(12).is_none());
    let mut count = 0;
    for row in physical["physical"]["stations"].as_array().unwrap() {
        if row["pga"]["value"].is_number() {
            count += 1;
            for key in ["pga", "pgv", "pgd"] {
                assert_eq!(row[key]["dataTimeMs"], T0);
                assert_eq!(row[key]["receivedAtMs"], T0 + 23);
            }
        }
    }
    assert!(
        count > 0,
        "fixture must exercise present physical observations"
    );
}

#[test]
fn nied_gif_fetch_runtime_serializes_nied_intents_and_retries_metadata_only() {
    let mut config = physical_config(false);
    config["niedGifFetchShadow"] = json!(true);
    let cfg = serde_json::to_vec(&config).unwrap();
    let actor = Actor(unsafe { rq_station_runtime_open(cfg.as_ptr(), cfg.len(), 1, post) });
    assert_ne!(actor.0, 0);
    actor.wait();
    actor.send(
        &json!({"type":"nied_gif_fetch_configure","generation":1,"elapsedMs":0}),
        T0,
    );
    let boot = actor.wait();
    assert_eq!(boot["fetch"]["events"][0]["kind"], "clock");
    let meta = boot["fetch"]["events"][1]["request"].as_u64().unwrap();
    let reply = |id, elapsed, body| {
        json!({"type":"nied_gif_fetch_reply","generation":1,
                                       "elapsedMs":elapsed,"request":id,"body":body})
    };
    let text = |t| {
        let wall = super::super::iso(t + 9 * 3600000)
            .replace('-', "/")
            .replace('T', " ");
        json!({"latest_time":&wall[..19]}).to_string()
    };
    actor.send(&reply(meta, 0, json!(text(T0))), T0);
    let src = actor.wait();
    assert_eq!(src["fetch"]["events"][0]["kind"], "fetch");
    let surface = src["fetch"]["events"][0]["request"].as_u64().unwrap();
    actor.send(&reply(surface, 0, json!(STANDARD.encode(A))), T0 + 17);
    let accepted = actor.wait();
    assert_eq!(accepted["frames"], 1);
    assert_eq!(accepted["fetch"]["events"][3]["kind"], "record");
    assert_eq!(accepted["fetch"]["events"][4]["kind"], "publish");

    let tick = |elapsed| json!({"type":"nied_gif_fetch_tick","generation":1,"elapsedMs":elapsed});
    actor.send(&tick(1000), T0 + 1000);
    let next = actor.wait()["fetch"]["events"][0]["request"]
        .as_u64()
        .unwrap();
    actor.send(&reply(next, 1000, Value::Null), T0 + 1000);
    assert_eq!(
        actor.wait()["fetch"]["events"][0]["kind"],
        "rotateTransport"
    );
    actor.send(&tick(2000), T0 + 2000);
    let repair = actor.wait()["fetch"]["events"][0]["request"]
        .as_u64()
        .unwrap();
    actor.send(&reply(repair, 2000, Value::Null), T0 + 2000);
    assert_eq!(actor.wait()["fetch"]["events"], json!([]));
    actor.send(&tick(3000), T0 + 3000);
    assert_eq!(actor.wait()["fetch"]["events"], json!([]));
    actor.send(&tick(5000), T0 + 5000);
    let repair = actor.wait()["fetch"]["events"][0]["request"]
        .as_u64()
        .unwrap();
    actor.send(&reply(repair, 5000, json!(text(T0 + 30000))), T0 + 5000);
    let next = actor.wait()["fetch"]["events"][0]["request"]
        .as_u64()
        .unwrap();
    actor.send(&reply(next, 5000, json!(STANDARD.encode(B))), T0 + 5000);
    let recovered = actor.wait();
    assert_eq!(recovered["frames"], 2);
    assert_eq!(recovered["dataTimeMs"], T0 + 30000);
    assert_eq!(recovered["fetch"]["events"][0]["kind"], "record");
    assert_eq!(recovered["fetch"]["events"][1]["kind"], "publish");
    assert!(actor.take(11).is_none());
    assert!(actor.take(12).is_none());
}

#[test]
fn nied_gif_ordered_fifo_real_prepared_preserves_burst_and_fences_stop() {
    ordered_fifo_fixture(false);
}

#[cfg(all(windows, debug_assertions))]
#[test]
fn nied_gif_real_actor_journals_then_fences_transport_epoch() {
    ordered_fifo_fixture(true);
}

fn ordered_fifo_fixture(use_journal: bool) {
    #[cfg(not(all(windows, debug_assertions)))]
    let _ = use_journal;
    let mut config = physical_config(false);
    config["niedGifFetchShadow"] = json!(true);
    config["niedGifPreparedFifo"] = json!(true);
    let config = serde_json::to_vec(&config).unwrap();
    let actor = Actor(unsafe { rq_station_runtime_open(config.as_ptr(), config.len(), 1, post) });
    assert_ne!(actor.0, 0);
    let native = super::super::session(actor.0).unwrap();
    let pending = |generation, count| {
        let deadline = Instant::now() + Duration::from_secs(6);
        loop {
            {
                let out = native.out.lock().unwrap();
                let q = out.nied_ordered.as_ref().unwrap();
                if q.generation == Some(generation) && q.pending.len() == count {
                    break;
                }
            }
            assert!(Instant::now() < deadline, "missing ready NIED FIFO batch");
            thread::sleep(Duration::from_millis(1));
        }
    };
    let command =
        |op, generation, elapsed| json!({"type":op,"generation":generation,"elapsedMs":elapsed});
    let reply = |request, generation, elapsed, body| {
        json!({"type":"nied_gif_fetch_reply","request":request,
               "generation":generation,"elapsedMs":elapsed,"body":body})
    };
    let encoded = |data: &[u8]| json!(STANDARD.encode(data));
    actor.wait();
    actor.send(&policy(1, true), T0);
    actor.send(&command("nied_gif_fetch_configure", 1, 0), T0);
    let initial = actor.wait();
    let metadata = initial["fetch"]["events"][1]["request"].as_u64().unwrap();
    let time = super::super::iso(T0 + 9 * 3600000)
        .replace('-', "/")
        .replace('T', " ");
    actor.send(
        &reply(
            metadata,
            1,
            0,
            json!(json!({"latest_time":&time[..19]}).to_string()),
        ),
        T0,
    );
    let a = actor.wait()["fetch"]["events"][0]["request"]
        .as_u64()
        .unwrap();
    #[cfg(all(windows, debug_assertions))]
    if use_journal {
        let root = std::env::temp_dir().join(format!("rq_nied_actor_journal_{}", actor.0));
        std::fs::create_dir(&root).unwrap();
        {
            let mut out = native.out.lock().unwrap();
            let queue = out.nied_ordered.as_mut().unwrap();
            assert_eq!(queue.generation, Some(1));
            let tx = native.tx.clone();
            queue.journal = Some(
                delivery_journal::Bridge::open(root.clone(), 1, move || {
                    let _ = tx.send(super::super::Command::Wake);
                })
                .unwrap(),
            );
        }
        actor.send(&reply(a, 1, 0, encoded(A)), T0 + 23);
        actor.send(&reply(a + 3, 1, 0, Value::Null), T0 + 60);
        actor.send(&reply(a + 2, 1, 0, Value::Null), T0 + 60);
        actor.send(&reply(a + 1, 1, 0, encoded(PGA_GIF)), T0 + 60);
        actor.send(&command("nied_gif_fetch_tick", 1, 2500), T0 + 2500);
        actor.send(&reply(a + 5, 1, 2500, encoded(CHRONOLOGY[2].1)), T0 + 2530);
        actor.send(&reply(a + 4, 1, 2500, encoded(B)), T0 + 2540);
        let read = |seq| {
            let deadline = Instant::now() + Duration::from_secs(6);
            loop {
                if let Some(frame) = actor.take(10) {
                    if frame["niedJournalSequence"] == seq {
                        break frame;
                    }
                    assert!(
                        frame.get("niedObservationDeliveryError").is_none(),
                        "{frame}"
                    );
                }
                assert!(
                    Instant::now() < deadline,
                    "missing actual actor journal record {seq}"
                );
                thread::sleep(Duration::from_millis(1));
            }
        };
        let first = read(1);
        assert_eq!(first["niedJournalEpoch"], 1);
        assert_eq!(first["niedPublicationRevision"], 1);
        check_rows(&first, A);
        actor.send(
            &json!({"type":"nied_gif_journal_ack","generation":2,"sequence":1}),
            T0 + 3000,
        );
        actor.send(
            &json!({"type":"nied_gif_journal_ack","generation":1,"sequence":2}),
            T0 + 3000,
        );
        assert_eq!(read(1), first);
        actor.send(
            &json!({"type":"nied_gif_journal_ack","generation":1,"sequence":1}),
            T0 + 3010,
        );
        assert_eq!(read(2)["niedPublicationRevision"], 2);
        // A full worker round followed by stop fences the unapplied suffix.
        actor.send(&command("nied_gif_fetch_stop", 2, 4500), T0 + 4540);
        pending(2, 0);
        assert!(
            native
                .out
                .lock()
                .unwrap()
                .nied_ordered
                .as_ref()
                .unwrap()
                .journal
                .is_none()
        );
        let recovery_deadline = Instant::now() + Duration::from_secs(6);
        let mut recovered = loop {
            match delivery_journal::Journal::open(&root, 1, 8 * 1024 * 1024) {
                Ok(old) => break old,
                Err(error) => {
                    assert!(Instant::now() < recovery_deadline, "{error}");
                    thread::sleep(Duration::from_millis(1));
                }
            }
        };
        assert!(recovered.head(2).is_err());
        for (seq, stamp, bytes) in [
            (2, T0, A),
            (3, T0 + 1000, B),
            (4, T0 + 2000, CHRONOLOGY[2].1),
        ] {
            let (id, data) = recovered.head(1).unwrap().unwrap();
            assert_eq!(id, seq);
            let frame = unpack_value(&data, 0).unwrap();
            assert_eq!(frame["dataTimeMs"], stamp);
            check_rows(&frame, bytes);
            recovered.ack(1, id).unwrap();
        }
        recovered.close(1).unwrap();
        drop(recovered);
        std::fs::remove_dir_all(&root).unwrap();
        return;
    }
    // Intentionally do not take any output while two equal-stamp publications
    // and a forward catch-up pass accumulate.
    actor.send(&reply(a, 1, 0, encoded(A)), T0 + 23);
    actor.send(&reply(a + 3, 1, 0, Value::Null), T0 + 60);
    actor.send(&reply(a + 2, 1, 0, Value::Null), T0 + 60);
    actor.send(&reply(a + 1, 1, 0, encoded(PGA_GIF)), T0 + 60);
    actor.send(&command("nied_gif_fetch_tick", 1, 2500), T0 + 2500);
    let third = CHRONOLOGY[2].1;
    actor.send(&reply(a + 5, 1, 2500, encoded(third)), T0 + 2530); // t2 arrives before t1
    actor.send(&reply(a + 4, 1, 2500, encoded(B)), T0 + 2540);
    pending(1, 4);
    let batches: Vec<_> = (0..4).map(|_| actor.take(10).unwrap()).collect();
    for (i, (frame, (stamp, bytes))) in batches
        .iter()
        .zip([(T0, A), (T0, A), (T0 + 1000, B), (T0 + 2000, third)])
        .enumerate()
    {
        assert_eq!(frame["generation"], 1);
        assert_eq!(frame["dataTimeMs"], stamp);
        assert_eq!(frame["niedObservationBatch"], true);
        assert_eq!(frame["niedPublicationRevision"], i + 1);
        check_rows(frame, bytes);
    }
    assert_eq!(batches[0]["physical"]["observationPublication"], false);
    assert_eq!(batches[1]["physical"]["observationPublication"], true);
    let diagnostic = actor.take(10).unwrap();
    assert!(diagnostic.get("niedObservationBatch").is_none());
    assert!(actor.take(10).is_none());
    assert!(actor.take(11).is_none() && actor.take(12).is_none());

    actor.send(&command("nied_gif_fetch_tick", 1, 3500), T0 + 3500);
    actor.send(&reply(a + 9, 1, 3500, encoded(CHRONOLOGY[3].1)), T0 + 3530);
    // Complete physical t2 after surface t3; peak may change, no row/frame.
    actor.send(&reply(a + 6, 1, 3500, encoded(PGA_GIF)), T0 + 3600);
    actor.send(&reply(a + 7, 1, 3500, Value::Null), T0 + 3610);
    actor.send(&reply(a + 8, 1, 3500, Value::Null), T0 + 3620);
    pending(1, 1);
    // Construct a stalled consumer at exactly the queue bound by cloning a
    // real queued frame. The next real GIF still goes through the worker.
    let limit = super::super::NIED_PREPARED_QUEUE_LIMIT;
    {
        let mut out = native.out.lock().unwrap();
        let q = out.nied_ordered.as_mut().unwrap();
        let prefix = q.pending.front().unwrap().clone();
        q.pending.resize(limit, prefix);
    }
    actor.send(&command("nied_gif_fetch_tick", 1, 4500), T0 + 4500);
    actor.send(&reply(a + 10, 1, 4500, encoded(CHRONOLOGY[4].1)), T0 + 4520);
    let deadline = Instant::now() + Duration::from_secs(6);
    loop {
        if native
            .out
            .lock()
            .unwrap()
            .nied_ordered
            .as_ref()
            .unwrap()
            .overflow
        {
            break;
        }
        assert!(Instant::now() < deadline, "missing explicit NIED overflow");
        thread::sleep(Duration::from_millis(1));
    }
    for _ in 0..limit {
        assert_eq!(actor.take(10).unwrap()["niedPublicationRevision"], 5);
    }
    assert_eq!(
        actor.take(10).unwrap()["niedObservationDeliveryError"],
        "nied_prepared_queue_overflow",
    );
    assert!(actor.take(10).is_none());
    actor.send(&command("nied_gif_fetch_stop", 2, 4500), T0 + 4540);
    actor.send(&reply(a + 10, 1, 4500, encoded(A)), T0 + 4550);
    pending(2, 0);
    let stopped = actor.take(10).unwrap();
    assert_eq!(stopped["status"], "disconnected");
    assert_eq!(stopped["dataTimeMs"], Value::Null);
    assert!(actor.take(10).is_none());
    let mut replay = command("nied_gif_fetch_configure", 3, 5500);
    replay["replayStartMs"] = json!(T0 - 1000);
    actor.send(&replay, T0 + 5500);
    let request = actor.wait()["fetch"]["events"][0]["request"]
        .as_u64()
        .unwrap();
    actor.send(&reply(request, 3, 5500, encoded(A)), T0 + 5520);
    pending(3, 1);
    let fresh = actor.take(10).unwrap();
    assert_eq!(fresh["generation"], 3);
    assert_eq!(fresh["dataTimeMs"], T0 - 1000);
    assert_eq!(fresh["niedObservationBatch"], true);
    // four before t3, then t3 and overflowed t4, then fresh.
    assert_eq!(fresh["niedPublicationRevision"], 7);
}

#[cfg(windows)]
#[test]
fn nied_gif_archive_existing_writer_gif_and_missing_frame_contract() {
    use std::{fs, path::PathBuf};
    let mut cfg = physical_config(true);
    cfg["niedGifFetchShadow"] = json!(true);
    cfg["niedGifArchiveProbe"] = json!(true);
    let bytes = serde_json::to_vec(&cfg).unwrap();
    let actor = Actor(unsafe { rq_station_runtime_open(bytes.as_ptr(), bytes.len(), 1, post) });
    assert_ne!(actor.0, 0);
    let root = PathBuf::from(actor.wait()["niedArchiveProbeDir"].as_str().unwrap());
    assert_eq!(
        root.parent(),
        Some(std::env::temp_dir().canonicalize().unwrap().as_path())
    );
    let t0 = 1_781_082_080_000_i64;
    let switch = |generation, elapsed| {
        json!({"type":"nied_gif_fetch_configure","generation":generation,
                              "elapsedMs":elapsed,"replayStartMs":t0})
    };
    let tick = |ms| json!({"type":"nied_gif_fetch_tick","generation":1,"elapsedMs":ms});
    let reply = |actor: &Actor, receipt: &Value, generation, elapsed, gif: Option<&[u8]>| {
        let request = receipt["fetch"]["events"][0]["request"].as_u64().unwrap();
        actor.send(
            &json!({"type":"nied_gif_fetch_reply","generation":generation,
                           "elapsedMs":elapsed,"request":request,
                           "body":gif.map(|gif| STANDARD.encode(gif))}),
            t0 + elapsed + 23,
        );
        actor.wait()
    };
    actor.send(&switch(1, 0), t0);
    assert_eq!(reply(&actor, &actor.wait(), 1, 0, Some(A))["frames"], 1);
    // Old disabled recorder keeps original bytes in its thirty-slot cache.
    assert!(fs::read_dir(&root).unwrap().next().is_none());
    actor.send(
        &json!({"type":"nied_gif_archive_probe_start","generation":1}),
        t0 + 23,
    );
    actor.wait();
    actor.send(&tick(1000), t0 + 1000);
    assert_eq!(reply(&actor, &actor.wait(), 1, 1000, None)["frames"], 1);
    actor.send(&tick(2000), t0 + 2000);
    let third = CHRONOLOGY[2].1;
    assert_eq!(
        reply(&actor, &actor.wait(), 1, 2000, Some(third))["frames"],
        2
    );
    actor.send(&switch(2, 3000), t0 + 3000); // seek replay to original raw frame
    assert_eq!(reply(&actor, &actor.wait(), 2, 3000, Some(A))["frames"], 3);
    actor.send(
        &json!({"type":"nied_gif_archive_probe_save","generation":2}),
        t0 + 3023,
    );
    actor.wait();
    let replay: Value =
        serde_json::from_slice(&fs::read(root.join("nied_replay_20260610_180120.json")).unwrap())
            .unwrap();
    assert_eq!(replay["gif_capture_count"], 2);
    assert_eq!(replay["frame_count"], 3);
    assert_eq!(replay["detection_count"], 0);
    assert_eq!(replay["epicenter_count"], 0);
    let capture = root.join("nied_capture_20260610_180120");
    let raw = capture.join("raw").join("jma_s");
    assert_eq!(fs::read(raw.join("20260610180120.jma_s.gif")).unwrap(), A);
    assert_eq!(
        fs::read(raw.join("20260610180122.jma_s.gif")).unwrap(),
        third
    );
    assert!(!raw.join("20260610180121.jma_s.gif").exists());
    let url = |key| {
        format!(
            "https://www.lmoni.bosai.go.jp/img_svr/data/map_img/RealTimeImg/jma_s/20260610/{key}.jma_s.gif"
        )
    };
    let frame = |sec, key, success| {
        json!({"type":"frame","jst":format!("2026-06-10T18:01:{sec}.000"),
        "gif_url":url(key),"success":success,"img_w":if success{352}else{0},"img_h":if success{400}else{0},
        "parsed_stations":0,"max_raw_level":-1})
    };
    assert_eq!(
        replay["frames"],
        json!([
            frame(21, "20260610180121", false),
            frame(22, "20260610180122", true),
            frame(20, "20260610180120", true),
        ])
    );
    let manifest: Value =
        serde_json::from_slice(&fs::read(capture.join("capture_manifest.json")).unwrap()).unwrap();
    assert_eq!(manifest["schemaVersion"], "nied_capture_v1");
    assert_eq!(manifest["frames"], replay["captured_gifs"]);
    assert_eq!(manifest["frames"][0]["url"], url("20260610180120"));
    assert_eq!(manifest["frames"][1]["url"], url("20260610180122"));
    assert_eq!(manifest["frames"][0]["jst"], "2026-06-10T18:01:20.000");
    assert_eq!(manifest["frames"][1]["jst"], "2026-06-10T18:01:22.000");
    assert!(actor.take(11).is_none() && actor.take(12).is_none());
}
