# P-A 专用台湾区域走时接入（2026-11-27）

## 范围与来源
用户要求台湾使用台湾走时，NIED 保持不变。采用 Wu et al. 2007 (DOI 10.1029/2007JB004983) Table 1 一维参考 Vp/VpVs 模型，沿用既有 audit_palert_travel_models.py 的层顶、平层直达/临界折射首波算法，不以本次回放拟合系数。它不是 CWA 当前业务官方模型，也不是 H14 三维模型。仅改变 P-A 影子 HYP，不修改 NIED 原版 JMA2001 的深度索引、地图/统一震度、检出门槛、相位归属或其他台网。

## 实现
- `tools/generate_taiwan_srev_travel.py` 生成双相位 141×1501 网格（0–700km 深度每5km，0–3000km 震中距每2km），little-endian f32 秒，共1693128 bytes；SHA256 c6f58122de3c08cf823416a9a20c4d91494d0de547d5a11f1f67ee3e1297152f。均匀介质/垂直射线解析检查、全表有限非负、距离严格单调、S>=P均通过。
- `native/station_core/vendor/srev-detector/src/taiwan_wu2007.bin` 编译内嵌，不依赖在线文件加载。
- `taiwan_travel.rs` 双线性正算及同表单调二分反算，输入震源距转换为地表距离；早于垂直到时无地表波前；超过3000km按末端斜率连续外推，不切换日本模型。平层近似远场外推未获真实数据验证。前向返回时间、距离；逆向返回震源距及地表半径。原JMA路径保持原式。
- `lib.rs` 新增实例级 HypTravelModel，默认 Jma2001Original；`generated.rs` p24 对台湾实例分流；`src/srev_nied.rs` configure_taiwan_hyp_geometry 在影子HYP启用和reset时设 TaiwanWu2007。普通台湾检出不启用HYP、不改变旧数据路径。

## 验证
1. vendor `taiwan_travel::tests::roundtrip` 通过（含边界、700km、3000km和外推共144个正反算组合）；台湾HYP作用域及reset单测通过；NIED `exact_catalog_replay_parity` 通过（24合成帧，原目录完整映射）；原生 station_core cargo check 成功。
2. 使用实际修改源码的审计crate（仅开放审计方法及JMA对照开关），冻结7场612帧。JMA对照组与此前两处几何修正结果逐帧比较，估计、关联观测、确认站、时间612/612完全一致。242共同有效帧、同样候选选择，不用参考定位选解，沿用此前匹配准则。以下为逐帧聚合，包含保持结果；非独立事件精度估计。

|事件|共同帧|JMA水平km|Wu2007水平km|JMA深度MAE km|Wu深度MAE km|
|---|---:|---:|---:|---:|---:|
|1150076|36|9.44|5.40|13.24|11.02|
|1150077|19|7.29|7.77|53.94|48.15|
|1150080|49|39.23|34.89|142.54|134.79|
|1150085|20|22.27|34.93|21.70|20.20|
|1150086|55|55.28|42.16|6.70|6.70|
|与那国|44|17.19|30.64|21.82|21.36|
|M3.7|19|13.13|15.17|36.40|36.40|
|汇总|242|28.4790|27.7087|45.2079|42.6459|

首次有效定位相对记录起点各事件均不变，有效帧覆盖相同；不是全部事件改善。1150080参考119.5km仍反演240–310km。并行审计 P95 最大约126.5ms vs JMA对照138.6ms；与那国P95约76.9ms vs22.0ms，不是独立性能验收。1150077 Rapid-only、M3.7暂定参考不变。没有采用首帧截断实验，需继续处理相位与时间约束，不能把走时替换等同定位问题解决。

复现 `tmp/srev_nied_migration_20261125/palert_taiwan_travel_20261127/`：`geometry_taiwan.json`、`geometry_jma_control.json`、`evaluation.json`、`evaluate.py`；RQ_HYP_GEOMETRY=taiwan/jma_control。HYP默认关闭，未APP打包、安装或发布；不改已有用户UI相关工作。此次不另做24段全量三档检测回放，普通检出保持原入口，已有目录单测与编译检查通过。
