import 'dart:convert';

import 'fe_regions.dart';

/// KMA display names use the same offline coordinate mapping for every origin.
/// Without a valid epicenter, retain the upstream name rather than map (0, 0).
String kmaDisplayLocation(
  String original,
  double? latitude,
  double? longitude,
) {
  if (latitude == null ||
      longitude == null ||
      !latitude.isFinite ||
      !longitude.isFinite ||
      latitude < -90 ||
      latitude > 90 ||
      longitude < -180 ||
      longitude > 180 ||
      (latitude == 0 && longitude == 0)) {
    return original.trim() == '韩国附近' ? '未知' : original;
  }
  final mapped = getFEName(latitude, longitude);
  return mapped.isNotEmpty ? mapped : original;
}

final _kmaHangul = RegExp(
  r'[\u1100-\u11ff\u3130-\u318f\ua960-\ua97f\uac00-\ud7ff]',
);
final _kmaHan = RegExp(r'[\u3400-\u4dbf\u4e00-\u9fff]');

const _kmaAreaNames = {
  '서울': '首尔',
  '서울특별시': '首尔',
  '전남광주': '全罗南道、光州',
  '전남': '全罗南道',
  '전라남도': '全罗南道',
  '광주': '光州',
  '광주광역시': '光州',
  '부산': '釜山',
  '부산광역시': '釜山',
  '대구': '大邱',
  '대구광역시': '大邱',
  '인천': '仁川',
  '인천광역시': '仁川',
  '대전': '大田',
  '대전광역시': '大田',
  '울산': '蔚山',
  '울산광역시': '蔚山',
  '세종': '世宗',
  '세종특별자치시': '世宗',
  '경기': '京畿道',
  '경기도': '京畿道',
  '강원': '江原道',
  '강원도': '江原道',
  '강원특별자치도': '江原道',
  '충북': '忠清北道',
  '충청북도': '忠清北道',
  '충남': '忠清南道',
  '충청남도': '忠清南道',
  '전북': '全罗北道',
  '전라북도': '全罗北道',
  '전북특별자치도': '全罗北道',
  '경북': '庆尚北道',
  '경상북도': '庆尚北道',
  '경남': '庆尚南道',
  '경상남도': '庆尚南道',
  '제주': '济州',
  '제주도': '济州岛',
  '제주특별자치도': '济州特别自治道',
};

String _kmaSimplified(String value) {
  const replacements = {
    '韓': '韩',
    '國': '国',
    '慶': '庆',
    '濟': '济',
    '羅': '罗',
    '廣': '广',
    '島': '岛',
    '區': '区',
    '陸': '陆',
    '東': '东',
    '臺': '台',
    '爾': '尔',
    '龍': '龙',
    '縣': '县',
    '灣': '湾',
    '嶺': '岭',
    '寧': '宁',
    '鐵': '铁',
    '義': '义',
    '壽': '寿',
    '陰': '阴',
    '陽': '阳',
    '榮': '荣',
    '連': '连',
    '邊': '边',
    '風': '风',
    '澤': '泽',
    '門': '门',
    '馬': '马',
    '發': '发',
    '裡': '里',
    '鄰': '邻',
    '後': '后',
  };
  var result = value.trim();
  for (final entry in replacements.entries) {
    result = result.replaceAll(entry.key, entry.value);
  }
  return result;
}

String? _kmaChineseArea(String original) {
  final name = original.trim();
  if (name.isEmpty) return null;
  return _kmaAreaNames[name.replaceAll(RegExp(r'[\s·・,、/]+'), '')] ??
      (_kmaHan.hasMatch(name) && !_kmaHangul.hasMatch(name)
          ? _kmaSimplified(name)
          : null);
}

/// Preserve the upstream Chinese location. An old/non-localized location can
/// only use the known administrative name or the existing broad FE region.
String kmaChineseDisplayLocation(
  String original,
  double? latitude,
  double? longitude, {
  Object? originalDetailBase64,
}) {
  if (originalDetailBase64 is String && originalDetailBase64.length <= 65536) {
    try {
      final detail = jsonDecode(
        utf8.decode(base64Decode(originalDetailBase64)),
      );
      if (detail is Map && detail['info_zh'] is String) {
        final location = _kmaChineseArea(detail['info_zh'] as String);
        if (location != null) return location;
      }
    } on FormatException {
      // A corrupt legacy detail cannot overwrite a valid display name.
    }
  }
  if (original.trim().isEmpty) {
    final mapped = kmaDisplayLocation('', latitude, longitude);
    return mapped.isNotEmpty ? mapped : '震源未知';
  }
  final known = _kmaChineseArea(original);
  if (known != null && known != '韩国附近') return known;
  final mapped = kmaDisplayLocation('', latitude, longitude);
  return mapped.isNotEmpty ? mapped : '震源未知';
}

List<String> kmaChineseDisplayAreas(Iterable<String> originals) => [
  ...{
    for (final original in originals)
      if (_kmaChineseArea(original) case final String area) area,
  },
];
