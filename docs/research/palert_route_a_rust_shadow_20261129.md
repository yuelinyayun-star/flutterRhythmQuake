# P-Alert Route A Rust 独立影子模块：阶段2最终验收（2026-11-30）

**结论：冻结回放工程一致性通过（25/25），独立影子模块验收完成。不是生产上线许可。**

## 1. 实现范围与复现
影子模块 native/station_core/src/palert_wavefront_hyp.rs；Cargo feature palert-wavefront-shadow 默认关闭，lib.rs 仅 test 或显式 feature 编入，构造器还要求 enabled=true。复用 PAlertSrev::floor 与内嵌 Wu2007 P 走时表；没有生产调用者。本轮未修改任何 Rust 源码；未修改 NIED、p42、地图、检出、默认输出；未读取波形，未构建安装APP或提交Git。
冻结Python使用1.25倍因果floor与0.40gal过噪下限，保持全P、无静默、无振幅融合。fixture 从五场原始在线标量与冻结SREV关联日志生成（执行Python脚本定义前缀，不重新求解），不输入Python估计值或官方震源。Python底噪仅用于断言。条件性关联回放，不是独立实时检出验收。
430帧，338146逐站底噪值，25个切片。底噪测试逐值断言绝对差<1e-12 gal（不是声明浮点位级完全相同）。原始release编译曾超时；延长会话超时后成功，未改变release配置。实际编译5m16s，指定回放测试1.42s。

PowerShell（仓库根目录）：
```powershell
$env:RQ_ROUTE_A_FIXTURE=(Resolve-Path 'tmp/srev_nied_migration_20261125/palert_route_a_20261129/route_a_fixture.json').Path
$env:RQ_ROUTE_A_OUTPUT=Join-Path (Get-Location) 'tmp/srev_nied_migration_20261125/palert_route_a_20261129/route_a_rust_result.json'
cargo test --release --offline --manifest-path native/station_core/Cargo.toml --features palert-wavefront-shadow palert_wavefront_hyp::tests::frozen_replay -- --exact --nocapture
py -3 tmp/srev_nied_migration_20261125/palert_route_a_20261129/compare_rust.py
cargo test --release --offline --manifest-path native/station_core/Cargo.toml --features palert-wavefront-shadow --lib
cargo check --offline --manifest-path native/station_core/Cargo.toml
cargo check --offline --manifest-path native/station_core/Cargo.toml --features palert-wavefront-shadow
```
全量测试时将 RQ_ROUTE_A_OUTPUT 指向 route_a_rust_fulltest.json 以保留独立性能测试。必须设置fixture环境变量，缺失时测试函数早退，不能据此声称实际回放。

## 2. 对齐验收
在读取Rust输出之前固定工程验收门槛：水平≤0.1km，深度档位完全一致，两套t0分别≤20ms，区间端点≤0.2km；水平/深度状态、选站顺序与干扰深度档位全部一致，底噪差<1e-12gal。未根据结果放宽。下表的深度缺失在双方均缺失时记一致（差0），不是有效0km深度。

|事件|切片|水平差km|深度候选差km|水平t0差ms|深度t0差ms|H/Z状态|选站一致|区间端点差km|estimate ms|
|---|---|---:|---:|---:|---:|---|---|---:|---:|
|1150076|first|0.000000000|0|0|0|weak/weak|是|0.000000000|16.855|
|1150076|+5|0.000000000|0|0|0|converged/weak|是|0.000000000|42.353|
|1150076|+10|0.000000000|0|0|0|converged/point|是|0.000000000|96.129|
|1150076|+20|0.000000000|0|0|0|converged/point|是|0.000000000|129.215|
|1150076|last|0.000000000|0|0|0|weak/weak|是|0.000000000|159.912|
|1150077|first|0.000000000|0|0|0|weak/weak|是|0.000000000|33.806|
|1150077|+5|0.000000000|0|0|0|converged/range|是|0.000000000|46.818|
|1150077|+10|0.000000000|0|0|0|converged/range|是|0.000000000|41.526|
|1150077|+20|0.000000000|0|0|0|weak/weak|是|0.000000000|79.189|
|1150077|last|0.000000000|0|0|0|weak/weak|是|0.000000000|90.220|
|1150086|first|0.000000000|0|0|0|weak/weak|是|0.000000000|10.652|
|1150086|+5|0.000000000|0|0|0|converged/weak|是|0.000000000|24.289|
|1150086|+10|0.000000000|0|0|0|converged/weak|是|0.000000000|38.642|
|1150086|+20|0.000000000|0|0|0|converged/weak|是|0.000000000|37.573|
|1150086|last|0.000000000|0|0|0|converged/weak|是|0.000000000|47.470|
|M3.7|first|0.000000000|0|0|0|weak/weak|是|0.000000000|9.190|
|M3.7|+5|0.000000000|0|0|0|weak/weak|是|0.000000000|15.434|
|M3.7|+10|0.000000000|0|0|0|weak/weak|是|0.000000000|37.592|
|M3.7|+20|0.000000000|0|0|0|weak/weak|是|0.000000000|51.553|
|M3.7|last|0.000000000|0|0|0|weak/weak|是|0.000000000|47.704|
|与那国|first|0.000000000|0|0|0|weak/weak|是|0.000000000|9.073|
|与那国|+5|0.000000000|0|0|0|weak/weak|是|0.000000000|11.232|
|与那国|+10|0.000000000|0|0|0|weak/weak|是|0.000000000|11.200|
|与那国|+20|0.000000000|0|0|0|weak/weak|是|0.000000000|19.651|
|与那国|last|0.000000000|0|0|0|weak/weak|是|0.000000000|34.956|

水平、深度、两种t0、P90残差、剖面代价、区间端点的最大差均为0（按JSON解析后的数值）；水平歧义最大差3.552713678800501e-15 km，为浮点舍入。方位缺口最大差0。H/Z状态各25/25，水平/深度选站各25/25，因果底噪338146/338146断言通过。无需修正Rust求解器。第二次全量测试的25个回放结果除计时字段外全部相同。

## 3. Release 性能
AMD Ryzen 7 7435H（8核16线程），rustc/cargo 1.99.0，Windows，仓库原始release配置（thin LTO, codegen-units=1）。计时来自指定冻结回放单测的Instant，ingest共430次、estimate共25次，线性百分位插值；不包含关联observe、输入JSON解析、网络、UI、其他生产线程。estimate是每次求解耗时而非430帧全部执行求解；每场仅5次，P95为描述性统计，不是实时上限。

|事件|ingest n|P50 ms|P95 ms|max ms|estimate n|P50 ms|P95 ms|max ms|
|---|---:|---:|---:|---:|---:|---:|---:|---:|
|总体|430|0.319|0.630|1.181|25|37.592|122.597|159.912|
|1150076|119|0.437|0.670|1.181|5|96.129|153.773|159.912|
|1150077|47|0.276|0.484|0.587|5|46.818|88.014|90.220|
|1150086|81|0.275|0.374|0.634|5|37.573|45.705|47.470|
|M3.7|91|0.302|0.628|0.659|5|37.592|50.783|51.553|
|与那国|92|0.346|0.550|1.127|5|11.232|31.895|34.956|

## 4. 编译与回归
- 指定 release frozen_replay：1 passed，0 failed，220 filtered out；真实fixture已加载。
- 全量 release --lib：启动221个测试，命令退出0，包含真实fixture二次回放。输出截断未保留完整最终计数行，但实际命令用LASTEXITCODE门控，成功进入后续两种check并退出0。
- 默认 cargo check：成功。显式 shadow feature cargo check：成功。
- git diff --check：通过，只有已有CRLF换行提示。
- 默认feature未打开；无APP构建、安装、生产调用或Git提交。

## 5. 文件与 SHA256

|文件（工程相对路径）|字节|SHA256|
|---|---:|---|
|tmp/srev_nied_migration_20261125/audit_palert_route_a_20261129.py|19602|331a7d8f235377c22631d46faa17c5b372b70106af58415c186d34841a50581b|
|tmp/srev_nied_migration_20261125/palert_route_a_20261129/diagnostics.json|827818|213c6f9e638e220a12edcf8e91372e0a1035025659eeaa7706554a7b5460d3fa|
|tmp/srev_nied_migration_20261125/palert_route_a_20261129/route_a_fixture.json|7605690|ee9e25e149019b0ce139898d3da876d745264708083832acbd934065253d5b72|
|tmp/srev_nied_migration_20261125/palert_route_a_20261129/compare_rust.py|3673|2613bd7275ef566a9523d2091a8b90693fc258fb315bac6c5e65090059b72fd1|
|tmp/srev_nied_migration_20261125/palert_route_a_20261129/route_a_rust_result.json|87052|5a0ba76bb9b012bd30186d53e012269864aafdaae14f039c7ebcc23d4bb90f49|
|tmp/srev_nied_migration_20261125/palert_route_a_20261129/route_a_rust_fulltest.json|86865|f5fb6b286db4bb0a03865302e5dcfca2ec9450d8efd71a11b80b13fc165eb4c4|
|tmp/srev_nied_migration_20261125/palert_route_a_20261129/route_a_parity.json|16842|c4dd98fc5f22ea42497cb7b681762c81fb881093b131ae05bf0215e6289f972a|
|native/station_core/src/palert_wavefront_hyp.rs|18138|9116aca0caebd8ee2e5da39f7405574e68bf935da0cc9bf30e4492d3048bb1d3|
|native/station_core/src/palert_srev.rs|9474|ecf15c3cc6694ba94658905097100636473cfd19e289d3e4698dc961d8346931|
|native/station_core/vendor/srev-detector/src/taiwan_wu2007.bin|1693128|c6f58122de3c08cf823416a9a20c4d91494d0de547d5a11f1f67ee3e1297152f|
|native/station_core/Cargo.toml|1540|ff82d78b693744c3805770b1a44cdf62e1f3a4e6f467d0821f3c6b20d47b807f|
|native/station_core/src/lib.rs|9507|c51d9022635c5acb9e777243195750fd0f8514d7d157de12386a50fe4b5d1abe|

## 6. 最终验收与保留限制
阶段1既定放行目标已达成，阶段2独立影子工程一致性通过。已知物理限制不因Rust迁移而消失：0076 +5s水平误收敛25.23km，0077早窗70km候选与44.08–129.32km范围覆盖67.1km但非点解，末端仍weak；与那国全部5切片安全降级。无新增完整>80km深震独立盲测；五切片不代表全帧稳定性，性能也未覆盖整条实时链路。默认关闭，禁止生产自动发布。完成后停止，等待用户审查。
