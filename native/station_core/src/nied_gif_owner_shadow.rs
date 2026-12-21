//! Test-only NIED GIF branch of the existing station source owner.
//! Opt-in loopback transport and detector only; no production bridge or effects.
use crate::{
    decode_sample,
    nied_gif_sample::{
        background_physical_position, physical_value, select_background_shindo_pixel,
    },
    MAX_INPUT,
};
use base64::{engine::general_purpose::STANDARD, Engine as _};
use serde_json::{json, Value};
use std::collections::HashSet;

#[cfg(all(test, windows))]
#[path = "nied_gif_archive_probe.rs"]
mod archive_probe;
#[path = "nied_gif_fetch_shadow.rs"]
mod fetch;

#[cfg(all(windows, debug_assertions))]
#[path = "nied_delivery_journal.rs"]
pub(super) mod delivery_journal;

pub(super) const KIND: &str = "nied_gif_shadow";
const DIMS: [u32; 2] = [352, 400];
const MAX_STATIONS: usize = 20_000;
const MAX_STAMP_MS: i64 = 253_402_300_799_999;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Transition {
    Initial,
    Contiguous,
    Gap { missing: u64, stale: bool },
    ReplayRewind,
    ReplaySeek,
}

impl Transition {
    // This reports timing at the current migration boundary. No KA history
    // lives here yet, so reporting a rewind is not itself a KA reset.
    fn view(self) -> Value {
        match self {
            Self::Initial => json!({"kind":"initial"}),
            Self::Contiguous => json!({"kind":"contiguous"}),
            Self::Gap { missing, stale } => {
                json!({"kind":"gap","missingFrames":missing,"stale":stale})
            }
            Self::ReplayRewind => json!({"kind":"replayRewind"}),
            Self::ReplaySeek => json!({"kind":"replaySeek"}),
        }
    }
}

pub(super) enum Update {
    Frame { stamp: i64 },
    Seek,
    PhysicalPublish,
    PhysicalNoPublish,
    TransportEffects,
    FetchFrames { stamp: i64, count: u64 },
    FetchStopped,
}

pub(super) struct Shadow {
    replay: bool,
    generation: u64,
    previous: Option<i64>,
    station_ids: Vec<String>,
    coords: Vec<i64>,
    pixels: Vec<u64>,
    rows: Vec<Value>,
    transition: Option<Transition>,
    physical: Option<Physical>,
    fetch: Option<fetch::Fetch>,
    #[cfg(windows)]
    http_trace: Option<std::collections::VecDeque<Value>>,
    publication_revision: u64,
    surface_count: u64,
    ordered_prepared: Option<Vec<Value>>,
    #[cfg(all(windows, debug_assertions))]
    detection_lab: Option<crate::nied_detection_state::gif_lab::GifDetectionLab>,
    #[cfg(all(windows, debug_assertions))]
    detection_archive_eligible: bool,
    #[cfg(all(windows, debug_assertions))]
    detection_archive: Option<crate::replay_log::NiedArchiveProducer>,
    #[cfg(all(test, windows))]
    archive_probe: Option<archive_probe::Probe>,
}

#[cfg(test)]
#[path = "nied_gif_owner_shadow_tests.rs"]
mod tests;

impl Shadow {
    pub(super) fn open(settings: &Value) -> Option<Self> {
        if settings["kind"] != KIND
            || settings["testing"] != true
            || settings["preparedTree"] != true
            || settings["niedGifShadow"] != true
        {
            return None;
        }
        #[cfg(not(all(windows, debug_assertions)))]
        if !settings["niedGifDetectionLab"].is_null()
            || settings["niedGifDetectionArchive"] == true
        {
            return None;
        }
        let cat = settings["niedGifCatalogue"].as_array()?;
        if cat.is_empty() || cat.len() > MAX_STATIONS {
            return None;
        }
        let mut ids = HashSet::with_capacity(cat.len());
        let mut station_ids = Vec::with_capacity(cat.len());
        let mut coords = Vec::with_capacity(cat.len() * 2);
        for record in cat {
            let fields = record.as_array()?;
            let [code, px, py] = fields.as_slice() else {
                return None;
            };
            let code = code.as_str().filter(|x| !x.is_empty() && x.len() <= 64)?;
            if !ids.insert(code) {
                return None;
            }
            station_ids.push(code.to_owned());
            coords.extend([px.as_i64()?, py.as_i64()?]);
        }
        #[cfg(all(windows, debug_assertions))]
        let detection_lab = if !settings["niedGifDetectionLab"].is_null() {
            if settings["niedGifPreparedFifo"] != true
                || settings["niedGifLoopbackHttpShadow"] != true
                || settings["niedGifFetchShadow"] != true
                || settings["niedGifPhysicalShadow"] != true
                || !settings["niedGifLoopbackPort"].as_u64().is_some_and(|p| (1024..=65535).contains(&p))
            {
                return None;
            }
            Some(crate::nied_detection_state::gif_lab::GifDetectionLab::open(settings, &station_ids)?)
        } else {
            None
        };
        #[cfg(all(windows, debug_assertions))]
        let detection_archive_eligible = settings["niedGifDetectionArchive"] == true && settings["niedGifJournalRoot"].is_null();
        #[cfg(all(windows, debug_assertions))]
        let detection_archive = if detection_archive_eligible {
            detection_lab.as_ref()?;
            Self::archive_lease(&settings["niedArchiveTicket"])?
        } else {
            None
        };
        Some(Self {
            #[cfg(all(windows, debug_assertions))]
            detection_lab,
            #[cfg(all(windows, debug_assertions))]
            detection_archive_eligible,
            #[cfg(all(windows, debug_assertions))]
            detection_archive,
            replay: settings["niedGifReplay"] == true,
            generation: 1,
            previous: None,
            station_ids,
            coords,
            pixels: vec![0; cat.len()],
            rows: Vec::with_capacity(cat.len()),
            transition: None,
            physical: (settings["niedGifPhysicalShadow"] == true).then(|| Physical::new(cat.len())),
            fetch: (settings["niedGifPhysicalShadow"] == true
                && settings["niedGifFetchShadow"] == true)
                .then(fetch::Fetch::default),
            #[cfg(windows)]
            http_trace: (settings["niedGifPhysicalShadow"] == true
                && settings["niedGifFetchShadow"] == true
                && settings["niedGifLoopbackHttpShadow"] == true
                && settings["niedGifLoopbackPort"]
                    .as_u64()
                    .is_some_and(|p| (1024..=65535).contains(&p)))
            .then(std::collections::VecDeque::new),
            publication_revision: 0,
            surface_count: 0,
            ordered_prepared: (settings["niedGifPhysicalShadow"] == true
                && settings["niedGifFetchShadow"] == true
                && settings["niedGifPreparedFifo"] == true)
                .then(Vec::new),
            #[cfg(all(test, windows))]
            archive_probe: (settings["niedGifArchiveProbe"] == true)
                .then(archive_probe::Probe::open)
                .flatten(),
        })
    }

    pub(super) fn project(&self) -> Value {
        let mut view = json!({"generation":self.generation,"stations":self.rows,
                             "transition":self.transition.map(Transition::view)});
        if let Some(physical) = &self.physical {
            view["physical"] = physical.project(&self.station_ids, self.previous.is_some());
        }
        if let Some(fetch) = &self.fetch {
            view["fetch"] = fetch.view();
        }
        #[cfg(windows)]
        if let Some(trace) = &self.http_trace {
            view["niedHttp"] = json!(trace);
            view["niedPublicationRevision"] = json!(self.publication_revision);
        }
        #[cfg(all(test, windows))]
        if let Some(archive) = &self.archive_probe {
            view["niedArchiveProbeDir"] = json!(archive.path());
        }
        view
    }

    #[cfg(windows)]
    pub(super) fn local_http_running(&self) -> bool {
        self.fetch.as_ref().is_some_and(fetch::Fetch::is_running)
    }
    #[cfg(windows)]
    pub(super) fn has_local_http(&self) -> bool {
        self.http_trace.is_some()
    }

    #[cfg(windows)]
    pub(super) fn local_http_state(&self) -> Option<(u64, u64, i64, Vec<Value>)> {
        self.http_trace.as_ref()?;
        Some(self.fetch.as_ref()?.local_http_state())
    }

    #[cfg(windows)]
    pub(super) fn note_local_http(&mut self, elapsed: i64, mut event: Value) {
        if let Some(trace) = &mut self.http_trace {
            if trace.len() == 128 {
                trace.pop_front();
            }
            event["elapsedMs"] = json!(elapsed);
            trace.push_back(event);
        }
    }

    pub(super) fn has_ordered_prepared(&self) -> bool {
        self.ordered_prepared.is_some()
    }

    pub(super) fn drain_ordered_prepared(&mut self) -> (u64, Vec<Value>) {
        (
            self.generation,
            self.ordered_prepared
                .as_mut()
                .map(std::mem::take)
                .unwrap_or_default(),
        )
    }

    #[cfg(all(windows, debug_assertions))]
    fn archive_lease(ticket: &Value) -> Option<Option<crate::replay_log::NiedArchiveProducer>> {
        if ticket.is_null() {
            return Some(None);
        }
        let id = ticket["owner"].as_u64()?;
        let generation = ticket["generation"].as_u64()?;
        crate::replay_log::NiedArchiveProducer::bind(id, generation).map(Some)
    }

    #[cfg(all(windows, debug_assertions))]
    fn archive_detection(
        lease: Option<&crate::replay_log::NiedArchiveProducer>,
        output: &mut Value,
    ) {
        let Some(lease) = lease else { return; };
        let Some(records) = output["archiveIntents"].as_array() else { return; };
        let total = records.len();
        let accepted = records.iter().filter(|r| lease.append_type3(r)).count();
        // Enqueued, not persisted. The logger stop barrier is the persistence
        // acknowledgment; the writer may drop a stale recording-generation.
        output["niedArchiveQueued"] = json!(accepted);
        if total != accepted {
            output["niedArchiveEnqueueFailures"] = json!(total - accepted);
        }
    }

    #[cfg(all(windows, debug_assertions))]
    pub(super) fn detection_deadline(&self) -> Option<std::time::Instant> {
        self.detection_lab.as_ref()?.deadline()
    }

    #[cfg(all(windows, debug_assertions))]
    pub(super) fn advance_detection(&mut self, at: std::time::Instant) -> bool {
        let (Some(lab), Some(rows)) = (&mut self.detection_lab, &mut self.ordered_prepared) else {
            return false;
        };
        let mut detection = match lab.advance(at) {
            Ok(Some(v)) => v,
            Ok(None) => return false,
            Err(()) => json!({"error":"nied_detection_lab_rejected"}),
        };
        Self::archive_detection(self.detection_archive.as_ref(), &mut detection);
        rows.push(json!({"generation":self.generation,"kind":KIND,"source":"nied",
            "niedDetectionOnly":true, "niedDetectionLab":detection}));
        true
    }

    fn record_observation_publication(&mut self) -> u64 {
        self.publication_revision += 1;
        if let (Some(rows), Some(stamp), Some(physical)) =
            (&mut self.ordered_prepared, self.previous, &self.physical)
        {
            // Hold exact observation state at this publication. A single
            // catch-up input may produce several distinct station batches.
            let mut publication = json!({
                "generation":self.generation, "kind":KIND, "source":"nied",
                "status":"connected", "dataTimeMs":stamp, "dataTime":super::iso(stamp),
                "receivedAt":physical.surface_receipt.map(super::iso), "frames":self.surface_count,
                "transition":self.transition.map(Transition::view), "stations":self.rows,
                "physical":physical.project(&self.station_ids, true),
                "niedObservationBatch":true, "niedPublicationRevision":self.publication_revision,
            });
            #[cfg(all(windows, debug_assertions))]
            if let Some(lab) = &mut self.detection_lab {
                let mut detection = lab.accept(
                    &self.rows, stamp, std::time::Instant::now(), physical.observation_publication,
                ).unwrap_or_else(|()| json!({"error":"nied_detection_lab_rejected"}));
                if !detection["srevSources"].is_null() && lab.solve_enabled() {
                    let p = self.physical.as_mut().unwrap();
                    p.for_inference = detection["srevSources"].as_array().is_some_and(|rows| !rows.is_empty());
                    if self.replay && !p.for_inference { p.clear_peaks(); }
                }
                Self::archive_detection(self.detection_archive.as_ref(), &mut detection);
                publication["niedDetectionLab"] = detection;
            }
            rows.push(publication);
        }
        self.publication_revision
    }

    fn reset_for_fetch(&mut self, generation: u64, replay: bool) {
        self.generation = generation;
        self.replay = replay;
        #[cfg(all(windows, debug_assertions))]
        if let Some(lab) = &mut self.detection_lab { lab.reset(); }
        if let Some(pending) = &mut self.ordered_prepared {
            pending.clear();
        }
        self.previous = None;
        self.rows.clear();
        self.transition = None;
        if let Some(physical) = &mut self.physical {
            physical.restart_requests();
        }
    }

    pub(super) fn input(&mut self, body: &Value, received: i64) -> Option<Update> {
        if let Some(op) = body["type"]
            .as_str()
            .filter(|op| op.starts_with("nied_gif_fetch_"))
        {
            let mut fetch = self.fetch.take()?;
            let result = fetch.command(op, body, received, self);
            self.fetch = Some(fetch);
            return result;
        }
        let generation = body["generation"].as_u64()?;
        #[cfg(all(windows, debug_assertions))]
        if generation == self.generation && body["type"] == "nied_gif_detection_archive" {
            if !self.detection_archive_eligible {
                return None;
            }
            // Revocation is fail-closed: a superseded or invalid ticket
            // detaches the previous generation rather than retaining it.
            self.detection_archive = Self::archive_lease(&body["ticket"]).flatten();
            return Some(Update::TransportEffects);
        }
        #[cfg(all(windows, debug_assertions))]
        if generation == self.generation && body["type"] == "nied_gif_detection_settings" {
            let lab = self.detection_lab.as_mut()?;
            let solve = body["solve"].as_bool()?;
            lab.configure(body["sensitivity"].as_i64()?, solve);
            if !solve {
                let p = self.physical.as_mut()?;
                p.for_inference = false;
                if self.replay { p.clear_peaks(); }
            }
            return Some(Update::TransportEffects);
        }
        #[cfg(all(test, windows))]
        if generation == self.generation {
            if body["type"] == "nied_gif_archive_probe_start" {
                return self
                    .archive_probe
                    .as_ref()?
                    .start(self.previous.unwrap_or(received))
                    .then_some(Update::TransportEffects);
            }
            if body["type"] == "nied_gif_archive_probe_save" {
                return self
                    .archive_probe
                    .as_ref()?
                    .save()
                    .then_some(Update::TransportEffects);
            }
        }
        match body["type"].as_str()? {
            "nied_gif_replay_seek" if self.replay && generation > self.generation => {
                self.generation = generation;
                self.previous = None;
                self.rows.clear();
                self.transition = Some(Transition::ReplaySeek);
                if let Some(physical) = &mut self.physical {
                    physical.restart_requests();
                }
                return Some(Update::Seek);
            }
            _ if generation != self.generation => return None,
            "nied_gif_surface" => {}
            op => {
                return self.physical.as_mut()?.input(
                    op,
                    body,
                    self.replay,
                    self.previous,
                    &self.coords,
                    &mut self.pixels,
                );
            }
        }
        let stamp = body["dataTimeMs"]
            .as_i64()
            .filter(|t| (0..=MAX_STAMP_MS).contains(t))?;
        let transition = self.transition_for(stamp)?;
        if !sample_gif(&body["gifBase64"], &self.coords, &mut self.pixels) {
            return None;
        }
        // Commit only after a complete successful decode. A malformed newer
        // frame must not advance the watermark or clear the previous view.
        self.rows.clear();
        self.rows.extend(
            self.station_ids
                .iter()
                .zip(&self.pixels)
                .map(|(id, pixel)| {
                    let selected = select_background_shindo_pixel(*pixel);
                    let (position, shindo) = match selected.kind {
                        1 => {
                            // Dart Double.compareTo/clamp considers -0 below +0.
                            let p = if selected.value == 0.0 {
                                0.0
                            } else {
                                selected.value.clamp(0., 1.)
                            };
                            (Some(p), Some(10.0 * p - 3.0))
                        }
                        2 => (None, Some(selected.value)),
                        _ => (None, None),
                    };
                    let reason = match selected.missing_reason {
                        1 => Some("pixel_transparent"),
                        2 => Some("pixel_undecodable"),
                        3 => Some("pixel_out_of_bounds"),
                        _ => None,
                    };
                    json!({"id":id,"colorPosition":position,"shindo":shindo,
                   "selectionKind":selected.kind,"pixelQuality":selected.pixel_quality,
                   "missingReason":reason})
                }),
        );
        self.previous = Some(stamp);
        self.surface_count += 1;
        self.transition = Some(transition);
        if let Some(physical) = &mut self.physical {
            physical.surface_receipt = Some(received);
            physical.observation_publication = false;
        }
        Some(Update::Frame { stamp })
    }

    fn transition_for(&self, stamp: i64) -> Option<Transition> {
        let Some(previous) = self.previous else {
            return Some(Transition::Initial);
        };
        let diff = stamp - previous;
        if diff == 0 || (diff < 0 && !self.replay) {
            return None;
        }
        if diff < 0 {
            return Some(Transition::ReplayRewind);
        }
        if diff <= 1500 {
            return Some(Transition::Contiguous);
        }
        Some(Transition::Gap {
            missing: (((diff + 500) / 1000) as u64 - 1).min(60),
            stale: diff > 10000,
        })
    }
}

fn sample_gif(encoded: &Value, coords: &[i64], pixels: &mut [u64]) -> bool {
    let Some(encoded) = encoded.as_str() else {
        return false;
    };
    if encoded.len() > MAX_INPUT.div_ceil(3) * 4 {
        return false;
    }
    let Ok(bytes) = STANDARD.decode(encoded) else {
        return false;
    };
    if bytes.len() > MAX_INPUT || !(bytes.starts_with(b"GIF89a") || bytes.starts_with(b"GIF87a")) {
        return false;
    }
    let mut dims = [0; 2];
    decode_sample(&bytes, coords, pixels, &mut dims) == 0 && dims == DIMS
}

const OFFSETS: [f64; 3] = [2.0, 3.0, 4.0];

#[derive(Clone, Copy)]
struct PendingPhysical {
    request: u64,
    stamp: i64,
    receipt: i64,
    for_inference: bool,
}

#[derive(Clone, Copy, Default)]
enum LaneObservation {
    #[default]
    Unset,
    Value {
        position: f64,
        value: f64,
        stamp: i64,
        receipt: i64,
    },
    MissingLayer,
    MissingPixel,
}
impl LaneObservation {
    fn project(self) -> Value {
        match self {
            Self::Unset => Value::Null,
            Self::MissingLayer => json!({"qualityFlag":"layer_missing"}),
            Self::MissingPixel => json!({"qualityFlag":"pixel_undecodable"}),
            Self::Value {
                position,
                value,
                stamp,
                receipt,
            } => json!({
                "colorPosition":position,"value":value,"dataTimeMs":stamp,"receivedAtMs":receipt,
            }),
        }
    }
}

struct Physical {
    for_inference: bool,
    request_sequence: u64,
    in_flight: Option<PendingPhysical>,
    surface_receipt: Option<i64>,
    peak_stamp: Option<i64>,
    peaks: [Option<f64>; 3],
    stations: Vec<[LaneObservation; 3]>,
    observation_publication: bool,
}

impl Physical {
    fn new(count: usize) -> Self {
        Self {
            for_inference: false,
            request_sequence: 0,
            in_flight: None,
            surface_receipt: None,
            peak_stamp: None,
            peaks: [None; 3],
            stations: vec![[LaneObservation::Unset; 3]; count],
            observation_publication: false,
        }
    }

    fn clear_peaks(&mut self) {
        self.peaks = [None; 3];
        self.peak_stamp = None;
    }

    fn restart_requests(&mut self) {
        // Replay seek reconfigures the monitor, not the station catalogue.
        self.surface_receipt = None;
        self.clear_peaks();
        self.in_flight = None;
        self.request_sequence = 0;
        self.observation_publication = false;
    }

    fn input(
        &mut self,
        op: &str,
        body: &Value,
        replay: bool,
        surface_stamp: Option<i64>,
        coords: &[i64],
        pixels: &mut [u64],
    ) -> Option<Update> {
        match op {
            "nied_gif_physical_policy" => {
                self.for_inference = body["forInference"].as_bool()?;
                if replay && !self.for_inference {
                    self.clear_peaks();
                }
                Some(Update::PhysicalNoPublish)
            }
            "nied_gif_physical_begin" => {
                let request = body["request"].as_u64()?;
                let stamp = body["dataTimeMs"].as_i64()?;
                if (replay && !self.for_inference)
                    || self.in_flight.is_some()
                    || request <= self.request_sequence
                    || Some(stamp) != surface_stamp
                {
                    return None;
                }
                self.in_flight = Some(PendingPhysical {
                    request,
                    stamp,
                    receipt: self.surface_receipt?,
                    for_inference: self.for_inference,
                });
                self.request_sequence = request;
                Some(Update::PhysicalNoPublish)
            }
            "nied_gif_physical_end" => {
                let pending = self.in_flight?;
                if body["request"].as_u64()? != pending.request {
                    return None;
                }
                // Explicit I/O failures/missing responses are null; invalid
                // encoded GIFs act like a background scan failure for that lane.
                let layers: &[Value; 3] = body["layers"].as_array()?.as_slice().try_into().ok()?;
                if layers.iter().any(|x| !x.is_string() && !x.is_null()) {
                    return None;
                }
                self.in_flight = None;
                if replay && !self.for_inference {
                    return Some(Update::PhysicalNoPublish);
                }
                let apply_stations = pending.for_inference
                    && self.for_inference
                    && Some(pending.stamp) == surface_stamp;
                self.peaks = [None; 3];
                self.peak_stamp = Some(pending.stamp);
                for (lane, (gif, offset)) in layers.iter().zip(OFFSETS).enumerate() {
                    if !sample_gif(gif, coords, pixels) {
                        if apply_stations {
                            for row in &mut self.stations {
                                row[lane] = LaneObservation::MissingLayer;
                            }
                        }
                        continue;
                    }
                    // Running surface writes the same source stamp to every
                    // configured station, so no station can be ahead here.
                    let mut peak: Option<f64> = None;
                    for (row, pixel) in self.stations.iter_mut().zip(pixels.iter().copied()) {
                        let position = background_physical_position(pixel);
                        if let Some(p) = position {
                            peak = Some(peak.map_or(p, |current| current.max(p)));
                            if apply_stations {
                                let (position, value) = physical_value(p, offset);
                                row[lane] = LaneObservation::Value {
                                    position,
                                    value,
                                    stamp: pending.stamp,
                                    receipt: pending.receipt,
                                };
                            }
                        } else if apply_stations {
                            row[lane] = LaneObservation::MissingPixel;
                        }
                    }
                    self.peaks[lane] = peak.map(|p| physical_value(p, offset).1);
                }
                if apply_stations {
                    self.observation_publication = true;
                    Some(Update::PhysicalPublish)
                } else {
                    // The legacy monitor exposes peaks on the next publication;
                    // updating its cache does not publish a station frame.
                    Some(Update::PhysicalNoPublish)
                }
            }
            _ => None,
        }
    }

    fn project(&self, ids: &[String], has_surface: bool) -> Value {
        let mut rows = Vec::new();
        if has_surface {
            rows.extend(ids.iter().zip(&self.stations).map(|(id, lanes)| json!({
                "id":id,"pga":lanes[0].project(),"pgv":lanes[1].project(),"pgd":lanes[2].project(),
            })));
        }
        json!({
            "motionDataTimeMs":self.peak_stamp,
            "motionPeaks":{"pga":self.peaks[0],"pgv":self.peaks[1],"pgd":self.peaks[2]},
            "observationPublication":self.observation_publication,
            "stations":rows,
        })
    }
}
