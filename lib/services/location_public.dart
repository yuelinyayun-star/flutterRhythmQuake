import 'package:flutter/foundation.dart' show visibleForTesting;

enum LocationServiceStatus {
  idle,
  locating,
  available,
  serviceDisabled,
  permissionDenied,
  failed,
}

/// 位置来源，用于在 UI 上区分 GPS / IP 兜底 / 手动输入。
enum LocationSource {
  /// 还没拿到任何位置。
  unknown,

  /// 设备原生定位（GPS / Wi-Fi / 蜂窝网络定位）。
  native,

  /// 无 GPS 或权限被拒时，通过 IP 地理定位拿到的城市级粗略位置。
  ipFallback,

  /// 设置页手动输入的经纬度。
  manual,
}

class IpGeoLookup {
  const IpGeoLookup({
    required this.latitude,
    required this.longitude,
    this.ip,
    this.country,
    this.province,
    this.city,
    this.district,
    this.isp,
  });

  final String? ip;
  final String? country;
  final String? province;
  final String? city;
  final String? district;
  final String? isp;
  final double latitude;
  final double longitude;

  String get regionLabel =>
      buildGeoIpRegionLabel(province: province, city: city, district: district);
}

@visibleForTesting
IpGeoLookup? parseFanstudioGeoIpResponse(Map<String, dynamic> data) {
  if (data['error'] != null) return null;

  final lat = _parseGeoDouble(data['latitude']);
  final lon = _parseGeoDouble(data['longitude']);
  if (lat == null || lat.isNaN || lon == null || lon.isNaN) return null;

  final province = _cleanGeoField(data['province']);
  var city = _cleanGeoField(data['city']);
  var district =
      _cleanGeoField(data['district']) ?? _cleanGeoField(data['county']);

  if (district == null && city != null && _looksLikeDistrictName(city)) {
    district = city;
    city = null;
  }

  return IpGeoLookup(
    ip: _cleanGeoField(data['ip']),
    country: _cleanGeoField(data['country']),
    province: province,
    city: city,
    district: district,
    isp: _cleanGeoField(data['isp']),
    latitude: lat,
    longitude: lon,
  );
}

// Used by native IP fallback and its compatibility fixtures.
IpGeoLookup? parseJianGeoIpResponse(Map<String, dynamic> data) {
  if (data['error'] != null || data['skipped'] == true) return null;
  final lat = _parseGeoDouble(data['lat']);
  final lon = _parseGeoDouble(data['lon']);
  if (lat == null ||
      lon == null ||
      !lat.isFinite ||
      !lon.isFinite ||
      lat.abs() > 90 ||
      lon.abs() > 180) {
    return null;
  }

  final province = _cleanGeoField(data['province']);
  var city = _cleanGeoField(data['city']);
  var district = _cleanGeoField(data['district']);
  if (district == null && city != null && _looksLikeDistrictName(city)) {
    district = city;
    city = null;
  }

  return IpGeoLookup(
    ip: _cleanGeoField(data['ip']),
    country: _cleanGeoField(data['country']),
    province: province,
    city: city,
    district: district,
    isp: _cleanGeoField(data['isp']),
    latitude: lat,
    longitude: lon,
  );
}

@visibleForTesting
String buildGeoIpRegionLabel({
  String? province,
  String? city,
  String? district,
}) {
  final parts = <String>[];
  for (final value in [province, city, district]) {
    if (value == null || value.isEmpty) continue;
    if (parts.isNotEmpty && _isRedundantGeoPlace(parts.last, value)) continue;
    parts.add(value);
  }
  return parts.join(' ');
}

String? _cleanGeoField(Object? value) {
  final text = value?.toString().replaceAll(RegExp(r'\s+'), '').trim();
  if (text == null || text.isEmpty) return null;
  return text;
}

double? _parseGeoDouble(Object? value) {
  if (value is num) return value.toDouble();
  if (value is String) return double.tryParse(value);
  return null;
}

bool _looksLikeDistrictName(String name) {
  if (name.contains('自治区') ||
      name.contains('行政区') ||
      name.endsWith('地区') ||
      name.endsWith('自治州') ||
      name.endsWith('盟')) {
    return false;
  }
  return name.contains('区') ||
      name.contains('县') ||
      name.contains('旗') ||
      name.contains('自治县') ||
      name.contains('林区');
}

bool _isRedundantGeoPlace(String previous, String next) {
  if (previous == next) return true;
  if (previous.startsWith(next) || next.startsWith(previous)) return true;
  final prevCore = previous.replaceAll(RegExp(r'(省|市|自治区|特别行政区)$'), '');
  final nextCore = next.replaceAll(RegExp(r'(省|市|自治区|特别行政区|区|县)$'), '');
  return prevCore.isNotEmpty && prevCore == nextCore;
}
