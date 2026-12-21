import 'dart:async';
import '../hosted_catalogue_trace.dart';
import '../epicenter_region_service.dart';
import 'api_json_decoder.dart';
import 'native_usgs_poll.dart';
import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:http/http.dart' as http;
import '../../models/quake_message.dart';
import '../../utils/fe_regions.dart';
import '../../core/intensity_calculator.dart';

/// USGS地震列表服务
///
/// 该类提供美国地质调查局(USGS)地震数据获取功能。
/// 通过HTTP轮询获取全球地震列表。
///
/// 主要功能：
/// - 定时轮询USGS GeoJSON API
/// - 解析地震数据
/// - 计算中国地震烈度(CSIS)
/// - 转换地名显示
/// - epoch 时间保留为绝对时间，并按设备时区显示
///
/// 数据源：
/// - USGS 2.5级以上一周内地震
/// - URL: https://earthquake.usgs.gov/earthquakes/feed/v1.0/summary/2.5_week.geojson
class UsgsEqlistService {
  static final UsgsEqlistService _instance = UsgsEqlistService._internal();
  factory UsgsEqlistService() => _instance;
  UsgsEqlistService._internal([
    this._client,
    this._legacyPollForTest = false,
    this._legacyMetadataForTest = false,
    this._legacyNumbersForTest = false,
    this._legacyDisplayForTest = false,
    this._legacyScheduleForTest = false,
  ]);

  /// Independent instance per hosted configuration (including in-flight HTTP).
  UsgsEqlistService.hosted() : this._internal();

  @visibleForTesting
  UsgsEqlistService.detached({
    required http.Client client,
    bool legacyPollForTest = false,
    bool legacyMetadataForTest = false,
    bool legacyNumbersForTest = false,
    bool legacyDisplayForTest = false,
    bool legacyScheduleForTest = false,
  }) : this._internal(
    client, legacyPollForTest, legacyMetadataForTest, legacyNumbersForTest,
    legacyDisplayForTest, legacyScheduleForTest,
  );

  final http.Client? _client;
  final bool _legacyPollForTest;
  final bool _legacyMetadataForTest;
  final bool _legacyNumbersForTest;
  final bool _legacyDisplayForTest;
  final bool _legacyScheduleForTest;
  bool get _rustPolicy => NativeUsgsPoll.windowsDefault || NativeUsgsPoll.webDefault;
  String? _webCatalogueError;

  String? get webCatalogueError => _webCatalogueError;

  bool get _nativeSchedule =>
      _rustPolicy && !_legacyScheduleForTest;
  bool get _nativeDisplay =>
      _rustPolicy && !_legacyDisplayForTest;
  bool get _nativeNumbers =>
      _rustPolicy && !_legacyNumbersForTest;
  bool get _nativeMetadata =>
      _rustPolicy && !_legacyMetadataForTest;
  bool get _nativePoll => _rustPolicy && !_legacyPollForTest;

  /// USGS GeoJSON API地址
  ///
  /// 获取最近一周2.5级以上的地震
  static const String _url =
      'https://earthquake.usgs.gov/earthquakes/feed/v1.0/summary/2.5_week.geojson';

  /// 定时器
  Timer? _timer;

  // Only the latest admitted request may publish, including error callbacks.
  int _pollRevision = 0;

  /// 最新地震列表
  List<QuakeMessage> _latestList = const [];

  /// 获取最新列表（只读）
  List<QuakeMessage> get latestList => _latestList;

  /// 列表更新回调
  void Function(List<QuakeMessage>)? onListUpdated;

  /// 最新官方事件更新回调，字段格式与统一事件适配器的 USGS 输入一致。
  void Function(Map<String, dynamic>)? onCurrentUpdated;

  /// HTTP 轮询状态回调
  void Function(bool connected)? onStatusChanged;

  /// 启动轮询
  ///
  /// [interval] 轮询间隔，默认30秒（信息事件列表，无需 10s）
  void start({Duration? interval}) {
    if (NativeUsgsPoll.webDefault &&
        (_nativePoll || _nativeMetadata || _nativeNumbers ||
            _nativeDisplay || _nativeSchedule)) {
      try {
        NativeUsgsPoll.requireAbi();
        _webCatalogueError = null;
      } on StateError catch (error) {
        stop();
        if (_webCatalogueError != error.message) {
          _webCatalogueError = error.message;
          debugPrint(_webCatalogueError);
        }
        onStatusChanged?.call(false);
        return;
      }
    }
    if (_nativePoll) NativeUsgsPoll.requireAbi();
    if (_nativeMetadata) NativeUsgsFeatureMetadata.requireAbi();
    if (_nativeNumbers) NativeUsgsFeatureNumbers.requireAbi();
    if (_nativeDisplay) NativeUsgsFeatureDisplay.requireAbi();
    if (_nativeSchedule) NativeUsgsSchedule.requireAbi();
    final (period, timeout, immediate) = _nativeSchedule
        ? NativeUsgsSchedule.plan(interval)
        : (interval ?? const Duration(seconds: 30), const Duration(seconds: 15), true);
    _timer?.cancel();
    _pollRevision++;
    if (immediate) unawaited(_fetch(timeout));
    _timer = Timer.periodic(period, (_) => unawaited(_fetch(timeout)));
  }

  /// 停止轮询
  void stop() {
    _pollRevision++;
    _timer?.cancel();
    _timer = null;
  }

  /// 获取地震数据
  Future<void> _fetch(Duration timeout) async {
    final revision = ++_pollRevision;
    try {
      final uri = Uri.parse(_url);
      final resp = await (_client?.get(uri) ?? http.get(uri))
          .timeout(timeout);
      if (revision != _pollRevision) return;
      final accepted = _nativePoll
          ? NativeUsgsPoll.acceptHttp(resp.statusCode)
          : resp.statusCode == 200;
      if (!accepted) {
        onStatusChanged?.call(false);
        return;
      }

      final data = measureCatalogueParse(
        'usgs.decode',
        () => decodeApiJsonResponse(resp),
      );
      final List features;
      final int currentIndex;
      if (_nativePoll) {
        final shape = data is Map ? data['features'] : null;
        final plan = NativeUsgsPoll.plan(
          resp.statusCode,
          data is Map,
          shape == null ? 0 : shape is List ? 1 : 2,
          shape is List ? shape.length : 0,
        );
        if (plan < 0) {
          throw const FormatException('Invalid official USGS features envelope');
        }
        if (plan == 0) {
          onStatusChanged?.call(true);
          return;
        }
        features = shape as List;
        currentIndex = plan - 1;
      } else {
        final legacyFeatures = data['features'] as List?;
        if (legacyFeatures == null || legacyFeatures.isEmpty) {
          onStatusChanged?.call(true);
          return;
        }
        features = legacyFeatures;
        currentIndex = 0;
      }
      final currentPayload = normalizeFeatureForUnifiedUi(features[currentIndex]);

      // Build privately so a malformed row cannot corrupt the previous snapshot.
      final next = <QuakeMessage>[];
      measureCatalogueParse('usgs.models', () {
        for (final f in features) {
          final props = f['properties'];
          if (props == null) continue;
          final geom = f['geometry'];
          if (geom == null) continue;

          final coords = geom['coordinates'] as List?;
          if (coords == null || coords.length < 3) continue;

          final (mag, lon, lat, dep) = _numbers(props['mag'], coords, history: true);
          final magnitude = mag!;
          final longitude = lon!;
          final latitude = lat!;
          final depth = dep!;
          final place = props['place']?.toString();

          final metadata = _nativeMetadata
              ? _metadata(f['id'], props, history: true)
              : null;
          if (metadata?['invalidHistoryTime'] == true) {
            throw const FormatException('Invalid official USGS history time type');
          }
          final int timeMs = metadata != null
              ? metadata['origin'] as int
              : props['time'] ?? 0;
          final DateTime originTimeUtc = DateTime.fromMillisecondsSinceEpoch(
            timeMs,
            isUtc: true,
          );
          final DateTime originTime = originTimeUtc.toLocal();

          final String eventId = metadata != null
              ? _metadataId(metadata)!
              : f['id']?.toString() ??
                  props['code']?.toString() ??
                  'usgs_$timeMs';

          final (location, maxIntensity) =
              _display(latitude, longitude, magnitude, depth, place);

          final reviewed = metadata != null
              ? metadata['reviewed'] == true
              : props['status']?.toString().toLowerCase() == 'reviewed';
          final reviewType = reviewed ? '正式测定' : '自动测定';

          next.add(
            QuakeMessage(
              source: QuakeSourceType.usgs,
              eventId: eventId,
              location: location,
              magnitude: magnitude,
              latitude: latitude,
              longitude: longitude,
              depth: depth,
              originTime: originTime,
              timeZone: _systemTimeZoneHours,
              isHistory: true,
              maxIntensity: maxIntensity,
              reviewType: reviewType,
              isInfoEvent: true,
              usgsDetailUrl: props['detail']?.toString(),
              usgsProductTypes: props['types']?.toString(),
              usgsUpdated: metadata != null
                  ? metadata['updated'] as int?
                  : int.tryParse(props['updated']?.toString() ?? ''),
            ),
          );
        }
      });
      onStatusChanged?.call(true);
      if (revision != _pollRevision) return;
      _latestList = List.unmodifiable(next);
      if (currentPayload != null) onCurrentUpdated?.call(currentPayload);
      if (revision != _pollRevision) return;
      // 当前事件会同步进入统一列表桶；随后用官方完整列表覆盖，避免重复条目。
      onListUpdated?.call(_latestList);
    } catch (_) {
      if (revision != _pollRevision) return;
      onStatusChanged?.call(false);
    }
  }

  /// 将 USGS GeoJSON feature 规范成统一 UI 已使用的 USGS 字段。
  ///
  /// 当前事件 ID 优先使用 `properties.code`，与 FAN 的 USGS `id` 对齐。
  Map<String, dynamic>? normalizeFeatureForUnifiedUi(Object? feature) {
    if (feature is! Map) return null;
    final featureMap = Map<String, dynamic>.from(feature);
    final propsRaw = featureMap['properties'];
    final geometryRaw = featureMap['geometry'];
    if (propsRaw is! Map || geometryRaw is! Map) return null;

    final props = Map<String, dynamic>.from(propsRaw);
    final geometry = Map<String, dynamic>.from(geometryRaw);
    final coords = geometry['coordinates'];
    if (coords is! List || coords.length < 3) return null;

    final (magnitude, longitude, latitude, depth) =
        _numbers(props['mag'], coords, history: false);
    // USGS supplies epoch milliseconds. Keep them as ISO UTC instants; the
    // direct-source adapter converts them to the device timezone.
    final metadata = _nativeMetadata
        ? _metadata(featureMap['id'], props, history: false)
        : null;
    final originTime = metadata != null
        ? _materializeIso(metadata['origin'] as int?)
        : _formatEpochAsIso(props['time']);
    final updateTime = metadata != null
        ? _materializeIso(metadata['updated'] as int?)
        : _formatEpochAsIso(props['updated']);
    if (magnitude == null ||
        longitude == null ||
        latitude == null ||
        depth == null ||
        originTime == null ||
        updateTime == null) {
      return null;
    }

    final String? eventId;
    if (metadata != null) {
      eventId = _metadataId(metadata);
    } else {
      final code = props['code']?.toString().trim() ?? '';
      final featureId = featureMap['id']?.toString().trim() ?? '';
      eventId = code.isNotEmpty ? code : featureId;
    }
    if (eventId == null || eventId.isEmpty) return null;

    final (location, maxIntensity) =
        _display(latitude, longitude, magnitude, depth, props['place']?.toString());
    final reviewed = metadata != null
        ? metadata['reviewed'] == true
        : props['status']?.toString().toLowerCase() == 'reviewed';
    return {
      'eventId': eventId,
      'reviewType': reviewed ? 'reviewed' : 'automatic',
      'location': location,
      'latitude': latitude,
      'longitude': longitude,
      'depth': depth,
      'originTime': originTime,
      'shockTime': originTime,
      'updateTime': updateTime,
      'magnitude': magnitude,
      'maxIntensity': maxIntensity,
    };
  }

  (String, int) _display(
    double latitude,
    double longitude,
    double magnitude,
    double depth,
    String? place,
  ) {
    if (!_nativeDisplay) {
      final translated = getFEName(latitude, longitude);
      return (
        translated.isNotEmpty ? translated : place ?? 'Unknown',
        IntensityCalculator.calcCsisLevel(magnitude, depth, 0),
      );
    }
    final regions = EpicenterRegionService.instance;
    final valid = NativeUsgsFeatureDisplay.needsRegions(latitude, longitude);
    if (valid && !regions.isLoaded) unawaited(regions.load());
    final detailReady = regions.nativeLookupReady;
    return NativeUsgsFeatureDisplay.project(
      latitude, longitude, magnitude, depth,
      place: place,
      nativeDetailReady: detailReady,
      customDetail: valid && !detailReady ? regions.lookup(latitude, longitude) : null,
    );
  }

  (double?, double?, double?, double?) _numbers(
    Object? magnitude,
    List coords, {
    required bool history,
  }) {
    if (_nativeNumbers) {
      return NativeUsgsFeatureNumbers.project({
        'history': history,
        'magnitude': magnitude?.toString().codeUnits,
        'longitude': coords[0]?.toString().codeUnits,
        'latitude': coords[1]?.toString().codeUnits,
        'depth': coords[2]?.toString().codeUnits,
      });
    }
    double? parse(Object? raw) =>
        double.tryParse(raw?.toString() ?? '') ?? (history ? 0.0 : null);
    return (parse(magnitude), parse(coords[0]), parse(coords[1]), parse(coords[2]));
  }

  Map<String, dynamic> _metadata(Object? id, Map props, {required bool history}) {
    List<int>? units(Object? field) => field?.toString().codeUnits;
    final time = props['time'];
    return NativeUsgsFeatureMetadata.project({
      'history': history,
      'id': units(id),
      'code': units(props['code']),
      'status': units(props['status']),
      'time': units(time),
      'timeType': time == null ? 'missing' : time is int ? 'int' : 'other',
      'updated': units(props['updated']),
    });
  }

  String? _metadataId(Map<String, dynamic> metadata) {
    final units = metadata['id'] as List?;
    return units == null ? null : String.fromCharCodes(units.cast<int>());
  }

  String? _materializeIso(int? milliseconds) => milliseconds == null
      ? null
      : DateTime.fromMillisecondsSinceEpoch(
          milliseconds,
          isUtc: true,
        ).toIso8601String();

  String? _formatEpochAsIso(Object? value) {
    final milliseconds = value is int
        ? value
        : int.tryParse(value?.toString() ?? '');
    if (milliseconds == null || milliseconds <= 0) return null;
    return DateTime.fromMillisecondsSinceEpoch(
      milliseconds,
      isUtc: true,
    ).toIso8601String();
  }

  int get _systemTimeZoneHours => DateTime.now().timeZoneOffset.inMinutes ~/ 60;
}
