# RhythmQuake Gateway — JMA 接入第一阶段审查记录
日期：2026-12-01
范围：server/rhythmquake_gateway，第一阶段本地实现与离线验收。不是生产部署记录。
本文为内部审查文档，包含内部上游信息，不应作为公开 API 文档发布。

## 1. 已确认需求与边界
- 对外名称统一 JMA，JSON 文本消息；不暴露内部供应商、原始 XML、Base64 正文、原始二进制、上游地址、密钥或 Ticket。
- 四个 WS：/jma-eew、/jma-information、/jma-tsunami、/jma-advisory。
- 震源、震度、长周期、活动、次数、震源更新和未来推计震度均在普通情报通道，以 type/product 区分，不建独立 LPGM 通道。
- EEW/海啸训练报在原通道明确标记，应用必须在事件合并、语音、弹窗、波圈前过滤。
- HTTP 业务历史、事件详情、最新快照暂缓；GET /jma/health 属于运维健康检查，不是历史查询。
- 不改 Flutter、KMA、SASMEX、NIED 算法；不部署、不提交 Git、不启用真实付费上游。

## 2. 修改范围
| 文件 | 变更 |
|---|---|
| server/rhythmquake_gateway/src/jma/mod.rs | 独立上游连接、解压、解析、分发、鉴权、计数、测试 |
| server/rhythmquake_gateway/src/main.rs | 模块声明、4 个 WS 路由、健康路由、Inter-Knot 状态 API jmaHealth |
| server/rhythmquake_gateway/src/state.rs | GatewayState 挂载 JmaState 和启动入口 |
| docs/research/jma_gateway_integration_20261201.md | 本审查文档 |

未增加 Cargo 依赖。原有仓库有其他未提交的改动，本轮没有修改或回滚它们。

## 3. 通道路由
| 路由 | product | type |
|---|---|---|
| /jma-eew | VXSE42/44/45 | eew |
| /jma-information | VXSE51 | intensity_report |
| 同上 | VXSE52 | hypocenter |
| 同上 | VXSE53 | earthquake |
| 同上 | VXSE56 | earthquake_activity |
| 同上 | VXSE60 | earthquake_count |
| 同上 | VXSE61 | hypocenter_update |
| 同上 | VXSE62 | lpgm |
| 同上（尚未解码） | IXAC41 | intensity_grid |
| /jma-tsunami | VTSE41/42 | tsunami_forecast |
| 同上 | VTSE51/53 | tsunami_observation |
| 同上 | VTSE52 | tsunami_offshore |
| 同上（尚未解码） | WEPA60 | international_tsunami |
| /jma-advisory | VYSE50 | nankai_emergency |
| 同上 | VYSE51/52 | nankai_commentary |
| 同上 | VYSE60 | subsequent_earthquake_advisory |
| 同上 | VZSE40 | notice |

VTSE42/53 为未来格式预留路由映射，不代表已适配新版字段。VXSE43/47 未订阅，未映射。IXAC41/WEPA60 会计入 unsupported，不广播伪数据。

## 4. JSON v1 草案（尚非正式冻结协议）
消息头：type, source（固定 JMA）, schemaVersion=1, product, eventId, serial, infoType, reportTime, issuedAt, receivedAt, isTraining, isTest, reportStatus, isCanceled, isFinal, isSnapshot, data。
缺失值为 null；无测站/区域列表为 []；震度如 5-/5+，预测上限 over 和不明保留官方文字；深度 km、SVA 单位保留。
- data 公共：title, headline, infoKind, infoKindVersion, originTime, detectionTime, hypocenter（name/code/latitude/longitude/depth/magnitude）, hypocenterCondition, isAssumedHypocenter, text, nextAdvisory。
- EEW：predictedIntensity、predictedLongPeriodClass、forecastAreas（名称/代码/范围/类别/到达时间及状态）、isWarning（仅明确识别 headline Kind Code 31 时 true，否则 null；不是完整警报分类）、isFinal（当前仅匹配 NextAdvisory 最终报及取消）。详细震源精度与 PLUM 判定仍待专用验证。
- 情报：maxIntensity, maxLongPeriodClass, prefectures, areas, cities, stations；按测站保留所属区域代码、震度、长周期阶级、SVA、svaUnit、svaPerPeriod、classPerPeriod。
- 海啸：tsunamiForecastAreas（区域、警报种别/前次种别、到达时间/状态、maxHeight 数值/单位/condition/description）。定性高度与 NaN 不伪造为数字。海啸实测和海上实测尚缺独立完整的业务映射。
- 特殊情报：标题、head/body 文本及结构化明细，专用分类字段待补。
- headDetail/bodyDetail/forecastIntensity 为解析后的结构化 JSON 扩展明细（非原始 XML），保留重复节点、属性及命名空间。它们是第一阶段保真兜底，APP 最终不得依赖遍历 XML 形态的字段；后续需补业务字段并冻结协议。

### 训练/试验过滤
上游 Socket Start 指定 test=including。Control.Status=訓練 -> isTraining=true,isTest=true,reportStatus=training；
試験 -> isTraining=false,isTest=true,reportStatus=test；
通常但上游 head.test=true 或 VXSE42 -> isTest=true；
通常且无测试标记 -> normal。缺少 head.test、未知 Control.Status 均拒绝推送。
APP 推荐：仅在 isTest === false && isTraining === false && reportStatus === "normal" 时走正式情报链路；训练过滤必须先于 EventID 合并。第一阶段仅实时转发，没有事件快照缓存，不存在训练更新覆盖正式缓存；后续增加状态机时必须按正式/训练/试验分区。

## 5. 内部连接、安全及限制
内部 DM-D.S.S Socket Start v2 Basic auth（API key 作为用户名，密码为空）、classifications=[telegram.earthquake,eew.forecast]、formatMode=raw、test=including；单 WS、dmdata.v2、JSON ping/pong 及 WS Ping/Pong，125 秒无消息超时、5—300 秒重连退避。每次重连申请新 Ticket。日志不记录 Ticket 或上游响应正文。
JMA 默认关闭，只有 RQ_JMA_ENABLED=1 且 RQ_JMA_UPSTREAM_KEY 与 RQ_JMA_ACCESS_TOKEN 非空时启动。四个 WS 使用独立 Bearer token，不复用现有可能空 token 放行的通用认证。不要将 token 打包到公开 APP，实际发布需先核实数据再分发及授权范围。仅将变量名记录到文档，不读取或写入真实凭据。需要上游 API key scope: socket.start、eew.get.forecast、telegram.get.earthquake。
最大接收/解压/输出 8 MiB，XML 节点数量及深度限制，四通道各 8 帧 broadcast 缓冲，64 个下游连接上限，慢客户端退出，发送超时 5 秒；保留 2048 个内容哈希去重键。大 XML 解析、最大内存占用及压力测试仍未验收。
健康检查只发布 JMA 连接、接收/发布/重复/拒绝/不支持计数与最后帧时间；Inter-Knot 状态 API 已新增 jmaHealth，HTML 卡片未修改。
暂不进行生产启用；未确认真实订阅密钥、剩余连接、数据再分发授权与真实网络性能。配置错误不会对 KMA 或 SASMEX 造成启停影响。

## 6. 实测记录
命令：在 server/rhythmquake_gateway 执行 cargo test --locked --offline。
最终结果：14 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out；测试执行 1.56s（编译 15.00s，非实时延迟数据）。
- 8 项现有 KMA/SASMEX/Inter-Knot 回归全部通过。
- 6 项新增 JMA 测试：
  - real_fixtures_and_routing：真实 VXSE53、VXSE62、VTSE41；VXSE62 EventID=20261108010441，最大长周期阶级 1，深度 40km，首站 SVA 6.4，7 个周期带；海啸定性高度巨大/数值 null。
  - training_and_test_never_normal：训练/试验/未知标记。
  - dedup_and_isolated_channels：重复内容只发布一次，普通情报和海啸分离。
  - compressed_and_unsupported：gzip+base64 真实 XML；未知格式不推送、缺失测试标记拒绝。
  - fail_closed_auth：空 token、无 token、错误 token 拒绝，正确 token 允许。
  - four_ws_routes_and_training_flags：启动本地临时 Axum 实例，四路真实 WS 握手；无授权 401；正确 token 连接；模拟 EEW/特殊情报、真实长周期及修改状态的海啸样本分别到对应通道，验证训练标记、预测字段与无原始正文。

真实样本路径：
- test/fixtures/jma_lpgm_20261108/20261107160836_0_VXSE53_010000.xml
- test/fixtures/jma_lpgm_20261108/20261107161354_0_VXSE62_010000.xml
- test/fixtures/jma_tsunami/32-39_11_02_250206_VTSE41.original.xml
EEW 与特殊情报测试使用合成 XML，不宣称已通过真实 EEW 电文回放。

## 7. 下一阶段审查门槛
1. 获取真实 VXSE44/45（包括 PLUM、100gal、取消、最终报、训练报）与 VTSE51/52、特殊情报样本，逐字段对照官方电文；补齐专业字段、警报分类和坐标异常；完善 VXSE44/45 重叠报处理。
2. 事件状态机：按 product+EventID+报状态管理，处理订正、取消、倒序、同事件多电文、快照、重连漏报；训练/正式独立缓存。第一阶段没有这些能力。
3. IXAC41 250m BUFR 分包重组、识别试验、完整解码及网格 JSON；WEPA60 A/N 单独解析。非 XML 测试状态不能信任 head.test。
4. 单连接实测：真实凭据与许可确认后再启用，验证心跳、鉴权、重连、429 退避及连接额度；压力测试与延迟测量。
5. Inter-Knot 前端 JMA 节点、后续 HTTP 查询及 APP 集成；公开分发必须获得相应授权。禁止把此阶段草案当作已通过生产验收的预警系统。

## 8. 核对资料
- https://dmdata.jp/docs/reference/api/v2/socket.start/
- https://dmdata.jp/docs/reference/api/v2/websocket/
- https://dmdata.jp/docs/reference/api/v2/
- https://dmdata.jp/docs/testing/
- https://dmdata.jp/docs/telegrams/
- https://dmdata.jp/docs/telegrams/ew09040/
- https://dmdata.jp/docs/telegrams/et01380/
- https://dmdata.jp/docs/reference/conversion/json/schema/eew-information/
- https://dmdata.jp/docs/eew/
