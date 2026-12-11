import 'hosted_cmt_http.dart';
import 'hosted_aux_parse.dart';
import 'dart:async';
import 'api_json_decoder.dart';
import 'package:http/http.dart' as http;
import '../../utils/fe_regions.dart';

/// USGS 矩心矩张量解（CMT）服务
///
/// 数据来源：USGS FDSN API 的 moment-tensor 产品
/// （https://earthquake.usgs.gov/fdsnws/event/1/query）
///
/// 获取方式（两步）：
/// 1. FDSN query + producttype=moment-tensor 获取含 CMT 的事件列表
/// 2. 对每个事件用 eventid=xxx 获取详情，提取 products.moment-tensor
///
/// FDSN query 返回的 GeoJSON 不含 products 对象，只有 types 字段标识
/// 事件有哪些产品。必须逐事件获取详情才能拿到 CMT 字段。
///
/// 轮询周期 5 分钟（CMT 非速报，与 CENC CMT 一致）。每次轮询产出
/// `List<Map<String, dynamic>>`，由 [QuakeProvider] 调用
/// [QuakeEventAdapter.convert]（source='usgsCmt'）转为 [UnifiedQuakeData]。
///
/// 字段映射参见 [quake_event_adapter.dart] 的 `_usgsCmt` 方法。
class UsgsCmtService {
  static final UsgsCmtService _instance = UsgsCmtService._internal();
  factory UsgsCmtService() => _instance;
  UsgsCmtService._internal();

  /// FDSN query：获取含 moment-tensor 产品的近期事件
  static const String _queryUrl =
      'https://earthquake.usgs.gov/fdsnws/event/1/query?format=geojson'
      '&producttype=moment-tensor&minmagnitude=5.5&orderby=time&limit=20';

  /// FDSN detail：按 eventid 获取含 products 的单事件详情
  static const String _detailUrl =
      'https://earthquake.usgs.gov/fdsnws/event/1/query?format=geojson&eventid=';

  /// 列表数据回调
  void Function(List<Map<String, dynamic>>)? onListUpdated;
  void Function(bool connected)? onStatusChanged;

  Timer? _timer;
  bool _initialized = false;
  bool _fetching = false;
  int _generation = 0;

  /// 启动轮询（5 分钟一次）
  void start() {
    if (_timer?.isActive == true) return;
    _timer = Timer.periodic(const Duration(seconds: 300), (_) => fetch());
    fetch();
  }

  void stop() {
    _generation++;
    _timer?.cancel();
    _timer = null;
    _initialized = false;
    _fetching = false;
  }

  /// 标记是否已完成首次加载（首次只填充 eqlist 桶，不推送主 UI）
  bool get initialized => _initialized;

  /// 拉取含 moment-tensor 的事件列表并逐个获取详情
  Future<void> fetch() async {
    if (_fetching) return;
    _fetching = true;
    final generation = _generation;
    try {
      // Step 1: FDSN query 获取含 CMT 的事件列表
      final (status, features) = await fetchCmtHttp('usgsCmt',
          Uri.parse(_queryUrl), null, _listHttp,
          timeout: const Duration(seconds: 15),
          stillCurrent: () => generation == _generation);
      if (generation != _generation) return;
      if (status != 200) {
        onStatusChanged?.call(false);
        print('USGS CMT query HTTP $status');
        return;
      }
      if (features == null || features.isEmpty) return;
      onStatusChanged?.call(true);

      // Step 2: 逐事件获取详情，提取 moment-tensor 产品
      final items = <Map<String, dynamic>>[];
      for (final feature in features) {
        if (generation != _generation) return;
        final item = await _fetchDetail(feature);
        if (item != null) items.add(item);
      }

      if (generation != _generation) return;
      if (items.isNotEmpty) {
        onListUpdated?.call(items);
        // 仅在有数据时标记已初始化，避免首次 fetch 为空时下次
        // 有数据走增量推送（应走首次填充 eqlist 桶逻辑）
        _initialized = true;
      }
    } catch (e) {
      if (generation != _generation) return;
      print('USGS CMT fetch error: $e');
      onStatusChanged?.call(false);
    } finally {
      _fetching = false;
    }
  }

  static List? _listHttp(http.Response r, Null _) => _features(auxHttpBody(r));
  static Map<String,dynamic>? _detailHttp(http.Response r, Map<String,dynamic> f) => _parseDetailResponse((auxHttpBody(r), f));

  static List? _features(AuxHttpBody raw) {
    final data = decodeApiJsonResponse(auxResponse(raw));
    return HostedAuxParse.plain(data['features'] as List?) as List?;
  }

  /// 获取单事件详情并提取 preferredWeight 最高的 moment-tensor 产品
  Future<Map<String, dynamic>?> _fetchDetail(dynamic feature) async {
    try {
      final featureMap = feature as Map<String, dynamic>;
      final eventId = featureMap['id']?.toString() ?? '';
      if (eventId.isEmpty) return null;

      final (_, item) = await fetchCmtHttp('usgsCmtDetail',
          Uri.parse('$_detailUrl$eventId'), featureMap, _detailHttp,
          timeout: const Duration(seconds: 15));
      if (item != null) {
        final cnPlace = getFEName(
          item['latitude'] as double,
          item['longitude'] as double,
        );
        if (cnPlace.isNotEmpty) item['location'] = cnPlace;
      }
      return item;
    } catch (e) {
      print('USGS CMT detail error: $e');
      return null;
    }
  }

  static Map<String, dynamic>? _parseDetailResponse(
    (AuxHttpBody, Map<String, dynamic>) raw,
  ) {
    final data = decodeApiJsonResponse(auxResponse(raw.$1));
    final props = data['properties'] as Map<String, dynamic>?;
    if (props == null) return null;

    final products = props['products'] as Map<String, dynamic>?;
    if (products == null) return null;

    final mtList = products['moment-tensor'] as List?;
    if (mtList == null || mtList.isEmpty) return null;

    // 取 preferredWeight 最高的 moment-tensor 产品
    final mt =
        mtList.reduce((a, b) {
              final aw = (a['preferredWeight'] ?? 0) as num;
              final bw = (b['preferredWeight'] ?? 0) as num;
              return aw >= bw ? a : b;
            })
            as Map<String, dynamic>;

    final mtProps = mt['properties'] as Map<String, dynamic>?;
    if (mtProps == null) return null;

    return UsgsCmtService()._buildItem(raw.$2, mtProps);
  }

  /// 将 GeoJSON feature + moment-tensor 产品属性构造为事件字段 map
  ///
  /// 字段映射：
  /// - eventId: feature.id（如 us7000t37a）
  /// - originTime: mtProps.eventtime（保留 UTC ISO 绝对时间）
  /// - latitude/longitude: feature.geometry.coordinates（震中坐标）
  /// - depth: feature.geometry.coordinates[2]（震源深度，km）
  /// - magnitude: mtProps.derived-magnitude（矩震级 Mw，fallback 速报震级）
  /// - centroidDepth: mtProps.derived-depth（矩心深度，km）
  /// - nodalPlane1/2: mtProps.nodal-plane-N-strike/dip/rake
  /// - reviewType: mtProps.review-status / evaluation-status
  Map<String, dynamic>? _buildItem(
    Map<String, dynamic> feature,
    Map<String, dynamic> mtProps,
  ) {
    try {
      final eventId = feature['id']?.toString() ?? '';
      final geom = feature['geometry']?['coordinates'] as List?;
      final lat = geom != null && geom.length >= 2
          ? double.tryParse(geom[1]?.toString() ?? '')
          : null;
      final lng = geom != null && geom.length >= 2
          ? double.tryParse(geom[0]?.toString() ?? '')
          : null;
      final depth = geom != null && geom.length >= 3
          ? double.tryParse(geom[2]?.toString() ?? '')
          : null;
      if (eventId.isEmpty || lat == null || lng == null) return null;

      // eventtime 格式: 2026-07-24T21:37:55.7Z (UTC)
      final eventTime = mtProps['eventtime']?.toString() ?? '';
      final originTime = _parseUtcIso(eventTime);
      if (originTime == null) return null;

      // Mw 矩震级优先，fallback 速报震级
      final mw = double.tryParse(
        mtProps['derived-magnitude']?.toString() ?? '',
      );
      final magnitude =
          mw ??
          double.tryParse(feature['properties']?['mag']?.toString() ?? '') ??
          -1;

      // 矩心深度（derived-depth）
      final centroidDepth = double.tryParse(
        mtProps['derived-depth']?.toString() ?? '',
      );

      // 断层面参数
      final strike1 = mtProps['nodal-plane-1-strike']?.toString() ?? '';
      final dip1 = mtProps['nodal-plane-1-dip']?.toString() ?? '';
      final rake1 = mtProps['nodal-plane-1-rake']?.toString() ?? '';
      final strike2 = mtProps['nodal-plane-2-strike']?.toString() ?? '';
      final dip2 = mtProps['nodal-plane-2-dip']?.toString() ?? '';
      final rake2 = mtProps['nodal-plane-2-rake']?.toString() ?? '';

      // 审核状态：review-status 或 evaluation-status
      final reviewStatus = mtProps['review-status']?.toString() ?? '';
      final evaluationStatus = mtProps['evaluation-status']?.toString() ?? '';
      final reviewType =
          (reviewStatus.toLowerCase() == 'reviewed' ||
              evaluationStatus.toLowerCase() == 'reviewed' ||
              evaluationStatus.toLowerCase() == 'confirmed')
          ? 'reviewed'
          : 'automatic';

      // 地名：优先 FE 中文名，fallback USGS place
      final place = feature['properties']?['place']?.toString() ?? '';

      return {
        'eventId': eventId,
        // USGS eventtime is an ISO instant with a Z suffix. Do not rewrite it
        // as a source wall clock; the adapter will localize it to the device.
        'originTime': originTime.toUtc().toIso8601String(),
        'latitude': lat,
        'longitude': lng,
        'depth': depth ?? -1,
        'magnitude': magnitude,
        'centroidDepth': centroidDepth,
        'nodalPlane1': '$strike1/$dip1/$rake1',
        'nodalPlane2': '$strike2/$dip2/$rake2',
        'momentTensor': {
          'mrr': mtProps['tensor-mrr'],
          'mtt': mtProps['tensor-mtt'],
          'mpp': mtProps['tensor-mpp'],
          'mrt': mtProps['tensor-mrt'],
          'mrp': mtProps['tensor-mrp'],
          'mtp': mtProps['tensor-mtp'],
        },
        'momentTensorConvention': 'rtp',
        'cmtMetadata': {
          // Keep USGS product values as supplied; they are not recomputed here.
          'centroidTime': mtProps['derived-eventtime'],
          'centroidLatitude': mtProps['derived-latitude'],
          'centroidLongitude': mtProps['derived-longitude'],
          'scalarMoment': mtProps['scalar-moment'],
          'doubleCoupleRatio': mtProps['percent-double-couple'],
        },
        'reviewType': reviewType,
        'location': place,
      };
    } catch (_) {
      return null;
    }
  }

  /// 解析 UTC ISO 时间字符串（如 2026-07-24T21:37:55.7Z）为 UTC DateTime
  DateTime? _parseUtcIso(String text) {
    try {
      return DateTime.parse(text);
    } catch (_) {
      return null;
    }
  }
}
