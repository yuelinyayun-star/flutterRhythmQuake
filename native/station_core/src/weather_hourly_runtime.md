# Domestic hourly weather candidate

`ChinaWeatherHourlyService` keeps its existing public API and state model.
On platforms with station-core, `RQ_NATIVE_WEATHER_HOURLY=true` selects Rust
for the authoritative station JSONP, hourly validity/UTC conversion, daily
validity and optional life indices, current observation, and minute rain
normalization. The native candidate runs only one parser for each response;
Dart maps normalized payloads to the existing immutable model objects.
The switch is off by default. Web and other hosts without station-core keep
the existing parsing path.

## Full Rust scheduling candidate

`RQ_NATIVE_WEATHER_HOURLY_OWNER=true` independently selects the complete Rust
business owner through the same `ChinaWeatherHourlyService` constructor. It
supersedes the parser-only switch for this instance. Rust owns the 10-minute
poll, wall-clock freshness and forecast-expiry checks, the active location
and its generations, the Lookup → Forecast → Current → Rain request sequence,
and every request's 15-second deadline. It preserves the optional current/rain
failure and existing snapshot/error behavior. Pausing stops the poll but lets
an old I/O future complete under its stale generation. Closing drops future
activity and no result reaches the disposed notifier; pending callers finish
on their original response or deadline.

The host only executes the typed GET against its existing HTTP/proxy adapter
and presents Rust snapshots using the existing models. Rust constructs the
source URI components (including the exact absence of an empty query
delimiter). The Dart adapter adds no timer or timeout. Real HTTP execution
remains provided by the host (an injected client in offline tests); switching
to a different native network transport is not claimed here.

`test/native_weather_hourly_parity_test.dart` exercises both old and native
paths at the actual public entry points with the same MockClient replies.
It compares full snapshots and exact request URLs, freshness/expiry/recovery,
previous-location completions, periodic wake/timeout and disposal. The
ordinary flag test waits for a real native timeout with no Dart timer.
Fixtures are real Beijing and Yiwu forecast/observation, a real Beijing
station envelope, a synthetic Yiwu station envelope consistent with its
actual area ID, and synthetic minute-rain edge inputs. No public source was
contacted.

## Windows production default (2026-12-17)

Ordinary Windows ChinaWeatherHourlyService construction now requires the
single Rust owner, without RQ_NATIVE_WEATHER_HOURLY_OWNER or a Dart business
fallback. ABI/open errors propagate at construction (before a GET) and do
not create a Legacy timer. Unit-test harnesses with no requested DLL can
still exercise compatibility; same-DLL A/B explicitly invokes the old path
only for reference. Other OS defaults are unchanged and not counted.

The Windows default client is the existing Dart OS HTTP implementation,
not the alternate WinHTTP client; no native-source transport flag is
needed. This preserves the existing transport's body completeness behavior.
Rust owns business selection, forecast decoding, cache/timeline, periodic
refresh, logical response deadline, and generation/late-response rules.
No network host, signed package, or hardware run was part of the cutover.

Windows saved/mock route and no-flag native deadline: 17/17 with the same
DLL. Missing-DLL construction fails before HTTP: 1/1. The tests cover
Beijing/Yiwu, 10-minute refresh, 15-second deadline, URL order, abort/late
response, and saved parse outcomes. Evidence:
tmp/whews_heartbeat_20261217/weather-owner-windows-default.log and
weather-owner-windows-missing-abi.log.
Actual socket loopback 1/1 (same DLL, no owner flag): replayed saved Beijing
forecast then sent half of a gzip member with the original content length.
The reference and Windows default retained the same prior hourly object
and exposed failure, with the same GET sequence. This validates only the
local OS HTTP host; no real upstream was contacted. Evidence:
tmp/whews_heartbeat_20261217/weather-owner-windows-http-loopback.log.

## Android production default (2026-12-17)

Ordinary Android `ChinaWeatherHourlyService` construction now requires the
same single Rust owner (`NativeWeatherHourlyOwner.androidDefault`) without
`RQ_NATIVE_WEATHER_HOURLY_OWNER` or a silent Dart business fallback. ABI/open
errors propagate at construction (`StateError`) before any HTTP request or
legacy timer is created. Android continues to use `createSourceHttpClient()`
(`NativeHttpClient` unless transport overrides are active) for HTTP I/O; Rust
owns location switching, parsing, Lookup -> Forecast -> Current -> Rain order,
10-minute refresh, 15-second request deadlines, cache freshness/expiry, and
stale-generation handling.

Verification:
- Rust unit tests: `cargo test --locked --manifest-path native/station_core/Cargo.toml weather_hourly` (2/2 passed).
- Functional parity & policy tests (`test/native_weather_hourly_android_parity_test.dart`, `test/native_weather_hourly_parity_test.dart`, `test/china_weather_hourly_test.dart`, `test/native_weather_hourly_owner_flag_test.dart`, `test/native_weather_hourly_windows_http_loopback_test.dart` with `RQ_STATION_CORE_LIBRARY` = host `rq_station_core.dll`): 22/22 passed, including saved Beijing/Yiwu payloads, virtual clock, failure recovery, pause/dispose cancellation, and `NativeHttpClient` local loopback HTTP parity.
- Missing-ABI fail-fast check (`test/native_weather_hourly_required_abi_test.dart` with `RQ_TEST_WEATHER_MISSING_DLL=1` and non-existent library path): 1/1 passed (throws `StateError`, zero HTTP requests).
- Android ARM64 Rust cross-compile (`aarch64-linux-android` via NDK 28.2.13676358 clang, matching `android/app/build.gradle.kts` flags): `librq_station_core.so` built cleanly (`ELF64 AArch64`) and `llvm-nm -D --defined-only` confirmed all 5 `rq_weather_hourly_owner_*` symbols plus `rq_station_core_abi_version`, `rq_weather_hourly_parse`, and `rq_weather_hourly_free`.
- Full Gradle `assembleDebug` (`flutter build apk --debug --target-platform android-arm64`) initially stalled while Gradle downloaded `arm64_v8a_debug-1.0.0-deb287481e3ce9468f3434937ced4240a70539ca.jar` (~171 MB) directly from `storage.googleapis.com` at ~24 KB/s (Gradle daemon did not inherit shell `http_proxy`/`https_proxy` and `FLUTTER_STORAGE_BASE_URL` was unset). Setting process-only `FLUTTER_STORAGE_BASE_URL=https://storage.flutter-io.cn` and `JAVA_TOOL_OPTIONS` proxy forwarding completed `assembleDebug` in 2m 48s (`build/app/outputs/flutter-apk/app-debug.apk`, 292,604,190 bytes, SHA-256 `7A52BE9AE234FC440494EA06B174788885CD101D0E2413D8AA4EAA2237D13F0E`).
- Extracted `lib/arm64-v8a/librq_station_core.so` directly from the built APK (45,817,880 bytes, SHA-256 `AB6D4078A82AB78BCE9C95F966F6DB5D716C00498457C9CD09AB611D0FADEEA2`): `llvm-readelf -h` confirmed `ELF64` / `AArch64`, and `llvm-nm -D --defined-only` confirmed all 5 `rq_weather_hourly_owner_*` symbols plus `rq_station_core_abi_version`, `rq_weather_hourly_parse`, and `rq_weather_hourly_free`.
- Real-device install/run was not performed (build-only; no real upstream contacted, no device install).
