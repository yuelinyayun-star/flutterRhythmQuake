import 'dart:async';
import 'api_json_decoder.dart';

import 'package:http/http.dart' as http;

import '../../models/source_status.dart';
import '../../models/unified_quake_data.dart';
import '../quake_event_adapter.dart';
import 'base_source.dart';
import 'native_icl_product_stub.dart'
    if (dart.library.io) 'native_icl_product_io.dart';
import 'native_chinaeew_icl_http_stub.dart'
    if (dart.library.io) 'native_chinaeew_icl_http_io.dart';

class ChinaEewIclService extends BaseSourceService {
  static final ChinaEewIclService _instance = ChinaEewIclService._internal();
  factory ChinaEewIclService() => _instance;
  ChinaEewIclService._internal();

  static const sourceName = 'China_EEW_ICL';
  static const enabledPreferenceKey = 'chinaeew_icl_debug_enabled';
  static final listEndpoint = Uri.parse(
    'https://mobile-new.chinaeew.cn/v1/earlywarnings?start_at=&updates=',
  );
  static const pollInterval = Duration(seconds: 30);
  static const _seenReportLimit = 200;

  static int _policy(int op, int a, int b, int fallback) =>
      NativeChinaEewIclHttp.enabled
          ? NativeChinaEewIclHttp.apply(op, a, b)
          : fallback;

  static bool _current(int generation, int? owner) =>
      owner != null &&
      _policy(2, generation, owner, generation == owner ? 1 : 0) == 1;

  static bool _okStatus(int status) =>
      _policy(0, status, 0, status == 200 ? 1 : 0) == 1;

  static bool _validEnvelope(Object? decoded) {
    if (decoded is! Map) return false;
    final validCode = decoded['code'] == 0;
    final hasList = decoded['data'] is List;
    return _policy(1, validCode ? 1 : 0, hasList ? 1 : 0,
        validCode && hasList ? 1 : 0) == 1;
  }

  static Duration get _timeout => Duration(seconds: _policy(6, 0, 0, 15));

  http.Client client = http.Client();
  final _stateController = StreamController<void>.broadcast();
  final Map<String, int> _seenReports = {};
  Timer? _pollTimer;
  bool _enabled = false;
  int? _inFlightGeneration;
  bool _hasBaseline = false;
  int _generation = 0;

  SourceStatus status = SourceStatus.disconnected;
  String? lastError;
  DateTime? lastPollAt;
  UnifiedQuakeData? latestListedEvent;
  int receivedReports = 0;
  int listedEvents = 0;

  @override
  String get name => sourceName;
  @override
  bool get autoStart => false;
  bool get isEnabled => _enabled;
  Stream<void> get onDebugStateChanged => _stateController.stream;

  void _setStatus(SourceStatus value) {
    status = value;
    onStatusChanged?.call(value);
    _stateController.add(null);
  }

  @override
  void connect() {
    if (_enabled) return;
    NativeChinaEewIclHttp.requireAbi();
    if (NativeChinaEewIclHttp.enabled) NativeIclProduct.requireAbi();
    _enabled = true;
    _hasBaseline = false;
    _seenReports.clear();
    final generation = ++_generation;
    _setStatus(SourceStatus.connecting);
    unawaited(_poll(generation));
  }

  Future<void> refresh() async {
    if (!_enabled) return;
    await _poll(_generation);
  }

  Future<void> _poll(int generation) async {
    if (!_enabled ||
        !_current(generation, _generation) ||
        _current(generation, _inFlightGeneration)) {
      return;
    }
    _inFlightGeneration = generation;
    _pollTimer?.cancel();
    try {
      final response = await client
          .get(listEndpoint)
          .timeout(_timeout);
      if (!_okStatus(response.statusCode)) {
        throw StateError('HTTP ${response.statusCode}');
      }
      final decoded = decodeApiJsonBytes(response.bodyBytes);
      if (!_validEnvelope(decoded)) {
        throw const FormatException('Invalid ICL warning list');
      }
      if (!_enabled || !_current(generation, _generation)) return;
      final entries = ((decoded as Map)['data'] as List).whereType<Map>().toList();
      listedEvents = entries.length;
      latestListedEvent = entries.isEmpty
          ? null
          : QuakeEventAdapter.convertChinaEewIcl(
              Map<String, dynamic>.from(entries.first),
              isSnapshot: true,
              nativeProduct: NativeChinaEewIclHttp.enabled,
            );
      final baseline = !_hasBaseline;
      for (final entry in entries) {
        if (!_enabled || !_current(generation, _generation)) return;
        final summary = Map<String, dynamic>.from(entry);
        final id = summary['eventId']?.toString();
        final revision = (summary['updates'] as num?)?.toInt();
        if (id == null || id.isEmpty || revision == null) continue;
        final previous = _seenReports[id] ?? 0;
        if (_policy(3, revision, previous, revision >= 1 && revision > previous ? 1 : 0) != 1) {
          continue;
        }
        _seenReports[id] = revision;
        final removeCount = _policy(4, _seenReports.length, 0,
            _seenReports.length - _seenReportLimit);
        if (removeCount > 0) {
          final oldest = _seenReports.keys.take(removeCount).toList();
          _seenReports.removeWhere((key, _) => oldest.contains(key));
        }
        if (baseline || !_isRecent(summary['updateAt'])) continue;
        final body = await _matchingDetail(id, revision) ?? summary;
        if (!_enabled || !_current(generation, _generation)) return;
        final event = QuakeEventAdapter.convertChinaEewIcl(body, nativeProduct: NativeChinaEewIclHttp.enabled);
        if (event == null) continue;
        emitUnified(event);
        receivedReports++;
      }
      _hasBaseline = true;
      lastPollAt = DateTime.now();
      lastError = null;
      _setStatus(SourceStatus.connected);
    } catch (error) {
      if (!_enabled || !_current(generation, _generation)) return;
      lastError = error is FormatException ? '报文格式未识别' : '预警列表连接失败';
      _setStatus(SourceStatus.error);
    } finally {
      if (_current(generation, _inFlightGeneration)) _inFlightGeneration = null;
      if (_enabled && _current(generation, _generation)) {
        _pollTimer = Timer(Duration(seconds: _policy(7, 0, 0, pollInterval.inSeconds)),
            () => unawaited(_poll(generation)));
      }
    }
  }

  Future<Map<String, dynamic>?> _matchingDetail(String id, int revision) async {
    try {
      final uri = Uri.parse('${listEndpoint.origin}/v1/earlywarnings/$id');
      final response = await client
          .get(uri)
          .timeout(_timeout);
      if (!_okStatus(response.statusCode)) return null;
      final decoded = decodeApiJsonBytes(response.bodyBytes);
      if (!_validEnvelope(decoded)) {
        return null;
      }
      for (final entry in ((decoded as Map)['data'] as List).reversed) {
        if (entry is Map &&
            _policy(2, entry['updates'] == revision ? 1 : 0, 1,
                entry['updates'] == revision ? 1 : 0) == 1) {
          return Map<String, dynamic>.from(entry);
        }
      }
    } catch (_) {
      // The list report is still an original ICL EEW report without details.
    }
    return null;
  }

  static bool _isRecent(Object? value) {
    if (value is! num) return false;
    final timestamp = DateTime.fromMillisecondsSinceEpoch(
      value.toInt(),
      isUtc: true,
    );
    final age = DateTime.now().toUtc().difference(timestamp);
    return _policy(5, age.inMicroseconds, 0,
        age >= const Duration(seconds: -30) &&
                age <= const Duration(minutes: 2)
            ? 1
            : 0) == 1;
  }

  @override
  void disconnect() {
    _enabled = false;
    ++_generation;
    _pollTimer?.cancel();
    _pollTimer = null;
    lastError = null;
    _setStatus(SourceStatus.disconnected);
  }
}
