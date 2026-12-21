import 'dart:async';
import '../../hosted_catalogue_trace.dart';
import '../api_json_decoder.dart';
import 'dart:convert';
import 'dart:math' show min;
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import '../../../core/intensity_calculator.dart';
import '../../../core/cwa_report_intensities.dart';
import '../../../core/cwa_intensity_prediction.dart';
import '../../../utils/cwa_location.dart';
import '../../../models/quake_message.dart';
import '../../../models/information_map_data.dart';
import '../../../models/source_payload.dart';
import 'native_cwa_catalog_stub.dart'
    if (dart.library.io) 'native_cwa_catalog_io.dart';

/// CWA地震列表服务
///
/// 该类提供台湾中央气象署(CWA)地震数据获取功能。
/// 通过ExpTech v2 API获取台湾地区的地震报告。
///
/// 主要功能：
/// - 定时轮询ExpTech v2 API
/// - 解析地震数据
/// - 转换CWA震度等级为JMA格式
/// - 24小时body-key去重缓存
///
/// 数据源：
/// - ExpTech v2 API: https://api.core.exptech.dev/api/v2/eq/report?limit=5
///
/// 震度说明：
/// CWA使用0-9级震度，与JMA震度类似：
/// - 0: 震度0
/// - 1: 震度1
/// - 2: 震度2
/// - 3: 震度3
/// - 4: 震度4
/// - 5: 震度5弱 (5-)
/// - 6: 震度5強 (5+)
/// - 7: 震度6弱 (6-)
/// - 8: 震度6強 (6+)
/// - 9: 震度7
class CwaEqlistService {
  static final CwaEqlistService _instance = CwaEqlistService._internal();
  factory CwaEqlistService() => _instance;
  CwaEqlistService._internal() : legacyEnvelope = false, legacyDetail = false, legacyRanks = false, legacyPoll = false, legacyRows = false, legacySelectionForTest = false, legacyAdmissionForTest = false, legacyCachePlanForTest = false, detailClockForTest = null;

  /// Independent instance per hosted configuration (including in-flight HTTP).
  CwaEqlistService.hosted() : legacyEnvelope = false, legacyDetail = false, legacyRanks = false, legacyPoll = false, legacyRows = false, legacySelectionForTest = false, legacyAdmissionForTest = false, legacyCachePlanForTest = false, detailClockForTest = null;
  @visibleForTesting
  CwaEqlistService.forTesting(
    http.Client client, {
    this.legacyEnvelope = false,
    this.legacyDetail = false,
    this.legacyRanks = false,
    this.legacyPoll = false,
    this.legacyRows = false,
    this.legacySelectionForTest = false,
    this.legacyAdmissionForTest = false,
    this.legacyCachePlanForTest = false,
    this.detailClockForTest,
  }) : _client = client;

  final bool legacyEnvelope;
  final bool legacyDetail;
  final bool legacyRanks;
  final bool legacyPoll;
  final bool legacyRows;
  final bool legacySelectionForTest;
  final bool legacyAdmissionForTest;
  final bool legacyCachePlanForTest;
  bool get _nativeCachePlan => NativeCwaCatalog.enabled && !legacyCachePlanForTest;
  bool get _nativeAdmission => NativeCwaCatalog.enabled && !legacyAdmissionForTest;

  bool _acceptStatus(int status) => _nativeAdmission
      ? NativeCwaCatalog.admitHttp(0, status)
      : status == 200;

  bool _acceptRoot(Object? data, int expected) => _nativeAdmission
      ? NativeCwaCatalog.admitHttp(expected, data is List ? 1 : data is Map ? 2 : 0)
      : expected == 1 ? data is List : data is Map;

  bool get _nativeSelection => NativeCwaCatalog.enabled && !legacySelectionForTest;

  int _summaryChoice(int count) => _nativeSelection
      ? NativeCwaCatalog.summaryChoice(count)
      : count == 0 ? 0 : count == 1 ? 1 : 2;

  bool _attachedSummary(QuakeMessage selected, Map<String, dynamic> raw) {
    if (!_nativeSelection) {
      return raw['id'] == selected.eventId && raw['time'] is num &&
          raw['lat'] is num && raw['lon'] is num && raw['mag'] is num;
    }
    const fields = ['time', 'lat', 'lon', 'mag'];
    var mask = 0;
    for (var i = 0; i < fields.length; i++) {
      if (raw[fields[i]] is num) mask |= 1 << i;
    }
    final id = raw['id'];
    return NativeCwaCatalog.attachedSummary(selected.eventId,
      id is String ? id : null, mask);
  }
  bool get _nativeRows => NativeCwaCatalog.enabled && !legacyRows;
  bool get _nativePoll => NativeCwaCatalog.enabled && !legacyPoll;
  bool _currentPoll(int generation) => _nativePoll
      ? NativeCwaCatalog.pollCurrent(generation, _generation)
      : generation == _generation;
  Duration _pollDuration(int which, int seconds) => _nativePoll
      ? NativeCwaCatalog.pollDuration(which)
      : Duration(seconds: seconds);
  bool get _nativeRanks => NativeCwaCatalog.enabled && !legacyRanks;
  final DateTime Function()? detailClockForTest;
  DateTime _detailNow() => detailClockForTest?.call() ?? DateTime.now();
  bool get _nativeDetail => NativeCwaCatalog.enabled && !legacyDetail;
  bool get _nativeEnvelope => NativeCwaCatalog.enabled && !legacyEnvelope;

  http.Client? _client;
  bool _fetching = false;
  int _generation = 0;
  final _details = <String, ({Map<String, dynamic> raw, DateTime at})>{};
  final _detailRequests = <String, Future<Map<String, dynamic>?>>{};

  /// ExpTech v2 API地址
  static const String _url =
      'https://api.core.exptech.dev/api/v2/eq/report?limit=25';

  /// 定时器
  Timer? _timer;

  /// 最新地震列表
  final List<QuakeMessage> _latestList = [];

  /// 获取最新列表（只读）
  List<QuakeMessage> get latestList => List.unmodifiable(_latestList);

  /// 列表更新回调
  void Function(List<QuakeMessage>)? onListUpdated;

  /// 最新官方事件更新回调，字段格式与统一事件适配器的 CWA 输入一致。
  void Function(Map<String, dynamic>)? onCurrentUpdated;

  /// HTTP 轮询状态回调
  void Function(bool connected)? onStatusChanged;

  DateTime? _lastExternalUpdate;
  bool _pollStarted = false;

  /// FAN already refreshed the CWA list — skip HTTP briefly.
  void noteExternalUpdate() => _lastExternalUpdate = _detailNow();

  /// 启动轮询
  ///
  /// [interval] 轮询间隔，默认30秒（信息列表，无需 10s）
  void start({Duration? interval}) {
    if (_nativeEnvelope) NativeCwaCatalog.requireAbi();
    if (_nativeDetail) NativeCwaCatalog.requireDetailAbi();
    if (_nativeRanks) NativeCwaCatalog.requireRanksAbi();
    if (_nativePoll) NativeCwaCatalog.requirePollAbi();
    if (_nativeRows) NativeCwaCatalog.requireRowAbi();
    if (_nativeSelection) NativeCwaCatalog.requireSelectionAbi();
    if (_nativeAdmission) NativeCwaCatalog.requireAdmissionAbi();
    if (_nativeCachePlan) NativeCwaCatalog.requireCachePlanAbi();
    _pollStarted = true;
    _timer?.cancel();
    _fetch();
    _timer = Timer.periodic(interval ?? _pollDuration(3, 30), (_) => _fetch());
  }

  /// 停止轮询
  void stop() {
    _generation = _nativePoll && _pollStarted
        ? NativeCwaCatalog.pollStop(_generation)
        : _generation + 1;
    _timer?.cancel();
    _timer = null;
  }

  /// 获取地震数据
  Future<void> _fetch() async {
    final last = _lastExternalUpdate;
    final age = last == null ? null : _detailNow().difference(last);
    final admitted = _nativePoll
        ? NativeCwaCatalog.pollAdmit(_fetching, age?.inMicroseconds)
        : !_fetching && (age == null || age >= const Duration(minutes: 2));
    if (!admitted) return;
    _fetching = true;
    final generation = _generation;
    try {
      final resp = await _requestList();
      if (!_currentPoll(generation)) return;
      if (!_acceptStatus(resp.statusCode)) {
        onStatusChanged?.call(false);
        return;
      }

      final data = measureCatalogueParse(
        'cwa.decode',
        () => decodeApiJsonBytes(resp.bodyBytes),
      );
      final rows = data is List ? data : null;
      final envelope = _nativeEnvelope
          ? NativeCwaCatalog.envelope(rows)
          : (rows == null ? 0 : rows.isNotEmpty && rows.first is Map ? 2 : 1);
      if (envelope == 0) {
        // Preserve the diagnostic excerpt, only decode text on an invalid shape.
        final raw = utf8.decode(resp.bodyBytes);
        debugPrint(
          'CWA Eqlist unexpected format: ${raw.substring(0, min(200, raw.length))}',
        );
        onStatusChanged?.call(false);
        return;
      }

      final list = rows!;
      final currentPayload = envelope == 2
          ? Map<String, dynamic>.from(list.first as Map)
          : null;

      measureCatalogueParse('cwa.models', () {
        _latestList.clear();
        for (final entry in list) {
          if (entry is! Map) continue;
          final parsed = _parseCwaItem(Map<String, dynamic>.from(entry));
          if (parsed != null) _latestList.add(parsed);
        }
      });
      onListUpdated?.call(_latestList);
      onStatusChanged?.call(true);
      if (currentPayload != null) {
        final detail = await _loadDetail(currentPayload);
        if (!_currentPoll(generation)) return;
        onCurrentUpdated?.call(detail ?? currentPayload);
      }
    } catch (e) {
      if (!_currentPoll(generation)) return;
      debugPrint('CWA Eqlist fetch error: $e');
      onStatusChanged?.call(false);
    } finally {
      _fetching = false;
    }
  }

  @visibleForTesting
  Future<void> fetchForTesting() => _fetch();

  Future<http.Response> _requestList() =>
      (_client?.get(Uri.parse(_url)) ?? http.get(Uri.parse(_url))).timeout(
        _pollDuration(4, 15),
      );

  /// Older list rows do not receive the automatic request for the newest
  /// report. Resolve their official detail without updating the live list.
  Future<Map<String, dynamic>?> observedDetailFor(
    QuakeMessage selected,
    bool Function(QuakeMessage) matches,
  ) async {
    if (_nativeRanks) NativeCwaCatalog.requireRanksAbi();
    if (_nativePoll) NativeCwaCatalog.requirePollAbi();
    if (_nativeRows) NativeCwaCatalog.requireRowAbi();
    if (_nativeSelection) NativeCwaCatalog.requireSelectionAbi();
    if (_nativeAdmission) NativeCwaCatalog.requireAdmissionAbi();
    if (_nativeCachePlan) NativeCwaCatalog.requireCachePlanAbi();
    final raw = selected.informationMap?.cwaSourcePayload;
    if (raw != null && _attachedSummary(selected, raw)) return _loadDetail(raw);

    final retained = _latestList.where(matches).toList();
    final retainedChoice = _summaryChoice(retained.length);
    if (retainedChoice == 1) {
      final summary = retained.single.informationMap?.cwaSourcePayload;
      return summary == null ? null : _loadDetail(summary);
    }
    if (retainedChoice == 2) return null;

    final response = await _requestList();
    if (!_acceptStatus(response.statusCode)) return null;
    final rows = decodeApiJsonBytes(response.bodyBytes);
    if (!_acceptRoot(rows, 1)) return null;
    final candidates = <Map<String, dynamic>>[];
    for (final row in (rows as List).whereType<Map>()) {
      final summary = Map<String, dynamic>.from(row);
      final parsed = _parseCwaItem(summary);
      if (parsed != null && matches(parsed)) candidates.add(summary);
    }
    return _summaryChoice(candidates.length) == 1 ? _loadDetail(candidates.single) : null;
  }

  static const _detailFields = ['id', 'time', 'lat', 'lon', 'mag', 'depth'];

  bool _matchesDetail(Map<String, dynamic> summary, Map<String, dynamic> detail) =>
      _nativeDetail
          ? NativeCwaCatalog.detailMatches(
              [for (final field in _detailFields) summary[field]],
              [for (final field in _detailFields) detail[field]],
            )
          : _detailFields.every((field) => detail[field] == summary[field]);

  bool _detailFresh(DateTime at) {
    final age = _detailNow().difference(at);
    return _nativeDetail
        ? NativeCwaCatalog.detailFresh(age.inMicroseconds)
        : age < const Duration(minutes: 5);
  }

  Future<Map<String, dynamic>?> _loadDetail(
    Map<String, dynamic> summary,
  ) async {
    if (_nativeDetail) NativeCwaCatalog.requireDetailAbi();
    if (_nativeRanks) NativeCwaCatalog.requireRanksAbi();
    if (_nativeSelection) NativeCwaCatalog.requireSelectionAbi();
    if (_nativeAdmission) NativeCwaCatalog.requireAdmissionAbi();
    if (_nativeCachePlan) NativeCwaCatalog.requireCachePlanAbi();
    final id = summary['id'];
    final key = _nativeSelection
        ? NativeCwaCatalog.detailKey(id is String ? id : null,
            summary['md5']?.toString() ?? '')
        : id is String && id.isNotEmpty ? '$id|${summary['md5'] ?? ''}' : null;
    if (key == null) return null;
    final requestId = id as String;
    final cached = _details[key];
    final reusable = cached != null &&
        _detailFresh(cached.at) && _matchesDetail(summary, cached.raw);
    final cachedAction = _nativeCachePlan
        ? NativeCwaCatalog.cachedDetailAction(cached != null, reusable)
        : cached == null ? 0 : reusable ? 2 : 1;
    if (cachedAction != 0) _details.remove(key);
    if (cachedAction == 2) {
      _details[key] = cached!;
      return cached.raw;
    }
    final pending = _detailRequests[key];
    final join = _nativeDetail
        ? NativeCwaCatalog.detailJoin(pending != null)
        : pending != null;
    final detail = await (join ? pending! : (_detailRequests[key] =
        _fetchDetail(requestId).whenComplete(() {
          _detailRequests.remove(key);
        })));
    // Bind the original detail to this exact summary, never the nearest quake.
    if (detail == null || !_matchesDetail(summary, detail)) return null;
    _details[key] = (raw: detail, at: _detailNow());
    if (_nativeCachePlan) {
      final evictions = NativeCwaCatalog.detailEvictions(_details.length);
      for (var i = 0; i < evictions; i++) {
        _details.remove(_details.keys.first);
      }
    } else {
      while (_nativeDetail
          ? NativeCwaCatalog.detailOverCapacity(_details.length)
          : _details.length > 16) {
        _details.remove(_details.keys.first);
      }
    }
    return detail;
  }

  // Extract only structural wire facts. Rust parses grades, canonicalizes
  // counties, selects maxima, and orders the resulting rows.
  List<dynamic> _nativeCountyRows(Map<String, dynamic> raw) {
    final candidates = <List<Object>>[];
    void fact(Object? name, Object? value, bool ordinal) {
      if (name is String && value != null) {
        candidates.add([
          utf8.decode(utf8.encode(name)),
          utf8.decode(utf8.encode(value.toString())),
          ordinal,
        ]);
      }
    }

    final list = raw['list'];
    if (list is Map) {
      for (final entry in list.entries) {
        final county = entry.value;
        if (county is! Map) continue;
        fact(entry.key, county['int'], true);
        final towns = county['town'];
        if (towns is Map) {
          for (final station in towns.values.whereType<Map>()) {
            fact(entry.key, station['int'], true);
          }
        }
      }
    }
    final prefixes = raw['intensities'];
    if (prefixes is List) {
      for (final pref in prefixes.whereType<Map>()) {
        fact(pref['pref'], pref['maxIntensity'], false);
        final areas = pref['areas'];
        if (areas is! List) continue;
        for (final area in areas.whereType<Map>()) {
          final name = pref['pref'] ?? area['area'];
          fact(name, area['maxIntensity'], false);
          final stations = area['stations'];
          if (stations is List) {
            for (final station in stations.whereType<Map>()) {
              fact(name, station['intensity'], false);
            }
          }
        }
      }
    }
    final areas = raw['intensityAreas'];
    if (areas is List) {
      for (final area in areas.whereType<Map>()) {
        fact(area['name'], area['intensity'], false);
      }
    }
    return NativeCwaCatalog.countyRanks([
      CwaIntensityPrediction.countyAliases,
      CwaIntensityPrediction.counties.toList(),
      candidates,
    ]);
  }

  String _countyWarnArea(Map<String, dynamic> item) {
    if (!_nativeRanks) return CwaReportIntensities.toWarnArea(item);
    final rows = _nativeCountyRows(item);
    if (rows.isEmpty) return '';
    return jsonEncode([
      for (final row in rows.cast<List<dynamic>>())
        {'name': row[0], 'intensity': row[1], 'rank': row[2], 'kind': 'observed'},
    ]);
  }

  Future<Map<String, dynamic>?> _fetchDetail(String id) async {
    try {
      final uri = Uri.https('api.core.exptech.dev', '/api/v2/eq/report/$id');
      final resp = await (_client?.get(uri) ?? http.get(uri)).timeout(
        _pollDuration(5, 6),
      );
      if (!_acceptStatus(resp.statusCode)) return null;
      final decoded = measureCatalogueParse(
        'cwa.detail',
        () => decodeApiJsonBytes(resp.bodyBytes),
      );
      if (!_acceptRoot(decoded, 2)) return null;
      final detail = Map<String, dynamic>.from(decoded as Map);
      final empty = _nativeRanks
          ? _nativeCountyRows(detail).isEmpty
          : CwaReportIntensities.countyRanks(detail).isEmpty;
      return empty ? null : detail;
    } catch (e) {
      debugPrint('CWA report detail fetch error: $e');
      return null;
    }
  }

  /// 解析CWA数据项
  ///
  /// 参考 kanameishi status.js cwaEqlist 处理逻辑
  _CwaFields _legacyRow(Map<String, dynamic> item) {
      final String id = item['id']?.toString() ?? '';

      // 时间处理 - CWA时间戳为毫秒
      final int timeMs = item['time'] ?? 0;
      final DateTime originTime = timeMs > 0
          ? DateTime.fromMillisecondsSinceEpoch(
              timeMs,
              isUtc: true,
            ).add(const Duration(hours: 8))
          : _detailNow();

      // 坐标和震源参数
      final double latitude =
          double.tryParse(item['lat']?.toString() ?? '') ?? 0.0;
      final double longitude =
          double.tryParse(item['lon']?.toString() ?? '') ?? 0.0;
      final double magnitude =
          double.tryParse(item['mag']?.toString() ?? '') ?? 0.0;
      final double depth =
          double.tryParse(item['depth']?.toString() ?? '') ?? 0.0;

      // 地点处理 - 提取 "(位於...)" 部分
      String location =
          item['loc']?.toString() ?? item['placeName']?.toString() ?? '';
      location = cwaDisplayLocation(location);

      // 震度转换 - CWA int (0-9) 转换为日文汉字格式
      final int intensityNum =
          int.tryParse(item['int']?.toString() ?? '') ?? -1;
      final String? jmaShindo = _cwaIntensityToKanji(intensityNum);

      // 参考 USGS/EMSC，使用 CSIS 计算最大烈度
      final int maxIntensity = IntensityCalculator.calcCsisLevel(
        magnitude,
        depth,
        0,
      );

      return (
        id: id.isNotEmpty ? id : 'cwa_${_detailNow().millisecondsSinceEpoch}',
        location: location.isNotEmpty ? location : '未知地点',
        magnitude: magnitude,
        latitude: latitude,
        longitude: longitude,
        depth: depth,
        originTime: originTime,
        jmaShindo: jmaShindo,
        maxIntensity: maxIntensity,
      );
  }

  _CwaFields? _nativeRow(Map<String, dynamic> item) {
    final rawTime = item['time'];
    final wall = _detailNow();
    final fields = NativeCwaCatalog.rowFields({
      for (final key in const ['id', 'loc', 'placeName', 'lat', 'lon', 'mag', 'depth', 'int'])
        key: item[key]?.toString().codeUnits,
      'badTime': rawTime != null && rawTime is! int,
      'time': rawTime is int ? rawTime : null,
      'nowMs': wall.millisecondsSinceEpoch,
    });
    if (fields == null) return null;
    String text(int index) => String.fromCharCodes((fields[index] as List).cast<int>());
    double number(int index) {
      final words = (fields[4] as List)[index] as List;
      return (ByteData(8)
        ..setUint32(0, words[0] as int)
        ..setUint32(4, words[1] as int)).getFloat64(0);
    }
    return (
      id: text(0), location: text(2),
      latitude: number(0), longitude: number(1),
      magnitude: number(2), depth: number(3),
      originTime: fields[1] == null ? wall :
          DateTime.fromMillisecondsSinceEpoch(fields[1] as int, isUtc: true),
      jmaShindo: fields[3] as String?, maxIntensity: fields[5] as int,
    );
  }

  QuakeMessage? _parseCwaItem(Map<String, dynamic> item) {
    try {
      final row = _nativeRows ? _nativeRow(item) : _legacyRow(item);
      if (row == null) return null;
      return QuakeMessage(
        source: QuakeSourceType.cwa,
        eventId: row.id,
        location: row.location,
        magnitude: row.magnitude,
        latitude: row.latitude,
        longitude: row.longitude,
        depth: row.depth,
        originTime: row.originTime,
        jmaShindo: row.jmaShindo,
        maxIntensity: row.maxIntensity,
        isHistory: true,
        isInfoEvent: true,
        infoTypeName: '中央氣象署地震報告',
        informationMap: InformationMapData(
          source: 'cwaEqlist',
          origin: 0,
          titleText: '中央氣象署 地震報告',
          warnArea: _countyWarnArea(item),
          cwaSourcePayload: snapshotSourcePayload(item),
        ),
      );
    } catch (e) {
      return null;
    }
  }

  /// 将 CWA 震度数值转换为符号格式
  ///
  /// 参考 kanameishi 的 shindoScale 数组
  /// - 0-4: 直接输出数字
  /// - 5: 5-
  /// - 6: 5+
  /// - 7: 6-
  /// - 8: 6+
  /// - 9: 7
  String? _cwaIntensityToKanji(int intensity) {
    switch (intensity) {
      case 0:
        return '0';
      case 1:
        return '1';
      case 2:
        return '2';
      case 3:
        return '3';
      case 4:
        return '4';
      case 5:
        return '5-';
      case 6:
        return '5+';
      case 7:
        return '6-';
      case 8:
        return '6+';
      case 9:
        return '7';
      default:
        return null;
    }
  }
}


typedef _CwaFields = ({
  String id,
  String location,
  double magnitude,
  double latitude,
  double longitude,
  double depth,
  DateTime originTime,
  String? jmaShindo,
  int maxIntensity,
});
