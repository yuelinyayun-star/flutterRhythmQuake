/// 地图瓦片配置类
///
/// 该类定义了应用中使用的各种地图瓦片源URL模板。
/// 使用静态常量确保配置的一致性和可维护性。
///
/// 瓦片URL模板说明：
/// - {z}: 缩放级别 (zoom level)
/// - {x}: 横向瓦片索引
/// - {y}: 纵向瓦片索引
/// - {s}: 服务器子域名 (用于并行加载)
/// - {r}: Retina高清标识
class MapConfig {
  static const String vectorBasemapKey = 'kaVector';
  static const String mapboxEewceDarkKey = 'mapboxEewceDark';
  static const String jianSatelliteRoadsKey = 'jianSatelliteRoads';
  static const Set<String> _jianBaseTileKeys = {
    'jianSatellite',
    'jianOcean',
    'jianHillshade',
    'jianTerrain',
    'jianPhysical',
    'jianRelief',
    jianSatelliteRoadsKey,
  };
  static const String mapboxUsernameKey = 'mapbox_username';
  static const String mapboxStyleIdKey = 'mapbox_style_id';
  static const String mapboxAccessTokenKey = 'mapbox_access_token';
  static const Set<String> _removedBaseTileKeys = {
    'tencentVector',
    'tencentWmts',
    'tencentStaticMap',
    'tencentJsMap',
    'petalLight',
    'petalDark',
    'arcgisSatellite',
    'arcgisTopo',
    'arcgisHillshade',
    'demElevation',
  };
  static const Set<String> _removedOverlayKeys = {
    'cloudLayer',
    'rainLayer',
    'cnContour',
  };
  static const String _mapboxDefaultUsername = 'mapbox';
  static const String _mapboxDefaultStyleId = 'dark-v11';

  static String _mapboxUsername = _mapboxDefaultUsername;
  static String _mapboxStyleId = _mapboxDefaultStyleId;
  static String _mapboxAccessToken = '';

  static String get mapboxUsername => _mapboxUsername;
  static String get mapboxStyleId => _mapboxStyleId;
  static String get mapboxAccessToken => _mapboxAccessToken;
  static bool get hasMapboxAccessToken => _mapboxAccessToken.isNotEmpty;

  static void configureMapbox({
    required String username,
    required String styleId,
    required String accessToken,
  }) {
    _mapboxUsername = _mapboxNamePart(username, _mapboxDefaultUsername);
    _mapboxStyleId = _mapboxNamePart(styleId, _mapboxDefaultStyleId);
    _mapboxAccessToken = accessToken.trim();
  }

  static void configureMapboxFromPrefs(Map<String, Object?> prefs) {
    configureMapbox(
      username: prefs[mapboxUsernameKey]?.toString() ?? _mapboxDefaultUsername,
      styleId: prefs[mapboxStyleIdKey]?.toString() ?? _mapboxDefaultStyleId,
      accessToken: prefs[mapboxAccessTokenKey]?.toString() ?? '',
    );
  }

  static String _mapboxNamePart(String value, String fallback) {
    final cleaned = value
        .trim()
        .replaceFirst('mapbox://styles/', '')
        .replaceFirst('https://api.mapbox.com/styles/v1/', '')
        .split('?')
        .first;
    final parts = cleaned.split('/').where((part) => part.isNotEmpty).toList();
    if (parts.isEmpty) return fallback;
    return parts.last;
  }

  static String get mapboxEewceDark {
    if (!hasMapboxAccessToken) return '';
    final token = Uri.encodeQueryComponent(_mapboxAccessToken);
    return 'https://api.mapbox.com/styles/v1/'
        '$_mapboxUsername/$_mapboxStyleId/tiles/512/{z}/{x}/{y}'
        '?access_token=$token';
  }

  static const String _jianBase = 'https://tilemap.sismotide.top';
  static const String jianSatellite = '$_jianBase/arcwi/{z}/{x}/{y}';
  static const String jianOcean = '$_jianBase/arcwob/{z}/{x}/{y}';
  static const String jianHillshade = '$_jianBase/arcwh/{z}/{x}/{y}';
  static const String jianTerrain = '$_jianBase/arcterr/{z}/{x}/{y}';
  static const String jianPhysical = '$_jianBase/arcphys/{z}/{x}/{y}';
  static const String jianRelief = '$_jianBase/arcshade/{z}/{x}/{y}';
  static const String jianTransportation = '$_jianBase/arctrans/{z}/{x}/{y}';

  /// 当前使用的瓦片URL（默认本地矢量底图无需外网瓦片 URL）
  static String currentTileUrl = '';

  /// CartoDB深色主题瓦片
  /// 开源地图服务，适合数据可视化
  static const String cartoDark =
      'https://{s}.basemaps.cartocdn.com/dark_all/{z}/{x}/{y}{r}.png';

  /// OpenStreetMap标准瓦片
  /// 开源地图服务，全球覆盖
  static const String osmTileUrl =
      'https://{s}.tile.openstreetmap.org/{z}/{x}/{y}.png';

  /// 所有可用瓦片选项 (显示名 → URL键名)
  static Map<String, String> get baseTileOptions => {
    '矢量地图': vectorBasemapKey,
    'Jian 卫星影像': 'jianSatellite',
    'Jian 卫星影像 + 路网': jianSatelliteRoadsKey,
    'Jian 海洋底图': 'jianOcean',
    'Jian 山影图': 'jianHillshade',
    'Jian 地形底图': 'jianTerrain',
    'Jian 自然地形': 'jianPhysical',
    'Jian 彩色晕渲': 'jianRelief',
    'Mapbox Dark': mapboxEewceDarkKey,
  };

  /// 可选叠加图层 (显示名 -> 图层键名)
  static Map<String, String> get overlayOptions => {
    'GFS 风场': 'windLayer',
  };

  static bool isBaseTileKey(String key) {
    return baseTileOptions.containsValue(key);
  }

  static bool isRemovedOverlayKey(String key) {
    return _removedOverlayKeys.contains(key);
  }

  static bool isJianTileKey(String key) => _jianBaseTileKeys.contains(key);

  static int maxNativeZoomByKey(String key) => switch (key) {
    'jianSatellite' || jianSatelliteRoadsKey => 18,
    'jianOcean' => 10,
    'jianHillshade' => 15,
    'jianTerrain' => 9,
    'jianPhysical' => 8,
    'jianRelief' => 13,
    _ => 19,
  };

  static const int jianTransportationMaxNativeZoom = 13;

  static String normalizeBaseTileKey(String key) {
    if (_removedBaseTileKeys.contains(key)) return vectorBasemapKey;
    // Hidden-but-still-supported legacy keys (not exposed in UI).
    // Keep them working if user already persisted them locally.
    if (key == 'cartoDark' || key == 'osmTileUrl') return key;
    return isBaseTileKey(key) ? key : vectorBasemapKey;
  }

  /// 根据键名获取瓦片URL
  static String urlByKey(String key) {
    switch (key) {
      case vectorBasemapKey:
        return '';
      case 'jianSatellite':
      case jianSatelliteRoadsKey:
        return jianSatellite;
      case 'jianOcean':
        return jianOcean;
      case 'jianHillshade':
        return jianHillshade;
      case 'jianTerrain':
        return jianTerrain;
      case 'jianPhysical':
        return jianPhysical;
      case 'jianRelief':
        return jianRelief;
      case 'windLayer':
        return '';
      case 'cartoDark':
        return cartoDark;
      case mapboxEewceDarkKey:
        return mapboxEewceDark;
      case 'osmTileUrl':
        return osmTileUrl;
      default:
        return '';
    }
  }

  static bool isTmsTileKey(String key) {
    return false;
  }

  static List<String> subdomainsByKey(String key) {
    switch (key) {
      case 'cartoDark':
      case 'osmTileUrl':
        return const ['a', 'b', 'c'];
      default:
        return const [];
    }
  }

  static String overlayUrlByKey(String key) => urlByKey(key);
}
