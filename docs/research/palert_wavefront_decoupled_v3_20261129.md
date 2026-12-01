# P-A 空间波前解耦 V3：因果上界与静默消融（2026-11-29）

## 0. 范围和冻结规则
仅离线Python标量诊断，A组5场×5切片×2分支。未改Rust/生产代码、未读取波形、未恢复振幅反演；B组截断事件排除。沿用冻结SREV关联、事件ID、首报锚点、Wu2007走时、回顾性35帧噪声底；参考仅用于评分，非独立端到端检出。0077参考为Rapid-only，M3.7为暂定转发参考，与那国为舍入JMA参考。末端为冻结日志末端。保持帧解龄保留，不汇总跨事件帧MAE。

- tmp/srev_nied_migration_20261125/audit_palert_wavefront_decoupled_v3_20261129.py | 21233 bytes | SHA256 e4e42aa90437175a3d0b195ebf240522b81d76ce1501ab8ba6063fada31c4ba2
- tmp/srev_nied_migration_20261125/palert_wavefront_decoupled_v3_20261129/diagnostics.json | 2161127 bytes | SHA256 01c5a12c9a1d7e9fd178c754b3c9ff7636da50abd05c0b56908f48ead0864c81

两分支共同修复：t0≤首个合格触发时刻+1s（水平内层及所有深度候选）；0.2°格首1–2站，触发时间≤首触发+35s且当前切片已可见；第二站仍须触发及可见时间与第一站相差≤2s；有效格方位缺口>240°禁止水平converged。格方位用入选站坐标均值代表该格。35秒是本次固定工程窗，不是对所有震源传播时间的普适物理上界。其余V2参数不变。
A=no_quiet关闭水平和深度静默；B=bounded_quiet使用真实最近有效采样对，水平截止min(当前,首触发+15s)，深度仍早10秒，缺测不补值。惩罚为(0.1×n_pick/n_quiet)×Σ min(max(tq−2−Tp−t0,0),2)^2，总上界0.4×n_pick；低振幅仅是弱证据，不等于物理未到波。饱和目标非全局凸，因此内层用Numba分段二次精确扫描所有Huber膝点、静默饱和转折点、段内极值与因果上界，而非沿用凸Newton。40个固定种子的合成算例与15001点密集直接目标对照通过；这只验证固定几何下内层最优化，外层粗网格+Powell仍不能保证全局最优。
运行前脚本SHA冻结，结果后重新核验一致。两分支25/25空间触发站及触发时间完全相同。全部50切片水平t0及所有已计算深度候选满足上界，全部入选触发满足35秒窗，静默时刻及水平惩罚上界通过检查，A水平静默为零。由于三项公共修复同时执行，只能隔离静默分支差异，不能单独量化其他公共改动的贡献。

|冻结参数|值|
|---|---|
|GRID_DEG|0.2|
|T0_CAP_S|1.0|
|QUIET_CAP_S|2.0|
|QUIET_CUTOFF_S|15.0|
|WAVEFRONT_MAX_S|35.0|
|HORIZONTAL_GAP_MAX|240.0|
|BRANCHES|['no_quiet', 'bounded_quiet']|
|CELL_CAP|2|
|CELL_WINDOW_S|2.0|
|EARLY_S|10.0|
|DEPTH_NEAR_KM|100.0|
|SNR_MIN|2.5|
|MIN_DEPTH_PICKS|8|
|MIN_HORIZONTAL_CELLS|6|
|QUIET_MAX_AGE_S|10.0|
|QUIET_WEIGHT|0.1|
|QUIET_SLACK_S|2.0|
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

## 1. 逐事件逐切片硬对照

SREV无V3同等可信度状态，记录其原始状态和解龄；A/B弱状态下的数值仅为内部候选。深度名义2σ为固定水平条件剖面，非校准置信区间，*为扫描边界。

|事件/参考深度km|切片|水平误差 SREV/A/B km|SREV深度km|A深度[2σ] / 状态|B深度[2σ] / 状态|SREV状态/解龄s|
|---|---|---|---:|---|---|---|
|1150076/33.8|first|17.58/17.23/17.22|10|50 [21.0–200.0]* / weak/weak|50 [21.0–200.0]* / weak/weak|updating/0.0|
|1150076/33.8|+5|3.42/6.62/6.52|30|35 [24.9–52.1] / converged/point|35 [24.9–52.1] / converged/point|updating/0.0|
|1150076/33.8|+10|7.02/11.05/11.11|30|35 [30.8–45.4] / converged/point|35 [30.9–45.4] / converged/point|updating/0.0|
|1150076/33.8|+20|3.58/8.73/8.96|20|35 [29.7–42.8] / converged/point|35 [29.8–43.0] / converged/point|updating/0.0|
|1150076/33.8|last|0.74/13.04/13.06|20|35 [26.2–40.5] / weak/weak|35 [26.4–40.6] / weak/weak|updating/2.0|
|1150077/67.1|first|9.05/19.64/19.65|10|185 [74.9–200.0]* / weak/weak|185 [75.0–200.0]* / weak/weak|updating/0.0|
|1150077/67.1|+5|9.21/18.10/18.07|20|125 [78.7–200.0]* / weak/weak|125 [78.7–200.0]* / weak/weak|updating/0.0|
|1150077/67.1|+10|2.02/18.10/18.07|20|125 [78.7–200.0]* / weak/weak|125 [78.7–200.0]* / weak/weak|updating/0.0|
|1150077/67.1|+20|7.36/7.70/7.70|20|90 [59.1–189.6] / weak/weak|90 [59.1–189.6] / weak/weak|updating/0.0|
|1150077/67.1|last|8.19/9.48/9.48|30|90 [58.5–188.5] / weak/weak|90 [58.5–188.3] / weak/weak|updating/0.0|
|1150086/16.7|first|30.28/17.62/17.67|10|40 [22.2–58.6] / weak/weak|40 [22.2–58.6] / weak/weak|updating/0.0|
|1150086/16.7|+5|179.38/9.62/9.62|10|5 [5.0–22.3]* / converged/weak|5 [5.0–22.3]* / converged/weak|updating/0.0|
|1150086/16.7|+10|182.31/7.32/7.30|10|10 [5.0–24.7]* / converged/weak|10 [5.0–24.7]* / converged/weak|updating/0.0|
|1150086/16.7|+20|92.66/7.24/7.22|10|5 [5.0–24.4]* / converged/weak|5 [5.0–24.4]* / converged/weak|updating/6.0|
|1150086/16.7|last|7.93/8.31/8.30|10|5 [5.0–19.4]* / converged/weak|5 [5.0–19.4]* / converged/weak|finished/49.0|
|M3.7/46.4|first|16.48/56.78/56.78|10|195 [32.3–200.0]* / weak/weak|195 [32.3–200.0]* / weak/weak|updating/0.0|
|M3.7/46.4|+5|16.06/14.90/31.34|10|40 [18.8–99.2] / weak/weak|65 [26.6–169.0] / weak/weak|updating/0.0|
|M3.7/46.4|+10|9.47/27.58/27.58|10|5 [5.0–21.0]* / converged/weak|5 [5.0–20.0]* / converged/weak|updating/0.0|
|M3.7/46.4|+20|15.09/12.40/12.37|10|10 [5.0–26.8]* / weak/weak|10 [5.0–26.1]* / weak/weak|updating/0.0|
|M3.7/46.4|last|14.70/12.40/12.37|10|10 [5.0–26.8]* / weak/weak|10 [5.0–26.1]* / weak/weak|updating/0.0|
|与那国/40.0|first|77.49/100.51/100.48|10|45 [5.0–200.0]* / weak/weak|45 [5.0–200.0]* / weak/weak|updating/0.0|
|与那国/40.0|+5|29.38/92.16/77.62|10|50 [5.0–200.0]* / weak/weak|50 [5.0–200.0]* / weak/weak|updating/0.0|
|与那国/40.0|+10|77.49/92.16/95.81|10|50 [5.0–200.0]* / weak/weak|35 [5.0–200.0]* / weak/weak|updating/4.0|
|与那国/40.0|+20|37.61/121.60/121.39|10|25 [5.0–200.0]* / weak/weak|20 [5.0–200.0]* / weak/weak|updating/0.0|
|与那国/40.0|last|6.29/120.75/120.33|10|40 [5.0–200.0]* / weak/weak|35 [5.0–200.0]* / weak/weak|updating/0.0|

## 2. 发震时刻与同批触发残差
SREV P90为用冻结SREV坐标、深度、t0及Wu2007全P模型对V3同一组触发区间中点重新计算的绝对残差P90，非SREV内部目标或原生残差。SREV t0列为绝对误差，A/B列带符号（正为晚）。

|事件|切片|t0误差 SREV/A/B s|P90 SREV/A/B s|A/B深度绝对误差km|A/B水平格缺口°|A/B相对首触发t0 s|
|---|---|---|---|---|---|---|
|1150076|first|1.00/-4.42/-4.42|1.51/0.70/0.70|16.2/16.2|218.3/218.3|-9.42/-9.42|
|1150076|+5|0.00/-3.64/-3.63|1.50/1.18/1.18|1.2/1.2|165.0/164.4|-8.64/-8.63|
|1150076|+10|0.00/-1.46/-1.46|2.04/1.68/1.69|1.2/1.2|170.0/170.1|-6.46/-6.46|
|1150076|+20|1.00/-0.46/-0.47|3.04/2.58/2.56|1.2/1.2|167.6/167.8|-5.46/-5.46|
|1150076|last|2.00/1.42/1.42|13.34/12.60/12.58|1.2/1.2|85.1/85.9|-3.58/-3.58|
|1150077|first|7.00/-4.60/-4.60|2.83/0.84/0.84|117.9/117.9|255.3/255.3|-14.60/-14.60|
|1150077|+5|6.00/-4.34/-4.34|2.80/0.97/0.96|57.9/57.9|234.4/234.4|-14.34/-14.34|
|1150077|+10|6.00/-4.34/-4.34|3.26/0.97/0.96|57.9/57.9|234.4/234.4|-14.34/-14.34|
|1150077|+20|7.00/9.12/9.12|6.97/7.14/7.14|22.9/22.9|117.1/117.1|-0.88/-0.88|
|1150077|last|5.00/10.27/10.27|11.78/8.30/8.30|22.9/22.9|126.2/126.2|0.27/0.27|
|1150086|first|4.00/-2.85/-2.86|0.99/0.86/0.86|23.3/23.3|294.8/294.8|-7.85/-7.86|
|1150086|+5|23.00/0.29/0.29|2.79/1.57/1.57|11.7/11.7|216.1/216.1|-4.71/-4.71|
|1150086|+10|23.00/0.15/0.15|3.12/1.52/1.52|6.7/6.7|225.1/225.1|-4.85/-4.85|
|1150086|+20|10.00/0.26/0.26|4.08/1.52/1.52|11.7/11.7|225.7/225.7|-4.74/-4.75|
|1150086|last|5.00/0.67/0.67|5.63/3.92/3.92|11.7/11.7|226.4/226.5|-4.33/-4.33|
|M3.7|first|5.00/-19.84/-19.84|0.86/0.18/0.18|148.6/148.6|352.1/352.1|-27.84/-27.84|
|M3.7|+5|6.00/0.48/-2.99|2.05/0.65/0.66|6.4/18.6|288.6/316.7|-7.52/-10.99|
|M3.7|+10|7.00/4.88/4.89|4.06/3.44/3.44|41.4/41.4|105.5/105.5|-3.12/-3.11|
|M3.7|+20|6.00/9.00/9.00|6.03/5.33/5.34|36.4/36.4|108.1/108.0|1.00/1.00|
|M3.7|last|6.00/9.00/9.00|5.73/5.33/5.34|36.4/36.4|108.1/108.0|1.00/1.00|
|与那国|first|9.00/9.68/9.69|1.81/0.60/0.60|5.0/5.0|300.4/300.3|-7.32/-7.32|
|与那国|+5|2.00/10.68/7.89|2.52/1.25/1.27|10.0/10.0|304.4/320.0|-6.32/-9.11|
|与那国|+10|10.00/10.68/11.40|2.79/1.25/1.29|10.0/5.0|304.4/298.4|-6.32/-5.60|
|与那国|+20|3.00/18.00/18.00|14.69/8.78/8.78|15.0/20.0|124.4/120.8|1.00/1.00|
|与那国|last|2.00/18.00/18.00|18.96/10.44/10.43|0.0/5.0|198.7/201.9|1.00/1.00|

## 3. 状态门控及静默支撑

|分支|事件|切片|格/触发/静默站|深度近场高SNR站|水平歧义km|静默代价|水平/深度拒绝原因|
|---|---|---|---|---:|---:|---:|---|
|A|1150076|first|6/11/0|19|160.2|0.00|horizontal ambiguity>50km; horizontal weak; depth boundary; absolute span>80km; relative span>1.2|
|A|1150076|+5|10/19/0|34|32.0|0.00|—|
|A|1150076|+10|32/54/0|54|18.9|0.00|—|
|A|1150076|+20|45/74/0|54|18.9|0.00|—|
|A|1150076|last|64/103/0|54|18.9|0.00|horizontal p90 residual>4s; horizontal weak|
|A|1150077|first|11/17/0|28|145.2|0.00|horizontal ambiguity>50km; horizontal cell azimuth gap>240; horizontal weak; depth azimuth gap>220; depth boundary; absolute span>80km|
|A|1150077|+5|15/24/0|34|67.2|0.00|horizontal ambiguity>50km; horizontal weak; depth azimuth gap>220; depth boundary; absolute span>80km|
|A|1150077|+10|15/24/0|34|67.2|0.00|horizontal ambiguity>50km; horizontal weak; depth azimuth gap>220; depth boundary; absolute span>80km|
|A|1150077|+20|29/51/0|34|18.8|0.00|horizontal p90 residual>4s; horizontal weak; absolute span>80km; relative span>1.2|
|A|1150077|last|37/61/0|34|18.8|0.00|horizontal p90 residual>4s; horizontal weak; absolute span>80km; relative span>1.2|
|A|1150086|first|6/11/0|9|448.0|0.00|horizontal ambiguity>50km; horizontal cell azimuth gap>240; horizontal weak; depth azimuth gap>220|
|A|1150086|+5|14/25/0|9|36.6|0.00|depth boundary|
|A|1150086|+10|22/36/0|9|19.0|0.00|depth boundary|
|A|1150086|+20|29/47/0|9|19.0|0.00|depth boundary|
|A|1150086|last|37/59/0|9|19.0|0.00|depth boundary|
|A|M3.7|first|3/6/0|7|791.0|0.00|cells<6; horizontal ambiguity>50km; horizontal cell azimuth gap>240; horizontal weak; near high-SNR early picks<8; depth azimuth gap>220; no shaken station within 50km; depth boundary; absolute span>80km|
|A|M3.7|+5|7/11/0|11|358.2|0.00|horizontal ambiguity>50km; horizontal cell azimuth gap>240; horizontal weak; depth azimuth gap>220; absolute span>80km; relative span>1.2|
|A|M3.7|+10|11/16/0|19|25.3|0.00|depth boundary; depth RMS>2s|
|A|M3.7|+20|18/29/0|19|18.8|0.00|horizontal p90 residual>4s; horizontal weak; depth boundary; depth RMS>2s|
|A|M3.7|last|18/29/0|19|18.8|0.00|horizontal p90 residual>4s; horizontal weak; depth boundary; depth RMS>2s|
|A|与那国|first|5/8/0|5|418.5|0.00|cells<6; horizontal ambiguity>50km; horizontal cell azimuth gap>240; horizontal weak; near high-SNR early picks<8; depth azimuth gap>220; no shaken station within 50km; depth boundary; absolute span>80km; relative span>1.2|
|A|与那国|+5|6/9/0|5|290.7|0.00|horizontal ambiguity>50km; horizontal cell azimuth gap>240; horizontal weak; near high-SNR early picks<8; depth azimuth gap>220; no shaken station within 50km; depth boundary; absolute span>80km; relative span>1.2|
|A|与那国|+10|6/9/0|5|290.7|0.00|horizontal ambiguity>50km; horizontal cell azimuth gap>240; horizontal weak; near high-SNR early picks<8; depth azimuth gap>220; depth boundary; absolute span>80km; relative span>1.2|
|A|与那国|+20|13/21/0|5|18.8|0.00|horizontal p90 residual>4s; horizontal weak; near high-SNR early picks<8; depth boundary; absolute span>80km; relative span>1.2|
|A|与那国|last|21/34/0|5|18.8|0.00|horizontal p90 residual>4s; horizontal weak; near high-SNR early picks<8; depth azimuth gap>220; depth boundary; absolute span>80km; relative span>1.2|
|B|1150076|first|6/11/674|19|80.1|0.00|horizontal ambiguity>50km; horizontal weak; depth boundary; absolute span>80km; relative span>1.2|
|B|1150076|+5|10/19/645|34|32.1|0.01|—|
|B|1150076|+10|32/54/587|54|18.9|0.19|—|
|B|1150076|+20|45/74/565|54|18.9|1.62|—|
|B|1150076|last|64/103/565|54|18.9|0.59|horizontal p90 residual>4s; horizontal weak|
|B|1150077|first|11/17/650|28|129.5|0.00|horizontal ambiguity>50km; horizontal cell azimuth gap>240; horizontal weak; depth azimuth gap>220; depth boundary; absolute span>80km|
|B|1150077|+5|15/24/626|34|67.3|0.02|horizontal ambiguity>50km; horizontal weak; depth azimuth gap>220; depth boundary; absolute span>80km|
|B|1150077|+10|15/24/615|34|67.3|0.02|horizontal ambiguity>50km; horizontal weak; depth azimuth gap>220; depth boundary; absolute span>80km|
|B|1150077|+20|29/51/0|34|18.8|0.00|horizontal p90 residual>4s; horizontal weak; absolute span>80km; relative span>1.2|
|B|1150077|last|37/61/0|34|18.8|0.00|horizontal p90 residual>4s; horizontal weak; absolute span>80km; relative span>1.2|
|B|1150086|first|6/11/689|9|447.9|0.00|horizontal ambiguity>50km; horizontal cell azimuth gap>240; horizontal weak; depth azimuth gap>220|
|B|1150086|+5|14/25/675|9|36.6|0.03|depth boundary|
|B|1150086|+10|22/36/675|9|19.0|0.04|depth boundary|
|B|1150086|+20|29/47/675|9|19.0|0.05|depth boundary|
|B|1150086|last|37/59/675|9|19.0|0.05|depth boundary|
|B|M3.7|first|3/6/696|7|791.0|0.00|cells<6; horizontal ambiguity>50km; horizontal cell azimuth gap>240; horizontal weak; near high-SNR early picks<8; depth azimuth gap>220; no shaken station within 50km; depth boundary; absolute span>80km|
|B|M3.7|+5|7/11/684|11|325.2|0.23|horizontal ambiguity>50km; horizontal cell azimuth gap>240; horizontal weak; depth azimuth gap>220; absolute span>80km; relative span>1.2|
|B|M3.7|+10|11/16/664|19|25.3|0.32|depth boundary; depth RMS>2s|
|B|M3.7|+20|18/29/653|19|18.8|0.18|horizontal p90 residual>4s; horizontal weak; depth boundary; depth RMS>2s|
|B|M3.7|last|18/29/653|19|18.8|0.18|horizontal p90 residual>4s; horizontal weak; depth boundary; depth RMS>2s|
|B|与那国|first|5/8/692|5|398.3|0.01|cells<6; horizontal ambiguity>50km; horizontal cell azimuth gap>240; horizontal weak; near high-SNR early picks<8; depth azimuth gap>220; no shaken station within 50km; depth boundary; absolute span>80km; relative span>1.2|
|B|与那国|+5|6/9/689|5|274.4|0.18|horizontal ambiguity>50km; horizontal cell azimuth gap>240; horizontal weak; near high-SNR early picks<8; depth azimuth gap>220; no shaken station within 50km; depth boundary; absolute span>80km; relative span>1.2|
|B|与那国|+10|6/9/689|5|294.4|0.73|horizontal ambiguity>50km; horizontal cell azimuth gap>240; horizontal weak; near high-SNR early picks<8; depth azimuth gap>220; depth boundary; absolute span>80km; relative span>1.2|
|B|与那国|+20|13/21/689|5|18.8|0.56|horizontal p90 residual>4s; horizontal weak; near high-SNR early picks<8; depth boundary; absolute span>80km; relative span>1.2|
|B|与那国|last|21/34/689|5|18.8|1.19|horizontal p90 residual>4s; horizontal weak; near high-SNR early picks<8; depth azimuth gap>220; depth boundary; absolute span>80km; relative span>1.2|

## 4. 按切片统计及消融结论

|切片|水平误差中位 SREV/A/B km|A/B水平收敛数|A/B深度point数|
|---|---|---|---|
|first|17.58/19.64/19.65|0/0|0/0|
|+5|16.06/14.90/18.07|2/2|1/1|
|+10|9.47/18.10/18.07|3/3|1/1|
|+20|15.09/8.73/8.96|2/2|1/1|
|last|7.93/12.40/12.37|1/1|0/0|

|事件|V2末端t0绝对误差s|A/B末端t0绝对误差s|A/B末端水平误差km|A/B末端P90s|
|---|---:|---|---|---|
|1150076|81.94|1.42/1.42|13.04/13.06|12.60/12.58|
|1150077|77.85|10.27/10.27|9.48/9.48|8.30/8.30|
|1150086|66.67|0.67/0.67|8.31/8.30|3.92/3.92|
|M3.7|17.82|9.00/9.00|12.40/12.37|5.33/5.34|
|与那国|83.37|18.00/18.00|120.75/120.33|10.44/10.43|

高置信深度误放行按用户目标误差≥10km；水平误收敛按前轮描述性误差>20km（不是新增求解门控）。分母只包含放行切片，重复切片不独立。SREV无同等状态，不直接比较误放行率。
A: 深度point 3/25, range 0/25, weak 22/25, 误放行 0/3, 名义区间覆盖 3/3；水平converged 8/25, 误收敛 1/8（M3.7 +10 27.58km）。
B: 深度point 3/25, range 0/25, weak 22/25, 误放行 0/3, 名义区间覆盖 3/3；水平converged 8/25, 误收敛 1/8（M3.7 +10 27.58km）。

两分支水平绝对误差差异中位数0.026km，最大16.43km（M3.7 +5）。末端差异均不足0.5km；静默未带来可靠一致收益，M3.7+5反而由14.90增至31.34km，与那国+5改善92.16→77.62km但仍偏差大。两者同样存在误收敛，暂优先保留更简单的A作为离线对照，不代表批准生产。

0076/0077/0086末端V2的67–83秒级t0飞偏消失，但与那国首个合格触发约晚于参考发震17秒，末端两分支均撞因果上界、相对真值仍晚18秒；物理上界只保证相对于观测触发的因果性，不能保证真实发震时刻。0076末端深度35km虽误差1.2km，P90约12.6秒令水平及深度均降级。0077末端水平9.48km接近SREV，深度90km误差22.9km、P90 8.30秒，未放行。0086首报17.62/17.67km，之后四切片7.22–9.62km，末端8.31/8.30km近SREV 7.93km；仅五切片验证不能证明中间每帧无跳变。M3.7深度均弱，但+10水平27.58km仍误收敛。与那国+10两分支均弱，格缺口304.4/298.4°；末端仍120km级且P90>10s，不能宣布修复海域水平。

## 最终三个问题

1. **消融结论：哪个更稳，末端漂移是否彻底消除？** 两分支末端近乎相同，无界静默与无因果上界引发的67–83秒级后期漂移已消失；A更简单，B未证明稳定增益。仍有与那国+18秒、0077+10.27秒、M3.7+9秒真实t0误差及残差失配，不是全部误差消失。两个分支共享三处修复，不能把全部改善单独归因静默。

2. **相比SREV，水平、深度与安全降级是否全面达标？** 否。0086后四切片水平7–10km且末端近SREV，0076三个点深度误差1.2km；0077未恢复高精度点，0076末端降级。与那国+10误收敛消除但末端仍120km。两分支各0/3深度误放行（仅一场独立事件），各1/8水平误收敛（M3.7+10），未达0误收敛；SREV无同等门控，不可直接比较安全率。

3. **是否具备冻结算法设计规范并进入Rust离线影子实现的条件？** No-Go。可冻结因果上界、静默有界及门控修复的实验记录与不变量，尚不能冻结完整算法或开始Rust实现。单侧远震水平、早窗深度和置信度仍未满足硬指标；上线前仍需1–2场新完整>80km深震独立盲测。本轮停止，等待审查。
