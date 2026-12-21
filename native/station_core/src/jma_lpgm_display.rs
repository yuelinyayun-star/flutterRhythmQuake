use crate::unified_event_policy::{b, i, jma_lpgm_same_event, s, SECOND};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};

const PREVIEW_US: i64 = 15 * SECOND;

struct Preview {
    signature: String,
    has_regions: bool,
    until: i64,
    finished: bool,
    identity: Value,
}

/// Display projection only. Admission, source records and expiry stay owned by
/// the unified engine; a hidden companion can reappear when its main expires.
#[derive(Default)]
pub struct LpgmDisplay {
    previews: HashMap<String, Preview>,
    pub speech_busy: bool,
    clock: i64,
}

impl LpgmDisplay {
    pub fn next_deadline(&self) -> Option<i64> {
        self.previews
            .values()
            .filter(|v| v.has_regions && v.until > self.clock)
            .map(|v| v.until)
            .min()
    }

    pub fn project(&mut self, active: &[Value], clock: i64) -> Value {
        self.clock = clock;
        let mut retained = HashSet::new();
        let mut hidden = HashSet::new();
        let mut links = vec![];
        for event in active
            .iter()
            .filter(|e| b(e, "isJmaLpgm") && !b(e, "isEew"))
        {
            let bulletin = &event["jmaLpgmBulletin"];
            let id = format!(
                "{}|{}",
                s(event, "$replaySessionId"),
                s(bulletin, "eventId")
            );
            retained.insert(id.clone());
            let signature = s(bulletin, "signature");
            let has_regions = b(bulletin, "hasRegions");
            let preview = self.previews.entry(id).or_insert_with(|| Preview {
                signature: signature.into(),
                has_regions,
                until: clock + PREVIEW_US,
                finished: false,
                identity: bulletin.clone(),
            });
            // A class-only relay must not replace the complete XML's preview,
            // nor extend it each time another transport repeats the same data.
            if has_regions && (!preview.has_regions || preview.signature != signature) {
                preview.signature = signature.into();
                preview.has_regions = true;
                preview.until = clock + PREVIEW_US;
                preview.finished = false;
                preview.identity = bulletin.clone();
            } else if !preview.has_regions {
                preview.identity = bulletin.clone();
            }
            if clock >= preview.until && !self.speech_busy {
                preview.finished = true;
            }
            let matching = active
                .iter()
                .filter(|info| {
                    !b(info, "isJmaLpgm")
                        && s(info, "$replaySessionId") == s(event, "$replaySessionId")
                        && jma_lpgm_same_event(info, &preview.identity)
                })
                .map(|info| i(info, "$token"))
                .collect::<Vec<_>>();
            if matching.is_empty() {
                continue;
            }
            hidden.insert(i(event, "$token"));
            links.push(json!({
                "companion": i(event, "$token"),
                "information": matching,
                "showRegions": preview.has_regions
                    && !preview.finished
                    && (clock < preview.until || self.speech_busy),
            }));
        }
        self.previews.retain(|id, _| retained.contains(id));
        json!({
            "active": active.iter().map(|e| i(e, "$token"))
                .filter(|token| !hidden.contains(token)).collect::<Vec<_>>(),
            "links": links,
        })
    }
}

#[cfg(any(target_arch = "wasm32", test))]
#[derive(Default)]
pub(crate) struct WebLpgmIngress {
    companions: Vec<(String, Value, i64)>,
}

#[cfg(any(target_arch = "wasm32", test))]
pub(crate) enum WebLpgmRoute {
    Admit,
    Ignore,
    Clear(String),
}

#[cfg(any(target_arch = "wasm32", test))]
impl WebLpgmIngress {
    pub(crate) fn route(&mut self, event: &Value, direct: bool, now: i64) -> WebLpgmRoute {
        use WebLpgmRoute::*;
        let bulletin = &event["jmaLpgmBulletin"];
        let extra = &event["$webLpgmIngress"];
        if !b(event, "isJmaLpgm") || bulletin.is_null() || extra.is_null() {
            return Admit;
        }
        let raw_id = s(bulletin, "eventId");
        let id = raw_id.trim();
        let previous_index = self.companions.iter().position(|(key, _, _)| {
            key == if !direct && s(event, "apiTypeLabel") == "Wolfx" && b(extra, "canceled") {
                raw_id
            } else {
                id
            }
        });
        let previous = previous_index.map(|j| &self.companions[j].1);
        let freshness = bulletin["freshnessEpochUs"].as_i64();
        let canceled = b(extra, "canceled");
        let active = !canceled && i(extra, "maxClass") >= 1 &&
            !freshness.is_some_and(|stamp| now - stamp > 60 * SECOND);
        if direct && !active {
            if canceled {
                if let Some(j) = previous_index { self.companions.remove(j); }
            }
            return Clear(id.into());
        }
        if !direct && s(event, "apiTypeLabel") == "Wolfx" && canceled {
            let old_stamp = previous.and_then(|old| old["freshnessEpochUs"].as_i64());
            if freshness.is_some_and(|incoming| old_stamp.is_none_or(|old| incoming >= old)) {
                if let Some(j) = previous_index { self.companions.remove(j); }
                return Clear(id.into());
            }
            return Ignore;
        }
        if canceled {
            if let Some(j) = previous_index { self.companions.remove(j); }
        } else if active && !id.is_empty() && previous.is_none_or(|old| {
            !(b(old, "hasRegions") && !b(bulletin, "hasRegions") ||
                b(old, "hasStations") && !b(extra, "hasStations")) &&
            (i(bulletin, "serial") > i(old, "serial") ||
              (i(bulletin, "serial") == i(old, "serial") &&
                s(bulletin, "signature") != s(old, "signature") &&
                extra["reportEpochUs"].as_i64().zip(old["reportEpochUs"].as_i64())
                    .is_none_or(|(new, old)| new >= old)))
        }) {
            if let Some(j) = previous_index { self.companions.remove(j); }
            let mut next = bulletin.clone();
            next["hasStations"] = extra["hasStations"].clone();
            next["reportEpochUs"] = extra["reportEpochUs"].clone();
            self.companions.push((id.into(), next, i(event, "$token")));
            if self.companions.len() > 100 { self.companions.remove(0); }
        }
        Admit
    }

    pub(crate) fn rows(&self) -> impl Iterator<Item = (&str, i64)> {
        self.companions.iter().map(|(id, _, token)| (id.as_str(), *token))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn web_lpgm_keeps_official_details_and_rejects_old_relay_cancellation() {
        let mut ingress = WebLpgmIngress::default();
        let full = json!({"$token":1,"isJmaLpgm":true,"apiTypeLabel":"JMA · VXSE62",
            "jmaLpgmBulletin":{"eventId":"A","serial":1,"hasRegions":true,"freshnessEpochUs":10},
            "$webLpgmIngress":{"maxClass":3,"hasStations":true,"reportEpochUs":10}});
        assert!(matches!(ingress.route(&full, true, 10), WebLpgmRoute::Admit));
        let class_only = json!({"$token":2,"isJmaLpgm":true,"apiTypeLabel":"Wolfx",
            "jmaLpgmBulletin":{"eventId":"A","serial":2,"hasRegions":false,"freshnessEpochUs":20},
            "$webLpgmIngress":{"maxClass":3,"hasStations":false,"reportEpochUs":20}});
        assert!(matches!(ingress.route(&class_only, false, 20), WebLpgmRoute::Admit));
        assert_eq!(ingress.rows().collect::<Vec<_>>(), vec![("A", 1)]);
        let mut cancel = class_only;
        cancel["$webLpgmIngress"]["canceled"] = json!(true);
        cancel["jmaLpgmBulletin"]["freshnessEpochUs"] = json!(9);
        assert!(matches!(ingress.route(&cancel, false, 20), WebLpgmRoute::Ignore));
        assert_eq!(ingress.rows().collect::<Vec<_>>(), vec![("A", 1)]);
        cancel["jmaLpgmBulletin"]["freshnessEpochUs"] = json!(10);
        assert!(matches!(ingress.route(&cancel, false, 20), WebLpgmRoute::Clear(id) if id == "A"));
        assert_eq!(ingress.rows().count(), 0);
        assert!(matches!(ingress.route(&full, true, 10 + 60 * SECOND + 1), WebLpgmRoute::Clear(id) if id == "A"));
    }

    fn info(source: &str, id: &str, token: i64) -> Value {
        json!({"$token":token,"source":source,"eventId":id,"isEew":false})
    }
    fn companion() -> Value {
        json!({"$token":2,"source":"jmaLpgm","isJmaLpgm":true,
            "jmaLpgmBulletin":{"eventId":"20261108010441","signature":"original",
                "hasRegions":true}})
    }

    #[test]
    fn combined_restores_after_fifteen_seconds_and_speech() {
        let mut state = LpgmDisplay::default();
        let active = vec![info("jmaEqlist", "20261108010441", 1), companion()];
        let first = state.project(&active, 0);
        assert_eq!(first["active"], json!([1]));
        assert_eq!(first["links"][0]["showRegions"], true);
        assert_eq!(state.next_deadline(), Some(PREVIEW_US));
        state.speech_busy = true;
        assert_eq!(
            state.project(&active, PREVIEW_US)["links"][0]["showRegions"],
            true
        );
        assert_eq!(state.next_deadline(), None);
        state.speech_busy = false;
        assert_eq!(
            state.project(&active, PREVIEW_US)["links"][0]["showRegions"],
            false
        );
        state.speech_busy = true;
        assert_eq!(
            state.project(&active, PREVIEW_US + SECOND)["links"][0]["showRegions"],
            false
        );
        // Expiry of the ordinary report reveals the retained standalone event.
        let standalone = state.project(&[companion()], PREVIEW_US + SECOND);
        assert_eq!(standalone["active"], json!([2]));
        assert_eq!(standalone["links"], json!([]));
    }

    #[test]
    fn p2p_is_supported_but_other_information_and_eew_are_untouched() {
        let mut state = LpgmDisplay::default();
        for source in ["jmaEqlist", "p2pJmaEqlist"] {
            let result = state.project(&[info(source, "20261108010441", 1), companion()], 0);
            assert_eq!(result["active"], json!([1]));
        }
        for source in ["cwaEqlist", "cencEqlist", "usgsEqlist", "jmaEew"] {
            let mut ordinary = info(source, "20261108010441", 1);
            ordinary["isEew"] = json!(source == "jmaEew");
            let result = state.project(&[ordinary, companion()], 0);
            assert_eq!(result["active"], json!([1, 2]));
            assert_eq!(result["links"], json!([]));
        }
        let mut replay = companion();
        replay["$replaySessionId"] = json!("replay");
        assert_eq!(
            state.project(&[info("jmaEqlist", "20261108010441", 1), replay], 0,)["links"],
            json!([])
        );
    }

    #[test]
    fn duplicates_do_not_restart_preview_and_new_full_revision_does() {
        let mut state = LpgmDisplay::default();
        let mut active = vec![info("jmaEqlist", "20261108010441", 1), companion()];
        state.project(&active, 0);
        assert_eq!(
            state.project(&active, PREVIEW_US)["links"][0]["showRegions"],
            false
        );
        active[1]["jmaLpgmBulletin"]["signature"] = json!("class-only-relay");
        active[1]["jmaLpgmBulletin"]["hasRegions"] = json!(false);
        assert_eq!(
            state.project(&active, PREVIEW_US)["links"][0]["showRegions"],
            false
        );
        active[1]["jmaLpgmBulletin"]["signature"] = json!("new-full-revision");
        active[1]["jmaLpgmBulletin"]["hasRegions"] = json!(true);
        assert_eq!(
            state.project(&active, PREVIEW_US)["links"][0]["showRegions"],
            true
        );
        assert_eq!(state.next_deadline(), Some(2 * PREVIEW_US));
        state.project(&[], 2 * PREVIEW_US);
        assert_eq!(state.next_deadline(), None);
        assert!(state.previews.is_empty());
    }

    #[test]
    fn class_only_repeat_preserves_the_complete_p2p_identity() {
        let mut state = LpgmDisplay::default();
        let ordinary = json!({"$token":1,"source":"p2pJmaEqlist",
            "eventId":"2026-11-08 01:04:00","timeZone":9,
            "originTime":"2026-11-08T01:04:00",
            "lat":34.9,"lng":137.7,"magnitude":5.7,"depth":40});
        let mut complete = companion();
        complete["jmaLpgmBulletin"]["originEpochUs"] =
            json!(crate::unified_event_policy::instant(&ordinary, "originTime").unwrap());
        for key in ["lat", "lng", "magnitude", "depth"] {
            complete["jmaLpgmBulletin"][key] = ordinary[key].clone();
        }
        assert_eq!(
            state.project(&[ordinary.clone(), complete], 0)["active"],
            json!([1])
        );
        let mut summary = companion();
        summary["jmaLpgmBulletin"]["hasRegions"] = json!(false);
        summary["jmaLpgmBulletin"]["signature"] = json!("class-only");
        let update = state.project(&[ordinary, summary], PREVIEW_US);
        assert_eq!(update["active"], json!([1]));
        assert_eq!(update["links"][0]["showRegions"], false);
    }
}
