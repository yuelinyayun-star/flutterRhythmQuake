use base64::Engine as _;
use chrono::{DateTime, Duration as ChronoDuration, TimeZone, Utc};
use futures_util::{SinkExt, StreamExt};
use reqwest::Client;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, VecDeque};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant};
use tokio::sync::{broadcast, mpsc, Notify};

use crate::archive::{atomic_write_bytes, atomic_write_json, sha256_hex, BoundedArchive};
use crate::kma::{
    canonical_data_md5, decode_header, decode_raw_levels, decode_stations, fan_compatible_mmi,
    format_kst_iso, format_kst_timestamp, frame_level_capacity, reject_html_response, Fetched,
    FrameHeader, KmaParseError, KmaServerClock, Station,
};
use crate::proxy_monitor::ProxyProbeMonitor;
use crate::sasmex::{
    canonical_json_fingerprint, event_is_current, parse_alert_list, parse_alert_summary,
    parse_cap_xml, parse_firestore_document, parse_sasno_event, parse_sidesis_message,
    parse_socket_io_frame, socket_url_with_engine_query, to_client_payload,
};

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct RuntimeConfig {
    pub host: String,
    pub port: u16,
    pub official_base_url: String,
    pub target_lag_seconds: i64,
    pub lag_retry_seconds: i64,
    pub request_timeout_seconds: f64,
    pub stale_after_seconds: f64,
    pub heartbeat_seconds: f64,
    pub max_clients: usize,
    pub access_token: String,
    pub admin_token: String,
    pub kma_enabled: bool,
    pub sasmex_enabled: bool,
    pub sasno_primary_source: String, // "firestore" or "socket-io"
    pub sasno_project_id: String,
    pub sasno_poll_seconds: f64,
    pub sasmex_base_url: String,
    pub sasmex_poll_seconds: f64,
    pub sasmex_timeout_seconds: f64,
    pub sasmex_stale_after_seconds: f64,
    pub sidesis_url: String,
    pub sidesis_reconnect_seconds: f64,
    pub sidesis_timeout_seconds: f64,
    pub sidesis_stale_after_seconds: f64,
    pub anomaly_directory: Option<PathBuf>,
    pub anomaly_max_pending_bytes: u64,
    pub sasmex_archive_directory: Option<PathBuf>,
    pub sasmex_archive_max_pending_bytes: u64,
    pub sasmex_compare_directory: Option<PathBuf>,
    pub dual_monitor_enabled: bool,
}

impl RuntimeConfig {
    pub fn from_env() -> Self {
        let env_str = |k: &str, def: &str| {
            std::env::var(k)
                .ok()
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| def.to_string())
        };
        let env_opt_path = |k: &str| {
            std::env::var(k)
                .ok()
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .map(PathBuf::from)
        };
        let access_token = std::env::var("KMA_RELAY_TOKEN")
            .unwrap_or_default()
            .trim()
            .to_string();
        // Admin token must be configured explicitly via RQ_ADMIN_TOKEN; never fall back to a
        // hardcoded secret or reuse the client access token.
        let admin_token = std::env::var("RQ_ADMIN_TOKEN")
            .unwrap_or_default()
            .trim()
            .to_string();

        Self {
            host: env_str("KMA_RELAY_HOST", "0.0.0.0"),
            port: env_str("KMA_RELAY_PORT", "8765").parse().unwrap_or(8765),
            official_base_url: env_str("KMA_PEWS_BASE_URL", "https://www.weather.go.kr/pews")
                .trim_end_matches('/')
                .to_string(),
            target_lag_seconds: env_str("KMA_TARGET_LAG_SECONDS", "1").parse().unwrap_or(1),
            lag_retry_seconds: env_str("KMA_LAG_RETRY_SECONDS", "2").parse().unwrap_or(2),
            request_timeout_seconds: env_str("KMA_REQUEST_TIMEOUT_SECONDS", "3")
                .parse()
                .unwrap_or(3.0),
            stale_after_seconds: env_str("KMA_STALE_AFTER_SECONDS", "5")
                .parse()
                .unwrap_or(5.0),
            heartbeat_seconds: env_str("KMA_HEARTBEAT_SECONDS", "25")
                .parse()
                .unwrap_or(25.0),
            max_clients: env_str("KMA_MAX_CLIENTS", "500").parse().unwrap_or(500),
            access_token,
            admin_token,
            kma_enabled: true,
            sasmex_enabled: true,
            sasno_primary_source: env_str("SASMEX_PRIMARY_SOURCE", "firestore"),
            sasno_project_id: env_str("SASNO_PROJECT_ID", "sasno-d79e1"),
            sasno_poll_seconds: env_str("SASNO_POLL_SECONDS", "5").parse().unwrap_or(5.0),
            sasmex_base_url: env_str("SASMEX_BASE_URL", "https://rss.sasmex.net")
                .trim_end_matches('/')
                .to_string(),
            sasmex_poll_seconds: env_str("SASMEX_POLL_SECONDS", "10").parse().unwrap_or(10.0),
            sasmex_timeout_seconds: env_str("SASMEX_REQUEST_TIMEOUT_SECONDS", "15")
                .parse()
                .unwrap_or(15.0),
            sasmex_stale_after_seconds: env_str("SASMEX_STALE_AFTER_SECONDS", "90")
                .parse()
                .unwrap_or(90.0),
            sidesis_url: env_str("SIDESIS_SOCKET_URL", "wss://sidesis.iigea.org/socket.io/"),
            sidesis_reconnect_seconds: env_str("SIDESIS_RECONNECT_SECONDS", "3")
                .parse()
                .unwrap_or(3.0),
            sidesis_timeout_seconds: env_str("SIDESIS_SOCKET_TIMEOUT_SECONDS", "20")
                .parse()
                .unwrap_or(20.0),
            sidesis_stale_after_seconds: env_str("SIDESIS_STALE_AFTER_SECONDS", "90")
                .parse()
                .unwrap_or(90.0),
            anomaly_directory: env_opt_path("KMA_ANOMALY_DIRECTORY"),
            anomaly_max_pending_bytes: env_str(
                "KMA_ANOMALY_MAX_PENDING_BYTES",
                &(64 * 1024 * 1024).to_string(),
            )
            .parse()
            .unwrap_or(64 * 1024 * 1024),
            sasmex_archive_directory: env_opt_path("SASMEX_ARCHIVE_DIRECTORY"),
            sasmex_archive_max_pending_bytes: env_str(
                "SASMEX_ARCHIVE_MAX_PENDING_BYTES",
                &(64 * 1024 * 1024).to_string(),
            )
            .parse()
            .unwrap_or(64 * 1024 * 1024),
            sasmex_compare_directory: env_opt_path("SASMEX_COMPARE_DIRECTORY"),
            dual_monitor_enabled: std::env::var("SASMEX_DUAL_MONITOR_ENABLED")
                .map(|v| v != "0" && !v.eq_ignore_ascii_case("false"))
                .unwrap_or(true),
        }
    }

    pub fn firestore_document_url(&self) -> String {
        format!(
            "https://firestore.googleapis.com/v1/projects/{}/databases/(default)/documents/app/events",
            self.sasno_project_id
        )
    }

    pub fn primary_endpoint(&self) -> String {
        if self.sasno_primary_source == "firestore" {
            self.firestore_document_url()
        } else {
            self.sidesis_url.clone()
        }
    }
}

#[derive(Clone, Debug, Serialize)]
pub struct ClientInfo {
    pub id: u64,
    pub channel: String,
    pub remote_addr: String,
    pub connected_at_utc: String,
    pub messages_sent: u64,
}

#[derive(Clone, Debug, Serialize)]
pub struct CommissionPost {
    pub id: u64,
    pub timestamp_utc: String,
    pub channel: String,
    pub level: String, // "INFO", "ALERT", "WARN", "ERROR"
    pub title: String,
    pub summary: String,
    pub payload: Value,
}

#[derive(Default)]
pub struct KmaRuntimeState {
    pub clock: KmaServerClock,
    pub stations: Vec<Station>,
    pub station_digest: Option<String>,
    pub latest_data: Option<Value>,
    pub latest_raw_mmi: Option<Vec<i32>>,
    pub latest_timestamp_utc: Option<String>,
    pub latest_phase: Option<u8>,
    pub latest_event_id: Option<String>,
    pub latest_md5: Option<String>,
    pub latest_frame_utc: Option<DateTime<Utc>>,
    pub latest_received_instant: Option<Instant>,
    pub last_official_status: Option<u16>,
    pub consecutive_failures: u64,
    pub accepted_frames: u64,
    pub latest_pews_event: Option<Value>,
    pub pews_event_key: Option<(u8, Vec<u8>)>,
    pub pews_detail_key: Option<(String, u8)>,
    pub pews_detail_original: Option<String>,
    pub pews_detail_abort: Option<tokio::task::AbortHandle>,
    pub station_input: Option<(String, Fetched)>,
    pub station_attempt: Option<(String, Fetched)>,
}

pub struct SasnoFirestoreState {
    pub latest_event: Option<Value>,
    pub latest_fingerprint: Option<String>,
    pub last_poll_at: Option<DateTime<Utc>>,
    pub last_change_at: Option<DateTime<Utc>>,
    pub last_error: Option<String>,
    pub consecutive_failures: u32,
    pub accepted_updates: u64,
    pub latest_document_event_id: Option<String>,
    pub baseline_initialized: bool,
    pub ignored_old_events: u64,
    pub duplicate_contents: u64,
    pub last_http_status: Option<u16>,
    pub retry_delay_seconds: f64,
    pub next_attempt_at: Option<String>,
    pub highest_epoch_ms: i64,
    pub seen_fingerprints: VecDeque<String>,
}

impl Default for SasnoFirestoreState {
    fn default() -> Self {
        Self {
            latest_event: None,
            latest_fingerprint: None,
            last_poll_at: None,
            last_change_at: None,
            last_error: None,
            consecutive_failures: 0,
            accepted_updates: 0,
            latest_document_event_id: None,
            baseline_initialized: false,
            ignored_old_events: 0,
            duplicate_contents: 0,
            last_http_status: None,
            retry_delay_seconds: 5.0,
            next_attempt_at: None,
            highest_epoch_ms: 0,
            seen_fingerprints: VecDeque::new(),
        }
    }
}

impl SasnoFirestoreState {
    pub fn snapshot(&self) -> Value {
        json!({
            "source": "sasmex",
            "Data": self.latest_event,
            "lastPollAtUtc": self.last_poll_at.map(|d| d.to_rfc3339()),
            "lastChangeAtUtc": self.last_change_at.map(|d| d.to_rfc3339()),
            "fingerprint": self.latest_fingerprint,
        })
    }

    pub fn health(&self, stale_after_seconds: f64) -> Value {
        let age = self
            .last_poll_at
            .map(|d| ((Utc::now() - d).num_milliseconds().max(0) as f64) / 1000.0);
        let healthy = age
            .map(|a| a <= stale_after_seconds && self.last_error.is_none())
            .unwrap_or(false);
        let age_rounded = age.map(|a| (a * 1000.0).round() / 1000.0);
        let latest_id = self
            .latest_event
            .as_ref()
            .and_then(|e| e.get("id"))
            .cloned()
            .unwrap_or(Value::Null);
        json!({
            "status": if healthy { "ok" } else { "degraded" },
            "healthy": healthy,
            "lastPollAtUtc": self.last_poll_at.map(|d| d.to_rfc3339()),
            "lastChangeAtUtc": self.last_change_at.map(|d| d.to_rfc3339()),
            "lastPollAgeSeconds": age_rounded,
            "lastError": self.last_error,
            "consecutiveFailures": self.consecutive_failures,
            "acceptedUpdates": self.accepted_updates,
            "latestEventId": latest_id,
            "latestObservedEventId": self.latest_document_event_id,
            "baselineInitialized": self.baseline_initialized,
            "ignoredOldEvents": self.ignored_old_events,
            "duplicateContents": self.duplicate_contents,
            "httpStatus": self.last_http_status,
            "retryDelaySeconds": self.retry_delay_seconds,
            "nextAttemptAtUtc": self.next_attempt_at,
        })
    }
}

#[derive(Default)]
pub struct SidesisRealtimeState {
    pub latest_event: Option<Value>,
    pub latest_fingerprint: Option<String>,
    pub last_frame_at: Option<DateTime<Utc>>,
    pub last_change_at: Option<DateTime<Utc>>,
    pub last_error: Option<String>,
    pub consecutive_failures: u32,
    pub accepted_updates: u64,
    pub connected: bool,
    pub attempts: u64,
    pub frames: u64,
    pub business_frames: u64,
    pub eligible_eew_frames: u64,
    pub new_eew_contents: u64,
    pub transport_frames: u64,
    pub ignored_business_frames: u64,
    pub duplicate_eew_frames: u64,
    pub last_business_at: Option<DateTime<Utc>>,
    pub seen_fingerprints: VecDeque<String>,
}

impl SidesisRealtimeState {
    pub fn snapshot(&self) -> Value {
        json!({
            "source": "sasmex",
            "Data": self.latest_event,
            "endpoint": "wss://sidesis.iigea.org/socket.io/",
            "connected": self.connected,
            "lastFrameAtUtc": self.last_frame_at.map(|d| d.to_rfc3339()),
            "lastChangeAtUtc": self.last_change_at.map(|d| d.to_rfc3339()),
            "fingerprint": self.latest_fingerprint,
        })
    }

    pub fn health(&self, stale_after_seconds: f64) -> Value {
        let age = self
            .last_frame_at
            .map(|d| ((Utc::now() - d).num_milliseconds().max(0) as f64) / 1000.0);
        let healthy = age
            .map(|a| a <= stale_after_seconds && self.connected)
            .unwrap_or(false);
        let age_rounded = age.map(|a| (a * 1000.0).round() / 1000.0);
        let latest_id = self
            .latest_event
            .as_ref()
            .and_then(|e| e.get("id"))
            .cloned()
            .unwrap_or(Value::Null);
        json!({
            "status": if healthy { "ok" } else { "degraded" },
            "healthy": healthy,
            "endpoint": "wss://sidesis.iigea.org/socket.io/",
            "connected": self.connected,
            "lastFrameAtUtc": self.last_frame_at.map(|d| d.to_rfc3339()),
            "lastChangeAtUtc": self.last_change_at.map(|d| d.to_rfc3339()),
            "lastFrameAgeSeconds": age_rounded,
            "lastError": self.last_error,
            "consecutiveFailures": self.consecutive_failures,
            "acceptedUpdates": self.accepted_updates,
            "latestEventId": latest_id,
        })
    }
}

#[derive(Default)]
pub struct SasmexCapState {
    pub latest_event: Option<Value>,
    pub latest_fingerprint: Option<String>,
    pub last_poll_at: Option<DateTime<Utc>>,
    pub last_change_at: Option<DateTime<Utc>>,
    pub last_error: Option<String>,
    pub consecutive_failures: u32,
    pub accepted_updates: u64,
    pub alert_index_initialized: bool,
    pub alert_index_count: usize,
    pub known_alert_summaries: BTreeMap<String, String>,
    pub event_fingerprints: BTreeMap<String, String>,
    pub recent_fingerprints: VecDeque<String>,
}

impl SasmexCapState {
    pub fn snapshot(&self) -> Value {
        json!({
            "source": "sasmex",
            "Data": self.latest_event,
            "lastPollAtUtc": self.last_poll_at.map(|d| d.to_rfc3339()),
            "lastChangeAtUtc": self.last_change_at.map(|d| d.to_rfc3339()),
            "fingerprint": self.latest_fingerprint,
        })
    }

    pub fn health(&self, stale_after_seconds: f64) -> Value {
        let age = self
            .last_poll_at
            .map(|d| ((Utc::now() - d).num_milliseconds().max(0) as f64) / 1000.0);
        let healthy = age
            .map(|a| a <= stale_after_seconds && self.last_error.is_none())
            .unwrap_or(false);
        let age_rounded = age.map(|a| (a * 1000.0).round() / 1000.0);
        let latest_id = self
            .latest_event
            .as_ref()
            .and_then(|e| e.get("id"))
            .cloned()
            .unwrap_or(Value::Null);
        json!({
            "status": if healthy { "ok" } else { "degraded" },
            "healthy": healthy,
            "lastPollAtUtc": self.last_poll_at.map(|d| d.to_rfc3339()),
            "lastChangeAtUtc": self.last_change_at.map(|d| d.to_rfc3339()),
            "lastPollAgeSeconds": age_rounded,
            "lastError": self.last_error,
            "consecutiveFailures": self.consecutive_failures,
            "acceptedUpdates": self.accepted_updates,
            "latestEventId": latest_id,
            "alertIndexInitialized": self.alert_index_initialized,
            "alertIndexCount": self.alert_index_count,
        })
    }
}

pub struct GatewayState {
    pub started_at: DateTime<Utc>,
    pub started_instant: Instant,
    pub config: RwLock<RuntimeConfig>,
    pub kma: RwLock<KmaRuntimeState>,
    pub sasno_fs: RwLock<SasnoFirestoreState>,
    pub sidesis_io: RwLock<SidesisRealtimeState>,
    pub sasmex_cap: RwLock<SasmexCapState>,
    pub kma_station_tx: broadcast::Sender<String>,
    pub kma_eew_tx: broadcast::Sender<String>,
    pub sasmex_tx: broadcast::Sender<String>,
    pub interknot_tx: broadcast::Sender<String>,
    pub anomaly_archive: BoundedArchive,
    pub sasmex_archive: BoundedArchive,
    pub compare_archive: BoundedArchive,
    pub proxy_monitor: ProxyProbeMonitor,
    pub http_client: Client,
    pub next_client_id: AtomicU64,
    pub clients: Mutex<BTreeMap<u64, (ClientInfo, mpsc::Sender<()>)>>,
    pub next_post_id: AtomicU64,
    pub commission_feed: Mutex<VecDeque<CommissionPost>>,
    pub config_notify: Notify,
}

impl GatewayState {
    pub fn new(cfg: RuntimeConfig) -> Arc<Self> {
        let anomaly_archive = BoundedArchive::new(
            cfg.anomaly_directory.clone(),
            "KMA",
            4 * 1024 * 1024,
            cfg.anomaly_max_pending_bytes,
        );
        let sasmex_archive = BoundedArchive::new(
            cfg.sasmex_archive_directory.clone(),
            "SASMEX",
            8 * 1024 * 1024,
            cfg.sasmex_archive_max_pending_bytes,
        );
        let compare_outbox = cfg
            .sasmex_compare_directory
            .as_ref()
            .map(|d| d.join("outbox"));
        let compare_archive = BoundedArchive::new(
            compare_outbox,
            "SASMEX",
            8 * 1024 * 1024,
            64 * 1024 * 1024,
        );

        let http_client = Client::builder()
            .pool_max_idle_per_host(8)
            .tcp_keepalive(Duration::from_secs(30))
            .timeout(Duration::from_secs(20))
            .build()
            .expect("Failed to initialize reqwest client");

        let (kma_station_tx, _) = broadcast::channel(256);
        let (kma_eew_tx, _) = broadcast::channel(64);
        let (sasmex_tx, _) = broadcast::channel(64);
        let (interknot_tx, _) = broadcast::channel(128);

        let state = Arc::new(Self {
            started_at: Utc::now(),
            started_instant: Instant::now(),
            config: RwLock::new(cfg),
            kma: RwLock::new(KmaRuntimeState::default()),
            sasno_fs: RwLock::new(SasnoFirestoreState::default()),
            sidesis_io: RwLock::new(SidesisRealtimeState::default()),
            sasmex_cap: RwLock::new(SasmexCapState::default()),
            kma_station_tx,
            kma_eew_tx,
            sasmex_tx,
            interknot_tx,
            anomaly_archive,
            sasmex_archive,
            compare_archive,
            proxy_monitor: ProxyProbeMonitor::new(),
            http_client,
            next_client_id: AtomicU64::new(1),
            clients: Mutex::new(BTreeMap::new()),
            next_post_id: AtomicU64::new(1),
            commission_feed: Mutex::new(VecDeque::with_capacity(120)),
            config_notify: Notify::new(),
        });

        state.push_commission(
            "SYSTEM",
            "INFO",
            "【绳网主控】RhythmQuake Rust 高性能网关已上线",
            "KMA PEWS / SASMEX 双源实时观测 / Web 反向代理探针已完成初始化。",
            json!({ "version": "2.0.0", "engine": "Axum + Tokio" }),
        );

        state
    }

    pub fn push_commission(
        &self,
        channel: &str,
        level: &str,
        title: impl Into<String>,
        summary: impl Into<String>,
        payload: Value,
    ) {
        let id = self.next_post_id.fetch_add(1, Ordering::Relaxed);
        let post = CommissionPost {
            id,
            timestamp_utc: Utc::now().to_rfc3339(),
            channel: channel.to_string(),
            level: level.to_string(),
            title: title.into(),
            summary: summary.into(),
            payload,
        };
        if let Ok(serialized) = serde_json::to_string(&json!({
            "type": "commission_post",
            "post": &post,
        })) {
            let _ = self.interknot_tx.send(serialized);
        }
        let mut feed = self.commission_feed.lock().unwrap();
        feed.push_front(post);
        if feed.len() > 100 {
            feed.pop_back();
        }
    }

    pub fn register_client(&self, channel: &str, remote_addr: String) -> (u64, mpsc::Receiver<()>) {
        let id = self.next_client_id.fetch_add(1, Ordering::Relaxed);
        let (kill_tx, kill_rx) = mpsc::channel(1);
        let info = ClientInfo {
            id,
            channel: channel.to_string(),
            remote_addr,
            connected_at_utc: Utc::now().to_rfc3339(),
            messages_sent: 0,
        };
        self.clients.lock().unwrap().insert(id, (info, kill_tx));
        (id, kill_rx)
    }

    pub fn increment_client_messages(&self, id: u64) {
        if let Some((info, _)) = self.clients.lock().unwrap().get_mut(&id) {
            info.messages_sent += 1;
        }
    }

    pub fn unregister_client(&self, id: u64) {
        self.clients.lock().unwrap().remove(&id);
    }

    pub fn kick_client(&self, id: u64) -> bool {
        if let Some((_, tx)) = self.clients.lock().unwrap().remove(&id) {
            let _ = tx.try_send(());
            true
        } else {
            false
        }
    }

    pub fn channel_client_count(&self, channel: &str) -> usize {
        self.clients
            .lock()
            .unwrap()
            .values()
            .filter(|(c, _)| c.channel == channel)
            .count()
    }

    pub fn total_client_count(&self) -> usize {
        self.clients.lock().unwrap().len()
    }

    fn constant_time_eq(a: &str, b: &str) -> bool {
        let a_bytes = a.as_bytes();
        let b_bytes = b.as_bytes();
        if a_bytes.len() != b_bytes.len() {
            return false;
        }
        let mut diff = 0u8;
        for (&x, &y) in a_bytes.iter().zip(b_bytes.iter()) {
            diff |= x ^ y;
        }
        diff == 0
    }

    pub fn is_authorized(&self, query_token: Option<&str>, auth_header: Option<&str>) -> bool {
        let token = self.config.read().unwrap().access_token.clone();
        if token.is_empty() {
            return true;
        }
        if let Some(qt) = query_token {
            if Self::constant_time_eq(qt, &token) {
                return true;
            }
        }
        if let Some(h) = auth_header {
            if let Some(bearer) = h.strip_prefix("Bearer ").or_else(|| h.strip_prefix("bearer ")) {
                if Self::constant_time_eq(bearer.trim(), &token) {
                    return true;
                }
            }
        }
        false
    }

    pub fn is_admin_authorized(&self, query_token: Option<&str>, auth_header: Option<&str>) -> bool {
        let admin = self.config.read().unwrap().admin_token.clone();
        if admin.is_empty() {
            return false;
        }
        if let Some(qt) = query_token {
            if Self::constant_time_eq(qt, &admin) {
                return true;
            }
        }
        if let Some(h) = auth_header {
            if let Some(bearer) = h.strip_prefix("Bearer ").or_else(|| h.strip_prefix("bearer ")) {
                if Self::constant_time_eq(bearer.trim(), &admin) {
                    return true;
                }
            }
        }
        false
    }

    pub fn kma_clock_timestamp_ms(&self) -> Option<i64> {
        self.kma.read().unwrap().clock.now_ms()
    }

    pub fn kma_heartbeat_message(&self) -> Value {
        json!({
            "type": "heartbeat",
            "ver": "1.1.0",
            "id": uuid::Uuid::new_v4().to_string(),
            "timestamp": self.kma_clock_timestamp_ms(),
        })
    }

    pub fn kma_station_message(&self, msg_type: &str) -> Value {
        let kma = self.kma.read().unwrap();
        let stations: Vec<Value> = kma.stations.iter().map(|s| s.to_json()).collect();
        json!({
            "type": msg_type,
            "timestamp": kma.clock.now_ms(),
            "stations": stations,
        })
    }

    pub fn kma_data_message(&self, msg_type: &str) -> Value {
        let kma = self.kma.read().unwrap();
        json!({
            "type": msg_type,
            "source": "kma-station",
            "Data": kma.latest_data,
            "md5": kma.latest_md5,
        })
    }

    pub fn sasmex_heartbeat_message(&self, msg_type: &str) -> Value {
        json!({
            "type": msg_type,
            "source": "sasmex",
            "timestamp": Utc::now().to_rfc3339(),
        })
    }

    pub fn latest_sasmex_client_event(&self) -> Value {
        let primary = self.config.read().unwrap().sasno_primary_source.clone();
        if primary == "firestore" {
            let fs = self.sasno_fs.read().unwrap();
            if let Some(ref ev) = fs.latest_event {
                if event_is_current(ev, Utc::now()) {
                    return ev.clone();
                }
            }
            Value::Null
        } else {
            self.sidesis_io
                .read()
                .unwrap()
                .latest_event
                .clone()
                .unwrap_or(Value::Null)
        }
    }

    pub fn sasmex_realtime_health(&self) -> Value {
        let cfg = self.config.read().unwrap();
        if cfg.sasno_primary_source == "firestore" {
            self.sasno_fs
                .read()
                .unwrap()
                .health(cfg.sidesis_stale_after_seconds)
        } else {
            self.sidesis_io
                .read()
                .unwrap()
                .health(cfg.sidesis_stale_after_seconds)
        }
    }

    pub fn sasmex_realtime_snapshot(&self) -> Value {
        let cfg = self.config.read().unwrap();
        if cfg.sasno_primary_source == "firestore" {
            self.sasno_fs.read().unwrap().snapshot()
        } else {
            self.sidesis_io.read().unwrap().snapshot()
        }
    }

    pub fn health_payload(&self) -> (Value, bool) {
        let (stale_after_seconds, sasmex_stale_after_seconds) = {
            let cfg = self.config.read().unwrap();
            (cfg.stale_after_seconds, cfg.sasmex_stale_after_seconds)
        };
        let (
            healthy,
            clock_synced,
            last_clock_sync_utc,
            rtt_ms,
            last_frame_utc,
            age_rounded,
            station_count,
            consecutive_failures,
            last_official_status,
            accepted_frames,
        ) = {
            let kma = self.kma.read().unwrap();
            let age = kma
                .latest_received_instant
                .map(|inst| inst.elapsed().as_secs_f64());
            let healthy = kma.clock.is_synced()
                && !kma.stations.is_empty()
                && age.map(|a| a <= stale_after_seconds).unwrap_or(false);
            let age_rounded = age.map(|a| (a * 1000.0).round() / 1000.0);
            let rtt_ms =
                ((kma.clock.last_round_trip_seconds.unwrap_or(0.0) * 1000.0) * 10.0).round()
                    / 10.0;
            (
                healthy,
                kma.clock.is_synced(),
                kma.clock.last_sync_utc.map(|d| d.to_rfc3339()),
                rtt_ms,
                kma.latest_frame_utc.map(|d| d.to_rfc3339()),
                age_rounded,
                kma.stations.len(),
                kma.consecutive_failures,
                kma.last_official_status,
                kma.accepted_frames,
            )
        };

        let cap_health = self
            .sasmex_cap
            .read()
            .unwrap()
            .health(sasmex_stale_after_seconds);
        let sasno_health = self.sasmex_realtime_health();

        let payload = json!({
            "status": if healthy { "ok" } else { "degraded" },
            "timeSource": "KMA-ST",
            "clockSynced": clock_synced,
            "lastClockSyncUtc": last_clock_sync_utc,
            "clockRoundTripMs": rtt_ms,
            "lastFrameUtc": last_frame_utc,
            "lastFrameAgeSeconds": age_rounded,
            "stationCount": station_count,
            "clientCount": self.channel_client_count("kma-station"),
            "consecutiveFailures": consecutive_failures,
            "lastOfficialHttpStatus": last_official_status,
            "acceptedFrames": accepted_frames,
            "anomalyArchive": self.anomaly_archive.status(),
            "sasmexArchive": self.sasmex_archive.status(),
            "sasmexCap": cap_health,
            "sasnoRealtime": sasno_health,
        });
        (payload, healthy)
    }

    pub fn snapshot_payload(&self) -> Value {
        let (health, _) = self.health_payload();
        let (stations, latest_data, latest_md5, latest_raw_mmi, latest_timestamp_utc, latest_phase, latest_event_id) = {
            let kma = self.kma.read().unwrap();
            (
                kma.stations.iter().map(|s| s.to_json()).collect::<Vec<Value>>(),
                kma.latest_data.clone(),
                kma.latest_md5.clone(),
                kma.latest_raw_mmi.clone(),
                kma.latest_timestamp_utc.clone(),
                kma.latest_phase,
                kma.latest_event_id.clone(),
            )
        };
        let cap_snap = self.sasmex_cap.read().unwrap().snapshot();
        let sasno_snap = self.sasmex_realtime_snapshot();
        json!({
            "health": health,
            "stations": stations,
            "Data": latest_data,
            "md5": latest_md5,
            "diagnostics": {
                "rawMmi": latest_raw_mmi,
                "timestampUtc": latest_timestamp_utc,
                "phase": latest_phase,
                "eventId": latest_event_id,
                "timeSource": "KMA-ST",
            },
            "sasmexCap": cap_snap,
            "sasnoRealtime": sasno_snap,
        })
    }

    pub fn sasmex_health_payload(&self) -> (Value, bool) {
        let (sasmex_stale_after_seconds, primary_endpoint, primary_transport) = {
            let cfg = self.config.read().unwrap();
            (
                cfg.sasmex_stale_after_seconds,
                cfg.primary_endpoint(),
                cfg.sasno_primary_source.clone(),
            )
        };
        let cap_health = self
            .sasmex_cap
            .read()
            .unwrap()
            .health(sasmex_stale_after_seconds);
        let realtime_health = self.sasmex_realtime_health();
        let healthy = realtime_health
            .get("healthy")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);

        let mut health_obj = realtime_health
            .as_object()
            .cloned()
            .unwrap_or_default();
        health_obj.insert("primarySource".to_string(), json!(primary_endpoint));
        health_obj.insert("primaryTransport".to_string(), json!(primary_transport));
        health_obj.insert("sasmexCap".to_string(), cap_health);
        health_obj.insert("sasnoRealtime".to_string(), realtime_health);

        (Value::Object(health_obj), healthy)
    }

    pub fn sasmex_snapshot_payload(&self) -> Value {
        let (primary_endpoint, primary_transport) = {
            let cfg = self.config.read().unwrap();
            (cfg.primary_endpoint(), cfg.sasno_primary_source.clone())
        };
        let sasno_snap = self.sasmex_realtime_snapshot();
        let cap_snap = self.sasmex_cap.read().unwrap().snapshot();
        json!({
            "primarySource": primary_endpoint,
            "primaryTransport": primary_transport,
            "sasnoRealtime": sasno_snap,
            "sasmexCap": cap_snap,
        })
    }

    // ========================================================================
    // KMA PEWS HTTP & Frame Processing
    // ========================================================================

    pub async fn kma_fetch(&self, path: &str) -> Result<Fetched, String> {
        let (base_url, timeout_secs) = {
            let cfg = self.config.read().unwrap();
            (cfg.official_base_url.clone(), cfg.request_timeout_seconds)
        };
        let url = if path.is_empty() {
            format!("{}/", base_url)
        } else {
            format!("{}/{}", base_url, path.trim_start_matches('/'))
        };
        let started = Instant::now();
        let resp = self
            .http_client
            .get(&url)
            .timeout(Duration::from_secs_f64(timeout_secs.max(1.0)))
            .header("User-Agent", "RhythmQuake-KMA-PEWS-Relay/2.0-Rust")
            .header("Referer", format!("{}/", base_url))
            .header("Accept", "application/octet-stream,*/*;q=0.8")
            .send()
            .await
            .map_err(|e| format!("GET {} failed: {}", url, e))?;

        let status = resp.status().as_u16();
        let mut headers = BTreeMap::new();
        for (k, v) in resp.headers() {
            if let Ok(s) = v.to_str() {
                headers.insert(k.as_str().to_string(), s.to_string());
            }
        }
        let st_header = headers
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case("st"))
            .map(|(_, v)| v.clone());

        let body = resp
            .bytes()
            .await
            .map_err(|e| format!("READ {} failed: {}", url, e))?
            .to_vec();
        let ended = Instant::now();

        {
            let mut kma = self.kma.write().unwrap();
            kma.clock
                .update(st_header.as_deref(), started, ended);
        }

        Ok(Fetched {
            status,
            body,
            headers,
            round_trip_seconds: ended.saturating_duration_since(started).as_secs_f64(),
        })
    }

    pub async fn kma_synchronize_clock(&self) -> Result<(), String> {
        let fetched = self.kma_fetch("").await?;
        if fetched.status != 200 {
            return Err(format!("KMA clock endpoint returned HTTP {}", fetched.status));
        }
        if !self.kma.read().unwrap().clock.is_synced() {
            return Err("KMA response didn't contain a valid ST header".to_string());
        }
        Ok(())
    }

    pub async fn kma_refresh_station_table(&self, stamp: &str) -> Result<bool, KmaParseError> {
        let fetched = self
            .kma_fetch(&format!("data/{}.s", stamp))
            .await
            .map_err(KmaParseError::Other)?;
        {
            let mut kma = self.kma.write().unwrap();
            kma.station_attempt = Some((stamp.to_string(), fetched.clone()));
            kma.last_official_status = Some(fetched.status);
        }
        if fetched.status != 200 {
            return Ok(false);
        }
        reject_html_response(&fetched.body, Some(&fetched.headers))?;
        let stations = decode_stations(&fetched.body)?;
        let digest = sha256_hex(&fetched.body);

        let changed = {
            let mut kma = self.kma.write().unwrap();
            let is_changed = kma.station_digest.as_deref() != Some(digest.as_str());
            kma.stations = stations;
            kma.station_digest = Some(digest);
            kma.station_input = kma.station_attempt.clone();
            is_changed
        };

        if changed {
            let msg = self.kma_station_message("kma_stations_update");
            if let Ok(s) = serde_json::to_string(&msg) {
                let _ = self.kma_station_tx.send(s);
            }
        }
        Ok(true)
    }

    pub fn record_kma_anomaly(
        &self,
        stamp_utc: DateTime<Utc>,
        frame: &[u8],
        response: Option<&Fetched>,
        decoded: Value,
        reasons: Vec<String>,
        stage: &str,
        error_msg: Option<(String, String)>,
        forwarded: bool,
    ) {
        let mut originals = BTreeMap::new();
        originals.insert("raw/frame.b".to_string(), frame.to_vec());

        let filter_headers = |headers: &BTreeMap<String, String>| -> Value {
            let mut map = serde_json::Map::new();
            for (k, v) in headers {
                if matches!(
                    k.to_ascii_lowercase().as_str(),
                    "st" | "date"
                        | "content-type"
                        | "content-length"
                        | "content-encoding"
                        | "last-modified"
                        | "etag"
                ) {
                    map.insert(k.clone(), json!(v));
                }
            }
            Value::Object(map)
        };

        let stamp = stamp_utc.format("%Y%m%d%H%M%S").to_string();
        let frame_req = response.map(|r| {
            json!({
                "requestPath": format!("data/{}.b", stamp),
                "attachment": "raw/frame.b",
                "httpStatus": r.status,
                "roundTripSeconds": r.round_trip_seconds,
                "headers": filter_headers(&r.headers),
            })
        });

        let (stations_json, station_used_json, station_attempt_json) = {
            let kma = self.kma.read().unwrap();
            let st_json: Vec<Value> = kma.stations.iter().map(|s| s.to_json()).collect();
            let used = kma.station_input.as_ref().map(|(s_stamp, f)| {
                originals.insert("raw/stations.s".to_string(), f.body.clone());
                json!({
                    "requestPath": format!("data/{}.s", s_stamp),
                    "attachment": "raw/stations.s",
                    "httpStatus": f.status,
                    "roundTripSeconds": f.round_trip_seconds,
                    "headers": filter_headers(&f.headers),
                })
            });
            let attempt = kma.station_attempt.as_ref().map(|(s_stamp, f)| {
                let same_as_used = kma
                    .station_input
                    .as_ref()
                    .map(|(u_stamp, u_f)| u_stamp == s_stamp && u_f.body == f.body)
                    .unwrap_or(false);
                let att = if same_as_used {
                    "raw/stations.s"
                } else {
                    originals.insert("raw/station_attempt.s".to_string(), f.body.clone());
                    "raw/station_attempt.s"
                };
                json!({
                    "requestPath": format!("data/{}.s", s_stamp),
                    "attachment": att,
                    "httpStatus": f.status,
                    "roundTripSeconds": f.round_trip_seconds,
                    "headers": filter_headers(&f.headers),
                })
            });
            (st_json, used, attempt)
        };

        let exc_val = error_msg
            .as_ref()
            .map(|(t, m)| json!({ "type": t, "message": m }))
            .unwrap_or(Value::Null);

        let report = json!({
            "schemaVersion": 1,
            "recordedAtUtc": Utc::now().to_rfc3339(),
            "frameUtc": stamp_utc.to_rfc3339(),
            "frameKst": format_kst_iso(stamp_utc),
            "reasons": reasons,
            "parseStage": stage,
            "relayWillForward": forwarded,
            "decoded": decoded,
            "stations": stations_json,
            "frameRequest": frame_req,
            "stationTableUsed": station_used_json,
            "stationTableAttempt": station_attempt_json,
            "exception": exc_val,
        });

        let stamp_compact = stamp_utc.format("%Y%m%dT%H%M%SZ").to_string();
        self.anomaly_archive
            .submit(report.clone(), originals, stamp_compact);

        self.push_commission(
            "KMA-ANOMALY",
            if forwarded { "WARN" } else { "ERROR" },
            format!("【KMA异常归档】阶段: {} | 转发: {}", stage, forwarded),
            format!("触发原因: {:?}", report.get("reasons")),
            report,
        );
    }

    pub fn broadcast_pews_eew(
        self: &Arc<Self>,
        stamp_utc: DateTime<Utc>,
        frame: &[u8],
        header: &FrameHeader,
    ) {
        if !matches!(header.phase, 2 | 3) || frame.len() < 80 {
            return;
        }
        let encoded_frame = base64::engine::general_purpose::STANDARD.encode(frame);
        let mut payload = json!({
            "type": "pews_binary",
            "frameEpochMs": stamp_utc.timestamp_millis(),
            "originalBase64": encoded_frame,
            "isSnapshot": false,
        });

        let detail_key = (header.event_id.clone(), header.phase);
        let mut should_fetch_detail = false;
        let should_broadcast = {
            let mut kma = self.kma.write().unwrap();
            if kma.pews_detail_key.as_ref() == Some(&detail_key) {
                if let Some(ref detail_b64) = kma.pews_detail_original {
                    payload["detailOriginalBase64"] = json!(detail_b64);
                }
            } else {
                if let Some(handle) = kma.pews_detail_abort.take() {
                    handle.abort();
                }
                kma.pews_detail_key = Some(detail_key.clone());
                kma.pews_detail_original = None;
                should_fetch_detail = true;
            }
            kma.latest_pews_event = Some(payload.clone());

            let tail = frame[frame.len() - 75..].to_vec();
            let ev_key = (header.phase, tail);
            if kma.pews_event_key.as_ref() == Some(&ev_key) {
                false
            } else {
                kma.pews_event_key = Some(ev_key);
                true
            }
        };

        if should_broadcast {
            if let Ok(s) = serde_json::to_string(&payload) {
                let _ = self.kma_eew_tx.send(s);
            }
            self.push_commission(
                "KMA-EEW",
                "ALERT",
                format!(
                    "【KMA地震速报】Event #{} (Phase {})",
                    header.event_id, header.phase
                ),
                format!("已向 /kma-eew 频道广播原始二进制预警帧 ({} bytes)", frame.len()),
                payload,
            );
        }

        if should_fetch_detail {
            let state_clone = Arc::clone(self);
            let expected_key = detail_key.clone();
            let join = tokio::spawn(async move {
                state_clone
                    .fetch_pews_detail(detail_key.0, detail_key.1)
                    .await;
            });
            let mut kma = self.kma.write().unwrap();
            if kma.pews_detail_key.as_ref() == Some(&expected_key) {
                kma.pews_detail_abort = Some(join.abort_handle());
            } else {
                join.abort();
            }
        }
    }

    async fn fetch_pews_detail(&self, event_id: String, phase: u8) {
        let ext = if phase == 2 { "le" } else { "li" };
        for attempt in 0..3 {
            if let Ok(fetched) = self.kma_fetch(&format!("data/{}.{}", event_id, ext)).await {
                if fetched.status == 200
                    && reject_html_response(&fetched.body, Some(&fetched.headers)).is_ok()
                    && fetched.body.len() <= 256 * 1024
                {
                    let encoded =
                        base64::engine::general_purpose::STANDARD.encode(&fetched.body);
                    let mut kma = self.kma.write().unwrap();
                    if kma.pews_detail_key == Some((event_id.clone(), phase)) {
                        kma.pews_detail_original = Some(encoded.clone());
                        if let Some(ref mut latest) = kma.latest_pews_event {
                            latest["detailOriginalBase64"] = json!(encoded);
                            if let Ok(s) = serde_json::to_string(latest) {
                                let _ = self.kma_eew_tx.send(s);
                            }
                        }
                    }
                    return;
                }
            }
            if attempt < 2 {
                tokio::time::sleep(Duration::from_secs(1)).await;
            }
        }
    }

    pub async fn accept_kma_frame(
        self: &Arc<Self>,
        stamp_utc: DateTime<Utc>,
        frame: &[u8],
        response: Option<&Fetched>,
    ) -> Result<(), KmaParseError> {
        let stamp = stamp_utc.format("%Y%m%d%H%M%S").to_string();
        let level_capacity = frame_level_capacity(frame);
        let mut decoded = json!({
            "header": Value::Null,
            "frameLevelCapacity": level_capacity,
            "rawMmi": Value::Null,
            "Data": Value::Null,
        });
        {
            self.kma.write().unwrap().station_attempt = None;
        }

        let mut stage = "http_content";
        let parse_res: Result<(FrameHeader, Vec<i32>, Vec<i32>), KmaParseError> = async {
            reject_html_response(frame, response.map(|r| &r.headers))?;
            stage = "header";
            let header = decode_header(frame)?;
            self.broadcast_pews_eew(stamp_utc, frame, &header);
            decoded["header"] = json!({
                "station_table_changed": header.station_table_changed,
                "phase": header.phase,
                "phase_bits": header.phase_bits,
                "event_id": header.event_id,
            });

            stage = "station_table";
            let needs_refresh = {
                let kma = self.kma.read().unwrap();
                kma.stations.is_empty()
                    || header.station_table_changed
                    || kma.stations.len() > level_capacity
            };
            if needs_refresh {
                let ok = self.kma_refresh_station_table(&stamp).await?;
                if !ok {
                    return Err(KmaParseError::Other(
                        "station table required by frame is unavailable".to_string(),
                    ));
                }
            }

            stage = "levels";
            let station_count = self.kma.read().unwrap().stations.len();
            let raw_mmi = decode_raw_levels(frame, station_count)?;
            decoded["rawMmi"] = json!(raw_mmi);
            let mut mmi = Vec::with_capacity(raw_mmi.len());
            for &lvl in &raw_mmi {
                mmi.push(fan_compatible_mmi(lvl)?);
            }
            Ok((header, raw_mmi, mmi))
        }
        .await;

        let (header, raw_mmi, mmi) = match parse_res {
            Ok(v) => v,
            Err(err) => {
                if let KmaParseError::Decode { ref partial, .. } = err {
                    decoded["partial"] = partial.clone();
                }
                let reasons = vec![err.reason_code()];
                let err_type = match err {
                    KmaParseError::UpstreamContent(_) => "UpstreamContentError",
                    KmaParseError::Decode { .. } => "DecodeError",
                    KmaParseError::Other(_) => "ValueError",
                };
                self.record_kma_anomaly(
                    stamp_utc,
                    frame,
                    response,
                    decoded,
                    reasons,
                    stage,
                    Some((err_type.to_string(), err.message())),
                    false,
                );
                return Err(err);
            }
        };

        let timestamp_kst = format_kst_timestamp(stamp_utc);
        let timestamp_utc = stamp_utc.to_rfc3339().replace("+00:00", "Z");
        let data = json!({
            "timestamp": timestamp_kst,
            "mmi": mmi,
        });
        decoded["Data"] = data.clone();

        if mmi.contains(&-3) {
            let rejected: Vec<usize> = mmi
                .iter()
                .enumerate()
                .filter_map(|(i, &v)| if v == -3 { Some(i) } else { None })
                .collect();
            decoded["clientRejectedStationIndices"] = json!(rejected);
            self.record_kma_anomaly(
                stamp_utc,
                frame,
                response,
                decoded,
                vec!["client_contains_minus3".to_string()],
                "complete",
                None,
                true,
            );
        }

        let md5 = canonical_data_md5(&timestamp_kst, &mmi);
        let max_mmi = mmi.iter().copied().max().unwrap_or(-3);

        {
            let mut kma = self.kma.write().unwrap();
            kma.latest_data = Some(data);
            kma.latest_raw_mmi = Some(raw_mmi);
            kma.latest_timestamp_utc = Some(timestamp_utc);
            kma.latest_phase = Some(header.phase);
            kma.latest_event_id = Some(header.event_id.clone());
            kma.latest_md5 = Some(md5);
            kma.latest_frame_utc = Some(stamp_utc);
            kma.latest_received_instant = Some(Instant::now());
            kma.consecutive_failures = 0;
            kma.accepted_frames += 1;
        }

        let update_msg = self.kma_data_message("update");
        if let Ok(s) = serde_json::to_string(&update_msg) {
            let _ = self.kma_station_tx.send(s);
        }

        if max_mmi >= 2 {
            self.push_commission(
                "KMA-STATION",
                if max_mmi >= 5 { "ALERT" } else { "INFO" },
                format!("【KMA测站】检测到显著地面震动 (Max MMI = {})", max_mmi),
                format!("韩国时间: {} | Event: {}", timestamp_kst, header.event_id),
                json!({ "timestamp": timestamp_kst, "maxMmi": max_mmi }),
            );
        }

        Ok(())
    }

    // ========================================================================
    // Background Task Loops
    // ========================================================================

    pub fn spawn_all_loops(self: &Arc<Self>) {
        self.proxy_monitor.clone().spawn_background_loop();
        self.spawn_kma_poller();
        self.spawn_sasno_firestore_poller();
        self.spawn_sidesis_socketio_listener();
        self.spawn_sasmex_cap_poller();
        self.spawn_heartbeat_loop();
    }

    fn spawn_kma_poller(self: &Arc<Self>) {
        let state = Arc::clone(self);
        tokio::spawn(async move {
            let mut last_attempted_utc: Option<DateTime<Utc>> = None;
            let mut last_resync_attempt: Option<Instant> = None;
            loop {
                let (enabled, target_lag, lag_retry) = {
                    let cfg = state.config.read().unwrap();
                    (
                        cfg.kma_enabled,
                        cfg.target_lag_seconds,
                        cfg.lag_retry_seconds,
                    )
                };
                if !enabled {
                    tokio::time::sleep(Duration::from_secs(1)).await;
                    continue;
                }

                if !state.kma.read().unwrap().clock.is_synced() {
                    if let Err(err) = state.kma_synchronize_clock().await {
                        state.kma.write().unwrap().consecutive_failures += 1;
                        tracing::warn!("KMA ST clock synchronization failed: {}", err);
                        tokio::time::sleep(Duration::from_secs(2)).await;
                        continue;
                    }
                }

                let Some(now_epoch) = state.kma.read().unwrap().clock.now_epoch() else {
                    tokio::time::sleep(Duration::from_millis(200)).await;
                    continue;
                };
                let target_epoch = (now_epoch as i64) - target_lag;
                let Some(target_utc) = Utc.timestamp_opt(target_epoch, 0).single() else {
                    continue;
                };
                if last_attempted_utc == Some(target_utc) {
                    tokio::time::sleep(Duration::from_millis(50)).await;
                    continue;
                }
                last_attempted_utc = Some(target_utc);

                let mut accepted = false;
                for extra_lag in 0..=lag_retry.max(0) {
                    let candidate = target_utc - ChronoDuration::seconds(extra_lag);
                    let latest = state.kma.read().unwrap().latest_frame_utc;
                    if let Some(l) = latest {
                        if candidate <= l {
                            continue;
                        }
                    }
                    let stamp = candidate.format("%Y%m%d%H%M%S").to_string();
                    match state.kma_fetch(&format!("data/{}.b", stamp)).await {
                        Ok(fetched) => {
                            state.kma.write().unwrap().last_official_status = Some(fetched.status);
                            if fetched.status == 404 {
                                continue;
                            }
                            if fetched.status != 200 {
                                state.kma.write().unwrap().station_attempt = None;
                                state.record_kma_anomaly(
                                    candidate,
                                    &fetched.body,
                                    Some(&fetched),
                                    json!({ "header": Value::Null, "rawMmi": Value::Null, "Data": Value::Null }),
                                    vec!["upstream_http_error".to_string()],
                                    "http",
                                    Some((
                                        "ConnectionError".to_string(),
                                        format!("KMA frame {}.b returned HTTP {}", stamp, fetched.status),
                                    )),
                                    false,
                                );
                                break;
                            }
                            if state
                                .accept_kma_frame(candidate, &fetched.body, Some(&fetched))
                                .await
                                .is_ok()
                            {
                                accepted = true;
                            }
                            break;
                        }
                        Err(err) => {
                            tracing::debug!("KMA frame {} fetch error: {}", stamp, err);
                            break;
                        }
                    }
                }

                if !accepted {
                    let failures = {
                        let mut kma = state.kma.write().unwrap();
                        kma.consecutive_failures += 1;
                        kma.consecutive_failures
                    };
                    let resync_due = last_resync_attempt
                        .map(|t| t.elapsed() >= Duration::from_secs(30))
                        .unwrap_or(true);
                    if failures >= 3 && resync_due {
                        last_resync_attempt = Some(Instant::now());
                        let _ = state.kma_synchronize_clock().await;
                    }
                } else {
                    last_resync_attempt = None;
                }

                tokio::time::sleep(Duration::from_millis(50)).await;
            }
        });
    }

    fn spawn_sasno_firestore_poller(self: &Arc<Self>) {
        let state = Arc::clone(self);
        tokio::spawn(async move {
            // Load comparison baseline snapshot if sasmex_compare_directory exists
            let mut compare_fs_fingerprint: Option<String> = None;
            {
                let cmp_dir = state.config.read().unwrap().sasmex_compare_directory.clone();
                if let Some(dir) = cmp_dir {
                    for name in [
                        "firestore-latest.original.json",
                        "firestore-baseline.original.json",
                    ] {
                        let p = dir.join(name);
                        if let Ok(bytes) = std::fs::read(&p) {
                            if let Ok(doc) = serde_json::from_slice::<Value>(&bytes) {
                                if let Some(fields) = doc.get("fields") {
                                    compare_fs_fingerprint =
                                        Some(canonical_json_fingerprint(fields));
                                    break;
                                }
                            }
                        }
                    }
                }
            }

            loop {
                let (sasmex_enabled, dual_enabled, doc_url, poll_secs, timeout_secs, is_primary, cmp_dir) = {
                    let cfg = state.config.read().unwrap();
                    (
                        cfg.sasmex_enabled,
                        cfg.dual_monitor_enabled,
                        cfg.firestore_document_url(),
                        cfg.sasno_poll_seconds,
                        cfg.sasmex_timeout_seconds,
                        cfg.sasno_primary_source == "firestore",
                        cfg.sasmex_compare_directory.clone(),
                    )
                };

                if !sasmex_enabled && !dual_enabled {
                    tokio::time::sleep(Duration::from_secs(2)).await;
                    continue;
                }

                let started = Instant::now();
                let url_with_nonce = format!(
                    "{}?_={}",
                    doc_url,
                    Utc::now().timestamp_nanos_opt().unwrap_or(0)
                );
                let res = state
                    .http_client
                    .get(&url_with_nonce)
                    .timeout(Duration::from_secs_f64(timeout_secs.max(3.0)))
                    .header("User-Agent", "RhythmQuake-SASNO-Realtime/2.0-Rust")
                    .header("Accept", "application/json")
                    .header("Cache-Control", "no-cache")
                    .send()
                    .await;

                let mut delay = poll_secs.max(1.0);
                let now = Utc::now();
                let received_at_utc = now.to_rfc3339();
                let rtt = started.elapsed().as_secs_f64();

                match res {
                    Ok(resp) => {
                        let status = resp.status().as_u16();
                        let retry_after_hdr = resp
                            .headers()
                            .get("retry-after")
                            .and_then(|v| v.to_str().ok())
                            .and_then(|s| s.parse::<f64>().ok())
                            .unwrap_or(0.0);
                        let body = resp.bytes().await.unwrap_or_default().to_vec();

                        if status != 200 {
                            let mut fs = state.sasno_fs.write().unwrap();
                            fs.last_http_status = Some(status);
                            fs.consecutive_failures += 1;
                            fs.last_error = Some(format!(
                                "SASNO Firestore event document returned HTTP {}",
                                status
                            ));
                            let (base, maximum) = if status == 429 {
                                (60.0, 900.0)
                            } else {
                                (5.0, 300.0)
                            };
                            let exp = 2.0f64.powi((fs.consecutive_failures.saturating_sub(1)).min(10) as i32);
                            delay = (poll_secs.max(base) * exp).min(maximum).max(retry_after_hdr);

                            if let Some(ref dir) = cmp_dir {
                                let _ = atomic_write_bytes(&dir.join("firestore-error.original.json"), &body);
                            }
                        } else {
                            // Parse Firestore JSON
                            let parse_res: Result<(Value, Value, Value), String> = (|| {
                                let raw_doc: Value = serde_json::from_slice(&body)
                                    .map_err(|e| format!("Invalid JSON: {}", e))?;
                                let doc = parse_firestore_document(&raw_doc)?;
                                let mut event = parse_sasno_event(&doc)?;
                                let src = doc
                                    .get("SASNOEVENTDATA")
                                    .or_else(|| doc.get("sasnoeventdata"))
                                    .unwrap_or(&doc);
                                if src.get("isSimulation").and_then(|v| v.as_bool()) == Some(true)
                                    || src.get("isReplay").and_then(|v| v.as_bool()) == Some(true)
                                {
                                    return Err(
                                        "SASNO document is explicitly marked simulation/replay"
                                            .to_string(),
                                    );
                                }
                                if let Some(ut) = raw_doc.get("updateTime") {
                                    if let Some(obj) = event.as_object_mut() {
                                        obj.insert("updated".to_string(), ut.clone());
                                    }
                                }
                                Ok((raw_doc, doc, event))
                            })();

                            match parse_res {
                                Ok((raw_doc, doc, event)) => {
                                    // Dual-monitor comparison tracking
                                    if dual_enabled {
                                        if let Some(fields) = raw_doc.get("fields") {
                                            let fp = canonical_json_fingerprint(fields);
                                            if compare_fs_fingerprint.as_ref() != Some(&fp) {
                                                let is_base = compare_fs_fingerprint.is_none();
                                                if !is_base {
                                                    let mut origs = BTreeMap::new();
                                                    origs.insert(
                                                        "raw/firestore-document.json".to_string(),
                                                        body.clone(),
                                                    );
                                                    origs.insert(
                                                        "parsed.json".to_string(),
                                                        serde_json::to_vec_pretty(&doc)
                                                            .unwrap_or_default(),
                                                    );
                                                    let epoch_ms = event
                                                        .get("epochMs")
                                                        .and_then(|v| v.as_i64())
                                                        .unwrap_or(now.timestamp_millis());
                                                    let ev_dt = Utc
                                                        .timestamp_millis_opt(epoch_ms)
                                                        .single()
                                                        .unwrap_or(now);
                                                    let report = json!({
                                                        "schemaVersion": 1,
                                                        "transport": "firestore",
                                                        "recordKind": "change",
                                                        "publishedToApp": false,
                                                        "endpoint": doc_url,
                                                        "httpStatus": 200,
                                                        "receivedAtUtc": received_at_utc,
                                                        "roundTripSeconds": rtt,
                                                        "originalSha256": sha256_hex(&body),
                                                        "contentSha256": fp,
                                                        "previousContentSha256": compare_fs_fingerprint,
                                                        "eventTimeUtc": ev_dt.to_rfc3339(),
                                                        "eventDateBasis": "SASNOEVENTDATA.unix",
                                                        "recordedAtUtc": Utc::now().to_rfc3339(),
                                                    });
                                                    state.compare_archive.submit(
                                                        report,
                                                        origs,
                                                        ev_dt.format("%Y%m%dT%H%M%SZ").to_string(),
                                                    );
                                                }
                                                if let Some(ref dir) = cmp_dir {
                                                    let _ = atomic_write_bytes(
                                                        &dir.join("firestore-latest.original.json"),
                                                        &body,
                                                    );
                                                    if is_base {
                                                        let _ = atomic_write_bytes(
                                                            &dir.join("firestore-baseline.original.json"),
                                                            &body,
                                                        );
                                                    }
                                                }
                                                compare_fs_fingerprint = Some(fp);
                                            }
                                        }
                                    }

                                    // Primary relay state update
                                    let fp = canonical_json_fingerprint(&doc);
                                    let epoch_ms = event
                                        .get("epochMs")
                                        .and_then(|v| v.as_i64())
                                        .unwrap_or(0);
                                    let event_id = event
                                        .get("eventId")
                                        .and_then(|v| v.as_str())
                                        .unwrap_or("")
                                        .to_string();

                                    let should_publish = {
                                        let mut fs = state.sasno_fs.write().unwrap();
                                        fs.last_http_status = Some(200);
                                        fs.last_poll_at = Some(now);
                                        fs.last_error = None;
                                        fs.consecutive_failures = 0;
                                        fs.latest_document_event_id = Some(event_id.clone());
                                        fs.latest_fingerprint = Some(fp.clone());

                                        if !fs.baseline_initialized {
                                            fs.baseline_initialized = true;
                                            fs.highest_epoch_ms = epoch_ms;
                                            fs.seen_fingerprints.push_back(fp);
                                            false
                                        } else if fs.seen_fingerprints.contains(&fp) {
                                            fs.duplicate_contents += 1;
                                            false
                                        } else {
                                            fs.seen_fingerprints.push_back(fp);
                                            while fs.seen_fingerprints.len() > 64 {
                                                fs.seen_fingerprints.pop_front();
                                            }
                                            if epoch_ms < fs.highest_epoch_ms
                                                || !event_is_current(&event, now)
                                            {
                                                fs.ignored_old_events += 1;
                                                false
                                            } else {
                                                fs.highest_epoch_ms = epoch_ms;
                                                fs.latest_event = Some(event.clone());
                                                fs.last_change_at = Some(now);
                                                fs.accepted_updates += 1;
                                                true
                                            }
                                        }
                                    };

                                    if should_publish && is_primary && sasmex_enabled {
                                        let emitted = json!({
                                            "type": "update",
                                            "source": "sasmex",
                                            "Data": event,
                                        });
                                        if let Ok(s) = serde_json::to_string(&emitted) {
                                            let _ = state.sasmex_tx.send(s);
                                        }
                                        let ev_dt = Utc
                                            .timestamp_millis_opt(epoch_ms)
                                            .single()
                                            .unwrap_or(now);
                                        let mut origs = BTreeMap::new();
                                        origs.insert(
                                            "raw/firestore-document.json".to_string(),
                                            body.clone(),
                                        );
                                        origs.insert(
                                            "parsed.json".to_string(),
                                            serde_json::to_vec_pretty(&event).unwrap_or_default(),
                                        );
                                        origs.insert(
                                            "emitted.json".to_string(),
                                            serde_json::to_vec_pretty(&emitted).unwrap_or_default(),
                                        );
                                        let report = json!({
                                            "schemaVersion": 1,
                                            "source": "sasmex",
                                            "transport": "firestore",
                                            "publishedToApp": true,
                                            "endpoint": url_with_nonce,
                                            "eventTimeUtc": ev_dt.to_rfc3339(),
                                            "eventDateBasis": "SASNOEVENTDATA.unix",
                                            "recordedAtUtc": received_at_utc,
                                            "eventId": event_id,
                                            "rawDocument": "raw/firestore-document.json",
                                            "parsedJson": "parsed.json",
                                            "emittedJson": "emitted.json",
                                        });
                                        state.sasmex_archive.submit(
                                            report,
                                            origs,
                                            ev_dt.format("%Y%m%dT%H%M%SZ").to_string(),
                                        );
                                        state.push_commission(
                                            "SASMEX-EEW",
                                            "ALERT",
                                            format!(
                                                "【SASMEX预警】{} ({})",
                                                event
                                                    .get("region")
                                                    .and_then(|v| v.as_str())
                                                    .unwrap_or("Mexico"),
                                                event
                                                    .get("intensidad")
                                                    .and_then(|v| v.as_str())
                                                    .unwrap_or("Alert")
                                            ),
                                            "已通过 SASNO Firestore 主源推送至客户端并归档",
                                            emitted,
                                        );
                                    }
                                }
                                Err(err) => {
                                    let mut fs = state.sasno_fs.write().unwrap();
                                    fs.last_http_status = Some(200);
                                    fs.consecutive_failures += 1;
                                    fs.last_error = Some(err);
                                    let exp = 2.0f64.powi(
                                        (fs.consecutive_failures.saturating_sub(1)).min(10) as i32,
                                    );
                                    delay = (poll_secs.max(5.0) * exp).min(300.0);
                                }
                            }
                        }
                    }
                    Err(err) => {
                        let mut fs = state.sasno_fs.write().unwrap();
                        fs.last_http_status = None;
                        fs.consecutive_failures += 1;
                        fs.last_error = Some(err.to_string());
                        let exp =
                            2.0f64.powi((fs.consecutive_failures.saturating_sub(1)).min(10) as i32);
                        delay = (poll_secs.max(5.0) * exp).min(300.0);
                    }
                }

                let in_backoff = state.sasno_fs.read().unwrap().consecutive_failures > 0;
                {
                    let mut fs = state.sasno_fs.write().unwrap();
                    fs.retry_delay_seconds = delay;
                    let next_dt =
                        Utc::now() + ChronoDuration::milliseconds((delay * 1000.0) as i64);
                    fs.next_attempt_at = Some(next_dt.to_rfc3339());
                }

                state.write_compare_status_file();

                if in_backoff {
                    // Honor 429 / error backoff even when unrelated config fields change
                    tokio::time::sleep(Duration::from_secs_f64(delay)).await;
                } else {
                    tokio::select! {
                        _ = tokio::time::sleep(Duration::from_secs_f64(delay)) => {}
                        _ = state.config_notify.notified() => {}
                    }
                }
            }
        });
    }

    fn spawn_sidesis_socketio_listener(self: &Arc<Self>) {
        let state = Arc::clone(self);
        tokio::spawn(async move {
            loop {
                let (sasmex_enabled, dual_enabled, raw_url, reconnect_secs) = {
                    let cfg = state.config.read().unwrap();
                    (
                        cfg.sasmex_enabled,
                        cfg.dual_monitor_enabled,
                        cfg.sidesis_url.clone(),
                        cfg.sidesis_reconnect_seconds,
                    )
                };

                if !sasmex_enabled && !dual_enabled {
                    tokio::time::sleep(Duration::from_secs(2)).await;
                    continue;
                }

                let ws_url = socket_url_with_engine_query(&raw_url);
                {
                    let mut io = state.sidesis_io.write().unwrap();
                    io.attempts += 1;
                }

                match tokio_tungstenite::connect_async(&ws_url).await {
                    Ok((mut ws_stream, _)) => {
                        {
                            let mut io = state.sidesis_io.write().unwrap();
                            io.connected = false;
                        }
                        loop {
                            let next_msg = tokio::select! {
                                _ = state.config_notify.notified() => {
                                    let should_stop = {
                                        let cfg = state.config.read().unwrap();
                                        !cfg.sasmex_enabled && !cfg.dual_monitor_enabled
                                    };
                                    if should_stop {
                                        let _ = ws_stream.close(None).await;
                                        break;
                                    }
                                    continue;
                                }
                                res = tokio::time::timeout(Duration::from_secs(65), ws_stream.next()) => res,
                            };
                            let Ok(Some(msg_res)) = next_msg else {
                                break;
                            };
                            let Ok(msg) = msg_res else {
                                break;
                            };
                            let text = match msg {
                                tokio_tungstenite::tungstenite::Message::Text(t) => t,
                                tokio_tungstenite::tungstenite::Message::Binary(b) => {
                                    String::from_utf8_lossy(&b).to_string()
                                }
                                _ => continue,
                            };
                            if text.is_empty() {
                                continue;
                            }
                            let now = Utc::now();
                            {
                                let mut io = state.sidesis_io.write().unwrap();
                                io.frames += 1;
                                io.last_frame_at = Some(now);
                                io.last_error = None;
                                io.consecutive_failures = 0;
                            }

                            if text.starts_with('0') {
                                let _ = ws_stream
                                    .send(tokio_tungstenite::tungstenite::Message::Text(
                                        "40".to_string(),
                                    ))
                                    .await;
                                continue;
                            }
                            if text == "2" {
                                let _ = ws_stream
                                    .send(tokio_tungstenite::tungstenite::Message::Text(
                                        "3".to_string(),
                                    ))
                                    .await;
                                continue;
                            }
                            if text.starts_with("40") {
                                state.sidesis_io.write().unwrap().connected = true;
                                continue;
                            }
                            if text.starts_with('1') || text.starts_with("41") {
                                break;
                            }

                            if let Some((event_name, payload)) = parse_socket_io_frame(&text) {
                                {
                                    let mut io = state.sidesis_io.write().unwrap();
                                    io.business_frames += 1;
                                    io.last_business_at = Some(now);
                                }
                                if let Some(event) = parse_sidesis_message(&event_name, &payload) {
                                    let fp = canonical_json_fingerprint(&payload);
                                    let is_new = {
                                        let mut io = state.sidesis_io.write().unwrap();
                                        io.eligible_eew_frames += 1;
                                        if io.seen_fingerprints.contains(&fp) {
                                            io.duplicate_eew_frames += 1;
                                            false
                                        } else {
                                            io.new_eew_contents += 1;
                                            io.seen_fingerprints.push_back(fp.clone());
                                            while io.seen_fingerprints.len() > 256 {
                                                io.seen_fingerprints.pop_front();
                                            }
                                            io.latest_event = Some(event.clone());
                                            io.latest_fingerprint = Some(fp);
                                            io.last_change_at = Some(now);
                                            io.accepted_updates += 1;
                                            true
                                        }
                                    };

                                    if is_new {
                                        let (is_primary, dual_on) = {
                                            let cfg = state.config.read().unwrap();
                                            (
                                                cfg.sasno_primary_source == "socket-io"
                                                    && cfg.sasmex_enabled,
                                                cfg.dual_monitor_enabled,
                                            )
                                        };
                                        let epoch_ms = event
                                            .get("epochMs")
                                            .and_then(|v| v.as_i64())
                                            .unwrap_or(now.timestamp_millis());
                                        let ev_dt = Utc
                                            .timestamp_millis_opt(epoch_ms)
                                            .single()
                                            .unwrap_or(now);

                                        if dual_on {
                                            let mut origs = BTreeMap::new();
                                            origs.insert(
                                                "raw/socketio-frame.txt".to_string(),
                                                text.as_bytes().to_vec(),
                                            );
                                            let report = json!({
                                                "schemaVersion": 1,
                                                "transport": "socket-io",
                                                "recordKind": "business-frame",
                                                "publishedToApp": false,
                                                "endpoint": ws_url,
                                                "receivedAtUtc": now.to_rfc3339(),
                                                "eventName": event_name,
                                                "eligibleForExistingAppParser": true,
                                                "duplicateContent": false,
                                                "eventTimeUtc": ev_dt.to_rfc3339(),
                                                "recordedAtUtc": now.to_rfc3339(),
                                            });
                                            state.compare_archive.submit(
                                                report,
                                                origs,
                                                ev_dt.format("%Y%m%dT%H%M%SZ").to_string(),
                                            );
                                        }

                                        if is_primary {
                                            let emitted = json!({
                                                "type": "update",
                                                "source": "sasmex",
                                                "Data": event,
                                            });
                                            if let Ok(s) = serde_json::to_string(&emitted) {
                                                let _ = state.sasmex_tx.send(s);
                                            }
                                            let mut origs = BTreeMap::new();
                                            origs.insert(
                                                "raw/socketio-frame.txt".to_string(),
                                                text.as_bytes().to_vec(),
                                            );
                                            origs.insert(
                                                "parsed.json".to_string(),
                                                serde_json::to_vec_pretty(&event)
                                                    .unwrap_or_default(),
                                            );
                                            origs.insert(
                                                "emitted.json".to_string(),
                                                serde_json::to_vec_pretty(&emitted)
                                                    .unwrap_or_default(),
                                            );
                                            let report = json!({
                                                "schemaVersion": 1,
                                                "source": "sasmex",
                                                "transport": "sidesis-socket-io",
                                                "endpoint": raw_url,
                                                "eventName": event_name,
                                                "recordedAtUtc": now.to_rfc3339(),
                                                "eventTimeUtc": ev_dt.to_rfc3339(),
                                                "eventId": event.get("id"),
                                                "rawFrame": "raw/socketio-frame.txt",
                                                "parsedJson": "parsed.json",
                                                "emittedJson": "emitted.json",
                                            });
                                            state.sasmex_archive.submit(
                                                report,
                                                origs,
                                                ev_dt.format("%Y%m%dT%H%M%SZ").to_string(),
                                            );
                                        }
                                    }
                                } else {
                                    state.sidesis_io.write().unwrap().ignored_business_frames += 1;
                                }
                            } else {
                                state.sidesis_io.write().unwrap().transport_frames += 1;
                            }
                        }
                    }
                    Err(err) => {
                        let mut io = state.sidesis_io.write().unwrap();
                        io.last_error = Some(err.to_string());
                        io.consecutive_failures += 1;
                    }
                }

                state.sidesis_io.write().unwrap().connected = false;
                state.write_compare_status_file();
                tokio::time::sleep(Duration::from_secs_f64(reconnect_secs.max(1.0))).await;
            }
        });
    }

    fn spawn_sasmex_cap_poller(self: &Arc<Self>) {
        let state = Arc::clone(self);
        tokio::spawn(async move {
            loop {
                let (enabled, base_url, poll_secs, timeout_secs) = {
                    let cfg = state.config.read().unwrap();
                    (
                        cfg.sasmex_enabled,
                        cfg.sasmex_base_url.clone(),
                        cfg.sasmex_poll_seconds,
                        cfg.sasmex_timeout_seconds,
                    )
                };

                if !enabled {
                    tokio::time::sleep(Duration::from_secs(2)).await;
                    continue;
                }

                let now = Utc::now();
                {
                    let mut cap = state.sasmex_cap.write().unwrap();
                    cap.last_poll_at = Some(now);
                }

                let poll_res: Result<(), String> = async {
                    // 1. Poll /api/v1/alerts/latest/
                    let latest_url = format!("{}/api/v1/alerts/latest/", base_url);
                    let latest_resp = state
                        .http_client
                        .get(&latest_url)
                        .timeout(Duration::from_secs_f64(timeout_secs.max(3.0)))
                        .header("User-Agent", "RhythmQuake-SASMEX-Relay/2.0-Rust")
                        .send()
                        .await
                        .map_err(|e| format!("GET {} failed: {}", latest_url, e))?;

                    if latest_resp.status().as_u16() != 200 {
                        return Err(format!(
                            "SASMEX latest endpoint returned HTTP {}",
                            latest_resp.status().as_u16()
                        ));
                    }
                    let latest_bytes = latest_resp
                        .bytes()
                        .await
                        .map_err(|e| e.to_string())?
                        .to_vec();
                    let latest_json: Value =
                        serde_json::from_slice(&latest_bytes).map_err(|e| e.to_string())?;
                    let summary = parse_alert_summary(&latest_json);
                    let summary_id = summary
                        .get("id")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string();

                    if !summary_id.is_empty() {
                        state
                            .fetch_and_accept_cap_event(
                                &base_url,
                                timeout_secs,
                                &summary,
                                &latest_bytes,
                                None,
                                now,
                            )
                            .await?;
                    }

                    // 2. Poll /api/v1/alerts/?type=alert
                    let list_url = format!("{}/api/v1/alerts/?type=alert", base_url);
                    let list_resp = state
                        .http_client
                        .get(&list_url)
                        .timeout(Duration::from_secs_f64(timeout_secs.max(3.0)))
                        .header("User-Agent", "RhythmQuake-SASMEX-Relay/2.0-Rust")
                        .send()
                        .await
                        .map_err(|e| format!("GET {} failed: {}", list_url, e))?;

                    if list_resp.status().as_u16() != 200 {
                        return Err(format!(
                            "SASMEX alert index returned HTTP {}",
                            list_resp.status().as_u16()
                        ));
                    }
                    let list_bytes = list_resp
                        .bytes()
                        .await
                        .map_err(|e| e.to_string())?
                        .to_vec();
                    let list_json: Value =
                        serde_json::from_slice(&list_bytes).map_err(|e| e.to_string())?;
                    let summaries = parse_alert_list(&list_json)?;

                    let changed_summaries: Vec<Value> = {
                        let mut cap = state.sasmex_cap.write().unwrap();
                        cap.alert_index_count = summaries.len();
                        if !cap.alert_index_initialized {
                            for s in &summaries {
                                if let Some(id) = s.get("id").and_then(|v| v.as_str()) {
                                    cap.known_alert_summaries
                                        .insert(id.to_string(), canonical_json_fingerprint(s));
                                }
                            }
                            cap.alert_index_initialized = true;
                            Vec::new()
                        } else {
                            let mut changed = Vec::new();
                            for s in summaries {
                                if let Some(id) = s.get("id").and_then(|v| v.as_str()) {
                                    let fp = canonical_json_fingerprint(&s);
                                    if cap.known_alert_summaries.get(id) != Some(&fp) {
                                        cap.known_alert_summaries.insert(id.to_string(), fp);
                                        changed.push(s);
                                    }
                                }
                            }
                            while cap.known_alert_summaries.len() > 512 {
                                if let Some(oldest_key) = cap.known_alert_summaries.keys().next().cloned() {
                                    cap.known_alert_summaries.remove(&oldest_key);
                                } else {
                                    break;
                                }
                            }
                            changed
                        }
                    };

                    for s in changed_summaries {
                        let _ = state
                            .fetch_and_accept_cap_event(
                                &base_url,
                                timeout_secs,
                                &s,
                                &latest_bytes,
                                Some(&list_bytes),
                                now,
                            )
                            .await;
                    }

                    Ok(())
                }
                .await;

                {
                    let mut cap = state.sasmex_cap.write().unwrap();
                    match poll_res {
                        Ok(()) => {
                            cap.last_error = None;
                            cap.consecutive_failures = 0;
                        }
                        Err(err) => {
                            cap.last_error = Some(err);
                            cap.consecutive_failures += 1;
                        }
                    }
                }

                tokio::time::sleep(Duration::from_secs_f64(poll_secs.max(2.0))).await;
            }
        });
    }

    async fn fetch_and_accept_cap_event(
        &self,
        base_url: &str,
        timeout_secs: f64,
        summary: &Value,
        latest_bytes: &[u8],
        alerts_bytes: Option<&[u8]>,
        now: DateTime<Utc>,
    ) -> Result<(), String> {
        let event_id = summary
            .get("id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let cap_url = format!("{}/api/v1/alerts/{}/cap/", base_url, event_id);
        let resp = self
            .http_client
            .get(&cap_url)
            .timeout(Duration::from_secs_f64(timeout_secs.max(3.0)))
            .header("User-Agent", "RhythmQuake-SASMEX-Relay/2.0-Rust")
            .send()
            .await
            .map_err(|e| format!("GET {} failed: {}", cap_url, e))?;

        if resp.status().as_u16() != 200 {
            return Err(format!(
                "SASMEX CAP endpoint returned HTTP {} for {}",
                resp.status().as_u16(),
                event_id
            ));
        }
        let cap_bytes = resp.bytes().await.map_err(|e| e.to_string())?.to_vec();
        let cap_xml = String::from_utf8(cap_bytes.clone())
            .map_err(|_| "SASMEX CAP response is not UTF-8".to_string())?;
        let cap_parsed = parse_cap_xml(&cap_xml)?;
        let client_event = to_client_payload(summary, &cap_parsed);
        let fp = canonical_json_fingerprint(&json!({ "summary": summary, "cap": cap_parsed }));

        let is_new = {
            let mut st = self.sasmex_cap.write().unwrap();
            if st.event_fingerprints.get(&event_id) == Some(&fp)
                || st.recent_fingerprints.contains(&fp)
            {
                false
            } else {
                st.event_fingerprints.insert(event_id.clone(), fp.clone());
                while st.event_fingerprints.len() > 512 {
                    if let Some(oldest_key) = st.event_fingerprints.keys().next().cloned() {
                        st.event_fingerprints.remove(&oldest_key);
                    } else {
                        break;
                    }
                }
                st.recent_fingerprints.push_back(fp.clone());
                while st.recent_fingerprints.len() > 256 {
                    st.recent_fingerprints.pop_front();
                }
                st.latest_event = Some(client_event.clone());
                st.latest_fingerprint = Some(fp);
                st.last_change_at = Some(now);
                st.accepted_updates += 1;
                true
            }
        };

        if is_new {
            // CAP events are archived only, not sent to live client WebSocket
            let emitted = json!({
                "type": "update",
                "source": "sasmex",
                "Data": client_event,
            });
            let mut origs = BTreeMap::new();
            origs.insert("raw/latest.json".to_string(), latest_bytes.to_vec());
            if let Some(ab) = alerts_bytes {
                origs.insert("raw/alerts.json".to_string(), ab.to_vec());
            }
            origs.insert(format!("raw/cap-{}.xml", event_id), cap_bytes);
            origs.insert(
                "parsed.json".to_string(),
                serde_json::to_vec_pretty(&client_event).unwrap_or_default(),
            );
            origs.insert(
                "emitted.json".to_string(),
                serde_json::to_vec_pretty(&emitted).unwrap_or_default(),
            );

            let report = json!({
                "schemaVersion": 1,
                "source": "sasmex",
                "recordedAtUtc": now.to_rfc3339(),
                "eventTimeUtc": client_event.get("sent").or_else(|| client_event.get("time")).cloned().unwrap_or_else(|| json!(now.to_rfc3339())),
                "eventId": event_id,
                "parsedJson": "parsed.json",
                "emittedJson": "emitted.json",
            });
            self.sasmex_archive
                .submit(report, origs, now.format("%Y%m%dT%H%M%SZ").to_string());
        }
        Ok(())
    }

    fn spawn_heartbeat_loop(self: &Arc<Self>) {
        let state = Arc::clone(self);
        tokio::spawn(async move {
            loop {
                let hb_secs = state.config.read().unwrap().heartbeat_seconds.max(5.0);
                tokio::time::sleep(Duration::from_secs_f64(hb_secs)).await;

                if let Ok(kma_hb) = serde_json::to_string(&state.kma_heartbeat_message()) {
                    let _ = state.kma_station_tx.send(kma_hb.clone());
                    let _ = state.kma_eew_tx.send(kma_hb);
                }
                if let Ok(sasmex_hb) =
                    serde_json::to_string(&state.sasmex_heartbeat_message("heartbeat"))
                {
                    let _ = state.sasmex_tx.send(sasmex_hb);
                }
            }
        });
    }

    pub fn write_compare_status_file(&self) {
        let (cmp_dir, sidesis_url, firestore_url, primary_source) = {
            let cfg = self.config.read().unwrap();
            (
                cfg.sasmex_compare_directory.clone(),
                cfg.sidesis_url.clone(),
                cfg.firestore_document_url(),
                cfg.sasno_primary_source.clone(),
            )
        };
        let Some(dir) = cmp_dir else {
            return;
        };
        let now = Utc::now();

        let io_json = {
            let io = self.sidesis_io.read().unwrap();
            let io_age = io
                .last_frame_at
                .map(|d| ((now - d).num_milliseconds().max(0) as f64) / 1000.0);
            json!({
                "endpoint": socket_url_with_engine_query(&sidesis_url),
                "connected": io.connected,
                "attempts": io.attempts,
                "frames": io.frames,
                "businessFrames": io.business_frames,
                "eligibleEewFrames": io.eligible_eew_frames,
                "newEewContents": io.new_eew_contents,
                "transportFrames": io.transport_frames,
                "ignoredBusinessFrames": io.ignored_business_frames,
                "duplicateEewFrames": io.duplicate_eew_frames,
                "lastFrameAtUtc": io.last_frame_at.map(|d| d.to_rfc3339()),
                "lastBusinessAtUtc": io.last_business_at.map(|d| d.to_rfc3339()),
                "lastError": io.last_error,
                "lastSuccessAgeSeconds": io_age.map(|a| (a * 1000.0).round() / 1000.0),
                "healthy": io.connected && io_age.map(|a| a < 90.0).unwrap_or(false),
            })
        };

        let fs_json = {
            let fs = self.sasno_fs.read().unwrap();
            let fs_age = fs
                .last_poll_at
                .map(|d| ((now - d).num_milliseconds().max(0) as f64) / 1000.0);
            json!({
                "endpoint": firestore_url,
                "connected": fs.last_error.is_none() && fs.last_http_status == Some(200),
                "successfulPolls": fs.accepted_updates + fs.duplicate_contents + if fs.baseline_initialized { 1 } else { 0 },
                "changes": fs.accepted_updates,
                "unchangedPolls": fs.duplicate_contents,
                "lastSuccessAtUtc": fs.last_poll_at.map(|d| d.to_rfc3339()),
                "lastChangeAtUtc": fs.last_change_at.map(|d| d.to_rfc3339()),
                "lastStatus": fs.last_http_status,
                "lastError": fs.last_error,
                "contentSha256": fs.latest_fingerprint,
                "consecutiveFailures": fs.consecutive_failures,
                "retryDelaySeconds": fs.retry_delay_seconds,
                "nextAttemptAtUtc": fs.next_attempt_at,
                "lastSuccessAgeSeconds": fs_age.map(|a| (a * 1000.0).round() / 1000.0),
                "healthy": fs.last_error.is_none() && fs_age.map(|a| a < 90.0).unwrap_or(false),
            })
        };

        let app_primary_label = if primary_source == "firestore" {
            "sasno-firestore"
        } else {
            "sidesis-socket-io"
        };

        let status = json!({
            "schemaVersion": 1,
            "role": "comparison-only",
            "appTransport": "relay-ws",
            "appPrimarySource": app_primary_label,
            "publishesToApp": false,
            "firestorePublishedToApp": false,
            "archivePolicy": "earthquake-content-only",
            "startedAtUtc": self.started_at.to_rfc3339(),
            "recordedAtUtc": now.to_rfc3339(),
            "socketIo": io_json,
            "firestore": fs_json,
            "archive": self.compare_archive.status(),
        });

        let target = dir.join("connection-status.json");
        if let Ok(handle) = tokio::runtime::Handle::try_current() {
            handle.spawn_blocking(move || {
                let _ = atomic_write_json(&target, &status);
            });
        } else {
            let _ = atomic_write_json(&target, &status);
        }
    }
}
