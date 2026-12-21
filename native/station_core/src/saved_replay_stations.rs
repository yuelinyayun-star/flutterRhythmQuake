//! Indexed station-frame scheduling on the same saved-event owner. Contents
//! remain in the existing read-only host reader and never cross this bridge.
use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};

const PUBLISH_INTERVAL: i64 = 80_000;
pub(super) const FINISH_RETRY: i64 = 100_000;

#[derive(Clone)]
pub(super) struct Frame {
    pub(super) at: i64,
    kind: String,
    pub(super) token: i64,
    identity: String,
    check_when_due: bool,
    checks: Vec<i64>,
}
pub(super) fn frames(input: &Value) -> Result<Vec<Frame>, &'static str> {
    if input.is_null() {
        return Ok(Vec::new());
    }
    input
        .as_array()
        .ok_or("invalid station index")?
        .iter()
        .map(|row| {
            let kind = row["kind"]
                .as_str()
                .filter(|kind| {
                    matches!(
                        *kind,
                        "nied" | "snet" | "kma" | "cwa" | "seisjs" | "palert" | "lpgm"
                    )
                })
                .ok_or("invalid station index")?;
            Ok(Frame {
                at: row["at"].as_i64().ok_or("invalid station index")?,
                token: row["token"]
                    .as_i64()
                    .filter(|&t| t > 0)
                    .ok_or("invalid station index")?,
                identity: row["identity"]
                    .as_str()
                    .filter(|s| !s.is_empty())
                    .ok_or("invalid station index")?
                    .to_owned(),
                kind: kind.to_owned(),
                check_when_due: row["checkWhenDue"].as_bool().unwrap_or(false),
                checks: Vec::new(),
            })
        })
        .collect()
}
pub(super) fn merge(frames: impl IntoIterator<Item = Frame>) -> Result<Vec<Frame>, &'static str> {
    let mut seen = HashMap::<(i64, String), usize>::new();
    let mut rows: Vec<Frame> = Vec::new();
    for frame in frames {
        let key = (frame.at, frame.kind.clone());
        if let Some(index) = seen.get(&key) {
            let original = &mut rows[*index];
            // Once a differing identity makes a comparison chain, the
            // original reader compares any later copy as well, even when
            // its identity matches the first source rather than the chain.
            if original.identity != frame.identity || !original.checks.is_empty() {
                if !(original.check_when_due && frame.check_when_due) {
                    return Err("conflicting station frames");
                }
                // The old linked file reader only compares differing bodies
                // upon the selected timestamp, after processing prior frames.
                original.checks.push(frame.token);
            }
            continue;
        }
        seen.insert(key, rows.len());
        rows.push(frame);
    }
    rows.sort_by_key(|row| row.at);
    Ok(rows)
}

pub(super) struct Playback {
    rows: Vec<Frame>,
    next: usize,
    reading: Option<usize>,
    started: bool,
    pending_inference: HashSet<usize>,
    current: Vec<(String, i64)>,
    published: Vec<i64>,
    publish_at: Option<i64>,
    last_publish: Option<i64>,
    output: Map<String, Value>,
}
impl Playback {
    pub(super) fn new(rows: Vec<Frame>) -> Option<Self> {
        if rows.is_empty() {
            return None;
        }
        Some(Self {
            rows,
            next: 0,
            reading: None,
            started: false,
            pending_inference: HashSet::new(),
            current: Vec::new(),
            published: Vec::new(),
            publish_at: None,
            last_publish: None,
            output: Map::new(),
        })
    }
    pub(super) fn count(&self) -> usize {
        self.rows.len()
    }
    pub(super) fn next_at(&self) -> Option<i64> {
        if self.reading.is_some() {
            return None;
        }
        self.rows.get(self.next).map(|row| row.at)
    }
    pub(super) fn publish_at(&self) -> Option<i64> {
        self.publish_at
    }
    pub(super) fn waiting_on(&self, id: usize) -> bool {
        self.reading == Some(id)
    }
    pub(super) fn busy(&self) -> bool {
        self.reading.is_some() || self.next < self.rows.len() || !self.pending_inference.is_empty()
    }
    pub(super) fn advance(&mut self, now: i64, position: i64) {
        let first = !std::mem::replace(&mut self.started, true);
        if self.publish_at.is_some_and(|due| due <= now) {
            self.publish(now);
        }
        if self.reading.is_none() {
            // Take one due list at a fixed position, as the old station
            // reader did. New elapsed frames wait for the next batch.
            let end = self.rows.partition_point(|r| r.at <= position);
            if end > self.next {
                self.reading = Some(end);
                let due = &self.rows[self.next..end];
                let mut read = json!({"id": end,
                    "tokens": due.iter().map(|f| f.token).collect::<Vec<_>>()});
                if due.iter().any(|frame| !frame.checks.is_empty()) {
                    read["checks"] = json!(due
                        .iter()
                        .filter(|frame| !frame.checks.is_empty())
                        .map(|frame| json!({"token": frame.token, "with": frame.checks}))
                        .collect::<Vec<_>>());
                }
                self.output.insert("read".into(), read);
            } else if first {
                // Legacy begins the 80ms cadence with an empty snapshot
                // if the station window has no frame at its initial position.
                self.publish(now);
            }
        }
    }
    pub(super) fn loaded(&mut self, id: usize, now: i64) {
        if !self.waiting_on(id) {
            return;
        }
        let end = self.reading.take().unwrap();
        for frame in &self.rows[self.next..end] {
            if let Some((_, current)) = self
                .current
                .iter_mut()
                .find(|(kind, _)| *kind == frame.kind)
            {
                *current = frame.token;
            } else {
                self.current.push((frame.kind.clone(), frame.token));
            }
        }
        self.next = end;
        self.pending_inference.insert(id);
        self.output.insert("accepted".into(), json!(id));
        let due = self
            .last_publish
            .map(|at| at.saturating_add(PUBLISH_INTERVAL));
        if due.is_none_or(|at| at <= now) {
            self.publish(now);
        } else {
            self.publish_at = due;
        }
    }
    pub(super) fn inferred(&mut self, id: usize) {
        self.pending_inference.remove(&id);
    }
    fn publish(&mut self, now: i64) {
        self.publish_at = None;
        self.last_publish = Some(now);
        self.published = self.current.iter().map(|(_, token)| *token).collect();
        self.output.insert("view".into(), json!(self.published));
    }
    pub(super) fn take(&mut self, request: i64) -> Option<Value> {
        if self.output.is_empty() {
            return None;
        }
        let mut fields = std::mem::take(&mut self.output);
        fields.insert("request".into(), json!(request));
        fields.insert(
            "retain".into(),
            json!(self
                .current
                .iter()
                .map(|(_, token)| *token)
                .chain(self.published.iter().copied())
                .collect::<Vec<_>>()),
        );
        Some(Value::Object(fields))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn two_indexed_imports_select_duplicate_body_reads_only_at_their_deadline() {
        let original = |check_when_due| {
            json!([
                {"at": 50,"kind": "kma","token": 1,"identity": "early","checkWhenDue": check_when_due},
                {"at": 100,"kind": "kma","token": 2,"identity": "first","checkWhenDue": check_when_due},
                {"at": 100,"kind": "kma","token": 3,"identity": "first","checkWhenDue": check_when_due},
                {"at": 100,"kind": "kma","token": 4,"identity": "different","checkWhenDue": check_when_due},
            {"at": 100,"kind": "kma","token": 5,"identity": "first","checkWhenDue": check_when_due}
            ])
        };
        assert_eq!(
            merge(frames(&original(false)).unwrap()).err(),
            Some("conflicting station frames")
        );
        let mut player = Playback::new(merge(frames(&original(true)).unwrap()).unwrap()).unwrap();
        assert_eq!(player.count(), 2);
        player.advance(50, 50);
        let first = player.take(15).unwrap();
        assert_eq!(first["read"]["tokens"], json!([1]));
        assert!(first["read"]["checks"].is_null());
        player.loaded(1, 50);
        let _ = player.take(15);
        player.advance(99, 99);
        assert!(player.take(15).is_none());
        player.advance(100, 100);
        let conflict = player.take(15).unwrap();
        assert_eq!(conflict["read"]["tokens"], json!([2]));
        assert_eq!(
            conflict["read"]["checks"],
            json!([{"token":2, "with": [4, 5]}])
        );
    }
}
