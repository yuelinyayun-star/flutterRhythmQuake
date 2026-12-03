pub mod archive;
pub mod cea;
mod cea_fetch;
mod cea_pr;
pub mod kma;
pub mod jma;
pub mod proxy_monitor;
pub mod sasmex;
pub mod state;

use axum::{
    extract::{
        ws::{CloseFrame, Message, WebSocket, WebSocketUpgrade},
        ConnectInfo, Query, State,
    },
    http::{HeaderMap, StatusCode},
    response::{Html, IntoResponse, Response},
    routing::{get, options, post},
    Json, Router,
};
use chrono::{Duration as ChronoDuration, TimeZone, Utc};
use futures_util::{SinkExt, StreamExt};
use serde::Deserialize;
use serde_json::{json, Value};
use std::borrow::Cow;
use std::collections::BTreeMap;
use std::net::SocketAddr;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;

use crate::kma::{decode_header, decode_raw_levels, decode_stations, fan_compatible_mmi, reject_html_response};
use crate::proxy_monitor::{validate_custom_probe_url, ProxyNodeConfig};
use crate::state::{ClientInfo, GatewayState, RuntimeConfig};

const INTERKNOT_HTML: &str = include_str!("interknot_ui.html");
const APP_ICON_PNG: &[u8] = include_bytes!("app_icon.png");
const INTERKNOT_BG_WEBP: &[u8] = include_bytes!("interknot_bg.webp");
const MAX_INTERKNOT_WS_CLIENTS: usize = 64;
static INTERKNOT_WS_COUNT: AtomicUsize = AtomicUsize::new(0);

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

fn admin_json_resp(status: StatusCode, payload: Value) -> Response {
    (
        status,
        [
            ("Content-Type", "application/json; charset=utf-8"),
            ("Cache-Control", "no-store"),
        ],
        serde_json::to_string(&payload).unwrap_or_else(|_| "{}".to_string()),
    )
        .into_response()
}

async fn handle_cors_preflight() -> Response {
    (
        StatusCode::NO_CONTENT,
        [
            ("Access-Control-Allow-Origin", "*"),
            ("Access-Control-Allow-Methods", "GET, OPTIONS"),
            ("Access-Control-Allow-Headers", "Authorization, Content-Type"),
            ("Access-Control-Max-Age", "600"),
        ],
        "",
    )
        .into_response()
}

async fn send_ws_timeout(socket: &mut WebSocket, msg: Message, secs: u64) -> bool {
    matches!(
        tokio::time::timeout(Duration::from_secs(secs), socket.send(msg)).await,
        Ok(Ok(()))
    )
}

async fn close_ws_with_code(socket: &mut WebSocket, code: u16, reason: &'static str) {
    let frame = CloseFrame {
        code,
        reason: Cow::Borrowed(reason),
    };
    let _ = tokio::time::timeout(Duration::from_secs(2), socket.send(Message::Close(Some(frame)))).await;
    let _ = tokio::time::timeout(Duration::from_secs(1), socket.close()).await;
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
        Err(admin_json_resp(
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
            "ceaEew": "/cea-eew",
            "ceaHealth": "/cea/health",
            "ceaSnapshot": "/cea/snapshot",
            "ceaPr": "/cea-pr",
            "ceaPrHealth": "/cea-pr/health",
            "ceaPrSnapshot": "/cea-pr/snapshot",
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

async fn handle_cea_health<const PR: bool>(
    State(state): State<Arc<GatewayState>>,
    Query(query): Query<TokenQuery>,
    headers: HeaderMap,
) -> Response {
    if let Err(resp) = check_client_auth(&state, &query, &headers) {
        return resp;
    }
    let (payload, healthy) = if PR {
        state.cea_pr.health(&state.config.read().unwrap())
    } else {
        state.cea_health_payload(false)
    };
    json_resp(
        if healthy {
            StatusCode::OK
        } else {
            StatusCode::SERVICE_UNAVAILABLE
        },
        payload,
    )
}

async fn handle_cea_snapshot<const PR: bool>(
    State(state): State<Arc<GatewayState>>,
    Query(query): Query<TokenQuery>,
    headers: HeaderMap,
) -> Response {
    if let Err(resp) = check_client_auth(&state, &query, &headers) {
        return resp;
    }
    json_resp(StatusCode::OK, if PR { state.cea_pr.public_snapshot() } else { state.cea_snapshot_payload() })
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
        let _ = send_ws_timeout(
            &mut socket,
            Message::Text(r#"{"type":"error","message":"连接数超限"}"#.to_string()),
            2,
        )
        .await;
        close_ws_with_code(&mut socket, 1013, "server capacity reached").await;
        return;
    }

    let (client_id, mut kill_rx) = state.register_client("kma-station", remote);
    let mut rx = state.kma_station_tx.subscribe();

    // Send initial sequence: heartbeat -> initial_stations -> initial
    let hb = serde_json::to_string(&state.kma_heartbeat_message()).unwrap_or_default();
    if !send_ws_timeout(&mut socket, Message::Text(hb), 5).await {
        state.unregister_client(client_id);
        return;
    }
    state.increment_client_messages(client_id);

    let has_stations = !state.kma.read().unwrap().stations.is_empty();
    if has_stations {
        let st_msg =
            serde_json::to_string(&state.kma_station_message("initial_stations")).unwrap_or_default();
        if !send_ws_timeout(&mut socket, Message::Text(st_msg), 5).await {
            state.unregister_client(client_id);
            return;
        }
        state.increment_client_messages(client_id);
    }

    let has_data = state.kma.read().unwrap().latest_data.is_some();
    if has_data {
        let data_msg =
            serde_json::to_string(&state.kma_data_message("initial")).unwrap_or_default();
        if !send_ws_timeout(&mut socket, Message::Text(data_msg), 5).await {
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
                        if !send_ws_timeout(&mut socket, Message::Text(text), 5).await {
                            close_ws_with_code(&mut socket, 1013, "slow client").await;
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
                        if !send_ws_timeout(&mut socket, Message::Pong(p), 5).await {
                            break;
                        }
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
                        if !send_ws_timeout(&mut socket, Message::Text(s), 5).await { break; }
                        state.increment_client_messages(client_id);
                    }
                } else if is_query {
                    let latest = state.kma.read().unwrap().latest_data.clone();
                    let qresp = json!({
                        "type": "query_response",
                        "data": latest,
                    });
                    if let Ok(s) = serde_json::to_string(&qresp) {
                        if !send_ws_timeout(&mut socket, Message::Text(s), 5).await { break; }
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
        close_ws_with_code(&mut socket, 1013, "server capacity reached").await;
        return;
    }

    let (client_id, mut kill_rx) = state.register_client("kma-eew", remote);
    let (out_tx, mut out_rx) = mpsc::channel::<Message>(8);
    let mut bcast_rx = state.kma_eew_tx.subscribe();

    let _ = out_tx.try_send(Message::Text(
        serde_json::to_string(&state.kma_heartbeat_message()).unwrap_or_default(),
    ));
    if let Some(mut snap) = state.kma.read().unwrap().latest_pews_event.clone() {
        snap["isSnapshot"] = json!(true);
        if let Ok(s) = serde_json::to_string(&snap) {
            let _ = out_tx.try_send(Message::Text(s));
        }
    }

    let (mut ws_sink, mut ws_stream) = socket.split();
    let state_for_sender = Arc::clone(&state);
    let mut sender_task = tokio::spawn(async move {
        while let Some(msg) = out_rx.recv().await {
            let is_close = matches!(msg, Message::Close(_));
            if tokio::time::timeout(Duration::from_secs(2), ws_sink.send(msg))
                .await
                .is_err()
            {
                let frame = CloseFrame {
                    code: 1013,
                    reason: Cow::Borrowed("slow client"),
                };
                let _ = tokio::time::timeout(
                    Duration::from_secs(1),
                    ws_sink.send(Message::Close(Some(frame))),
                )
                .await;
                break;
            }
            if is_close {
                break;
            }
            state_for_sender.increment_client_messages(client_id);
        }
        let _ = ws_sink.close().await;
    });

    loop {
        tokio::select! {
            _ = &mut sender_task => {
                break;
            }
            _ = kill_rx.recv() => {
                let _ = out_tx.try_send(Message::Close(None));
                break;
            }
            bcast = bcast_rx.recv() => {
                match bcast {
                    Ok(text) => {
                        if out_tx.try_send(Message::Text(text)).is_err() {
                            break; // Slow client queue full
                        }
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                    Err(_) => break,
                }
            }
            incoming = ws_stream.next() => {
                let Some(Ok(msg)) = incoming else { break; };
                let text = match msg {
                    Message::Text(t) => t,
                    Message::Binary(b) => String::from_utf8_lossy(&b).to_string(),
                    Message::Ping(p) => {
                        if out_tx.try_send(Message::Pong(p)).is_err() {
                            break;
                        }
                        continue;
                    }
                    Message::Close(_) => break,
                    _ => continue,
                };
                let trimmed = text.trim();
                let is_ping = trimmed.eq_ignore_ascii_case("ping")
                    || serde_json::from_str::<Value>(trimmed)
                        .ok()
                        .and_then(|v| v.get("type").and_then(|t| t.as_str()).map(|s| s == "ping"))
                        .unwrap_or(false);
                if is_ping {
                    if out_tx.try_send(Message::Text(r#"{"type":"pong"}"#.to_string())).is_err() {
                        break;
                    }
                }
            }
        }
    }

    drop(out_tx);
    sender_task.abort();
    state.unregister_client(client_id);
}

async fn handle_cea_ws<const PR: bool>(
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
        .on_upgrade(move |socket| cea_session::<PR>(socket, state, remote))
}

async fn cea_session<const PR: bool>(mut socket: WebSocket, state: Arc<GatewayState>, remote: String) {
    let (channel, source) = if PR { ("cea-pr", "cea-pr") } else { ("cea-eew", "cea") };
    let max_clients = state.config.read().unwrap().max_clients;
    if state.channel_client_count(channel) >= max_clients {
        let _ = send_ws_timeout(
            &mut socket,
            Message::Text(r#"{"type":"error","message":"连接数超限"}"#.to_string()),
            2,
        )
        .await;
        close_ws_with_code(&mut socket, 1013, "server capacity reached").await;
        return;
    }

    let (client_id, mut kill_rx) = state.register_client(channel, remote);
    let mut rx = if PR { state.cea_pr.tx.subscribe() } else { state.cea_tx.subscribe() };

    let hb = if PR { state.cea_pr.heartbeat() } else { state.cea_heartbeat_message() }.to_string();
    if !send_ws_timeout(&mut socket, Message::Text(hb), 5).await {
        state.unregister_client(client_id);
        return;
    }
    state.increment_client_messages(client_id);

    let snap_ev = if PR { state.cea_pr.latest() } else { state.latest_cea_client_event() };
    if !snap_ev.is_null() {
        let snap_msg = json!({
            "type": "snapshot",
            "source": source,
            "Data": snap_ev,
        });
        if let Ok(s) = serde_json::to_string(&snap_msg) {
            if !send_ws_timeout(&mut socket, Message::Text(s), 5).await {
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
                        if !send_ws_timeout(&mut socket, Message::Text(text), 5).await {
                            close_ws_with_code(&mut socket, 1013, "slow client").await;
                            break;
                        }
                        state.increment_client_messages(client_id);
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                    Err(_) => break,
                }
            }
            incoming = socket.recv() => {
                match incoming {
                    Some(Ok(Message::Ping(p))) => {
                        let _ = send_ws_timeout(&mut socket, Message::Pong(p), 5).await;
                    }
                    Some(Ok(Message::Text(txt))) => {
                        if txt.contains("ping") {
                            let pong = json!({
                                "type": "pong",
                                "source": source,
                                "serverTimeUtc": Utc::now().to_rfc3339(),
                            });
                            if let Ok(s) = serde_json::to_string(&pong) {
                                let _ = send_ws_timeout(&mut socket, Message::Text(s), 5).await;
                            }
                        }
                    }
                    Some(Ok(Message::Close(_))) | None => break,
                    Some(Err(_)) => break,
                    _ => {}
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
        let _ = send_ws_timeout(
            &mut socket,
            Message::Text(r#"{"type":"error","message":"连接数超限"}"#.to_string()),
            2,
        )
        .await;
        close_ws_with_code(&mut socket, 1013, "server capacity reached").await;
        return;
    }

    let (client_id, mut kill_rx) = state.register_client("sasmex-eew", remote);
    let mut rx = state.sasmex_tx.subscribe();

    let hb = serde_json::to_string(&state.sasmex_heartbeat_message("heartbeat")).unwrap_or_default();
    if !send_ws_timeout(&mut socket, Message::Text(hb), 5).await {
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
            if !send_ws_timeout(&mut socket, Message::Text(s), 5).await {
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
                        if !send_ws_timeout(&mut socket, Message::Text(text), 5).await {
                            close_ws_with_code(&mut socket, 1013, "slow client").await;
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
                        if !send_ws_timeout(&mut socket, Message::Pong(p), 5).await {
                            break;
                        }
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
                        if !send_ws_timeout(&mut socket, Message::Text(s), 5).await { break; }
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
                        if !send_ws_timeout(&mut socket, Message::Text(s), 5).await { break; }
                        state.increment_client_messages(client_id);
                    }
                }
            }
        }
    }

    state.unregister_client(client_id);
}

// ============================================================================
// Status & Admin Panel Handlers
// ============================================================================

async fn handle_interknot_ui() -> impl IntoResponse {
    (
        StatusCode::OK,
        [("Cache-Control", "no-store, no-cache, must-revalidate")],
        Html(INTERKNOT_HTML),
    )
}

async fn handle_interknot_ping() -> impl IntoResponse {
    (
        StatusCode::NO_CONTENT,
        [("Cache-Control", "no-store, no-cache, must-revalidate")],
    )
}

async fn handle_interknot_bg() -> impl IntoResponse {
    (
        StatusCode::OK,
        [
            ("Content-Type", "image/webp"),
            ("Cache-Control", "public, max-age=86400"),
        ],
        INTERKNOT_BG_WEBP,
    )
}

async fn handle_interknot_app_icon() -> impl IntoResponse {
    (
        StatusCode::OK,
        [
            ("Content-Type", "image/png"),
            ("Cache-Control", "public, max-age=86400"),
        ],
        APP_ICON_PNG,
    )
}

async fn handle_interknot_ws(
    ws: WebSocketUpgrade,
    State(state): State<Arc<GatewayState>>,
) -> Response {
    let current = INTERKNOT_WS_COUNT.fetch_add(1, Ordering::Relaxed);
    if current >= MAX_INTERKNOT_WS_CLIENTS {
        INTERKNOT_WS_COUNT.fetch_sub(1, Ordering::Relaxed);
        return admin_json_resp(
            StatusCode::TOO_MANY_REQUESTS,
            json!({ "error": "interknot_ws_capacity_reached" }),
        );
    }
    ws.max_message_size(16 * 1024)
        .on_upgrade(move |mut socket| async move {
            let mut rx = state.interknot_tx.subscribe();
            loop {
                tokio::select! {
                    bcast = rx.recv() => {
                        match bcast {
                            Ok(msg) => {
                                if !send_ws_timeout(&mut socket, Message::Text(msg), 5).await {
                                    break;
                                }
                            }
                            Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                            Err(_) => break,
                        }
                    }
                    incoming = socket.next() => {
                        let Some(Ok(msg)) = incoming else { break; };
                        match msg {
                            Message::Ping(p) => {
                                if !send_ws_timeout(&mut socket, Message::Pong(p), 5).await {
                                    break;
                                }
                            }
                            Message::Close(_) => break,
                            _ => {}
                        }
                    }
                }
            }
            INTERKNOT_WS_COUNT.fetch_sub(1, Ordering::Relaxed);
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
        let mut val = io.health(90.0);
        if let Some(obj) = val.as_object_mut() {
            obj.insert("attempts".to_string(), json!(io.attempts));
            obj.insert("frames".to_string(), json!(io.frames));
            obj.insert("business_frames".to_string(), json!(io.business_frames));
            obj.insert("eligible_eew_frames".to_string(), json!(io.eligible_eew_frames));
            obj.insert("new_eew_contents".to_string(), json!(io.new_eew_contents));
            obj.insert("transport_frames".to_string(), json!(io.transport_frames));
            obj.insert("ignored_business_frames".to_string(), json!(io.ignored_business_frames));
            obj.insert("duplicate_eew_frames".to_string(), json!(io.duplicate_eew_frames));
            obj.insert("last_error".to_string(), json!(io.last_error));
            obj.insert("latest_event".to_string(), json!(io.latest_event));
        }
        val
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
        .filter(|post| is_admin || (!post.admin_only && post.channel != "KMA-ANOMALY" && post.channel != "ADMIN"))
        .cloned()
        .map(|mut post| {
            if !is_admin {
                if let Some(pt) = post.public_title.take() {
                    post.title = pt;
                }
                if let Some(ps) = post.public_summary.take() {
                    post.summary = ps;
                }
                post.payload = Value::Null;
            }
            post
        })
        .collect();

    let client_history: Vec<_> = state
        .client_history
        .lock()
        .unwrap()
        .iter()
        .cloned()
        .collect();

    let recent_archives = if is_admin {
        let mut list = state.anomaly_archive.recent_summaries();
        list.extend(state.sasmex_archive.recent_summaries());
        list.extend(state.compare_archive.recent_summaries());
        list.extend(state.cea_archive.recent_summaries());
        list
    } else {
        Vec::new()
    };

    let public_kma_health = if is_admin {
        kma_health
    } else {
        json!({
            "status": kma_health.get("status").cloned().unwrap_or(Value::Null),
            "clockSynced": kma_health.get("clockSynced").cloned().unwrap_or(Value::Null),
            "clockRoundTripMs": kma_health.get("clockRoundTripMs").cloned().unwrap_or(Value::Null),
            "lastFrameAgeSeconds": kma_health.get("lastFrameAgeSeconds").cloned().unwrap_or(Value::Null),
            "stationCount": kma_health.get("stationCount").cloned().unwrap_or(Value::Null),
            "acceptedFrames": kma_health.get("acceptedFrames").cloned().unwrap_or(Value::Null),
            "lastOfficialHttpStatus": kma_health.get("lastOfficialHttpStatus").cloned().unwrap_or(Value::Null),
            "consecutiveFailures": kma_health.get("consecutiveFailures").cloned().unwrap_or(Value::Null),
            "statusSummary": kma_health.get("statusSummary").cloned().unwrap_or(Value::Null),
            "uptimePercent": kma_health.get("uptimePercent").cloned().unwrap_or(Value::Null),
            "history": kma_health.get("history").cloned().unwrap_or(json!([])),
        })
    };

    let public_sasmex_health = if is_admin {
        sasmex_health
    } else {
        json!({
            "status": sasmex_health.get("status").cloned().unwrap_or(Value::Null),
            "healthy": sasmex_health.get("healthy").cloned().unwrap_or(Value::Null),
            "connected": sasmex_health.get("connected").cloned().unwrap_or(Value::Null),
            "latencyMs": sasmex_health.get("latencyMs").cloned().unwrap_or(Value::Null),
            "lastPollAgeSeconds": sasmex_health.get("lastPollAgeSeconds").cloned().unwrap_or(Value::Null),
            "httpStatus": sasmex_health.get("httpStatus").cloned().unwrap_or(Value::Null),
            "retryDelaySeconds": sasmex_health.get("retryDelaySeconds").cloned().unwrap_or(Value::Null),
            "nextAttemptAtUtc": sasmex_health.get("nextAttemptAtUtc").cloned().unwrap_or(Value::Null),
            "consecutiveFailures": sasmex_health.get("consecutiveFailures").cloned().unwrap_or(Value::Null),
            "statusSummary": sasmex_health.get("statusSummary").cloned().unwrap_or(Value::Null),
            "uptimePercent": sasmex_health.get("uptimePercent").cloned().unwrap_or(Value::Null),
            "history": sasmex_health.get("history").cloned().unwrap_or(json!([])),
        })
    };

    let api_latest_payloads = {
        let (kma_station_push, kma_eew_push) = {
            let kma = state.kma.read().unwrap();
            let station_msg = if kma.latest_data.is_some() {
                json!({
                    "type": "update",
                    "source": "kma-station",
                    "Data": kma.latest_data,
                    "md5": kma.latest_md5,
                })
            } else {
                Value::Null
            };
            (station_msg, kma.latest_pews_event.clone().unwrap_or(Value::Null))
        };

        let active_sasmex = state.latest_sasmex_client_event();
        let sasmex_ev = if !active_sasmex.is_null() {
            Some(active_sasmex)
        } else {
            let primary = state.config.read().unwrap().sasno_primary_source.clone();
            if primary == "firestore" {
                state.sasno_fs.read().unwrap().latest_event.clone()
            } else {
                state.sidesis_io.read().unwrap().latest_event.clone()
            }
        };
        let sasmex_push = match sasmex_ev {
            Some(ev) if !ev.is_null() => json!({
                "type": "update",
                "source": "sasmex",
                "Data": ev,
            }),
            _ => Value::Null,
        };

        let cea_ev = state.latest_cea_client_event();
        json!({
            "kmaStation": kma_station_push,
            "kmaEew": kma_eew_push,
            "sasmexEew": sasmex_push,
            "ceaEew": cea_ev,
            "ceaPr": state.cea_pr.latest(),
            "jma": state.jma.latest_payloads(),
        })
    };

    let runtime_cfg = if is_admin {
        let mut cfg = state.config.read().unwrap().clone();
        cfg.admin_token = "***REDACTED***".to_string();
        json!(cfg)
    } else {
        Value::Null
    };

    admin_json_resp(
        StatusCode::OK,
        json!({
            "startedAtUtc": state.started_at.to_rfc3339(),
            "uptimeSeconds": state.cumulative_uptime_seconds(),
            "processUptimeSeconds": state.started_instant.elapsed().as_secs(),
            "isAdmin": is_admin,
            "uiTheme": state.config.read().unwrap().ui_theme.clone(),
            "kmaHealth": public_kma_health,
            "kmaMd5": if is_admin { json!(kma_md5) } else { Value::Null },
            "kmaDiagnostics": if is_admin { kma_diag } else { Value::Null },
            "sasmexHealth": public_sasmex_health,
            "ceaHealth": state.cea_health_payload(is_admin).0,
            "ceaPrHealth": state.cea_pr.health(&state.config.read().unwrap()).0,
            "jmaHealth": if is_admin { state.jma.health() } else { state.jma.health_public() },
            "sidesisIo": if is_admin { io_stat } else { Value::Null },
            "sasnoFirestore": if is_admin { fs_stat } else { Value::Null },
            "compareArchive": if is_admin { state.compare_archive.status() } else { Value::Null },
            "proxyMatrix": state.proxy_monitor.summary_json(is_admin),
            "apiLatestPayloads": api_latest_payloads,
            "upstreamRecentPushes": if is_admin {
                json!({
                    "dmdss": state.jma.recent_upstream_pushes(),
                    "sasnoFs": state.sasno_fs.read().unwrap().recent_upstream_pushes.iter().cloned().collect::<Vec<Value>>(),
                    "sidesisIo": state.sidesis_io.read().unwrap().recent_upstream_pushes.iter().cloned().collect::<Vec<Value>>(),
                    "sasmexCap": state.sasmex_cap.read().unwrap().recent_upstream_pushes.iter().cloned().collect::<Vec<Value>>(),
                    "ceaCdn": state.cea.read().unwrap().cdn.recent_upstream_pushes.iter().cloned().collect::<Vec<Value>>(),
                    "ceaYjfw": state.cea.read().unwrap().yjfw.recent_upstream_pushes.iter().cloned().collect::<Vec<Value>>(),
                    "ceaPr": state.cea_pr.pushes(),
                })
            } else {
                Value::Null
            },
            "totalClients": client_list.len(),
            "clientHistory": client_history,
            "channelCounts": channel_counts,
            "clients": if is_admin { json!(client_list) } else { json!([]) },
            "commissionFeed": feed,
            "recentArchives": recent_archives,
            "runtimeConfig": runtime_cfg,
        }),
    )
}

#[derive(Deserialize)]
struct AdminLoginPayload {
    username: String,
    password: String,
}

async fn handle_admin_login(
    State(state): State<Arc<GatewayState>>,
    Json(body): Json<AdminLoginPayload>,
) -> Response {
    if let Some(token) = state.verify_admin_credentials(&body.username, &body.password) {
        admin_json_resp(
            StatusCode::OK,
            json!({
                "status": "ok",
                "username": body.username.trim(),
                "token": token,
            }),
        )
    } else {
        admin_json_resp(
            StatusCode::UNAUTHORIZED,
            json!({ "error": "invalid_credentials" }),
        )
    }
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
    ui_theme: Option<String>,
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
        if let Some(ref v) = body.ui_theme {
            if v == "zzz" || v == "glass" {
                cfg.ui_theme = v.clone();
            }
        }
    }
    state.save_persistent_state();
    state.config_notify.notify_waiters();
    state.push_commission(
        "ADMIN",
        "INFO",
        "[管理台] 运行参数已动态热更新",
        "新的数据源与轮询策略已立即生效，无需重启服务进程。",
        json!({ "updatedAt": Utc::now().to_rfc3339() }),
    );
    admin_json_resp(StatusCode::OK, json!({ "status": "ok" }))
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
                "[管理台] KMA-ST 远端时钟已强制重校",
                "已从韩国气象厅官方 HTTP 响应头重新锚定单调时钟。",
                json!({ "status": "synced" }),
            );
            admin_json_resp(StatusCode::OK, json!({ "status": "ok" }))
        }
        Err(err) => admin_json_resp(StatusCode::BAD_GATEWAY, json!({ "error": err })),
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
    admin_json_resp(StatusCode::OK, json!({ "status": "ok" }))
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
    if ok {
        state.save_persistent_state();
    }
    admin_json_resp(
        StatusCode::OK,
        json!({ "status": if ok { "ok" } else { "not_found" } }),
    )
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
    if body.id.trim().is_empty()
        || body.id.len() > 64
        || !body
            .id
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'))
    {
        return admin_json_resp(
            StatusCode::BAD_REQUEST,
            json!({ "error": "invalid node id (allowed: 1..64 ASCII alphanumeric, -, _, .)" }),
        );
    }
    if body.name.trim().is_empty() || body.name.len() > 128 {
        return admin_json_resp(
            StatusCode::BAD_REQUEST,
            json!({ "error": "invalid node name" }),
        );
    }
    if body.kind != "api" && body.kind != "relay_source" {
        return admin_json_resp(
            StatusCode::BAD_REQUEST,
            json!({ "error": "invalid node kind (allowed: api, relay_source)" }),
        );
    }
    if let Err(err) = validate_custom_probe_url(&body.probe_url) {
        return admin_json_resp(StatusCode::BAD_REQUEST, json!({ "error": err }));
    }
    if let Err(err) = state.proxy_monitor.upsert_custom_node(body.clone()) {
        return admin_json_resp(StatusCode::BAD_REQUEST, json!({ "error": err }));
    }
    state.push_commission(
        "ADMIN",
        "INFO",
        format!("[节点扩展] 新增上游监测节点: {}", body.name),
        format!("路由: {} -> {}", body.route, body.upstream_url),
        json!(body),
    );
    let monitor = state.proxy_monitor.clone();
    tokio::spawn(async move {
        monitor.probe_all_once().await;
    });
    admin_json_resp(StatusCode::OK, json!({ "status": "ok" }))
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
    admin_json_resp(StatusCode::OK, json!({ "status": "ok", "kicked": kicked }))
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
        "SYSTEM",
        "INFO",
        body.title
            .unwrap_or_else(|| "[巡检] 系统巡检信号".to_string()),
        body.summary
            .unwrap_or_else(|| "各节点通讯正常。".to_string()),
        json!({ "manual": true, "timestamp": Utc::now().to_rfc3339() }),
    );
    admin_json_resp(StatusCode::OK, json!({ "status": "ok" }))
}

// ============================================================================
// CLI --check-once & App Builder
// ============================================================================

pub fn build_router(state: Arc<GatewayState>) -> Router {
    Router::new()
        .route("/", get(handle_root).options(handle_cors_preflight))
        .route("/health", get(handle_health).options(handle_cors_preflight))
        .route("/health/", get(handle_health).options(handle_cors_preflight))
        .route(
            "/snapshot",
            get(handle_snapshot).options(handle_cors_preflight),
        )
        .route(
            "/snapshot/",
            get(handle_snapshot).options(handle_cors_preflight),
        )
        .route(
            "/sasmex/health",
            get(handle_sasmex_health).options(handle_cors_preflight),
        )
        .route(
            "/sasmex/health/",
            get(handle_sasmex_health).options(handle_cors_preflight),
        )
        .route(
            "/sasmex/snapshot",
            get(handle_sasmex_snapshot).options(handle_cors_preflight),
        )
        .route(
            "/sasmex/snapshot/",
            get(handle_sasmex_snapshot).options(handle_cors_preflight),
        )
        .route("/kma-station", get(handle_kma_station_ws))
        .route("/kma-station/", get(handle_kma_station_ws))
        .route("/ws", get(handle_kma_station_ws))
        .route("/ws/", get(handle_kma_station_ws))
        .route("/kma-eew", get(handle_kma_eew_ws))
        .route("/kma-eew/", get(handle_kma_eew_ws))
        .route("/sasmex-eew", get(handle_sasmex_ws))
        .route("/sasmex-eew/", get(handle_sasmex_ws))
        .route("/cea-eew", get(handle_cea_ws::<false>))
        .route("/cea-eew/", get(handle_cea_ws::<false>))
        .route("/cea/health", get(handle_cea_health::<false>).options(handle_cors_preflight))
        .route("/cea/health/", get(handle_cea_health::<false>).options(handle_cors_preflight))
        .route("/cea/snapshot", get(handle_cea_snapshot::<false>).options(handle_cors_preflight))
        .route("/cea/snapshot/", get(handle_cea_snapshot::<false>).options(handle_cors_preflight))
        .route("/cea-pr", get(handle_cea_ws::<true>))
        .route("/cea-pr/", get(handle_cea_ws::<true>))
        .route("/cea-pr/health", get(handle_cea_health::<true>).options(handle_cors_preflight))
        .route("/cea-pr/health/", get(handle_cea_health::<true>).options(handle_cors_preflight))
        .route("/cea-pr/snapshot", get(handle_cea_snapshot::<true>).options(handle_cors_preflight))
        .route("/cea-pr/snapshot/", get(handle_cea_snapshot::<true>).options(handle_cors_preflight))
        .route("/jma-eew", get(jma::eew_ws))
        .route("/jma-information", get(jma::information_ws))
        .route("/jma-tsunami", get(jma::tsunami_ws))
        .route("/jma-advisory", get(jma::advisory_ws))
        .route("/jma/health", get(jma::health).options(handle_cors_preflight))
        .route("/interknot", get(handle_interknot_ui))
        .route("/interknot/", get(handle_interknot_ui))
        .route("/interknot/admin", get(handle_interknot_ui))
        .route("/interknot/app-icon.png", get(handle_interknot_app_icon))
        .route("/interknot/bg.webp", get(handle_interknot_bg))
        .route("/favicon.ico", get(handle_interknot_app_icon))
        .route("/interknot/ping", get(handle_interknot_ping))
        .route("/status", get(handle_interknot_ui))
        .route("/admin", get(handle_interknot_ui))
        .route("/interknot/ws", get(handle_interknot_ws))
        .route("/interknot/api/status", get(handle_interknot_status))
        .route("/interknot/api/admin/login", post(handle_admin_login))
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
        .fallback(options(handle_cors_preflight))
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
    let mut cfg = RuntimeConfig::from_env();

    if args.iter().any(|a| a == "--check-once") {
        match run_check_once(cfg).await {
            Ok(()) => std::process::exit(0),
            Err(err) => {
                eprintln!("check-once failed: {}", err);
                std::process::exit(1);
            }
        }
    }

    if cfg.admin_token.is_empty() {
        let generated = format!(
            "{}{}",
            uuid::Uuid::new_v4().simple(),
            uuid::Uuid::new_v4().simple()
        );
        tracing::warn!(
            "RQ_ADMIN_TOKEN is not set; generated ephemeral admin token for this run: {}",
            generated
        );
        tracing::info!(
            "Set RQ_ADMIN_TOKEN in /etc/rhythmquake/kma-pews-relay.env to use a fixed admin token"
        );
        cfg.admin_token = generated;
    }

    let bind_addr = format!("{}:{}", cfg.host, cfg.port);
    let state = GatewayState::new(cfg);
    state.spawn_all_loops();

    let state_for_shutdown = Arc::clone(&state);
    let app = build_router(state);
    let listener = tokio::net::TcpListener::bind(&bind_addr)
        .await
        .expect("Failed to bind TCP listener");
    tracing::info!(
        "RhythmQuake Inter-Knot Rust Gateway listening on http://{}",
        bind_addr
    );

    let shutdown_signal = async move {
        let ctrl_c = async {
            let _ = tokio::signal::ctrl_c().await;
        };
        #[cfg(unix)]
        let terminate = async {
            if let Ok(mut sig) = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()) {
                sig.recv().await;
            }
        };
        #[cfg(not(unix))]
        let terminate = std::future::pending::<()>();
        tokio::select! {
            _ = ctrl_c => {},
            _ = terminate => {},
        }
        tracing::info!("Shutdown signal received, saving probe history...");
        state_for_shutdown.save_probe_history();
    };

    axum::serve(
        listener,
        app.into_make_service_with_connect_info::<SocketAddr>(),
    )
    .with_graceful_shutdown(shutdown_signal)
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
        assert!(ui_html.contains("PROXY NETWORK // RHYTHMQUAKE"));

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

        // 5. CORS OPTIONS preflight returns 204
        let opt_resp = client
            .request(reqwest::Method::OPTIONS, format!("http://{}/health", addr))
            .header("Access-Control-Request-Method", "GET")
            .send()
            .await
            .unwrap();
        assert_eq!(opt_resp.status().as_u16(), 204);

        // 6. Anonymous /interknot/api/status hides relay_source nodes & internal sources, only shows API nodes & redacted feed
        let anon_status: Value = client
            .get(format!("http://{}/interknot/api/status", addr))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(anon_status["isAdmin"], false);
        let anon_nodes = anon_status["proxyMatrix"]["nodes"].as_array().unwrap();
        assert!(!anon_nodes.is_empty());
        assert!(anon_nodes.iter().all(|n| n["config"]["kind"] == "api"));
        assert_eq!(anon_nodes[0]["config"]["probe_url"], "***REDACTED***");
        assert_eq!(anon_nodes[0]["config"]["upstream_url"], "***REDACTED***");
        assert!(anon_status["sidesisIo"].is_null());
        assert!(anon_status["sasnoFirestore"].is_null());
        assert!(anon_status["proxyMatrix"]["sourceSummary"].is_null());
        assert!(anon_status["commissionFeed"][0]["payload"].is_null());
        assert!(!anon_status["clientHistory"].as_array().unwrap().is_empty());
        for field in ["sasmexHealth", "commissionFeed", "proxyMatrix"] {
            let s = serde_json::to_string(&anon_status[field]).unwrap().to_lowercase();
            assert!(!s.contains("firestore"), "guest {} leaked firestore: {}", field, s);
            assert!(!s.contains("sasno"), "guest {} leaked sasno: {}", field, s);
            assert!(!s.contains("sidesis"), "guest {} leaked sidesis: {}", field, s);
            assert!(!s.contains("palert"), "guest {} leaked palert: {}", field, s);
        }

        // 7. Admin proxy-add blocks loopback/private SSRF URLs
        let ssrf_resp = client
            .post(format!("http://{}/interknot/api/admin/proxy-add", addr))
            .header("Authorization", "Bearer test-admin-secret")
            .json(&json!({
                "id": "bad-local",
                "name": "Local Probe",
                "route": "/api/bad",
                "upstream_url": "http://127.0.0.1:1900",
                "probe_url": "http://127.0.0.1:1900/webdav",
                "category": "TEST",
                "enabled": true,
                "method": "GET"
            }))
            .send()
            .await
            .unwrap();
        assert_eq!(ssrf_resp.status().as_u16(), 400);
    }

    #[test]
    fn regression_fixes_zip_auth_and_parsers() {
        // 1. Empty admin_token must deny admin auth
        let mut cfg = RuntimeConfig::from_env();
        cfg.admin_token = "".to_string();
        let state = GatewayState::new(cfg);
        assert!(!state.is_admin_authorized(None, None));
        assert!(!state.is_admin_authorized(Some(""), Some("Bearer ")));

        // 2. ZIP DOS date must be valid (non-zero month and day)
        let zip_bytes = crate::archive::build_zip_bytes(&[("report.json", br#"{"ok":true}"#)]).unwrap();
        let dos_date = u16::from_le_bytes([zip_bytes[12], zip_bytes[13]]);
        let month = (dos_date >> 5) & 0x0F;
        let day = dos_date & 0x1F;
        assert!((1..=12).contains(&month));
        assert!((1..=31).contains(&day));

        // 3. SASNO null alias fallback & string float unix timestamp
        let doc = json!({
            "SASNOEVENTDATA": null,
            "sasnoeventdata": {
                "unix": "1791259786.0",
                "epicenter": null,
                "epicentro": { "latitude": null, "lat": 16.5, "longitude": null, "lng": -98.2 },
                "region": "Guerrero",
                "intensity": null,
                "intensidad": "Leve"
            }
        });
        let parsed = parse_sasno_event(&doc).unwrap();
        assert_eq!(parsed["epochMs"], 1791259786000i64);
        assert_eq!(parsed["lat"], 16.5);
        assert_eq!(parsed["lng"], -98.2);
        assert_eq!(parsed["intensidad"], "Leve");

        // 4. Reject out-of-range unix timestamp
        let bad_doc = json!({ "unix": 1e30 });
        assert!(parse_sasno_event(&bad_doc).is_err());

        // 5. Sidesis naive ISO timestamp with fractional seconds
        let frame = r#"42["new_message",{"identifier":"CAP-MS","updated":"2026-10-07T14:00:00.250"}]"#;
        let (name, payload) = parse_socket_io_frame(frame).unwrap();
        let ev = parse_sidesis_message(&name, &payload).unwrap();
        assert_eq!(ev["epochMs"], 1791381600250i64);

        // 6. CAP circle with spaces around comma
        let cap_xml = r#"<alert><info><area><circle>18.27, -101.89 70.0</circle></area></info></alert>"#;
        let cap = parse_cap_xml(cap_xml).unwrap();
        assert_eq!(cap["areas"][0]["circles"][0]["data"]["latitude"], 18.27);
        assert_eq!(cap["areas"][0]["circles"][0]["data"]["longitude"], -101.89);
        assert_eq!(cap["areas"][0]["circles"][0]["data"]["radiusKm"], 70.0);

        // 7. SSRF probe URL validation
        assert!(validate_custom_probe_url("https://www.jma.go.jp/bosai/").is_ok());
        assert!(validate_custom_probe_url("http://127.0.0.1:8787/health").is_err());
        assert!(validate_custom_probe_url("http://169.254.169.254/latest/meta-data/").is_err());
        assert!(validate_custom_probe_url("http://localhost:8080/").is_err());
        assert!(validate_custom_probe_url("file:///etc/passwd").is_err());
    }

    #[test]
    fn firestore_webchannel_parser_and_health_history_work() {
        use crate::proxy_monitor::{
            compute_uptime_percent, push_health_sample, sanitize_public_error, HealthSample,
        };
        use crate::sasmex::{is_quota_exhausted_code, WebChannelEvent, WebChannelFrameParser};
        use std::collections::VecDeque;

        // 1. Handshake frame parsing
        let mut p = WebChannelFrameParser::new();
        let init_frame = b"51\n[[0,[\"c\",\"HZrcDkWbq5Lg-aIJd1a-ew\",\"\",8,15,30000]]]\n";
        let evs = p.push_bytes(init_frame).unwrap();
        assert_eq!(
            evs,
            vec![WebChannelEvent::SessionInit {
                sid: "HZrcDkWbq5Lg-aIJd1a-ew".to_string(),
                keepalive_ms: Some(30000),
            }]
        );

        // 2. Real SASNO fixture wrapped in WebChannel documentChange, split across chunks including UTF-8
        let fs_20261008 = std::fs::read_to_string(
            Path::new("../kma_pews_relay/test_fixtures/sasmex_firestore_20261008.original.json"),
        )
        .unwrap();
        let raw_doc: Value = serde_json::from_str(&fs_20261008).unwrap();
        let envelope = json!([
            [1, [{"targetChange": {"targetChangeType": "ADD", "targetIds": [2]}}]],
            [2, [{"documentChange": {"document": raw_doc}}]],
            [3, [{"targetChange": {"targetChangeType": "CURRENT"}}]],
            [4, ["noop"]]
        ]);
        let body = serde_json::to_string(&envelope).unwrap();
        let utf16_len: usize = body.chars().map(|c| c.len_utf16()).sum();
        let framed = format!("{}\n{}\n", utf16_len, body);
        let bytes = framed.as_bytes();

        let mut stream_parser = WebChannelFrameParser::new();
        let mut collected = Vec::new();
        // Feed 17 bytes at a time to stress-test multi-byte UTF-8 and partial length boundaries
        for chunk in bytes.chunks(17) {
            collected.extend(stream_parser.push_bytes(chunk).unwrap());
        }
        assert_eq!(stream_parser.last_aid, 4);
        assert!(collected.iter().any(|e| matches!(e, WebChannelEvent::TargetAdded)));
        assert!(collected.iter().any(|e| matches!(e, WebChannelEvent::TargetCurrent)));
        assert!(collected.iter().any(|e| matches!(e, WebChannelEvent::Noop)));
        let doc_ev = collected
            .iter()
            .find_map(|e| match e {
                WebChannelEvent::DocumentChange { raw_document } => Some(raw_document),
                _ => None,
            })
            .expect("expected DocumentChange");
        let parsed_doc = parse_firestore_document(doc_ev).unwrap();
        let parsed_ev = parse_sasno_event(&parsed_doc).unwrap();
        assert_eq!(parsed_ev["source"], "sasmex");

        // 3. Quota exhausted (gRPC code 8 / 429) detection
        let err_env = json!([[5, [{"targetChange": {"targetChangeType": "REMOVE", "cause": {"code": 8, "message": "Quota exceeded."}}}]]]);
        let err_body = serde_json::to_string(&err_env).unwrap();
        let err_framed = format!("{}\n{}\n", err_body.chars().map(|c| c.len_utf16()).sum::<usize>(), err_body);
        let err_evs = stream_parser.push_bytes(err_framed.as_bytes()).unwrap();
        match &err_evs[0] {
            WebChannelEvent::TargetRemoved { code, message } => {
                assert!(is_quota_exhausted_code(*code, None, message.as_deref()));
            }
            other => panic!("expected TargetRemoved, got {:?}", other),
        }

        // 4. Rolling health history & sanitized public error
        let mut hist: VecDeque<HealthSample> = VecDeque::new();
        push_health_sample(&mut hist, "ok", Some(50.0), Some(200), None);
        push_health_sample(&mut hist, "ok", Some(60.0), Some(200), None);
        push_health_sample(&mut hist, "degraded", Some(120.0), Some(429), Some("HTTP 429".into()));
        push_health_sample(&mut hist, "ok", Some(45.0), Some(200), None);
        assert_eq!(compute_uptime_percent(&hist), Some(75.0));

        let sanitized = sanitize_public_error(Some(429), Some("GET https://internal/secret failed"), Some(60.0)).unwrap();
        assert!(sanitized.contains("429"));
        assert!(!sanitized.contains("internal/secret"));
    }

    #[test]
    fn gateway_and_jma_state_persist_and_commission_feed_capped_at_10() {
        let dir = std::env::temp_dir().join(format!(
            "rq_persist_test_{}",
            uuid::Uuid::new_v4()
        ));
        std::fs::create_dir_all(&dir).unwrap();

        let state1 = GatewayState::new(RuntimeConfig::from_env());
        for i in 1..=15 {
            state1.push_commission(
                "SYSTEM",
                "INFO",
                format!("Post #{}", i),
                format!("Summary #{}", i),
                json!({ "idx": i }),
            );
        }
        assert_eq!(state1.commission_feed.lock().unwrap().len(), 10);
        state1.kma.write().unwrap().latest_pews_event = Some(json!({ "type": "pews_binary", "event": "KMA1" }));
        state1.sasno_fs.write().unwrap().latest_event = Some(json!({ "eventId": "SASNO1" }));
        state1.jma.restore_persisted_state(crate::jma::PersistedJmaState {
            information: Some(json!({ "type": "earthquake", "eventId": "JMA1" })),
            received: 7,
            published: 5,
            seen_order: vec!["k1".to_string(), "k2".to_string()],
            ..Default::default()
        });
        state1.save_persistent_state_to_dir(&dir);
        state1.jma.save_persisted_state_to_dir(&dir);

        let state2 = GatewayState::new(RuntimeConfig::from_env());
        state2.restore_persistent_state_from_dir(&dir);
        assert_eq!(state2.commission_feed.lock().unwrap().len(), 10);
        assert_eq!(state2.commission_feed.lock().unwrap()[0].title, "Post #15");
        assert_eq!(
            state2.kma.read().unwrap().latest_pews_event.as_ref().unwrap()["event"],
            "KMA1"
        );
        assert_eq!(
            state2.sasno_fs.read().unwrap().latest_event.as_ref().unwrap()["eventId"],
            "SASNO1"
        );
        assert_eq!(state2.jma.latest_payloads()["information"]["eventId"], "JMA1");
        assert_eq!(state2.jma.health()["published"], 5);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn admin_username_password_login_works() {
        let mut cfg = RuntimeConfig::from_env();
        cfg.admin_token = "tok-secret-123".to_string();
        cfg.admin_username = "rhythmquake-admin".to_string();
        cfg.admin_password = "pw-secret-456".to_string();
        let state = GatewayState::new(cfg);

        assert_eq!(
            state.verify_admin_credentials("rhythmquake-admin", "pw-secret-456"),
            Some("tok-secret-123".to_string())
        );
        assert_eq!(
            state.verify_admin_credentials("admin", "pw-secret-456"),
            None
        );
        assert_eq!(
            state.verify_admin_credentials("rhythmquake-admin", "wrong"),
            None
        );
    }
}
