import 'package:flutter/foundation.dart';

/// Identifies each map overlay background service synchronized by
/// `MapOverlayServiceSyncCoordinator`.
enum MapOverlayServiceKey {
  fdsn,
  typhoon,
  volcano,
  fanRadar,
  precipitation,
  jmaRadar,
  jmaSatelliteCloud,
  nsmcSatelliteCloud,
  fanSatelliteCloud,
}

/// Snapshot of overlay service sync counters for a single map instance.
class MapOverlaySyncDiagnostics {
  const MapOverlaySyncDiagnostics({
    required this.appliedCount,
    required this.skippedNoOpCount,
    required this.perServiceAppliedCounts,
  });

  final int appliedCount;
  final int skippedNoOpCount;
  final Map<MapOverlayServiceKey, int> perServiceAppliedCounts;
}

/// Tracks the last applied effective configuration per overlay service so
/// repeated `MapStateProvider` / `QuakeProvider` / `didChangeDependencies`
/// notifications do not redundantly start, stop, or reconnect unchanged
/// map overlay services.
///
/// Owned per `QuakeMapView` state instance (never a global singleton).
class MapOverlayServiceSyncCoordinator {
  final Map<MapOverlayServiceKey, Object> _lastSnapshots =
      <MapOverlayServiceKey, Object>{};
  final Map<MapOverlayServiceKey, int> _perServiceAppliedCounts =
      <MapOverlayServiceKey, int>{};

  int _appliedCount = 0;
  int _skippedNoOpCount = 0;

  /// Invokes [apply] only when [snapshot] differs from the last applied
  /// snapshot for [key], or when [force] is `true`.
  ///
  /// Returns `true` if [apply] ran, `false` if skipped as an unchanged no-op.
  bool syncIfChanged(
    MapOverlayServiceKey key,
    Object snapshot,
    VoidCallback apply, {
    bool force = false,
  }) {
    if (!force && _lastSnapshots[key] == snapshot) {
      _skippedNoOpCount++;
      return false;
    }
    // Guard reentrant notifications, but allow the same configuration to
    // be retried when a service fails synchronously.
    _lastSnapshots[key] = snapshot;
    try {
      apply();
    } catch (_) {
      if (identical(_lastSnapshots[key], snapshot)) {
        _lastSnapshots.remove(key);
      }
      rethrow;
    }
    _appliedCount++;
    _perServiceAppliedCounts[key] = (_perServiceAppliedCounts[key] ?? 0) + 1;
    return true;
  }

  /// Invalidates a single service's cached snapshot so the next sync applies.
  void invalidate(MapOverlayServiceKey key) {
    _lastSnapshots.remove(key);
  }

  /// Invalidates all cached snapshots (e.g. on background pause/resume,
  /// provider swap, or disposal).
  void invalidateAll() {
    _lastSnapshots.clear();
  }

  MapOverlaySyncDiagnostics get diagnostics => MapOverlaySyncDiagnostics(
    appliedCount: _appliedCount,
    skippedNoOpCount: _skippedNoOpCount,
    perServiceAppliedCounts: Map<MapOverlayServiceKey, int>.unmodifiable(
      _perServiceAppliedCounts,
    ),
  );
}