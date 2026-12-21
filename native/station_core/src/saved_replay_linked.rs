//! Group selection and replay-clock projection, independent of the host/files.
use super::*;
use std::collections::HashSet;

pub(super) struct PlanDisplay {
    pub(super) anchor: Vec<(i64, i64)>,
    pub(super) anchor_basis: &'static str,
    pub(super) event_count: usize,
    pub(super) skipped: usize,
    pub(super) missing_anchor: bool,
    pub(super) selected_candidates: Vec<usize>,
}

type Timed = (&'static str, Vec<Report>, i64);
type Assembly = (
    &'static str,
    Vec<Report>,
    i64,
    VecDeque<(i64, Vec<Value>)>,
    Option<PlanDisplay>,
    Vec<stations::Frame>,
);
type Identity = (String, String);

fn key(value: &Value) -> Identity {
    (
        s(value, "source").to_owned(),
        s(value, "eventId").to_owned(),
    )
}

fn identity(reports: &[Report]) -> Vec<Identity> {
    let mut keys: Vec<_> = reports.iter().map(|report| key(&report.original)).collect();
    keys.sort_unstable();
    keys.dedup();
    keys
}

fn by_basis(
    engine: &Engine,
    rows: &[Report],
    capture: Option<i64>,
    basis: &'static str,
    stations: &[stations::Frame],
) -> Result<Timed, &'static str> {
    // Match the old two validations: a normal stored package has its original
    // timing order; changing clocks uses that order to break remaining ties.
    let ordered: Vec<_> = rows.iter().map(|r| r.original.clone()).collect();
    prepare_group(engine, &ordered, true, capture, Some(basis), stations)
}

fn last_by_identity(rows: impl Iterator<Item = Report>, start: Option<i64>) -> Vec<Report> {
    let mut positions = HashMap::<Identity, usize>::new();
    let mut latest = Vec::<Report>::new();
    for mut row in rows {
        let ident = key(&row.original);
        if let Some(at) = start {
            row.at = at;
        }
        if let Some(index) = positions.get(&ident) {
            latest[*index] = row;
        } else {
            positions.insert(ident, latest.len());
            latest.push(row);
        }
    }
    latest
}

pub(super) fn assemble(
    engine: &Engine,
    anchor: Timed,
    capture: Option<i64>,
    groups: &[Value],
    anchor_stations: Vec<stations::Frame>,
    repeat_import_skips: bool,
) -> Result<Assembly, &'static str> {
    let (anchor_basis, original, anchor_end) = anchor;
    let mut display = PlanDisplay {
        anchor: original
            .iter()
            .map(|r| (i(&r.original, "$token"), r.at))
            .collect(),
        anchor_basis,
        event_count: 1,
        skipped: 0,
        missing_anchor: false,
        selected_candidates: Vec::new(),
    };
    let mut viable = Vec::new();
    for (index, group) in groups.iter().enumerate() {
        let end = group["captureEndedUs"].as_i64();
        let validation = stations::frames(&group["stationFrames"]).and_then(|frames| {
            let input = group["reports"].as_array().ok_or("invalid linked group")?;
            let (_, rows, _) = prepare_group(engine, input, true, end, None, &frames)?;
            Ok((rows, end, frames))
        });
        match validation {
            Ok(group) => viable.push((index, group)),
            Err(_) => display.skipped += 1,
        }
    }

    let refs: Vec<_> = original.iter().map(|r| &r.original).collect();
    let arrival: Vec<_> = refs.iter().map(|e| e["arrivalMicros"].as_i64()).collect();
    let primary = if consistent(&refs, &arrival) {
        by_basis(engine, &original, capture, "arrival", &anchor_stations)?
    } else if anchor_basis != "manual" {
        by_basis(engine, &original, capture, "report", &anchor_stations)?
    } else {
        display.skipped = 0;
        display.missing_anchor = true;
        return Ok((
            anchor_basis,
            original,
            anchor_end,
            VecDeque::new(),
            Some(display),
            stations::merge(anchor_stations)?,
        ));
    };
    let (basis, primary_rows, anchor_end) = primary;
    let start = primary_rows[0].at;
    let primary_key = identity(&primary_rows);
    let mut seen = HashSet::from([primary_key]);
    let mut selected = vec![(primary_rows, anchor_end, anchor_stations)];
    for (index, (rows, capture, frames)) in viable {
        let key = identity(&rows);
        if seen.contains(&key) {
            continue;
        }
        match by_basis(engine, &rows, capture, basis, &frames) {
            Ok((_, rows, end)) => {
                seen.insert(key);
                if rows[0].at < anchor_end && end > start {
                    display.selected_candidates.push(index);
                    selected.push((rows, end, frames));
                }
            }
            // Old playPrepared() previews an import set and counts rejected
            // shapes again in play(). No second plan is needed to preserve the
            // visible skipped-family count of that specific entrance.
            Err(_) => display.skipped += if repeat_import_skips { 2 } else { 1 },
        }
    }

    display.event_count = selected.len();
    let mut reports = Vec::new();
    let mut expiries = Vec::new();
    let mut end = anchor_end;
    let mut station_frames = Vec::new();
    for (index, (rows, expiry, frames)) in selected.into_iter().enumerate() {
        station_frames.extend(frames);
        end = end.max(expiry);
        let latest = last_by_identity(
            rows.iter().map(|r| Report {
                original: r.original.clone(),
                sequence: r.sequence,
                at: r.at,
            }),
            None,
        );
        expiries.push((expiry, latest.into_iter().map(|r| r.original).collect()));
        if index == 0 {
            reports.extend(rows);
            continue;
        }
        let (before, after): (Vec<_>, Vec<_>) = rows.into_iter().partition(|r| r.at <= start);
        reports.extend(after);
        reports.extend(last_by_identity(before.into_iter(), Some(start)));
    }
    reports.sort_by_key(|row| row.at);
    expiries.sort_by_key(|&(at, _)| at);
    Ok((
        basis,
        reports,
        end,
        expiries.into(),
        Some(display),
        stations::merge(station_frames)?,
    ))
}
