//! Select enabled OBS rules without changing program steps or parameters.
//! Flutter retains platform IO, event delivery, timers and rendering.
#[path = "obs_event_delivery_shadow.rs"]
mod obs_event_delivery_shadow;
#[path = "obs_host_waiters.rs"]
mod obs_host_waiters;
#[path = "obs_dynamic_compare.rs"]
mod obs_dynamic_compare;
#[path = "obs_input_fields.rs"]
mod obs_input_fields;
#[path = "obs_template_refs.rs"]
mod obs_template_refs;
#[path = "obs_stack_plan.rs"]
mod obs_stack_plan;
#[path = "obs_output_transactions.rs"]
mod obs_output_transactions;
#[path = "obs_output_wire.rs"]
mod obs_output_wire;
#[path = "obs_output_projection_candidate.rs"]
mod obs_output_projection_candidate;
#[path = "obs_record_telemetry_candidate.rs"]
mod obs_record_telemetry_candidate;
#[path = "obs_action_parameters_candidate.rs"]
mod obs_action_parameters_candidate;
#[path = "obs_connection_prefs_candidate.rs"]
mod obs_connection_prefs_candidate;
#[path = "obs_preset_admission.rs"]
mod obs_preset_admission;
#[path = "obs_host_executions.rs"]
mod obs_host_executions;
#[path = "obs_expression_ops.rs"]
mod obs_expression_ops;
#[path = "obs_expression_tree.rs"]
mod obs_expression_tree;
use serde_json::{json, Value};
use std::sync::atomic::{AtomicUsize, Ordering};

static CALLS: AtomicUsize = AtomicUsize::new(0);
static OUTPUTS: AtomicUsize = AtomicUsize::new(0);

fn select(root: &Value) -> Result<Value, String> {
    let presets = root["presets"].as_array().ok_or("Missing OBS presets")?;
    let mut selected = Vec::new();
    for (preset_index, preset) in presets.iter().enumerate() {
        if preset["enabled"] != true { continue; }
        let stacks = preset["stacks"].as_array().ok_or("Missing OBS rules")?;
        let indices: Vec<usize> = stacks.iter().enumerate()
            .filter(|(_, stack)| stack["enabled"] != false)
            .map(|(index, _)| index).collect();
        // Keep enabled presets with no newly enabled rules. Existing executions
        // can still finish under their original stop/wait conditions.
        selected.push(json!({"presetIndex":preset_index,"stackIndices":indices}));
    }
    Ok(json!(selected))
}

static PROGRAMS: std::sync::LazyLock<std::sync::Mutex<(u64, std::collections::HashMap<u64, obs_event_delivery_shadow::Session>)>> =
    std::sync::LazyLock::new(|| std::sync::Mutex::new((0, Default::default())));

fn program(root: &Value, op: &str) -> Result<Value, String> {
    let mut programs = PROGRAMS.lock().map_err(|_| "OBS program lock poisoned")?;
    if matches!(op, "openGlobalQuakeRunnerV1" | "openRecordingBrokerV1" | "openInputNetworkV1" | "openInputStationDebounceV1") {
        if programs.1.len() >= 64 { return Err("OBS program session limit".into()); }
        let mut candidate = obs_event_delivery_shadow::Session::default();
        if op == "openGlobalQuakeRunnerV1" {
            if root["step"]["op"] != "configureGlobalQuakeV1" {return Err("Invalid OBS open configuration".into());}
            let response = candidate.apply(&root["step"]);
            if response.is_err() { return Ok(json!({"supported":false})); }
        }
        programs.0 += 1;
        let id = programs.0;
        programs.1.insert(id, candidate);
        return Ok(json!({"supported":true,"id":id}));
    }
    let id = root["id"].as_u64().ok_or("Missing OBS program session")?;
    if op == "closeGlobalQuakeRunnerV1" {
        programs.1.remove(&id);
        return Ok(Value::Null);
    }
    let session = programs.1.get_mut(&id).ok_or("Expired OBS program session")?;
    let step = &root["step"];
    let kind = step["op"].as_str().ok_or("Missing OBS program step")?;
    if matches!(kind, "enqueueHostWaiterV1" | "expireHostWaitersV1" | "listHostWaitersV1" | "takeHostWaiterV1" | "hostWaiterStatusV1" | "hostDelayStatusV1" | "beginHostDelayV1" | "finishHostDelayV1") {
        return session.host_waiters.apply(step);
    }
    if matches!(kind, "openHostObsExecutionV1" | "hostObsExecutionActiveV1" | "beginHostObsActionV1" | "finishHostObsActionV1" | "closeHostObsExecutionV1") {
        return session.host_executions.apply(step);
    }
    if kind == "obsVariableValueV1" { return obs_variable_value(step); }
    if matches!(kind, "hostTriggerEligibleV1" | "hostTriggerAdmitV1" | "hostTriggerFailedV1") {
        return session.host_trigger(step);
    }
    if kind == "hostVarsStatusV1" { return Ok(json!({"ready":true})); }
    if matches!(kind, "hostVarsDropV1" | "hostVarsSetV1" | "hostVarsReadV1") {
        let id = step["scope"].as_str().ok_or("Missing OBS variable scope")?;
        if kind == "hostVarsDropV1" {
            session.host_variables.remove(id);
            return Ok(json!({"dropped":true}));
        }
        if kind == "hostVarsReadV1" {
            return Ok(json!({"rows":session.host_variables.get(id)}));
        }
        let key: Vec<u16> = step["key"].as_array().ok_or("Missing OBS variable key")?.iter()
            .map(|v| v.as_u64().and_then(|x| u16::try_from(x).ok()).ok_or("Invalid OBS variable key"))
            .collect::<Result<_,_>>()?;
        let token = step["token"].as_u64().ok_or("Missing OBS variable token")?;
        let scope = session.host_variables.entry(id.to_owned()).or_default();
        let prior = if let Some((_, old)) = scope.iter_mut().find(|(old,_)| *old == key) {
            Some(std::mem::replace(old,token))
        } else { scope.push((key,token)); None };
        return Ok(json!({"prior":prior}));
    }
    if matches!(kind, "hostStationSnapshotV1" | "hostStationSampleV1" | "hostStationClearV1") {
        return session.host_station_edges.apply(step, kind);
    }
    if matches!(kind, "hostStationDebounceQueueV1" | "hostStationDebounceDropV1" | "hostStationDebounceClearV1" | "hostStationDebounceFlushV1") {
        return session.host_station_debounce(step);
    }
    if matches!(kind, "hostNetworkClearV1" | "hostLegacyNetworkEndV1" | "hostLegacyNetworkInputV1" | "hostNetworkInputV1") {
        return session.host_network_edge(step);
    }
    if kind == "recordingOwnerQueryV1" {
        let owner = step["executionId"].as_str().ok_or("Missing OBS execution id")?;
        return Ok(json!({"owned":session.owns_recording(owner)}));
    }
    if kind == "recordingActionAckV1" {
        let owner = step["executionId"].as_str().ok_or("Missing OBS execution id")?;
        let ty = step["blockType"].as_str().ok_or("Missing OBS action type")?;
        let success = step["success"].as_bool().ok_or("Missing OBS action result")?;
        if !matches!(ty, "startRecord" | "stopRecord" | "startReplayBuffer" | "stopReplayBuffer") {
            return Err("Unsupported OBS recording ACK".into());
        }
        if !success && matches!(ty, "startRecord" | "startReplayBuffer") {
            session.apply(&json!({"op":"startFailed","executionId":owner,"blockType":ty}))?;
        }
        return Ok(json!({"acknowledged":true}));
    }
    if !matches!(kind, "configureGlobalQuakeV1" | "inputGlobalQuakeV1" | "startGlobalQuakeAckV1" | "tickGlobalQuakeV1" | "programFailed" | "recordBlock") {
        return Err("Unsupported OBS production program step".into());
    }
    if kind == "configureGlobalQuakeV1" {
        // Validate before mutating or consuming live timer intents.
        obs_event_delivery_shadow::Session::default().apply(step)?;
    }
    let intents = session.apply(step)?;
    let state = session.apply(&json!({"op":"globalQuakeProgramStateV1"}))?;
    Ok(json!({"intents":intents,"nextDeadlineMs":state["nextDeadlineMs"],"activeWaiters":session.program_waiter_count()}))
}

fn obs_variable_value(root: &Value) -> Result<Value,String> {
    fn units(v: &Value) -> Result<Vec<u16>,String> {
        v.as_array().ok_or("Missing OBS variable text")?.iter().map(|n|
            n.as_u64().and_then(|n| u16::try_from(n).ok()).ok_or_else(|| "Invalid OBS variable text".into())
        ).collect()
    }
    fn parsed(v: &Value) -> Option<f64> {
        if let Some(s)=v.as_str() { return condition_number(s); }
        String::from_utf16(&units(v).ok()?).ok().as_deref().and_then(condition_number)
    }
    fn double_value(n:f64)->Value {
        let text=if n==f64::INFINITY {"Infinity".into()} else if n==f64::NEG_INFINITY {"-Infinity".into()} else {n.to_string()};
        json!({"double":text})
    }
    let rhs=units(&root["operand"])?;
    if root["mode"] == "assign" {
        if let Ok(text)=String::from_utf16(&rhs) {
            let s=text.trim_matches(condition_space);
            if s=="true" || s=="false" { return Ok(json!({"boolean":s=="true"})); }
            let (sign, rest) = if let Some(t) = s.strip_prefix('-') {(-1,t)} else {(1,s.strip_prefix('+').unwrap_or(s))};
            let hex=rest.strip_prefix("0x").or_else(|| rest.strip_prefix("0X"));
            if let Some(h)=hex {
                if h.bytes().all(|b| b.is_ascii_hexdigit()) {
                    if let Ok(n)=u64::from_str_radix(h,16) {
                        if sign>0 || n<=1_u64<<63 {
                            return Ok(json!({"integer":(n as i64).wrapping_mul(sign)}));
                        }
                    }
                }
            } else if let Ok(n)=s.parse::<i64>() {
                return Ok(json!({"integer":n}));
            }
            if let Some(n)=condition_number(s) { return Ok(double_value(n)); }
        }
        return Ok(json!({"text":rhs}));
    }
    let op=String::from_utf16(&units(&root["operation"])?).unwrap_or_default();
    if op=="append" {
        let mut text=units(&root["leftText"])?;
        text.extend(rhs);
        return Ok(json!({"text":text}));
    }
    let left=if root["leftNumber"].is_null(){&root["leftText"]} else {&root["leftNumber"]};
    let (Some(a),Some(b))=(parsed(left),parsed(&root["operand"])) else {
        return Ok(json!({"error":"numeric"}));
    };
    Ok(match op.as_str() {
        "subtract"=>double_value(a-b), "multiply"=>double_value(a*b),
        "divide" if b==0.0=>json!({"error":"zero"}),
        "divide"=>double_value(a/b), _=>double_value(a+b),
    })
}

fn condition_space(c: char) -> bool {
    matches!(c, '\u{0009}'..='\u{000d}' | '\u{0020}' | '\u{0085}' | '\u{00a0}'
        | '\u{1680}' | '\u{2000}'..='\u{200a}' | '\u{2028}' | '\u{2029}'
        | '\u{202f}' | '\u{205f}' | '\u{3000}' | '\u{feff}')
}

fn condition_number(value: &str) -> Option<f64> {
    let value = value.trim_matches(condition_space);
    match value {
        "Infinity" | "+Infinity" => Some(f64::INFINITY),
        "-Infinity" => Some(f64::NEG_INFINITY),
        "NaN" | "+NaN" | "-NaN" => Some(f64::NAN),
        _ if value.bytes().all(|b| b.is_ascii_digit() || matches!(b, b'+'|b'-'|b'.'|b'e'|b'E')) =>
            value.parse().ok(),
        _ => None,
    }
}

fn evaluate_scalar_condition(root: &Value) -> Result<Value, String> {
    let kind = root["kind"].as_str().ok_or("Missing OBS condition kind")?;
    let expected = root["expected"].as_str().ok_or("Missing OBS condition value")?;
    let operator = root["operator"].as_str().ok_or("Missing OBS condition operator")?;
    let actual = &root["actual"];
    let matches = match kind {
        "isEew" => actual.as_bool() == Some(true),
        "isInformation" => actual.as_bool() == Some(false),
        "isFinal" => actual.as_bool() == Some(expected == "true"),
        "magnitude" | "detectedStationCount" => {
            match (actual.as_str().and_then(condition_number), condition_number(expected)) {
                (Some(left), Some(right)) if left.is_finite() && (kind != "magnitude" || left >= 0.0) =>
                    match operator {
                        "equals" => left == right,
                        "notEquals" => left != right,
                        "greaterThan" => left > right,
                        "greaterThanOrEqual" => left >= right,
                        "lessThan" => left < right,
                        "lessThanOrEqual" => left <= right,
                        _ => false,
                    },
                _ => false,
            }
        }
        _ => return Err("Unsupported OBS scalar condition".into()),
    };
    Ok(json!({"matches":matches}))
}

fn prepare(root: &Value) -> Result<Value, String> {
    match root["op"].as_str() {
        Some("evaluateScalarConditionV1") => evaluate_scalar_condition(root),
        Some("compareDynamicValuesV1") => obs_dynamic_compare::compare(root),
        Some("projectObsInputFieldsV1") => obs_input_fields::project(root),
        Some("evaluateObsClassificationV1") => obs_input_fields::evaluate_classification(root),
        Some("evaluateObsSameEarthquakeV1") => obs_input_fields::evaluate_same_earthquake(root),
        Some("evaluateObsStationConditionV1") => obs_input_fields::evaluate_station_condition(root),
        Some("planObsReferencesV1") => obs_template_refs::plan(root),
        Some("renderObsReferencesV1") => obs_template_refs::render(root),
        Some("planObsConnectionPrefsV1") => obs_connection_prefs_candidate::plan(root),
        Some("planObsActionParametersV1") => obs_action_parameters_candidate::plan(root),
        Some("planObsOutputProjectionV1") => obs_output_projection_candidate::project(root),
        Some("planObsRecordTelemetryV1") => obs_record_telemetry_candidate::project(root),
        Some("stepObsOutputTransactionsV1") => obs_output_transactions::step(root),
        Some("compileObsStackV1") => obs_stack_plan::compile(root),
        Some("prepareObsPresetAdmissionV1") => obs_preset_admission::prepare(root),
        Some("obsSceneItemEnabledV1") => obs_stack_plan::scene_item_enabled(root),
        Some("advanceObsBranchesV1") => obs_stack_plan::progress(root),
        Some("evalObsExpressionOperationV1") => obs_expression_ops::eval(root),
        Some("planObsExpressionTreeV1") => obs_expression_tree::compile(root),
        Some("obsVariableValueV1") => obs_variable_value(root),
        Some(op @ ("openGlobalQuakeRunnerV1" | "openRecordingBrokerV1" | "openInputNetworkV1" | "openInputStationDebounceV1" | "stepGlobalQuakeRunnerV1" | "closeGlobalQuakeRunnerV1")) => program(root, op),
        None => select(root),
        Some("missingShakeAlertRules") => {
            let presets = root["presets"].as_array().ok_or("Missing OBS presets")?;
            let mut indices = Vec::new();
            for (index, preset) in presets.iter().enumerate() {
                if !matches!(preset["name"].as_str(), Some("EEW 分机构自动录制" | "EEW M5 分机构自动录制")) {
                    continue;
                }
                let stacks = preset["stacks"].as_array().ok_or("Missing OBS rules")?;
                let exists = stacks.iter().any(|stack| {
                    stack["blocks"].as_array().is_some_and(|blocks| blocks.iter().any(|block| {
                        block["type"] == "eewAgency" && block["parameters"]["value"] == "shakeAlert"
                    }))
                });
                if !exists { indices.push(index); }
            }
            Ok(json!(indices))
        }
        Some("sourceSelectorV1") => {
            fn raw(v: &Value)->Vec<u16> {
                v.as_array().into_iter().flatten().filter_map(|n|
                    n.as_u64().and_then(|n|u16::try_from(n).ok())
                ).collect()
            }
            if root["source"].is_null(){return Ok(json!({"matches":false}));}
            let a=raw(&root["source"]);
            let b=raw(&root["expected"]);
            let op=String::from_utf16(&raw(&root["operator"])).unwrap_or_default();
            let expected=obs_dynamic_compare::trim_lower(&b);
            if expected == "jmalpgm".encode_utf16().collect::<Vec<_>>() {
                if String::from_utf16(&a).is_err() || String::from_utf16(&raw(&root["operator"])).is_err() {
                    return Ok(json!({"malformedLegacyAlias":true}));
                }
                // Preserve the existing dedicated alias comparison behavior.
                return prepare(&json!({"op":"sourceMatch","source":String::from_utf16_lossy(&a),
                    "expected":String::from_utf16_lossy(&b),"operator":op,"isJmaLpgm":root["isJmaLpgm"]}));
            }
            let actual=obs_dynamic_compare::trim_lower(&a);
            let contains=|| expected.is_empty() || actual.windows(expected.len()).any(|w|w==expected);
            Ok(json!({"matches":match op.as_str(){
                "equals"=>actual==expected, "notEquals"=>actual!=expected,
                "contains"=>contains(),"notContains"=>!contains(),_=>false,
            }}))
        }
        Some("sourceMatch") => {
            let Some(actual) = root["source"].as_str() else {
                return Ok(json!({"matches":false}));
            };
            let expected = root["expected"].as_str().unwrap_or("").trim().to_lowercase();
            let actual = actual.trim().to_lowercase();
            // Only OBS's existing LPGM source selector gains this alias. The
            // original event source and all other selectors remain untouched.
            let actual = if expected == "jmalpgm" && root["isJmaLpgm"] == true {
                "jmalpgm"
            } else { &actual };
            let matched = match root["operator"].as_str().unwrap_or("equals") {
                "equals" => actual == expected,
                "notEquals" => actual != expected,
                "contains" => actual.contains(&expected),
                "notContains" => !actual.contains(&expected),
                _ => false,
            };
            Ok(json!({"matches":matched}))
        }
        Some("tsunamiProjection") => {
            let m = &root["message"];
            let offset_minutes = m["timeZone"].as_i64().unwrap_or(0) * 60;
            let instant = |key: &str| m[key].as_str()
                .and_then(|v| {
                    // NMEFC supplies minute precision. Interpret that precision
                    // only in the OBS projection; never rewrite the bulletin.
                    if v.len() == 16 {
                        crate::unified_event_policy::absolute(&format!("{v}:00"), offset_minutes)
                    } else {
                        crate::unified_event_policy::absolute(v, offset_minutes)
                    }
                })
                .map(|micros| micros / 1000);
            Ok(json!({
                "source":format!("obs_tsunami_{}", m["source"].as_str().unwrap_or("")),
                "eventId":m["eventId"].as_str().filter(|s| !s.is_empty()).or(m["id"].as_str()).unwrap_or(""),
                "originUtcMs":instant("originTime"), "reportUtcMs":instant("reportTime"),
                "latitude":m["epicenterLat"], "longitude":m["epicenterLng"],
                "magnitude":m["magnitude"], "depth":m["depth"],
            }))
        }
        Some("eventIntentsV1") => obs_event_delivery_shadow::compare_trace(root),
        _ => Err("Unknown OBS policy operation".into()),
    }
}

#[no_mangle]
pub extern "C" fn rq_obs_automation_calls() -> u64 { CALLS.load(Ordering::Relaxed) as u64 }
#[no_mangle]
pub extern "C" fn rq_obs_automation_outputs() -> u64 { OUTPUTS.load(Ordering::Relaxed) as u64 }

#[no_mangle]
pub unsafe extern "C" fn rq_obs_automation_select(input: *const u8, len: usize, size: *mut usize) -> *mut u8 {
    if size.is_null() { return std::ptr::null_mut(); }
    unsafe { *size = 0; }
    if input.is_null() || len > 16 * 1024 * 1024 { return std::ptr::null_mut(); }
    std::panic::catch_unwind(|| {
        let result = serde_json::from_slice::<Value>(unsafe { std::slice::from_raw_parts(input, len) })
            .map_err(|error| error.to_string()).and_then(|root| prepare(&root));
        let bytes = serde_json::to_vec(&result.unwrap_or_else(|error| json!({"error":error})))
            .unwrap().into_boxed_slice();
        unsafe { *size = bytes.len(); }
        CALLS.fetch_add(1, Ordering::Relaxed);
        OUTPUTS.fetch_add(1, Ordering::Relaxed);
        Box::into_raw(bytes).cast::<u8>()
    }).unwrap_or(std::ptr::null_mut())
}

#[no_mangle]
pub unsafe extern "C" fn rq_obs_automation_free(pointer: *mut u8, len: usize) {
    if !pointer.is_null() {
        drop(unsafe { Box::from_raw(std::ptr::slice_from_raw_parts_mut(pointer, len)) });
        OUTPUTS.fetch_sub(1, Ordering::Relaxed);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn scalar_conditions_preserve_absence_zero_and_dart_numeric_tokens() {
        let query = |kind, actual: Value, expected, operator| {
            evaluate_scalar_condition(&json!({
                "kind": kind, "actual":actual, "expected":expected, "operator":operator,
            })).unwrap()["matches"] == true
        };
        assert!(query("isEew", json!(true), "", "ignored"));
        assert!(query("isInformation", json!(false), "", "ignored"));
        assert!(!query("isInformation", Value::Null, "", "ignored"));
        assert!(!query("isFinal", Value::Null, "", "ignored"));
        assert!(query("isFinal", json!(false), "TRUE", "ignored"));
        assert!(query("magnitude", json!("-0.0"), "\u{feff}.0\u{00a0}", "equals"));
        assert!(!query("magnitude", json!("-1.0"), "1", "notEquals"));
        assert!(query("magnitude", json!("5"), "NaN", "notEquals"));
        assert!(!query("magnitude", json!("5"), "inf", "notEquals"));
        assert!(query("magnitude", json!("5"), "+Infinity", "lessThan"));
        assert!(query("detectedStationCount", json!("2.0"), "1", "greaterThan"));
        assert!(!query("detectedStationCount", Value::Null, "1", "notEquals"));
    }

    #[test]
    fn host_variable_scopes_preserve_order_overwrite_and_isolation() {
        let id = program(&json!({}),"openRecordingBrokerV1").unwrap()["id"].clone();
        let step = |cmd: Value| program(&json!({"id":id,"step":cmd}),"stepGlobalQuakeRunnerV1").unwrap();
        let set = |scope,key,token| step(json!({"op":"hostVarsSetV1","scope":scope,"key":[key],"token":token}));
        assert!(set("first/events",65,1)["prior"].is_null());
        set("first/events",66,2);
        set("second/events",65,1);
        assert_eq!(set("first/events",65,3)["prior"],1);
        assert_eq!(step(json!({"op":"hostVarsReadV1","scope":"first/events"}))["rows"],json!([[[65],3],[[66],2]]));
        step(json!({"op":"hostVarsDropV1","scope":"first/events"}));
        assert!(step(json!({"op":"hostVarsReadV1","scope":"first/events"}))["rows"].is_null());
        assert_eq!(step(json!({"op":"hostVarsReadV1","scope":"second/events"}))["rows"],json!([[[65],1]]));
        program(&json!({"id":id}),"closeGlobalQuakeRunnerV1").unwrap();
    }

    #[test]
    fn variable_values_match_legacy_scalar_and_numeric_edges() {
        let text = |s: &str| s.encode_utf16().collect::<Vec<_>>();
        let assign = |s| obs_variable_value(&json!({"mode":"assign","operand":text(s)})).unwrap();
        assert_eq!(assign(" true "),json!({"boolean":true}));
        assert_eq!(assign("0xffffffffffffffff"),json!({"integer":-1}));
        assert_eq!(assign("-0xffffffffffffffff"),json!({"text":text("-0xffffffffffffffff")}));
        assert_eq!(assign("0x+1"),json!({"text":text("0x+1")}));
        assert_eq!(assign("-0.0"),json!({"double":"-0"}));
        let change = |op,a,b| obs_variable_value(&json!({"mode":"change","operation":text(op),"leftText":text(a),"operand":text(b)})).unwrap();
        assert_eq!(change("subtract","2.5","0.25"),json!({"double":"2.25"}));
        assert_eq!(change("divide","2","-0"),json!({"error":"zero"}));
        assert_eq!(change("add","x","1"),json!({"error":"numeric"}));
        assert_eq!(change("append","a","中"),json!({"text":text("a中")}));
    }

    #[test]
    fn shake_alert_addition_only_targets_missing_managed_rows() {
        let existing = json!({"type":"eewAgency","parameters":{"value":"shakeAlert"}});
        let input = json!({"op":"missingShakeAlertRules","presets":[
            {"name":"EEW 分机构自动录制","enabled":false,"stacks":[]},
            {"name":"custom","stacks":[]},
            {"name":"EEW 分机构自动录制","stacks":[{"enabled":false,"blocks":[existing]}]},
            {"name":"EEW M5 分机构自动录制","stacks":[{"blocks":[{"type":"magnitude","parameters":{"value":"6.2"}}]}]}
        ]});
        let before = input.clone();
        assert_eq!(prepare(&input).unwrap(), json!([0,3]));
        assert_eq!(input, before);
    }
    #[test]
    fn lpgm_alias_is_limited_to_its_existing_obs_selector() {
        for (source, flag, expected, matched) in [
            ("jmaLpgm", false, "jmaLpgm", true),
            ("jmaEqlist", true, "jmaLpgm", true),
            ("jmaEqlist", false, "jmaLpgm", false),
            ("jmaEqlist", true, "jmaEqlist", true),
            ("cwaEqlist", false, "jmaLpgm", false),
        ] {
            let input = json!({"op":"sourceMatch","source":source,"isJmaLpgm":flag,"expected":expected,"operator":"equals"});
            let before = input.clone();
            assert_eq!(prepare(&input).unwrap()["matches"], matched);
            assert_eq!(input, before);
        }
        assert_eq!(prepare(&json!({"op":"sourceMatch","source":" JMAEQLIST ","expected":"jmaeqlist","operator":"equals"})).unwrap()["matches"], true);
        assert_eq!(prepare(&json!({"op":"sourceMatch","source":null,"expected":"jmaLpgm","operator":"notEquals"})).unwrap()["matches"], false);
    }

    #[test]
    fn tsunami_projection_keeps_missing_origin_missing_and_obeys_source_zone() {
        // Protocol metadata unit inputs; not fabricated received bulletins.
        let japanese = json!({"op":"tsunamiProjection","message":{
            "source":"jma","eventId":"unit","originTime":"2025-07-30 08:25:00","reportTime":"2025-07-30T00:00:00Z","timeZone":9,
            "epicenterLat":52.0,"epicenterLng":160.0}});
        let before = japanese.clone();
        let projection = prepare(&japanese).unwrap();
        let utc = prepare(&json!({"op":"tsunamiProjection","message":{"source":"jma","originTime":"2025-07-29T23:25:00Z","timeZone":0}})).unwrap();
        assert_eq!(projection["originUtcMs"], utc["originUtcMs"]);
        assert_eq!(projection["latitude"], 52.0);
        assert_eq!(japanese, before);
        let missing = prepare(&json!({"op":"tsunamiProjection","message":{"source":"jma","reportTime":"2025-07-30T00:00:00Z","timeZone":9}})).unwrap();
        assert!(missing["originUtcMs"].is_null());
        assert!(missing["latitude"].is_null());
        let minute = prepare(&json!({"op":"tsunamiProjection","message":{"source":"nmefc","originTime":"2026-10-24 10:31","timeZone":8}})).unwrap();
        let second = prepare(&json!({"op":"tsunamiProjection","message":{"source":"nmefc","originTime":"2026-10-24T02:31:00Z","timeZone":0}})).unwrap();
        assert!(minute["originUtcMs"].is_number());
        assert_eq!(minute["originUtcMs"], second["originUtcMs"]);
    }
    #[test]
    fn legacy_rules_default_on_and_switches_are_independent() {
        let original = json!({"presets":[
            {"enabled":true,"stacks":[{"id":"old","blocks":[{"type":"magnitude","parameters":{"value":"1.0"}}]},
                {"id":"off","enabled":false},{"id":"on","enabled":true}]},
            {"enabled":false,"stacks":[{"enabled":true}]},
            {"enabled":true,"stacks":[{"enabled":false}]}
        ]});
        let before = original.clone();
        assert_eq!(select(&original).unwrap(), json!([
            {"presetIndex":0,"stackIndices":[0,2]}, {"presetIndex":2,"stackIndices":[]}
        ]));
        assert_eq!(before, original);
    }
    #[test]
    fn ffi_output_is_released() {
        let baseline = OUTPUTS.load(Ordering::Relaxed);
        for input in [
            br#"{"presets":[]}"#.as_slice(),
            "{\"op\":\"missingShakeAlertRules\",\"presets\":[{\"name\":\"EEW 分机构自动录制\",\"stacks\":[]}]}".as_bytes(),
            br#"{"op":"sourceMatch","source":"jmaEqlist","expected":"jmaLpgm","isJmaLpgm":true}"#.as_slice(),
            br#"{"op":"tsunamiProjection","message":{"originTime":"2026-10-24 10:31","timeZone":8}}"#.as_slice(),
        ] {
          for _ in 0..100 {
            let mut size = 0;
            let output = unsafe { rq_obs_automation_select(input.as_ptr(), input.len(), &mut size) };
            assert!(!output.is_null());
            let result: Value = serde_json::from_slice(unsafe { std::slice::from_raw_parts(output, size) }).unwrap();
            assert!(result.get("error").is_none());
            unsafe { rq_obs_automation_free(output, size); }
          }
        }
        assert_eq!(OUTPUTS.load(Ordering::Relaxed), baseline);
    }
}
