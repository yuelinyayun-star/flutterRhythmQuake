# Rhythm relay JMA coexistence boundary

Foreground `lib/main.dart` and Android `background_source_manager.dart`
each register the EEW and information lanes of the **same** Dart service.
The checked-in gateway producer normalizes saved official material to
semantic outer types (`eew`, `lpgm`, and others), while the current app
receiver only accepts `type: "data"`. The saved gateway replay is an
offline reproduction, not a deployed subscriber capture. Its compatibility
copies change only the outer type; the marked cancellation is synthetic.
No default route, transport, zone conversion, replay policy, or real event
was changed. In particular, do not use this test to authorize treating the
existing UTC projection as already normalized for native admission.

`test/fixtures/rhythm_jma_lifecycle_dart_oracle.json` captures 34 actions
from the original service’s public connect/disconnect/stream methods under
FakeAsync and injected sockets. No transports can access the internet.
It covers duplicate start, route filtering, text/byte ingress, app-level JSON
heartbeat without a pong deadline, both disconnect/error retry paths, handshake expiration,
stale handshake completion, stop during retry, and a cancellation projection.
The Rust test replays the same clock and compares all status, open/close,
heartbeat, and source accept outputs. Existing wire/admission tests remain
separate; this is not proof of actual TLS gateway input or of official event
timing. The isolated source-to-Engine runtime is not a production source and does
not enable the app’s JMA settings switch.

A separate Windows loopback test uses the real foreground constructor, the
production connection factory and two actual station-core NativeWebSocket
workers, without a test-only socket factory. Both local peers use captured
offline product frames and explicitly labeled compatibility/negative cases,
not the deployed TLS endpoint. It confirms the app’s two routes and the
existing transport end-to-end, separately from the isolated native admission
owner and the virtual-time reconnect trace.

### Original service lifecycle experiment

`RQ_NATIVE_RHYTHM_JMA_LOOPBACK_LIFECYCLE` defaults to false. Even when true,
the same `RhythmJmaService.connect/disconnect` only selects the native
lifecycle for explicitly supplied exact `ws://127.0.0.1:<port>/jma-eew` and
`/jma-information` URIs (no query, fragment, or user info) on native
Windows/Android builds. The normal foreground/background URLs still select
the original Dart route; the other platform builds keep the old path.

The Rust bridge extracts and shares the already tested lifecycle without
constructing another earthquake owner. It decides open/close, socket callback
generation, 20-second source-ready deadline, 20-second JSON heartbeat and
5-second retry. One existing transport per actual open does the WebSocket
I/O. Its lower-level socket connect timeout stays in place. The Dart host
retains the exact application parser and source emission, including old
time and locality semantics, repeated rows, cancellation, and both lanes'
event fields; neither the public event stream nor unified ownership changes.

The original service's same 34-action replay can exercise the Rust FFI under
a test clock. Its candidate has no Dart source timer when given fake I/O.
The native wall-clock path is tested end-to-end with both current production
transport workers and two local WebSocket fixture routes. The comparison
excludes only the separately sampled arrival timestamp. It includes both
old wire outer-type behavior and duplicated/updated/canceled events before
and after a reconnect, with the other lane deliberately stopped during retry.
Deployment URL selection is checked without making a network request.

Before attaching production: get scrubbed accepted outer-type/zone evidence
from both deployed routes; reconcile report vs origin vs issued time with
the existing single owner; verify native catalog/localization, training
classification, notification and source-enable parity. Do not put two owners
in the app just to use the isolated source runtime.
