import 'package:shared_preferences/shared_preferences.dart';

import '../models/eew_event_group.dart';
import 'web_rust_event_owner.dart';

/// Startup / shutdown glue for one Web event owner. A storage or transport
/// failure must not create a second, empty legacy owner.
final class WebRustBootstrap {
  WebRustBootstrap({
    required this.createOwner,
    required this.loadHistory,
    required this.historyStoragePrefix,
    required this.context,
    this.getPreferences = SharedPreferences.getInstance,
    this.checkStorage = verifyBrowserStorage,
  });

  static const preferenceKeys = [
    'background_seen_unified_info_events',
    'seen_no_update_info_events',
    'canceled_eew_events',
    'background_accepted_eew_report_nums',
    'seen_usgs_info_body_keys',
    'seen_emsc_info_body_keys',
    'seen_cwa_info_body_keys',
  ];

  final WebRustEventOwner Function(void Function(Object) failed) createOwner;
  final Future<List<EewEventGroup>> Function(SharedPreferences) loadHistory;
  final String historyStoragePrefix;
  final Map<String, Object?> Function() context;
  final Future<SharedPreferences> Function() getPreferences;
  final Future<void> Function(SharedPreferences) checkStorage;

  WebRustEventOwner? _owner;
  bool _opening = false;
  bool _ready = false;
  Future<void>? _closing;
  int _epoch = 0;

  bool get isReady => _ready;
  WebRustEventOwner get owner => _ready && _owner != null
      ? _owner!
      : throw StateError('Rust Web bootstrap is not ready');

  static Future<void> verifyBrowserStorage(SharedPreferences prefs) async {
    // Probe only a private unique key (never an existing history column).
    final key = 'rq_web_runtime_probe_${DateTime.now().microsecondsSinceEpoch}';
    if (prefs.containsKey(key)) {
      throw StateError('Rust Web storage probe could not reserve its key');
    }
    try {
      if (!await prefs.setString(key, 'ok')) {
        throw StateError('Browser storage denied a Rust startup write');
      }
      await prefs.reload();
      if (prefs.getString(key) != 'ok') {
        throw StateError(
          'Browser storage did not persist a Rust startup write',
        );
      }
    } finally {
      if (prefs.containsKey(key) && !await prefs.remove(key)) {
        throw StateError(
          'Browser storage did not release the Rust startup probe',
        );
      }
    }
  }

  Future<List<EewEventGroup>> open({bool manualClock = false}) async {
    if (_owner != null || _opening || _closing != null) {
      throw StateError('Rust Web bootstrap already owns a session');
    }
    final epoch = ++_epoch;
    _opening = true;
    void ensureCurrent() {
      if (epoch != _epoch) throw StateError('Rust Web bootstrap superseded');
    }

    try {
      final prefs = await getPreferences();
      ensureCurrent();
      await prefs.reload();
      ensureCurrent();
      await checkStorage(prefs);
      ensureCurrent();
      final rows = {
        for (final key in preferenceKeys)
          if (prefs.getStringList(key) case final List<String> cached)
            key: List<String>.of(cached),
      };
      final history = await loadHistory(prefs);
      ensureCurrent();
      final session = createOwner((_) {
        if (epoch == _epoch) disconnect();
      });
      _owner = session;
      final clockUs = manualClock ? 0 : null;
      await session.request({'kind': 'start', 'manualClock': manualClock});
      ensureCurrent();
      await session.importPreferenceRows(rows, clockUs: clockUs);
      ensureCurrent();
      final restored = await session.restoreStartupHistory(history, const [], {
        ...context(),
        'historyLoaded': true,
      }, clockUs: clockUs);
      ensureCurrent();
      await session.seedStationArchive(
        restored,
        historyStoragePrefix,
        clockUs: clockUs,
      );
      ensureCurrent();
      await session.readyUnified(clockUs: clockUs);
      ensureCurrent();
      _ready = true;
      return restored;
    } catch (_) {
      if (epoch == _epoch) disconnect();
      rethrow;
    } finally {
      if (epoch == _epoch) _opening = false;
    }
  }

  /// Use for actor transport loss or a canceled bootstrap. An old Worker
  /// cannot publish another transport response after termination.
  void disconnect() {
    ++_epoch;
    _ready = false;
    _opening = false;
    final closing = _owner;
    _owner = null;
    _closing = null;
    closing?.dispose();
  }

  /// Graceful close delivers the current Worker's final host intent once.
  Future<void> close() {
    final pending = _closing;
    if (pending != null) return pending;
    final closing = _owner;
    if (closing == null || _opening) {
      disconnect();
      return Future<void>.value();
    }
    final epoch = _epoch;
    _ready = false;
    return _closing = Future<void>.microtask(() async {
      if (epoch != _epoch) return;
      try {
        await closing.request({'kind': 'stop'});
      } finally {
        if (epoch == _epoch) disconnect();
      }
    });
  }
}
