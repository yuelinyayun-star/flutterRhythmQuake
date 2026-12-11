import '../services/sources/api_json_decoder.dart';
import 'weather_alert_badge_catalog.dart';

import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';

/// 全国气象灾害预警地图项目模型
class WeatherAlertMapItem {
  static final _ringBounds = Expando<Rect>();
  final String id;
  final String aid;
  final String areaName;
  final String title;
  final String fileId;
  final LatLng center;
  final String signalType;
  final String signalLevel;
  final String typeCode;
  final String levelCode;
  final List<List<LatLng>> polygons;

  const WeatherAlertMapItem({
    required this.id,
    required this.aid,
    required this.areaName,
    required this.title,
    required this.fileId,
    required this.center,
    required this.signalType,
    required this.signalLevel,
    required this.typeCode,
    required this.levelCode,
    required this.polygons,
  });

  /// 获取对应的国家标准预警等级颜色
  Color get levelColor {
    return switch (signalLevel) {
      '红色' => const Color(0xFFE53935),
      '橙色' => const Color(0xFFFB8C00),
      '黄色' => const Color(0xFFFDD835),
      '蓝色' => const Color(0xFF1E88E5),
      '白色' => const Color(0xFFF5F7FA),
      _ => Colors.transparent,
    };
  }

  /// Only an official type/grade combination gets a drawn map badge.
  WeatherAlertBadgeSpec? get badgeSpec =>
      chinaWeatherBadgeSpec(aid, typeCode, levelCode);

  bool get hasMapWarningLevel =>
      hasChinaWeatherMapLevel(aid, typeCode, levelCode);

  Color get onLevelTextColor => signalLevel == '黄色' || signalLevel == '白色'
      ? const Color(0xFF1A1A1A)
      : Colors.white;

  String get englishName => badgeSpec?.english ?? '';

  String get levelSingleChar =>
      chinaWeatherLevelName(levelCode)?.characters.first ?? '';

  List<String> get verticalChineseChars =>
      badgeSpec?.chinese.characters.toList() ?? const [];

  static String typeCodeToName(String code) =>
      chinaWeatherSignalName(code) ?? '';

  static String levelCodeToName(String code) =>
      chinaWeatherLevelName(code) ?? '';

  /// 预警严重度权重（红色4 > 橙色3 > 黄色2 > 蓝色1）
  int get severityWeight {
    return switch (signalLevel) {
      '红色' => 4,
      '橙色' => 3,
      '黄色' => 2,
      '蓝色' => 1,
      _ => 2,
    };
  }

  /// CMA 官方 LOD 视距过滤规则：
  /// - 直辖市 (如北京 10101): 全级别可见
  /// - 省级预警 (aid 长度 <= 5): 全级别可见
  /// - 市级预警 (aid 长度 <= 7): Zoom >= 5.0 可见
  /// - 县级预警 (aid 长度 >= 9): Zoom >= 6.8 可见
  bool isIconVisibleAtZoom(double zoom) {
    if (badgeSpec == null) return false;
    if (aid.startsWith('10101') ||
        aid.startsWith('10102') ||
        aid.startsWith('10103') ||
        aid.startsWith('10104')) {
      return true;
    }
    if (aid.length <= 5) return true;
    if (aid.length <= 7) return zoom >= 5.0;
    return zoom >= 6.8;
  }

  /// 从 API 数组条目解析单个预警对象
  /// 数据项结构: [areaName, fileId, lng, lat, id, id2, title, geometry]
  static WeatherAlertMapItem? fromRawList(List<dynamic> item) {
    if (item.length < 8) return null;
    try {
      final areaName = item[0]?.toString() ?? '';
      final fileId = item[1]?.toString() ?? '';
      final lng = double.tryParse(item[2]?.toString() ?? '');
      final lat = double.tryParse(item[3]?.toString() ?? '');
      final id = item[4]?.toString() ?? '';
      final title = item[6]?.toString() ?? '';
      final geometry = item[7];

      if (lat == null || lng == null) return null;

      // The provider builds its icon from the final TTLL token. Do not use
      // unrelated words in the body or headline to replace a verified code.
      final fileToken = RegExp(
        r'^(\d{5,9})-\d{14}-(\d{4})(?:\.html)?$',
        caseSensitive: false,
      ).firstMatch(fileId);
      final aid = fileToken?.group(1) ?? '';
      final token = fileToken?.group(2) ?? '';
      final typeCode = token.isEmpty ? '' : token.substring(0, 2);
      final levelCode = token.isEmpty ? '' : token.substring(2);
      final sourceLabel = RegExp(r'发布([^\s\[\]]+?)(?:蓝色|黄色|橙色|红色|白色)预警')
          .firstMatch(title)
          ?.group(1);
      final signalType = chinaWeatherSignalName(typeCode) ?? sourceLabel ?? '';
      final signalLevel = chinaWeatherLevelName(levelCode) ?? '';

      // 解析多边形轮廓
      final polygons = <List<LatLng>>[];
      if (geometry is Map<String, dynamic>) {
        final rawCoords = geometry['coordinates'];
        final geomType = geometry['type']?.toString();

        if (geomType == 'Polygon' && rawCoords is List) {
          for (final ring in rawCoords) {
            final parsedRing = _parseCoordRing(ring);
            if (parsedRing.isNotEmpty) polygons.add(parsedRing);
          }
        } else if (geomType == 'MultiPolygon' && rawCoords is List) {
          for (final poly in rawCoords) {
            if (poly is List) {
              for (final ring in poly) {
                final parsedRing = _parseCoordRing(ring);
                if (parsedRing.isNotEmpty) polygons.add(parsedRing);
              }
            }
          }
        }
      }

      return WeatherAlertMapItem(
        id: id.isNotEmpty ? id : '$lat,$lng,$title',
        aid: aid,
        areaName: areaName,
        title: title,
        fileId: fileId,
        center: LatLng(lat, lng),
        signalType: signalType,
        signalLevel: signalLevel,
        typeCode: typeCode,
        levelCode: levelCode,
        polygons: polygons,
      );
    } catch (_) {
      return null;
    }
  }

  /// 判断经纬度坐标是否在当前预警的多边形染色区域内
  bool containsLocation(LatLng point) {
    for (final poly in polygons) {
      if (isPointInPolygon(point, poly)) return true;
    }
    return false;
  }

  /// 判断经纬度坐标是否在多边形环内（Ray-casting 射线法）
  static bool isPointInPolygon(LatLng point, List<LatLng> polygon) {
    if (polygon.length < 3) return false;
    var bounds = _ringBounds[polygon];
    if (bounds == null) {
      var west = polygon.first.longitude;
      var east = west;
      var south = polygon.first.latitude;
      var north = south;
      for (final vertex in polygon) {
        if (vertex.longitude < west) west = vertex.longitude;
        if (vertex.longitude > east) east = vertex.longitude;
        if (vertex.latitude < south) south = vertex.latitude;
        if (vertex.latitude > north) north = vertex.latitude;
      }
      bounds = Rect.fromLTRB(west, south, east, north);
      _ringBounds[polygon] = bounds;
    }
    // Keep edge inclusion decisions in the original ray-casting algorithm.
    if (point.longitude < bounds.left ||
        point.longitude > bounds.right ||
        point.latitude < bounds.top ||
        point.latitude > bounds.bottom) {
      return false;
    }
    var inside = false;
    final px = point.longitude;
    final py = point.latitude;

    for (int i = 0, j = polygon.length - 1; i < polygon.length; j = i++) {
      final xi = polygon[i].longitude;
      final yi = polygon[i].latitude;
      final xj = polygon[j].longitude;
      final yj = polygon[j].latitude;

      final intersect =
          ((yi > py) != (yj > py)) &&
          (px < (xj - xi) * (py - yi) / (yj - yi) + xi);
      if (intersect) inside = !inside;
    }
    return inside;
  }

  static List<LatLng> _parseCoordRing(dynamic ring) {
    final points = <LatLng>[];
    if (ring is! List) return points;

    for (final pt in ring) {
      if (pt is String) {
        // "116.089 24.839" 格式
        final parts = pt.trim().split(RegExp(r'\s+|,'));
        if (parts.length >= 2) {
          final lng = double.tryParse(parts[0]);
          final lat = double.tryParse(parts[1]);
          if (lat != null && lng != null) {
            points.add(LatLng(lat, lng));
          }
        }
      } else if (pt is List && pt.length >= 2) {
        // [116.089, 24.839] 格式
        final lng = double.tryParse(pt[0]?.toString() ?? '');
        final lat = double.tryParse(pt[1]?.toString() ?? '');
        if (lat != null && lng != null) {
          points.add(LatLng(lat, lng));
        }
      }
    }
    return points;
  }
}

/// 预警详细信息模型（对应 CMA 官方 webdata 详情）
class WeatherAlertDetail {
  final String head;
  final String alertId;
  final String province;
  final String city;
  final String stationName;
  final String signalType;
  final String signalLevel;
  final String typeCode;
  final String levelCode;
  final String issueTime;
  final String issueContent;
  final String relieveTime;
  final String fileId;

  const WeatherAlertDetail({
    required this.head,
    required this.alertId,
    required this.province,
    required this.city,
    required this.stationName,
    required this.signalType,
    required this.signalLevel,
    required this.typeCode,
    required this.levelCode,
    required this.issueTime,
    required this.issueContent,
    required this.relieveTime,
    required this.fileId,
  });

  String get detailWebUrl {
    final cleanFile = fileId.endsWith('.html') ? fileId : '$fileId.html';
    return 'http://www.weather.com.cn/alarm/newalarmcontent.shtml?file=$cleanFile';
  }

  factory WeatherAlertDetail.fromJson(
    Map<String, dynamic> json,
    String fileId,
  ) {
    return WeatherAlertDetail(
      head: json['head']?.toString() ?? '',
      alertId: json['ALERTID']?.toString() ?? '',
      province: json['PROVINCE']?.toString() ?? '',
      city: json['CITY']?.toString() ?? '',
      stationName: json['STATIONNAME']?.toString() ?? '',
      signalType: json['SIGNALTYPE']?.toString() ?? '',
      signalLevel: json['SIGNALLEVEL']?.toString() ?? '',
      typeCode: json['TYPECODE']?.toString() ?? '',
      levelCode: json['LEVELCODE']?.toString() ?? '',
      issueTime:
          json['ISSUETIME']?.toString() ?? json['TIME']?.toString() ?? '',
      issueContent: json['ISSUECONTENT']?.toString() ?? '',
      relieveTime: json['RELIEVETIME']?.toString() ?? '',
      fileId: fileId,
    );
  }

  static WeatherAlertDetail? fromRawJs(String rawJs, String fileId) {
    try {
      final jsonStart = rawJs.indexOf('{');
      final jsonEnd = rawJs.lastIndexOf('}');
      if (jsonStart == -1 || jsonEnd == -1 || jsonEnd <= jsonStart) return null;
      final jsonStr = rawJs.substring(jsonStart, jsonEnd + 1);
      final decoded = decodeApiJson(jsonStr);
      if (decoded is Map<String, dynamic>) {
        return WeatherAlertDetail.fromJson(decoded, fileId);
      }
    } catch (_) {}
    return null;
  }

  static WeatherAlertDetail? fromRawJsBytes(List<int> rawJs, String fileId) {
    try {
      final decoded = decodeApiJsonIngressBytes(
        rawJs,
        allowMalformed: true,
        envelope: JsonWireEnvelope.firstObject,
      );
      return decoded is Map<String, dynamic>
          ? WeatherAlertDetail.fromJson(decoded, fileId)
          : null;
    } on FormatException {
      return null;
    }
  }
}
