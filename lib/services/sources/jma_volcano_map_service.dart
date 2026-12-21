import 'weather_native_abi_guard.dart';
import '../web_rust_weather_gate_stub.dart'
    if (dart.library.js_interop) '../web_rust_weather_gate_web.dart';
import 'native_jma_volcano_map_http_stub.dart'
    if (dart.library.io) 'native_jma_volcano_map_http_io.dart'
    as nativeHttp;
import 'hosted_aux_parse.dart';

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../../models/jma_volcano_site.dart';
import 'web_volcano_map_owner_stub.dart'
    if (dart.library.js_interop) 'web_volcano_map_owner_web.dart';

class JmaVolcanoMapService extends ChangeNotifier {
  static final JmaVolcanoMapService _instance =
      JmaVolcanoMapService._internal();
  factory JmaVolcanoMapService() => _instance;
  JmaVolcanoMapService._internal({JsonFetcher? jsonFetcher})
    : _jsonFetcher = jsonFetcher;

  @visibleForTesting
  JmaVolcanoMapService.forTesting(JsonFetcher jsonFetcher)
    : _jsonFetcher = jsonFetcher;

  static const String _volcanoListUrl =
      'https://www.jma.go.jp/bosai/volcano/const/volcano_list.json';
  static const String _warningUrl =
      'https://www.jma.go.jp/bosai/volcano/data/warning.json';
  static const String _eruptionUrl =
      'https://www.jma.go.jp/bosai/volcano/data/eruption.json';
  static const String _infoUrl =
      'https://www.jma.go.jp/bosai/volcano/data/info.json';

  static const Map<String, String> _headers = {
    'Referer': 'https://www.jma.go.jp/',
    'User-Agent':
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36',
  };

  Timer? _timer;
  WebVolcanoMapOwner? _web;
  bool get _useWebOwner =>
      kIsWeb &&
      _jsonFetcher == null &&
      const bool.fromEnvironment(
        'RQ_WEB_JMA_VOLCANO_MAP_CANDIDATE',
        defaultValue: true,
      );
  WebVolcanoMapOwner _webOwner() => _web ??= WebVolcanoMapOwner(
    get: (uri, headers, timeout) =>
        http.get(uri, headers: headers).timeout(timeout),
    retained: () => sites,
    publish: acceptSitesSnapshot,
  );
  Timer? _retryTimer;
  Future<void>? _fetchInFlight;
  final JsonFetcher? _jsonFetcher;
  final List<JmaVolcanoSite> _sites = [];
  bool _started = false;
  int _listFetchFailureCount = 0;
  dynamic _lastWarningRaw;
  dynamic _lastEruptionRaw;
  dynamic _lastInfoRaw;

  void Function(List<JmaVolcanoSite>)? onSitesUpdated;

  List<JmaVolcanoSite> get sites => List.unmodifiable(_sites);

  JmaVolcanoSite? siteForCode(String code) {
    final key = code.trim();
    if (key.isEmpty) return null;
    for (final site in _sites) {
      if (site.code == key) return site;
    }
    return null;
  }

  /// Shares HTTP results and Android foreground-service snapshots with the UI.
  void acceptSitesSnapshot(List<JmaVolcanoSite> sites) {
    final snapshot = List<JmaVolcanoSite>.of(sites);
    _sites
      ..clear()
      ..addAll(snapshot);
    onSitesUpdated?.call(this.sites);
    notifyListeners();
  }

  @override
  void dispose() {
    _web?.dispose();
    _web = null;
    stop();
    super.dispose();
  }

  void start({Duration interval = const Duration(minutes: 10)}) {
    if (_useWebOwner) {
      if (!webRustWeatherAvailable('__rqVolcanoWebOwnerWasm')) return;
      _webOwner().start(interval);
      return;
    }
    if (_started) return;
    _started = true;
    _listFetchFailureCount = 0;
    _timer?.cancel();
    _timer = Timer.periodic(interval, (_) => fetchNow());
    unawaited(fetchNow());
  }

  void stop() {
    if (_useWebOwner) {
      _web?.stop();
      return;
    }
    _timer?.cancel();
    _timer = null;
    _retryTimer?.cancel();
    _retryTimer = null;
    _started = false;
  }

  Future<void> fetchNow() async {
    if (_useWebOwner) {
      if (!webRustWeatherAvailable('__rqVolcanoWebOwnerWasm')) return;
      return _webOwner().fetch();
    }
    if (nativeHttp.selected &&
        _jsonFetcher == null &&
        !weatherNativeAbiReady('JMA VolcanoMap HTTP', nativeHttp.requireAbi)) {
      return;
    }
    final inFlight = _fetchInFlight;
    if (inFlight != null) return inFlight;
    final request = _fetchNow();
    _fetchInFlight = request;
    unawaited(
      request.then<void>(
        (_) {
          if (identical(_fetchInFlight, request)) {
            _fetchInFlight = null;
          }
        },
        onError: (Object _, StackTrace _) {
          if (identical(_fetchInFlight, request)) {
            _fetchInFlight = null;
          }
        },
      ),
    );
    return request;
  }

  Future<void> _fetchNow() async {
    dynamic listRaw;
    try {
      listRaw = await _getJson(_volcanoListUrl, 0);
    } catch (e) {
      debugPrint('JMA Volcano map list fetch error: $e');
      _scheduleListRetry();
      return;
    }

    if (listRaw is! List) {
      debugPrint('JMA Volcano map: volcano_list is not a list');
      _scheduleListRetry();
      return;
    }

    _listFetchFailureCount = 0;
    _retryTimer?.cancel();
    _retryTimer = null;

    try {
      final stateResponses = await Future.wait([
        _getOptionalJson(_warningUrl, 'warning', 1),
        _getOptionalJson(_eruptionUrl, 'eruption', 2),
        _getOptionalJson(_infoUrl, 'info', 3),
      ]);
      final warningRaw = stateResponses[0] ?? _lastWarningRaw;
      final eruptionRaw = stateResponses[1] ?? _lastEruptionRaw;
      final infoRaw = stateResponses[2] ?? _lastInfoRaw;
      if (stateResponses[0] != null) _lastWarningRaw = stateResponses[0];
      if (stateResponses[1] != null) _lastEruptionRaw = stateResponses[1];
      if (stateResponses[2] != null) _lastInfoRaw = stateResponses[2];

      final sites = await HostedAuxParse.run('volcanoSites', (
        listRaw,
        warningRaw,
        eruptionRaw,
        infoRaw,
        stateResponses[0] == null ? List<JmaVolcanoSite>.of(_sites) : null,
      ), _parseSites);
      acceptSitesSnapshot(sites);
      debugPrint('JMA Volcano map: ${_sites.length} sites updated');
    } catch (e) {
      debugPrint('JMA Volcano map update error: $e');
    }
  }

  static List<JmaVolcanoSite> _parseSites(
    (List, dynamic, dynamic, dynamic, List<JmaVolcanoSite>?) input,
  ) {
    final (listRaw, warningRaw, eruptionRaw, infoRaw, retained) = input;
    final warningList = warningRaw is List
        ? warningRaw.whereType<Map>().map(_mapOf).toList()
        : const <Map<String, dynamic>>[];
    final eruptionList = eruptionRaw is List
        ? eruptionRaw.whereType<Map>().map(_mapOf).toList()
        : const <Map<String, dynamic>>[];
    final infoList = infoRaw is List
        ? infoRaw.whereType<Map>().map(_mapOf).toList()
        : const <Map<String, dynamic>>[];

    final warningByEventId = <String, _WarningState>{};
    for (final warning in warningList) {
      final state = _parseWarningState(warning);
      if (state == null) continue;
      warningByEventId[state.code] = state;
    }
    if (retained != null) {
      // A hosted snapshot may be newer than this isolate's last HTTP cache.
      for (final site in retained) {
        warningByEventId[site.code] = _WarningState(
          code: site.code,
          level: site.alertLevel,
          kindCode: site.warningKindCode,
          kindName: site.warningKindName,
          alarm: site.warningAlarm,
          reportTime: site.warningReportTime,
        );
      }
    }

    final infoByEventId = <String, Map<String, dynamic>>{};
    for (final info in infoList) {
      final eventId = '${info['eventId'] ?? ''}'.trim();
      if (eventId.isEmpty) continue;
      final current = infoByEventId[eventId];
      if (current == null) {
        infoByEventId[eventId] = info;
        continue;
      }
      final currentTime = _parseDate(current['reportDatetime']);
      final nextTime = _parseDate(info['reportDatetime']);
      if (nextTime != null &&
          (currentTime == null || nextTime.isAfter(currentTime))) {
        infoByEventId[eventId] = info;
      }
    }

    final eruptionByEventId = <String, Map<String, dynamic>>{};
    for (final eruption in eruptionList) {
      final eventId = '${eruption['eventId'] ?? ''}'.trim();
      if (eventId.isEmpty) continue;
      final current = eruptionByEventId[eventId];
      if (current == null) {
        eruptionByEventId[eventId] = eruption;
        continue;
      }
      final currentTime = _parseDate(current['reportDatetime']);
      final nextTime = _parseDate(eruption['reportDatetime']);
      if (nextTime != null &&
          (currentTime == null || nextTime.isAfter(currentTime))) {
        eruptionByEventId[eventId] = eruption;
      }
    }

    final sites = <JmaVolcanoSite>[];
    for (final raw in listRaw.whereType<Map>()) {
      final site = _buildSite(
        _mapOf(raw),
        warningByEventId,
        infoByEventId,
        eruptionByEventId,
      );
      if (site != null) sites.add(site);
    }

    sites.sort((a, b) {
      final levelCompare = b.alertLevel.compareTo(a.alertLevel);
      if (levelCompare != 0) return levelCompare;
      final aTime = a.latestReportTime;
      final bTime = b.latestReportTime;
      if (aTime != null && bTime != null) {
        final timeCompare = bTime.compareTo(aTime);
        if (timeCompare != 0) return timeCompare;
      } else if (aTime != null) {
        return -1;
      } else if (bTime != null) {
        return 1;
      }
      return a.code.compareTo(b.code);
    });

    return sites;
  }

  Future<dynamic> _getOptionalJson(String url, String name, int index) async {
    try {
      return await _getJson(url, index);
    } catch (e) {
      debugPrint('JMA Volcano map $name fetch error: $e');
      return null;
    }
  }

  void _scheduleListRetry() {
    if (!_started || _retryTimer?.isActive == true) return;
    _listFetchFailureCount = (_listFetchFailureCount + 1).clamp(1, 5);
    const retryDelays = <Duration>[
      Duration(seconds: 5),
      Duration(seconds: 15),
      Duration(seconds: 30),
      Duration(minutes: 1),
      Duration(minutes: 2),
    ];
    final delay = retryDelays[_listFetchFailureCount - 1];
    _retryTimer = Timer(delay, () {
      _retryTimer = null;
      unawaited(fetchNow());
    });
  }

  Future<dynamic> _getJson(String url, int index) async {
    final jsonFetcher = _jsonFetcher;
    if (jsonFetcher != null) return jsonFetcher(url);
    final plan = nativeHttp.selected ? nativeHttp.request(index) : null;
    final requestUrl = plan == null ? url : plan[0] as String;
    final resp = await http
        .get(
          Uri.parse(requestUrl),
          headers: plan == null
              ? _headers
              : Map<String, String>.from(plan[2] as Map),
        )
        .timeout(Duration(seconds: plan == null ? 20 : plan[1] as int));
    if (nativeHttp.selected
        ? !nativeHttp.statusOk(resp.statusCode)
        : resp.statusCode != 200) {
      throw Exception('HTTP ${resp.statusCode} for $url');
    }
    return hostedAuxJson('volcano', resp.bodyBytes, lenient: true);
  }

  static Map<String, dynamic> _mapOf(Map raw) => Map<String, dynamic>.from(raw);

  static JmaVolcanoSite? _buildSite(
    Map<String, dynamic> raw,
    Map<String, _WarningState> warningByEventId,
    Map<String, Map<String, dynamic>> infoByEventId,
    Map<String, Map<String, dynamic>> eruptionByEventId,
  ) {
    final code = '${raw['code'] ?? ''}'.trim();
    if (code.isEmpty) return null;

    final latlon = raw['latlon'];
    if (latlon is! List || latlon.length < 2) return null;
    final latitude = double.tryParse('${latlon[0]}');
    final longitude = double.tryParse('${latlon[1]}');
    if (latitude == null ||
        longitude == null ||
        !latitude.isFinite ||
        !longitude.isFinite) {
      return null;
    }

    final warning = warningByEventId[code];
    final info = infoByEventId[code];
    final eruption = eruptionByEventId[code];
    final warningReportTime = warning?.reportTime;
    final infoReportTime = _parseDate(info?['reportDatetime']);
    final eruptionReportTime = _parseDate(eruption?['reportDatetime']);

    final infoHeadTitle = info == null ? null : '${info['headTitle'] ?? ''}';
    return JmaVolcanoSite(
      code: code,
      nameJp: '${raw['name_jp'] ?? ''}',
      nameEn: '${raw['name_en'] ?? ''}',
      latitude: latitude,
      longitude: longitude,
      levelOperation: raw['levelOperation'] == true,
      alertLevel: warning?.level ?? 0,
      hasWarning: warning != null,
      hasRecentInfo: info != null && info['within120'] == true,
      hasRecentEruption: eruption != null,
      warningKindCode: warning?.kindCode,
      warningKindName: warning?.kindName,
      warningAlarm: warning?.alarm,
      warningReportTime: warningReportTime,
      infoHeadTitle: infoHeadTitle,
      infoReportTime: infoReportTime,
      eruptionReportTime: eruptionReportTime,
      hasProvisionalInfo: _isProvisionalInfoTitle(infoHeadTitle),
    );
  }

  static _WarningState? _parseWarningState(Map<String, dynamic> raw) {
    final eventId = '${raw['eventId'] ?? ''}'.trim();
    if (eventId.isEmpty) return null;
    final reportTime = _parseDate(raw['reportDatetime']);

    String? volcanoCode;
    String? kindCode;
    String? kindName;
    String? alarm;

    final infos = raw['volcanoInfos'];
    if (infos is List) {
      for (final infoRaw in infos.whereType<Map>()) {
        final items = infoRaw['items'];
        if (items is! List || items.isEmpty) continue;
        final firstItem = items.first;
        if (firstItem is! Map) continue;
        final item = _mapOf(firstItem);
        final areas = item['areas'];
        if (areas is! List || areas.isEmpty || areas.first is! Map) continue;
        final firstArea = _mapOf(areas.first as Map);
        final areaCode = '${firstArea['code'] ?? ''}'.trim();
        if (areaCode == eventId && volcanoCode == null) {
          volcanoCode = areaCode;
          kindCode = '${item['code'] ?? ''}'.trim();
          kindName = '${item['name'] ?? ''}'.trim();
          continue;
        }
        alarm ??= '${item['name'] ?? ''}'.trim();
      }
    }

    if (volcanoCode == null) return null;
    return _WarningState(
      code: volcanoCode,
      level: _alertLevelFromKindCode(kindCode),
      kindCode: kindCode,
      kindName: kindName,
      alarm: alarm,
      reportTime: reportTime,
    );
  }

  static bool _isProvisionalInfoTitle(String? title) {
    final text = title?.trim() ?? '';
    if (text.isEmpty) return false;
    return text.contains('臨時') || text.contains('临时');
  }

  static int _alertLevelFromKindCode(String? code) {
    switch (code) {
      case '15':
      case '25':
        return 5;
      case '14':
        return 4;
      case '13':
      case '23':
      case '36':
        return 3;
      case '12':
      case '22':
        return 2;
      case '11':
      case '21':
      case '35':
        return 1;
      default:
        return 0;
    }
  }

  static DateTime? _parseDate(dynamic raw) {
    if (raw == null) return null;
    final text = '$raw'.trim();
    if (text.isEmpty) return null;
    return DateTime.tryParse(text);
  }
}

typedef JsonFetcher = Future<dynamic> Function(String url);

class _WarningState {
  final String code;
  final int level;
  final String? kindCode;
  final String? kindName;
  final String? alarm;
  final DateTime? reportTime;

  const _WarningState({
    required this.code,
    required this.level,
    required this.kindCode,
    required this.kindName,
    required this.alarm,
    required this.reportTime,
  });
}
