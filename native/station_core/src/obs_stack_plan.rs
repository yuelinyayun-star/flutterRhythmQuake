//! Windows OBS rule structure and ordered branch evaluation.
use serde_json::{json, Map, Value};

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn compiles_same_branch_and_wait_shapes_and_rejects_invalid_stubs() {
        let plan = layout(&[
            "unifiedEvent",
            "isEew",
            "andBranch",
            "source",
            "orBranch",
            "networkDetection",
            "startRecord",
            "waitForInput",
            "stationPhase",
            "andBranch",
            "stationId",
            "setVariable",
            "inputFieldCondition",
            "stopRecord",
        ])
        .unwrap();
        assert_eq!(plan["start"], 6);
        assert_eq!(plan["branches"], json!([[0, 1, 3], [5]]));
        assert_eq!(plan["groups"]["7"], json!({"end":11,"conditions":[8,10]}));
        assert_eq!(plan["groups"]["12"], json!({"end":13,"conditions":[12]}));
        for invalid in [
            vec!["unifiedEvent", "stopRecord", "isEew"],
            vec!["unifiedEvent", "andBranch", "startRecord"],
            vec!["networkDetection", "orBranch", "startRecord"],
            vec![
                "unifiedEvent",
                "waitForInput",
                "stationId",
                "andBranch",
                "stopRecord",
            ],
            vec!["unifiedEvent", "isEew"],
        ] {
            assert!(layout(&invalid).is_none(), "{invalid:?}");
        }
    }

    #[test]
    fn program_cursor_retains_wait_and_stop_order() {
        let plan = layout(&[
            "unifiedEvent",
            "setVariable",
            "source",
            "andBranch",
            "isEew",
            "waitForInput",
            "stationId",
            "andBranch",
            "stationPhase",
            "setCurrentProgramScene",
            "stopScript",
            "stopRecord",
        ])
        .unwrap();
        assert_eq!(
            plan["instructions"],
            json!({
                "1":{"op":"setVariable","next":2},
                "2":{"op":"conditions","next":5},
                "5":{"op":"waitForInput","next":9},
                "9":{"op":"setCurrentProgramScene","next":10},
                "10":{"op":"stopScript","next":12},
                "11":{"op":"stopRecord","next":12},
            })
        );
    }

    #[test]
    fn program_cursor_parses_wait_controls_and_trims_variable_names() {
        let compiled = compile(&json!({
            "types":["unifiedEvent","setVariable","waitForInput","stationPhase","stopScript"],
            "parameters":[{},{"name":" 变量 "},{"kind":"stationChange","onTimeout":"continue","timeoutSeconds":" .0005 "},{},{}],
        })).unwrap();
        let instructions = &compiled["layout"]["instructions"];
        assert_eq!(instructions["1"]["variableName"], "变量");
        assert_eq!(instructions["2"]["timeoutUs"], 1000);
        assert_eq!(instructions["2"]["inputKind"], "stationChange");
        assert_eq!(instructions["2"]["onTimeout"], "continue");
    }

    #[test]
    fn scene_item_enabled_preserves_old_boolean_coercion() {
        for (input, expected) in [
            (json!({"boolean":true}), true),
            (json!({"boolean":false}), false),
            (json!({"text":[0xfeff, 84, 114, 85, 101, 0xa0]}), true),
            (json!({"text":[49]}), false),
            (json!({"text":[]}), false),
            (json!({"text":[0xd800]}), false),
        ] {
            assert_eq!(scene_item_enabled(&input).unwrap()["enabled"], expected);
        }
    }

    #[test]
    fn later_or_branch_runs_after_earlier_match_and_false_and_skips_rest() {
        let request =
            |answers| json!({"branches":[[0,1,2],[4,5,6]],"hasInput":true,"answers":answers});
        assert_eq!(
            progress(&request(json!([]))).unwrap(),
            json!({"next":0,"input":true})
        );
        assert_eq!(
            progress(&request(json!([true, true, true]))).unwrap(),
            json!({"next":4,"input":true})
        );
        assert_eq!(
            progress(&request(json!([true, true, true, true, false]))).unwrap(),
            json!({"matched":true})
        );
        assert_eq!(
            progress(&request(json!([false, true]))).unwrap(),
            json!({"next":5,"input":false})
        );
        assert_eq!(
            progress(&request(json!([false, false]))).unwrap(),
            json!({"matched":false})
        );
        assert_eq!(
            progress(&json!({"branches":[[]],"hasInput":false,"answers":[]})).unwrap(),
            json!({"matched":true})
        );
    }
}

fn input(t: &str) -> bool {
    matches!(t, "unifiedEvent" | "networkDetection" | "stationChange")
}
fn condition(t: &str) -> bool {
    matches!(
        t,
        "unifiedPhase"
            | "networkPhase"
            | "stationPhase"
            | "isEew"
            | "isInformation"
            | "eewAgency"
            | "informationAgency"
            | "informationReviewType"
            | "sameEarthquakeAsVariable"
            | "valueVariableCondition"
            | "inputFieldMatchesVariable"
            | "inputFieldCondition"
            | "compareValues"
            | "eventType"
            | "source"
            | "magnitude"
            | "estimatedIntensity"
            | "reportNumber"
            | "isFinal"
            | "networkMaxIntensity"
            | "detectedStationCount"
            | "stationId"
            | "stationName"
            | "currentStationIntensity"
            | "previousStationIntensity"
    )
}
fn wait(t: &str) -> bool {
    matches!(t, "waitForUnifiedEvent" | "waitForInput")
}
fn variable(t: &str) -> bool {
    matches!(
        t,
        "setEventVariable" | "setValueVariable" | "setVariable" | "changeVariable"
    )
}
fn action(t: &str) -> bool {
    matches!(
        t,
        "wait"
            | "stopScript"
            | "startRecord"
            | "stopRecord"
            | "pauseRecord"
            | "resumeRecord"
            | "splitRecordFile"
            | "createRecordChapter"
            | "setTextSourceText"
            | "setCurrentProgramScene"
            | "setSceneItemEnabled"
            | "startReplayBuffer"
            | "stopReplayBuffer"
            | "saveReplayBuffer"
    )
}

fn condition_group(types: &[&str], mut at: usize) -> Option<(usize, Vec<usize>)> {
    let mut indices = Vec::new();
    let mut pending_and = false;
    while let Some(&t) = types.get(at) {
        if condition(t) {
            indices.push(at);
            pending_and = false;
        } else if t == "andBranch" {
            if indices.is_empty() || pending_and {
                return None;
            }
            pending_and = true;
        } else {
            break;
        }
        at += 1;
    }
    (!pending_and).then_some((at, indices))
}

fn layout(types: &[&str]) -> Option<Value> {
    let mut at = 0;
    let mut branches = Vec::new();
    loop {
        if !input(types.get(at)?) {
            return None;
        }
        let trigger = at;
        let (end, mut conditions) = condition_group(types, at + 1)?;
        conditions.insert(0, trigger);
        branches.push(conditions);
        at = end;
        if types.get(at) == Some(&"orBranch") {
            at += 1;
        } else {
            break;
        }
    }
    if at >= types.len() {
        return None;
    }
    let start = at;
    let mut groups = Map::new();
    let mut instructions = Map::new();
    while let Some(&t) = types.get(at) {
        if wait(t) || variable(t) {
            let (end, indices) = condition_group(types, at + 1)?;
            if wait(t) {
                groups.insert(at.to_string(), json!({"end":end,"conditions":indices}));
                instructions.insert(at.to_string(), json!({"op":t,"next":end}));
            } else {
                instructions.insert(at.to_string(), json!({"op":t,"next":at+1}));
                if !indices.is_empty() {
                    groups.insert(
                        (at + 1).to_string(),
                        json!({"end":end,"conditions":indices}),
                    );
                    instructions
                        .insert((at + 1).to_string(), json!({"op":"conditions","next":end}));
                }
            }
            at = end;
        } else if action(t) {
            let next = if t == "stopScript" {
                types.len()
            } else {
                at + 1
            };
            instructions.insert(at.to_string(), json!({"op":t,"next":next}));
            at += 1;
        } else {
            return None;
        }
    }
    Some(json!({"start":start, "branches":branches,"groups":groups,"instructions":instructions}))
}

pub(super) fn compile(root: &Value) -> Result<Value, String> {
    let items = root["types"]
        .as_array()
        .ok_or("Missing OBS stack block types")?;
    let types: Vec<_> = items
        .iter()
        .map(|value| value.as_str().ok_or("Invalid OBS stack block type"))
        .collect::<Result<_, _>>()?;
    let mut plan = layout(&types);
    if let (Some(plan), Some(parameters)) = (&mut plan, root["parameters"].as_array()) {
        if parameters.len() != types.len() {
            return Err("Invalid OBS stack parameter count".into());
        }
        for (key, instruction) in plan["instructions"]
            .as_object_mut()
            .ok_or("Missing compiled OBS instructions")?
        {
            let index: usize = key.parse().map_err(|_| "Invalid OBS instruction index")?;
            let fields = &parameters[index];
            let kind = types[index];
            if variable(kind) {
                let name = fields["name"]
                    .as_str()
                    .unwrap_or_default()
                    .trim_matches(super::condition_space);
                instruction["variableName"] = json!(name);
            }
            if wait(kind) {
                let input_kind = if kind == "waitForUnifiedEvent" {
                    "unifiedEvent"
                } else {
                    fields["kind"].as_str().unwrap_or("unifiedEvent")
                };
                instruction["inputKind"] = json!(input_kind);
                instruction["onTimeout"] =
                    json!(fields["onTimeout"].as_str().unwrap_or("stopScript"));
                let seconds = fields["timeoutSeconds"]
                    .as_str()
                    .and_then(super::condition_number)
                    .filter(|value| value.is_finite() && *value > 0.0)
                    .unwrap_or(1800.0);
                let ms = seconds * 1000.0;
                instruction["timeoutUs"] = if ms.is_finite() {
                    json!((ms.round() as i64).wrapping_mul(1000))
                } else {
                    Value::Null
                };
            }
        }
    }
    Ok(json!({"layout":plan}))
}

pub(super) fn scene_item_enabled(root: &Value) -> Result<Value, String> {
    if let Some(enabled) = root["boolean"].as_bool() {
        return Ok(json!({"enabled":enabled}));
    }
    let text = root["text"].as_array().ok_or("Missing OBS action value")?;
    let units = text
        .iter()
        .map(|v| {
            v.as_u64()
                .and_then(|v| u16::try_from(v).ok())
                .ok_or("Invalid OBS action value")
        })
        .collect::<Result<Vec<_>, _>>()?;
    let lower = super::obs_dynamic_compare::trim_lower(&units);
    Ok(json!({"enabled":lower == [116, 114, 117, 101]}))
}

pub(super) fn progress(root: &Value) -> Result<Value, String> {
    let branches = root["branches"]
        .as_array()
        .ok_or("Missing OBS condition branches")?;
    let answers = root["answers"]
        .as_array()
        .ok_or("Missing OBS condition answers")?;
    let has_input = root["hasInput"] == true;
    let mut used = 0;
    let mut any = false;
    for branch in branches {
        let steps = branch.as_array().ok_or("Invalid OBS condition branch")?;
        let mut matched = true;
        for (position, step) in steps.iter().enumerate() {
            let index = step.as_u64().ok_or("Invalid OBS condition index")?;
            if let Some(value) = answers.get(used) {
                if let Some(value) = value.as_bool() {
                    used += 1;
                    if !value {
                        matched = false;
                        break;
                    }
                } else {
                    return Err("Invalid OBS condition answer".into());
                }
            } else {
                return Ok(json!({"next":index,"input":has_input && position == 0}));
            }
        }
        any |= matched;
    }
    if used != answers.len() {
        return Err("Too many OBS condition answers".into());
    }
    Ok(json!({"matched":any}))
}
