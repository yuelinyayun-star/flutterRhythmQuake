# SASMEX / SASNO 跨报文事件身份修复（2026-12-01）

## 上游复核

- SASNO 实时网页：https://mapa.sasno.net/
- 本次直接读取的网页脚本：https://mapa.sasno.net/js/sasno-firestore.js?v=202609092123
- 监听 Firestore 的 `app/events`；将 `SASNOEVENTDATA.unix` 秒转为毫秒后，以 `id: "sasno-" + unix` 生成网页身份，`if (ev.id === sasnoUltimoId) return;` 跳过相同 ID。未发现其在此路径使用独立稳定地震 ID 或跨时间戳关联。
- 强度等级沿用网页及现有解析器：Leve / Moderado / Fuerte 分别对应 1 / 2 / 3，RhythmQuake 保留 Minor / Moderate / Severe。
- 官方独立佐证：墨西哥城公共媒体报道 2026-11-30 当地 07:36 恰帕斯 M6.8 地震，初报 Tonalá，修订为 Arriaga 东北 15 km，触发 SASMEX；普埃布拉州政府公布当地 07:36:58 启动警报。
  - https://noticiasc21.cdmx.gob.mx/noticia/sismo-de-magnitud-68-con-epicentro-en-chiapas-sacude-el-sur-y-centro-de-mexico-autoridades-reportan-saldo-blanco
  - https://www.puebla.gob.mx/index.php/noticias/item/26017-gobierno-del-estado-mantiene-monitoreo-y-revisiones-por-sismo-con-epicentro-en-tonala-chiapas

## 真实归档样本

`server/rhythmquake_gateway/tests/fixtures/sasno_20261130.json` 来自 Windows 客户端本机原始报文归档，保留上游 original 对象、Firestore updated 和当时网关输出 eventId。UTC+8：

| 原始 unix 对应时间 | 强度 | 原 ID | 修复后 eventId |
|---|---|---|---|
| 21:36:17 | Minor | 1796045777000 | 1796045777000 |
| 21:36:17 | Moderate | 1796045777000 | 1796045777000 |
| 21:37:01 | Severe | 1796045821000 | 1796045777000 |
| 21:39:59 | Minor | 1796045999000 | 1796045999000 |

前 3 条同 Tonalá, Chis.、16.08945/-93.75465；第 4 条 Iguala, Gro.、18.34664/-99.53769。实际 Firestore 更新时刻见 fixture。

## 实现与边界

- `src/sasmex.rs` 的 `associate_sasno_revision`：只在前一已接收的 SASNO 报文为 Moderate、本次 Severe、地区非未知且完全相同、有限经纬度完全一致、距首次关联 ID 所代表的原始 unix 不超过 60 s、新 unix 严格递增时，沿用最初 eventId。后续相同 raw epoch 的修订保留该关联 ID。
- 60 s 是本项目保守启发式，并非 SASNO 官方规则。尚不能排除两个不同地震恰好满足全部条件，也不尝试跨地区/坐标变化或任意强度升级的关联。
- `src/state.rs` 的 `SasnoFirestoreState::accept_document`：保留现有初始基线、内容去重、时间倒退、过期过滤；通过这些条件之后、缓存/广播之前应用关联。健康状态 latestEventId 为统一 ID，latestObservedEventId 继续记录原始报文 ID。
- 保留 raw id、epochMs、updated、original、严重性、坐标、归档原文和寿命判定。客户端按 eventId 分组，不需要修改 Flutter UI。
- 关联状态存在内存，网关重启丢失；若初始基线未推送，不使用其进行跨时间戳关联，避免把未曾发布的历史事件作为锚点。
- 只修改 Rust 网关；不改 SIDESIS/CAP/JMA/KMA、旧 Python 中继、现有历史数据，不进行生产部署或提交推送。

## 验证

- Rust 专项测试：5/5 通过；真实三报、真实独立事件、原始字段、相同 raw timestamp 更新、基线不关联及 7 类反例。
- Rust 全网关首次回归：19/19 通过，含 JMA、KMA、SIDESIS/CAP、HTTP/WS 测试。
- 本地源码验证不代表生产已更新。生产部署与历史数据修复分别验收。

### 最终验证补充

- Rust 网关最终回归（包括快照及健康状态统一 ID 检查）：19/19 通过。
- Flutter 新增真实样本合同测试 `test/sasmex_event_identity_20261130_test.dart`：1/1 通过，连续报次 1、2、3，后续独立事件第 1 报，原始 payload 保留。
- Flutter 既有 SASMEX 三套回归：36 通过、5 失败；已见 WebSocket 模拟连接超时、测试环境数据库初始化及 Mocked response 异常，不能宣称全量客户端验收通过。未修改这些测试或客户端生产代码。
