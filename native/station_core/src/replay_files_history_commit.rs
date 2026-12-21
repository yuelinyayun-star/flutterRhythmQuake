// Windows persisted-history commit policy. The existing file owner invokes
// this planner while the original worker carries out its ordered file I/O.
use super::invalid;
use serde_json::{json, Value};
use std::{
    collections::{HashMap, HashSet},
    io,
};

fn strings(value: &Value) -> io::Result<Vec<&str>> {
    value
        .as_array()
        .ok_or_else(|| invalid("Invalid history commit list"))?
        .iter()
        .map(|v| {
            v.as_str()
                .ok_or_else(|| invalid("Invalid history commit key"))
        })
        .collect()
}
fn refs(value: &Value) -> io::Result<Vec<(&str, Vec<&str>)>> {
    value
        .as_array()
        .ok_or_else(|| invalid("Invalid history references"))?
        .iter()
        .map(|row| {
            Ok((
                row[0]
                    .as_str()
                    .ok_or_else(|| invalid("Invalid history record key"))?,
                strings(&row[1])?,
            ))
        })
        .collect()
}

pub(super) fn plan(bytes: &[u8]) -> io::Result<Vec<u8>> {
    let v: Value =
        serde_json::from_slice(bytes).map_err(|_| invalid("Invalid history commit input"))?;
    let keys = strings(&v["keys"])?;
    let result = match v["stage"].as_str() {
        Some("index") => {
            let mut index = Vec::new();
            if v["unresolved"] == true {
                let mut seen = HashSet::new();
                for rows in [&v["latest"], &v["persisted"], &v["keys"]] {
                    if !rows.is_null() {
                        for key in strings(rows)? {
                            if seen.insert(key) {
                                index.push(key);
                            }
                        }
                    }
                }
            } else {
                index = keys;
            }
            let index = json!(index);
            json!({"index": index, "write": index != v["persisted"]})
        }
        Some("prune") => {
            let current = refs(&v["current"])?;
            let previous = refs(&v["previous"])?;
            let receipt = v["receipt"]
                .as_object()
                .ok_or_else(|| invalid("Invalid history receipts"))?;
            let live = v["live"]
                .as_object()
                .ok_or_else(|| invalid("Invalid live receipts"))?;
            let mut keep: HashSet<_> = keys.into_iter().collect();
            for (key, _) in &current {
                if receipt.get(*key) != live.get(*key) {
                    keep.insert(key);
                }
            }
            let topology: HashMap<_, _> =
                current.iter().map(|(key, frames)| (*key, frames)).collect();
            let mut keep_frames = HashSet::new();
            for key in &keep {
                let frames = topology
                    .get(key)
                    .ok_or_else(|| invalid("Missing history record references"))?;
                keep_frames.extend(frames.iter().copied());
            }
            let records: Vec<_> = previous
                .iter()
                .filter(|(key, _)| !keep.contains(key))
                .map(|(key, _)| *key)
                .collect();
            let mut seen = HashSet::new();
            let frames: Vec<_> = previous
                .iter()
                .flat_map(|(_, frames)| frames)
                .copied()
                .filter(|frame| !keep_frames.contains(frame) && seen.insert(*frame))
                .collect();
            json!({"removeRecords":records, "removeFrames":frames,"keepFrames":keep_frames})
        }
        _ => return Err(invalid("Unknown history commit stage")),
    };
    serde_json::to_vec(&result).map_err(|_| invalid("Invalid history commit result"))
}

#[cfg(test)]
mod tests {
    use super::*;
    fn run(value: Value) -> Value {
        serde_json::from_slice(&plan(&serde_json::to_vec(&value).unwrap()).unwrap()).unwrap()
    }
    #[test]
    fn unchanged_index_and_partial_restore_keep_order() {
        assert_eq!(
            run(json!({"stage":"index","keys":["new"],"persisted":["new"]})),
            json!({"index":["new"],"write":false})
        );
        assert_eq!(
            run(
                json!({"stage":"index","unresolved":true,"keys":["new","prior"],"persisted":["prior","shared"],"latest":["external","shared"]})
            ),
            json!({"index":["external","shared","prior","new"],"write":true})
        );
    }
    #[test]
    fn concurrent_receipt_and_shared_frames_survive_stale_snapshot() {
        let result = run(
            json!({"stage":"prune","keys":["keep"],"current":[["keep",["stable","shared"]],["fresh",["rescue"]],["drop",["old","shared"]]],
            "previous":[["drop",["old","shared"]],["fresh",["rescue"]]],"receipt":{"fresh":7},"live":{"fresh":8}}),
        );
        assert_eq!(result["removeRecords"], json!(["drop"]));
        assert_eq!(result["removeFrames"], json!(["old"]));
        assert_eq!(
            strings(&result["keepFrames"])
                .unwrap()
                .into_iter()
                .collect::<HashSet<_>>(),
            HashSet::from(["stable", "shared", "rescue"])
        );
    }
}
