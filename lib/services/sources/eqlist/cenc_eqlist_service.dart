import 'dart:async';
import '../../hosted_catalogue_trace.dart';
import '../api_json_decoder.dart';

import 'package:http/http.dart' as http;
import 'package:flutter/foundation.dart';

import '../../../models/quake_message.dart';
import '../../quake_event_adapter.dart';
import 'native_cenc_catalog_stub.dart'
    if (dart.library.io) 'native_cenc_catalog_io.dart';

class CencEqlistService {
  static final CencEqlistService _instance = CencEqlistService._internal();
  factory CencEqlistService() => _instance;
  CencEqlistService._internal() : _client = null, legacyGateForTest = false, legacyScheduleForTest = false, candidateRowsForTest = null, clockForTest = null;

  /// Independent instance per hosted configuration (including in-flight HTTP).
  CencEqlistService.hosted() : _client = null, legacyGateForTest = false, legacyScheduleForTest = false, candidateRowsForTest = null, clockForTest = null;

  @visibleForTesting
  CencEqlistService.forTesting(this._client, {
    this.legacyGateForTest = false,
    this.legacyScheduleForTest = false,
    this.candidateRowsForTest,
    this.clockForTest,
  });

  final bool legacyScheduleForTest;
  final DateTime Function()? clockForTest;
  bool get _nativeSchedule => NativeCencCatalog.enabled && !legacyScheduleForTest;
  DateTime _now() => clockForTest?.call() ?? DateTime.now();

  final http.Client? _client;
  final bool? candidateRowsForTest;
  bool get _nativeRows => NativeCencCatalog.enabled &&
      (candidateRowsForTest ?? NativeCencCatalog.selectedRowsByBuild);

  final bool legacyGateForTest;
  bool get _nativeGate => NativeCencCatalog.enabled && !legacyGateForTest;
  bool _gate(int phase, int fact) => _nativeGate
      ? NativeCencCatalog.gate(phase, fact)
      : switch (phase) {0 => fact == 200, 1 => fact == 1, 2 => fact > 0, _ => false};

  static const String _url = 'https://api.wolfx.jp/cenc_eqlist.json';

  void Function(List<QuakeMessage>)? onListUpdated;

  /// HTTP 轮询状态回调
  void Function(bool connected)? onStatusChanged;
  Timer? _timer;

  // Only the latest admitted request may publish, including error callbacks.
  int _pollRevision = 0;
  DateTime? _lastExternalUpdate;

  /// FAN/Wolfx already refreshed the CENC list — skip HTTP briefly.
  void noteExternalUpdate() {
    _lastExternalUpdate = _now();
    _pollRevision++;
  }

  void start({Duration? interval}) {
    if (_nativeGate) NativeCencCatalog.requireAbi();
    if (_nativeSchedule) NativeCencCatalog.requireScheduleAbi();
    if (_nativeRows) NativeCencCatalog.requireRowsAbi();
    final active = _timer?.isActive == true;
    final start = _nativeSchedule ? NativeCencCatalog.startTimer(active) : !active;
    if (!start) return;
    final period = interval ?? (_nativeSchedule
        ? NativeCencCatalog.duration(2) : const Duration(seconds: 120));
    _timer = Timer.periodic(period, (_) => fetch());
    fetch();
  }

  void stop() {
    _pollRevision++;
    _timer?.cancel();
    _timer = null;
  }

  Future<void> fetch() async {
    if (_nativeGate) NativeCencCatalog.requireAbi();
    if (_nativeSchedule) NativeCencCatalog.requireScheduleAbi();
    if (_nativeRows) NativeCencCatalog.requireRowsAbi();
    final last = _lastExternalUpdate;
    final age = last == null ? null : _now().difference(last);
    final admitted = _nativeSchedule
        ? NativeCencCatalog.admitPoll(age?.inMicroseconds)
        : age == null || age >= const Duration(minutes: 2);
    if (!admitted) return;
    final revision = ++_pollRevision;
    try {
      final uri = Uri.parse(_url);
      final resp = await (_client?.get(uri) ?? http.get(uri))
          .timeout(_nativeSchedule
              ? NativeCencCatalog.duration(3) : const Duration(seconds: 15));
      if (revision != _pollRevision) return;
      if (!_gate(0, resp.statusCode)) {
        onStatusChanged?.call(false);
        print('CENC HTTP ${resp.statusCode}');
        return;
      }

      final data = measureCatalogueParse(
        'cenc.decode',
        () => decodeApiJsonResponse(resp),
      );
      if (!_gate(1, data is Map ? 1 : 0)) return;
      onStatusChanged?.call(true);
      if (revision != _pollRevision) return;

      final items = measureCatalogueParse(
        'cenc.models',
        () => _nativeRows ? NativeCencCatalog.rows(Map<String, dynamic>.from(data as Map))
            : QuakeEventAdapter.convertWolfxCencEqlist(
          Map<String, dynamic>.from(data as Map),
        ),
      );

      if (_gate(2, items.length)) {
        onListUpdated?.call(items);
      }
    } catch (e) {
      if (revision != _pollRevision) return;
      onStatusChanged?.call(false);
      print('CENC eqlist fetch error: $e');
    }
  }
}
