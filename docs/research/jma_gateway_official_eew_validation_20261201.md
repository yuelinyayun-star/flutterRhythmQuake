# JMA Gateway 官方 VXSE45 电文回归验收

## 范围
基准 HEAD 1962c4b，承接 jma_gateway_json_fields_20261201.md 和 jma_gateway_json_compatibility_20261201.md 的本地未提交改动。此次只继续网关两路 JSON 字段适配中的真实 EEW 电文验证，不改 APP、四路 WS 路由、部署配置或其他信源。

## 样本来源与复现
- DMDATA 文档 https://dmdata.jp/docs/reference/conversion/json/schema/eew-information/ 与 https://dmdata.jp/docs/eew/
- DMDATA 对象列表入口：https://sample.dmdata.jp/?list-type=2&prefix=eew%2F20230505215718%2Fvxse45%2F （其余事件替换 EventID）。直接访问目录前缀返回 404，不代表对象不存在。通过列表取得准确文件名，164 个原始 XML/参考 JSON 对象均核对长度与 ETag。
- JMA：https://xml.kishou.go.jp/jmaxml_20261118_Samples.zip；通过 HTTP Range 取得 ZIP 中央目录及 VXSE45 文件范围，33 个原始 XML 的长度及 CRC 全部核对通过。
- 保存位置：test/fixtures/jma_eew_official_20261201/；manifest.json 记录 82 组对照及 33 份 JMA 样本路径与 SHA-256。总计 197 个样本文件，另有 1 个清单。未改变原始报文。
- DMDATA XML/JSON 配对键为 EventID、Serial、InfoType、ReportDateTime、Control.DateTime（JSON pressDateTime）。

| 事件 | XML | 对照 JSON |
|---|---:|---:|
| 20230505215718，仅 PLUM 警报 |9|9|
| 20230513161031，100gal 首报 |19|19|
| 20230906063640，单点 PLUM 后取消 |3|3|
| 20240101161010，能登半岛主震 |46|46|
| 20240101161133，取消案例 |5|5|
| JMA 官方 20240417231454，丰后水道 1–32 报及取消示例 |33|0|
| 合计 |115|82|

## 变更
- server/rhythmquake_gateway/src/jma/official_fixture_tests.rs：新增 official_dm_pairs 和 official_jma_sequence。真实 XML 通过生产使用的 decode_frame、decode_xml、serialize_bounded；82 组按独立参考 JSON 比较外层时间、事件 ID、报次、取消/最终报、训练状态、警报、震源位置/精度/震级状态、PLUM 与 IPF、预测区间、区域类别/到时及显示值、警报区域与变更字段。对业务兼容标量采用明确转换规则，不要求所有输出字段逐字等同供应商格式。JMA 33 报样本独立校验事件标识、报次、预报转警报、混合 PLUM 及取消示例。
- server/rhythmquake_gateway/src/jma/mod.rs：注册上述测试模块；hypocenter 中 magnitudeCondition 将原始 condition="不明" 统一为 "Ｍ不明"；新增 magnitudeConditionOriginal 保留原文。未知震级仍为 null。
- 第一轮真实测试：JMA 33 报通过；82 对共 26371 项检查、1919 条区域预测，唯一差异为 20230513161031 第1报 magnitudeCondition 的 "不明" vs "Ｍ不明"。修正解析器而非更改样本或放宽断言。
- 既有合成和普通情报测试全部保留。

## 最终实测
在 server/rhythmquake_gateway 运行 cargo test --locked --offline -- --nocapture。
真实输出：
33 JMA reports, 1021 forecast regions
82 pairs, 26371 checks, 1919 forecast regions; 0 mismatch groups
test result: ok. 24 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in 9.58s

因此 115 份真实/官方样例 XML 均成功解析，82 组独立参考对照的选定字段差异为零；共 2940 区域预测行（其中 1919 条逐区域对照）。测试总时长非线上延迟数据。既有 VXSE53/62（1343 站、长周期4站）、四路本地 WS、训练/测试隔离和 KMA/SASMEX 测试全部通过。

## 仍未覆盖
真实历史样本不是实际线上 Socket Start/WS 接入，未使用付费连接、未做在线延迟/吞吐或生产部署。训练报主要由既有测试验证，并非此次真实历史样本均为训练报。未完成 Flutter 专用 adapter 接入、VXSE44 全量历史对照、IXAC41 BUFR、WEPA60、VXSE56/60/61 专有字段、海啸观测/特殊情报完整业务映射、事件生命周期及重连补偿；本次验收仅限现有 EEW/普通情报已定义的业务字段，不能作为全部 JMA 产品已生产验收的依据。未提交或推送 Git；样本是本地验证资产，发布前需确认再分发许可。

## 公开仓库发布方式
依据 https://dmdata.jp/terms/ 第14、15条，对公开 EEW API 再分发存在限制；为避免把历史原始电文批量镜像到公开 GitHub，只提交 manifest.json（公开样本链接可复现及 SHA-256）、下载校验脚本和测试代码，不提交 dm/、jma/ 原文目录。已下载文件仍保留在本机。运行：
    python server/rhythmquake_gateway/ops/fetch_jma_eew_official_fixtures.py
    cd server/rhythmquake_gateway
    cargo test --locked -- --include-ignored --nocapture
两项外部样本测试标为显式 ignore（新克隆无需联网即可跑22项基础测试）；上述命令及发布脚本强制包含它们，不允许跳过验收。服务器不使用订阅密钥下载测试数据。
新增手动发布 workflow 与 ops/deploy_gateway.sh，沿用现有 SSH secret 和已固定指纹；在生产机核验目标提交、快进、下载样本、运行全量 Release 测试、编译、备份及原子替换二进制；本地健康检查或鉴权失败回滚二进制。未改现有环境变量、Nginx、systemd 配置、订阅或访问权限。发布状态以实际 workflow 执行日志为准。
