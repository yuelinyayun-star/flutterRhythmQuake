import '../web_rust_weather_gate_stub.dart'
    if (dart.library.js_interop) '../web_rust_weather_gate_web.dart';

import 'dart:async';

import 'api_json_decoder.dart';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../../models/weather_alert_map_item.dart';
import 'native_weather_alert_detail.dart';
import 'native_weather_alert_detail_http.dart';
import 'native_weather_alert_owner.dart';
import 'web_source_proxy.dart';
import 'web_weather_alert_detail_owner_stub.dart'
    if (dart.library.js_interop) 'web_weather_alert_detail_owner_web.dart';

/// 全国气象灾害预警地图数据服务
///
/// 负责从中国天气网/CMA官方接口定时拉取全量突发气象灾害预警多边形与等级数据，
/// 并在后台线程完成高性能 GeoJSON 解析。
class ChinaWeatherAlertMapService {
  static final ChinaWeatherAlertMapService _instance =
      ChinaWeatherAlertMapService._internal();

  @visibleForTesting
  factory ChinaWeatherAlertMapService.forDetailTest({bool legacy = false}) =>
      ChinaWeatherAlertMapService._internal(false, legacy);

  @visibleForTesting
  final bool legacyDetailForTest;
  factory ChinaWeatherAlertMapService() => _instance;
  ChinaWeatherAlertMapService._internal([
    this._legacyMapForTest = false,
    this.legacyDetailForTest = false,
  ]);

  @visibleForTesting
  factory ChinaWeatherAlertMapService.forLegacyListTest() =>
      ChinaWeatherAlertMapService._internal(true);

  final bool _legacyMapForTest;

  static const String endpoint =
      'https://forecast.weather.com.cn/api/v1/traffic/alarm/alarmMap';

  /// 全局预警多边形数据通知器
  static final ValueNotifier<List<WeatherAlertMapItem>> alertItemsNotifier =
      ValueNotifier<List<WeatherAlertMapItem>>(<WeatherAlertMapItem>[]);

  /// 加载状态指示器
  static final ValueNotifier<bool> isLoadingNotifier = ValueNotifier<bool>(
    false,
  );

  /// 内存快照有效期（3 分钟）
  static const Duration snapshotTtl = Duration(minutes: 3);

  /// 全局静态内存快照（跨实例/热重载复用）
  static List<WeatherAlertMapItem>? _snapshotItems;
  static DateTime? _snapshotTime;

  Timer? _timer;
  bool _isRunning = false;
  DateTime? _lastFetchTime;
  Digest? _lastPayloadDigest;
  int _generation = 0;

  // Windows normal operation uses the single Rust list owner with the
  // original Dart HTTP transport. The flag remains for other supported
  // hosts and native-transport loopback auditing, not as a Windows fallback.
  static const _useRustOwner = bool.fromEnvironment(
    'RQ_NATIVE_WEATHER_ALERT_MAP',
  );
  NativeWeatherAlertOwner? _nativeOwner;
  http.Client? _nativeHostClientForTest;
  int _loopbackPort = 0;
  bool _nativeManualTestClock = false;
  bool get _selectNativeList =>
      !_legacyMapForTest &&
      (NativeWeatherAlertOwner.windowsDefault ||
          NativeWeatherAlertOwner.androidDefault ||
          (kIsWeb &&
              const bool.fromEnvironment(
                'RQ_WEB_WEATHER_ALERT_MAP_CANDIDATE',
                defaultValue: true,
              )) ||
          (!kIsWeb && _useRustOwner && NativeWeatherAlertOwner.supported));

  NativeWeatherAlertOwner? get _native {
    if (_nativeOwner != null) return _nativeOwner;
    if (!_selectNativeList) return null;
    final platformDefault =
        NativeWeatherAlertOwner.windowsDefault ||
        NativeWeatherAlertOwner.androidDefault;
    try {
      return _nativeOwner = _makeNative(
        client: _nativeHostClientForTest,
        useHostHttp: (kIsWeb || platformDefault) && _loopbackPort == 0,
        loopbackPort: _loopbackPort,
        manualClock: _nativeManualTestClock,
      );
    } catch (error) {
      throw StateError('Could not start Rust weather alert list owner: $error');
    }
  }

  @visibleForTesting
  bool get usesNativeListForTest => _nativeOwner != null;

  NativeWeatherAlertOwner _makeNative({
    http.Client? client,
    bool useHostHttp = false,
    bool manualClock = false,
    int loopbackPort = 0,
  }) => NativeWeatherAlertOwner(
    manualClock: manualClock,
    loopbackPort: loopbackPort,
    onLoading: (value) => isLoadingNotifier.value = value,
    onSnapshot: (value) => alertItemsNotifier.value = value,
    get: !useHostHttp && client == null
        ? null
        : () async {
            try {
              final response = await _listGet(client);
              return (response.statusCode, response.bodyBytes);
            } catch (error) {
              debugPrint('[ChinaWeatherAlertMapService] 拉取气象预警地图数据失败: $error');
              return null;
            }
          },
  );

  void _checkFreshTestService() {
    if (_nativeOwner != null ||
        _isRunning ||
        isLoadingNotifier.value ||
        _snapshotItems != null) {
      throw StateError('Use a fresh ChinaWeatherAlertMapService isolate');
    }
  }

  @visibleForTesting
  void useNativeOwnerForTest(http.Client client, {bool manualClock = true}) {
    _checkFreshTestService();
    if ((NativeWeatherAlertOwner.windowsDefault ||
            NativeWeatherAlertOwner.androidDefault) &&
        !_legacyMapForTest) {
      _nativeHostClientForTest = client;
      _nativeManualTestClock = manualClock;
    } else {
      _nativeOwner = _makeNative(client: client, manualClock: manualClock);
    }
  }

  @visibleForTesting
  void useNativeLoopbackForTest(
    int port, {
    bool manualClock = true,
    bool requireFlag = false,
  }) {
    _checkFreshTestService();
    if (port < 1 || port > 65535 || (requireFlag && !_useRustOwner)) {
      throw ArgumentError(
        'Native alarmMap loopback test configuration invalid',
      );
    }
    if (requireFlag) {
      _loopbackPort = port;
      _nativeManualTestClock = manualClock;
    } else {
      _nativeOwner = _makeNative(loopbackPort: port, manualClock: manualClock);
    }
  }

  @visibleForTesting
  void advanceNativeOwnerForTest(int elapsedMs, int wallMs) =>
      _native!.advanceForTest(elapsedMs, wallMs);

  @visibleForTesting
  void disposeNativeOwnerForTest() {
    _nativeOwner?.dispose();
    _nativeOwner = null;
    _nativeHostClientForTest = null;
    _loopbackPort = 0;
    _nativeManualTestClock = false;
  }

  bool get isRunning =>
      _nativeOwner?.running ?? (!_selectNativeList && _isRunning);
  DateTime? get lastFetchTime {
    final owner = _nativeOwner;
    if (owner != null) return owner.lastFetchTime;
    if (_selectNativeList) return null;
    return _lastFetchTime ?? _snapshotTime;
  }

  /// 检查快照是否在有效期内
  static bool get hasValidSnapshot {
    final owner = _instance._nativeOwner;
    if (owner != null) return owner.hasFreshSnapshot;
    if (_instance._selectNativeList) return false;
    return _legacyHasValidSnapshot;
  }

  static bool get _legacyHasValidSnapshot =>
      _snapshotItems != null &&
      _snapshotTime != null &&
      DateTime.now().difference(_snapshotTime!) < snapshotTtl;

  /// 启动定时拉取（默认每 2 分钟轮询一次）
  void start({Duration interval = const Duration(minutes: 2)}) {
    if (kIsWeb &&
        _selectNativeList &&
        !webRustWeatherAvailable('__rqWeatherAlertMapWasm'))
      return;
    if (_native case final owner?) {
      owner.start(interval);
      return;
    }
    if (_isRunning) return;
    _isRunning = true;

    // 若当前已有新鲜快照，直接瞬间恢复，避免热重载或重启时重复拉取
    if (_legacyHasValidSnapshot && _snapshotItems != null) {
      if (alertItemsNotifier.value.isEmpty) {
        alertItemsNotifier.value = _snapshotItems!;
      }
      _lastFetchTime = _snapshotTime;
      _timer?.cancel();
      _timer = Timer.periodic(interval, (_) => fetchNow());
      return;
    }

    fetchNow();
    _timer?.cancel();
    _timer = Timer.periodic(interval, (_) => fetchNow());
  }

  /// 停止定时轮询
  void stop() {
    if (_nativeOwner case final owner?) {
      owner.stop();
      return;
    }
    if (_selectNativeList || !_isRunning) return;
    _isRunning = false;
    _generation++;
    _timer?.cancel();
    _timer = null;
  }

  /// 触发一次网络拉取（若缓存有效且非强制刷新则直接复用）
  Future<void> fetchNow({bool force = false}) async {
    if (kIsWeb &&
        _selectNativeList &&
        !webRustWeatherAvailable('__rqWeatherAlertMapWasm'))
      return;
    if (_native case final owner?) {
      return owner.fetch(force);
    }
    if (isLoadingNotifier.value) return;

    if (!force && _legacyHasValidSnapshot && _snapshotItems != null) {
      if (alertItemsNotifier.value.isEmpty) {
        alertItemsNotifier.value = _snapshotItems!;
      }
      _lastFetchTime = _snapshotTime;
      return;
    }

    isLoadingNotifier.value = true;
    final generation = _generation;
    try {
      final resp = await _listGet().timeout(const Duration(seconds: 12));

      if (resp.statusCode == 200 && resp.bodyBytes.isNotEmpty) {
        if (generation != _generation) return;
        final digest = sha256.convert(resp.bodyBytes);
        if (digest == _lastPayloadDigest) {
          _snapshotTime = DateTime.now();
          _lastFetchTime = _snapshotTime;
          return;
        }
        final parsedItems = await compute(
          _parseAlertMapJsonBytes,
          resp.bodyBytes,
        );
        if (generation != _generation) return;
        _lastPayloadDigest = digest;
        _snapshotItems = parsedItems;
        _snapshotTime = DateTime.now();
        alertItemsNotifier.value = parsedItems;
        _lastFetchTime = _snapshotTime;
      }
    } catch (e) {
      debugPrint('[ChinaWeatherAlertMapService] 拉取气象预警地图数据失败: $e');
    } finally {
      isLoadingNotifier.value = false;
    }
  }

  static Future<http.Response> _listGet([http.Client? client]) {
    final uri = sourceUri(Uri.parse(endpoint));
    final headers = sourceHeaders({
      'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36',
      'Accept': 'application/json, text/plain, */*',
    });
    return client == null
        ? http.get(uri, headers: headers)
        : client.get(uri, headers: headers);
  }

  /// 顶级函数供 compute 在独立 Isolate 中异步解析
  static List<WeatherAlertMapItem> _parseAlertMapJsonBytes(List<int> rawBody) {
    try {
      final decoded = decodeApiJsonIngressBytes(rawBody, allowMalformed: true);
      if (decoded is! Map<String, dynamic>) return const [];
      final result = decoded['result'];
      if (result is! Map<String, dynamic>) return const [];
      final data = result['data'];
      if (data is! List) return const [];

      final items = <WeatherAlertMapItem>[];
      for (final rawItem in data) {
        if (rawItem is List) {
          final item = WeatherAlertMapItem.fromRawList(rawItem);
          if (item != null) {
            items.add(item);
          }
        }
      }
      return items;
    } catch (_) {
      return const [];
    }
  }

  final Map<String, WeatherAlertDetail> _detailCache = {};
  final Map<String, Future<WeatherAlertDetail?>> _detailRequests = {};
  static const int detailCacheLimit = 64;

  static const _useRustDetail = bool.fromEnvironment(
    'RQ_NATIVE_WEATHER_ALERT_DETAIL',
  );
  NativeWeatherAlertDetailOwner? _nativeDetail;
  WebWeatherAlertDetailOwner? _webDetail;
  static const _useRustDetailHttp = bool.fromEnvironment(
    'RQ_NATIVE_WEATHER_ALERT_DETAIL_HTTP_POLICY',
  );
  bool get _defaultRustDetailHttp =>
      !legacyDetailForTest &&
      (NativeWeatherAlertDetailHttpOwner.windowsDefault ||
          NativeWeatherAlertDetailHttpOwner.androidDefault ||
          (_useRustDetailHttp && NativeWeatherAlertDetailHttpOwner.supported));

  @visibleForTesting
  bool get usesNativeDetailHttpForTest => _nativeDetailHttp != null;

  NativeWeatherAlertDetailHttpOwner? _nativeDetailHttp;
  (int, int, bool)? _detailHttpFixture;

  NativeWeatherAlertDetailOwner _makeNativeDetail([http.Client? client]) =>
      NativeWeatherAlertDetailOwner((file) async {
        try {
          return await _getDetailResponse(file, client);
        } catch (error) {
          debugPrint('[ChinaWeatherAlertMapService] 拉取预警详情失败 ($file): $error');
          rethrow;
        }
      });

  @visibleForTesting
  void useNativeDetailForTest(http.Client client) {
    if (_nativeDetail != null ||
        _nativeDetailHttp != null ||
        _detailRequests.isNotEmpty) {
      throw StateError('Weather detail owner already has a request or route');
    }
    _nativeDetail = _makeNativeDetail(client);
  }

  @visibleForTesting
  void useNativeDetailHttpLoopbackForTest(
    int primary, {
    int secondary = 0,
    bool manualClock = false,
    bool requireFlag = false,
  }) {
    if (primary < 1 ||
        primary > 65535 ||
        secondary < 0 ||
        secondary > 65535 ||
        requireFlag && !_defaultRustDetailHttp ||
        _nativeDetail != null ||
        _nativeDetailHttp != null ||
        _detailRequests.isNotEmpty) {
      throw ArgumentError('Invalid weather detail loopback setup');
    }
    if (requireFlag || _defaultRustDetailHttp) {
      _detailHttpFixture = (primary, secondary, manualClock);
    } else {
      _nativeDetailHttp = NativeWeatherAlertDetailHttpOwner(
        primaryPort: primary,
        secondaryPort: secondary,
        manualClock: manualClock,
      );
    }
  }

  @visibleForTesting
  void advanceNativeDetailHttpForTest(int elapsed) =>
      _nativeDetailHttp!.advanceForTest(elapsed);

  @visibleForTesting
  void disposeNativeDetailForTest() {
    _webDetail?.dispose();
    _webDetail = null;
    _nativeDetail?.dispose();
    _nativeDetail = null;
    _nativeDetailHttp?.dispose();
    _nativeDetailHttp = null;
    _detailHttpFixture = null;
  }

  /// 拉取指定预警的官方详细信息（带内存缓存）
  Future<WeatherAlertDetail?> fetchAlertDetail(String fileId) async {
    if (fileId.isEmpty) return null;
    if (kIsWeb &&
        !legacyDetailForTest &&
        const bool.fromEnvironment(
          'RQ_WEB_WEATHER_ALERT_DETAIL_CANDIDATE',
          defaultValue: true,
        )) {
      if (!webRustWeatherAvailable('__rqWeatherAlertDetailWasm')) return null;
      _webDetail ??= WebWeatherAlertDetailOwner(
        (upstream) => http.get(sourceUri(upstream)),
      );
      return _webDetail!.fetch(fileId);
    }
    if (_defaultRustDetailHttp && _nativeDetail == null) {
      final (primary, secondary, manual) = _detailHttpFixture ?? (0, 0, false);
      try {
        _nativeDetailHttp ??= NativeWeatherAlertDetailHttpOwner(
          primaryPort: primary,
          secondaryPort: secondary,
          manualClock: manual,
        );
      } catch (error) {
        throw StateError('Could not start Rust weather detail owner: $error');
      }
    }
    if (_nativeDetailHttp case final httpOwner?) return httpOwner.fetch(fileId);
    if (!legacyDetailForTest &&
        _useRustDetail &&
        NativeWeatherAlertDetailOwner.supported) {
      _nativeDetail ??= _makeNativeDetail();
    }
    if (_nativeDetail case final owner?) return owner.fetch(fileId);
    final key = fileId.endsWith('.html') ? fileId : '$fileId.html';
    final cached = _detailCache.remove(key);
    if (cached != null) {
      _detailCache[key] = cached;
      return cached;
    }
    final pending = _detailRequests[key];
    if (pending != null) return pending;
    final request = _fetchAlertDetail(key);
    _detailRequests[key] = request;
    try {
      return await request;
    } finally {
      _detailRequests.remove(key);
    }
  }

  Future<http.Response> _getDetailResponse(
    String fileId, [
    http.Client? client,
  ]) {
    final cleanFile = fileId.endsWith('.html') ? fileId : '$fileId.html';
    final uri = sourceUri(
      Uri.parse(
        'https://product.weather.com.cn/alarm/webdata/$cleanFile?_=${DateTime.now().millisecondsSinceEpoch}',
      ),
    );
    final headers = sourceHeaders({
      'Referer': 'http://www.weather.com.cn/alarm/',
      'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36',
    });
    return (client == null
            ? http.get(uri, headers: headers)
            : client.get(uri, headers: headers))
        .timeout(const Duration(seconds: 8));
  }

  Future<WeatherAlertDetail?> _fetchAlertDetail(String fileId) async {
    try {
      final resp = await _getDetailResponse(fileId);

      if (resp.statusCode == 200 && resp.bodyBytes.isNotEmpty) {
        final detail = WeatherAlertDetail.fromRawJsBytes(
          resp.bodyBytes,
          fileId,
        );
        if (detail != null) {
          _detailCache[fileId] = detail;
          while (_detailCache.length > detailCacheLimit) {
            _detailCache.remove(_detailCache.keys.first);
          }
          return detail;
        }
      }
    } catch (e) {
      debugPrint('[ChinaWeatherAlertMapService] 拉取预警详情失败 ($fileId): $e');
    }
    return null;
  }
}
