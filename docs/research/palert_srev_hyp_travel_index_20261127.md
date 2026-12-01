# P-A SREV HYP 走时来源、深度索引核验（2026-11-27）

## 实际调用链及来源
当前统一震度 P-A 影子推算走 `PAlertSrev -> SrevNied.process -> Detector.solve_next_hyp -> solve_hyp -> generated.rs p39/p42 -> p24`。p23（相位预测/重分类）、p42（震源搜索）、波前距离计算都调用同一 p24。`hyp.rs` 的说明为 JMA2001 polynomial；不是 H14、台湾3D速度模型，也不是自研 HYP 的 `hyp_travel_tables.rs`。后一张表由 `tools/generate_rust_hyp_tables.py` 从 `lib/core/source_estimation/kanameishi_jma2001_travel_time_table.dart`（Kanameishi JMA2001 样本）机械生成，使用地表距离和深度插值。两种实现的输入距离定义不同，比较时 SREV 输入 sqrt(地表距离²+深度²)，表输入地表距离。

SREV 的 state.json list[21] `d JMA2001走時表近似式` 有1704系数，四分支 P时间→距离、S时间→距离、P距离→时间、S距离→时间，各426=71深度档×6系数；多项式次数1..6、无常数项，深度0..700km每10km。核对本机上游 `D:/flutterApp/srev-chinese-translation-tauri/srev-s/assets/project.json`，Stage 对应列表与 Rust state.json 完全一致；仓库 `lib/core/source_estimation/jma2001_travel_time_approximation.dart` 的1704浮点系数与之也逐项一致。

## 确认的上游索引错误
原 Scratch 改版 procedure `JMA2001距離近似: %s %s %b %b`（受信と検出 target，prototype a%）直接读取一基列表索引 `power + 6*(1+round(depth/10)) + 426*!P + 852*travelTime`；Rust generated.rs p24 忠实保留。power从1开始，所以正确索引应为 `power + 6*round(depth/10) + 426*!P + 852*travelTime`，无需额外+1。现有 Dart 实现以0基正确取 `branchOffset + 6*depthBin + power - 1`，深度夹到0..70。原式10km用20km系数、690km用700km、700km P正算会跨入S分支、S正算超出表。不是Rust移植新引入的问题。

### 数值对照
直接重算实际 state.json 系数与仓库 Kanameishi JMA2001表，地表距离10/30/50/100/150/200/300km，深度10/20/40/60/100/120/160/200/300km，63点/相位。表作为内部数值参照而非台湾实测到时真值：

|相位|原索引MAE(s)|修正MAE(s)|原最大绝对差(s)|修正最大绝对差(s)|
|---|---:|---:|---:|---:|
|P|0.248038|0.049974|1.114546|0.294866|
|S|0.374676|0.079945|1.772555|0.474808|

地表距离100km、深度10km，P表17.037s/原16.263s/修正16.901s，S表29.054s/原27.924s/修正28.928s。深度700km，P表80.702s/原170.751s/修正80.699s，S表144.646s/原0s/修正144.640s。数值重算是Python独立核对，不是Rust逐点单测。

## 真实 SREV Rust 回放对照
在上一轮两处几何修正的临时审计crate增加 `depth_index` 模式，仅把 p24 深度索引偏移1改0，四分支均生效；不启用首帧截断候选，不改震度、检出、相位及搜索参数。七场612帧，242共同有效定位帧，候选选择沿用前轮不看参考答案；含保持结果，不是独立事件统计。

|模式|水平平均km|深度MAE km|共同覆盖|
|---|---:|---:|---:|
|原适配|34.1242|41.9888|242|
|两处几何修正|28.4790|45.2079|242|
|几何+正确深度索引|29.1560|44.2293|242|

1150076水平9.44→8.26km；1150077 7.29→5.49km且深度MAE53.94→45.52km；1150080水平39.23→39.03km，深度仍250..310km（参考119.5km）；1150085 22.27→23.85km；1150086 55.28→57.61km；与那国17.19→19.72km；M3.7 13.13→12.00km。首次有效帧与覆盖未减少。深震P95约149ms（并行审计，非独立性能测试）。因此走时表索引是确定性缺陷，但不是深震定位偏差的全部原因，真实回放水平总体没有进一步改善。只验证实验分支，未修改生产/影子正式路径的走时索引，未触碰NIED/TREM/地图或启用发布。

## 接下来聚焦相位语义
源码 p23 把关联触发时间与候选 P/S 预测到时的绝对残差比较，较接近 S 就标S；p42 在事件年龄前15秒使用P走时，之后才允许S标志起效。这里的15秒是 SREV 事件开始之后，不是P-A传输延迟。P-A门槛触发并非可靠物理初动，且初始震源错误会影响相位重分类，需用冻结实际观测核对，不应把传输延迟再次减入数据时间戳。下一步检查该相位反馈闭环和深度-发震时刻耦合；本轮不做无依据的相位参数调整。

## 复现
`tmp/srev_nied_migration_20261125/palert_unified_hyp_20261127/geometry_depth_index.json`、`depth_index_eval.json`、`eval_depth_index.py`；审计crate设置 `RQ_HYP_GEOMETRY=depth_index`。参考与匹配规则见 `palert_unified_hyp_geometry_20261127.md`。1150077 Rapid-only、M3.7暂定参考的限制不变。
