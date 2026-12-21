# alarmMap list snapshot: Rust isolation boundary

The Dart reference is `ChinaWeatherAlertMapService.fetchNow` and its
`WeatherAlertMapItem.fromRawList` model. This slice owns only the data
boundary for the list of warnings: the row and polygon ring order, parsed
coordinate strings, source file token, warning name/level, snapshot identity,
freshness, one outstanding fetch/decode, and the owner’s start/poll/stop
lifecycle. Outside tests, its HTTP adapter executes GETs using the existing
station-core native transport and returns status/body to the same Rust owner.
The transport does not schedule polls or check freshness. Badge/geometry
rendering and the alert-detail LRU stay outside the slice.
The production service has an opt-in candidate route, turned off by default.

## Refresh ownership

`start` restores a fresh snapshot or requests an initial unforced fetch,
then schedules the existing two-minute interval. A duplicate start does not
reset the interval. The Rust owner supplies the next monotonic deadline and
dispatches due work with `advance`. Both periodic and manual unforced fetches
retain the three-minute wall-clock TTL. The HTTP future has the original
12-second limit; parsing after a valid HTTP response does not have that limit.
Stopping cancels periodic polling and invalidates that generation, but
does not clear the snapshot or immediately release a pending HTTP/parse.
An expired HTTP attempt releases loading without retrying immediately, and
its late reply cannot clear a newer request. The native adapter also closes
the expired network session; the old Dart future's underlying IO could linger. At the same instant, the Rust runtime returns the timeout notification
and next GET in the original ordering. Hosts can observe the timeout and a
new GET separately even if the resulting loading bit remains true.

The runtime accepts the current monotonic and wall clocks separately because
Dart's Timer/Future deadlines and DateTime-based cache freshness are different
clock domains. The caller drives deadline dispatch in event order, then submits
transport completion with its original Request token. This covers the
production two-minute interval and positive custom whole-millisecond intervals,
not Dart zero-duration timers or browser-specific timer clamping. Late native
wakeups coalesce very overdue periodic ticks, not requests or publications.

A successful, nonempty HTTP body follows existing SHA-256 identity semantics:
the same bytes refresh freshness without publishing again. A non-200, empty,
or transport-failed response leaves prior contents/freshness alone. A successful
nonempty body whose parse returns the old canonical empty value is **not**
an HTTP error. It updates the snapshot (possibly publishing empty); invalid
bodies returning the same canonical empty object do not publish it twice.
A valid empty data array is a different list. Outstanding HTTP or parsing
from a stopped generation cannot publish after stop/restart.

## Existing fixture and reproducible checks

`test/fixtures/cut18_weather_badges/alarmMap-sample.json` records three
original alert rows and their source response hash; it is not a full national
snapshot. The oracle reconstructs the original response envelope around
those unchanged rows. It also adds separate synthetic edge inputs for
malformed JSON/UTF-8, wrong response shape and malformed partial rings.
The expected rows and publication decisions come from the production Dart
entry via MockClient. No live endpoint is contacted.

Generate the oracle only deliberately, with
`RQ_WRITE_WEATHER_ALERT_ORACLE=1 flutter test --no-pub test/weather_alert_snapshot_rust_oracle_test.dart`.
Run Rust with `cargo test --offline --locked --lib weather_alert_snapshot_runtime::tests`
from the station-core crate. The explicit clock changes exercise the cache
contract, not application performance. The default route is still Dart.


The schedule oracle drives the real Dart `start`, `stop`, `fetchNow`,
`Timer.periodic` and `Future.timeout` using FakeAsync and MockClient. It
includes stop/start with stale HTTP in flight, both late response cases,
simultaneous timeout and poll, error without a cache update, byte-identical
refresh and cache reuse. It records every GET, loading transition and
publication, plus per-command IDs and state. Successful parsing of the real
fixture runs on Dart's normal compute loop with mocked HTTP. FakeAsync advances
timers but cannot change the direct DateTime.now() used by the old service;
the trace domain keeps the cache fresh, while a separate Rust virtual wall
clock tests expiry, including fresh first poll and expired next poll. No network
or stopwatch/throughput comparison is part of these checks.

Schedule fixture refresh (only when deliberately regenerating):
`RQ_WRITE_WEATHER_ALERT_SCHEDULE_ORACLE=1 flutter test --no-pub test/weather_alert_snapshot_schedule_oracle_test.dart`.


## Candidate service integration

`ChinaWeatherAlertMapService` branches before its legacy timer, cache checks,
digest or decoder when `RQ_NATIVE_WEATHER_ALERT_MAP=true` and station-core
FFI is supported. Its original start/stop/fetchNow methods and notifiers
remain the entry/exit points. The Rust worker schedules and dispatches its
own deadlines, obtains the body through the existing native transport,
hashes/decodes it, and publishes the normalized list. Dart only sends
intents and builds the same public model from the normalized fields in this
candidate; the original Dart HTTP path remains callable as a test oracle
with MockClient. Alert detail and UI are untouched. Web and other platforms
without station-core retain the old route.

The weather adapter keeps the original HTTPS destination, public User-Agent
and Accept headers, and Dart's default gzip negotiation. It handles the same
five GET redirect codes and at most five redirects inside one owner deadline.
It never turns on the shared P-Alert certificate exception. Loopback test
configuration is confined to the original 127.0.0.1 HTTP port, even for
redirects. `stop` still lets the held request finish under its old generation;
it does not issue a second GET or publish old bytes. At the original 12-second
deadline the owner records the same application timeout, but also releases the
native network resource instead of leaving Dart's underlying timed-out HTTP
future running. This wire-level cleanup difference does not change loading
completion, snapshot, or cache behavior. Proxy credentials, TLS/platform
trust mismatches, and unusual server content-encoding or redirect behavior
are not validated by a plain HTTP loopback fixture; native proxy/TLS behavior
belongs to the existing Rust transport, not Dart's client. Windows' shared
gzip decoder checks the framing, but exposes decoded bytes and the original
compressed Content-Length; the weather adapter can strictly check plain
Content-Length, not retry its independent compressed wire count. An early EOF
with valid gzip framing but an inconsistent compressed length is not claimed
equivalent.

Run with the freshly built isolated Windows DLL selected in
`RQ_STATION_CORE_LIBRARY`. The real service/MockClient tests continue to assert
the FFI snapshot and scheduling contract. The native HTTP test uses the same
service with a confined real loopback server, the existing Rust transport and
a virtual clock. It forbids Dart HTTP. Its opt-in case uses a native worker
wake through the public constructor and confirms that Dart starts no timer.
Run
`flutter test --no-pub --dart-define=RQ_NATIVE_WEATHER_ALERT_MAP=true --plain-name 'flag selects native HTTP' test/native_weather_alert_http_loopback_test.dart`
to validate the flag path alone. No test requests the external provider.


## Independent detail candidate

`RQ_NATIVE_WEATHER_ALERT_DETAIL=true` separately selects Rust for detail-key
normalization, one in-flight operation per key, 64-entry last-use eviction,
malformed-result retry and JS/object field decoding. It does not enable
the map-list switch. The old `fetchAlertDetail` entry and model identity are
preserved, including .html aliasing and same-object cache hits. Existing HTTP
headers, cache-buster and eight-second timeout remain in the host transport;
the Rust owner does not duplicate that timer or own the network in this slice.
MockClient parity uses synthetic detail responses (no original saved detail
body was found), with identical HTTP intents and returned fields. No live
request, device install or production switch is performed.


The separate detail HTTP loopback test compares the default Dart owner and IO,
the Rust cache owner with the same IO, and the Rust cache owner with the
existing station-core HTTP client. A 503 followed by a relative redirect
and gzip body returns identical detail fields/cache identity. The IO paths'
wire headers match. The native client retains the supplied Chrome User-Agent
on the redirect hop, whereas the old Dart IO reinstates its Dart User-Agent.
This difference is asserted rather than skipped; the detail candidate still
uses old HTTP. No changes to shared HTTP/NIED were needed.


See [detail HTTP policy parity](detail_http_parity.md) for the independent
policy-only flag, real legacy/candidate loopback cases and the verified
compressed wire-length blocker for the shared native transport.

## Windows ordinary alarmMap default (2026-12-17)

The normal Windows map list now selects one Rust owner, without
RQ_NATIVE_WEATHER_ALERT_MAP. No Dart refresh timer, response timeout,
digest/geometry parse, or stale snapshot fallback is used when the owner
is selected. Creation checks exported bindings and fails explicitly;
non-started getters and stop do not start the owner. Non-Windows defaults
and the existing opt-in native-transport audit are unchanged.

Windows hands the Rust GET effect to the original Dart HTTP transport.
Rust retains the 2-minute normal refresh, 12-second logical deadline,
3-minute freshness, unchanged-byte suppression, and generation rules.
HTTP failure/incomplete transport retains the snapshot; malformed
nonempty HTTP 200 still publishes empty. Existing public notifiers stay.

Same-DLL no-flag combined Windows suite and actual-local socket A/B cover
the saved three polygons, unchanged body, 503, overdeclared gzip framing,
bad JSON, stale replies, timeout/refresh boundaries and detail regression.
A missing DLL yields an explicit owner error and zero HTTP requests.
Logs: tmp/whews_heartbeat_20261217/weather-list-windows-{final,http,missing-abi}.log.
No upstream, performance, package deployment, or hardware verification.
Final combined run: 16 passed, the intentionally separate missing-DLL
case skipped; in its own configured run missing DLL passed 1/1. Isolated
ordinary no-flag path passed both actual-socket A/B and real held-wire
12-second Rust deadline. The latter recorded zero Dart 12-second timers
(weather-list-windows-no-flag-deadline.log). Dart analysis and scoped diff
check clean.

## Android ordinary alarmMap default (2026-12-17)

Ordinary Android `ChinaWeatherAlertMapService` list operations (`start`, `stop`,
`fetchNow`, `isRunning`, `lastFetchTime`, `hasValidSnapshot`) now default to the
same `NativeWeatherAlertOwner` (`androidDefault`) without
`RQ_NATIVE_WEATHER_ALERT_MAP` and without silent Dart fallback. Missing library
or ABI mismatch throws `StateError('Could not start Rust weather alert list owner: ...')`
before any HTTP request. Android uses `useHostHttp: true` (when not in native
loopback audit mode) so Flutter continues to execute `_listGet` via Dart's
original `http.get`, preserving legacy truncated-gzip and bad-response handling
while Rust owns list parsing, SHA-256 dedup, 2-minute polling, 3-minute TTL,
12-second deadline, and late-response/stop generation rules.

Verification:
- Rust unit tests: `cargo test --locked --manifest-path native/station_core/Cargo.toml --lib weather_alert_snapshot_runtime::tests` (8/8 passed).
- Host same-DLL parity & regression (`test/native_weather_alert_service_test.dart`, `test/native_weather_alert_list_windows_default_test.dart`, `test/native_weather_alert_list_android_parity_test.dart`): 7 passed (1 skipped missing-DLL case); missing-DLL run (`RQ_TEST_WEATHER_MISSING_DLL=1` with non-existent path) passed 1/1 (`StateError`, 0 HTTP requests). Covers saved 3-polygon `alarmMap-sample.json`, cache hit & byte-identical dedup, 503, half-truncated & overstated-`Content-Length` gzip, malformed JSON 200 -> empty publish & recovery, stop/resume stale drop, real 12-second Rust deadline (0 Dart 12s timers), and `defaultOwnerForPlatform` policy.
- Android ARM64 APK build (`flutter build apk --debug --target-platform android-arm64`, 88.6s): `build/app/outputs/flutter-apk/app-debug.apk` (336,333,267 bytes, SHA-256 `250D2CA2802B10F05483D46D5B03720F59DCAF551988AAF33E55ADD86C37D377`). Extracted `lib/arm64-v8a/librq_station_core.so` (45,817,880 bytes, SHA-256 `AB6D4078A82AB78BCE9C95F966F6DB5D716C00498457C9CD09AB611D0FADEEA2`) verified via `llvm-readelf -h` (`ELF64` / `AArch64`) and `llvm-nm -D --defined-only` (all 5 `rq_weather_alert_*` list symbols plus `rq_station_core_abi_version`).
- Real-device install/run: not performed.
