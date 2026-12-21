# P-Alert Route A 最终冻结规格：SNR口径修正（2026-11-30）

**阶段1：通过用户本轮指定的影子模块放行条件。不是生产发布许可。**

## 1. 修正范围及复现
只修改SNR_MIN=2.5→1.25，以及最近过噪站绝对下限0.8→0.40gal。未修改其它参数、搜索、门控或事件关联；旧脚本、旧JSON及旧报告已归档。未裁剪、未冷启动且普通灵敏度时floor=2×Q25，故1.25×floor=2.5×Q25；冷启动和夹限下并非严格等价，且旧回顾性中位数与Q25不是同一估计量。冻结录包没有预录历史，仍按因果冷启动。
25/25水平解及底噪逐元素完全一致；40组合成优化器及底噪自检通过。参考仅评分，冻结SREV关联条件盲测，非独立检出；0077 Rapid-only、M3.7暂定、与那国JMA舍入参考。

- tmp/srev_nied_migration_20261125/audit_palert_route_a_20261129.py | 19602 bytes | SHA256 331a7d8f235377c22631d46faa17c5b372b70106af58415c186d34841a50581b
- tmp/srev_nied_migration_20261125/palert_route_a_20261129/diagnostics.json | 827818 bytes | SHA256 213c6f9e638e220a12edcf8e91372e0a1035025659eeaa7706554a7b5460d3fa
- tmp/srev_nied_migration_20261125/palert_route_a_20261129/audit_snr_2p5.py | 19600 bytes | SHA256 1b9c5bc5bd86c2fc7b75bb4cd05123623bfd93e4dc997eacc8912571687f080b
- tmp/srev_nied_migration_20261125/palert_route_a_20261129/diagnostics_snr_2p5.json | 794499 bytes | SHA256 6d1797e43fed27cdcbfa607ad41be58977866ca1fa80eb3581270fa080ac1ec5
- tmp/srev_nied_migration_20261125/palert_route_a_20261129/spec_snr_2p5.md | 13396 bytes | SHA256 45c25ad8f13d03a2f025eb765fa5474369f5d77c2026273e72bfdac0a78b5482

## 2. 冻结候选算法
早窗全部合格站等权；真实触发采样时间必须匹配原标量帧、前一采样有效且间隔≤2s、关联在当前切片可见。首批合格可见触发中最早时间为t_first；每站只使用首次关联。10秒内站全部保留，10–35秒仅新0.2°格首1–2站，第二站与首站触发和可见时间差均≤2s；后来实际可见的早窗触发可取代同格晚站，不回写先前切片。深度严格使用触发与关联可见时间均≤min(当前,t_first+10s)的早窗站。

因果底噪：核对palert_srev.rs的floor及process_with_intensity。每站90秒窗口，严格删除timestamp<当前−90000ms的历史，计算底噪后才将当前有效PGA入队；少于3个样本为0.25gal，否则排序索引floor(n/4)×2，夹在0.14–1.4gal；超过120秒间断重置，缺测不入队。固定普通灵敏度2（与1同底噪；3才有折扣）。原始回放时间严格递增；有效有限非负PGA可由当前KA转换得到合法档位，不使用显示保持档位。冻结录制前无历史，冷启动而非假造90秒预热。Python逐触发记录其当时底噪，SNR=PGA/floor_at_trigger；最近过噪站采用截至当前曾真实满足PGA≥max(1.25×当时floor,0.40gal)的站。本轮自行确定这两个因果使用时点，不用后来噪声反向重算早窗SNR。底噪公式/更新顺序与源码一致，但未运行Rust跨语言逐帧对齐，不声称已实测完全一致。

水平沿用V3 no_quiet：Wu2007 P表、球面距离、区间中点、尺度sqrt(1+区间宽²/12)，Huber k=1.5等权；t0≤t_first+1秒，固定几何内层分段精确最小化。外层台网边界外扩3°、0.25°网格、七档干扰深度、每档两分离种子Powell，非全局最优保证。近优候选Δcost≤4，歧义半径下限为半格对角线。水平门控：≥6格、歧义≤50km、原始P90≤4秒、格质心方位缺口≤240°。

深度固定估计水平，在100km内取早窗高SNR≥1.25站，5–200km每5km扫描并独立优化受限t0；≥8站、缺口≤220°、最近过噪≤50km、水平收敛、剖面不贴边、RMS≤2秒才允许point/range。名义2σ为Δcost≤4，绝对跨度≤80km且相对span/max(h,30)≤1.2才point，否则range；任何硬条件失败weak，仅全搜索域[5,200]，不是置信区间。内部保留≥3站的诊断剖面，不等于发布点。未校准真实覆盖率。

|固定参数|值|
|---|---|
|GRID_DEG|0.2|
|T0_CAP_S|1.0|
|WAVEFRONT_MAX_S|35.0|
|HORIZONTAL_GAP_MAX|240.0|
|NOISE_WINDOW_MS|90000|
|NOISE_RESET_MS|120000|
|NOISE_SENSITIVITY|2|
|CELL_CAP|2|
|CELL_WINDOW_S|2.0|
|EARLY_S|10.0|
|DEPTH_NEAR_KM|100.0|
|SNR_MIN|1.25|
|MIN_DEPTH_PICKS|8|
|MIN_HORIZONTAL_CELLS|6|
|HUBER_K|1.5|
|TIMING_SIGMA_S|1.0|
|HORIZONTAL_AMBIG_KM|50.0|
|HORIZONTAL_P90_RESID_S|4.0|
|DEPTH_GAP_MAX|220.0|
|DEPTH_NEAR_SHAKEN_KM|50.0|
|DEPTH_SPAN_REL_MAX|1.2|
|DEPTH_SPAN_ABS_MAX|80.0|
|DEPTH_RMS_MAX|2.0|
|HORIZONTAL_STEP_DEG|0.25|
|NUISANCE_H|[5, 20, 40, 60, 100, 150, 200]|


## 3. 五场25切片对照

H为水平误差km；深度候选仅point才作为点输出，range输出剖面区间，weak不发布。

|事件|切片|H SREV/A km|近场高SNR站 原→新|深度 原→新 km|新深度误差km|水平/深度状态|输出区间km|拒绝原因|
|---|---|---|---|---|---:|---|---|---|
|1150076|first|17.58/18.96|14→20|50→45|11.2|weak/weak|5.00–200.00|horizontal ambiguity>50km; horizontal weak; depth azimuth gap>220; depth boundary; absolute span>80km; relative span>1.2|
|1150076|+5|3.42/25.23|21→37|30→30|3.8|converged/weak|5.00–200.00|depth azimuth gap>220|
|1150076|+10|7.02/11.58|27→65|35→35|1.2|converged/point|30.73–42.97|—|
|1150076|+20|3.58/6.44|27→65|30→35|1.2|converged/point|28.17–39.57|—|
|1150076|last|0.74/12.54|27→65|35→35|1.2|weak/weak|5.00–200.00|horizontal p90 residual>4s; horizontal weak|
|1150077|first|9.05/40.12|5→27|85→200|132.9|weak/weak|5.00–200.00|horizontal ambiguity>50km; horizontal cell azimuth gap>240; horizontal weak; depth azimuth gap>220; depth boundary; absolute span>80km|
|1150077|+5|9.21/1.71|8→35|40→70|2.9|converged/range|44.08–129.32|absolute span>80km; relative span>1.2|
|1150077|+10|2.02/1.71|8→35|40→70|2.9|converged/range|44.08–129.32|absolute span>80km; relative span>1.2|
|1150077|+20|7.36/3.89|8→35|45→75|7.9|weak/weak|5.00–200.00|horizontal p90 residual>4s; horizontal weak; absolute span>80km|
|1150077|last|8.19/13.13|8→35|70→90|22.9|weak/weak|5.00–200.00|horizontal p90 residual>4s; horizontal weak; absolute span>80km; relative span>1.2|
|1150086|first|30.28/17.42|5→11|35→40|23.3|weak/weak|5.00–200.00|horizontal ambiguity>50km; horizontal cell azimuth gap>240; horizontal weak; depth azimuth gap>220|
|1150086|+5|179.38/9.40|5→11|5→5|11.7|converged/weak|5.00–200.00|depth boundary|
|1150086|+10|182.31/6.90|5→11|5→10|6.7|converged/weak|5.00–200.00|depth boundary|
|1150086|+20|92.66/7.03|5→11|5→10|6.7|converged/weak|5.00–200.00|depth boundary|
|1150086|last|7.93/8.31|5→11|5→5|11.7|converged/weak|5.00–200.00|depth boundary|
|M3.7|first|16.48/48.96|2→9|NA→155|108.6|weak/weak|5.00–200.00|cells<6; horizontal ambiguity>50km; horizontal cell azimuth gap>240; horizontal weak; depth azimuth gap>220; depth boundary; absolute span>80km|
|M3.7|+5|16.06/2.89|2→15|NA→45|1.4|weak/weak|5.00–200.00|horizontal ambiguity>50km; horizontal weak; relative span>1.2|
|M3.7|+10|9.47/27.58|7→26|5→5|41.4|weak/weak|5.00–200.00|horizontal p90 residual>4s; horizontal weak; depth boundary; depth RMS>2s|
|M3.7|+20|15.09/11.13|7→26|5→5|41.4|weak/weak|5.00–200.00|horizontal p90 residual>4s; horizontal weak; depth boundary; depth RMS>2s|
|M3.7|last|14.70/11.13|7→26|5→5|41.4|weak/weak|5.00–200.00|horizontal p90 residual>4s; horizontal weak; depth boundary; depth RMS>2s|
|与那国|first|77.49/79.30|1→8|NA→65|25.0|weak/weak|5.00–200.00|cells<6; horizontal ambiguity>50km; horizontal cell azimuth gap>240; horizontal weak; depth azimuth gap>220; depth boundary; absolute span>80km; relative span>1.2|
|与那国|+5|29.38/55.89|1→8|NA→95|55.0|weak/weak|5.00–200.00|horizontal ambiguity>50km; horizontal p90 residual>4s; horizontal cell azimuth gap>240; horizontal weak; depth azimuth gap>220; no shaken station within 50km; depth boundary; absolute span>80km; relative span>1.2|
|与那国|+10|77.49/55.89|1→8|NA→95|55.0|weak/weak|5.00–200.00|horizontal ambiguity>50km; horizontal p90 residual>4s; horizontal cell azimuth gap>240; horizontal weak; depth azimuth gap>220; no shaken station within 50km; depth boundary; absolute span>80km; relative span>1.2|
|与那国|+20|37.61/124.34|1→8|NA→180|140.0|weak/weak|5.00–200.00|horizontal p90 residual>4s; horizontal weak; depth boundary; absolute span>80km|
|与那国|last|6.29/126.17|1→8|NA→80|40.0|weak/weak|5.00–200.00|horizontal p90 residual>4s; horizontal weak; depth boundary; absolute span>80km; relative span>1.2|

## 4. 本轮门控
0076 +10/+20 两点35km误差1.2km；0077 +5/+10水平1.71km，35个近高SNR站，70km误差2.9km，range 44.08–129.32km覆盖67.1km；0086后四切片6.90–9.40km；与那国5/5双weak；高置信深度0/2误放行。按用户明确指定早窗候选误差<10且point或range覆盖参考的条件通过。0077末端仍weak、候选90km误差22.9km；0076+5水平误收敛25.23km，整体1/9（描述性>20km），仍须保留限制。只有五个切片，不能保证切片间无跳变；未有新完整>80km深震。
阶段2授权仅独立默认关闭的Rust影子实现及测试，不涉及APP、NIED、p42、地图、检出或生产推送。
