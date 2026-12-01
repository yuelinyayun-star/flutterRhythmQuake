# JMA 两路推送 JSON 兼容性审查
日期 2026-12-01；基准 main c319ab7，git fetch/pull --ff-only 均成功，HEAD 与 origin/main 0/0。
范围：/jma-eew、/jma-information；海啸和特殊情报独立通道不纳入本次比较。只审查与记录，不修改实现或部署。

## 依据
server/rhythmquake_gateway/src/jma/mod.rs:138-323、441-495；lib/services/quake_event_adapter.dart:291-420,628-705,774-945,1269-1408,1817-2022,2065-2240；lib/models/unified_quake_data.dart:145-171；lib/services/sources/jma_lpgm_api_adapter.dart:8-145；wolfx_service.dart:227-304；p2pquake_service.dart:283-336,438-496。
样本：test/fixtures/jma_plum_20261106/whews_report_01.json, whews_report_05.json, jian_documented_non_plum.json；test/fixtures/jma_cancellation_20261016/wolfx_original.json；test/fixtures/jma_lpgm_20261108/ 下真实 VXSE53、VXSE62、p2p_551_live_all_reports.original.json；test/fixtures/wolfx_jma_detail_20261119/jma_earthquake_detail.original.json。
参考 https://dmdata.jp/docs/reference/conversion/json/schema/eew-information/ 与 https://dmdata.jp/docs/reference/conversion/json/schema/earthquake-information/ 。内部文档，不公开供应商信息。

## EEW 字段矩阵
| 业务 | Gateway | 现有消费 | 结论 |
|---|---|---|---|
| 事件ID/报次 | eventId/serial | Wolfx EventID/Serial；WHEWS id/updates；JIAN id/serial | 可映射 |
| 发报/发震 | reportTime/issuedAt/data.originTime | AnnouncedTime/OriginTime；createTime/shockTime；reportTime/originTime | 可映射，保留时区及不同时间语义 |
| 震源 | data.hypocenter 对象 | 扁平 location/placeName、latitude/longitude/depth/magnitude | 可映射 |
| 最大预测震度 | data.predictedIntensity.from/to | MaxIntensity/epiIntensity/intensity 标量 | 保留区间并提供显示标量；over 不能映射为 7 |
| 预测长周期 | data.predictedLongPeriodClass.from/to | maxLgInt/lgIntensity 标量，UnifiedQuakeData.eewLongPeriodClass 从 sourcePayload 读取 | 必须适配，不能把实测 maxLongPeriodClass 当预报 |
| 警报 | data.isWarning 仅 headline Kind Code=31 -> true，否则 null | isWarn bool | P0：按官方标记验证普通/警报/取消；不能把未知静默当普通 |
| PLUM | 无 isPLUM，isAssumedHypocenter 仅查 Earthquake/Condition | isPLUM / isAssumption | P0：区分 PLUM-only、混合、100gal，不能把所有假定震源归为 PLUM |
| 震源精度 | 仅 detail 树 | Wolfx Accuracy；WHEWS isIPF；其他格式不一 | P1：提取 epicenter/depth/M/站数精度、陆海及方法标记 |
| 区域 | forecastAreas code/name/intensity/longPeriodClass/kind/arrivalTime/condition | Wolfx WarnArea；JIAN warnArea；WHEWS warningAreas | P0：补明确 isWarning/isPLUM、警报府县/地方，保留上下限与已到达状态 |
| 最终/取消 | isFinal 文本匹配 NextAdvisory 或取消；isCanceled InfoType=取消 | isFinal/isCancel 或 final/cancel | P0：真实各报验证；取消不等于正常最终报 |
| 训练/试验 | isTraining/isTest/reportStatus | 现有多处仅 isTraining | P0：新适配器入口先严格过滤三个字段 |
| 变更 | 无 typed 最大震度/长周期变化原因 | Wolfx MaxIntChange | P1：提取 Appendix 各字段 |
| 100gal/未知震源 | 无独立语义；number 只检查 finite | WHEWS PLUM 样本 M="" | P0：官方虚拟 M1.0/10km 不能作为实际震源参数；识别 condition/description、占位值；坐标异常不要生成波圈 |

注意：WHEWS/JIAN 已存在预测长周期显示字段，WHEWS 真实 PLUM 第1和第5报明确 isPLUM=true、magnitude=""、final=false/true。现有 Wolfx WarnArea 的真实 fixture 为 List，但 _parseJmaWarnArea 当前仅支持 Map of arrays；不要复制其格式/缺陷。现 JSON 为 type=eew/data 小写嵌套，不能直接交给 Wolfx/WHEWS/JIAN 解析器。

## 普通情报矩阵
EventID、product、title、reportTime/issuedAt、震源、震度字符串以及行政区与站点代码均已有。优于 P2P 按发震时间关联、仅 points 与整数 scale 的格式；与 Wolfx detail 的 observation 更接近，但本 API 是单电文而非 events/reports 聚合。
实测原始 XML 结构计数：20261107161257 VXSE53 68 Area、710 City、1343 IntensityStation；对应 P2P DetailScale 样本1343 points（同事件同报时），maxScale=50 即5+；同事件另一 DetailScale 1338 points；VXSE62 3 Area、4 IntensityStation。计数为原始样本核对，不是本次完整 JSON 回放或 Flutter 实测。
缺口：
- P0: VXSE51 缺 Earthquake/OriginTime 属合法，需 targetTime 与现有 headline 推导的震动发生时刻回退；绝不以发报时间伪造震源时刻。
- P0: 保留 InfoType 订正/取消和官方 EventID；按 eventId+product+正式/训练隔离缓存，防止迟到或取消覆盖；当前只做内容哈希去重，latest_payloads 是每通道最近一条诊断数据，不是正式状态缓存，训练/测试也可覆盖诊断展示。
- P0/P1: Comments/ForecastComment、VarComment、FreeFormComment、URI 仅在 detail 树，没有业务字段。真实 VXSE53 固定附加文代码 0215 0241（无海啸担忧/已发布 EEW）以及 0262（非JMA观测点）；P2P 有 domesticTsunami/foreignTsunami/comments。提取 comments.forecast/text/codes, var/text/codes, free, uri；国内外海啸状态根据正式代码映射，未知保持 unknown。现 serialize_bounded 可能裁剪 detail 树，因此不能依赖它。
- P1: magnitudeType、坐标 datum/condition、目标时刻、发布机关、远地地震/多震源语义、震度 !5-（未入电，不是实测5-）、测站备注需要保留。
- P1: VXSE56/60/61 有分类但专有活动/次数/更新字段尚无 typed 映射，IXAC41 未解码。
- 震度 5-/5+/6-/6+ 字符串可直接适配，P2P scale=45/50/55/60 仅兼容映射；!5- 不应伪造 scale=45。
- 长周期：最大阶级 maxLongPeriodClass、区域/站点 longPeriodClass、classPerPeriod、svaPerPeriod 已有；现适配器需要 maxLgInt、区域 maxLgInt、站点 lgInt、lgIntPerPeriod、区域/府县名称以及 lgCategory、detailUrl 等。真实 VXSE62 有 LgCategory=1 及 Comments/URI，当前未独立输出。按 prefectureCode/areaCode 关联名称。保持 VXSE53/VXSE62 同 EventID 不同产品，不加报次。预测长周期不能当观测情报。

## 推荐
保留 schemaVersion=1 + type/source/product/eventId/serial/data 外壳，不复制其他 API 的拼写错误、供应商字段或 P2P 旧整数结构。服务器补 typed 业务字段（包含 displayIntensity/displayLongPeriodClass 或明确兼容标量，原始上下限仍保存）；APP 新增单一 JMA 专用 adapter，先训练/试验过滤，再分别转 UnifiedQuakeData 和 JmaLpgmBulletin；沿用现有 UI/事件合并/震度等级/站点地图。不更改四个 WS 通道。冻结 schema 前实测真实 VXSE44/45 的 PLUM-only、混合、100gal、警报、取消、最终及训练，以及 VXSE51/52/53/62 的订正/取消，比较 gateway JSON 与既有 APP 解析输出；检验无地点、无预测、0、over、!5-、多震源、断线补偿。现有服务端基本字段不意味着实时协议兼容或完整上线验收。

## 后续实施记录（本地 1962c4b）
两路业务字段已补齐第一批，实际代码、语义及22/22测试结果见同目录 jma_gateway_json_fields_20261201.md。原审查矩阵为改动前状态，不作为当前字段缺失清单。
