#[path = "typhoon_snapshot.rs"]
mod snapshot;
use serde_json::{json, Value};
use std::collections::{BTreeMap, BTreeSet};

// Indices identify original host DTOs. Never recreate them or change their fields.
fn index(value: &Value, name: &'static str) -> Result<BTreeMap<String, usize>, &'static str> {
    value
        .as_array()
        .ok_or("missing source rows")?
        .iter()
        .enumerate()
        .map(|(i, row)| row.as_str().map(|id| (id.to_string(), i)).ok_or(name))
        .collect()
}

pub(super) fn fallback(value: &Value) -> Result<Value, &'static str> {
    let Some(primary) = value.get("primary").filter(|p| !p.is_null()) else {
        let backup = value["backup"].as_array().ok_or("missing backup rows")?;
        let previous = value["previous"]
            .as_array()
            .ok_or("missing previous rows")?;
        let retain = backup.is_empty() && !previous.is_empty();
        return Ok(
            json!({"pick": if retain {"previous"} else {"backup"}, "complete": !retain,
            "fromJian":true}),
        );
    };
    if primary["complete"].as_bool() == Some(true) || value["backup"].is_null() {
        return Ok(json!({"pick":"primary"}));
    }
    let ids: BTreeSet<_> = primary["activeIds"]
        .as_array()
        .ok_or("missing active IDs")?
        .iter()
        .map(|id| id.as_str().ok_or("invalid active ID"))
        .collect::<Result<_, _>>()?;
    let backup = index(&value["backup"], "invalid backup ID")?;
    let primary_rows = primary["rows"].as_array().ok_or("missing primary rows")?;
    let verified: BTreeSet<_> = primary["verifiedStringIds"]
        .as_array()
        .ok_or("missing actual string IDs")?
        .iter()
        .map(|id| id.as_str().ok_or("invalid verified ID"))
        .collect::<Result<_, _>>()?;
    let selected: BTreeMap<_, _> = backup
        .iter()
        .filter(|(id, _)| ids.contains(id.as_str()))
        .collect();
    if selected.is_empty() {
        return Ok(json!({"pick":"primary"}));
    }
    let mut rows: Vec<(&str, Value)> = selected
        .iter()
        .map(|(id, i)| (id.as_str(), json!({"source":"backup","index":i})))
        .collect();
    for (i, id) in primary_rows.iter().enumerate() {
        let id = id.as_str().ok_or("invalid primary ID")?;
        if !selected.contains_key(&id.to_string()) {
            rows.push((id, json!({"source":"primary","index":i})));
        }
    }
    rows.sort_by(|a, b| a.0.cmp(b.0));
    let complete = ids
        .iter()
        .all(|id| selected.contains_key(&id.to_string()) || verified.contains(id));
    Ok(
        json!({"pick":"merged","rows":rows.into_iter().map(|(_, row)|row).collect::<Vec<_>>(),
        "complete":complete,"fromJian":true}),
    )
}

#[derive(Default)]
pub(super) struct Poll {
    running: bool,
    generation: u32,
    revision: u32,
    fetching: Option<u32>,
    interval_us: i64,
}

impl Poll {
    fn commit_snapshot(
        &mut self,
        complete: bool,
        from_jian: bool,
        nonempty: bool,
    ) -> Result<Value, &'static str> {
        self.revision = self
            .revision
            .checked_add(1)
            .ok_or("poll revisions exhausted")?;
        let cache = if from_jian {
            "none"
        } else if complete && nonempty {
            "save"
        } else {
            "remove"
        };
        Ok(json!({"publish":true,"revision":self.revision,"cache":cache}))
    }

    pub(super) fn dispatch(&mut self, v: &Value) -> Result<Value, &'static str> {
        let epoch = v["generation"].as_u64();
        let current = epoch == Some(self.generation as u64);
        let same_fetch = epoch.is_some() && self.fetching.map(u64::from) == epoch;
        match v["step"].as_str() {
            Some("snapshot") => {
                if let Some(guard) = v.get("scopeGeneration").filter(|v| !v.is_null()) {
                    if guard.as_u64() != Some(u64::from(self.generation)) || !same_fetch {
                        return Ok(json!({"do":"retired"}));
                    }
                }
                let mut out = snapshot::snapshot(v)?;
                if !v["scopeGeneration"].is_null() && out["do"] == "render" {
                    let complete = out["complete"].as_bool() == Some(true);
                    let jian = out["jian"].as_bool() == Some(true);
                    let nonempty = out["rows"].as_array().is_some_and(|rows| !rows.is_empty());
                    out["commit"] = self.commit_snapshot(complete, jian, nonempty)?;
                }
                Ok(out)
            }
            Some("start") => {
                let interval = v["intervalUs"].as_i64().unwrap_or(300_000_000).max(0);
                if !(0..=(1_i64 << 53) - 1).contains(&interval) {
                    return Err("invalid poll interval");
                }
                self.generation = self
                    .generation
                    .checked_add(1)
                    .ok_or("poll generations exhausted")?;
                self.running = true;
                self.interval_us = interval;
                Ok(
                    json!({"generation":self.generation,"revision":self.revision,"readCache":true,"cancelTimer":true,"snapshotV":1}),
                )
            }
            Some("stop") => {
                self.generation = self
                    .generation
                    .checked_add(1)
                    .ok_or("poll generations exhausted")?;
                self.running = false;
                Ok(json!({"generation":self.generation,"cancelTimer":true,
                    "clearState": v["clearState"].as_bool()==Some(true)}))
            }
            Some("cacheRead") => {
                let age = v["ageUs"].as_i64();
                let fresh = age.is_some_and(|delta| (0..=3_600_000_000).contains(&delta));
                Ok(
                    json!({"publish": current && fresh && v["revision"].as_u64()==Some(self.revision as u64),
                    "refresh": current }),
                )
            }
            Some("begin") => {
                if !current || same_fetch {
                    return Ok(json!({"fetch":false}));
                }
                // Manual refresh when stopped is valid; it just has no reschedule.
                self.fetching = Some(self.generation);
                Ok(json!({"fetch":true,"cancelTimer":true,"generation":self.generation}))
            }
            Some("completed") => {
                if !current || !same_fetch {
                    return Ok(json!({"publish":false}));
                }
                self.commit_snapshot(
                    v["complete"].as_bool() == Some(true),
                    v["fromJian"].as_bool() == Some(true),
                    v["nonempty"].as_bool() == Some(true),
                )
            }
            Some("cacheWrite") => Ok(json!({"allowed": current})),
            Some("finish") => {
                if same_fetch {
                    self.fetching = None;
                }
                let delay = (current && same_fetch && self.running).then(|| {
                    if v["complete"].as_bool() == Some(true) {
                        self.interval_us
                    } else {
                        30_000_000
                    }
                });
                Ok(json!({"scheduleAfterUs": delay}))
            }
            _ => Err("unknown typhoon poll step"),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fallback_keeps_original_dto_choices_and_old_string_id_rule() {
        let document = json!({
          "primary":{"complete":false,"rows":["202627","202625"],
             "activeIds":["202625","202626","202627"],"verifiedStringIds":["202627"]},
          "backup":["202624","202625","202625","202626"],"previous":[]
        });
        assert_eq!(
            fallback(&document).unwrap(),
            json!({
              "pick":"merged","complete":true,"fromJian":true,
              "rows":[{"source":"backup","index":2},{"source":"backup","index":3},
                      {"source":"primary","index":0}]
            })
        );
        let mut numeric = document.clone();
        numeric["primary"]["verifiedStringIds"] = json!([]);
        assert_eq!(fallback(&numeric).unwrap()["complete"], false);
        assert_eq!(
            fallback(&json!({"primary":null,"backup":[],"previous":["202625"]})).unwrap(),
            json!({"pick":"previous","complete":false,"fromJian":true})
        );
        assert_eq!(
            fallback(&json!({"primary":{"complete":true},"backup":null})).unwrap(),
            json!({"pick":"primary"})
        );
    }

    #[test]
    fn stop_and_restart_reject_older_results_and_keep_retry_delay() {
        let mut poll = Poll::default();
        let send = |p: &mut Poll, v: Value| p.dispatch(&v).unwrap();
        assert_eq!(send(&mut poll, json!({"step":"start"}))["generation"], 1);
        assert_eq!(
            send(
                &mut poll,
                json!({"step":"cacheRead","generation":1,
          "revision":0,"ageUs":3600000000_i64})
            )["publish"],
            true
        );
        assert_eq!(
            send(&mut poll, json!({"step":"begin","generation":1}))["fetch"],
            true
        );
        assert_eq!(
            send(&mut poll, json!({"step":"begin","generation":1}))["fetch"],
            false
        );
        assert_eq!(send(&mut poll, json!({"step":"stop"}))["generation"], 2);
        assert_eq!(
            send(&mut poll, json!({"step":"completed","generation":1}))["publish"],
            false
        );
        assert_eq!(send(&mut poll, json!({"step":"start"}))["generation"], 3);
        assert_eq!(
            send(&mut poll, json!({"step":"begin","generation":3}))["fetch"],
            true
        );
        assert_eq!(
            send(&mut poll, json!({"step":"finish","generation":1}))["scheduleAfterUs"],
            Value::Null
        );
        assert_eq!(
            send(
                &mut poll,
                json!({"step":"completed","generation":3,"fromJian":true})
            )["cache"],
            "none"
        );
        assert_eq!(
            send(&mut poll, json!({"step":"finish","generation":3}))["scheduleAfterUs"],
            30000000
        );
    }
}
