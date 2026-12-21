import 'dart:async';
import '../../hosted_catalogue_trace.dart';
import '../api_json_decoder.dart';
import '../native_p2p_jma_merge.dart'
    if (dart.library.js_interop) 'native_jma_catalog_web.dart'
    show NativeP2pPoints, NativeP2pReportMaximum, NativeP2pQuakeFields,
        NativeP2pEventClock, NativeP2pBulletinTitle;
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import '../../../models/quake_message.dart';
import '../../../models/information_map_data.dart';
import '../../quake_event_adapter.dart';
import 'native_jma_catalog_stub.dart'
    if (dart.library.io) 'native_jma_catalog_io.dart'
    if (dart.library.js_interop) 'native_jma_catalog_web.dart'
    show NativeJmaCatalogueHttp;

/// JMA地震情报服务
///
/// 该类提供日本气象厅(JMA)地震情报获取功能。
/// 通过P2PQuake API获取JMA发布的地震情报。
///
/// 主要功能：
/// - 定时轮询P2PQuake API
/// - 解析不同类型的地震情报
/// - 转换JMA震度等级
/// - 时间格式处理 (JST = UTC+9)
///
/// 数据源：
/// - P2PQuake API: https://api.p2pquake.net/v2/history?codes=551
///
/// 情报类型：
/// - ScalePrompt: 震度速报 (只有震度，震源调查中)
/// - Destination: 震源情报 (只有震源，震度不明)
/// - ScaleAndDestination: 震度・震源情报
/// - DetailScale: 各地震度情报
/// - Foreign: 远地地震情报
/// - Other: 其他情报
class JmaEqlistService {
  static final JmaEqlistService _instance = JmaEqlistService._internal();
  factory JmaEqlistService() => _instance;
  JmaEqlistService._internal() : legacyHttpGateForTest = false, legacyRowsForTest = false, legacyScheduleForTest = false, legacyTitleForTest = false, legacyClocksForTest = false, legacyMapForTest = false, clockForTest = null;

  /// Independent instance per hosted configuration (including in-flight HTTP).
  JmaEqlistService.hosted() : legacyHttpGateForTest = false, legacyRowsForTest = false, legacyScheduleForTest = false, legacyTitleForTest = false, legacyClocksForTest = false, legacyMapForTest = false, clockForTest = null;
  @visibleForTesting
  JmaEqlistService.forTesting(this._client, {this.legacyHttpGateForTest = false, this.legacyRowsForTest = false, this.legacyScheduleForTest = false, this.legacyTitleForTest = false, this.legacyClocksForTest = false, this.legacyMapForTest = false, this.clockForTest});
  final bool legacyHttpGateForTest;
  final bool legacyRowsForTest;
  final bool legacyScheduleForTest;
  final bool legacyTitleForTest;
  final bool legacyClocksForTest;
  final bool legacyMapForTest;
  bool get _nativeMap => NativeJmaCatalogueHttp.enabled && !legacyMapForTest;

  void _requireMapAbi() {
    if (!_nativeMap) return;
    NativeJmaCatalogueHttp.requireMapAbi();
    NativeP2pPoints.requireAbi();
    NativeP2pReportMaximum.requireAbi();
    NativeP2pQuakeFields.requireAbi();
    NativeP2pEventClock.requireAbi();
    NativeP2pBulletinTitle.requireAbi();
  }

  InformationMapData? _httpMap(Map<String, dynamic> item, Map earthquake, Map? issue) {
    if (!_nativeMap) {
      final event = QuakeEventAdapter.convert('jmaEqlist', item, 2);
      return event == null ? null : InformationMapData.fromEvent(event);
    }
    // Legacy shared map projection returns null before reading points/clocks if issue is absent.
    if (issue == null) return null;
    final type = issue['type'] as String?;
    final points = item['points'] as List?;
    final comments = item['comments'];
    final event = QuakeEventAdapter.convert(
      'jmaEqlist', item, 2,
      p2pWarnArea: NativeP2pPoints.warnArea(points),
      p2pMaximum: NativeP2pReportMaximum.project(earthquake['maxScale'], type, points),
      p2pQuakeFields: NativeP2pQuakeFields.project(earthquake['hypocenter'], type),
      p2pClock: NativeP2pEventClock.project(
        earthquakeClock: earthquake['time'] as String?,
        issueClock: issue['time'] as String?,
        issueId: issue['eventId'],
        outerId: item['_id'],
      ),
      p2pTitle: NativeP2pBulletinTitle.project(type,
        comments is Map ? comments['freeFormComment'] : null,
        comments is Map ? comments['forecast'] : null,
        earthquake['freeFormComment']),
    );
    return event == null ? null : InformationMapData.fromEvent(event);
  }
  bool get _nativeClocks => NativeJmaCatalogueHttp.enabled && !legacyClocksForTest;

  (String, DateTime?, DateTime?) _rowClocks(String origin, String issue) {
    if (_nativeClocks) return NativeJmaCatalogueHttp.rowClocks(origin, issue);
    final id = origin.replaceAll('/', '-');
    final reported = issue.replaceAll('/', '-');
    return (id, DateTime.tryParse(id),
      reported.isEmpty ? null : DateTime.tryParse(reported));
  }
  bool get _nativeTitle => NativeJmaCatalogueHttp.enabled && !legacyTitleForTest;

  String _rowTitle(String type, Map<String, dynamic> item, Map earthquake) {
    if (!_nativeTitle) return _getIssueTitle(type, item);
    final comments = item['comments'];
    return NativeJmaCatalogueHttp.rowTitle([
      type,
      if (comments is Map) ...[
        comments['freeFormComment']?.toString() ?? '',
        comments['forecast']?.toString() ?? '',
      ] else ...['', ''],
      earthquake['freeFormComment']?.toString() ?? '',
    ]);
  }
  final DateTime Function()? clockForTest;
  bool get _nativeSchedule => NativeJmaCatalogueHttp.enabled && !legacyScheduleForTest;
  DateTime _now() => clockForTest?.call() ?? DateTime.now();
  bool get _nativeHttpRows => NativeJmaCatalogueHttp.enabled && !legacyRowsForTest;
  bool get _nativeHttp => NativeJmaCatalogueHttp.enabled && !legacyHttpGateForTest;
  bool _acceptStatus(int status) => _nativeHttp
      ? NativeJmaCatalogueHttp.gate(0, status) == 1 : status == 200;
  int _rootDisposition(Object? body) => _nativeHttp
      ? NativeJmaCatalogueHttp.gate(1, body is List ? body.length : body == null ? -1 : -2)
      : body is List ? (body.isEmpty ? 1 : 2) : body == null ? 1 : 0;
  bool _publishable(int count) => _nativeHttp
      ? NativeJmaCatalogueHttp.gate(2, count) == 1 : count > 0;
  http.Client? _client;

  /// P2PQuake API地址
  ///
  /// codes=551 表示地震情报
  /// 先获取最近100条情报，过滤无完整震源的速报后由列表管理器保留最新50条。
  static const String _url =
      'https://api.p2pquake.net/v2/history?codes=551&limit=100';

  /// 定时器
  Timer? _timer;

  // Only the latest admitted request may publish, including error callbacks.
  int _pollRevision = 0;

  /// 列表更新回调
  void Function(List<QuakeMessage>)? onListUpdated;

  /// HTTP 轮询状态回调
  ///
  /// - true: 最近一次拉取成功（HTTP 200 且解析流程未抛异常）
  /// - false: 最近一次拉取失败（HTTP 非 200 / 解析异常）
  void Function(bool connected)? onStatusChanged;

  String? _webCatalogueError;
  String? get webCatalogueError => _webCatalogueError;

  bool _webReady() {
    if (!NativeJmaCatalogueHttp.webDefault ||
        !(_nativeHttp || _nativeHttpRows || _nativeSchedule || _nativeTitle ||
            _nativeMap || _nativeClocks)) return true;
    try {
      NativeJmaCatalogueHttp.requireAbi();
      _webCatalogueError = null;
      return true;
    } on StateError catch (e) {
      if (_webCatalogueError != e.message) {
        _webCatalogueError = e.message;
        debugPrint(_webCatalogueError);
      }
      return false;
    }
  }

  DateTime? _lastExternalUpdate;

  /// Wolfx already refreshed the JMA list — skip HTTP briefly.
  void noteExternalUpdate() {
    _lastExternalUpdate = _now();
    _pollRevision++;
  }

  /// 启动轮询
  ///
  /// 每30秒获取一次数据
  void start({Duration? interval}) {
    if (!_webReady()) {
      stop();
      onStatusChanged?.call(false);
      return;
    }
    if (_nativeHttp) NativeJmaCatalogueHttp.requireAbi();
    if (_nativeHttpRows) NativeJmaCatalogueHttp.requireRowsAbi();
    if (_nativeSchedule) NativeJmaCatalogueHttp.requireScheduleAbi();
    if (_nativeTitle) NativeJmaCatalogueHttp.requireTitleAbi();
    _requireMapAbi();
    if (_nativeClocks) {
      NativeJmaCatalogueHttp.requireClocksAbi();
      NativeJmaCatalogueHttp.requireNumbersAbi();
    }
    _timer?.cancel();
    _pollRevision++;
    fetch();
    final period = interval ?? (_nativeSchedule
        ? NativeJmaCatalogueHttp.duration(1) : const Duration(seconds: 30));
    _timer = Timer.periodic(period, (_) => fetch());
  }

  /// 停止轮询
  void stop() {
    _pollRevision++;
    _timer?.cancel();
    _timer = null;
  }

  /// 获取地震情报数据
  Future<void> fetch() async {
    if (!_webReady()) {
      onStatusChanged?.call(false);
      return;
    }
    if (_nativeHttp) NativeJmaCatalogueHttp.requireAbi();
    if (_nativeHttpRows) NativeJmaCatalogueHttp.requireRowsAbi();
    if (_nativeSchedule) NativeJmaCatalogueHttp.requireScheduleAbi();
    if (_nativeTitle) NativeJmaCatalogueHttp.requireTitleAbi();
    _requireMapAbi();
    if (_nativeClocks) {
      NativeJmaCatalogueHttp.requireClocksAbi();
      NativeJmaCatalogueHttp.requireNumbersAbi();
    }
    final pushed = _lastExternalUpdate;
    final age = pushed == null ? null : _now().difference(pushed);
    final admit = _nativeSchedule ? NativeJmaCatalogueHttp.admitPoll(age?.inMicroseconds)
        : age == null || age >= const Duration(minutes: 2);
    if (!admit) return;
    final revision = ++_pollRevision;
    try {
      final resp = await _requestReports();
      if (revision != _pollRevision) return;
      if (!_acceptStatus(resp.statusCode)) {
        onStatusChanged?.call(false);
        return;
      }

      final body = measureCatalogueParse('jma.decode', () => decodeApiJsonResponse(resp));
      final disposition = _rootDisposition(body);
      if (disposition == 0) {
        // Preserve the old HTTP auto-path cast diagnostic, not manual silence.
        body as List?;
      }
      onStatusChanged?.call(true);
      if (revision != _pollRevision) return;
      if (disposition != 2) return;
      final list = body as List;

      final items = measureCatalogueParse(
        'jma.models',
        () => _parseReports(list).toList(),
      );
      if (_publishable(items.length)) onListUpdated?.call(items);
    } catch (e) {
      if (revision != _pollRevision) return;
      debugPrint('JMA Eqlist fetch error: $e');
      onStatusChanged?.call(false);
    }
  }

  Future<http.Response> _requestReports() =>
      (_client?.get(Uri.parse(_url)) ?? http.get(Uri.parse(_url))).timeout(
        _nativeSchedule ? NativeJmaCatalogueHttp.duration(2) : const Duration(seconds: 15),
      );

  /// Read observed reports for a manual map lookup without publishing a list.
  Future<List<QuakeMessage>> observedReports() async {
    if (!_webReady()) return const [];
    if (_nativeHttp) NativeJmaCatalogueHttp.requireAbi();
    if (_nativeHttpRows) NativeJmaCatalogueHttp.requireRowsAbi();
    if (_nativeSchedule) NativeJmaCatalogueHttp.requireScheduleAbi();
    if (_nativeTitle) NativeJmaCatalogueHttp.requireTitleAbi();
    _requireMapAbi();
    if (_nativeClocks) {
      NativeJmaCatalogueHttp.requireClocksAbi();
      NativeJmaCatalogueHttp.requireNumbersAbi();
    }
    final response = await _requestReports();
    if (!_acceptStatus(response.statusCode)) return const [];
    final rows = decodeApiJsonBytes(response.bodyBytes);
    if (_rootDisposition(rows) != 2) return const [];
    return _parseReports(
      rows as List,
    ).where((row) {
      final text = row.informationMap?.warnArea;
      return _nativeHttpRows
          ? NativeJmaCatalogueHttp.allowRowFact(0, text?.length ?? 0)
          : text?.isNotEmpty == true;
    }).toList();
  }

  Iterable<QuakeMessage> _parseReports(List rows) sync* {
    for (final item in rows) {
      final map = item is Map;
      final accept = _nativeHttpRows ? NativeJmaCatalogueHttp.allowRowFact(1, map ? 1 : 0) : map;
      if (!accept) continue;
      final parsed = _parseP2PQuakeItem(Map<String, dynamic>.from(item as Map));
      if (parsed != null) yield parsed;
    }
  }

  /// 解析P2PQuake数据项
  ///
  /// 参考 kanameishi status.js jmaEqlist 处理逻辑
  QuakeMessage? _parseP2PQuakeItem(Map<String, dynamic> item) {
    try {
      final earthquake = item['earthquake'] as Map?;
      final issue = item['issue'] as Map?;
      if (earthquake == null) return null;

      final (eventId, parsedOrigin, reportTime) = _rowClocks(
        earthquake['time']?.toString() ?? '',
        issue?['time']?.toString() ?? '',
      );
      final originTime = parsedOrigin ?? _now();
      final String issueType = issue?['type']?.toString() ?? '';

      final hypocenter = earthquake['hypocenter'] as Map?;
      final String location = hypocenter?['name']?.toString() ?? '';
      final numbers = _nativeClocks ? NativeJmaCatalogueHttp.rowNumbers([
        hypocenter?['latitude'], hypocenter?['longitude'],
        hypocenter?['magnitude'], hypocenter?['depth'],
      ]) : [
        _parseNum(hypocenter?['latitude']), _parseNum(hypocenter?['longitude']),
        _parseNum(hypocenter?['magnitude']), _parseDepth(hypocenter?['depth']),
      ];
      final [latitude, longitude, magnitude, depth] = numbers;
      if (!_nativeHttpRows && (_isInvestigatingLocation(location) ||
          (latitude == 0.0 && longitude == 0.0))) {
        return null;
      }

      final scaleText = earthquake['maxScale']?.toString() ?? '';
      final maxScale = _nativeMap ? NativeJmaCatalogueHttp.reportScale(scaleText)
          : int.tryParse(scaleText) ?? 0;
      final String? jmaShindo =
          _nativeHttpRows
          ? NativeJmaCatalogueHttp.rowShindo(location, latitude, longitude, maxScale, issueType == 'Foreign')
          : _scaleToShindo(maxScale) ?? (issueType == 'Foreign' ? '不明' : null);
      if (jmaShindo == null) return null;

      final String title = _rowTitle(issueType, item, earthquake);
      final informationMap = _httpMap(item, earthquake, issue);

      return QuakeMessage(
        source: QuakeSourceType.wolfx,
        eventId: eventId,
        location: location,
        magnitude: magnitude,
        latitude: latitude,
        longitude: longitude,
        depth: depth,
        originTime: originTime,
        jmaShindo: jmaShindo,
        isHistory: true,
        isTest: false,
        reportTime: reportTime,
        infoTypeName: title,
        isInfoEvent: true,
        informationMap: informationMap,
      );
    } catch (e) {
      return null;
    }
  }

  /// 获取情报类型标题
  String _getIssueTitle(String type, [Map<String, dynamic>? item]) {
    if (type == 'Foreign') {
      final comments = item?['comments'];
      final commentText = comments is Map
          ? '${comments['freeFormComment'] ?? ''} ${comments['forecast'] ?? ''}'
          : '';
      final eq = item?['earthquake'];
      final eqComment = eq is Map ? '${eq['freeFormComment'] ?? ''}' : '';
      final fullText = '$commentText $eqComment';
      if (fullText.contains('大規模な噴火') ||
          (fullText.contains('噴火') &&
              (fullText.contains('火山') || fullText.contains('VAAC')))) {
        return '遠地噴火に関する情報';
      }
      return '遠地地震に関する情報';
    }
    switch (type) {
      case 'ScalePrompt':
        return '震度速報';
      case 'Destination':
        return '震源情報';
      case 'ScaleAndDestination':
        return '震度・震源情報';
      case 'DetailScale':
        return '各地の震度情報';
      case 'Foreign':
        return '遠地地震に関する情報';
      case 'Other':
        return 'その他の情報';
      default:
        return '地震情報';
    }
  }

  /// 解析数值
  double _parseNum(dynamic v) {
    if (v == null) return 0.0;
    if (v is num) return v.toDouble();
    final s = v.toString().trim();
    if (s.isEmpty) return 0.0;
    final firstChar = s[0].toUpperCase();
    if (firstChar == 'N' ||
        firstChar == 'S' ||
        firstChar == 'E' ||
        firstChar == 'W') {
      final val = double.tryParse(s.substring(1)) ?? 0.0;
      return (firstChar == 'S' || firstChar == 'W') ? -val : val;
    }
    return double.tryParse(s) ?? 0.0;
  }

  /// 解析深度
  double _parseDepth(dynamic v) {
    if (v == null) return 0.0;
    if (v is num) return v.toDouble();
    final s = v.toString().toLowerCase().trim();
    if (s == 'ごく浅い' || s == 'very shallow') return 0.0;
    if (s == '不明' || s == 'unknown') return -1.0;
    return double.tryParse(s.replaceAll('km', '').trim()) ?? 0.0;
  }

  /// 将仪器震度转换为JMA震度等级
  ///
  /// P2PQuake返回的maxScale是仪器震度×10
  /// 例如: 45 -> 震度5弱, 46 -> 震度5強
  String? _scaleToShindo(int maxScale) {
    if (maxScale <= 0) return null;
    final s = maxScale / 10.0;
    if (s < 0.5) return '0';
    if (s < 1.5) return '1';
    if (s < 2.5) return '2';
    if (s < 3.5) return '3';
    if (s < 4.5) return '4';
    if (s < 5.0) return '5-';
    if (s < 5.5) return '5+';
    if (s < 6.0) return '6-';
    if (s < 6.5) return '6+';
    return '7';
  }

  bool _isInvestigatingLocation(String location) {
    final s = location.trim().toLowerCase();
    if (s.isEmpty) return true;
    return s == '調査中' || s == '调查中' || s == '不明' || s == '不詳' || s == 'unknown';
  }
}
