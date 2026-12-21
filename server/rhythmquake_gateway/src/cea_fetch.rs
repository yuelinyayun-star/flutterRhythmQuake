use crate::cea::{self, CeaRecord, CeaSourceMetrics, DEFAULT_CEA_APP_ID};
use crate::state::{GatewayState, RuntimeConfig};
use chrono::{DateTime, Utc};
use reqwest::{Client, RequestBuilder, Url};
use serde_json::{json, Value};
use std::sync::Arc;
use std::time::{Duration, Instant};

#[derive(Debug)]
pub struct Failure {
    pub message: String,
    pub status: Option<u16>,
    pub retry: Option<u64>,
}

impl From<&str> for Failure {
    fn from(message: &str) -> Self {
        Self {
            message: message.into(),
            status: None,
            retry: None,
        }
    }
}

pub struct Batch {
    pub records: Vec<CeaRecord>,
    pub raw: Vec<u8>,
    pub at: DateTime<Utc>,
    pub url: String,
    pub total: Option<u64>,
    pub cache: Option<String>,
    pub age: Option<u64>,
    pub etag: Option<String>,
}

async fn request(req: RequestBuilder) -> Result<reqwest::Response, Failure> {
    let response = req
        .timeout(Duration::from_secs(10))
        .header("Accept", "application/json")
        .header("User-Agent", "Mozilla/5.0")
        .header("Content-Type", "application/json; charset=utf-8")
        .send()
        .await
        .map_err(|e| Failure::from(e.without_url().to_string().as_str()))?;
    let code = response.status().as_u16();
    if code != 200 {
        return Err(Failure {
            message: format!("HTTP {code}"),
            status: Some(code),
            retry: response
                .headers()
                .get("retry-after")
                .and_then(|v| v.to_str().ok()?.parse().ok()),
        });
    }
    Ok(response)
}

pub async fn version(
    client: &Client,
    endpoint: &str,
    app: &str,
) -> Result<(String, Option<String>), Failure> {
    let body: Value = request(client.get(endpoint).query(&[("app_id", app)]))
        .await?
        .json()
        .await
        .map_err(|_| "invalid version response")?;
    if body["code"] != 0 {
        return Err("version request rejected".into());
    }
    let warning = body["data"]["warning_version"]
        .as_str()
        .filter(|s| !s.is_empty())
        .ok_or("missing warning_version")?;
    Ok((
        warning.to_owned(),
        body["data"]["report_version"].as_str().map(str::to_owned),
    ))
}

fn list_url(endpoint: &str, app: &str, version: &str) -> Result<Url, Failure> {
    let mut url = Url::parse(endpoint).map_err(|_| "invalid CDN URL")?;
    // Earlier deployments included pagination and app_id in CEA_CDN_URL.
    let other: Vec<_> = url
        .query_pairs()
        .filter(|(k, _)| {
            !matches!(
                k.as_ref(),
                "app_id" | "alarm_type" | "page_no" | "page_size" | "v" | "_t"
            )
        })
        .map(|(k, v)| (k.into_owned(), v.into_owned()))
        .collect();
    url.query_pairs_mut()
        .clear()
        .extend_pairs(other)
        .extend_pairs([
            ("app_id", app),
            ("alarm_type", "2"),
            ("page_no", "1"),
            ("page_size", "10"),
            ("v", version),
        ]);
    Ok(url)
}

pub async fn list(
    client: &Client,
    cfg: &RuntimeConfig,
    app: &str,
    version: Option<&str>,
) -> Result<Batch, Failure> {
    let req = match version {
        Some(v) => client.get(list_url(&cfg.cea_cdn_url, app, v)?),
        None => client.post(&cfg.cea_yjfw_url).json(&json!({
            "app_id":app, "alarm_type":2, "page_query":{"page_no":1,"page_size":10}
        })),
    };
    let resp = request(req).await?;
    let header = |name: &str| resp.headers().get(name)?.to_str().ok().map(str::to_owned);
    let (cache, age, etag) = (
        header("eo-cache-status"),
        header("age").and_then(|v| v.parse().ok()),
        header("etag"),
    );
    let url = resp.url().to_string();
    let raw = resp
        .bytes()
        .await
        .map_err(|_| "incomplete CEA response")?
        .to_vec();
    let at = Utc::now();
    let body: Value = serde_json::from_slice(&raw).map_err(|_| "invalid CEA list")?;
    if body["code"] != 0 {
        return Err("list request rejected".into());
    }
    let spots = body["data"]["spot_infos"]
        .as_array()
        .ok_or("missing spot_infos")?;
    let records = spots
        .iter()
        .map(cea::parse_cenc_cdn_spot)
        .collect::<Result<Vec<_>, _>>()
        .map_err(|e| Failure::from(e.as_str()))?;
    let total = body["data"]["page_query"]["total"].as_u64();
    if records.is_empty() && total != Some(0) {
        return Err("empty CEA page".into());
    }
    Ok(Batch {
        records,
        raw,
        at,
        url,
        total,
        cache,
        age,
        etag,
    })
}

impl CeaSourceMetrics {
    pub fn ready(&self) -> bool {
        self.backoff_until
            .is_none_or(|until| Instant::now() >= until)
    }

    pub fn observe(&mut self, start: Instant, result: &Result<Batch, Failure>) {
        self.last_poll_at = Some(Instant::now());
        self.latency_ms = Some(start.elapsed().as_secs_f64() * 1000.);
        self.polls_total += 1;
        self.push_history(u8::from(result.is_ok()));
        match result {
            Ok(batch) => {
                self.status = "ok".into();
                self.http_status = Some(200);
                self.polls_ok += 1;
                self.last_success_at = self.last_poll_at;
                self.last_error = None;
                self.total_from_upstream = batch.total;
                self.eo_cache_status = batch.cache.clone();
                self.cache_age = batch.age;
                self.etag = batch.etag.clone();
                self.consecutive_429 = 0;
                self.backoff_until = None;
            }
            Err(err) => {
                self.status = "degraded".into();
                self.http_status = err.status;
                self.last_error = Some(err.message.clone());
                if err.status == Some(429) {
                    let delay = err
                        .retry
                        .unwrap_or((5u64 << self.consecutive_429.min(4)).min(60))
                        .clamp(5, 120);
                    self.consecutive_429 = self.consecutive_429.saturating_add(1);
                    self.backoff_until = Some(Instant::now() + Duration::from_secs(delay));
                }
            }
        }
    }
}

impl GatewayState {
    async fn national_list(&self, cfg: &RuntimeConfig, v: Option<&str>) -> bool {
        let cdn = v.is_some();
        {
            let rt = self.cea.read().unwrap();
            if !(if cdn { &rt.cdn } else { &rt.yjfw }).ready() {
                return false;
            }
        }
        let start = Instant::now();
        let result = list(&self.http_client, cfg, DEFAULT_CEA_APP_ID, v).await;
        {
            let mut rt = self.cea.write().unwrap();
            let regressed = result.as_ref().is_ok_and(|batch| {
                rt.latest_event.as_ref().is_some_and(|prev| {
                    batch
                        .records
                        .first()
                        .is_none_or(|head| cea::older_than(&head.converted, Some(prev)))
                })
            });
            let metrics = if cdn { &mut rt.cdn } else { &mut rt.yjfw };
            metrics.observe(start, &result);
            if regressed {
                metrics.status = "degraded".into();
                metrics.last_error = Some("CEA list regressed".into());
                if let Some(sample) = metrics.history.back_mut() {
                    *sample = 0;
                }
            }
        }
        let Ok(b) = result else { return false };
        let (source, transport) = if cdn {
            ("cenc-cdn", "cenc-cdn-get")
        } else {
            ("yjfw-post", "yjfw-post-list")
        };
        self.process_cea_records(source, transport, &b.url, b.records, &b.raw, b.at, true)
    }

    pub(crate) fn spawn_cea_dual_poller(self: &Arc<Self>) {
        let state = self.clone();
        tokio::spawn(async move {
            let mut ticks = 10u8;
            loop {
                let cfg = state.config.read().unwrap().clone();
                if !cfg.cea_enabled {
                    tokio::time::sleep(Duration::from_secs(5)).await;
                    continue;
                }
                let start = Instant::now();
                let mut delay = cfg.cea_poll_seconds.min(cfg.cea_yjfw_poll_seconds).max(0.5);
                let result =
                    version(&state.http_client, &cfg.cea_version_url, DEFAULT_CEA_APP_ID).await;
                ticks = ticks.saturating_add(1);
                match result {
                    Ok((v, report)) => {
                        let changed = {
                            let mut rt = state.cea.write().unwrap();
                            rt.version_error = None;
                            rt.report_version = report;
                            rt.warning_version.as_ref() != Some(&v)
                        };
                        // Keep the existing simultaneous national comparison and archive.
                        if changed || ticks >= 10 {
                            let (a, b) = tokio::join!(
                                state.national_list(&cfg, Some(&v)),
                                state.national_list(&cfg, None)
                            );
                            {
                                let mut rt = state.cea.write().unwrap();
                                if rt.cdn.status == "ok" {
                                    rt.warning_version = Some(v);
                                    ticks = 0;
                                }
                            }
                            if a || b {
                                state.save_persistent_state();
                            }
                        }
                    }
                    Err(err) => {
                        if err.status == Some(429) {
                            delay = err.retry.unwrap_or(5).clamp(5, 120) as f64;
                        }
                        state.cea.write().unwrap().version_error = Some(err.message);
                        if state.national_list(&cfg, None).await {
                            state.save_persistent_state();
                        }
                    }
                }
                tokio::time::sleep(Duration::from_secs_f64(delay).saturating_sub(start.elapsed()))
                    .await;
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn uses_only_warning_version_and_replaces_legacy_parameters() {
        let body: Value = serde_json::from_slice(include_bytes!(
            "../tests/fixtures/cea_20261214/national.version.json"
        ))
        .unwrap();
        let url=list_url("https://dzyj.cenc.ac.cn/api/earthquake/event/cdn/v1/list?app_id=dkcxbftqof0h&page_no=1&page_size=10",
            DEFAULT_CEA_APP_ID,body["data"]["warning_version"].as_str().unwrap()).unwrap();
        assert_eq!(
            url.query().unwrap(),
            "app_id=dkcxbftqof0h&alarm_type=2&page_no=1&page_size=10&v=17972100000"
        );
        assert_ne!(
            body["data"]["warning_version"],
            body["data"]["report_version"]
        );
    }

    #[tokio::test]
    #[ignore = "live CENC endpoints; run explicitly on loopback"]
    async fn cea_live_loopback() {
        assert!(
            GatewayState::state_dir().is_none(),
            "use an isolated process without RQ_STATE_DIR"
        );
        let mut cfg = RuntimeConfig::from_env();
        cfg.cea_archive_directory = None;
        cfg.access_token.clear();
        let state = GatewayState::new(cfg);
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let app = crate::build_router(state.clone());
        tokio::spawn(async move {
            axum::serve(
                listener,
                app.into_make_service_with_connect_info::<std::net::SocketAddr>(),
            )
            .await
            .unwrap();
        });
        println!("CEA loopback: http://{addr}");
        state.spawn_cea_dual_poller();
        state.spawn_cea_pr();
        tokio::time::sleep(Duration::from_secs(40)).await;
        for endpoint in ["cea", "cea-pr"] {
            let snapshot: Value = state
                .http_client
                .get(format!("http://{addr}/{endpoint}/snapshot"))
                .send()
                .await
                .unwrap()
                .json()
                .await
                .unwrap();
            let health: Value = state
                .http_client
                .get(format!("http://{addr}/{endpoint}/health"))
                .send()
                .await
                .unwrap()
                .json()
                .await
                .unwrap();
            println!(
                "{endpoint}: {} {} {} {}",
                health["status"],
                health["lastError"],
                health["healthyProvinces"],
                snapshot["latest"]["EventID"]
            );
            assert!(snapshot["latest"].is_object(), "{health}");
            if endpoint == "cea-pr" {
                assert_eq!(health["healthyProvinces"], 31, "{health}");
                assert_eq!(snapshot["provinceCount"], 31);
                assert!(snapshot["latest"]["province"].is_string());
            } else {
                assert!(health["warningVersion"].is_string(), "{health}");
                assert_eq!(health["cdn"]["httpStatus"], 200);
                assert_eq!(health["yjfw"]["httpStatus"], 200);
            }
            let ws = if endpoint == "cea" {
                "cea-eew"
            } else {
                "cea-pr"
            };
            let (mut socket, _) = tokio_tungstenite::connect_async(format!("ws://{addr}/{ws}"))
                .await
                .unwrap();
            use futures_util::StreamExt;
            for kind in ["heartbeat", "snapshot"] {
                let frame = tokio::time::timeout(Duration::from_secs(4), socket.next())
                    .await
                    .unwrap()
                    .unwrap()
                    .unwrap();
                let payload: Value = serde_json::from_str(frame.to_text().unwrap()).unwrap();
                assert_eq!(payload["source"], endpoint);
                assert_eq!(payload["type"], kind);
                if kind == "snapshot" {
                    assert_eq!(payload["Data"], snapshot["latest"]);
                }
            }
        }
    }
}
