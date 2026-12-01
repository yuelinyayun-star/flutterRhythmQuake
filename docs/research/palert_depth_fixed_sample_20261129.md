# P-A HYP 固定测站抽样对照（2026-11-29）

目标：消除p42未关联站随机抽样随候选搜索顺序变化的影响。仅使用既有在线标量回放；保持台湾走时、统一震度、NIED、检出和生产源码不变。临时审计工程在Detector中增加audit_fixed_sample，hyp.rs新增audit_station_draw；使用事件号、当前数据帧时刻、测站索引和两种抽样salt产生固定均匀伪随机值。p42仅两处随机整数抽样改调用；原概率、候选半径、站点权重、静默约束不改。不同候选因几何过滤仍可能纳入不同测站，并非所有候选完全相同的证据集。fixed_quiet保留历史门槛，fixed_quiet_same17叠加当前帧重评分1.7倍。原始模式走原RNG。

7场612帧/模式，242共同有效定位帧，首次时刻、有效帧数不变；原始控制组612/612零差异。Rust release编译通过，三组实际执行exit 0。

|模式|水平MAE km|深度MAE km|全帧P95 ms（非隔离）|
|---|---:|---:|---:|
|raw|27.7087|42.6459|52.364|
|fixed_quiet|23.1708|42.8624|50.306|
|fixed_quiet_same17|30.2311|33.9822|17.722|

旧quiet为23.63/44.31km，固定抽样后双指标略改善；旧quiet_same17为29.61/31.30km，固定抽样后两指标反而恶化。1150086 fixed_quiet水平20.61km（原42.16km），1150080仍240km末深；叠加同帧门槛末深60km，水平48.72km。说明随机顺序不是深度系统偏差的充分解释。单一确定性抽样规则并不能证明多次运行一致性或总体稳健性；未做独立事件、不同抽样salt、正式性能或背景验证。不发布。后续不再围绕抽样种子和倍率扫参，优先将冻结关联中触发时间区间、相位归属和深度可辨识性与p42候选评价对照，尤其首帧批量已起震的1150080。

复现：tmp/prepare_palert_depth_fixed_sample_20261129.py；tmp/srev_nied_migration_20261125/palert_depth_fixed_sample_20261129/（geometry_raw/fixed_quiet/fixed_quiet_same17.json、evaluate.py/evaluate.json、运行log）。候选仅临时实验，未修改生产或构建APP。
