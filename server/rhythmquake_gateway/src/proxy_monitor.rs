use chrono::{DateTime, Utc};
use reqwest::Client;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, VecDeque};
use std::sync::{Arc, RwLock};
use std::time::{Duration, Instant};

pub const HEALTH_HISTORY_CAP: usize = 60;

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct HealthSample {
    pub ts: String,
    pub status: String, // "ok" | "degraded" | "down"
    pub latency_ms: Option<f64>,
    pub code: Option<u16>,
    pub note: Option<String>,
}

pub fn push_health_sample(
    history: &mut VecDeque<HealthSample>,
    status: &str,
    latency_ms: Option<f64>,
    code: Option<u16>,
    note: Option<String>,
) {
    history.push_back(HealthSample {
        ts: Utc::now().to_rfc3339(),
        status: status.to_string(),
        latency_ms,
        code,
        note,
    });
    while history.len() > HEALTH_HISTORY_CAP {
        history.pop_front();
    }
}

pub fn compute_uptime_percent(history: &VecDeque<HealthSample>) -> Option<f64> {
    if history.is_empty() {
        return None;
    }
    let ok_count = history.iter().filter(|s| s.status == "ok").count();
    Some(((ok_count as f64 / history.len() as f64) * 1000.0).round() / 10.0)
}

pub fn sanitize_public_error(
    http_status: Option<u16>,
    last_error: Option<&str>,
    retry_delay_secs: Option<f64>,
) -> Option<String> {
    if http_status == Some(429) {
        return Some(match retry_delay_secs {
            Some(d) if d >= 1.0 => format!("上游触发限流 (HTTP 429)，已退避 {:.0}s 后重试", d),
            _ => "上游触发限流 (HTTP 429)，正在指数退避重试".to_string(),
        });
    }
    if let Some(code) = http_status {
        if code >= 500 {
            return Some(format!("上游服务异常 (HTTP {})", code));
        }
        if code >= 400 && last_error.is_some() {
            return Some(format!("上游请求受限 (HTTP {})", code));
        }
    }
    let err = last_error?;
    let lower = err.to_ascii_lowercase();
    if lower.contains("429") || lower.contains("quota") || lower.contains("resource_exhausted") {
        return Some("上游配额耗尽 / 限流 (HTTP 429)".to_string());
    }
    if lower.contains("timeout") || lower.contains("timed out") {
        return Some("上游响应超时".to_string());
    }
    if lower.contains("dns") || lower.contains("connect") || lower.contains("connection") {
        return Some("上游网络连接异常".to_string());
    }
    if lower.contains("tls") || lower.contains("ssl") || lower.contains("certificate") {
        return Some("上游 TLS 握手异常".to_string());
    }
    Some("上游状态异常，正在自动重连".to_string())
}

fn default_node_kind() -> String {
    "relay_source".to_string()
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ProxyNodeConfig {
    pub id: String,
    pub name: String,
    pub route: String,
    pub upstream_url: String,
    pub probe_url: String,
    pub category: String,
    #[serde(default = "default_node_kind")]
    pub kind: String, // "api" | "relay_source"
    pub enabled: bool,
    pub method: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ProxyNodeSnapshot {
    pub healthy: bool,
    pub status: String,
    pub last_status_code: Option<u16>,
    pub last_latency_ms: Option<f64>,
    pub last_checked_utc: Option<String>,
    pub last_error: Option<String>,
    pub consecutive_failures: u32,
    pub total_checks: u64,
    pub total_success: u64,
    pub uptime_percent: Option<f64>,
    pub history: VecDeque<HealthSample>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ProxyNodeStatus {
    pub config: ProxyNodeConfig,
    pub healthy: bool,
    pub status: String, // "ok" | "degraded" | "down" | "paused"
    pub last_status_code: Option<u16>,
    pub last_latency_ms: Option<f64>,
    pub last_checked_utc: Option<String>,
    pub last_error: Option<String>,
    pub consecutive_failures: u32,
    pub total_checks: u64,
    pub total_success: u64,
    pub uptime_percent: Option<f64>,
    pub history: VecDeque<HealthSample>,
}

/// 对外 API 网关源（游客可见健康状态与延迟，隐藏内部上游地址）
pub fn default_api_nodes() -> Vec<ProxyNodeConfig> {
    vec![
        ProxyNodeConfig {
            id: "wauth-gateway".to_string(),
            name: "WAuth 统一身份网关".to_string(),
            route: "/api/wauth/*".to_string(),
            upstream_url: "https://quake.yuelinrhythm.top".to_string(),
            probe_url: "http://127.0.0.1:8787/health".to_string(),
            category: "AUTH / CORE".to_string(),
            kind: "api".to_string(),
            enabled: true,
            method: "GET".to_string(),
        },
    ]
}

/// 中转数据源（上游地震/气象采集源与 Web 跨域代理，仅管理员登录后可见）
pub fn default_relay_source_nodes() -> Vec<ProxyNodeConfig> {
    vec![
        ProxyNodeConfig {
            id: "jian-auth".to_string(),
            name: "Jian Auth Web 代理".to_string(),
            route: "/api/jian/auth/*".to_string(),
            upstream_url: "https://auth.sismotide.top".to_string(),
            probe_url: "https://auth.sismotide.top/".to_string(),
            category: "WEB PROXY".to_string(),
            kind: "relay_source".to_string(),
            enabled: true,
            method: "HEAD".to_string(),
        },
        ProxyNodeConfig {
            id: "palert-graphql".to_string(),
            name: "P-Alert 实时强震网 (中研院)".to_string(),
            route: "/api/palert/graphql/".to_string(),
            upstream_url: "https://palert.earth.sinica.edu.tw/graphql/".to_string(),
            probe_url: "https://palert.earth.sinica.edu.tw/realtime".to_string(),
            category: "SEISMIC / TW".to_string(),
            kind: "relay_source".to_string(),
            enabled: true,
            method: "HEAD".to_string(),
        },
        ProxyNodeConfig {
            id: "nied-lmoni".to_string(),
            name: "NIED 强震モニタ (Lmoni / LPGM)".to_string(),
            route: "/api/lmoni/ & /api/lpgm-image/".to_string(),
            upstream_url: "https://www.lmoni.bosai.go.jp".to_string(),
            probe_url: "https://www.lmoni.bosai.go.jp/monitor/".to_string(),
            category: "SEISMIC / JP".to_string(),
            kind: "relay_source".to_string(),
            enabled: true,
            method: "HEAD".to_string(),
        },
        ProxyNodeConfig {
            id: "nied-kmoni".to_string(),
            name: "NIED 强震モニタ (Kmoni)".to_string(),
            route: "/api/kmoni/".to_string(),
            upstream_url: "http://www.kmoni.bosai.go.jp".to_string(),
            probe_url: "http://www.kmoni.bosai.go.jp/".to_string(),
            category: "SEISMIC / JP".to_string(),
            kind: "relay_source".to_string(),
            enabled: true,
            method: "HEAD".to_string(),
        },
        ProxyNodeConfig {
            id: "msil-snet".to_string(),
            name: "S-net 海底地震津波观测网 (MSIL)".to_string(),
            route: "/api/snet/".to_string(),
            upstream_url: "https://www.msil.go.jp/data/tiles/smoni/".to_string(),
            probe_url: "https://www.msil.go.jp/map/ja/".to_string(),
            category: "SEISMIC / JP".to_string(),
            kind: "relay_source".to_string(),
            enabled: true,
            method: "HEAD".to_string(),
        },
        ProxyNodeConfig {
            id: "jma-bosai".to_string(),
            name: "JMA 防灾情报 JSON (Bosai)".to_string(),
            route: "/api/jma-bosai/".to_string(),
            upstream_url: "https://www.jma.go.jp/bosai/".to_string(),
            probe_url: "https://www.jma.go.jp/bosai/".to_string(),
            category: "SEISMIC / JP".to_string(),
            kind: "relay_source".to_string(),
            enabled: true,
            method: "HEAD".to_string(),
        },
        ProxyNodeConfig {
            id: "jma-xml".to_string(),
            name: "JMA 防灾气象情报 XML (Pull)".to_string(),
            route: "/api/jma-xml/".to_string(),
            upstream_url: "https://www.data.jma.go.jp/developer/xml/".to_string(),
            probe_url: "https://www.data.jma.go.jp/developer/xml/".to_string(),
            category: "SEISMIC / JP".to_string(),
            kind: "relay_source".to_string(),
            enabled: true,
            method: "HEAD".to_string(),
        },
        ProxyNodeConfig {
            id: "cma-weather".to_string(),
            name: "中国气象局 / 中国天气网聚合".to_string(),
            route: "/api/cma-weather/ & /api/china-weather-*".to_string(),
            upstream_url: "https://weather.cma.cn/api/".to_string(),
            probe_url: "https://weather.cma.cn/".to_string(),
            category: "METEO / CN".to_string(),
            kind: "relay_source".to_string(),
            enabled: true,
            method: "HEAD".to_string(),
        },
        ProxyNodeConfig {
            id: "zhejiang-typhoon".to_string(),
            name: "浙江水利台风路径接口".to_string(),
            route: "/api/zhejiang-weather/".to_string(),
            upstream_url: "https://typhoon.slt.zj.gov.cn/Api/".to_string(),
            probe_url: "https://typhoon.slt.zj.gov.cn/".to_string(),
            category: "METEO / CN".to_string(),
            kind: "relay_source".to_string(),
            enabled: true,
            method: "HEAD".to_string(),
        },
        ProxyNodeConfig {
            id: "nsmc-satellite".to_string(),
            name: "国家卫星气象中心 (风云卫星)".to_string(),
            route: "/api/nsmc/".to_string(),
            upstream_url: "https://data.nsmc.org.cn/".to_string(),
            probe_url: "https://data.nsmc.org.cn/".to_string(),
            category: "METEO / CN".to_string(),
            kind: "relay_source".to_string(),
            enabled: true,
            method: "HEAD".to_string(),
        },
    ]
}

pub fn default_proxy_nodes() -> Vec<ProxyNodeConfig> {
    let mut all = default_api_nodes();
    all.extend(default_relay_source_nodes());
    all
}

#[derive(Clone)]
pub struct ProxyProbeMonitor {
    nodes: Arc<RwLock<BTreeMap<String, ProxyNodeStatus>>>,
    client: Client,
    interval_secs: Arc<RwLock<u64>>,
}

pub const MAX_PROXY_NODES: usize = 64;

pub fn validate_custom_probe_url(raw: &str) -> Result<(), String> {
    let parsed = url::Url::parse(raw.trim()).map_err(|_| "invalid probe_url".to_string())?;
    let scheme = parsed.scheme();
    if scheme != "http" && scheme != "https" {
        return Err("probe_url must use http or https".to_string());
    }
    let Some(host) = parsed.host() else {
        return Err("probe_url must include a host".to_string());
    };
    match host {
        url::Host::Domain(domain) => {
            let lower = domain.to_ascii_lowercase();
            if lower == "localhost"
                || lower.ends_with(".localhost")
                || lower.ends_with(".local")
                || lower.ends_with(".internal")
            {
                return Err("probe_url cannot target local/internal hostnames".to_string());
            }
        }
        url::Host::Ipv4(ip) => {
            if ip.is_loopback()
                || ip.is_private()
                || ip.is_link_local()
                || ip.is_unspecified()
                || ip.is_multicast()
                || ip.is_broadcast()
                || (ip.octets()[0] == 100 && (ip.octets()[1] & 0b1100_0000) == 64)
            {
                return Err("probe_url cannot target private, loopback, or link-local IPv4".to_string());
            }
        }
        url::Host::Ipv6(ip) => {
            let seg0 = ip.segments()[0];
            let is_unique_local = (seg0 & 0xfe00) == 0xfc00;
            let is_link_local = (seg0 & 0xffc0) == 0xfe80;
            if ip.is_loopback()
                || ip.is_unspecified()
                || ip.is_multicast()
                || is_unique_local
                || is_link_local
            {
                return Err("probe_url cannot target private, loopback, or link-local IPv6".to_string());
            }
        }
    }
    Ok(())
}

impl ProxyProbeMonitor {
    pub fn new() -> Self {
        let mut map = BTreeMap::new();
        for cfg in default_proxy_nodes() {
            let initial_status = if cfg.enabled { "ok" } else { "paused" }.to_string();
            map.insert(
                cfg.id.clone(),
                ProxyNodeStatus {
                    config: cfg,
                    healthy: true,
                    status: initial_status,
                    last_status_code: None,
                    last_latency_ms: None,
                    last_checked_utc: None,
                    last_error: None,
                    consecutive_failures: 0,
                    total_checks: 0,
                    total_success: 0,
                    uptime_percent: None,
                    history: VecDeque::with_capacity(HEALTH_HISTORY_CAP),
                },
            );
        }
        let client = Client::builder()
            .timeout(Duration::from_secs(10))
            .user_agent("RhythmQuake-InterKnot-Monitor/2.0")
            .build()
            .unwrap_or_default();

        Self {
            nodes: Arc::new(RwLock::new(map)),
            client,
            interval_secs: Arc::new(RwLock::new(45)),
        }
    }

    pub fn snapshot(&self) -> Vec<ProxyNodeStatus> {
        let guard = self.nodes.read().unwrap();
        guard.values().cloned().collect()
    }

    pub fn set_node_enabled(&self, id: &str, enabled: bool) -> bool {
        let mut guard = self.nodes.write().unwrap();
        if let Some(node) = guard.get_mut(id) {
            node.config.enabled = enabled;
            if !enabled {
                node.status = "paused".to_string();
            } else if node.healthy {
                node.status = "ok".to_string();
            }
            true
        } else {
            false
        }
    }

    pub fn upsert_custom_node(&self, cfg: ProxyNodeConfig) -> Result<(), String> {
        let mut guard = self.nodes.write().unwrap();
        if !guard.contains_key(&cfg.id) && guard.len() >= MAX_PROXY_NODES {
            return Err(format!("maximum proxy nodes ({}) reached", MAX_PROXY_NODES));
        }
        let id = cfg.id.clone();
        let initial_status = if cfg.enabled { "ok" } else { "paused" }.to_string();
        guard.insert(
            id,
            ProxyNodeStatus {
                config: cfg,
                healthy: true,
                status: initial_status,
                last_status_code: None,
                last_latency_ms: None,
                last_checked_utc: None,
                last_error: None,
                consecutive_failures: 0,
                total_checks: 0,
                total_success: 0,
                uptime_percent: None,
                history: VecDeque::with_capacity(HEALTH_HISTORY_CAP),
            },
        );
        Ok(())
    }

    pub fn remove_node(&self, id: &str) -> bool {
        let mut guard = self.nodes.write().unwrap();
        guard.remove(id).is_some()
    }

    pub async fn probe_all_once(&self) {
        let configs: Vec<ProxyNodeConfig> = {
            let guard = self.nodes.read().unwrap();
            guard
                .values()
                .filter(|n| n.config.enabled)
                .map(|n| n.config.clone())
                .collect()
        };

        let mut handles = Vec::with_capacity(configs.len());
        for cfg in configs {
            let client = self.client.clone();
            handles.push(tokio::spawn(async move {
                let started = Instant::now();
                let req = if cfg.method.eq_ignore_ascii_case("HEAD") {
                    client.head(&cfg.probe_url)
                } else {
                    client.get(&cfg.probe_url)
                };
                let res = req.send().await;
                let elapsed_ms = (started.elapsed().as_secs_f64() * 1000.0 * 10.0).round() / 10.0;
                let now_utc: DateTime<Utc> = Utc::now();
                (cfg.id, res, elapsed_ms, now_utc.to_rfc3339())
            }));
        }

        for h in handles {
            if let Ok((id, res, latency_ms, stamp)) = h.await {
                let mut guard = self.nodes.write().unwrap();
                if let Some(node) = guard.get_mut(&id) {
                    node.total_checks += 1;
                    node.last_checked_utc = Some(stamp);
                    node.last_latency_ms = Some(latency_ms);
                    match res {
                        Ok(resp) => {
                            let code = resp.status().as_u16();
                            node.last_status_code = Some(code);
                            if code == 429 {
                                node.healthy = false;
                                node.status = "degraded".to_string();
                                node.last_error = Some("HTTP 429 Too Many Requests".to_string());
                                node.consecutive_failures += 1;
                                push_health_sample(
                                    &mut node.history,
                                    "degraded",
                                    Some(latency_ms),
                                    Some(429),
                                    Some("HTTP 429 限流".to_string()),
                                );
                            } else if code < 500 {
                                // Upstream reachable (even 403/405 on root HEAD means TLS/TCP/HTTP server is alive)
                                node.healthy = true;
                                node.status = "ok".to_string();
                                node.last_error = None;
                                node.consecutive_failures = 0;
                                node.total_success += 1;
                                push_health_sample(
                                    &mut node.history,
                                    "ok",
                                    Some(latency_ms),
                                    Some(code),
                                    None,
                                );
                            } else {
                                node.healthy = false;
                                node.status = "down".to_string();
                                node.last_error = Some(format!("HTTP {}", code));
                                node.consecutive_failures += 1;
                                push_health_sample(
                                    &mut node.history,
                                    "down",
                                    Some(latency_ms),
                                    Some(code),
                                    Some(format!("HTTP {}", code)),
                                );
                            }
                        }
                        Err(err) => {
                            node.healthy = false;
                            node.status = "down".to_string();
                            node.last_status_code = None;
                            let err_str = err.to_string();
                            node.last_error = Some(err_str.clone());
                            node.consecutive_failures += 1;
                            push_health_sample(
                                &mut node.history,
                                "down",
                                Some(latency_ms),
                                None,
                                sanitize_public_error(None, Some(&err_str), None),
                            );
                        }
                    }
                    node.uptime_percent = compute_uptime_percent(&node.history);
                }
            }
        }
    }

    pub fn spawn_background_loop(self) {
        tokio::spawn(async move {
            loop {
                self.probe_all_once().await;
                let secs = *self.interval_secs.read().unwrap();
                tokio::time::sleep(Duration::from_secs(secs.max(10))).await;
            }
        });
    }

    pub fn export_snapshots(&self) -> std::collections::HashMap<String, ProxyNodeSnapshot> {
        let guard = self.nodes.read().unwrap();
        guard
            .iter()
            .map(|(id, n)| {
                (
                    id.clone(),
                    ProxyNodeSnapshot {
                        healthy: n.healthy,
                        status: n.status.clone(),
                        last_status_code: n.last_status_code,
                        last_latency_ms: n.last_latency_ms,
                        last_checked_utc: n.last_checked_utc.clone(),
                        last_error: n.last_error.clone(),
                        consecutive_failures: n.consecutive_failures,
                        total_checks: n.total_checks,
                        total_success: n.total_success,
                        uptime_percent: n.uptime_percent,
                        history: n.history.clone(),
                    },
                )
            })
            .collect()
    }

    pub fn export_custom_and_overrides(&self) -> (Vec<ProxyNodeConfig>, BTreeMap<String, bool>) {
        let default_ids: std::collections::HashSet<String> = default_proxy_nodes()
            .into_iter()
            .map(|n| n.id)
            .collect();
        let guard = self.nodes.read().unwrap();
        let mut custom_nodes = Vec::new();
        let mut enabled_overrides = BTreeMap::new();
        for (id, node) in guard.iter() {
            if !default_ids.contains(id) {
                custom_nodes.push(node.config.clone());
            }
            enabled_overrides.insert(id.clone(), node.config.enabled);
        }
        (custom_nodes, enabled_overrides)
    }

    pub fn restore_custom_and_overrides(
        &self,
        custom_nodes: Vec<ProxyNodeConfig>,
        enabled_overrides: BTreeMap<String, bool>,
    ) {
        for cfg in custom_nodes {
            let _ = self.upsert_custom_node(cfg);
        }
        for (id, enabled) in enabled_overrides {
            let _ = self.set_node_enabled(&id, enabled);
        }
    }

    pub fn restore_snapshots(&self, snapshots: std::collections::HashMap<String, ProxyNodeSnapshot>) {
        let mut guard = self.nodes.write().unwrap();
        for (id, snap) in snapshots {
            if let Some(node) = guard.get_mut(&id) {
                node.healthy = snap.healthy;
                if node.config.enabled {
                    node.status = snap.status;
                }
                node.last_status_code = snap.last_status_code;
                node.last_latency_ms = snap.last_latency_ms;
                node.last_checked_utc = snap.last_checked_utc;
                node.last_error = snap.last_error;
                node.consecutive_failures = snap.consecutive_failures;
                node.total_checks = snap.total_checks;
                node.total_success = snap.total_success;
                let mut h = snap.history;
                while h.len() > HEALTH_HISTORY_CAP {
                    h.pop_front();
                }
                node.uptime_percent = compute_uptime_percent(&h).or(snap.uptime_percent);
                node.history = h;
            }
        }
    }

    pub fn summary_json(&self, is_admin: bool) -> Value {
        let all = self.snapshot();
        let visible: Vec<ProxyNodeStatus> = all
            .into_iter()
            .filter(|n| is_admin || n.config.kind == "api")
            .map(|mut n| {
                if !is_admin {
                    n.config.probe_url = "***REDACTED***".to_string();
                    n.config.upstream_url = "***REDACTED***".to_string();
                    n.last_error = sanitize_public_error(
                        n.last_status_code,
                        n.last_error.as_deref(),
                        None,
                    );
                }
                n
            })
            .collect();

        let total = visible.len();
        let enabled = visible.iter().filter(|n| n.config.enabled).count();
        let healthy = visible
            .iter()
            .filter(|n| n.config.enabled && n.healthy)
            .count();

        let api_nodes: Vec<&ProxyNodeStatus> =
            visible.iter().filter(|n| n.config.kind == "api").collect();
        let source_nodes: Vec<&ProxyNodeStatus> = visible
            .iter()
            .filter(|n| n.config.kind != "api")
            .collect();

        let api_summary = json!({
            "total": api_nodes.len(),
            "enabled": api_nodes.iter().filter(|n| n.config.enabled).count(),
            "healthy": api_nodes.iter().filter(|n| n.config.enabled && n.healthy).count(),
        });
        let source_summary = if is_admin {
            json!({
                "total": source_nodes.len(),
                "enabled": source_nodes.iter().filter(|n| n.config.enabled).count(),
                "healthy": source_nodes.iter().filter(|n| n.config.enabled && n.healthy).count(),
            })
        } else {
            Value::Null
        };

        json!({
            "total": total,
            "enabled": enabled,
            "healthy": healthy,
            "apiSummary": api_summary,
            "sourceSummary": source_summary,
            "nodes": visible,
        })
    }
}
