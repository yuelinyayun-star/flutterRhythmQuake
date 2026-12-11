import 'dart:async';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'debug/map_drag_trace.dart';
import 'sources/native_station_core_library_io.dart';

/// Same-process latest-frame mailbox for the binary display schema.
final class ForegroundNiedSnapshotBridge {
  static const enabled = bool.fromEnvironment('RQ_NIED_SNAPSHOT_BRIDGE');
  static const pollInterval = Duration(milliseconds: 100);

  static final _register = StationCoreLibrary.library
      .lookupFunction<Uint64 Function(), int Function()>(
        'rq_nied_latest_register',
      );
  static final _unregister = StationCoreLibrary.library
      .lookupFunction<Void Function(Uint64), void Function(int)>(
        'rq_nied_latest_unregister',
      );
  static final _available = StationCoreLibrary.library
      .lookupFunction<Int32 Function(), int Function()>(
        'rq_nied_latest_available',
      );
  static final _version = StationCoreLibrary.library
      .lookupFunction<Uint64 Function(), int Function()>(
        'rq_nied_latest_version',
      );
  static final _publish = StationCoreLibrary.library
      .lookupFunction<
        Int32 Function(Pointer<Uint8>, IntPtr),
        int Function(Pointer<Uint8>, int)
      >('rq_nied_latest_publish');
  static final _read = StationCoreLibrary.library
      .lookupFunction<
        IntPtr Function(Uint64, Uint64, Pointer<Void>, IntPtr),
        int Function(int, int, Pointer<Void>, int)
      >('rq_nied_latest_read');

  static const takeoverEnabled = bool.fromEnvironment(
    'RQ_NIED_SNAPSHOT_TAKEOVER',
  );
  static const lmoniSourceToken = 1;
  static const kmoniSourceToken = 2;
  static const yahooSourceToken = 3;
  static int _registration = 0;
  static final _keyedPublish = StationCoreLibrary.library
      .lookupFunction<
        Int32 Function(Pointer<Uint8>, IntPtr, Uint64, Uint32),
        int Function(Pointer<Uint8>, int, int, int)
      >('rq_nied_latest_publish_keyed');
  static final _touch = StationCoreLibrary.library
      .lookupFunction<Void Function(Uint64, Int32), void Function(int, int)>(
        'rq_nied_latest_touch',
      );
  static final _request = StationCoreLibrary.library
      .lookupFunction<
        Int32 Function(Uint64, Uint64, Uint32),
        int Function(int, int, int)
      >('rq_nied_latest_request');
  static final _ack = StationCoreLibrary.library
      .lookupFunction<
        Int32 Function(Uint64, Uint64, Uint64, Uint32),
        int Function(int, int, int, int)
      >('rq_nied_latest_ack');
  static final _release = StationCoreLibrary.library
      .lookupFunction<Void Function(Uint64), void Function(int)>(
        'rq_nied_latest_release',
      );
  static final _health = StationCoreLibrary.library
      .lookupFunction<Int32 Function(Uint64, Uint32), int Function(int, int)>(
        'rq_nied_latest_health',
      );
  static final _canBypass = StationCoreLibrary.library
      .lookupFunction<Int32 Function(Uint64, Uint32), int Function(int, int)>(
        'rq_nied_latest_can_bypass',
      );

  static void updateVisibility(bool visible) {
    if (takeoverEnabled && _registration != 0) {
      _touch(_registration, visible ? 1 : 0);
    }
  }

  static bool requestTakeover({
    required int generation,
    required int sourceToken,
  }) =>
      takeoverEnabled &&
      _registration != 0 &&
      _request(_registration, generation, sourceToken) == 1;

  static bool acknowledge({
    required int version,
    required int generation,
    required int sourceToken,
  }) =>
      takeoverEnabled &&
      _registration != 0 &&
      _ack(_registration, version, generation, sourceToken) == 1;

  static void releaseTakeover() {
    if (takeoverEnabled) _release(_registration);
  }

  /// Producer calls only after a successful publish for this source/key.
  static bool canBypass({required int generation, required int sourceToken}) {
    if (!takeoverEnabled) return false;
    if (MapDragTrace.enabled) {
      try {
        final reason = switch (_health(generation, sourceToken)) {
          0 => null,
          1 => 'RQ/niedLease.invalidKey',
          2 => 'RQ/niedLease.noReader',
          3 => 'RQ/niedLease.noHeartbeat',
          4 => 'RQ/niedLease.noRequest',
          5 => 'RQ/niedLease.noAck',
          6 => 'RQ/niedLease.snapshotMismatch',
          7 => 'RQ/niedLease.pendingBound',
          8 => 'RQ/niedLease.pendingTimeout',
          _ => 'RQ/niedLease.unknown',
        };
        if (reason != null) MapDragTrace.mark(reason);
      } on ArgumentError {
        MapDragTrace.mark('RQ/niedLease.healthUnavailable');
      }
    }
    return _canBypass(generation, sourceToken) == 1;
  }

  /// The visible map can wait for a late pulse without discarding its applied
  /// state. The producer independently refuses bypass while the pulse is stale.
  static bool shouldRevokeReaderLease({
    required int generation,
    required int sourceToken,
  }) {
    if (!takeoverEnabled) return true;
    try {
      final health = _health(generation, sourceToken);
      if (health == 0 || health == 3) return false;
      if (MapDragTrace.enabled)
        canBypass(generation: generation, sourceToken: sourceToken);
      return true;
    } on ArgumentError {
      return !canBypass(generation: generation, sourceToken: sourceToken);
    }
  }

  static void Function() listen(
    void Function(int version, Uint8List bytes) consume, {
    required bool Function() visible,
  }) {
    // Resolve available version, read and release before taking ownership.
    _version();
    _read(0, 0, nullptr, 0);
    _unregister(0);
    final registration = _register();
    if (registration == 0) throw StateError('Unable to register NIED mailbox');
    _registration = registration;
    MapDragTrace.mark('RQ/niedLease.readerRegistered');
    final pulses = MapDragTrace.enabled ? (Stopwatch()..start()) : null;
    bool? lastVisible;
    updateVisibility(visible());
    var seen = 0;
    final timer = Timer.periodic(pollInterval, (_) {
      final shown = visible();
      if (pulses != null) {
        final elapsed = pulses.elapsedMilliseconds;
        pulses.reset();
        if (elapsed >= 400) {
          MapDragTrace.mark('RQ/niedLease.pulseGap400');
        } else if (elapsed >= 200) {
          MapDragTrace.mark('RQ/niedLease.pulseGap200');
        }
        if (lastVisible != shown) {
          MapDragTrace.mark(
            shown ? 'RQ/niedLease.readerVisible' : 'RQ/niedLease.readerHidden',
          );
          lastVisible = shown;
        }
      }
      updateVisibility(shown);
      if (!shown) return;
      final next = _version();
      if (next == seen || next == 0) return;
      MapDragTrace.measure('RQ/niedBridge.consume', () {
        final length = _read(registration, next, nullptr, 0);
        if (length <= 0) return;
        final buffer = malloc<Uint8>(length);
        Uint8List? value;
        try {
          if (_read(registration, next, buffer.cast(), length) == length) {
            value = Uint8List.fromList(buffer.asTypedList(length));
          }
        } finally {
          malloc.free(buffer);
        }
        if (value != null) {
          seen = next;
          consume(next, value);
        }
      });
    });
    var closed = false;
    return () {
      if (closed) return;
      closed = true;
      timer.cancel();
      if (_registration == registration) _registration = 0;
      _unregister(registration);
      MapDragTrace.mark('RQ/niedLease.readerUnregistered');
    };
  }

  static bool get available => _available() == 1;

  static bool tryPublish(
    Uint8List bytes, {
    int generation = 0,
    int sourceToken = 0,
  }) => MapDragTrace.measure('RQ/niedBridge.publish', () {
    if (bytes.isEmpty || !available) return false;
    final buffer = malloc<Uint8>(bytes.length);
    try {
      buffer.asTypedList(bytes.length).setAll(0, bytes);
      return (generation == 0 && sourceToken == 0
              ? _publish(buffer, bytes.length)
              : _keyedPublish(buffer, bytes.length, generation, sourceToken)) ==
          1;
    } finally {
      malloc.free(buffer);
    }
  });
}
