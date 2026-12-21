//! Connection-level OBS output transactions. The host carries the returned
//! replay state opaquely and executes effects; it never arbitrates owners here.
use serde_json::{Value, json};

pub(super) fn step(root: &Value) -> Result<Value, String> {
    let state = &root["state"];
    let phase = state["phase"].as_str().unwrap_or("idle");
    let id = state["id"].as_u64();
    let ticket = root["ticket"].as_u64();
    let active_ticket = id.is_some() && id == ticket;
    let still = |effect: &str| json!({"state":state,"effect":effect});
    let clear = |effect: &str| json!({"state":null,"effect":effect});
    match root["command"].as_str() {
        Some("wire") => super::obs_output_wire::plan(root),
        Some("probe") => Ok(json!({"version":2})),
        Some("recordDecision") => {
            let active = root["active"] == true;
            let paused = root["paused"] == true;
            let (effect, tolerated) = match root["request"].as_str() {
                Some("StartReplayBuffer") if active => ("current", 500),
                Some("StartReplayBuffer") => ("request", 500),
                Some("StopReplayBuffer") if !active => ("current", 501),
                Some("StopReplayBuffer") => ("request", 501),
                Some("StartRecord") if active => ("current", 500),
                Some("StartRecord") => ("request", 500),
                Some("StopRecord") if !active => ("null", 501),
                Some("StopRecord") => ("request", 501),
                Some("PauseRecord") if !active => ("notRunning", 502),
                Some("PauseRecord") if paused => ("current", 502),
                Some("PauseRecord") => ("request", 502),
                Some("ResumeRecord") if !active => ("notRunning", 503),
                Some("ResumeRecord") if !paused => ("current", 503),
                Some("ResumeRecord") => ("request", 503),
                _ => return Err("Unrecognized OBS record command".into()),
            };
            Ok(json!({"effect":effect,"tolerated":tolerated}))
        }
        Some("recordStatus") => match root["kind"].as_str() {
            Some("query") => Ok(json!({"active":root["active"] == true,
                "paused":root["paused"] == true,"outputState":root["oldState"],
                "outputPath":root["oldPath"]})),
            Some("event") => {
                let output = root["outputState"].as_str().unwrap_or("");
                Ok(
                    json!({"active":root["active"] == true,"paused":output.ends_with("_PAUSED"),
                    "outputState":output,"outputPath":root.get("newPath").filter(|v| !v.is_null()).unwrap_or(&root["oldPath"])}),
                )
            }
            _ => Err("Unknown OBS record status origin".into()),
        },
        Some("begin") if phase != "idle" => Ok(still("join")),
        Some("begin") if ticket.is_some() => {
            Ok(json!({"state":{"phase":"query","id":ticket},"effect":"query"}))
        }
        Some("status") if phase == "query" && active_ticket && root["active"] != true => {
            Ok(clear("inactive"))
        }
        Some("status") if phase == "query" && active_ticket => Ok(still("getBefore")),
        Some("send") if phase == "query" && active_ticket => {
            Ok(json!({"state":{"phase":"sent","id":id,"before":root["path"]},"effect":"send"}))
        }
        Some("ack") if phase == "sent" && active_ticket => Ok(still("arm")),
        Some("timer") if phase == "sent" && active_ticket => Ok(still("lookup")),
        Some("saved") if phase == "sent" && !root["path"].is_null() => Ok(clear("complete")),
        // The old timeout lookup compares with the current previous path when
        // it finishes, then delivers to the currently sent transaction.
        Some("recovered") if !root["path"].is_null() && root["path"] != state["before"] => {
            Ok(if phase == "sent" {
                clear("complete")
            } else {
                still("ignore")
            })
        }
        Some("recovered") if active_ticket => Ok(clear("timeout")),
        Some("fail") if active_ticket => Ok(clear("fail")),
        Some("status" | "send" | "ack" | "timer" | "saved" | "recovered" | "fail") => {
            Ok(still("ignore"))
        }
        _ => Err("Unknown OBS output transaction command".into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn replay_join_ack_timer_and_new_transaction() {
        let first = step(&json!({"command":"begin","ticket":1})).unwrap();
        let query = &first["state"];
        assert_eq!(
            step(&json!({"command":"begin","ticket":2,"state":query})).unwrap()["effect"],
            "join"
        );
        assert_eq!(
            step(&json!({"command":"saved","state":query,"path":"early"})).unwrap()["effect"],
            "ignore"
        );
        let sent =
            step(&json!({"command":"send","ticket":1,"state":query,"path":"prior"})).unwrap();
        let state = &sent["state"];
        for (cmd, effect) in [("ack", "arm"), ("timer", "lookup")] {
            assert_eq!(
                step(&json!({"command":cmd,"ticket":1,"state":state})).unwrap()["effect"],
                effect
            );
            assert_eq!(
                step(&json!({"command":cmd,"ticket":2,"state":state})).unwrap()["effect"],
                "ignore"
            );
        }
        assert_eq!(
            step(&json!({"command":"recovered","ticket":1,"state":state,"path":"prior"})).unwrap()
                ["effect"],
            "timeout"
        );
        assert_eq!(
            step(&json!({"command":"recovered","ticket":1,"state":state,"path":"new"})).unwrap()["effect"],
            "complete"
        );
        assert_eq!(
            step(&json!({"command":"fail","ticket":0,"state":state})).unwrap()["effect"],
            "ignore"
        );
    }

    #[test]
    fn pause_inactive_and_record_event_keep_previous_path() {
        let decision =
            step(&json!({"command":"recordDecision","request":"PauseRecord","active":false}))
                .unwrap();
        assert_eq!(decision, json!({"effect":"notRunning","tolerated":502}));
        let status = step(&json!({"command":"recordStatus","kind":"event","active":1,"outputState":"CUSTOM_PAUSED","oldPath":"keep"})).unwrap();
        assert_eq!(
            status,
            json!({"active":false,"paused":true,"outputState":"CUSTOM_PAUSED","outputPath":"keep"})
        );
    }
}
