pub mod archive;
pub mod kma;
pub mod proxy_monitor;
pub mod sasmex;
pub mod state;

use axum::{
    extract::{
        ws::{Message, WebSocket, WebSocketUpgrade},
        ConnectInfo, Query, State,
    },
    http::{HeaderMap, StatusCode},
    response::{Html, IntoResponse, Response},
    routing::{get, post},
    Json, Router,
};
use chrono::{Duration as ChronoDuration, TimeZone, Utc};
use futures_util::StreamExt;
use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::net::SocketAddr;
use std::sync::Arc;
use tokio::sync::mpsc;

use crate::kma::{decode_header, decode_raw_levels, decode_stations, fan_compatible_mmi, reject_html_response};
use crate::proxy_monitor::ProxyNodeConfig;
use crate::state::{ClientInfo, GatewayState, RuntimeConfig};

const INTERKNOT_HTML: &str = include_str!("interknot_ui.html");

#[derive(Deserialize, Default)]
struct TokenQuery {
    token: Option<String>,
}

fn json_resp(status: StatusCode, payload: Value) -> Response {
    (
        status,
        [
            ("Content-Type", "application/json; charset=utf-8"),
            ("Access-Control-Allow-Origin", "*"),
            ("Cache-Control", "no-store"),
        ],
        serde_json::to_string(&payload).unwrap_or_else(|_| "{}".to_string()),
    )
        .into_response()
}

fn check_client_auth(
    state: &GatewayState,
    query: &TokenQuery,
    headers: &HeaderMap,
) -> Result<(), Response> {
    let auth_hdr = headers.get("authorization").and_then(|v| v.to_str().ok());
    if state.is_authorized(query.token.as_deref(), auth_hdr) {
        Ok(())
    } else {
        Err(json_resp(
            StatusCode::UNAUTHORIZED,
            json!({ "error": "unauthorized" }),
        ))
    }
}

fn check_admin_auth(
    state: &GatewayState,
    query: &TokenQuery,
    headers: &HeaderMap,
) -> Result<(), Response> {
    let auth_hdr = headers.get("authorization").and_then(|v| v.to_str().ok());
    if state.is_admin_authorized(query.token.as_deref(), auth_hdr) {
        Ok(())
    } else {
        Err(json_resp(
            StatusCode::UNAUTHORIZED,
            json!({ "error": "invalid_admin_token" }),
        ))
    }
}

// ============================================================================
// Root, Health & Snapshot HTTP Handlers (100% Backward Compatible)
// ============================================================================

async fn handle_root(
    State(state): State<Arc<GatewayState>>,
    Query(query): Query<TokenQuery>,
    headers: HeaderMap,
) -> Response {
    if let Err(resp) = check_client_auth(&state, &query, &headers) {
        return resp;
    }
    let primary = state.config.read().unwrap().primary_endpoint();
    json_resp(
        StatusCode::OK,
        json!({
            "service": "KMA PEWS relay",
            "engine": "RhythmQuake Rust High-Performance Gateway v2.0",
            "websocket": "/kma-station",
            "kmaEewWebSocket": "/kma-eew",
            "health": "/health",
            "snapshot": "/snapshot",
            "sasmexWebSocket": "/sasmex-eew",
            "sasmexHealth": "/sasmex/health",
            "sasmexSnapshot": "/sasmex/snapshot",
            "sasnoRealtime": primary,
            "interKnotDashboard": "/interknot",
            "timeSource": "KMA ST response header",
        }),
    )
}

async fn handle_health(
    State(state): State<Arc<GatewayState>>,
    Query(query): Query<TokenQuery>,
    headers: HeaderMap,
) -> Response {
    if let Err(resp) = check_client_auth(&state, &query, &headers) {
        return resp;
    }
    let (payload, healthy) = state.health_payload();
    json_resp(
        if healthy {
            StatusCode::OK
        } else {
            StatusCode::SERVICE_UNAVAILABLE
        },
        payload,
    )
}

async fn handle_snapshot(
    State(state): State<Arc<GatewayState>>,
    Query(query): Query<TokenQuery>,
    headers: HeaderMap,
) -> Response {
    if let Err(resp) = check_client_auth(&state, &query, &headers) {
        return resp;
    }
    json_resp(StatusCode::OK, state.snapshot_payload())
}

async fn handle_sasmex_health(
    State(state): State<Arc<GatewayState>>,
    Query(query): Query<TokenQuery>,
    headers: HeaderMap,
) -> Response {
    if let Err(resp) = check_client_auth(&state, &query, &headers) {
        return resp;
    }
    let (payload, healthy) = state.sasmex_health_payload();
    json_resp(
        if healthy {
            StatusCode::OK
        } else {
            StatusCode::SERVICE_UNAVAILABLE
        },
        payload,
    )
}

async fn handle_sasmex_snapshot(
    State(state): State<Arc<GatewayState>>,
    Query(query): Query<TokenQuery>,
    headers: HeaderMap,
) -> Response {
    if let Err(resp) = check_client_auth(&state, &query, &headers) {
        return resp;
    }
    json_resp(StatusCode::OK, state.sasmex_snapshot_payload())
}

// ============================================================================
// WebSocket Handlers (/kma-station, /ws, /kma-eew, /sasmex-eew)
// ============================================================================

fn extract_remote_addr(headers: &HeaderMap, addr: Option<SocketAddr>) -> String {
    if let Some(rip) = headers.get("x-real-ip").and_then(|v| v.to_str().ok()) {
        return rip.to_string();
    }
    if let Some(xff) = headers.get("x-forwarded-for").and_then(|v| v.to_str().ok()) {
        if let Some(first) = xff.split(',').next() {
            return first.trim().to_string();
        }
    }
    addr.map(|a| a.to_string())
        .unwrap_or_else(|| "unknown".to_string())
}

async fn handle_kma_station_ws(
    ws: WebSocketUpgrade,
    State(state): State<Arc<GatewayState>>,
    Query(query): Query<TokenQuery>,
    headers: HeaderMap,
    addr: Option<ConnectInfo<SocketAddr>>,
) -> Response {
    if let Err(resp) = check_client_auth(&state, &query, &headers) {
        return resp;
    }
    let remote = extract_remote_addr(&headers, addr.map(|a| a.0));
    ws.max_message_size(64 * 1024)
        .on_upgrade(move |socket| kma_station_session(socket, state, remote))
}

async fn kma_station_session(mut socket: WebSocket, state: Arc<GatewayState>, remote: String) {
    let max_clients = state.config.read().unwrap().max_clients;
    if state.channel_client_count("kma-station") >= max_clients {
        let _ = socket
            .send(Message::Text(
                r#"{"type":"error","message":"连接数超限"}"#.to_string(),
            ))
            .await;
        let _ = socket.close().await;
        return;
    }

    let (client_id, mut kill_rx) = state.register_client("kma-station", remote);
    let mut rx = state.kma_station_tx.subscribe();

    // Send initial sequence: heartbeat -> initial_stations -> initial
    let hb = serde_json::to_string(&state.kma_heartbeat_message()).unwrap_or_default();
    if socket.send(Message::Text(hb)).await.is_err() {
        state.unregister_client(client_id);
        return;
    }
    state.increment_client_messages(client_id);

    let has_stations = !state.kma.read().unwrap().stations.is_empty();
    if has_stations {
        let st_msg =
            serde_json::to_string(&state.kma_station_message("initial_stations")).unwrap_or_default();
        if socket.send(Message::Text(st_msg)).await.is_err() {
            state.unregister_client(client_id);
            return;
        }
        state.increment_client_messages(client_id);
    }

    let has_data = state.kma.read().unwrap().latest_data.is_some();
    if has_data {
        let data_msg =
            serde_json::to_string(&state.kma_data_message("initial")).unwrap_or_default();
        if socket.send(Message::Text(data_msg)).await.is_err() {
            state.unregister_client(client_id);
            return;
        }
        state.increment_client_messages(client_id);
    }

    loop {
        tokio::select! {
            _ = kill_rx.recv() => {
                let _ = socket.close().await;
                break;
            }
            bcast = rx.recv() => {
                match bcast {
                    Ok(text) => {
                        if tokio::time::timeout(std::time::Duration::from_secs(5), socket.send(Message::Text(text))).await.is_err() {
                            break;
                        }
                        state.increment_client_messages(client_id);
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                    Err(_) => break,
                }
            }
            incoming = socket.next() => {
                let Some(Ok(msg)) = incoming else { break; };
                let text = match msg {
                    Message::Text(t) => t,
                    Message::Binary(b) => String::from_utf8_lossy(&b).to_string(),
                    Message::Ping(p) => {
                        let _ = socket.send(Message::Pong(p)).await;
                        continue;
                    }
                    Message::Close(_) => break,
                    _ => continue,
                };
                let trimmed = text.trim();
                let mut is_ping = trimmed.eq_ignore_ascii_case("ping");
                let mut is_query = trimmed.eq_ignore_ascii_case("query");
                if !is_ping && !is_query {
                    if let Ok(val) = serde_json::from_str::<Value>(trimmed) {
                        let t = val.get("type").and_then(|v| v.as_str()).unwrap_or("");
                        is_ping = t == "ping";
                        is_query = t == "query";
                    }
                }
                if is_ping {
                    let pong = json!({
                        "type": "pong",
                        "timestamp": state.kma_clock_timestamp_ms(),
                    });
                    if let Ok(s) = serde_json::to_string(&pong) {
                        if socket.send(Message::Text(s)).await.is_err() { break; }
                        state.increment_client_messages(client_id);
                    }
                } else if is_query {
                    let latest = state.kma.read().unwrap().latest_data.clone();
                    let qresp = json!({
                        "type": "query_response",
                        "data": latest,
                    });
                    if let Ok(s) = serde_json::to_string(&qresp) {
                        if socket.send(Message::Text(s)).await.is_err() { break; }
                        state.increment_client_messages(client_id);
                    }
                }
            }
        }
    }

    state.unregister_client(client_id);
}

async fn handle_kma_eew_ws(
    ws: WebSocketUpgrade,
    State(state): State<Arc<GatewayState>>,
    Query(query): Query<TokenQuery>,
    headers: HeaderMap,
    addr: Option<ConnectInfo<SocketAddr>>,
) -> Response {
    if let Err(resp) = check_client_auth(&state, &query, &headers) {
        return resp;
    }
    let remote = extract_remote_addr(&headers, addr.map(|a| a.0));
    ws.max_message_size(64 * 1024)
        .on_upgrade(move |socket| kma_eew_session(socket, state, remote))
}

async fn kma_eew_session(mut socket: WebSocket, state: Arc<GatewayState>, remote: String) {
    let max_clients = state.config.read().unwrap().max_clients;
    if state.channel_client_count("kma-eew") >= max_clients {
        let _ = socket.close().await;
        return;
    }

    let (client_id, mut kill_rx) = state.register_client("kma-eew", remote);
    let (out_tx, mut out_rx) = mpsc::channel::<String>(8);
    let mut bcast_rx = state.kma_eew_tx.subscribe();

    let _ = out_tx.try_send(serde_json::to_string(&state.kma_heartbeat_message()).unwrap_or_default());
    if let Some(mut snap) = state.kma.read().unwrap().latest_pews_event.clone() {
        snap["isSnapshot"] = json!(true);
        if let Ok(s) = serde_json::to_string(&snap) {
            let _ = out_tx.try_send(s);
        }
    }

    loop {
        tokio::select! {
            _ = kill_rx.recv() => {
                let _ = socket.close().await;
                break;
            }
            Some(payload) = out_rx.recv() => {
                if tokio::time::timeout(std::time::Duration::from_secs(2), socket.send(Message::Text(payload))).await.is_err() {
                    break;
                }
                state.increment_client_messages(client_id);
            }
            bcast = bcast_rx.recv() => {
                match bcast {
                    Ok(text) => {
                        if out_tx.try_send(text).is_err() {
                            break; // Slow client queue full
                        }
                    }
                    Err(_) => break,
                }
            }
            incoming = socket.next() => {
                let Some(Ok(msg)) = incoming else { break; };
                let text = match msg {
                    Message::Text(t) => t,
                    Message::Binary(b) => String::from_utf8_lossy(&b).to_string(),
                    Message::Ping(p) => {
                        let _ = socket.send(Message::Pong(p)).await;
                        continue;
                    }
                    Message::Close(_) => break,
                    _ => continue,
                };
                let trimmed = text.trim();
                let is_ping = trimmed.eq_ignore_ascii_case("ping") || serde_json::from_str::<Value>(trimmed).ok().and_then(|v| v.get("type").and_then(|t| t.as_str()).map(|s| s == "ping")).unwrap_or(false);
                if is_ping {
                    if out_tx.try_send(r#"{"type":"pong"}"#.to_string()).is_err() {
                        break;
                    }
                }
            }
        }
    }

    state.unregister_client(client_id);
}

async fn handle_sasmex_ws(
    ws: WebSocketUpgrade,
    State(state): State<Arc<GatewayState>>,
    Query(query): Query<TokenQuery>,
    headers: HeaderMap,
    addr: Option<ConnectInfo<SocketAddr>>,
) -> Response {
    if let Err(resp) = check_client_auth(&state, &query, &headers) {
        return resp;
    }
    let remote = extract_remote_addr(&headers, addr.map(|a| a.0));
    ws.max_message_size(64 * 1024)
        .on_upgrade(move |socket| sasmex_session(socket, state, remote))
}

async fn sasmex_session(mut socket: WebSocket, state: Arc<GatewayState>, remote: String) {
    let max_clients = state.config.read().unwrap().max_clients;
    if state.channel_client_count("sasmex-eew") >= max_clients {
        let _ = socket
            .send(Message::Text(
                r#"{"type":"error","message":"连接数超限"}"#.to_string(),
            ))
            .await;
        let _ = socket.close().await;
        return;
    }

    let (client_id, mut kill_rx) = state.register_client("sasmex-eew", remote);
    let mut rx = state.sasmex_tx.subscribe();

    let hb = serde_json::to_string(&state.sasmex_heartbeat_message("heartbeat")).unwrap_or_default();
    if socket.send(Message::Text(hb)).await.is_err() {
        state.unregister_client(client_id);
        return;
    }
    state.increment_client_messages(client_id);

    let snap_ev = state.latest_sasmex_client_event();
    if !snap_ev.is_null() {
        let snap_msg = json!({
            "type": "snapshot",
            "source": "sasmex",
            "Data": snap_ev,
        });
        if let Ok(s) = serde_json::to_string(&snap_msg) {
            if socket.send(Message::Text(s)).await.is_err() {
                state.unregister_client(client_id);
                return;
            }
            state.increment_client_messages(client_id);
        }
    }

    loop {
        tokio::select! {
            _ = kill_rx.recv() => {
                let _ = socket.close().await;
                break;
            }
            bcast = rx.recv() => {
                match bcast {
                    Ok(text) => {
                        if tokio::time::timeout(std::time::Duration::from_secs(5), socket.send(Message::Text(text))).await.is_err() {
                            break;
                        }
                        state.increment_client_messages(client_id);
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                    Err(_) => break,
                }
            }
            incoming = socket.next() => {
                let Some(Ok(msg)) = incoming else { break; };
                let text = match msg {
                    Message::Text(t) => t,
                    Message::Binary(b) => String::from_utf8_lossy(&b).to_string(),
                    Message::Ping(p) => {
                        let _ = socket.send(Message::Pong(p)).await;
                        continue;
                    }
                    Message::Close(_) => break,
                    _ => continue,
                };
                let trimmed = text.trim();
                let mut is_ping = trimmed.eq_ignore_ascii_case("ping");
                let mut is_query = trimmed.eq_ignore_ascii_case("query");
                if !is_ping && !is_query {
                    if let Ok(val) = serde_json::from_str::<Value>(trimmed) {
                        let t = val.get("type").and_then(|v| v.as_str()).unwrap_or("");
                        is_ping = t == "ping";
                        is_query = t == "query";
                    }
                }
                if is_ping {
                    let pong = state.sasmex_heartbeat_message("pong");
                    if let Ok(s) = serde_json::to_string(&pong) {
                        if socket.send(Message::Text(s)).await.is_err() { break; }
                        state.increment_client_messages(client_id);
                    }
                } else if is_query {
                    let ev = state.latest_sasmex_client_event();
                    let qresp = json!({
                        "type": "query_response",
                        "source": "sasmex",
                        "Data": ev,
                    });
                    if let Ok(s) = serde_json::to_string(&qresp) {
                        if socket.send(Message::Text(s)).await.is_err() { break; }
                        state.increment_client_messages(client_id);
                    }
                }
            }
        }
    }

    state.unregister_client(client_id);
}

// ============================================================================
// Inter-Knot (绝区零绳网) Status & Admin Panel Handlers
// ============================================================================

async fn handle_interknot_ui() -> impl IntoResponse {
    (
        StatusCode::OK,
        [("Cache-Control", "no-store, no-cache, must-revalidate")],
        Html(INTERKNOT_HTML),
    )
}

async fn handle_interknot_ws(
    ws: WebSocketUpgrade,
    State(state): State<Arc<GatewayState>>,
) -> Response {
    ws.on_upgrade(move |mut socket| async move {
        let mut rx = state.interknot_tx.subscribe();
        while let Ok(msg) = rx.recv().await {
            if socket.send(Message::Text(msg)).await.is_err() {
                break;
            }
        }
    })
}

async fn handle_interknot_status(
    State(state): State<Arc<GatewayState>>,
    Query(query): Query<TokenQuery>,
    headers: HeaderMap,
) -> Response {
    let is_admin = check_admin_auth(&state, &query, &headers).is_ok();
    let (kma_health, _) = state.health_payload();
    let (sasmex_health, _) = state.sasmex_health_payload();

    let (kma_md5, kma_diag) = {
        let kma = state.kma.read().unwrap();
        (
            kma.latest_md5.clone(),
            json!({
                "phase": kma.latest_phase,
                "eventId": kma.latest_event_id,
                "timestampUtc": kma.latest_timestamp_utc,
            }),
        )
    };

    let io_stat = {
        let io = state.sidesis_io.read().unwrap();
        json!({
            "connected": io.connected,
            "attempts": io.attempts,
            "frames": io.frames,
            "business_frames": io.business_frames,
            "eligible_eew_frames": io.eligible_eew_frames,
            "new_eew_contents": io.new_eew_contents,
            "transport_frames": io.transport_frames,
            "ignored_business_frames": io.ignored_business_frames,
            "duplicate_eew_frames": io.duplicate_eew_frames,
            "last_error": io.last_error,
            "latest_event": io.latest_event,
        })
    };

    let fs_stat = state.sasno_fs.read().unwrap().health(90.0);

    let client_list: Vec<ClientInfo> = state
        .clients
        .lock()
        .unwrap()
        .values()
        .map(|(info, _)| info.clone())
        .collect();

    let mut channel_counts: BTreeMap<String, usize> = BTreeMap::new();
    for c in &client_list {
        *channel_counts.entry(c.channel.clone()).or_insert(0) += 1;
    }

    let feed: Vec<_> = state
        .commission_feed
        .lock()
        .unwrap()
        .iter()
        .cloned()
        .collect();

    let mut recent_archives = state.anomaly_archive.recent_summaries();
    recent_archives.extend(state.sasmex_archive.recent_summaries());
    recent_archives.extend(state.compare_archive.recent_summaries());

    let runtime_cfg = if is_admin {
        let mut cfg = state.config.read().unwrap().clone();
        cfg.admin_token = "***REDACTED***".to_string();
        json!(cfg)
    } else {
        Value::Null
    };

    json_resp(
        StatusCode::OK,
        json!({
            "startedAtUtc": state.started_at.to_rfc3339(),
            "uptimeSeconds": state.started_instant.elapsed().as_secs(),
            "isAdmin": is_admin,
            "kmaHealth": kma_health,
            "kmaMd5": kma_md5,
            "kmaDiagnostics": kma_diag,
            "sasmexHealth": sasmex_health,
            "sidesisIo": io_stat,
            "sasnoFirestore": fs_stat,
            "compareArchive": state.compare_archive.status(),
            "proxyMatrix": state.proxy_monitor.summary_json(),
            "totalClients": client_list.len(),
            "channelCounts": channel_counts,
            "clients": if is_admin { json!(client_list) } else { json!([]) },
            "commissionFeed": feed,
            "recentArchives": recent_archives,
            "runtimeConfig": runtime_cfg,
        }),
    )
}

#[derive(Deserialize)]
struct ConfigUpdatePayload {
    kma_enabled: Option<bool>,
    sasmex_enabled: Option<bool>,
    sasno_primary_source: Option<String>,
    dual_monitor_enabled: Option<bool>,
    sasno_poll_seconds: Option<f64>,
    target_lag_seconds: Option<i64>,
    stale_after_seconds: Option<f64>,
    heartbeat_seconds: Option<f64>,
    max_clients: Option<usize>,
    access_token: Option<String>,
}

async fn handle_admin_config(
    State(state): State<Arc<GatewayState>>,
    Query(query): Query<TokenQuery>,
    headers: HeaderMap,
    Json(body): Json<ConfigUpdatePayload>,
) -> Response {
    if let Err(resp) = check_admin_auth(&state, &query, &headers) {
        return resp;
    }
    {
        let mut cfg = state.config.write().unwrap();
        if let Some(v) = body.kma_enabled {
            cfg.kma_enabled = v;
        }
        if let Some(v) = body.sasmex_enabled {
            cfg.sasmex_enabled = v;
        }
        if let Some(ref v) = body.sasno_primary_source {
            if v == "firestore" || v == "socket-io" {
                cfg.sasno_primary_source = v.clone();
            }
        }
        if let Some(v) = body.dual_monitor_enabled {
            cfg.dual_monitor_enabled = v;
        }
        if let Some(v) = body.sasno_poll_seconds {
            if v >= 1.0 {
                cfg.sasno_poll_seconds = v;
            }
        }
        if let Some(v) = body.target_lag_seconds {
            if (0..=10).contains(&v) {
                cfg.target_lag_seconds = v;
            }
        }
        if let Some(v) = body.stale_after_seconds {
            if v >= 2.0 {
                cfg.stale_after_seconds = v;
            }
        }
        if let Some(v) = body.heartbeat_seconds {
            if v >= 5.0 {
                cfg.heartbeat_seconds = v;
            }
        }
        if let Some(v) = body.max_clients {
            if v >= 1 {
                cfg.max_clients = v;
            }
        }
        if let Some(v) = body.access_token {
            cfg.access_token = v;
        }
    }
    state.config_notify.notify_waiters();
    state.push_commission(
        "ADMIN",
        "INFO",
        "【法厄同主控】运行参数已动态热更新",
        "新的数据源与轮询策略已立即生效，无需重启服务进程。",
        json!({ "updatedAt": Utc::now().to_rfc3339() }),
    );
    json_resp(StatusCode::OK, json!({ "status": "ok" }))
}

async fn handle_admin_resync_clock(
    State(state): State<Arc<GatewayState>>,
    Query(query): Query<TokenQuery>,
    headers: HeaderMap,
) -> Response {
    if let Err(resp) = check_admin_auth(&state, &query, &headers) {
        return resp;
    }
    match state.kma_synchronize_clock().await {
        Ok(()) => {
            state.push_commission(
                "ADMIN",
                "INFO",
                "【法厄同主控】KMA-ST 远端时钟已强制重校",
                "已从韩国气象厅官方 HTTP 响应头重新锚定单调时钟。",
                json!({ "status": "synced" }),
            );
            json_resp(StatusCode::OK, json!({ "status": "ok" }))
        }
        Err(err) => json_resp(StatusCode::BAD_GATEWAY, json!({ "error": err })),
    }
}

async fn handle_admin_probe_now(
    State(state): State<Arc<GatewayState>>,
    Query(query): Query<TokenQuery>,
    headers: HeaderMap,
) -> Response {
    if let Err(resp) = check_admin_auth(&state, &query, &headers) {
        return resp;
    }
    state.proxy_monitor.probe_all_once().await;
    json_resp(StatusCode::OK, json!({ "status": "ok" }))
}

#[derive(Deserialize)]
struct ProxyTogglePayload {
    id: String,
    enabled: bool,
}

async fn handle_admin_proxy_toggle(
    State(state): State<Arc<GatewayState>>,
    Query(query): Query<TokenQuery>,
    headers: HeaderMap,
    Json(body): Json<ProxyTogglePayload>,
) -> Response {
    if let Err(resp) = check_admin_auth(&state, &query, &headers) {
        return resp;
    }
    let ok = state.proxy_monitor.set_node_enabled(&body.id, body.enabled);
    json_resp(StatusCode::OK, json!({ "status": if ok { "ok" } else { "not_found" } }))
}

async fn handle_admin_proxy_add(
    State(state): State<Arc<GatewayState>>,
    Query(query): Query<TokenQuery>,
    headers: HeaderMap,
    Json(body): Json<ProxyNodeConfig>,
) -> Response {
    if let Err(resp) = check_admin_auth(&state, &query, &headers) {
        return resp;
    }
    state.proxy_monitor.upsert_custom_node(body.clone());
    state.push_commission(
        "ADMIN",
        "INFO",
        format!("【绳网扩展】新增上游监测节点: {}", body.name),
        format!("路由: {} -> {}", body.route, body.upstream_url),
        json!(body),
    );
    let monitor = state.proxy_monitor.clone();
    tokio::spawn(async move {
        monitor.probe_all_once().await;
    });
    json_resp(StatusCode::OK, json!({ "status": "ok" }))
}

#[derive(Deserialize)]
struct KickClientPayload {
    id: u64,
}

async fn handle_admin_kick_client(
    State(state): State<Arc<GatewayState>>,
    Query(query): Query<TokenQuery>,
    headers: HeaderMap,
    Json(body): Json<KickClientPayload>,
) -> Response {
    if let Err(resp) = check_admin_auth(&state, &query, &headers) {
        return resp;
    }
    let kicked = state.kick_client(body.id);
    json_resp(StatusCode::OK, json!({ "status": "ok", "kicked": kicked }))
}

#[derive(Deserialize)]
struct TestCommissionPayload {
    title: Option<String>,
    summary: Option<String>,
}

async fn handle_admin_test_commission(
    State(state): State<Arc<GatewayState>>,
    Query(query): Query<TokenQuery>,
    headers: HeaderMap,
    Json(body): Json<TestCommissionPayload>,
) -> Response {
    if let Err(resp) = check_admin_auth(&state, &query, &headers) {
        return resp;
    }
    state.push_commission(
        "PHAETHON",
        "INFO",
        body.title
            .unwrap_or_else(|| "【绳网广播】系统巡检信号".to_string()),
        body.summary
            .unwrap_or_else(|| "绳网各节点通讯正常。".to_string()),
        json!({ "manual": true, "timestamp": Utc::now().to_rfc3339() }),
    );
    json_resp(StatusCode::OK, json!({ "status": "ok" }))
}

// ============================================================================
// CLI --check-once & App Builder
// ============================================================================

pub fn build_router(state: Arc<GatewayState>) -> Router {
    Router::new()
        .route("/", get(handle_root))
        .route("/health", get(handle_health))
        .route("/snapshot", get(handle_snapshot))
        .route("/sasmex/health", get(handle_sasmex_health))
        .route("/sasmex/snapshot", get(handle_sasmex_snapshot))
        .route("/kma-station", get(handle_kma_station_ws))
        .route("/ws", get(handle_kma_station_ws))
        .route("/kma-eew", get(handle_kma_eew_ws))
        .route("/sasmex-eew", get(handle_sasmex_ws))
        .route("/interknot", get(handle_interknot_ui))
        .route("/interknot/", get(handle_interknot_ui))
        .route("/interknot/ws", get(handle_interknot_ws))
        .route("/interknot/api/status", get(handle_interknot_status))
        .route("/interknot/api/admin/config", post(handle_admin_config))
        .route(
            "/interknot/api/admin/resync-clock",
            post(handle_admin_resync_clock),
        )
        .route(
            "/interknot/api/admin/probe-now",
            post(handle_admin_probe_now),
        )
        .route(
            "/interknot/api/admin/proxy-toggle",
            post(handle_admin_proxy_toggle),
        )
        .route(
            "/interknot/api/admin/proxy-add",
            post(handle_admin_proxy_add),
        )
        .route(
            "/interknot/api/admin/kick-client",
            post(handle_admin_kick_client),
        )
        .route(
            "/interknot/api/admin/test-commission",
            post(handle_admin_test_commission),
        )
        .with_state(state)
}

async fn run_check_once(cfg: RuntimeConfig) -> Result<(), String> {
    let state = GatewayState::new(cfg.clone());
    state.kma_synchronize_clock().await?;
    let now_epoch = state
        .kma
        .read()
        .unwrap()
        .clock
        .now_epoch()
        .ok_or("Clock not synced")?;
    let target = Utc
        .timestamp_opt((now_epoch as i64) - cfg.target_lag_seconds, 0)
        .single()
        .ok_or("Invalid target timestamp")?;

    let mut last_error = "no candidate requested".to_string();
    for extra_lag in 0..=cfg.lag_retry_seconds {
        let candidate = target - ChronoDuration::seconds(extra_lag);
        let stamp = candidate.format("%Y%m%d%H%M%S").to_string();
        let frame = state.kma_fetch(&format!("data/{}.b", stamp)).await?;
        if frame.status == 404 {
            last_error = format!("{}.b returned 404", stamp);
            continue;
        }
        if frame.status != 200 {
            return Err(format!("{}.b returned HTTP {}", stamp, frame.status));
        }
        reject_html_response(&frame.body, Some(&frame.headers)).map_err(|e| e.message())?;
        let table = state.kma_fetch(&format!("data/{}.s", stamp)).await?;
        if table.status != 200 {
            return Err(format!("{}.s returned HTTP {}", stamp, table.status));
        }
        reject_html_response(&table.body, Some(&table.headers)).map_err(|e| e.message())?;
        let stations = decode_stations(&table.body).map_err(|e| e.message())?;
        let header = decode_header(&frame.body).map_err(|e| e.message())?;
        let raw = decode_raw_levels(&frame.body, stations.len()).map_err(|e| e.message())?;
        let mut converted = Vec::with_capacity(raw.len());
        for &r in &raw {
            converted.push(fan_compatible_mmi(r).map_err(|e| e.message())?);
        }
        println!(
            "{}",
            serde_json::to_string_pretty(&json!({
                "timeSource": "KMA-ST",
                "frameUtc": candidate.to_rfc3339(),
                "stationCount": stations.len(),
                "phase": header.phase,
                "eventId": header.event_id,
            }))
            .unwrap()
        );
        return Ok(());
    }
    Err(last_error)
}

#[tokio::main]
async fn main() {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new("info")),
        )
        .init();

    let args: Vec<String> = std::env::args().collect();
    let cfg = RuntimeConfig::from_env();

    if args.iter().any(|a| a == "--check-once") {
        match run_check_once(cfg).await {
            Ok(()) => std::process::exit(0),
            Err(err) => {
                eprintln!("check-once failed: {}", err);
                std::process::exit(1);
            }
        }
    }

    let bind_addr = format!("{}:{}", cfg.host, cfg.port);
    let state = GatewayState::new(cfg);
    state.spawn_all_loops();

    let app = build_router(state);
    let listener = tokio::net::TcpListener::bind(&bind_addr)
        .await
        .expect("Failed to bind TCP listener");
    tracing::info!(
        "RhythmQuake Inter-Knot Rust Gateway listening on http://{}",
        bind_addr
    );

    axum::serve(
        listener,
        app.into_make_service_with_connect_info::<SocketAddr>(),
    )
    .await
    .expect("Server exited with error");
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::kma::{canonical_data_md5, format_kst_timestamp, KmaServerClock};
    use crate::sasmex::{
        parse_alert_list, parse_alert_summary, parse_cap_xml, parse_circle_coordinates,
        parse_firestore_document, parse_sasno_event, parse_sidesis_message, parse_socket_io_frame,
        to_client_payload,
    };
    use std::path::Path;
    use std::time::Instant;

    #[test]
    fn kma_clock_and_header_decoding_match_python() {
        let mut clock = KmaServerClock::new();
        let now = Instant::now();
        assert!(clock.update(Some("1784808238.418"), now, now));
        assert!(clock.is_synced());

        let word: u32 = (1 << 31) | (0b10 << 29) | 6504;
        let header = decode_header(&word.to_be_bytes()).unwrap();
        assert!(header.station_table_changed);
        assert_eq!(header.phase, 2);
        assert_eq!(header.event_id, "206504");
    }

    #[test]
    fn real_official_kma_frame_matches_same_second_fan_message() {
        let fixtures = Path::new("../kma_pews_relay/test_fixtures");
        let frame = std::fs::read(fixtures.join("kma_20261013052830.original.b")).unwrap();
        let table =
            std::fs::read(fixtures.join("kma_stations_20261013052828.original.s")).unwrap();
        let fan_text =
            std::fs::read_to_string(fixtures.join("fan_kma_20261013052830.original.json"))
                .unwrap();
        let fan: Value = serde_json::from_str(&fan_text).unwrap();

        let stations = decode_stations(&table).unwrap();
        assert_eq!(stations.len(), 265);
        assert_eq!((stations[106].latitude, stations[106].longitude), (37.68, 127.88));

        let raw_mmi = decode_raw_levels(&frame, stations.len()).unwrap();
        assert_eq!(raw_mmi[106], 5);

        let mmi: Vec<i32> = raw_mmi
            .iter()
            .map(|&lvl| fan_compatible_mmi(lvl).unwrap())
            .collect();
        let stamp = Utc.with_ymd_and_hms(2026, 10, 13, 5, 28, 30).unwrap();
        let ts_kst = format_kst_timestamp(stamp);

        assert_eq!(json!(ts_kst), fan["Data"]["timestamp"]);
        assert_eq!(json!(mmi), fan["Data"]["mmi"]);

        let md5 = canonical_data_md5(&ts_kst, &mmi);
        assert_eq!(md5.len(), 32);
    }

    #[test]
    fn rejects_original_html_fixtures_before_decode() {
        let fixtures = Path::new("../kma_pews_relay/test_fixtures");
        let captcha = std::fs::read(fixtures.join("captcha_original.html")).unwrap();
        let firewall = std::fs::read(fixtures.join("firewall_original.html")).unwrap();

        let err1 = reject_html_response(&captcha, None).unwrap_err();
        assert_eq!(err1.reason_code(), "upstream_captcha_html");

        let err2 = reject_html_response(&firewall, None).unwrap_err();
        assert_eq!(err2.reason_code(), "upstream_firewall_html");
    }

    #[test]
    fn sasno_firestore_october_6_original_fixture_matches() {
        let fixture_path = Path::new("../../test/fixtures/sasmex_firestore_20261006.original.json");
        let original_text = std::fs::read_to_string(fixture_path).unwrap();
        let original: Value = serde_json::from_str(&original_text).unwrap();

        let event = parse_sasno_event(&original).unwrap();
        assert_eq!(event["severity"], "Minor");
        assert_eq!(event["severityOrigin"], "intensity");
        assert_eq!(event["intensidad"], "Leve");
        assert_eq!(event["msgType"], "Alert");
        assert_eq!(event["grado"], 1);
        assert_eq!(event["isWarn"], false);
        assert_eq!(event["epochMs"], 1791259786000i64);
        assert_eq!(event["lat"], original["epicenter"]["latitude"]);
        assert_eq!(event["lng"], original["epicenter"]["longitude"]);
        assert_eq!(event["original"], original);

        // Also test full Firestore document wrapper from sasmex_firestore_20261008.original.json
        let fs_20261008 = std::fs::read_to_string(
            Path::new("../kma_pews_relay/test_fixtures/sasmex_firestore_20261008.original.json"),
        )
        .unwrap();
        let raw_doc: Value = serde_json::from_str(&fs_20261008).unwrap();
        let doc = parse_firestore_document(&raw_doc).unwrap();
        let parsed = parse_sasno_event(&doc).unwrap();
        assert_eq!(parsed["source"], "sasmex");
    }

    #[test]
    fn sidesis_and_cap_parsers_match_protocol() {
        let frame = r#"42["new_message",{"identifier":"CAP-1","severity":"Minor","updated":"2026-10-07T14:00:00Z","info":[{"event":"Sismo Moderado","description":"Sismo en Oaxaca","severity":"Moderate"}]}]"#;
        let (name, payload) = parse_socket_io_frame(frame).unwrap();
        assert_eq!(name, "new_message");
        let ev = parse_sidesis_message(&name, &payload).unwrap();
        assert_eq!(ev["id"], "CAP-1");
        assert_eq!(ev["severity"], "Moderate");
        assert_eq!(ev["isWarn"], false);
        assert_eq!(ev["region"], "Oaxaca");
        assert_eq!(ev["epochMs"], 1791381600000i64);

        for invalid in [None, Some(&json!("")), Some(&json!("91,0")), Some(&json!("0,181"))] {
            assert!(parse_circle_coordinates(invalid).is_none());
        }

        let cap_xml = r#"<?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <entry><content type="text/xml">
            <alert xmlns="urn:oasis:names:tc:emergency:cap:1.1">
              <identifier>CIRES20260908212605</identifier>
              <msgType>Alert</msgType>
              <info>
                <event>SASMEX: Sismo Moderado</event>
                <responseType>Execute</responseType>
                <urgency>Immediate</urgency>
                <area>
                  <areaDesc>Zona Probable Epicentro</areaDesc>
                  <circle>18.27,-101.89 70.0</circle>
                </area>
              </info>
            </alert>
          </content></entry>
        </feed>"#;
        let cap = parse_cap_xml(cap_xml).unwrap();
        let list = parse_alert_list(&json!({
            "alerts": [{"id": "20260908212605", "is_event": true, "states": [43]}]
        }))
        .unwrap();
        let summary = parse_alert_summary(&list[0]);
        let client_payload = to_client_payload(&summary, &cap);
        assert_eq!(client_payload["eventId"], "20260908212605");
        assert_eq!(client_payload["sasmexAlertIssued"], true);
        assert_eq!(client_payload["areas"][0]["circles"][0]["latitude"], 18.27);
    }

    #[tokio::test]
    async fn end_to_end_http_and_ws_and_interknot_routes_work() {
        let mut cfg = RuntimeConfig::from_env();
        cfg.kma_enabled = false;
        cfg.sasmex_enabled = false;
        cfg.dual_monitor_enabled = false;
        cfg.access_token = "".to_string();
        cfg.admin_token = "test-admin-secret".to_string();

        let fixtures = Path::new("../kma_pews_relay/test_fixtures");
        let frame = std::fs::read(fixtures.join("kma_20261013052830.original.b")).unwrap();
        let table =
            std::fs::read(fixtures.join("kma_stations_20261013052828.original.s")).unwrap();

        let state = GatewayState::new(cfg);
        {
            let mut kma = state.kma.write().unwrap();
            let now = Instant::now();
            kma.clock.update(Some("1791869310.0"), now, now);
            kma.stations = decode_stations(&table).unwrap();
        }
        let stamp = Utc.with_ymd_and_hms(2026, 10, 13, 5, 28, 30).unwrap();
        state.accept_kma_frame(stamp, &frame, None).await.unwrap();

        let app = build_router(Arc::clone(&state));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        tokio::spawn(async move {
            axum::serve(
                listener,
                app.into_make_service_with_connect_info::<SocketAddr>(),
            )
            .await
            .unwrap();
        });

        let client = reqwest::Client::new();
        // 1. /health
        let health_resp = client
            .get(format!("http://{}/health", addr))
            .send()
            .await
            .unwrap();
        assert_eq!(health_resp.status().as_u16(), 200);
        let health_json: Value = health_resp.json().await.unwrap();
        assert_eq!(health_json["status"], "ok");
        assert_eq!(health_json["stationCount"], 265);
        assert_eq!(health_json["acceptedFrames"], 1);

        // 2. /interknot HTML UI
        let ui_resp = client
            .get(format!("http://{}/interknot", addr))
            .send()
            .await
            .unwrap();
        assert_eq!(ui_resp.status().as_u16(), 200);
        let ui_html = ui_resp.text().await.unwrap();
        assert!(ui_html.contains("INTER-KNOT // 绳网"));

        // 3. /interknot/api/status with Admin Bearer Token
        let status_resp = client
            .get(format!("http://{}/interknot/api/status", addr))
            .header("Authorization", "Bearer test-admin-secret")
            .send()
            .await
            .unwrap();
        assert_eq!(status_resp.status().as_u16(), 200);
        let status_json: Value = status_resp.json().await.unwrap();
        assert_eq!(status_json["isAdmin"], true);

        // 4. WebSocket /kma-station handshake: heartbeat -> initial_stations -> initial -> ping/pong -> query
        let (mut ws, _) =
            tokio_tungstenite::connect_async(format!("ws://{}/kma-station", addr))
                .await
                .unwrap();
        let msg1: Value =
            serde_json::from_str(&ws.next().await.unwrap().unwrap().into_text().unwrap()).unwrap();
        assert_eq!(msg1["type"], "heartbeat");
        let msg2: Value =
            serde_json::from_str(&ws.next().await.unwrap().unwrap().into_text().unwrap()).unwrap();
        assert_eq!(msg2["type"], "initial_stations");
        assert_eq!(msg2["stations"].as_array().unwrap().len(), 265);
        let msg3: Value =
            serde_json::from_str(&ws.next().await.unwrap().unwrap().into_text().unwrap()).unwrap();
        assert_eq!(msg3["type"], "initial");
        assert_eq!(msg3["source"], "kma-station");

        use futures_util::SinkExt;
        ws.send(tokio_tungstenite::tungstenite::Message::Text(
            "ping".to_string(),
        ))
        .await
        .unwrap();
        let pong: Value =
            serde_json::from_str(&ws.next().await.unwrap().unwrap().into_text().unwrap()).unwrap();
        assert_eq!(pong["type"], "pong");
    }
}
