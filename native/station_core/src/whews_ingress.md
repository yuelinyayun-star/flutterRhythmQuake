# WHEWS ingress ownership — isolated parity slice

The existing `native_whews_connection` handles endpoint choices and the retry
formula. `WhewsSocketClient` still owns the transport, handshake, heartbeat and
reconnect timer. This separate candidate changes none of those, and does not
read, test against or change production authentication, rejection storage,
credentials or subscription policy.

`RQ_NATIVE_WHEWS_LOOPBACK_INGRESS` defaults to false. It selects the Rust
identity/FIFO owner only when native station-core is supported and the original
`WhewsService` is constructed with an explicit anonymous numeric loopback
`ws://127.0.0.1:<port>/ws/all` (no user info, query or fragment). The normal app
constructor cannot select this owner merely by compiling with that flag.

The candidate Rust owner retains exactly 1,024 identities in insertion order.
Remembers of a previously seen key do not move it. It owns regular-source
identity precedence (source normalization, trimmed md5, otherwise first
non-null ID/revision/time aliases, and distinct JMA EEW cancel key), accepts
unkeyed rows, and keeps its state across socket-client automatic reconnect.
Source stop/restart disposes the owner and clears it, as the legacy service
clears its `LinkedHashSet`. An existing JMA tsunami identity is passed into
the same Rust state without changing the dedicated key algorithm. The host
only marshals SDK dynamic string representations of relevant fields; it
does not send unrelated payloads through this boundary.

Existing WHEWS stream order, parse/model objects, tsunami grouping and choice
of current report, KMA snapshot fields and app owner stay unchanged. The
Windows A/B runs the original source with two isolated anonymous local
WebSockets and repo-retained Sep 17 aggregate quake rows, Oct 13 JMA/KMA and
a retained JMA tsunami row. It checks duplicate frames with and without md5,
same-md5 cancellation, reconnect replay, FIFO capacity replacement, and
stop/restart. Field comparison omits the separately sampled quake arrival
timestamp only. No provider, real notification, on-device storage, or real
endpoint is used. No qualitative or quantitative performance claim is made.

Reference checks: Rust targeted WHEWS 7/7; Windows explicit candidate 3/3;
Windows default 5/5 (candidate-only A/B skipped); Dart analysis, Android ARM64
Cargo check and git diff check pass. Actual A/B per path: three local opens,
23 quake and two tsunami events with identical output order and fields.

Existing archive quirk, not changed: if the *same* JMA tsunami Data occurs
twice in a single initial list, the earliest row may be remembered as
unselected before the selected later copy is handled, so the old source can
emit no event. This was observed with the original Dart route. Parity above
tests a single initial copy, repeated live and upon socket reconnect; changing
the upstream selection/order rule is intentionally out of scope.

## Anonymous loopback heartbeat deadline policy (2026-12-17)

The separate compile-time flag RQ_NATIVE_WHEWS_LOOPBACK_HEARTBEAT_POLICY
defaults off. Its scope is credential-free numeric IPv4 loopback at /ws/all,
with an explicit port and no query, user information or fragment. It moves only
the heartbeat deadline action into the existing Rust connection-policy ABI:
liveness re-arms when the callback is over five seconds late, otherwise it
closes; a stall closes only strictly beyond 90 seconds. The Dart timers,
watchdog, serial and alive guards, retries, and WebSocket I/O are unchanged.
No live endpoint or credential is used by the new test.
Windows isolated native build and targeted Rust tests 3/3; direct DLL ABI
comparison 8/8. Flutter 3.47.7 ran the actual silent WebSocket with the flag
off and on (2/2 on each run), including native strict-boundary comparisons.
The stall case is a deadline ABI comparison, not a 90-second socket replay.

## Anonymous loopback connection lifecycle (2026-12-17)

RQ_NATIVE_WHEWS_LOOPBACK_LIFECYCLE is a separate default-off flag for the
same anonymous numeric loopback shape. The shared ABI switches start,
generation advance, stop, stable reset and retry through Rust. The socket
client stores the returned snapshot when enabled and does not advance its
legacy counters until leaving the candidate. It still supplies the single
cancelable Dart timer as an I/O scheduler, the current-channel identity
check, and WebSocket transport. Retry delay uses the existing Rust policy;
authorization, URI selection for real sources and report selection are
unchanged. No worker or second timer is started.
Windows live loopback: default and lifecycle-flag runs each passed the same
stop/restart test; each got exactly three opens and accepted payloads [1,2,3].
A queued old retry after the second connection never opens a fourth connection.
The combined ingress/heartbeat three-flag test run passed 5/5; targeted Rust 4/4.

## Anonymous loopback native retry deadline (2026-12-17)

RQ_NATIVE_WHEWS_LOOPBACK_RETRY_DEADLINE is default off and additionally
requires the lifecycle candidate. Only the retry one-shot moves into
Rust. The existing Rust lifecycle supplies delay and generation. The
worker posts just that generation to the Dart listener. Cancellation
sends to the worker and joins it before releasing the listener; current
handle identity and current generation guard delayed dispatch. No
reconnect Dart Timer runs while this mode is in use. Heartbeat and
stability timers and all WebSocket I/O are unchanged.
Windows 3.47.7 real-loopback A/B passed 1/1 on both paths with the same DLL.
The closed socket reconnected, and stop/restart suppressed the queued old
retry: both paths opened three sockets and delivered [1,2,3]. A Dart Zone
observed retries at 3 and 6 seconds on the reference path and zero matching
timers on the Rust path. Targeted Rust tests 4/4 include resetting the
backoff after the stability transition, not a real minute-long stability run.
Logs: tmp/whews_heartbeat_20261217/{deadline-reference,deadline-candidate}.log.

## Anonymous loopback connection clocks (2026-12-17)

The layered RQ_NATIVE_WHEWS_LOOPBACK_CONNECTION_CLOCKS candidate requires
the lifecycle and native retry-deadline flags. The same native deadline
implementation executes the source-level 12-second handshake (plus the
legacy 2-second extension after a late wake), 20-second initial-frame
liveness, 30-second periodic heartbeat, and 60-second stability deadlines.
The periodic worker uses a fixed schedule and at most one unacknowledged
tick. Rust also tracks the heartbeat watchdog and its application-resume
grace window. The separately configured socket-level connection timeout
still belongs to transport, not this lifecycle.

This does not enable the default path. The validated anonymous path has
one endpoint and no credential, while the normal service has authenticated
and/or multi-endpoint branches, persisted terminal rejections, and a
Dart fallback on unsupported platforms. Neither deployment, authenticated
rejection persistence, mobile suspension nor every socket transport has
been exercised by this slice. No production-domain connection was made.
Windows same-DLL reference/candidate each passed the actual stalled-upgrade,
reconnect, and periodic ping case (1/1 each). A Dart Zone saw one legacy
30-second periodic Timer and one 60-second stability Timer, and neither in
the Rust route. The all-clock liveness and restart test group passed 3/3;
targeted Rust 5/5, including an exact watchdog-resume boundary. This did
not wait for the stability deadline to expire on a real socket.
Logs: tmp/whews_heartbeat_20261217/{clocks-reference,clocks-candidate}.log.

## Mock failover and rejection records (2026-12-17)

The opt-in lifecycle can use a strict numeric-loopback test endpoint list.
Rust uses the existing FAN retry policy over that actual list; no production
routing is replaced. The separate rejection-record flag selects the Rust
record transformer only for numeric IPv4 loopback at /ws/all. Fingerprinting
and the existing synchronized file I/O stay in the host; no token is passed
to the reducer. The record is scoped by the old normalized endpoint and
preserves other endpoint entries. Explicit credential save, terminal close
policy and subscription/authentication protocols are untouched.

Unsupported Dart hosts do not select these candidates, and a missing or
incompatible native operation is not evidence of a valid cutover. Physical
Android background/resume and authenticated deployed endpoints remain
unverified; wall-clock watchdog inputs around suspension are Rust tests.
Windows default and explicit candidate each passed 2/2 through the actual
socket client. The two local hosts were selected [0,0,0,0,0,1], with retry
decisions [3,6,12,24,48] seconds. The test shortened only those application
timers to exercise selection without a long wait (native actual deadlines
were verified in the earlier section). A synthetic 4401 persisted in a
temporary locked store without the token text, so recreating the owner
blocked the same endpoint before connecting but permitted the other
endpoint. Same-DLL direct ABI checks: retry 6/6, records 3/3, resume inputs
4/4. No Android physical resume/real credentials/live socket was used.
The current Flutter station-core loader permits only Windows and Android
and verifies base ABI version 1. That base version alone is not a probe
for newly added feature operations or optional callback symbols. Before a
production cutover the shipped binaries must explicitly exercise these
operations; no fallback result can establish Rust ownership.

## Native feature and host contract (2026-12-17)

The existing WHEWS prepare ABI reports a versioned feature map; the native
owner validates the demanded operations and actual callback exports before
startup. Explicit selection of a missing feature fails before a socket
opens. This does not change the shared station-core base ABI. A single
RQ_NATIVE_WHEWS_LOOPBACK_OWNER flag now exercises the default source
constructor's combined lifecycle, ingress and clocks through an explicit
anonymous loopback test address. The production endpoint eligibility is
not widened. The Android loader still uses librq_station_core.so and
requires the shared base ABI, then WHEWS verifies its own feature contract.
Windows tests: default 2/2, candidate 8/8, single-flag original-source bundle
4/4, routing/rejection regression 2/2. The former DLL has base ABI v1 but no
WHEWS feature contract: it fails before socket creation (negative 1/1;
artificial suspension case intentionally skipped on that DLL). Suspension
parity uses an injected wall-clock jump in the real Windows socket service,
not an Android device or a real upstream. The isolated Android ARM64
dynamic library links and its WHEWS callback/prepare exports and base ABI
symbol are present. Native-load behavior on a real Android device and
normal deployed authenticated endpoints remain unverified.
The repository's Android Gradle buildRustDebugarm64_v8a and JNI merge
completed in an isolated snapshot. The staged and merged
arm64-v8a/librq_station_core.so are byte-identical (SHA-256
BDF38777A523BECC3B5B5A3C31EADF61CB4B1CF81FBE100CC5DBFFAC4F70A87D);
AArch64 and required dynamic exports verified. JNI-only merge excludes
compileFlutterBuildDebug in the reduced snapshot, so this is not an APK
build, signing verification, or proof of device loading.

### Windows default ingress (working-tree validation)

On Windows the regular WhewsService constructor requires the Rust ingress ABI;
no define or alternate URL is required. A/B injects the original native
WebSocket transport with its destination redirected to a local fixture server
and asserts the service chose the official aggregate URI on all three connects.
The fixture uses archived original wire frames plus derived duplicate,
cancellation and FIFO cases. It checks the full unified event/status and
tsunami output trace, automatic socket retry, manual stop/restart and cleared
seen state. A separately missing DLL fails before creating a socket. The
archived JMA duplicate-snapshot quirk is unchanged. Non-JMA tsunami batch
selection, enrichment/dispatch, connection timers/endpoint/authentication
policy and all other platform defaults remain unchanged; no live network,
deployed package, device, credential or performance verification is claimed.

### Windows default anonymous aggregate reconnect

The normal aggregate route without credentials now uses the existing Rust
lifecycle reducer (generation, retry/backoff and stable reset) and one-shot
retry worker. RQ_NATIVE_WHEWS_LOOPBACK_* switches are not needed. The old
WebSocket transport, TLS, terminal-close classification and 12/20/30/60s
handshake/heartbeat/stable wake scheduling remain untouched, as do credentialed
starts, non-aggregate clients and non-Windows defaults. The reducer is the
only owner of generation/backoff while enabled, and there is no Dart retry
timer on this route. Stop cancels and joins the native worker before disposal.

The formal-URI A/B uses the original transport restricted by injection to
loopback. Both versions reconnect, match delivery/status traces, and do not
open a new socket after a pending old-generation retry is superseded by
stop/restart. The old host schedules a 3-second Dart retry; the Rust host
schedules no Dart retry timer. This is local functional evidence, not real
domain, credential, package, device or performance evidence.

### Windows default anonymous aggregate business clocks

On the same credential-free formal Windows aggregate route, Rust also owns the
12s business handshake deadline, 20s first valid frame deadline, 30s heartbeat
period, 60s stable wake, and stale/resume thresholds. The original physical
WebSocket/TLS transport still enforces its own safety timeout and sends/receives
frames. The same route validates the heartbeat and periodic ABI before any
socket attempt. Credentialed starts, station clients and other platforms keep
their prior defaults.

Formal-URI A/B redirects only the test transport to physical loopback, holding
the first handshake incomplete with a 40s wire safety cap, then letting the
next physical socket answer both pings. The old and default Rust versions have
the same status trace, reconnect count and wire bytes; the old has Dart
12/20/60s and periodic 30s timers while the Rust default has none. Joint service
suite: 18 pass, separate missing-library case skipped by design. Companion
checks (explicit anonymous test transport): four pass, including strict
thresholds, physical 20s first-frame silence and simulated resume/staleness.
No full 60s stable-reset wake, physical device suspension, real source or
credentialed timing is asserted by these tests.

### Windows default CAT/CWA snapshot report priority

For CAT and CWA only, the formal Windows WHEWS ingress now requires and calls
rq_whews_tsunami_snapshot_prefer. It chooses the retained report from the
existing host DTO using the old same-event sequence-first rule, otherwise
absolute clock order, with stable last-row selection on ties and both clocks
missing. SDK parsing, per-source batch order, historical FIFO marks, dispatch
and handling of non-map payloads are unchanged. NMEFC/JMA/NOAA/INCOIS are
outside this change. Previous ABI-1 builds lacking this export fail before
the host attempts a socket; other platform defaults remain unchanged.

The A/B harness injects the real native transport to a numeric loopback
WebSocket after asserting the formal aggregate URL. It replays the checked-in
CAT and CWA original captures and labeled derived variants (sequence vs
time, different events, missing/equal clocks, malformed Data, duplicate
snapshots and a marker). Across these variants the six entire tsunami DTOs
and snapshot flags are identical. No deployment, other platform/device,
real endpoint/credential or performance testing was performed.

Rhythm JMA was not promoted: the archived checked-in gateway decode is
not captured deployed traffic and its semantic top-level type is rejected by
the old Dart normal service. Positive archived-derived compatibility tests
rewrite that field to data; they cannot substantiate the deployed protocol.

### Windows CAT/CWA batch publication plan

The Windows default uses rq_whews_tsunami_snapshot_finish in addition to
the ingress owner. During original input iteration, ordinary messages and the
separate JMA handler still take their existing immediate path; the delayed
tsunami rows go to the Rust planner in input order. For CAT/CWA the planner
retains the report winner and first-source insertion position. It checks every
winner against pre-commit FIFO, then marks all rows, including losers, in
arrival order, and returns ordered indices of admitted DTOs. Dart forwards the
already-projected CAT/CWA DTOs only for returned indices. For other delayed
tsunami families the old host still supplies their unchanged winner policy;
the planner preserves their position amongst all other delayed sources.

Boundary coverage includes legacy raw source whitespace using time instead of
sequence, and a malformed maps DTO aborting the batch only when compared with
another map without prematurely marking the surviving report seen. Existing
JMA duplicate behavior is unchanged. No upstream traffic, deployed package,
other platform/device or performance checks were run.

### Windows default JMA snapshot admission

Windows WHEWS now uses the ingress owner to call the same Rust JMA snapshot
selector and Data-hash identity it previously called separately through the
Dart host. The push loop visits JMA rows in original batch position and only
dispatches a DTO when the native owner admits that row; this does not add
an output reorder. A losing JMA row still records its Data hash immediately,
so duplicate Data in the initial batch can suppress its selected copy, even
if the outer md5 values differ. This is deliberately preserved rather than
fixed. Other hosts retain their original default path.

The formal URI physical loopback comparison uses the unchanged archived WHEWS
clearance payload, separately marked provider forecast/observations examples
(the observation envelope is derived), invalid Data and one repeated batch
followed by manual stop/reconnect. It sees no clearance event after the
duplicate batch or following live duplicate, both documented report kinds
still reach their existing DTO parser, and the clearance does publish with
fresh ingress state. Existing asynchronous DTO completion order of different
report kinds is not fixed by this change. No credential, network deployment,
performance or physical-device validation was attempted.

### Windows default anonymous aggregate wire envelope

The formal credential-free Windows aggregate uses the existing generic Rust JSON
parser and the same owned packed DTO, then requires rq_whews_envelope_kind to
read the already decoded tree. It distinguishes scalar ignore, ordinary map,
batch array, heartbeat and pong; the socket hands the chosen map/batch to its
matching service callback. It neither parses a second copy nor normalizes the
original fields. Existing nested mutable-on-write and UTF-8/UTF-16/BOM behavior
use the same decoder. String lookup uses the last duplicate key and handles
escaped keys/values exactly as the packed map lookup did.

The existing Dart rejection/authentication branch still has priority before all
classified data/control, and secure configuration, token-bearing connections,
socket/TLS and other platforms keep their existing behavior. The formal-URI
loopback test uses captured original JMA/KMA DTOs and derived outer-wire
controls, duplicate/escaped type, scalar, malformed JSON, invalid UTF-8 and a
synthetic anonymous terminal reply. The unchanged rejection branch does not
reply to the heartbeat marked as rejected. Missing the new envelope ABI fails
before any transport attempt. No provider connection, credential, deployment,
device or performance test was performed.

### Windows default anonymous JMA EEW cancellation DTO

The normal credential-free Windows WHEWS service requires
rq_whews_jma_cancel_project. For JMA EEW this Rust projection distinguishes
training, ordinary reports and cancellation, and builds the cancellation DTO:
legacy flag precedence, source identity and report number aliases, PLUM
assumption, magnitude (including negative zero), title/class and the time
field selection. The old host DateTime construction stays in use so local
wall-clock normalization and OS timezone behavior do not change; the original
source payload is attached unchanged. Normal JMA forecasts and all KMA DTO
rules still use the existing adapter. Credentialed and non-Windows defaults
are unchanged.

The formal URI is mapped only by the test transport to a physical loopback.
The unchanged archived WHEWS normal report is used alongside explicitly
derived cancellation/training/alias fixtures because no original WHEWS
wire cancellation is available in this archive. Exact duplicate suppression,
same MD5 ordinary plus cancellation identity, training reserving its seen
identity, and explicit isCancel false overriding cancel true are preserved.
Clock precedence can mask otherwise valid AnnouncedTime; this pre-existing
behavior is recorded, not repaired. No actual provider, deployed package,
credentials, physical device or performance testing was used.

### Windows default anonymous ordinary JMA EEW DTO

The same ingress now requires rq_whews_jma_report_project and uses Rust for
ordinary JMA DTOs as well as training/cancellation. Rust applies the original
normal-report ID, title, warning/final flags, shindo and CSS palette, report
number, magnitude, position, depth and depth-label rules. It selects both
clock fields without shifting their legacy priority; Dart retains only the
existing OS-dependent local DateTime materialization and unchanged raw
source payload. The former cancellation-only export remains available with
its legacy return shape. KMA, authenticated starts and other platforms are
not promoted.

Formal-URI physical loopback A/B uses the unchanged September 17 and October
13 WHEWS JMA raw reports plus separately derived aliases/intensities. It
compares complete DTOs, original nested warning fields, negative zero,
microsecond offsets and source-specific color differences. Old exceptions
for non-string type/shindo/origin and non-finite positive depth are
preserved, along with their old seen records suppressing a repaired exact
duplicate. Old quirks such as ignored warning-area rendering in this origin
and normal/cancel event-ID alias differences are not fixed. No real
provider, device, credentials, deployment or performance checks were run.

### Windows default anonymous KMA EEW report projection

The same WHEWS ingress requires rq_whews_kma_report_project and owns KMA
EEW reporting priority, normalized MMI and category, explicit-warning or
intensity fallback, positive report number, location choice, depth/geometry,
and the ordered set of reported intensity areas. It retains the old normal
flags (cancellation/final are not interpreted for KMA). The host continues
the exact local DateTime construction, the existing FE table lookup and empty
lookup fallback for coordinates Rust declared eligible, and Dart lexical
double formatting for an intensity without an equivalent original label.
Chinese notification presentation, Jian, PEWS, credentials/token-bearing
connections and non-Windows defaults are not changed.

Physical official-URI loopback A/B uses genuine September 17 and October 13
archived WHEWS reports plus separately derived old-boundary cases. It includes
zero depth, the upstream shock wall clock taking priority over its absolute
numeric timestamp, original payload, flags, report-number and intensity
aliases, area labels, explicit Chinese and coordinate FE cases. Non-finite
positive depth still throws at the old point and the input identity is already
seen, so a fixed duplicate is still suppressed. No real upstream connection,
deployment, credential, physical device or performance testing was run.

### Shared FE lookup in the Windows KMA report

The Windows KMA WHEWS place path now also requires rq_whews_kma_fe_project.
Its static grid/name fallback and regional preference reuse the exact existing
Windows notification table and lookup helper in epicenter_regions.rs; the
build still derives one Rust table from the unchanged production Dart table.
Notifications continue to ask for native details unconditionally. The WHEWS
map path instead uses the old resource readiness snapshot: a pending
async/custom asset load yields only the base grid, an already loaded custom
resolver may supply its result, and a ready native resolver may look up
details. Rust chooses detailed/grid/old upstream fallback and adds the existing
suffix. The Dart host preserves the old load trigger and can provide an already
registered custom resolver result, but no longer chooses how to interpret or
format the FE lookup result. Existing KMA notification localization is not
reused for this map string.

The archived-report physical local A/B checks the same Seoul coordinate
before and after a deliberately delayed asset bundle, custom no-result,
cold native readiness, explicit upstream location, zero/invalid coordinates,
and both polar/180-degree boundaries. The old pending map name is not the
already-resolved detailed name, and the new path preserves that difference.
The previously released ABI without this export fails before opening a
socket. No upstream traffic, deployment, physical device or performance
test was attempted.

### Windows default anonymous CWA EEW report projection

The Windows no-credential WHEWS aggregate requires rq_whews_cwa_report_project
to produce the old CWA EEW DTO. This is not the Wolfx CWA ingress (including
Web); other hosts and the token-bearing path are unchanged. The Rust DTO
controls aliases, reported intensity/warning/color, final/nominal report
number, geometry, location, the cancellation convention and whether a raw
warning area participates. The host preserves its existing OS-local date
construction and literal/order-preserving JSON serialization for a legacy
warning-area list. The original decoded payload is kept unchanged.

The official WHEWS URI is asserted before redirecting test transport only to
a local WebSocket. Two retained original WHEWS CWA reports plus separately
derived boundary inputs are compared in full against the explicit old
projection. The case-sensitive Cancel intensity and boolean cancellation
both behave as before; boolean cancellation with strong original intensity
may still carry a true warning flag, and changing only the status on an
already seen CWA MD5 still does not admit a separate frame. Non-string origin
and invalid positive depth maintain old exceptions and seen marking. No real
endpoint, credential, deployment, device or performance test was performed.

### Windows default anonymous CEA and CEA-PR report projection

The formal no-credential Windows WHEWS aggregate maps CEA and CEA-PR through
the same Rust CEA EEW DTO. Raw source identity remains separate for ingress
FIFO, even when both routes provide the same MD5. The DTO shares the verified
WHEWS MMI parser/palette with KMA, but retains the CEA-specific alias order,
threshold and field conventions. No report time is synthesized from CreateTime
or reportTime, generic final/cancel flags do not change the original output,
and a high-priority blank string remains meaningful. The existing OS-local
origin clock representation and Dart lexical formatting of intensity remain
unchanged. Each raw source payload, including its province, is preserved.

The production URI is asserted before inserting only a numeric local physical
WebSocket transport. Both archived domestic/overseas CEA-PR reports and the
overseas CEA report are genuine captured source bodies from October 13, not
the catalog CENC fixture and not newly contacted live endpoints. The A/B adds
separate derived threshold and invalid-field cases, preserves origin/depth
exceptions and suppression of repaired duplicates already recorded by FIFO.
No credentials, live source, deployment, device or performance validation.

### Windows default anonymous ShakeAlert report projection

The formal credential-free Windows WHEWS aggregate now requires
rq_whews_sa_report_project for its original sa_eew route. Rust chooses the
old aliases, computes warning/intensity/class, retains ShakeAlert's
fractional-double sequence truncation (unlike KMA), and builds the report
DTO. The old UTC+8 source clock versus local DateTime representation and
lexical decimal display remain the host formatting operations. Ordinary
floating/string error order, raw payload, no synthesized cancel/final
flags, and the existing duplicate gate are unchanged. FAN/other ShakeAlert
sources, authenticated starts and other platforms are not promoted.

The physical local A/B fixture asserts the formal URI and uses the body
archived from an October 13 WHEWS overseas direct reception, whose event
itself is dated September 30, plus separately derived boundary specimens.
It is not a new live warning or a directory row substituted for a wire
report. Malformed higher-priority times still mask lower-priority fields;
a non-finite numeric sequence keeps its old priority over a malformed
origin and failed DTOs have already reached the legacy seen gate.
No live endpoint, credentials, deployment, device or performance testing.

### Windows default anonymous PTWC tsunami report projection

The ordinary no-credential Windows WHEWS service requires
rq_whews_ptwc_report_project for the PTWC bulletin DTO. Rust projects
level/grade/class and headline precedence, ids/report number, issue/origin/
expiry text, geometry, map and bulletin URL selection, ordered warning areas
and observations, and the old wave-height unit rules. PTWC uses this same
DTO when the existing snapshot comparison needs a PTWC report clock. CWA,
CAT, NTWC and INCOIS are not redirected. Raw payload, snapshot/deduplication
semantics, current-report admission, cancellation, and asynchronous official
detail merge are unchanged. Dart keeps the existing socket and HTTP transport;
the detail parser and wave preparation already use the native tsunami module.

The physical local A/B test asserts the formal aggregate URI, feeds the
unmodified Oct 24 PTWC Information row from the captured aggregate snapshot
and returns the matching archived WEGM42 text and PHEB JSON over fake HTTP.
The separately derived warning/cancellation, area/observation and bad-map
examples are not genuine live warnings. No official URL is contacted;
credentials, deployment, devices and performance are not tested.

### Windows default anonymous NTWC tsunami report projection

NTWC uses the same Rust bulletin rules as PTWC, through its own
rq_whews_ntwc_report_project entry point with a fixed NTWC source label.
The pre-NTWC DLL is rejected before transport starts, rather than silently
using the old projector. The existing current-report comparison, snapshot
selection, cancellation notification, HTTP validation, async detail
merge and generation checks are not replaced. The physical local A/B
replays the actual NTWC Information row in the October 24 capture and
supplies its matching PAAQ JSON and WEAK53 text over fake GET; it compares
complete emitted messages and the literal original maps/URLs. Derived
warnings, cancellation, malformed frames and observations are separate
from the retained report. No credentials, real origin requests, devices,
deployment or performance tests were involved.

Remaining scope is not a complete tsunami migration: INCOIS, CAT and CWA
still use the old host report projection (CAT/CWA snapshot selection
already uses Rust); JMA/NMEFC ordinary dispatch already reaches native
parsers on supported hosts, but NMEFC still derives comparator DTOs in
Dart during snapshot selection. Platform capability, Dart HTTP transport
and the detail lifecycle are unchanged.

### Windows default anonymous INCOIS tsunami report projection

The ordinary anonymous INCOIS relay path now uses the same Rust
international bulletin projector, through its own required ABI and source
label. The separate Indian official JSON detail parser, IST detail readings
and relay UTC+8 report interpretation keep their existing contract. The
physical socket A/B uses the retained October 24 Information message and
returns the matching Indian bulletin JSON via fake GET only. It compares
each emitted report and full detail documents, and preserves old duplicate,
bad maps, warning, cancellation and height/coordinate semantics in derived
inputs. The archived relay has no explicit expires field; no expiration
is fabricated. No current upstream request, credentials, deployment, device
or performance test was run.

### Windows default anonymous CAT and CWA tsunami projections

The distinct CAT and CWA tsunami ABIs now use the same Rust international
projector in ordinary dispatch and to supply the existing snapshot
comparison fields. CWA tsunami is not the WHEWS CWA EEW ABI or Wolfx CWA.
Each source preserves independently the original issue/expiry values,
source ID, map URLs, detail text, alert areas and station rows. The already
verified snapshot winner/ordering and duplicate behavior are unchanged,
including aborting some malformed-map comparisons without committing the
batch. An Information report that quotes a cancellation is still not a
cancellation; an explicit applicable Cancellation is handled under the
existing semantics.

The A/B harness feeds each original October 24 snapshot row through the
official service with a physical local socket, then runs separate synthetic
warning/cancellation, precedence, bad-map, area and measurement cases. The
existing CAT September 17/CWA October 8 snapshot-selection regression is
run again with the same bundle. CAT and CWA do not start NOAA/INCOIS detail
GETs; no such behavior was added. Credentialed connections, non-Windows
ports, external servers, device/deployment and performance remain untested.

Current boundary after these increments: the anonymous Windows incoming
bulletin DTOs for PTWC, NTWC, INCOIS, CAT and CWA use the Rust projector.
This does not mean the whole tsunami service is native. For PTWC/NTWC/INCOIS
the host still orchestrates selection of the newest snapshot, asks the
native latest-report/cancellation rule, and orchestrates date/generation-
gated detail HTTP and publication. NMEFC snapshot comparison still builds
legacy Dart DTOs; NMEFC/JMA ordinary supported dispatch calls the native
parsers. These steps do not change authorization or supported platforms.

### Windows default anonymous NMEFC snapshot comparison

NMEFC batch winner selection now stays in the same Rust pending snapshot
as grouping, queued FIFO marking and publication indices. It calls the
same native NMEFC parser and admission function as the previous supported
host, without constructing Dart message DTOs for canonical map pairs.
Mixed non-map or non-canonical source spelling still receives the exact old
Dart-parsed fallback clocks, including explicit offsets and microseconds;
Rust selects the winner and commits marks even on this boundary. The
ordinary NMEFC report parser, detail request and asynchronous publish
semantics do not change. A bundle without the dedicated snapshot version
fails before opening a socket.

The physical local A/B feeds the actual Oct 24 NMEFC relay row and its
matching saved official bulletin HTML via fake HTTP. The relay alarmDate
retains priority over updateDate even when the alarmDate is later than
the recorded reception. Derived clocks and batches verify same-event
serial precedence, rejection of an unknown level that would otherwise
clear a warning, no same-revision resurrection after cancellation, mixed
legacy clocks and cross-source publication order. Only the ordinary
credential-free Windows scope is changed; no live endpoints or performance
validation. NOAA/INCOIS group selection and HTTP orchestration remain.

### Windows default anonymous PTWC, NTWC and INCOIS snapshot selection

These three sources no longer choose their group winner in Dart. The
existing Rust PendingSnapshot uses the same optional wall-clock instant
provided by the host date compatibility adapter: known beats missing,
later wins, and the last row wins an exact tie (or if both clocks are
missing), regardless of report serial. Rust keeps first group order and the
preexisting FIFO/commit and dedupe semantics. The host still converts the
existing source clock to a DateTime with its existing offsets and fractional
precision, and delivers the resulting UI DTO and detail HTTP effects. The
bundle version check fails before the socket is created if the new selection
support is absent.

The physical official-service fixture asserts the production URI and directs
only the socket to a loopback endpoint. It feeds the three actual October
24 snapshot rows together and returns all five matching saved detail
documents through fake GET. The original group publication order and a
different, deliberately forced detail completion order are both compared.
Separately derived inputs verify missing clock, later clock with a smaller
serial, equal clock tie, six-place subseconds, non-map and padded source
labels, cancellation, and already seen original winners. No live networks,
credentials, device or performance work. Detail lifecycle beyond result
publication, authenticated flows, and other hosts remain out of scope.

### Windows default anonymous PTWC official detail lifecycle

The same ingress owner now accepts or rejects PTWC reports using the old
NOAA current-report rule, decides whether the report is eligible for detail
work, sets the original ten-second deadline for each transport operation,
and accepts one result for only its latest revision. The host still parses
wall-clock strings with the existing DateTime dialect. Actual HTTP, TLS,
URL and report allowlists and timeout enforcement stay in the original
HTTP adapters. That preserves parallel bulletin/JSON starts and the fact
that a single successful result can publish even if the other request
fails or times out. It does not cancel an older request already in flight:
it simply denies its result after supersession/cancellation or after
disposing the old connection. Expired Information still emits its relay
report without detail; active warnings keep the former expiry behavior.

Physical local WHEWS A/B replays the actual October 24 PTWC relay report
and its retained JSON/text bytes via fake GET. It exercises duplicates,
an older report, expired Information, cancellation before an old result,
one timeout and partial results, and stop/reconnect while HTTP is pending.
The fixture shortens the test timer, after asserting the original 10,000 ms
deadline contract; no live network, credential, installation, device or
performance work. NTWC, INCOIS and NMEFC detail lifecycles are not promoted.

### Windows default anonymous NTWC official detail lifecycle

NTWC now calls the common NOAA detail owner with a separate per-source
slot. It uses exactly the same existing NTWC JSON and text transports,
whitelists, independent ten-second limits, and partial-result semantics.
PTWC and NTWC can hold the same counter value concurrently without
interfering with each other. No other detail source is promoted.

The local formal old/new fixture uses the retained Oct 24 NTWC original
relay row and the matching PAAQ JSON and WEAK53 text bytes. Derived
cancellation, stale, expired, partial timeout and stop/reconnect examples
exercise the existing behavior. The simultaneous three-source batch and
reverse fake-GET completion regression verifies that NTWC and PTWC
independently emit both details using the same ingress. No live origin,
credentials, device, deployment or performance testing.

### Windows default anonymous INCOIS official detail lifecycle

The same Rust InternationalDetail type now also owns INCOIS in its own
source slot. It keeps the old current-report and display-window semantics,
including invalidating late responses after cancellation and replacing the
owner on disconnect. The INCOIS path has only one actual allowed GET:
its original official JSON. A timeout therefore never fabricates an
enriched frame, whereas PTWC/NTWC retain partial publication when just
one of their two responses succeeds. The original URL restrictions and
HTTPS handling are unchanged.

Formal local old/new replays the original October 24 INCOIS relay message
and matching official JSON, checks the same 10,000ms transport deadline
with a shortened test timer, and covers expired Information, duplicate
frames, old reports, cancellation and a previously started GET crossing
disconnect/reconnect. The historical display quirk in which an INCOIS
Information description quoting 解除 is also considered a cancellation
is preserved, not corrected. No real source, device or performance test.

### Windows default anonymous WHEWS weather alarm

The ordinary Windows relay now uses a dedicated native WHEWS weather DTO
and accepts or rejects based on that source's existing expiration contract.
Rust keeps the original headline/expiry null-alias ordering, lexical field
shape, number and signed-zero behavior, and computes the deadline from
explicit expiry or effective/receipt plus the existing shared lifetime.
The host retains DateTime's existing China Standard Time and explicit
offset dialect and forwards numeric instants; it renders the same weather
DTO and does not make the acceptance decision. No FAN, local weather
adapter, user alert preference, or UI colors are changed.

The physical local old/new fixture replays the genuine archived Oct 24
weatheralarm record. A fixed historical test clock, not a reinterpretation
of today's live validity, lets the captured report publish. Separate
derived cases exercise null and blank alias precedence, exact expiration
and explicit offsets with microseconds, nonfinite numeric text, malformed
input, missing clocks, and a repair whose MD5 was already suppressed.
No external source, notification, installed device or performance test.

### Windows default anonymous WHEWS USGS earthquake catalog

The ordinary WHEWS USGS catalog report now uses its own native DTO,
independent of USGS HTTP, the FAN adapter and earthquake early warnings.
It preserves frozen logical slot usgsEqlist/3/WHEWS and the original
non-EEW and non-snapshot flags even when the report came from an initial
aggregate array. Original event payload, reviewed/automatic labels,
alias precedence, local construction of source clocks, coordinate and
depth edge cases, and already-seen malformed rows are compared against
the previous adapter. The host retains only the original Dart DateTime
constructor and lexically typed cast/error boundary for clock fields.

The previous Dart catalog uses a depth-dependent hypocentral distance
in its first CSIS term at zero surface distance. The older common Rust
CSIS helper uses 0 for that term (e.g. M7.1/depth 100 yields 8 instead of
the Dart catalog's 6). This route preserves the current catalog value
without altering the shared helper or other products.

The actual unmodified source=usgs row from the October 24 WHEWS WebSocket
initial directory snapshot is replayed through a physical localhost
socket. This is not a live-update sample. Inputs for numeric/clock/review
exceptions and estimated intensity are separately derived. No origin
server, credentials, notification, deployment or performance checks.

### Windows default anonymous WHEWS CWA earthquake catalog

The CWA earthquake report catalog has a distinct native WHEWS DTO; the
CWA EEW, CWA tsunami, Wolfx Web/HTTP, and ExpTech endpoints are unchanged.
The original cwaEqlist/WHEWS slot and ordinary isEew=false, isSnapshot=false
flags remain even in the WHEWS initial catalog batch. Rust selects the
upstream origin/report keys, same lexical shindo unknown/alias mapping,
display location, and ordered list of observed county maxima. It reuses
the existing native CWA county/label validation used by observed_revision.
Rust also handles the legacy ordinal-in-list versus literal-in-pref/site
distinction, merges repetitions by county maxima, and does not infer
observations from the event maximum. Dart only constructs the old source
DateTime and writes selected rows with the historic JSON key order.

The physical loopback old/new fixture replays the genuine Oct 24 CWA
catalog initial snapshot with its nested county/district/station report.
Derived data exercise aliases, literal versus ordinal ranks, report and
origin clock fallback, absent/blank priority, location display,
coordinates and malformed depth/deduplication. No live site, authentication,
device, deployment or performance testing.

### Windows default anonymous WHEWS KMA non-EEW catalog

The real `source=kma` row in the October 24 initial catalog snapshot now
uses a Rust projection on the existing Windows anonymous ingress. It is
still a non-EEW KMA catalog item; the test distinguishes it from KMA EEW.
The initial array preserves the old false snapshot flag for this source.
Keep original body, aliases, Korean title and review suffix, UTC+8
timestamp selection, zero reported intensity, signed zero depth, observed
depth label and the existing shared FE lookup with its asset readiness.
When reported intensity is blank the Dart WHEWS CSIS formula is retained,
not the different shared formula. The host still constructs the old
platform `DateTime`, passes existing custom region data when needed and
binds the DTO. Authenticated paths, other platforms and Web are unchanged.

Windows same-DLL localhost A/B with the actual raw report and clearly
derived inputs passed, together with CWA and USGS catalog regressions
(session-398c52c4461789c44eb3baa2: 3 pass, 2 inverse-ABI skips).
KMA-only missing export uses a temporary synthetic copy of the matching
DLL and passed before opening a socket (session-22a08c03e0149c6d094f425d).
Scoped Flutter analysis was clean. No live network or performance tests.

### Windows anonymous WHEWS CENC catalog projection

The existing WHEWS ingress projects non-EEW source cenc via
rq_whews_cenc_catalog_project. This is independent of the Wolfx catalog.
The captured 2026-10-24 initial array and a derived time/zero/intensity case
match the old emitted fields, including source payload and duplicate
suppression. The host still materializes legacy DateTime, depth text, and
the exceptional synthetic event ID when the provider has no usable ID.
A malformed nonempty createTime still suppresses updateTime and falls back
to origin time, as before. Web, Android and authenticated WHEWS are unchanged.

### Windows anonymous WHEWS VXSE53

Only ordinary source=jma and exact telegram VXSE53 are projected by the
existing local Rust ingress owner. Captured 2026-10-24 offshore (zero depth,
no areas) and 2026-09-17 domestic (prefecture/area rows present) report DTOs
match old Windows through local WebSocket. Cancellation, unknown intensity
fallback, out-of-range coordinates, and invalid createTime followed by a
valid updateTime are also compared using a derived frame. The binding still
materializes legacy DateTime and depth text. VXSE51 headline-time inference,
VXSE62 observed LPGM, missing/other telegram kinds, authentication, and
other platforms retain their existing paths; no live upstream was tested.

### Windows anonymous WHEWS Early-est

Only source early_est in the existing anonymous Windows ingress now selects
magnitude, sequence, coordinate validity, and CSIS intensity in Rust. The
2026-10-24 captured initial catalog keeps all three original magnitudes
(Mwp 7, Mwpd 7.1, mb 5.7), publishes with display magnitude 7 and sequence
17 under the same source clock. A derived no-Mwp frame exercises Mwpd.
Host DateTime, catalog place translation/FE lookup, and depth display remain
compatible Dart bindings. Other transports and authenticated WHEWS are not
changed. WHEWS JMA VXSE51 and VXSE62 were not promoted: the available raw
WHEWS envelopes for this work do not include those telegrams, and JMA/XML
or Wolfx HTTP is not equivalent evidence for a WHEWS entry.

### Windows anonymous WHEWS volcano VFVO60

Only source=va and kindCode=VFVO60 (estimated plume direction) use the
same Rust ingress owner. Local old/new replay of the 2026-10-24 captured
Sakurajima frame compares the complete event with all 46 wind layers in
original order. A derived frame checks cancellation, rounded update
number, zero-coordinate map exclusion, and missing/invalid wind fields.
DateTime materialization stays in Dart. VFVO53/54/55 ashfall enrichment,
revisions and HTTP, all other codes, and authenticated/other platforms are
unchanged. No real source was accessed.

### VFVO53 scheduled ashfall evidence (not migrated)

The original WHEWS catalog on 2026-09-17 includes VFVO53_551 for Kirishima
(14:00 JST, volcano 551). Existing Windows behavior publishes the base
event and requests official structured detail; this was verified with the
original envelope on localhost and a mocked HTTP client only. No matching
original 551 detail was found. The retained 2026-09-23 official XML is VFVO55,
Sakurajima (506), and the old entry rejects it for 551.

Separately, with an explicitly derived same-volcano caller/feed and the
unchanged 2026-09-23 XML, the old detail selector accepts ashfall windows six
days after the requested report. It sorts by feed timestamp distance but
does not require a matching report timestamp, and accepts by volcano code
and nonempty windows. The original 551 capture did not demonstrate that
defect. Tests: tmp/whews_vfvo53_legacy_admission_test.dart (2/2). Production
VFVO53 and its detail/caching behavior were not changed.

Follow-up: the recoverable VFVO53 base DTO is now independently projected by
the existing Rust VFVO60 owner on anonymous Windows only. The 9/17 original
emits the same base object before any HTTP response; mocked GET URI sequence
and wrong-volcano rejection remain identical. Matching positive 551 detail
was not available, so no detail-fetch, matching, caching, race, parser, or
enrichment changes were made. No genuine upstream was accessed.

### Windows anonymous WHEWS EMSC

Only source=emsc in the WHEWS owner uses this native projection. Two independent
captured inputs (2026-10-24 Vanuatu and 2026-09-17 snapshot's Flores Island
report) were replayed unchanged over local WebSocket and full old/new event
objects matched. Derived cases cover the original MMI display and zero depth.
Legacy blank createTime masks valid updateTime, resulting in missing report
time, unchanged here; the two retained original reports did not trigger it.
Direct EMSC/FAN, every other generic catalog, authentication, and other
platforms retain existing routing. Platform DateTime and depth text remain
in Dart. No external requests were made.

### GSRAS old-path inventory

Two original WHEWS frames are retained: 2026-09-17 Tonga Islands (0,0,
raw maxIntensity 6-6.5) and 2026-10-24 southwest Siberia (54.29/86.39,
raw maxIntensity 5-5.5). Unlike EMSC, GSRAS takes the generic adapter: it
translates Tonga Islands to 汤加群岛 while leaving map coordinates null;
retains already-Chinese place names; and continues to a valid createTime
when updateTime fails parsing. The old reported-intensity parser does not
accept either real interval form. It keeps the interval in sourcePayload
but shows a CSIS estimate instead; migration must not silently change that.
The dedicated legacy loopback test uses both original frames and a clearly
derived report-time/zero-depth case. EMSC behavior must not be reused.
A separate GSRAS Rust candidate now passes both genuine old/new localhost DTO checks and the adjacent EMSC regression (2/2); it is enabled only for source=gsras on anonymous Windows after the local parity pass. Date and depth display plus existing catalog FE name binding remain in Dart.
The original GSRAS ranges remain available in the raw event but not shown as ranges: the card continues to show the legacy estimate. The missing GSRAS export test uses an isolated DLL copy and verifies rejection before any socket opens. All other generic sources retain their own routes.

### WHEWS and local Wolfx migration acceptance ledger

| Scope | Default in working tree, with bounded evidence | Still Dart/host or not rolled out |
| --- | --- | --- |
| Anonymous Windows WHEWS aggregate | Rust envelope, ingress identity/FIFO, lifecycle/retry/deadline/heartbeat, verified snapshot selection. Projection default for JMA/KMA/CWA/CEA/CEA-PR/ShakeAlert EEW, PTWC/NTWC/INCOIS/CAT/CWA tsunami, weather alarm, USGS/CWA/KMA/CENC catalogs, ordinary JMA VXSE53, Early-est, EMSC, GSRAS, GeoNet, AFAD, BMKG, IGP, NOA, GA, BGS, IPMA, NRCAN, TMD, INGV, MMD, PHIVOLCS, CENAIS, SSN, SED, SCSN, IAG, Nepal, SGC, FUNVISIS, and volcano VFVO60/VFVO53 base. PTWC/NTWC/INCOIS detail lifecycle is also native within its measured slice. | Socket/HTTP I/O and platform date/display bindings remain host. Other generic catalogs, other volcano codes, JMA catalog VXSE51/VXSE62, VFVO53 official XML detail/caching/revisions, and unverified satellite routes were not promoted. No authenticated or cross-platform behavior was exercised for these promotions. |
| Local Codex Wolfx, Windows/Android eligible builds | Native ordinary/Android hosted envelope, connection generation/subscription/retry policy, JMA/CENC catalog subrules, JMA detail seen TTL, publish/observation/snapshot eligibility. Plan lists Windows 72 pass/2 conditional skips, Rust 37 pass, and Android ARM64 library/11 exports; six archived list outputs matched. | Actual socket/HTTP handles, host Timer and callbacks, owner identity checks and model binding remain. Release installers, real upstream and Android device were not verified. |
| Experiments only | WHEWS explicit isolated loopback controls are testing paths, not authentication or platform rollout. Web JMA manual cold/in-flight Worker route has native state regression; corrected live/cold concurrency stays in the same Worker. | New Worker cold overlap still needs browser verification (local wasm32 sysroot unavailable); Web global toggle stays off. P2P manual cold path and selection-epoch overlap remain unverified. No implication that native-only tests passed Edge. |
| Windows bundle contract | Anonymous WHEWS validates before starting the single aggregate. Missing DLL or one required promoted export (e.g. GSRAS test DLL) rejects before any socket, not merely the affected catalog. Missing export is possible even when base ABI version is 1. | Same-build DLL/executable pairing is a deployment prerequisite. This does not establish an unrelated source/app-wide failure or a healthy packaged install. No authentication or true network was tested. |

Readiness blockers: genuine same-entry WHEWS VXSE51/VXSE62 frames; matching
VFVO53 official XML for the same volcano and issue time; fixed bundle pairing
and release/device validation; usable offline wasm32 toolchain for browser
parity. Existing behavior retained: CENC invalid createTime can fall back to
origin, EMSC blank createTime can suppress a valid updateTime, GSRAS intervals
show CSIS estimates while the raw interval survives, VFVO53 can attach stale
same-volcano detail, and old/new Wolfx rapid detail restart can both discard
the first outstanding response. The separate Web cold/live concurrency bug
was candidate-only, corrected natively and not shipped. Database-init test
logs in both lanes are not evidence of a Wolfx production defect.


### GeoNet and AFAD (Windows anonymous catalog)

Two original WHEWS reports per source were retained: GeoNet IDs
2026p700830 and 2026p800301, AFAD IDs 728836 and 597249. The real aggregate
entry accepted its initial snapshot and subsequent text/binary frames;
duplicate snapshot repeats were suppressed by the existing ingress. An
explicitly derived final AFAD report checked numeric aliases, 0/0 map
suppression, invalid-update to valid-create report time, reported MMI,
manual status and cancellation. GeoNet's original best/automatic labels
continue to produce empty/automatic text; AFAD's magnitude-type ML
continues not to produce a review label. No new old-code defect established.

The legacy lane was executed before the change, then repeated alongside
the opt-in candidate. The candidate, followed by the default, preserved
all five ordered UnifiedQuakeData maps and four unaltered source payloads
(excluding nondeterministic arrival timestamp). The two saved Dart controls
have identical SHA-256 088936b45b18cbb41b137a9737ae307dd87e7b0e12044268f0227337d0d59356.
Final default/legacy and adjacent GSRAS/EMSC checks: 3 pass, 2 conditional
negative tests skipped. A separate modified test DLL with the existing
projection symbol absent reproduced explicit failure before any socket
even with GSRAS disabled for the test (1 pass, positive case skipped).

The two sources now share the existing source-independent Rust projection
under the existing GSRAS ABI. This is an entry-point migration, requiring
no new Rust export or new DLL, and does not add a bundle dependency beyond
the previous GSRAS default. Remaining host work includes platform time
parsing, display names/depth text, original payload and transport. Does
not change other sources, authenticated or non-Windows WHEWS, direct
GeoNet, external requests, installer or actual device validation.


### BMKG, IGP and NOA (Windows anonymous catalog)

Promoted only these three additional catalog sources onto the existing
native generic projection, using the same original GSRAS ABI. Production
preflight and event routing use the same evidence-bounded source list.
Two original reports per source were selected from 9/17 and 10/24 WHEWS
captures, not direct or documentation fixtures. Full ordered event maps
matched across the actual pre-change legacy entry, opt-in candidate and
default, excluding arrival timestamp; the two saved Dart controls share
SHA-256 5855b3e5f165387d75e1b4d75ca2cfaee04a08961a671e1e55edc783520551aa.
The initial snapshot and text duplicates followed by binary live frames
preserved source order, snapshot flags and all original payloads.
NOA raw [M] still yields empty displayed status; this is observed behavior,
not established as a defect without protocol evidence. Other sources,
authentication, direct transport, platform date/display bindings, real
upstream, non-Windows products and packages are outside this cut.


### GA, BGS, IPMA and NRCAN (Windows anonymous catalog)

All four now default to the shared Rust projector (no new ABI). Two
genuine retained reports per source, received via real localhost WHEWS
service entry with snapshot, repeated snapshot rows and binary live
reports, matched full legacy DTOs and raw reports (arrival time only
excluded). Capturer control SHA-256
420b729340ba9fbd693f2326903206241d3af720fd18de78e5525eeb1048a9f5.
Default regressions 5 passed / 4 conditional skipped, isolated missing ABI
3 passed / 3 positive cases skipped, focused analyze clean. When all other
groups are disabled in the negative test, missing existing projector still
fails before any socket. No real upstream, non-Windows or authentication
evidence. No new product defect reproduced.


### Remaining regional catalog group with two captures each (Windows anonymous)

TMD / INGV / MMD / PHIVOLCS / CENAIS / SSN / SED / SCSN / IAG / Nepal
default to the existing native generic projection. Twenty archived
reports at the real local WHEWS entry across two independent captures
produced identical ordered event maps and raw payloads as the frozen old
entry, with only arrival time excluded. Nepal repeats one ID with another
original MD5 and remains a distinct event delivery; unchanged legacy
behavior. Old controls SHA-256
6585c73a5c8f458df3a32306f2c75e311a5323f53f4d9aaf2c193eba00dbe8e3.
Isolated Windows default coverage 6 pass / 5 skip, missing existing ABI
4 pass / 4 skip; does not change authentication, other platforms, SGC or
FUNVISIS (only one real report of each found in current original captures).


### SGC and FUNVISIS (Windows anonymous catalog)

All registered generic catalog sources are now default-routed on anonymous
Windows to the same Rust projection. This batch used one genuine SGC
snapshot and one genuine FUNVISIS live report, plus two explicitly derived
boundary cases. All four event maps (except arrive time), raw payloads,
snapshot flags and review text matched the old entry. Default regressions
7 pass / 6 conditional skips, missing shared projector 5 pass / 5 skips,
analysis clean. No new export. Generic adapter still materializes legacy
source times in Dart; independent report formats, authentication and other
platforms are not implied.

### Shared source clock rollout

The preceding timing note was the SGC/FUNVISIS checkpoint. On anonymous
Windows, the generic catalog now uses the same source clock parsing as the
seven named specialist catalogs plus EMSC, and the separately qualified KMA,
CENC, CWA, USGS, Early-est, VXSE53 and VFVO53/60 base cards. WHEWS EEW projection
for JMA, KMA, CWA, CEA/CEA-PR and ShakeAlert also consumes the Rust clock DTO
on that entry. The FFI versions fail closed before opening the socket when
missing; the host only constructs the DateTime platform representation.
Separate old policy (catalog prefix vs strict timestamp, blank aliases,
UTC+8/UTC+9, typed faults) is intentionally retained. This does not qualify
auth, non-Windows, VFVO53 enrichment, or missing VXSE51/VXSE62 wire evidence.
Per-batch real/derived evidence: docs/rust_source_station_closeout_20261217.md.

### Windows default anonymous NMEFC official detail lifecycle

Supported Windows WHEWS now keeps NMEFC detail admission, visibility/deadline,
latest revision, HTTP timeout instruction, and result publication in a distinct
slot of the existing Rust detail owner. It reuses the proven NMEFC report
comparator, without substituting the NOAA ordering rules. Report time and expiry
conversion, the existing allowed-URL/HTTP contract, and output DTO consumption
remain host-side. This is not an authenticated or other-platform promotion.
The old Dart detail owner remains outside this route and is not its fallback.

The actual Windows WhewsService aggregate WebSocket route, constrained to
loopback, delivered the October 24 retained report and its true retained HTML.
A/B compared all emitted DTOs, verified active-warning expiry at the exact
deadline starts no new GET, and that cancellation prevents a pending valid
HTML reply from publishing over the new revision; the delayed HTML parse
itself completed successfully. Default 1/1; previous station DLL lacks exactly
the new detail capability and fails explicitly before socket creation, 1/1.
Logs tmp/rq_nmefc_detail_{build,default,missing}.log. No upstream or performance
test. URL and HTTP policy were not changed.

### Windows anonymous INCOIS detail endpoint policy

The supported WHEWS detail owner now decides which official INCOIS detail URL
can be fetched. Rust preserves the previous fixed host, path prefix, NTWC
segment, and JSON suffix requirements; Dart decomposes the URI and performs
the existing HTTPS request. No native-to-Dart business fallback, and the
older capability is rejected before opening the relay transport.

At the actual Windows WhewsService entry over loopback, the retained October
24 relay frame and its original official JSON produced the same detail in old
and default modes. Derived wrong-host, wrong-prefix, missing-NTWC and non-JSON
cases published identical base events but made no extra mock HTTP calls.
Default old/new 1/1; old DLL negative 1/1 with zero sockets. Logs:
tmp/rq_incois_route_{build,default,missing}.log. Not live, non-Windows, or a
general transport migration; no performance tests.
