# RhythmQuake High-Performance Rust Gateway (`rhythmquake_gateway`)

统一替代原有 Python 单进程中继 (`kma_pews_relay.py` 与 `sasmex_dual_monitor.py`) 的 **Rust (Axum + Tokio)** 高性能网关服务，并内置 **绝区零绳网（Inter-Knot）风格** 的实时状态面板与管理后台。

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
