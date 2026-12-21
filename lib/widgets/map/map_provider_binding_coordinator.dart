import 'package:flutter/foundation.dart';

import '../../providers/map_state_provider.dart';
import '../../providers/quake_provider.dart';

/// Snapshot of listener binding lifecycle counters for a single map instance.
class MapProviderBindingDiagnostics {
  const MapProviderBindingDiagnostics({
    required this.quakeProviderBindCount,
    required this.quakeProviderUnbindCount,
    required this.mapStateBindCount,
    required this.mapStateUnbindCount,
    required this.backgroundBindCount,
    required this.backgroundUnbindCount,
    required this.activeQuakeProviderListeners,
    required this.activeMapStateListeners,
    required this.activeBackgroundListeners,
    required this.disposed,
  });

  final int quakeProviderBindCount;
  final int quakeProviderUnbindCount;
  final int mapStateBindCount;
  final int mapStateUnbindCount;
  final int backgroundBindCount;
  final int backgroundUnbindCount;
  final int activeQuakeProviderListeners;
  final int activeMapStateListeners;
  final int activeBackgroundListeners;
  final bool disposed;

  int get totalActiveListeners =>
      activeQuakeProviderListeners +
      activeMapStateListeners +
      activeBackgroundListeners;
}

/// Owns the listener & callback binding lifecycle between a single
/// `QuakeMapView` instance and its upstream providers / background notifiers.
///
/// Guarantees 1-to-1 bind/unbind symmetry across:
/// - `QuakeProvider` instance swaps in `didChangeDependencies`
/// - `MapStateProvider` instance swaps in `didChangeDependencies`
/// - `BackgroundService` visibility & connection-hosting notifiers
/// - Final `dispose()` cleanup (including clearing `onAllEventsExpired` and
///   unwiring service status callbacks so late async callbacks cannot touch
///   disposed state or stale providers).
class MapProviderBindingCoordinator {
  MapProviderBindingCoordinator({
    required VoidCallback onStationReplayChanged,
    required VoidCallback onQuakeProviderChanged,
    required VoidCallback onTyphoonListenableChanged,
    required VoidCallback onMapStateChanged,
    required VoidCallback onAllEventsExpired,
    required void Function(QuakeProvider provider) onWireStatusCallbacks,
    required VoidCallback onUnwireStatusCallbacks,
    required void Function(QuakeProvider provider) onQuakeProviderBound,
  }) : _onStationReplayChanged = onStationReplayChanged,
       _onQuakeProviderChanged = onQuakeProviderChanged,
       _onTyphoonListenableChanged = onTyphoonListenableChanged,
       _onMapStateChanged = onMapStateChanged,
       _onAllEventsExpired = onAllEventsExpired,
       _onWireStatusCallbacks = onWireStatusCallbacks,
       _onUnwireStatusCallbacks = onUnwireStatusCallbacks,
       _onQuakeProviderBound = onQuakeProviderBound;

  final VoidCallback _onStationReplayChanged;
  final VoidCallback _onQuakeProviderChanged;
  final VoidCallback _onTyphoonListenableChanged;
  final VoidCallback _onMapStateChanged;
  final VoidCallback _onAllEventsExpired;
  final void Function(QuakeProvider provider) _onWireStatusCallbacks;
  final VoidCallback _onUnwireStatusCallbacks;
  final void Function(QuakeProvider provider) _onQuakeProviderBound;

  QuakeProvider? _boundQuakeProvider;
  MapStateProvider? _boundMapStateProvider;
  VoidCallback? _boundExpiredCallback;

  Listenable? _boundMapUiVisibility;
  VoidCallback? _boundMapUiVisibilityListener;
  Listenable? _boundConnectionHosting;
  VoidCallback? _boundConnectionHostingListener;

  bool _disposed = false;

  int _quakeProviderBindCount = 0;
  int _quakeProviderUnbindCount = 0;
  int _mapStateBindCount = 0;
  int _mapStateUnbindCount = 0;
  int _backgroundBindCount = 0;
  int _backgroundUnbindCount = 0;

  QuakeProvider? get boundQuakeProvider => _boundQuakeProvider;
  MapStateProvider? get boundMapStateProvider => _boundMapStateProvider;
  bool get isDisposed => _disposed;

  /// Binds [provider], cleanly unbinding any previously bound instance first.
  /// Returns `true` if a new provider instance was bound.
  bool bindQuakeProvider(QuakeProvider provider) {
    if (_disposed) return false;
    if (identical(_boundQuakeProvider, provider)) return false;

    unbindQuakeProvider();

    _boundQuakeProvider = provider;
    provider.historyReplay.addListener(_onStationReplayChanged);
    provider.historyReplay.stationSnapshots.addListener(
      _onStationReplayChanged,
    );
    provider.addListener(_onQuakeProviderChanged);
    provider.typhoonListenable.addListener(_onTyphoonListenableChanged);

    void expiredCallback() {
      if (_disposed || !identical(_boundQuakeProvider, provider)) return;
      _onAllEventsExpired();
    }

    _boundExpiredCallback = expiredCallback;
    provider.onAllEventsExpired = expiredCallback;
    _onQuakeProviderBound(provider);
    _onWireStatusCallbacks(provider);
    _quakeProviderBindCount++;
    return true;
  }

  /// Unbinds the currently bound [QuakeProvider], if any.
  void unbindQuakeProvider() {
    final previous = _boundQuakeProvider;
    if (previous == null) return;
    _boundQuakeProvider = null;

    previous.historyReplay.removeListener(_onStationReplayChanged);
    previous.historyReplay.stationSnapshots.removeListener(
      _onStationReplayChanged,
    );
    previous.removeListener(_onQuakeProviderChanged);
    previous.typhoonListenable.removeListener(_onTyphoonListenableChanged);

    final expiredCallback = _boundExpiredCallback;
    _boundExpiredCallback = null;
    if (expiredCallback != null &&
        identical(previous.onAllEventsExpired, expiredCallback)) {
      previous.onAllEventsExpired = null;
    }

    _onUnwireStatusCallbacks();
    _quakeProviderUnbindCount++;
  }

  /// Binds [mapState], cleanly unbinding any previously bound instance first.
  /// Returns `true` if a new [MapStateProvider] instance was bound.
  bool bindMapStateProvider(MapStateProvider mapState) {
    if (_disposed) return false;
    if (identical(_boundMapStateProvider, mapState)) return false;

    unbindMapStateProvider();

    _boundMapStateProvider = mapState;
    mapState.addListener(_onMapStateChanged);
    _mapStateBindCount++;
    return true;
  }

  /// Unbinds the currently bound [MapStateProvider], if any.
  void unbindMapStateProvider() {
    final previous = _boundMapStateProvider;
    if (previous == null) return;
    _boundMapStateProvider = null;
    previous.removeListener(_onMapStateChanged);
    _mapStateUnbindCount++;
  }

  /// Binds the background `mapUiVisibility` listenable once and records the
  /// exact listenable reference so disposal never depends on external platform
  /// or feature flags.
  void bindMapUiVisibility(Listenable listenable, VoidCallback listener) {
    if (_disposed) return;
    if (identical(_boundMapUiVisibility, listenable) &&
        identical(_boundMapUiVisibilityListener, listener)) {
      return;
    }
    unbindMapUiVisibility();
    _boundMapUiVisibility = listenable;
    _boundMapUiVisibilityListener = listener;
    listenable.addListener(listener);
    _backgroundBindCount++;
  }

  void unbindMapUiVisibility() {
    final listenable = _boundMapUiVisibility;
    final listener = _boundMapUiVisibilityListener;
    if (listenable == null || listener == null) return;
    _boundMapUiVisibility = null;
    _boundMapUiVisibilityListener = null;
    listenable.removeListener(listener);
    _backgroundUnbindCount++;
  }

  /// Binds the background `connectionHostingNotifier` listenable once.
  void bindConnectionHosting(Listenable listenable, VoidCallback listener) {
    if (_disposed) return;
    if (identical(_boundConnectionHosting, listenable) &&
        identical(_boundConnectionHostingListener, listener)) {
      return;
    }
    unbindConnectionHosting();
    _boundConnectionHosting = listenable;
    _boundConnectionHostingListener = listener;
    listenable.addListener(listener);
    _backgroundBindCount++;
  }

  void unbindConnectionHosting() {
    final listenable = _boundConnectionHosting;
    final listener = _boundConnectionHostingListener;
    if (listenable == null || listener == null) return;
    _boundConnectionHosting = null;
    _boundConnectionHostingListener = null;
    listenable.removeListener(listener);
    _backgroundUnbindCount++;
  }

  /// Releases every listener and callback owned by this coordinator.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    unbindQuakeProvider();
    unbindMapStateProvider();
    unbindMapUiVisibility();
    unbindConnectionHosting();
  }

  MapProviderBindingDiagnostics get diagnostics =>
      MapProviderBindingDiagnostics(
        quakeProviderBindCount: _quakeProviderBindCount,
        quakeProviderUnbindCount: _quakeProviderUnbindCount,
        mapStateBindCount: _mapStateBindCount,
        mapStateUnbindCount: _mapStateUnbindCount,
        backgroundBindCount: _backgroundBindCount,
        backgroundUnbindCount: _backgroundUnbindCount,
        activeQuakeProviderListeners: _boundQuakeProvider == null ? 0 : 4,
        activeMapStateListeners: _boundMapStateProvider == null ? 0 : 1,
        activeBackgroundListeners:
            (_boundMapUiVisibility == null ? 0 : 1) +
            (_boundConnectionHosting == null ? 0 : 1),
        disposed: _disposed,
      );
}