//! OBS-specific station input lifecycle. No recorder, timers, or DTO clocks.
use serde_json::{json, Value};
use std::collections::HashMap;

type Key = Vec<u16>;
type Result<T> = std::result::Result<T, String>;

#[derive(Clone, Copy)]
struct Sample {
    token: u64,
    level: i64,
    active: bool,
    strong: bool,
    rising: bool,
}

#[derive(Default)]
struct Frame {
    order: Vec<Key>,
    data: HashMap<Key, Sample>,
}

impl Frame {
    fn put(&mut self, key: Key, sample: Sample) -> Option<Sample> {
        let old = self.data.insert(key.clone(), sample);
        if old.is_none() {
            self.order.push(key);
        }
        old
    }
}

#[derive(Default)]
pub(in crate::obs_automation_policy) struct StationEdges {
    networks: HashMap<Key, Frame>,
}

fn key(input: &Value) -> Result<Key> {
    input
        .as_array()
        .ok_or("Station key required")?
        .iter()
        .map(|v| {
            v.as_u64()
                .and_then(|v| u16::try_from(v).ok())
                .ok_or_else(|| "Invalid station key".into())
        })
        .collect()
}

fn parse(input: &Value) -> Result<(Key, Sample)> {
    Ok((
        key(&input["key"])?,
        Sample {
            token: input["token"].as_u64().ok_or("Station token required")?,
            level: input["level"].as_i64().ok_or("Station level required")?,
            active: input["active"].as_bool().ok_or("Station active required")?,
            strong: input["strong"].as_bool().ok_or("Station strong required")?,
            rising: input["rising"].as_bool().ok_or("Station rising required")?,
        },
    ))
}

fn phase(old: Option<Sample>, current: Sample) -> Option<&'static str> {
    if !old.is_some_and(|s| s.active) && current.active {
        return Some(if current.strong {
            "strong"
        } else if current.rising {
            "rising"
        } else {
            "triggered"
        });
    }
    if old.is_some_and(|s| s.active) && !current.active {
        return Some("ended");
    }
    if !current.active {
        return None;
    }
    let old = old?;
    if !old.strong && current.strong {
        return Some("strong");
    }
    use std::cmp::Ordering::*;
    match current.level.cmp(&old.level) {
        Greater => Some("intensityIncreased"),
        Less => Some("intensityDecreased"),
        Equal => None,
    }
}

fn push(edges: &mut Vec<Value>, old: Option<Sample>, current: Sample) {
    if let Some(phase) = phase(old, current) {
        edges.push(json!({"phase":phase,"current":current.token,"previous":old.map(|s| s.token)}));
    }
}

impl StationEdges {
    pub(in crate::obs_automation_policy) fn apply(
        &mut self,
        step: &Value,
        op: &str,
    ) -> Result<Value> {
        let network = key(&step["network"])?;
        let mut edges = Vec::new();
        let mut retired = Vec::new();
        match op {
            "hostStationClearV1" => {
                if let Some(old) = self.networks.remove(&network) {
                    retired.extend(old.data.into_values().map(|sample| sample.token));
                }
            }
            "hostStationSampleV1" => {
                let (key, current) = parse(&step["sample"])?;
                let frame = self.networks.entry(network).or_default();
                if let Some(old) = frame.put(key, current) {
                    retired.push(old.token);
                    push(&mut edges, Some(old), current);
                }
            }
            "hostStationSnapshotV1" => {
                let mut frame = Frame::default();
                for raw in step["samples"]
                    .as_array()
                    .ok_or("Station snapshot required")?
                {
                    let (key, current) = parse(raw)?;
                    if let Some(old) = frame.put(key, current) {
                        retired.push(old.token);
                    }
                }
                if let Some(old) = self.networks.get(&network) {
                    for key in &frame.order {
                        push(&mut edges, old.data.get(key).copied(), frame.data[key]);
                    }
                    for key in &old.order {
                        let prior = old.data[key];
                        retired.push(prior.token);
                        if prior.active && !frame.data.contains_key(key) {
                            edges.push(
                                json!({"phase":"ended","current":null,"previous":prior.token}),
                            );
                        }
                    }
                }
                self.networks.insert(network, frame);
            }
            _ => return Err("Unknown station input operation".into()),
        }
        Ok(json!({"edges":edges,"retired":retired}))
    }
}
