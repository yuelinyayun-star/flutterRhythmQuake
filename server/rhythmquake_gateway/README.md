# RhythmQuake High-Performance Rust Gateway (`rhythmquake_gateway`)

统一替代原有 Python 单进程中继 (`kma_pews_relay.py` 与 `sasmex_dual_monitor.py`) 的 **Rust (Axum + Tokio)** 高性能网关服务，并内置 **绝区零绳网（Inter-Knot）风格** 的实时状态面板与管理后台。

## CEA 与 CEA-PR 地震预警

| 信源 | WebSocket | 健康检查 | 快照 |
|---|---|---|---|
| 中国地震台网 CEA | `/cea-eew` | `/cea/health` | `/cea/snapshot` |
| 省级网 CEA-PR | `/cea-pr` | `/cea-pr/health` | `/cea-pr/snapshot` |

使用网关现有客户端鉴权，连接后先发 `heartbeat`，有数据时发 `snapshot`（`Data` 为最新一条），此后增量直接发送事件对象。国网保留 `type=cenc_eew`；省级为 `type=cea-pr`，额外字段 `province` 表示**发布分中心**，不是震中所在省。保留原始 `ID`、`EventID`、`ReportNum`、`OriginTime`、`HypoCenter` 等字段。跨省同一 `EventID` 不合并。`ReportTime` 沿用 `created_at` 的转换值，不代表网关收到消息的时刻。

### 版本与刷新

1. `GET https://yjfw.cenc.ac.cn/api/earthquake/event/v1/version?app_id=…`，按各自业务账号取 `data.warning_version`，不拿速报 `report_version` 刷预警。
2. `GET https://dzyj.cenc.ac.cn/api/earthquake/event/cdn/v1/list`，参数 `app_id`、`alarm_type=2`、`page_no=1`、`page_size=10`、`v=<warning_version>`。不轮换账号、不用 `_t` 或 `If-None-Match`。旧 `CEA_CDN_URL` 配置中的同名参数会被替换。
3. `POST https://yjfw.cenc.ac.cn/api/earthquake/event/v1/list`，JSON 包含固定 `app_id`、`alarm_type:2` 和 `page_query:{page_no:1,page_size:10}`。版本不可用时不发无版本的 CDN 请求。

国网：`CEA_ENABLED` 默认启用。按 `CEA_POLL_SECONDS` 和 `CEA_YJFW_POLL_SECONDS` 的较小值检查版本（默认 1 秒）。首次、预警版本变化或累计 10 轮时并行请求两个列表，保留双源时间对照及原文归档。版本失败走 POST，CDN 失败不会把该版本标为已应用。`warningVersion` 为已应用版本，`versionError` 表示版本检查失败；管理员可看 CDN 返回的 `eoCacheStatus`、`cacheAgeSeconds`、`etag`。同一 HTTP 批次共用收到时间。HTTP 成功不等于预警实时到达。

省级网：`CEA_PR_ENABLED` 默认启用，正式账号见 `src/cea_pr.rs`，不含国网和测试账号。`CEA_PR_POLL_SECONDS` 指**每省**间隔，默认 31 秒（31 个任务错峰，平均每秒启动一次版本检查），不是每省每秒；可配置 1 至 300 秒，缩短前先核实上游限额。版本未变复用该省列表；字符串 `"0"` 仍随检查请求 `v=0`。CDN 失败回落 POST，429 退避。首次只建快照；设定 `RQ_STATE_DIR` 后按省持久化列表和去重指纹。`recent` 每省最多 10 条，按发震时间倒序；`provinces` 可查询各省检查状态。部分省异常为 `degraded`，启用且无可用省时健康接口返回 503。初始错峰期间应等待一轮再验收。

`/interknot` 公开 API 卡片，管理员另见中转数据源和原始记录。可通过 `CEA_VERSION_URL`、`CEA_CDN_URL`、`CEA_YJFW_URL` 指定上游。上述接口路径为 Rust 路由，公网发布须另核对反向代理的 HTTP 和 WebSocket 转发。

### 验证

`tests/fixtures/cea_20261214/` 是 2026-12-14 从上述版本和列表 GET 保存的原始响应，分别为国网、甘肃、陕西、四川。另有 `national.stale.json` 来自旧国网查询 `?app_id=dkcxbftqof0h&page_no=1&page_size=10`，SHA-256 为 `5352d8805b19ccb1d5dd404f40a82e8ac9955c56ac18571e1aef6ce00165ad5a`。回放以总数 522 的旧页初始化，再输入 524 的版本页、旧页和版本页，检查两次会宁预警仅按时序各推一次。

常规 CEA 测试不访问上游；联网测试使用本机随机端口，仅启动两个预警轮询器。联网运行前请清空测试进程的 `RQ_STATE_DIR`，与正式状态隔离。

```sh
cargo test --locked
cargo test --locked cea_live_loopback -- --ignored --nocapture
```

## 1. 核心架构优势与稳定性修复

1. **解决 Python 单循环阻塞导致 WebSocket Keepalive Ping 超时 (1011) 问题**：
   - 原 Python `websockets` + `aiohttp` 单线程事件循环在进行 HTTP/TLS 握手、265 测站 JSON/MD5 序列化以及多上游并发轮询时，容易产生瞬时阻塞，导致客户端 WebSocket 频繁出现 `1011 keepalive ping timeout` 断线。
   - 新架构基于 **Tokio 多线程 Work-Stealing 运行时** 与 **Axum**，采用 `tokio::sync::broadcast` + 每客户端独立有界背压通道 (`mpsc`)，单帧仅序列化一次并以 `O(1)` 引用计数分发给所有连接，彻底消除慢客户端阻塞与主循环卡顿。
2. **协议与归档 100% 兼容既有客户端与 Telegram 云盘上传器**：
   - `/kma-station` (及 `/ws`)、`Initial` 握手序列、FAN 兼容 `Data` (`timestamp` + `mmi`)、`md5` 计算完全保持原协议。
   - `/kma-eew` 二进制帧原样 Base64 透传 (`pews_binary`) 与 `.le`/`.li` 地点详情异步补充完全保持原协议。
   - `/sasmex-eew` 实时预警推送、`/health`、`/snapshot`、`/sasmex/health`、`/sasmex/snapshot` 完全保持原 JSON 结构。
   - 异常归档 (`KMA_*.zip`)、SASMEX 事件归档 (`SASMEX_*.zip`) 与双连接对照状态 (`connection-status.json`) 原封不动对接现有 `upload_anomalies.py` 与 `upload_sasmex.py` 定时器。
3. **绝区零绳网（Inter-Knot）状态与管理面板 (`/interknot`)**：
   - **01 // 绳网总览**：实时展示 KMA PEWS 帧率、ST 校时延迟、测站总数、SASMEX Firestore / Socket.IO 双源状态、活跃 WebSocket 终端数及最新委托贴。
   - **02 // 实时情报流**：绳网委托帖风格展示实时地震速报、显著震动、系统事件及本地生成的 ZIP 原文证据包摘要（点击可展开原始 JSON）。
   - **03 // 代理源矩阵**：内置对 Nginx 反向代理的 11 个核心地震/气象上游源（Jian Auth、WAuth、P-Alert、NIED Lmoni/Kmoni、S-net、JMA Bosai/XML、CMA、浙江台风、NSMC 风云卫星）的主动健康与延迟探测，并支持动态注册新数据源。
   - **04 // 哲/铃主控台**：支持零停机热切换 SASMEX 主备数据源（Firestore / Socket.IO）、启停各采集器、动态调节轮询间隔与超时阈值、强制重校 KMA-ST 远端时钟、查看并踢出异常 WebSocket 客户端连接。

## 2. 编译与测试

```powershell
cd server/rhythmquake_gateway
cargo test
cargo build --release
```

官方实时帧单次校时与解码自检：

```powershell
cargo run --release -- --check-once
```
