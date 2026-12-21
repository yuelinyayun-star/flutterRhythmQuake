//! Windows OBS waitForInput and waitForUnifiedEvent queue.
//! Host continuation state (expressions not yet migrated) is addressed by ID only.
use serde_json::{json, Value};
use std::collections::{HashMap, VecDeque};

const CAP: usize = 64;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn host_delay_rounds_and_only_its_ticket_can_resume() {
        let mut q = Queue::default();
        let begin = |q: &mut Queue, seconds: Value| {
            q.apply(&json!({
                "op":"beginHostDelayV1", "executionId":"first", "seconds":seconds,
            }))
            .unwrap()
        };
        let finish = |q: &mut Queue, ticket: Value| {
            q.apply(&json!({
                "op":"finishHostDelayV1", "executionId":"first", "ticket":ticket,
            }))
            .unwrap()
        };
        let first = begin(&mut q, json!(" +.0005 "));
        assert_eq!(first["delayUs"], 1_000);
        assert_eq!(finish(&mut q, json!(999))["removed"], false);
        assert_eq!(finish(&mut q, first["ticket"].clone())["removed"], true);
        let again = begin(&mut q, Value::Null);
        assert_eq!(again["delayUs"], 1_000_000);
        assert_eq!(finish(&mut q, first["ticket"].clone())["removed"], false);
        assert_eq!(finish(&mut q, again["ticket"].clone())["removed"], true);
        let invalid = begin(&mut q, json!("1.7976931348623157e308"));
        assert_eq!(invalid["configurationError"], "Infinity or NaN toInt");
        let overflow = begin(&mut q, json!("1e19"));
        assert_eq!(overflow["delayUs"], -1_000);
    }

    #[test]
    fn rejected_duration_still_evicts_at_capacity() {
        let mut q = Queue::default();
        for i in 0..64 {
            q.apply(
                &json!({"op":"enqueueHostWaiterV1","executionId":i.to_string(),
                "clockUs":0,"timeoutUs":1}),
            )
            .unwrap();
        }
        let bad = q
            .apply(&json!({"op":"enqueueHostWaiterV1","invalidDuration":true}))
            .unwrap();
        assert_eq!(bad["evictedId"], "0");
        let repeated = q
            .apply(&json!({"op":"enqueueHostWaiterV1","invalidDuration":true}))
            .unwrap();
        assert!(repeated["evictedId"].is_null());
        assert_eq!(q.0.len(), 63);
    }

    #[test]
    fn preserves_fifo_order_expiry_and_input_kind_with_bounded_continuations() {
        let mut q = Queue::default();
        for i in 0..=64 {
            let result = q
                .apply(&json!({
                    "op":"enqueueHostWaiterV1","executionId":i.to_string(),
                    "clockUs":100,"timeoutUs":if i == 1 {3} else {10},
                    "inputKind":if i <= 2 { "networkDetection" } else { "future-unknown-kind" },
                    "timeoutBehavior":if i == 1 {"stopRecord"} else {"continue"},
                }))
                .unwrap();
            if i < 64 {
                assert!(result["evictedId"].is_null());
            } else {
                assert_eq!(result["evictedId"], "0");
                assert_eq!(result["nextDeadlineUs"], 103);
            }
        }
        let events = q
            .apply(&json!({"op":"listHostWaitersV1","inputKind":"networkDetection"}))
            .unwrap();
        assert_eq!(events["candidates"], json!(["1", "2"]));
        let early = q
            .apply(&json!({"op":"expireHostWaitersV1","clockUs":102}))
            .unwrap();
        assert_eq!(early["expired"], json!([]));
        let boundary = q
            .apply(&json!({"op":"expireHostWaitersV1","clockUs":103}))
            .unwrap();
        assert_eq!(
            boundary["expired"],
            json!([{"executionId":"1","timeoutBehavior":"stopRecord"}])
        );
        let consumed = q
            .apply(&json!({"op":"takeHostWaiterV1","executionId":"2"}))
            .unwrap();
        assert_eq!(consumed["removed"], true);
        let consumed = q
            .apply(&json!({"op":"takeHostWaiterV1","executionId":"2"}))
            .unwrap();
        assert_eq!(consumed["removed"], false);
        let rest = q
            .apply(&json!({"op":"expireHostWaitersV1","clockUs":110}))
            .unwrap();
        let expected: Vec<_> = (3..=64)
            .map(|i| json!({"executionId":i.to_string(),"timeoutBehavior":"continue"}))
            .collect();
        assert_eq!(rest["expired"], json!(expected));
        assert!(rest["nextDeadlineUs"].is_null());
    }
}

struct Waiter {
    id: String,
    kind: &'static str,
    expires_us: i64,
    timeout: &'static str,
}

#[derive(Default)]
pub(super) struct Queue(VecDeque<Waiter>, HashMap<String, u64>, u64);

impl Queue {
    pub(super) fn apply(&mut self, step: &Value) -> Result<Value, String> {
        fn id(step: &Value) -> Result<&str, String> {
            step["executionId"]
                .as_str()
                .filter(|s| !s.is_empty())
                .ok_or_else(|| "Missing OBS waiter execution id".into())
        }
        let mut evicted = None;
        let mut removed = false;
        let mut expired = Vec::new();
        let mut candidates = Vec::new();
        match step["op"].as_str() {
            Some("hostDelayStatusV1") => {}
            Some("beginHostDelayV1") => {
                let id = id(step)?;
                let seconds = step["seconds"]
                    .as_str()
                    .and_then(super::condition_number)
                    .filter(|value| value.is_finite() && *value > 0.0)
                    .unwrap_or(1.0);
                let ms = seconds * 1000.0;
                if !ms.is_finite() {
                    return Ok(
                        json!({"nextDeadlineUs":null, "configurationError":"Infinity or NaN toInt"}),
                    );
                }
                // Dart on the Windows host saturates round() to i64; then its
                // Duration constructor multiplies milliseconds with wrapping.
                let delay_us = (ms.round() as i64).wrapping_mul(1000);
                if self.1.contains_key(id) {
                    return Err("Duplicate OBS fixed delay execution id".into());
                }
                self.2 = self
                    .2
                    .checked_add(1)
                    .ok_or("OBS fixed delay token exhausted")?;
                self.1.insert(id.to_owned(), self.2);
                return Ok(json!({"nextDeadlineUs":null, "delayUs":delay_us, "ticket":self.2}));
            }
            Some("finishHostDelayV1") => {
                let id = id(step)?;
                let ticket = step["ticket"]
                    .as_u64()
                    .ok_or("Missing OBS fixed delay token")?;
                if self.1.get(id) == Some(&ticket) {
                    self.1.remove(id);
                    removed = true;
                }
            }
            Some("enqueueHostWaiterV1") if step["invalidDuration"] == true => {
                // The old host evicted first at capacity even if constructing
                // the subsequent configured Duration/DateTime failed.
                if self.0.len() >= CAP {
                    evicted = self.0.pop_front().map(|waiter| waiter.id);
                }
            }
            Some("enqueueHostWaiterV1") => {
                let id = id(step)?;
                let now = step["clockUs"].as_i64().ok_or("Missing OBS clock")?;
                let delay = step["timeoutUs"]
                    .as_i64()
                    .ok_or("Missing OBS waiter duration")?;
                let expires_us = now.wrapping_add(delay);
                if !(-8_640_000_000_000_000_000..=8_640_000_000_000_000_000).contains(&expires_us) {
                    return Err("OBS waiter deadline outside DateTime range".into());
                }
                if self.0.iter().any(|waiter| waiter.id == id) {
                    return Err("Duplicate OBS waiter execution id".into());
                }
                let kind = match step["inputKind"].as_str() {
                    Some("networkDetection") => "networkDetection",
                    Some("stationChange") => "stationChange",
                    _ => "unifiedEvent",
                };
                let timeout = match step["timeoutBehavior"].as_str() {
                    Some("continue") => "continue",
                    Some("stopRecord") => "stopRecord",
                    _ => "stopScript",
                };
                if self.0.len() >= CAP {
                    evicted = self.0.pop_front().map(|waiter| waiter.id);
                }
                self.0.push_back(Waiter {
                    id: id.to_owned(),
                    kind,
                    timeout,
                    expires_us,
                });
            }
            Some("expireHostWaitersV1") => {
                let now = step["clockUs"].as_i64().ok_or("Missing OBS clock")?;
                self.0.retain(|waiter| {
                    if waiter.expires_us <= now {
                        expired.push(
                            json!({"executionId":waiter.id,"timeoutBehavior":waiter.timeout}),
                        );
                        false
                    } else {
                        true
                    }
                });
            }
            Some("listHostWaitersV1") => {
                let kind = step["inputKind"].as_str().ok_or("Missing OBS event kind")?;
                candidates.extend(
                    self.0
                        .iter()
                        .filter(|waiter| waiter.kind == kind)
                        .map(|w| &w.id),
                );
            }
            Some("hostWaiterStatusV1") => {}
            Some("takeHostWaiterV1") => {
                let id = id(step)?;
                if let Some(index) = self.0.iter().position(|waiter| waiter.id == id) {
                    self.0.remove(index);
                    removed = true;
                }
            }
            _ => return Err("Unsupported OBS waiter command".into()),
        };
        Ok(
            json!({"evictedId":evicted, "removed":removed, "expired":expired,
            "candidates":candidates, "nextDeadlineUs":self.0.iter().map(|w| w.expires_us).min()}),
        )
    }
}
