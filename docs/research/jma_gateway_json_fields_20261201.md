# JMA Gateway JSON 业务字段补齐 — 2026-12-01

## 范围及版本
本轮实际基准 HEAD: 1962c4b（本地仓库 D:\flutterApp\flutterrhythmquake）。
仅修改 server/rhythmquake_gateway/src/jma/mod.rs；不改变四个 WS 通道、既有 JSON 外层 schemaVersion=1、APP、KMA/SASMEX 逻辑、服务端部署配置。不增加依赖。
关联审查：docs/research/jma_gateway_json_compatibility_20261201.md（上一轮基准 c319ab7）。

## EEW 新增字段（data）
| 字段 | 类型/规则 |
|---|---|
| isWarn / isWarning | Boolean 或 null；有效 VXSE44/45 报文根据 Head.Headline 的 Code=31 或 Forecast 区域类别 10/11/19 判定警报；取消/配信试验时 null |
| isPLUM | Boolean 或 null；表示官方 Condition=仮定震源要素，即仅 PLUM 假定震源，与现有 APP 的假定震源语义对齐 |
| hasPlumForecast | Boolean 或 null；任一预测区域代码 09/19 或 PLUM 假定震源时 true；区域类别无法判定且无正证据时 null。可表示传统预测与 PLUM 混合 |
| isIPF | Boolean 或 null；Epicenter rank 2/3/4 表示 IPF；rank 1 需排除假定/level detection，且有发震时刻和数值震级；旧 rank 5–8 非 IPF；其他未判明为 null |
| isLevelDetection | Boolean 或 null；非假定震源且 M 精度 rank=8、缺发震时刻、震级无数值时判为 level detection。不是可无条件等同于精确 100gal 的观测量 |
| isHypocenterUsable | Boolean 或 null；假定震源与 level detection 为 false；其余按是否有经纬度判断位置是否可用，并非保证所有参数准确 |
| reportedHypocenter | 假定/level detection 时完整保留官方报文中的震源值，其他为 null；业务 hypocenter.depth/magnitude 在此类报文为 null，保留假定位置供专用 UI，避免 M1.0/10km 作为真实测定 |
| maxIntensity / maxLgInt | 标准震度字符串 / 0–4 整数或 null；取有效预测上限，若上限为 over/未知则取有效下限；原区间 predictedIntensity/predictedLongPeriodClass 不变。不是将 over 转成震度7 |
| landOrSea | 官方 内陸/海域 原值或 null |
| accuracy | epicenterRank、hypocenterRank、depthRank、magnitudeRank、magnitudeStationCountCode，原始代码字符串；站数代码不是实际站数 |
| warningAreas | Head 警报区域、代码、codeType、informationType、kind、lastKind；细分区域另看 forecastAreas |
| forecastAreas | 增加 prefectureCode/prefecture、isWarning/isPLUM、displayIntensity/maxLgInt、arrivalTimeMeaning；00/01=预报非PLUM，09=预报PLUM，10/11=警报非PLUM，19=警报PLUM，未知代码为 null。PLUM arrivalTime 是首次预测该震度的时刻，不能作为传统 S 波预计到达时刻 |
| maxIntChange / maxLgIntChange / maxIntChangeReason | Appendix 官方变更代码或 null |
| isFinal / isCanceled | 仍为外层；最終報 NextAdvisory 或取消结束生命周期；专项合成测试覆盖 |
| targetTime / editorialOffice / publishingOffice | 官方目标时间及发布机关 |

## 普通情报 / 长周期
- hypocenter 新增 magnitudeType、magnitudeCondition、magnitudeDescription、coordinateDatum、coordinateCondition、coordinateDescription、landOrSea、reduceName/reduceCode。支持有/无末尾 / 的坐标原文；不主动转换不同测地系。
- prefectures/areas/cities/stations 保留原 code/name/归属代码、震度；新增归属名称 prefecture/area/city、intensityNotReceived（!5-）、maxInt、maxLgInt（区域）、lgInt（测站）、lgIntPerPeriod（与 classPerPeriod 同内容）；原 SVA、SVA 单位和周期带不变。
- VXSE62 增加 data.maxLgInt、lgCategory、detailUrl、comments；保持与 VXSE53 同 EventID 不同 product/type，不增加独立长周期通道。
- VXSE51 无独立 OriginTime 时仍为 null；同时输出 Head.TargetDateTime 与 headline，不能以发报时间假造发震时间。
- comments: forecast/warning/variable 各含 text 和 codes；freeForm、uri。由 XML 直接解析，独立于可裁剪的 bodyDetail。
- domesticTsunami: 0211 Warning（当前有海啸警报等，不推断具体等级）；0229 Checking；0216 Possible（条件性可能，扩展值）；0212/0213/0214 NonEffective；0215/0230 None；未命中 null。
- foreignTsunami: 0221 WarningPacificWide, 0222 WarningPacific, 0223 WarningNorthwestPacific（扩展值）, 0224 WarningIndianWide, 0225 WarningIndian, 0226 WarningNearby, 0227 NonEffectiveNearby, 0228 Potential；未命中 null。状态为普通情报附加提示，不代替 VTSE41 警报；原文和代码保留，APP 不可把 null 当安全。
- 这些扩展枚举与 P2PQuake 现有名称尽量一致，但不是完整 P2PQuake wire-compatible 551。APP 未来仍需 JMA 专用 adapter。
- JSON 外层及既有字段继续保留；新增字段可能为 null，不伪造未知震度或地点。

## 测试（实际执行）
命令：server/rhythmquake_gateway 下 cargo test --locked --offline。
第一次编译遇到 json! 宏递归限制，已拆分 JSON 构造并在合并时转移所有权；未修改全局递归上限。中间回归 19/19 通过。
最终：22 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in 1.77s（编译 18.41s）。
新增专项：
1. eew_typed_fields_and_special_hypocenters：合成 XML（按 JMA 566 规范），予报/警报、PLUM 混合/假定、level detection、IPF/精度、over、附加变化代码、最終報/取消。
2. information_typed_fields_survive_full_report：仓库真实 VXSE53 (20261107161257_0_VXSE53_010000.xml)，68 区域、710 市町村、1343 测站，maxIntensity=5+；完整 JSON 序列化及反序列化后测站数仍为 1343；附加文 0215/0241 仍在。真实 VXSE62 (20261107161354_0_VXSE62_010000.xml)，3 区域、4 站、最大阶级1、首站SVA6.4、7周期带、归属名称、详情链接。
3. tsunami_comments_and_unknowns：固定附加文代码、未知代码不猜测、旧版无末尾 / 的坐标。
原有19项测试全部保留且通过（含四 WS 本地端到端、训练标记、KMA、SASMEX、Inter-Knot）。git diff --check 通过。

## 仍未完成的验收
- 尝试下载公开 VXSE45 真实电文示例目录，HTTP 返回 NoSuchKey / 页面列表为空；本次 EEW 专项为合成样本，不能宣称真实 EEW 回放通过。
- level detection 判定依据精度和字段组合，不输出未经证实的精确 100gal 标签或振幅；实网样本仍需验证。
- 普通情报事件状态机、倒序/订正/取消生命周期、跨产品去重与重连补偿、APP adapter、IXAC41、VXSE56/60/61 专有字段及海啸观测、特殊情报完整业务解析，不在本轮两路字段补齐范围。
- 未部署、未修改 APP 或占用实际合租连接、未进行线上吞吐/延迟测试。
- 字段规范来自官方 JMA XML 技术说明和上游 schema；对外 JSON 不暴露供应商名。数据分发权限需在生产启用前确认。

## 参考资料
- https://www.data.jma.go.jp/suishin/jyouhou/pdf/566.pdf
- https://www.data.jma.go.jp/suishin/shiyou/pdf/no40201
- https://dmdata.jp/docs/reference/conversion/json/schema/eew-information/
- https://dmdata.jp/docs/reference/conversion/json/schema/earthquake-information/
- https://www.p2pquake.com/develop/json_api_v2/

## 官方样本后续验收
已解决真实样本获取问题：115 份 XML、82 组参考 JSON；最终24/24测试，26371项对照零差异。详见同目录 jma_gateway_official_eew_validation_20261201.md。此更新替代上文真实EEW样本不可用的旧限制。
