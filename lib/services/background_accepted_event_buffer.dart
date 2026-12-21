import 'sources/api_json_decoder.dart';

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/unified_quake_data.dart';
import 'native_accepted_event_buffer_stub.dart'
    if (dart.library.io) 'native_accepted_event_buffer_io.dart';

/// Keeps accepted source reports available when the UI isolate is suspended.
class BackgroundAcceptedEventBuffer {
  BackgroundAcceptedEventBuffer(
    this._preferences, {
    DateTime Function()? now,
    @visibleForTesting bool? useNative,
  }) : _now = now ?? DateTime.now,
       _requiresNative = useNative ?? NativeAcceptedEventBuffer.supported {
    final stored =
        _preferences.getStringList(preferenceKey) ?? const <String>[];
    if (_requiresNative) {
      try {
        _native = NativeAcceptedEventBuffer(stored, _nowMs());
      } on StateError catch (error) {
        _unavailableReason = error.message;
        debugPrint('[BackgroundEvent] accepted-event buffer disabled: $error');
      }
    } else {
      _rows.addAll(stored);
      _prune();
    }
  }

  static const preferenceKey = 'background_accepted_event_buffer';
  static const _maxEntries = 40;
  static const _maxBytes = 2 * 1024 * 1024;
  static const _maxAge = Duration(hours: 24);

  final SharedPreferences _preferences;
  final DateTime Function() _now;
  final bool _requiresNative;
  NativeAcceptedEventBuffer? _native;
  String? _unavailableReason;

  String? get unavailableReason => _unavailableReason;

  int _nowMs() => _now().toUtc().millisecondsSinceEpoch;
  final List<String> _rows = [];
  Future<void> _pendingSave = Future.value();

  void add(UnifiedQuakeData event) {
    final native = _native;
    if (_requiresNative) {
      if (native == null ||
          !native.eligible(event.isHistory, event.isSnapshot)) {
        return;
      }
    } else if (event.isHistory || event.isSnapshot) {
      return;
    }
    final row = jsonEncode({'receivedAt': _nowMs(), 'event': event.toMap()});
    final List<String> snapshot;
    if (native != null) {
      if (!native.append(row)) return;
      snapshot = native.checkpoint(_nowMs());
    } else {
      if (utf8.encode(row).length > _maxBytes) return;
      _rows.add(row);
      _prune();
      snapshot = List<String>.of(_rows);
    }
    _pendingSave = _pendingSave.then((_) async {
      try {
        await _preferences.setStringList(preferenceKey, snapshot);
      } catch (error) {
        debugPrint('[BackgroundEvent] buffer save failed: $error');
      }
    });
  }

  List<UnifiedQuakeData> snapshot() {
    final native = _native;
    if (_requiresNative && native == null) return [];
    final List<String> rows;
    if (native != null) {
      rows = native.snapshot(_nowMs());
    } else {
      _prune();
      rows = _rows;
    }
    final events = <UnifiedQuakeData>[];
    for (final row in rows) {
      try {
        final entry = decodeApiJson(row) as Map<String, dynamic>;
        events.add(
          UnifiedQuakeData.fromMap(
            Map<String, dynamic>.from(
              (native == null ? entry['event'] : entry) as Map,
            ),
          ),
        );
      } catch (_) {
        // One damaged stored row must not hide the other received reports.
      }
    }
    return events;
  }

  Future<void> flush() => _pendingSave;

  void _prune() {
    final oldest = _now().toUtc().subtract(_maxAge).millisecondsSinceEpoch;
    _rows.removeWhere((row) {
      try {
        final entry = decodeApiJson(row) as Map<String, dynamic>;
        return (entry['receivedAt'] as int) < oldest;
      } catch (_) {
        return true;
      }
    });
    while (_rows.length > _maxEntries ||
        _rows.fold<int>(0, (size, row) => size + utf8.encode(row).length) >
            _maxBytes) {
      _rows.removeAt(0);
    }
  }
}
