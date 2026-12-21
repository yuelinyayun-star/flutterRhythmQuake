# System notification policy isolation

This module does not post a notification or request permission. It keeps
the existing accepted event intact and produces a route/kind intent for
the platform binding. The desktop and Android layouts, notification IDs,
system permission settings and actual delivery remain outside this module.

## Existing routes

- The ordered native effects action calls the Dart foreground callback and
  the app's background fallback. An accepted/replay/restore action is not
  equivalent to effects. Buffered restoration explicitly suppresses effects;
  replay presentation calls the foreground callback, which excludes replay
  from system delivery.
- Foreground notification switches are separate from background switches.
  Ordinary information updates are eligible in the foreground, but only
  first information reports enter the background route. Background fallback
  is disabled once the hosted Android notification service reports ready.
- The hosted Android service filters history/snapshot before scheduling,
  then checks visibility both before async initialization and after settings
  reload. Pending EEW updates are keyed by source and original event ID for a
  300 ms trailing window. First/warning-upgrade/cancel/final flush immediately
  and discard that key's pending rollout. It keeps 100 warning-state keys in
  insertion order (updates do not refresh that order).
- The hosted scheduler assumes live-source input: it does not contain a
  replay predicate itself. The exact Dart excerpt test includes a synthetic
  invalid-at-entry replay to expose this boundary rather than imply that
  normal playback routes to OS notifications.
- An EEW cancellation is an ordinary new notification intent carrying
  canceled=true, not a request to remove a previous notification. The
  Android plugin and Windows host choose presentation and notification IDs.
- Missing background settings is asymmetrical in the old Dart facade: an
  EEW can proceed, an information report cannot. The system permission is
  queried/requested by settings or enforced by OS delivery, not by this
  eligibility policy.

## Verification

- `test/system_notification_rust_oracle_test.dart` runs the actual Dart
  foreground callback and background notification facade with a fake Windows
  notifier. It also intercepts the actual Android notification method channel
  without launching an Android process. All inputs use the existing real
  WHEWS/JMA fixture; the host still owns title/body rendering.
- `test/hosted_notification_timing_oracle_test.dart` checks that the copied
  scheduling excerpt still matches production text, then runs it with a fake
  timer/notification receiver. It is not a running Android service test.
- These Dart tests generate their comparison fixtures only when
  `RQ_WRITE_SYSTEM_NOTIFICATION_ORACLE=1` is passed. The Rust crate reads
  those fixtures for an isolated parity test. No app default was switched.
