/// The China Weather alarm-list type codes. This catalog is a display
/// policy for badges, not a filter on the original bulletin feed.
enum WeatherAlertBadgeKind {
  typhoon,
  rain,
  snow,
  cold,
  gale,
  sandstorm,
  heat,
  drought,
  lightning,
  hail,
  frost,
  fog,
  haze,
  roadIcing,
  forestFire,
  thunderGust,
}

typedef WeatherAlertBadgeSpec = ({
  WeatherAlertBadgeKind kind,
  String chinese,
  String english,
  Set<String> allowedLevels,
});

const _all = {'01', '02', '03', '04'};
const _yellowUp = {'02', '03', '04'};
const _orangeUp = {'03', '04'};
const _national = <String, WeatherAlertBadgeSpec>{
  '01': (
    kind: WeatherAlertBadgeKind.typhoon,
    chinese: '台风',
    english: 'TYPHOON',
    allowedLevels: _all,
  ),
  '02': (
    kind: WeatherAlertBadgeKind.rain,
    chinese: '暴雨',
    english: 'RAIN STORM',
    allowedLevels: _all,
  ),
  '03': (
    kind: WeatherAlertBadgeKind.snow,
    chinese: '暴雪',
    english: 'BLIZZARD',
    allowedLevels: _all,
  ),
  '04': (
    kind: WeatherAlertBadgeKind.cold,
    chinese: '寒潮',
    english: 'COLD WAVE',
    allowedLevels: _all,
  ),
  '05': (
    kind: WeatherAlertBadgeKind.gale,
    chinese: '大风',
    english: 'GALE',
    allowedLevels: _all,
  ),
  '06': (
    kind: WeatherAlertBadgeKind.sandstorm,
    chinese: '沙尘暴',
    english: 'SAND STORM',
    allowedLevels: _yellowUp,
  ),
  '07': (
    kind: WeatherAlertBadgeKind.heat,
    chinese: '高温',
    english: 'HEAT WAVE',
    allowedLevels: _yellowUp,
  ),
  '08': (
    kind: WeatherAlertBadgeKind.drought,
    chinese: '干旱',
    english: 'DROUGHT',
    allowedLevels: _orangeUp,
  ),
  '09': (
    kind: WeatherAlertBadgeKind.lightning,
    chinese: '雷电',
    english: 'LIGHTNING',
    allowedLevels: _yellowUp,
  ),
  '10': (
    kind: WeatherAlertBadgeKind.hail,
    chinese: '冰雹',
    english: 'HAIL',
    allowedLevels: _orangeUp,
  ),
  '11': (
    kind: WeatherAlertBadgeKind.frost,
    chinese: '霜冻',
    english: 'FROST',
    allowedLevels: {'01', '02', '03'},
  ),
  '12': (
    kind: WeatherAlertBadgeKind.fog,
    chinese: '大雾',
    english: 'HEAVY FOG',
    allowedLevels: _yellowUp,
  ),
  // GB/T 27962 lists yellow/orange; the upstream also publishes 1304.gif.
  '13': (
    kind: WeatherAlertBadgeKind.haze,
    chinese: '霾',
    english: 'HAZE',
    allowedLevels: _yellowUp,
  ),
  '14': (
    kind: WeatherAlertBadgeKind.roadIcing,
    chinese: '道路结冰',
    english: 'ROAD ICING',
    allowedLevels: _yellowUp,
  ),
};

const _upstreamRegionalNames = {
  '91': '寒冷',
  '92': '灰霾',
  '93': '雷雨大风',
  '94': '森林火险',
  '95': '降温',
  '96': '道路冰雪',
  '97': '干热风',
  '98': '空气重污染',
  '99': '低温',
};

String? chinaWeatherSignalName(String code) =>
    _national[code]?.chinese ?? _upstreamRegionalNames[code];

/// Local observations provide a signal name rather than a map badge code.
WeatherAlertBadgeKind? weatherAlertSymbolForLabel(String label) {
  if (label.contains('雷雨大风') || label.contains('雷暴大风')) {
    return WeatherAlertBadgeKind.thunderGust;
  }
  for (final spec in _national.values) {
    if (label.contains(spec.chinese)) return spec.kind;
  }
  const aliases = {
    '森林火险': WeatherAlertBadgeKind.forestFire,
    '寒冷': WeatherAlertBadgeKind.cold,
    '低温': WeatherAlertBadgeKind.cold,
    '降温': WeatherAlertBadgeKind.cold,
    '道路冰雪': WeatherAlertBadgeKind.roadIcing,
    '大雨': WeatherAlertBadgeKind.rain,
    '大雪': WeatherAlertBadgeKind.snow,
    '雷': WeatherAlertBadgeKind.lightning,
    '強風': WeatherAlertBadgeKind.gale,
    '暴風': WeatherAlertBadgeKind.gale,
    '濃霧': WeatherAlertBadgeKind.fog,
    '霜': WeatherAlertBadgeKind.frost,
  };
  for (final entry in aliases.entries) {
    if (label.startsWith(entry.key)) return entry.value;
  }
  return null;
}

String? chinaWeatherLevelName(String code) => switch (code) {
  '01' => '蓝色',
  '02' => '黄色',
  '03' => '橙色',
  '04' => '红色',
  '05' || '91' => '白色',
  _ => null,
};

bool _isPublisherFrom(String aid, String prefix) =>
    aid.startsWith(prefix) && RegExp(r'^\d{5,9}$').hasMatch(aid);

/// Recognizes the four ordinary source levels, plus documented Guangdong
/// white typhoon reports. Unknown colors never become the yellow level.
bool hasChinaWeatherMapLevel(String aid, String type, String level) =>
    _all.contains(level) ||
    (type == '01' &&
        (level == '05' || level == '91') &&
        _isPublisherFrom(aid, '10128'));

/// Sources: China Weather's own legacy list maps 91..99 and selects icons by
/// the type/level suffix, not the wording of the headline. Signal examples
/// and levels are checked against GB/T 27962, the later upstream red-haze
/// icon, and the corresponding Guangdong/Shenzhen or Tianjin regulations.
/// Source-table entries without a verified pictogram/region remain plain
/// original bulletins; upstream's generic 0000-style artwork is not a badge.
WeatherAlertBadgeSpec? chinaWeatherBadgeSpec(
  String aid,
  String type,
  String level,
) {
  final common = _national[type];
  if (common != null) {
    if (type == '01' && (level == '05' || level == '91')) {
      return _isPublisherFrom(aid, '10128') ? common : null;
    }
    // Current Beijing guidelines retain blue lightning and yellow hail.
    if (_isPublisherFrom(aid, '10101') &&
        ((type == '09' && level == '01') || (type == '10' && level == '02'))) {
      return common;
    }
    return common.allowedLevels.contains(level) ? common : null;
  }

  if (_isPublisherFrom(aid, '10128') && _yellowUp.contains(level)) {
    switch (type) {
      case '91':
        return (
          kind: WeatherAlertBadgeKind.cold,
          chinese: '寒冷',
          english: 'COLD',
          allowedLevels: _yellowUp,
        );
      case '93':
        return (
          kind: WeatherAlertBadgeKind.thunderGust,
          chinese: '雷雨大风',
          english: 'THUNDER GUST',
          allowedLevels: _yellowUp,
        );
      case '94':
        return (
          kind: WeatherAlertBadgeKind.forestFire,
          chinese: '森林火险',
          english: 'WILD FIRE',
          allowedLevels: _yellowUp,
        );
    }
  }
  if (_isPublisherFrom(aid, '10103') && type == '93' && _all.contains(level)) {
    return (
      kind: WeatherAlertBadgeKind.thunderGust,
      chinese: '雷雨大风',
      english: 'CONVECTIVE GUST',
      allowedLevels: _all,
    );
  }
  return null;
}
