//! Tokens for active custom OBS executions within the existing recording broker.
use serde_json::{json, Value};
use std::collections::{hash_map::Entry, HashMap};

#[derive(Default)]
pub(super) struct HostExecutions {
    calls: HashMap<String, Option<u64>>,
    next_ticket: u64,
}

impl HostExecutions {
    pub(super) fn apply(&mut self, step: &Value) -> Result<Value, String> {
        let id = step["executionId"]
            .as_str()
            .ok_or("Missing OBS execution id")?;
        match step["op"].as_str() {
            Some("openHostObsExecutionV1") => {
                let opened = match self.calls.entry(id.to_owned()) {
                    Entry::Occupied(_) => false,
                    Entry::Vacant(entry) => {
                        entry.insert(None);
                        true
                    }
                };
                Ok(json!({"opened": opened}))
            }
            Some("hostObsExecutionActiveV1") => Ok(json!({"active": self.calls.contains_key(id)})),
            Some("beginHostObsActionV1") => {
                let Some(current) = self.calls.get_mut(id) else {
                    return Ok(json!({"ticket": null}));
                };
                if current.is_some() {
                    return Err("OBS execution already has an action in flight".into());
                }
                let ticket = self
                    .next_ticket
                    .checked_add(1)
                    .ok_or("OBS action tickets exhausted")?;
                self.next_ticket = ticket;
                *current = Some(ticket);
                Ok(json!({"ticket": ticket}))
            }
            Some("finishHostObsActionV1") => {
                let ticket = step["ticket"].as_u64().ok_or("Missing OBS action ticket")?;
                let success = step["success"]
                    .as_bool()
                    .ok_or("Missing OBS host action result")?;
                let Some(current) = self.calls.get_mut(id) else {
                    return Ok(json!({"accepted": false, "continue": false}));
                };
                if *current != Some(ticket) {
                    return Ok(json!({"accepted": false, "continue": false}));
                }
                *current = None;
                // The existing caller removes a failed once-per-event trigger
                // and reports the original host error.
                Ok(json!({"accepted": true, "continue": success}))
            }
            Some("closeHostObsExecutionV1") => {
                Ok(json!({"removed": self.calls.remove(id).is_some()}))
            }
            _ => Err("Unknown OBS host execution operation".into()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn separate_executions_and_restart_ignore_late_acknowledgments() {
        let mut state = HostExecutions::default();
        let ask = |state: &mut HostExecutions, op, execution_id| {
            state
                .apply(&json!({"op":op,"executionId":execution_id}))
                .unwrap()
        };
        let receipt = |state: &mut HostExecutions, id, ticket, success| {
            state.apply(&json!({"op":"finishHostObsActionV1","executionId":id,"ticket":ticket,"success":success})).unwrap()
        };
        assert_eq!(
            ask(&mut state, "openHostObsExecutionV1", "a")["opened"],
            true
        );
        assert_eq!(
            ask(&mut state, "openHostObsExecutionV1", "b")["opened"],
            true
        );
        let first = ask(&mut state, "beginHostObsActionV1", "a")["ticket"]
            .as_u64()
            .unwrap();
        let second = ask(&mut state, "beginHostObsActionV1", "b")["ticket"]
            .as_u64()
            .unwrap();
        assert_ne!(first, second);
        assert_eq!(receipt(&mut state, "a", second, true)["accepted"], false);
        assert_eq!(
            receipt(&mut state, "b", second, false),
            json!({"accepted":true,"continue":false})
        );
        assert_eq!(
            ask(&mut state, "closeHostObsExecutionV1", "a")["removed"],
            true
        );
        assert_eq!(
            ask(&mut state, "hostObsExecutionActiveV1", "a")["active"],
            false
        );
        assert_eq!(
            ask(&mut state, "openHostObsExecutionV1", "a")["opened"],
            true
        );
        let restarted = ask(&mut state, "beginHostObsActionV1", "a")["ticket"]
            .as_u64()
            .unwrap();
        assert_ne!(first, restarted);
        assert_eq!(receipt(&mut state, "a", first, true)["accepted"], false);
        assert_eq!(
            receipt(&mut state, "a", restarted, true),
            json!({"accepted":true,"continue":true})
        );
    }
}
