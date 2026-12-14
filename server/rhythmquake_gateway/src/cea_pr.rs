use crate::cea::older_than;
use crate::cea_fetch::{list, version, Batch, Failure};
use crate::state::{GatewayState, RuntimeConfig};
use chrono::Utc;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, VecDeque};
use std::sync::{Arc, RwLock};
use std::time::{Duration, Instant};
use tokio::sync::broadcast;

// Release mini-program configuration v58. These are publishing networks,
// not epicentre locations. National and test accounts are excluded.
pub const PROVINCES: [(&str, &str); 31] = [
    ("甘肃", "dkdco8fp1n29"),
    ("四川", "jlgdugo1oifc"),
    ("北京", "dpy5rsc2zzep"),
    ("海南", "dkg67hzs5u69"),
    ("河北", "dkdc0x13wvsx"),
    ("新疆", "dkg5ddyw01kx"),
    ("广东", "dkdccx9ldzwh"),
    ("江苏", "dkdd7p1kahoh"),
    ("安徽", "dopdvog4fim9"),
    ("上海", "dophp7576p6p"),
    ("贵州", "doplp1n82sch"),
    ("天津", "dopmqd8mw0e9"),
    ("陕西", "dopgbktlr2td"),
    ("宁夏", "donnrac7q4g1"),
    ("福建", "dopx7fmkf18h"),
    ("江西", "dp045wriv6dd"),
    ("辽宁", "dpb408jj91q9"),
    ("浙江", "dpqcusq8ctfl"),
    ("湖北", "dpw2zk8cu1oh"),
    ("青海", "doplg1roj475"),
    ("内蒙古", "dp4rw2h79c01"),
    ("山西", "dopmdvabu9s1"),
    ("云南", "dp0i22654uf5"),
    ("广西", "dp18nm01a9kx"),
    ("河南", "dpx8o9smyqdd"),
    ("吉林", "dpxg86itciyp"),
    ("山东", "dq3jb3raal8h"),
    ("重庆", "dqiz92g2cw75"),
    ("黑龙江", "drhl102u3qpt"),
    ("湖南", "dtuzi85h4g75"),
    ("西藏", "e76jgn4e7dvl"),
];

#[derive(Debug, Default, Clone, Serialize, Deserialize)]
pub struct Snapshot {
    pages: BTreeMap<String, Vec<Value>>,
    seen: BTreeMap<String, VecDeque<String>>,
    pushes: VecDeque<Value>,
}

impl Snapshot {
    fn recent(&self) -> Vec<&Value> {
        let mut all: Vec<_> = self.pages.values().flatten().collect();
        all.sort_by_key(|v| std::cmp::Reverse((v["OriginTime"].as_str(), v["ReportNum"].as_u64())));
        all
    }

    fn ingest(&mut self, province: &str, batch: &Batch) -> Result<Vec<Value>, Failure> {
        let page: Vec<_> = batch
            .records
            .iter()
            .map(|rec| {
                let mut event = rec.converted.clone();
                event["type"] = json!("cea-pr");
                event["province"] = json!(province);
                event
            })
            .collect();
        let previous = self.pages.get(province);
        if let Some(old) = previous.and_then(|p| p.first()) {
            if page.first().is_none_or(|e| older_than(e, Some(old))) {
                return Err("provincial list regressed".into());
            }
        }
        let seen = self.seen.entry(province.to_owned()).or_default();
        let mut alerts = Vec::new();
        for (rec, event) in batch.records.iter().zip(&page).rev() {
            if seen.contains(&rec.fingerprint) {
                continue;
            }
            seen.push_back(rec.fingerprint.clone());
            if seen.len() > 128 {
                seen.pop_front();
            }
            if let Some(old) = previous {
                let same = old.iter().find(|v| v["EventID"] == event["EventID"]);
                if older_than(event, same.or_else(|| old.first())) {
                    continue;
                }
                alerts.push(event.clone());
            } else if page.first() != Some(event) {
                continue;
            }
            self.pushes.push_front(json!({"province":province,"receivedAtUtc":batch.at,"raw":rec.raw_item,"converted":event}));
            self.pushes.truncate(5);
        }
        self.pages.insert(province.to_owned(), page);
        Ok(alerts)
    }
}

#[derive(Default)]
struct Runtime {
    snapshot: Snapshot,
    checks: BTreeMap<&'static str, (Instant, Value)>,
    history: VecDeque<u8>,
}

pub struct Provincial {
    pub tx: broadcast::Sender<String>,
    runtime: RwLock<Runtime>,
}

impl Default for Provincial {
    fn default() -> Self {
        Self {
            tx: broadcast::channel(128).0,
            runtime: RwLock::default(),
        }
    }
}

impl Provincial {
    pub fn restore(&self, snapshot: Snapshot) {
        self.runtime.write().unwrap().snapshot = snapshot;
    }
    pub fn snapshot(&self) -> Snapshot {
        self.runtime.read().unwrap().snapshot.clone()
    }
    pub fn pushes(&self) -> Value {
        json!(self.runtime.read().unwrap().snapshot.pushes)
    }
    pub fn latest(&self) -> Value {
        self.runtime
            .read()
            .unwrap()
            .snapshot
            .recent()
            .first()
            .copied()
            .cloned()
            .unwrap_or_default()
    }
    pub fn public_snapshot(&self) -> Value {
        let rt = self.runtime.read().unwrap();
        let items = rt.snapshot.recent();
        json!({"source":"cea-pr","latest":items.first(),"recent":items,"provinceCount":rt.snapshot.pages.len()})
    }
    pub fn heartbeat(&self) -> Value {
        json!({"type":"heartbeat","source":"cea-pr","serverTimeUtc":Utc::now().to_rfc3339()})
    }
    pub fn health(&self, cfg: &RuntimeConfig) -> (Value, bool) {
        let rt = self.runtime.read().unwrap();
        let mut ok = 0;
        let mut checks = BTreeMap::new();
        for (province, _) in PROVINCES {
            let mut entry = json!({"status":"starting"});
            if let Some((when, value)) = rt.checks.get(province) {
                entry = value.clone();
                let age = when.elapsed().as_secs_f64();
                entry["lastPollAgeSeconds"] = json!(age);
                if age > cfg.cea_pr_poll_seconds * 2. + 30. {
                    entry["status"] = json!("stale");
                }
                if entry["status"] == "ok" {
                    ok += 1;
                }
            }
            if !cfg.cea_pr_enabled {
                entry["status"] = json!("disabled");
            }
            checks.insert(province, entry);
        }
        let status = if !cfg.cea_pr_enabled {
            "disabled"
        } else if ok == PROVINCES.len() {
            "ok"
        } else if rt.checks.is_empty() {
            "starting"
        } else if ok == 0 {
            "down"
        } else {
            "degraded"
        };
        (
            json!({"status":status,"enabled":cfg.cea_pr_enabled,"healthyProvinces":ok,
            "provinceCount":PROVINCES.len(),"pollSeconds":cfg.cea_pr_poll_seconds,
            "history":rt.history,"provinces":checks}),
            ok > 0 || !cfg.cea_pr_enabled,
        )
    }
}

impl GatewayState {
    async fn check_province(
        &self,
        cfg: &RuntimeConfig,
        province: &str,
        app: &str,
        applied: &mut Option<String>,
    ) -> Result<bool, Failure> {
        let v = match version(&self.http_client, &cfg.cea_version_url, app).await {
            Ok((warning, _)) => Some(warning),
            Err(e) if e.status == Some(429) => return Err(e),
            Err(_) => None,
        };
        if v.is_some() && v.as_deref() != Some("0") && v == *applied {
            return Ok(false);
        }
        let mut cdn = v.is_some();
        let batch = match list(&self.http_client, cfg, app, v.as_deref()).await {
            Err(e) if cdn && e.status != Some(429) => {
                cdn = false;
                list(&self.http_client, cfg, app, None).await?
            }
            other => other?,
        };
        let mut rt = self.cea_pr.runtime.write().unwrap();
        let first = !rt.snapshot.pages.contains_key(province);
        let alerts = rt.snapshot.ingest(province, &batch)?;
        drop(rt);
        if cdn {
            *applied = v;
        } else {
            *applied = None;
        }
        for event in &alerts {
            let _ = self.cea_pr.tx.send(event.to_string());
        }
        Ok(first || !alerts.is_empty())
    }

    pub(crate) fn spawn_cea_pr(self: &Arc<Self>) {
        let cfg = self.config.read().unwrap().clone();
        if !cfg.cea_pr_enabled {
            return;
        }
        for (i, (province, app)) in PROVINCES.into_iter().enumerate() {
            let state = self.clone();
            let cfg = cfg.clone();
            tokio::spawn(async move {
                let interval = cfg.cea_pr_poll_seconds;
                tokio::time::sleep(Duration::from_secs_f64(
                    interval * i as f64 / PROVINCES.len() as f64,
                ))
                .await;
                let mut applied = None;
                loop {
                    let start = Instant::now();
                    let result = state
                        .check_province(&cfg, province, app, &mut applied)
                        .await;
                    let error = result.as_ref().err();
                    let retry = error
                        .filter(|e| e.status == Some(429))
                        .map(|e| e.retry.unwrap_or(60).max(5));
                    let value = json!({"status":if result.is_ok(){"ok"}else{"down"},
                        "warningVersion":applied,"lastError":error.map(|e|&e.message),
                        "latencyMs":start.elapsed().as_millis()});
                    let save = {
                        let mut rt = state.cea_pr.runtime.write().unwrap();
                        rt.checks.insert(province, (Instant::now(), value));
                        rt.history.push_back(u8::from(result.is_ok()));
                        if rt.history.len() > 30 {
                            rt.history.pop_front();
                        }
                        result.unwrap_or(false)
                    };
                    if save {
                        state.save_persistent_state();
                    }
                    let wait = Duration::from_secs_f64(interval).saturating_sub(start.elapsed());
                    tokio::time::sleep(wait.max(Duration::from_secs(retry.unwrap_or(0)))).await;
                }
            });
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::cea::parse_cenc_cdn_spot;

    fn fixture(bytes: &[u8]) -> Batch {
        let data: Value = serde_json::from_slice(bytes).unwrap();
        let records = data["data"]["spot_infos"]
            .as_array()
            .unwrap()
            .iter()
            .map(|item| parse_cenc_cdn_spot(item).unwrap())
            .collect();
        Batch {
            records,
            raw: bytes.to_vec(),
            at: Utc::now(),
            url: String::new(),
            total: data["data"]["page_query"]["total"].as_u64(),
            cache: None,
            age: None,
            etag: None,
        }
    }

    #[test]
    fn distinct_issuers_survive_restore_without_rebroadcast() {
        let mut snapshot = Snapshot::default();
        let gansu = fixture(include_bytes!(
            "../tests/fixtures/cea_20261214/gansu.list.json"
        ));
        let shaanxi = fixture(include_bytes!(
            "../tests/fixtures/cea_20261214/shaanxi.list.json"
        ));
        let sichuan = fixture(include_bytes!(
            "../tests/fixtures/cea_20261214/sichuan.list.json"
        ));
        assert!(snapshot.ingest("甘肃", &gansu).unwrap().is_empty());
        assert!(snapshot.ingest("陕西", &shaanxi).unwrap().is_empty());
        assert!(snapshot.ingest("四川", &sichuan).unwrap().is_empty());
        let mut restored: Snapshot =
            serde_json::from_slice(&serde_json::to_vec(&snapshot).unwrap()).unwrap();
        assert!(restored.ingest("甘肃", &gansu).unwrap().is_empty());
        let items = restored.recent();
        assert_eq!(items.len(), 30);
        assert_eq!(items[0]["EventID"], items[1]["EventID"]);
        assert_ne!(items[0]["ID"], items[1]["ID"]);
        assert_ne!(items[0]["province"], items[1]["province"]);
        assert_eq!(restored.pages["四川"][0]["province"], "四川");
        assert_eq!(restored.pages["四川"][0]["ReportNum"], 2);
        assert_eq!(restored.pages["四川"][0]["HypoCenter"], "云南楚雄州武定县");
        assert_eq!(
            PROVINCES
                .iter()
                .map(|x| x.1)
                .collect::<std::collections::BTreeSet<_>>()
                .len(),
            31
        );
        assert!(!PROVINCES
            .iter()
            .any(|x| x.1 == crate::cea::DEFAULT_CEA_APP_ID));
    }

    #[tokio::test]
    async fn national_seed_and_old_record_cannot_roll_back() {
        let mut cfg = RuntimeConfig::from_env();
        cfg.cea_archive_directory = None;
        let state = GatewayState::new(cfg);
        let mut rx = state.cea_tx.subscribe();
        let batch = fixture(include_bytes!(
            "../tests/fixtures/cea_20261214/national.list.json"
        ));
        let stale = fixture(include_bytes!(
            "../tests/fixtures/cea_20261214/national.stale.json"
        ));
        assert_eq!(stale.total, Some(522));
        assert_eq!(batch.total, Some(524));
        let accept = |page: &Batch| {
            state.process_cea_records(
                "cenc-cdn",
                "cenc-cdn-get",
                crate::cea::DEFAULT_CEA_CDN_URL,
                page.records.clone(),
                &page.raw,
                page.at,
                true,
            )
        };
        assert!(accept(&stale));
        assert_eq!(
            state.latest_cea_client_event()["EventID"],
            "202612120021.0001"
        );
        assert!(rx.try_recv().is_err());
        assert!(accept(&batch));
        for id in ["202612140513.0001", "202612140811.0001"] {
            let event: Value = serde_json::from_str(&rx.try_recv().unwrap()).unwrap();
            assert_eq!(event["EventID"], id);
            assert_eq!(event["type"], "cenc_eew");
        }
        assert!(rx.try_recv().is_err());
        let initial = state.cea_snapshot_payload();
        assert_eq!(initial["latest"]["EventID"], "202612140811.0001");
        assert!(!accept(&stale));
        assert!(!accept(&batch));
        assert_eq!(state.cea_snapshot_payload()["recent"], initial["recent"]);
        assert_eq!(state.latest_cea_client_event(), initial["latest"]);
        assert!(rx.try_recv().is_err());
    }
}
