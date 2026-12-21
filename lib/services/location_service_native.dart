import 'dart:async';
import 'location_public.dart';
export 'location_public.dart';
import 'sources/api_json_decoder.dart';

import 'package:flutter/foundation.dart'
    show ValueListenable, ValueNotifier;
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;

import 'epicenter_region_service.dart';
import 'sources/jian_get_rate_limit.dart';

/// 位置服务
///
/// 优先使用设备原生定位（geolocator）；
/// 当设备无 GPS（例如部分平板）或定位服务关闭/权限被拒时，
/// 回退到 IP 地理定位（fanstudio/wolfx/Jian/ip-api）拿一个城市级粗略位置。
/// 主要功能：
/// - 请求位置权限
/// - 获取当前位置（原生优先，IP 兜底）
/// - 缓存位置信息与来源
class LocationService {
  static final LocationService _instance = LocationService._internal();
  factory LocationService() => _instance;
  LocationService._internal();

  /// 当前位置缓存
  Position? _currentPosition;

  /// 当前位置来源
  LocationSource _currentSource = LocationSource.unknown;

  /// IP 兜底返回的省/市描述，便于 UI 提示与排查
  String? _ipRegion;

  /// 离线行政区反查结果，比 IP 文本字段更细（如县级）。
  String? _resolvedAdminArea;

  final ValueNotifier<Position?> _positionNotifier = ValueNotifier(null);
  final ValueNotifier<LocationServiceStatus> _statusNotifier = ValueNotifier(
    LocationServiceStatus.idle,
  );
  final ValueNotifier<LocationSource> _sourceNotifier = ValueNotifier(
    LocationSource.unknown,
  );

  /// 获取当前位置
  Position? get currentPosition => _currentPosition;
  LocationSource get currentSource => _currentSource;
  String? get ipRegion => _ipRegion;
  String? get resolvedAdminArea => _resolvedAdminArea;

  ValueListenable<Position?> get positionListenable => _positionNotifier;
  ValueListenable<LocationServiceStatus> get statusListenable =>
      _statusNotifier;
  ValueListenable<LocationSource> get sourceListenable => _sourceNotifier;
  String? get bestRegionLabel => _ipRegion;

  /// 初始化位置权限并获取位置。
  ///
  /// 保留给旧调用方；实际只做一次性定位，不创建常驻监听。
  Future<void> init() async {
    await requestCurrentPosition();
  }

  /// 一次性请求当前位置。
  ///
  /// 执行流程：
  /// 1. Web 使用浏览器定位（需 HTTPS 和用户授权），失败后由用户手动设置
  /// 2. 其他平台先尝试设备原生定位，失败时回退到 IP 定位
  /// 平板等无 GPS 设备会走 IP 兜底，仍能拿到城市级粗略位置。
  Future<Position?> requestCurrentPosition() async {
    _statusNotifier.value = LocationServiceStatus.locating;

    final native = await _requestNativePosition();
    if (native != null) return native;
    // 原生失败（无 GPS / 服务关闭 / 权限被拒），继续走 IP 兜底。

    return _requestIpFallbackPosition();
  }

  /// 设备原生定位（geolocator）。
  Future<Position?> _requestNativePosition() async {
    try {
      bool serviceEnabled = await Geolocator.isLocationServiceEnabled().timeout(
        const Duration(seconds: 3),
      );
      if (!serviceEnabled) {
        _setStatus(LocationServiceStatus.serviceDisabled);
        return null;
      }

      LocationPermission permission = await Geolocator.checkPermission()
          .timeout(const Duration(seconds: 3));
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission().timeout(
          const Duration(seconds: 10),
        );
      }

      if (permission == LocationPermission.always ||
          permission == LocationPermission.whileInUse) {
        final lastKnown = await Geolocator.getLastKnownPosition().timeout(
          const Duration(seconds: 3),
          onTimeout: () => null,
        );
        Position? position;
        try {
          position = await Geolocator.getCurrentPosition(
            desiredAccuracy: LocationAccuracy.high,
            timeLimit: const Duration(seconds: 15),
          );
        } catch (_) {
          position = lastKnown;
        }
        if (position == null) {
          _setStatus(LocationServiceStatus.failed);
          return null;
        }
        _applyPosition(position, LocationSource.native, ipRegion: null);
        return position;
      }

      _setStatus(LocationServiceStatus.permissionDenied);
      return null;
    } catch (_) {
      _setStatus(LocationServiceStatus.failed);
      return null;
    }
  }

  /// 通过 IP 地理定位拿一个城市级粗略位置，作为无 GPS 设备的兜底。
  ///
  /// IP 回退链，按可用性与平台兼容性排序：
  /// 1. Jian GET IP 查询（https，无需令牌）
  /// 2. ip-api.com（http，Android cleartext 已开，最后兜底）
  ///
  /// 任一步成功即返回；全部失败才置 failed。
  /// IP 坐标精度仅城市级，行政区文本会结合离线反查尽量细化到县/区。
  Future<Position?> _requestIpFallbackPosition() async {
    // 1. Jian GET IP 查询，和其他 Jian GET 共用每 IP 限频队列。
    final jianPosition = await _requestJianGeoIp();
    if (jianPosition != null) return jianPosition;

    // 2. ip-api.com 兜底（http，Android cleartext 已开）
    final pos3 = await _requestIpApiGeo();
    if (pos3 != null) return pos3;

    _setStatus(LocationServiceStatus.failed);
    return null;
  }

  Future<Position?> _requestJianGeoIp() async {
    try {
      final response = await JianGetRateLimit.run(
        () => http
            .get(Uri.https('api.sismotide.top', '/get/ip.php'))
            .timeout(const Duration(seconds: 5)),
      );
      if (response.statusCode != 200) return null;
      final data = decodeApiJsonBytes(response.bodyBytes);
      if (data is! Map) return null;
      final lookup = parseJianGeoIpResponse(Map<String, dynamic>.from(data));
      if (lookup == null) return null;
      return _buildIpPosition(
        lookup.latitude,
        lookup.longitude,
        lookup.regionLabel,
      );
    } catch (_) {
      return null;
    }
  }

  /// ip-api.com：免 key，对中国友好，lang=zh-CN 返回中文省市名 + 经纬度。
  /// http 端点，依赖 Android cleartext 配置；iOS/Web 上会被 ATS/mixed-content 拦截。
  Future<Position?> _requestIpApiGeo() async {
    const url =
        'http://ip-api.com/json/?lang=zh-CN&fields=status,message,countryCode,regionName,city,lat,lon,timezone';
    try {
      final resp = await http
          .get(Uri.parse(url))
          .timeout(const Duration(seconds: 5));
      if (resp.statusCode != 200) return null;
      final data = decodeApiJsonResponse(resp);
      if (data is! Map || data['status'] != 'success') return null;
      final lat = _toDouble(data['lat']);
      final lon = _toDouble(data['lon']);
      if (lat == null || lat.isNaN || lon == null || lon.isNaN) return null;

      final regionParts = <String>[];
      final regionName = data['regionName'];
      if (regionName is String && regionName.isNotEmpty) {
        regionParts.add(regionName);
      }
      final city = data['city'];
      if (city is String && city.isNotEmpty) {
        regionParts.add(city);
      }

      return _buildIpPosition(lat, lon, regionParts.join(' '));
    } catch (_) {
      return null;
    }
  }

  /// 构造一个城市级粗略 Position 并登记为 IP 兜底来源。
  /// accuracy 标为 50000 米，提示下游这是粗略定位。
  Position _buildIpPosition(double lat, double lon, String region) {
    final pos = Position(
      latitude: lat,
      longitude: lon,
      timestamp: DateTime.now(),
      accuracy: 50000,
      altitude: 0,
      altitudeAccuracy: 0,
      heading: 0,
      headingAccuracy: 0,
      speed: 0,
      speedAccuracy: 0,
    );
    _applyPosition(pos, LocationSource.ipFallback, ipRegion: region);
    unawaited(_resolveAdminArea(lat, lon));
    return pos;
  }

  Future<void> _resolveAdminArea(double lat, double lng) async {
    try {
      await EpicenterRegionService.instance.load();
      final area = EpicenterRegionService.instance.lookupChinaPlace(lat, lng);
      if (area == null || area.isEmpty) return;
      _resolvedAdminArea = area;
      _positionNotifier.value = _currentPosition;
    } catch (_) {}
  }

  void _applyPosition(
    Position position,
    LocationSource source, {
    String? ipRegion,
  }) {
    _currentPosition = position;
    _currentSource = source;
    _ipRegion = ipRegion;
    if (source != LocationSource.ipFallback) {
      _resolvedAdminArea = null;
    }
    _positionNotifier.value = position;
    _sourceNotifier.value = source;
    _statusNotifier.value = LocationServiceStatus.available;
  }

  void _setStatus(LocationServiceStatus status) {
    // A transient GPS, permission or network failure must not erase the last
    // usable manual/native/IP position. New installs still remain null because
    // they have no successful position to preserve.
    _statusNotifier.value = status;
  }

  void setCurrentPosition(Position position) {
    _applyPosition(position, LocationSource.native, ipRegion: null);
  }

  void setCurrentLatLng(double latitude, double longitude) {
    _applyPosition(
      Position(
        latitude: latitude,
        longitude: longitude,
        timestamp: DateTime.now(),
        accuracy: 0,
        altitude: 0,
        altitudeAccuracy: 0,
        heading: 0,
        headingAccuracy: 0,
        speed: 0,
        speedAccuracy: 0,
      ),
      LocationSource.manual,
      ipRegion: null,
    );
  }

  double? _toDouble(dynamic v) {
    if (v is num) return v.toDouble();
    if (v is String) return double.tryParse(v);
    return null;
  }
}

