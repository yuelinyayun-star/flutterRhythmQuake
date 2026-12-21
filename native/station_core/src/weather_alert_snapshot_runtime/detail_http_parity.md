# Weather-alert detail HTTP policy parity

Scope: the actual `ChinaWeatherAlertMapService.fetchAlertDetail` operation.
No map-list transport, shared HTTP reactor, NIED, UI, default production
setting or live host changed.

## Loopback evidence (Windows)

The original Dart IO path and the detail-specific Rust policy both use real
HTTP on fixed numeric loopback fixture ports. They see:

| case | old behavior preserved |
| --- | --- |
| 301, 302, 303, 307, 308 | follow GET after fully draining that response |
| 300, 304, 305, 306, 309, 404, 503, or empty final 200 | return no detail |
| same origin, same host/different port, and 127.0.0.1 to localhost | preserve Referer and gzip; Chrome UA only for the first request, SDK Dart UA on the redirect |
| missing Location, redirect loop, and a chain beyond five redirects | return no detail |
| two Location values written by the Dart fixture server | server folds them to a comma-separated value; old client follows that literal relative URI |
| `.html` aliases / repeat calls | one in-flight operation and original 64-entry LRU/model identity |
| map stop | does not cancel a detail fetch |
| 8 seconds across a chain | resolve aliases empty and permit retry; active old network request may still follow a late redirect but cannot update the new cache |

The test includes an additional scope guard: URL credentials and an
out-of-scope loopback port must not open another connection in the candidate.
There is no supported userinfo credential scheme for this detail source.

## Candidate and open blocker

The independent `RQ_NATIVE_WEATHER_ALERT_DETAIL_HTTP_POLICY=true` switch is
off by default. Rust owns redirect selection, the one deadline across all
hops, late/non-publishing wire chains, request coalescing, cache and parse.
The Dart platform adapter only provides a one-hop `HttpClient` operation,
URI reference normalization and output models. It neither follows redirects
nor starts an application-level timer. This scope deliberately preserves old
Dart IO framing/decompression, proxy and TLS behavior. The prior cache-only
`RQ_NATIVE_WEATHER_ALERT_DETAIL` candidate and the default legacy path remain.

**Do not switch physical detail HTTP to shared WinHTTP yet.** In a controlled
test the server sent one complete valid gzip member, but advertised a
compressed Content-Length 23 bytes greater and closed early. Dart IO rejects
the response (as does the policy candidate). The current shared Windows
native client returns status 200 with the decoded usable body. Its ABI gives
the original header and decoded bytes, not the number of compressed bytes
read, so a detail-specific policy cannot repair that mismatch from the
current ABI. A later opt-in wire-validation contract would have to expose or
validate raw compressed body length before decoding. Merely changing User-Agent
does not make the old and native wire contracts equivalent.

The weather list may have the same compressed-length limitation because it
uses the same transport. Its redirect User-Agent is a separate issue; neither
was changed or revalidated here. No deployed HTTPS endpoint, production
proxy, device package, or installed app was tested.

## Windows ordinary detail entry default (2026-12-17)

With the Windows station-core deployment, ordinary fetchAlertDetail now
uses the existing Rust HTTP policy/parse owner by default. No environment
flag is required or expected; no Dart cache, policy deadline, redirect loop
or parser is used as a fallback after an ABI/open failure. The exception is
explicit before any request. A reference-only test instance still permits
the old route for same-DLL A/B; non-Windows defaults are unchanged.

Dart continues to perform a single physical HttpClient hop with automatic
redirects disabled, drain body/validate framing and gzip, and return the
result to Rust. The separate native WinHTTP transport's acceptance of
misdeclared compressed length remains an audit only. Changes do not touch
the alert-map list itself or deployed endpoints.

Windows same-DLL no-flag regression and real local HTTP A/B: 13/13,
including redirect status and headers, invalid/empty/truncated inputs,
loop/limit, cache/alias/model identity, the 8-second Rust deadline (zero
Dart timers), late responses, and strict test-only origin safety.
Evidence: tmp/whews_heartbeat_20261217/weather-detail-windows-default.log.

## Android ordinary detail entry default (2026-12-17)

Ordinary Android `ChinaWeatherAlertMapService.fetchAlertDetail` now defaults to
the same `NativeWeatherAlertDetailHttpOwner` (`androidDefault`) without any
environment flag and without silent Dart fallback. Missing library or ABI
mismatch throws `StateError('Could not start Rust weather detail owner: ...')`
before any HTTP request. Dart keeps only single-hop `HttpClient` I/O (with
automatic redirects disabled and full body/gzip framing drain) and model
presentation; Rust owns request coalescing, `.html` alias merging, 64-entry LRU
cache, redirect policy, 8-second logical deadline, late-response suppression,
and payload parsing. The alert-map list is untouched.

Verification:
- Rust unit tests: `cargo test --locked --manifest-path native/station_core/Cargo.toml --lib weather_alert_snapshot_runtime::detail` (5/5 passed).
- Host same-DLL parity & regression (`test/native_weather_alert_detail_test.dart`, `test/native_weather_alert_detail_http_loopback_test.dart`, `test/weather_alert_detail_legacy_http_oracle_test.dart`, `test/native_weather_alert_detail_android_parity_test.dart`): 12/12 passed, covering saved CMA `alarminfo` payload, concurrent `.html` alias coalescing, cross-origin/loop/limit redirects, 64-entry LRU eviction, 8-second timeout & late-response suppression, half-gzip and short-`Content-Length` gzip rejection, and `defaultOwnerForPlatform` policy.
- Missing-ABI fail-fast check (`test/native_weather_alert_detail_required_abi_test.dart` with `RQ_TEST_WEATHER_MISSING_DLL=1` and non-existent library path): 1/1 passed (`StateError`, 0 HTTP requests).
- Android ARM64 APK build (`flutter build apk --debug --target-platform android-arm64`, 62.0s): `build/app/outputs/flutter-apk/app-debug.apk` (336,333,862 bytes, SHA-256 `018B54BC7D522A000F4220ED00786A55502F214D58F927261299D765CF086040`). Extracted `lib/arm64-v8a/librq_station_core.so` (45,817,880 bytes, SHA-256 `AB6D4078A82AB78BCE9C95F966F6DB5D716C00498457C9CD09AB611D0FADEEA2`) verified via `llvm-readelf -h` (`ELF64` / `AArch64`) and `llvm-nm -D --defined-only` (all 6 `rq_weather_detail_http_*` symbols plus `rq_station_core_abi_version`).
- Real-device install/run: not performed.
