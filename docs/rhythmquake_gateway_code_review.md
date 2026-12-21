# RhythmQuake Rust 高性能网关 (`rhythmquake_gateway`) 代码审查说明书 (For GPT Code Review)

- **Git 提交哈希**：`84b85a3` (`main` 分支)
- **工程目录**：`server/rhythmquake_gateway/`
- **重构目标**：用 Rust (`Axum 0.7` + `Tokio 1.x`) 重写并统一原有的两个 Python 异步服务（`server/kma_pews_relay/kma_pews_relay.py` 与 `server/kma_pews_relay/sasmex_dual_monitor.py`），解决 Python 单事件循环高并发/慢客户端导致的 `1011 keepalive ping timeout` 断线问题，消除两个进程重复轮询同一个 SASNO Firestore 文档引发的 `HTTP 429` 配额耗尽问题，并提供绝区零绳网（Inter-Knot）风格的状态监控与动态热管理面板（`/interknot`）。

---

## 一、 改动文件清单与逐模块位置对照

本次改动**仅新增** `server/rhythmquake_gateway/` 目录下的 12 个文件，未修改任何现有 Dart/Flutter 客户端或旧 Python 脚本文件。

| 新增文件路径 | 行数 | 对应旧 Python 文件及位置 | 核心职责说明 |
| :--- | ---: | :--- | :--- |
| `server/rhythmquake_gateway/Cargo.toml` | 31 | `requirements.txt` (`aiohttp`, `websockets`) | 依赖声明：`tokio`, `axum`, `reqwest (rustls)`, `tokio-tungstenite`, `roxmltree`, `flate2`, `crc32fast`, `sha2`, `md-5`, `chrono` 等，纯 Rust 零 C 动态库依赖。 |
| `server/rhythmquake_gateway/src/kma.rs` | 337 | `kma_pews_relay.py` L134-307 (`KmaServerClock`, `decode_header`, `decode_stations`, `decode_raw_levels`, `fan_compatible_mmi`, `reject_html_response`) | KMA PEWS 二进制协议解析、ST 响应头单调时钟同步、20-bit 测站坐标解码、4-bit 震度映射、HTML/WAF/验证码拦截、FAN 兼容规范化 MD5 计算。 |
| `server/rhythmquake_gateway/src/sasmex.rs` | 1002 | `sasno_realtime.py` L21-210 + `sidesis_realtime.py` L21-207 + `sasmex_relay.py` L20-284 | SASNO Firestore REST 文档解包与震度映射、Sidesis Engine.IO v4 `new_message` 解析、SASMEX CAP XML 及正式警报列表解析、JSON 递归排序 SHA-256 指纹计算。 |
| `server/rhythmquake_gateway/src/archive.rs` | 344 | `anomaly_archive.py` L1-144 + `sasmex_archive.py` L1-164 | 离线后台线程 (`spawn_blocking`) 有界队列 (`mpsc::channel(16)`) ZIP 归档器，内置纯 Rust ZIP (Deflate Level 3) 封装、原子写盘 (`.tmp` -> `rename`)、64 MiB 目录配额检查。 |
| `server/rhythmquake_gateway/src/proxy_monitor.rs` | 314 | 新增模块（对应 `/etc/nginx/conf.d/rhythmquake-eew.conf` 中的 11 个反代源） | 对 Nginx 反向代理的 11 个地震/气象/鉴权上游源进行定时并发健康与延迟探测，并支持运行时动态启停与新增自定义震源节点。 |
| `server/rhythmquake_gateway/src/state.rs` | 2309 | `kma_pews_relay.py` L309-1290 (`KmaRelay`) + `sasmex_dual_monitor.py` L62-311 (`DualMonitor`) | 全局状态机 `GatewayState`、KMA 轮询协程、SASNO Firestore 统一轮询协程（同时服务主推送与双连接对照归档）、Sidesis Socket.IO 监听协程、SASMEX CAP 轮询协程、WebSocket 心跳广播协程。 |
| `server/rhythmquake_gateway/src/main.rs` | 1232 | `kma_pews_relay.py` L442-751 (`process_request`, `handle_websocket`) + `test_*.py` | Axum HTTP/WebSocket 路由处理器、客户端鉴权与管理员鉴权、背压控制、`--check-once` 命令行自检、以及 6 项基于真实抓包样本的单元测试与端到端集成测试。 |
| `server/rhythmquake_gateway/src/interknot_ui.html` | 1353 | 新增模块（挂载在 `/interknot`） | 绝区零绳网（Inter-Knot）风格单页状态面板与「哲/铃（Phaethon）主控台」管理面板。 |
| `server/rhythmquake_gateway/rhythmquake-gateway.service` | 38 | `kma-pews-relay.service` + `anomalies.conf` + `sasmex.conf` + `sasno-primary.conf` + `sasmex-dual-monitor.service` | 统一后的 `systemd` 服务单元配置。 |

---

## 二、 原行为 vs 新行为详细技术对比（供审查重点核对）

### 1. KMA PEWS 二进制解码与时钟同步 (`src/kma.rs` vs `kma_pews_relay.py`)

- **时钟源 (`KmaServerClock`, `src/kma.rs` L117-187)**：
  - **原行为**：仅从韩国气象厅 HTTP 响应头 `ST`（Unix 秒浮点数，校验范围 `1_500_000_000 < server_epoch < 4_000_000_000`）提取服务端时间，结合本机 `time.monotonic()` 与请求往返时间中点 (`started + round_trip / 2`) 锚定单调时钟。
  - **新行为**：完全保留该算法，使用 Rust `std::time::Instant` 计算 `midpoint` 并锚定 `server_epoch_at_sync`，不依赖服务器本地 NTP 或 FAN 时间。
- **帧头解码 (`decode_header`, `src/kma.rs` L189-209)**：
  - **原行为**：取前 4 字节大端 `u32`，bit 31 为 `station_table_changed`，bits 29..30 为 `phase_bits`（映射 `{0b00: 1, 0b10: 2, 0b11: 3, 0b01: 4}`），低 26 位拼接 `"20{event_suffix}"` 作为 `event_id`。
  - **新行为**：逐位完全一致。
- **20-bit 测站坐标表解码 (`decode_stations`, `src/kma.rs` L219-263)**：
  - **原行为**：按大端比特流每 20 bits 切分一个测站（前 10 bits 为 `lat_raw`，后 10 bits 为 `lon_raw`），忽略末尾不足 20 bits 的 padding；`latitude = 30 + lat_raw / 100`；当 `(lat_raw, lon_raw)` 为 `(748, 89)` 或 `(751, 81)`（郁陵岛/独岛）时 `longitude_base = 130`，否则为 `120`，`longitude = longitude_base + lon_raw / 100`；校验范围 `30 <= lat <= 40` 且 `120 <= lon <= 132`，越界抛出 `DecodeError` 并附带已解码的 `partial.stations` 与 `invalidCoordinate`。
  - **新行为**：逐位完全一致，异常时返回 `KmaParseError::Decode { message, partial }`，保留已解析部分进入异常归档包。
- **4-bit 震度等级与 FAN 兼容转换 (`decode_raw_levels` & `fan_compatible_mmi`, `src/kma.rs` L265-298)**：
  - **原行为**：从第 4 字节起按高低 nibble (`byte >> 4`, `byte & 0x0F`) 提取前 `station_count` 个原始值；映射关系为 `0 -> -3`, `1 -> -2`, `12..=15 -> raw - 13 (-1..=2)`, `2..=11 -> raw`。
  - **新行为**：完全一致。
- **规范化 MD5 (`canonical_data_md5`, `src/kma.rs` L300-316)**：
  - **原行为**：Python `json.dumps({"timestamp": timestamp_kst, "mmi": mmi}, ensure_ascii=False, sort_keys=True, separators=(",", ":"))` 的 MD5，即 `{"mmi":[...],"timestamp":"YYYY-MM-DD HH:MM:SS"}`。
  - **新行为**：按相同键序与无空格分隔符构造字节流并计算 MD5。

---

### 2. KMA 预警二进制透传 (`/kma-eew`, `src/state.rs` L762-847 & `src/main.rs` L279-358)

- **原行为**：
  - 当 `header.phase in (2, 3)` 且 `len(frame) >= 80` 时，构造 `{"type": "pews_binary", "frameEpochMs": ..., "originalBase64": ..., "isSnapshot": false}`。
  - 去重键为 `(header.phase, frame[-75:])`；新帧始终更新 `_latest_pews_event` 快照，但只有去重键变化时才向在线 `/kma-eew` 客户端广播。
  - 当 `(header.event_id, header.phase)` 变化时，后台异步请求 `data/{event_id}.{le|li}`（`phase == 2` 为 `le`，`phase == 3` 为 `li`，大小上限 256 KiB，最多重试 3 次），获取成功后将 Base64 写入 `detailOriginalBase64` 并再次推送更新。
  - 每个 `/kma-eew` 客户端拥有容量为 8 的独立发送队列与 2 秒发送超时，慢客户端直接以 `1013 slow client` 断开。
- **新行为**：
  - 在 `GatewayState::broadcast_pews_eew` 与 `fetch_pews_detail` 中 1:1 完整复刻上述状态机，并在 `kma_eew_session` 中为每个连接分配 `mpsc::channel::<String>(8)` 与 2 秒发送超时。

---

### 3. SASMEX / SASNO 双源解析与单轮询合并 (`src/sasmex.rs` & `src/state.rs` L982-1226)

- **解决 HTTP 429 的架构改进**：
  - **原行为**：`kma_pews_relay.py` 和 `sasmex_dual_monitor.py` 两个独立进程各自每 5 秒请求一次 `https://firestore.googleapis.com/v1/projects/sasno-d79e1/databases/(default)/documents/app/events`，双倍请求频繁撞上 Firestore 免费配额上限导致 `HTTP 429`。
  - **新行为**：在 `GatewayState::spawn_sasno_firestore_poller` 中**合并为单一轮询协程**：
    1. 每次拉取到的原始字节先交由双连接对照逻辑检查 `fields` 指纹变化，更新 `/var/lib/rhythmquake-sasmex-compare/firestore-latest.original.json`、`firestore-baseline.original.json`、`connection-status.json`，并在非首次基线变化时向 `compare_archive` 提交对照归档包（标记 `publishedToApp: false`）；
    2. 同一份响应随后交由主源状态机处理（首次建立基线不重放，去重容量 64，拒绝时间倒退 `epochMs < highest_epoch_ms` 及超期事件：检出 180s / 警报 360s，允许 `-15s` 时钟偏差）；若当前配置 `sasno_primary_source == "firestore"`，则向 `/sasmex-eew` 广播并提交主源归档包（标记 `publishedToApp: true`）。
- **指数退避与 `Retry-After`**：
  - `HTTP 429` 从 60s 起指数退避，上限 900s（15 分钟）；其他错误从 5s 起指数退避，上限 300s（5 分钟），并遵守响应头 `Retry-After`。
- **Sidesis Socket.IO 引擎 (`src/state.rs` L1228-1409)**：
  - 连接 `wss://sidesis.iigea.org/socket.io/?EIO=4&transport=websocket`，自动响应 Engine.IO `"0..." -> "40"` 命名空间握手与 `"2" -> "3"` 心跳，仅解析 `42["new_message", ...]` 事件，过滤 `type == "heartbeat"`、`isSimulation == true`、`isReplay == true`。
  - 支持在 `/interknot` 管理面板中**零停机一键将 APP 主源在 `firestore` 与 `socket-io` 之间切换**。

---

### 4. 离线 ZIP 证据归档与 Telegram 上传定时器兼容性 (`src/archive.rs`)

- **原行为**：
  - KMA 异常归档目录 `/var/lib/rhythmquake-kma-anomalies/outbox`，文件名格式 `KMA_YYYYMMDDTHHMMSSZ_<64位sha256>.zip`，内部包含 `report.json`、`raw/frame.b`、`raw/stations.s`、`raw/station_attempt.s`。
  - SASMEX 归档目录 `/var/lib/rhythmquake-sasmex-archive/outbox` 与 `/var/lib/rhythmquake-sasmex-compare/outbox`，文件名格式 `SASMEX_YYYYMMDDTHHMMSSZ_<64位sha256>.zip`。
  - 独立 systemd timer（`kma-anomaly-upload.timer`、`sasmex-archive-upload.timer`、`sasmex-compare-upload.timer`）每分钟扫描上述 `outbox` 目录，使用正则 `^(KMA|SASMEX)_(\d{8}T\d{6}Z)_([a-f0-9]{64})\.zip$` 校验文件名与文件实际 SHA-256 一致后打包上传至 Telegram 云盘。
- **新行为**：
  - `src/archive.rs` 中的 `write_archive_zip` 生成标准 Deflate ZIP 字节流，先计算完整 ZIP 字节流的 SHA-256 作为文件名后缀，再通过 `.tmp` 临时文件 `sync_all()` + `rename()` 原子落盘，与现有 Python 上传定时器脚本 100% 兼容。

---

### 5. WebSocket 广播并发模型 (`src/main.rs` L176-455)

- **原行为**：Python 使用 `asyncio.gather(*(self._send(client, payload) for client in clients))`，每次广播对每个客户端加 `asyncio.Lock()` 并重复调用 `json.dumps(payload)`。
- **新行为**：
  - 服务端在生成帧时仅执行**一次** `serde_json::to_string`，写入 `tokio::sync::broadcast::Sender<String>`。
  - 每个 WebSocket 客户端拥有独立的异步任务，`tokio::select!` 同时监听：
    1. 管理员踢出信号 (`kill_rx.recv()`)；
    2. 广播频道 (`rx.recv()`)，带 5 秒写入超时保护（`/kma-eew` 为容量 8 的有界队列 + 2 秒超时），慢客户端超时立即自动清理断开，绝不阻塞其他客户端或上游轮询协程；
    3. 客户端上行 `ping` / `query` 消息。

---

### 6. 新增「绝区零绳网（Inter-Knot）」面板与管理 API (`src/main.rs` L457-735 & `src/interknot_ui.html`)

| 路由 | 方法 | 鉴权要求 | 功能说明 |
| :--- | :--- | :--- | :--- |
| `/interknot` | `GET` | 公开访问 | 绝区零绳网风格状态与管理面板 UI（含总览、实时情报流、代理源矩阵、哲/铃主控台四个标签页） |
| `/interknot/ws` | `WS` | 公开访问 | 实时推送绳网新委托贴通知，触发前端面板即时刷新 |
| `/interknot/api/status` | `GET` | 公开 / 管理员增强 | 返回 KMA、SASMEX、双连接对照、11 个反代源探针、情报流汇总；携带管理员 `Authorization: Bearer <RQ_ADMIN_TOKEN>` 时额外返回在线客户端 IP 列表与运行时配置 |
| `/interknot/api/admin/config` | `POST` | 管理员 Bearer Token | 零停机热更新 KMA/SASMEX 启停开关、SASMEX 主源切换 (`firestore` / `socket-io`)、轮询间隔、超时阈值、最大连接数与客户端接入 Token |
| `/interknot/api/admin/resync-clock` | `POST` | 管理员 Bearer Token | 强制立即请求 KMA 官方接口重校 `KMA-ST` 单调时钟 |
| `/interknot/api/admin/probe-now` | `POST` | 管理员 Bearer Token | 立即并发探测全部已启用的上游反向代理节点健康状态与延迟 |
| `/interknot/api/admin/proxy-toggle` | `POST` | 管理员 Bearer Token | 动态启用/暂停某个反向代理节点的健康探测 |
| `/interknot/api/admin/proxy-add` | `POST` | 管理员 Bearer Token | 动态注册新的上游监测源到绳网矩阵（为后续新增数据源预留） |
| `/interknot/api/admin/kick-client` | `POST` | 管理员 Bearer Token | 按客户端 ID 立即强制断开指定 WebSocket 连接 |
| `/interknot/api/admin/test-commission` | `POST` | 管理员 Bearer Token | 向绳网实时情报流发送一条巡检测试广播贴 |

---

## 三、 给 GPT 重点审查的 CheckList 建议

您可以将以下提示词连同本文档或源码一起发给 GPT 进行审查：

1. **协议兼容性检查**：核对 `src/kma.rs` 与 `src/sasmex.rs` 的输出 JSON 字段名、大小写（如 `Data`、`timestamp`、`mmi`、`md5`、`pews_binary`、`frameEpochMs`、`originalBase64`、`detailOriginalBase64`、`isSnapshot`、`sasmexAlertIssued`、`severityOrigin`）是否与原 Python 实现完全一致。
2. **并发与锁安全检查**：核对 `src/state.rs` 中的 `RwLock` / `Mutex` 作用域，确认不存在跨 `.await` 持有同步锁（`std::sync::RwLockGuard`）导致死锁的情况。
3. **ZIP 归档格式检查**：核对 `src/archive.rs` 中 `build_zip_bytes` 的 Local File Header、Central Directory Header 和 EOCD 结构是否符合 PKZIP 规范并能被 Python `zipfile.ZipFile` 正常读取。
4. **鉴权与安全边界检查**：核对 `/interknot/api/admin/*` 接口是否全部经过 `check_admin_auth` 校验，以及非管理员访问 `/interknot/api/status` 时是否已脱敏 `admin_token` 和客户端 IP 列表。
