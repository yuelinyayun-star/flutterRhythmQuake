import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart' show LatLng;
import 'package:maplibre/maplibre.dart' as ml;
import 'package:url_launcher/url_launcher.dart';

import '../../core/utils/world_wrap.dart';
import '../../models/weather_alert_badge_catalog.dart';
import '../../models/weather_alert_map_item.dart';
import '../../services/sources/china_weather_alert_map_service.dart';
import 'vector_basemap_gpu_overlays.dart';
import 'weather_alert_badge_pictograms.dart';
import 'weather_alert_badge_title_layout.dart';

/// 全国气象灾害预警地图图层组件
///
/// 信号识别参考中国天气网编码、GB/T 27962-2011 和已核实地方规范：
/// 1. 多边形图层：按预警等级绘制半透明色块，选中区域绘制白色轮廓；
/// 2. 国标四宫格气象徽章：按 LOD 视距过滤算法（省级 Zoom 4~5、市级 Zoom 4~8、县级 Zoom >=6.8）
///    在预警中心点精准绘制 40×36 标准四宫格气象徽章（图形符号 + 竖排中文 + 等级字 + 英文全称）；
/// 3. 交互点击弹窗：点击命中测试由父层 MapOptions.onTap 处理，弹窗由父层驱动。
///
/// 注意：本组件内部不持有任何手势检测器（GestureDetector），所有点击由
/// [onAlertTap] 回调从外部触发。这避免了 FlutterMap 手势竞技场抢占问题。
class WeatherAlertMapLayer extends StatefulWidget {
  final List<WeatherAlertMapItem> alerts;

  /// 当前选中的预警项（由父组件维护状态）
  final WeatherAlertMapItem? selectedAlert;

  /// 当选中项需要关闭时调用
  final VoidCallback? onDismiss;

  const WeatherAlertMapLayer({
    super.key,
    required this.alerts,
    this.selectedAlert,
    this.onDismiss,
  });

  @override
  WeatherAlertMapLayerState createState() => WeatherAlertMapLayerState();

  /// 计算随地图缩放级别动态变化的图标缩放系数（远景 0.85x ~ 近景 1.28x）
  static double getBadgeZoomScale(double zoom) {
    final t = ((zoom - 3.5) / 5.5).clamp(0.0, 1.0);
    return 0.85 + 0.43 * t; // 0.85 ~ 1.28
  }

  /// 计算当前打开的弹窗卡片在屏幕上的绝对矩形包围盒（显示在预警图标右侧，避免遮挡图标）
  static Rect? getPopupCardRect(
    WeatherAlertMapItem? selected,
    MapCamera camera,
  ) {
    if (selected == null) return null;
    final pt = camera.latLngToScreenOffset(selected.center);
    final zoomScale = getBadgeZoomScale(camera.zoom);
    const cardW = 340.0;
    const approxCardH = 280.0;
    // 图标在选中状态下的半宽约为 22.0 * zoomScale * 1.15，弹窗放置在图标右侧（留出间隙）
    final iconOffsetRight = 24.0 * zoomScale * 1.15 + 10.0;
    final left = pt.dx + iconOffsetRight;
    final top = pt.dy - 36.0;
    return Rect.fromLTWH(left, top, cardW, approxCardH);
  }

  /// 静态命中测试：给定屏幕像素坐标（camera 投影），找到最近的可见预警徽章或多边形区域。
  /// 由父层 MapOptions.onTap 调用。
  /// [screenOffset] 为相对于 FlutterMap widget 左上角的屏幕坐标（TapPosition.relative）。
  static WeatherAlertMapItem? hitTest(
    List<WeatherAlertMapItem> alerts,
    MapCamera camera,
    Offset screenOffset, {
    WeatherAlertMapItem? selectedAlert,
    bool includeBadges = true,
  }) {
    // 0. 防穿透拦截：如果点击落在当前弹窗卡片区域内，绝不触发下层任何多边形或徽章
    if (selectedAlert != null) {
      final cardRect = getPopupCardRect(selectedAlert, camera);
      if (cardRect != null && cardRect.inflate(8.0).contains(screenOffset)) {
        return null;
      }
    }

    final tapLatLng = camera.screenOffsetToLatLng(screenOffset);
    final zoom = camera.zoom;
    final zoomScale = getBadgeZoomScale(zoom);

    // 1. 优先检测徽章（屏幕像素距离内命中，考虑当前缩放下的徽章半径）
    WeatherAlertMapItem? closestBadge;
    double closestDist = double.infinity;
    final badgeHitRadiusPx = 28.0 * zoomScale;

    for (final alert
        in includeBadges ? alerts : const <WeatherAlertMapItem>[]) {
      if (!alert.isIconVisibleAtZoom(zoom)) continue;
      final centerPx = camera.latLngToScreenOffset(alert.center);
      final dx = centerPx.dx - screenOffset.dx;
      final dy = centerPx.dy - screenOffset.dy;
      final dist = math.sqrt(dx * dx + dy * dy);
      if (dist <= badgeHitRadiusPx && dist < closestDist) {
        closestDist = dist;
        closestBadge = alert;
      }
    }
    if (closestBadge != null) return closestBadge;

    // 2. 次优先检测多边形面
    for (final alert in alerts.reversed) {
      if (alert.hasMapWarningLevel && alert.containsLocation(tapLatLng)) {
        return alert;
      }
    }

    return null;
  }
}

typedef _WeatherAlertPolygonState = ({
  Color color,
  bool selected,
  List<List<LatLng>> rings,
});

class WeatherAlertMapLayerState extends State<WeatherAlertMapLayer> {
  static int _nextGpuGroupSeq = 0;

  final _polygonImage = _WeatherAlertPolygonImage();
  late final String _gpuPolyGroupId = 'walert_poly_${++_nextGpuGroupSeq}';
  late final String _gpuBadgeGroupId = 'walert_bdg_${++_nextGpuGroupSeq}';
  VectorBasemapGpuOverlayController? _activeGpuController;
  String? _gpuUploadedBadgeSignature;
  List<_WeatherAlertPolygonState>? _gpuUploadedPolygons;
  int _gpuPolygonGeneration = 0;
  bool _gpuPolyCommitted = false;
  bool _gpuBadgeCommitted = false;
  int _gpuSyncGeneration = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncGpuOverlay();
  }

  @override
  void didUpdateWidget(covariant WeatherAlertMapLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncGpuOverlay();
  }

  @override
  void dispose() {
    _gpuSyncGeneration++;
    _gpuPolygonGeneration++;
    final controller = _activeGpuController;
    _activeGpuController = null;
    if (controller != null && !controller.isDisposed) {
      unawaited(controller.removeGroup(_gpuPolyGroupId));
      unawaited(controller.removeGroup(_gpuBadgeGroupId));
    }
    _polygonImage.dispose();
    super.dispose();
  }

  // Query the actual rendered symbols, not the nearest projected center.
  // Native query iteration is not guaranteed to be topmost-first.
  static String? topRenderedBadgeId(
    Iterable<ml.RenderedFeature> hits,
    List<String> layers,
  ) {
    var layerRank = -1;
    num sortKey = double.negativeInfinity;
    String? id;
    for (final hit in hits) {
      final rank = layers.indexOf(hit.layerId ?? '');
      final key = hit.properties['sk'];
      final reportId = hit.properties['alertId'];
      if (rank < 0 || key is! num || reportId is! String) continue;
      if (rank > layerRank || (rank == layerRank && key > sortKey)) {
        layerRank = rank;
        sortKey = key;
        id = reportId;
      }
    }
    return id;
  }

  List<String> get _badgeLayers => [
    for (var lod = 0; lod < 3; lod++) 'rq_lyr_${_gpuBadgeGroupId}_lod$lod',
  ];

  Future<WeatherAlertMapItem?> pick(Offset point, MapCamera camera) async {
    final nativeOnly = VectorBasemapGpuOverlayScope.useNativeLayersOf(context);
    final active = _activeGpuController;
    if (!nativeOnly) {
      return WeatherAlertMapLayer.hitTest(
        widget.alerts,
        camera,
        point,
        selectedAlert: widget.selectedAlert,
      );
    }
    final card = WeatherAlertMapLayer.getPopupCardRect(
      widget.selectedAlert,
      camera,
    );
    if (card != null && card.inflate(8.0).contains(point)) return null;
    final native = active?.nativeMap;
    if (native != null && _gpuBadgeCommitted) {
      final layers = _badgeLayers;
      final List<ml.RenderedFeature> hits;
      try {
        hits = await native.queryRenderedFeatures(
          ml.QueryGeometry.point(point),
          layerIds: layers,
        );
      } catch (error) {
        debugPrint('Weather alert rendered badge query failed: $error');
        // Do not guess the selected report after a native query failure.
        return null;
      }
      if (!mounted || !identical(active, _activeGpuController)) return null;
      final id = topRenderedBadgeId(hits, layers);
      if (id != null) {
        for (final alert in widget.alerts) {
          if (alert.id == id) return alert;
        }
        return null; // The visible report was withdrawn while the query ran.
      }
    }
    return WeatherAlertMapLayer.hitTest(
      widget.alerts,
      camera,
      point,
      selectedAlert: widget.selectedAlert,
      includeBadges: false,
    );
  }

  static int _lodRankForAlert(WeatherAlertMapItem alert) {
    final aid = alert.aid;
    if (aid.startsWith('10101') ||
        aid.startsWith('10102') ||
        aid.startsWith('10103') ||
        aid.startsWith('10104') ||
        aid.length <= 5) {
      return 0;
    }
    if (aid.length <= 7) return 1;
    return 2;
  }

  // Badge metadata can stay unchanged while the provider revises a boundary.
  // Compare ordered coordinates exactly; a geometry-only update must not
  // republish the badge source or change the style/layer order.
  void _syncGpuPolygons(
    VectorBasemapGpuOverlayController controller,
    List<WeatherAlertMapItem> alerts,
    String selectedId,
  ) {
    final next = <_WeatherAlertPolygonState>[
      for (final alert in alerts)
        if (alert.hasMapWarningLevel && alert.polygons.isNotEmpty)
          (
            color: alert.levelColor,
            selected: alert.id == selectedId,
            rings: alert.polygons,
          ),
    ];
    final previous = _gpuUploadedPolygons;
    if (previous != null && previous.length == next.length) {
      var same = true;
      for (var i = 0; i < next.length && same; i++) {
        final a = previous[i], b = next[i];
        same =
            a.color == b.color &&
            a.selected == b.selected &&
            a.rings.length == b.rings.length;
        for (var j = 0; j < a.rings.length && same; j++) {
          same = listEquals(a.rings[j], b.rings[j]);
        }
      }
      if (same) return;
    }
    // Detach the last submitted snapshot from any mutable input lists.
    _gpuUploadedPolygons = [
      for (final entry in next)
        (
          color: entry.color,
          selected: entry.selected,
          rings: [for (final ring in entry.rings) List<LatLng>.of(ring)],
        ),
    ];
    final generation = ++_gpuPolygonGeneration;
    final polyFeatures = <Map<String, Object?>>[];
    for (final entry in next) {
      final hex = VectorBasemapGpuOverlayController.rgbHex(entry.color);
      for (final points in entry.rings) {
        if (points.length < 3) continue;
        final ring = <List<double>>[
          for (final p in points)
            if (p.latitude.isFinite && p.longitude.isFinite)
              [p.longitude, p.latitude],
        ];
        if (ring.length < 3) continue;
        if (ring.first[0] != ring.last[0] || ring.first[1] != ring.last[1]) {
          ring.add([ring.first[0], ring.first[1]]);
        }
        polyFeatures.add({
          'type': 'Feature',
          'geometry': {
            'type': 'Polygon',
            'coordinates': [ring],
          },
          'properties': {
            'c': hex,
            'o': entry.selected ? 0.45 : 0.38,
            'sel': entry.selected ? 1 : 0,
          },
        });
      }
    }

    unawaited(
      controller
          .upsertGeoJsonGroup(
            groupId: _gpuPolyGroupId,
            slot: VectorBasemapGpuLayerSlot.weatherAlerts,
            data: ml.GeoJsonData.json({
              'type': 'FeatureCollection',
              'features': polyFeatures,
            }),
            buildLayers: (sourceId) => [
              ml.FillStyleLayer(
                id: 'rq_lyr_${_gpuPolyGroupId}_fill',
                sourceId: sourceId,
                color: const ml.Expression<Color>.raw(['get', 'c']),
                opacity: const ml.Expression<num>.raw(['get', 'o']),
              ),
              ml.LineStyleLayer(
                id: 'rq_lyr_${_gpuPolyGroupId}_sel',
                sourceId: sourceId,
                filter: const ml.Expression<bool>.raw([
                  '==',
                  ['get', 'sel'],
                  1,
                ]),
                color: const ml.Literal(Colors.white),
                width: const ml.Literal(2.5),
              ),
            ],
          )
          .then((ok) {
            if (!mounted ||
                generation != _gpuPolygonGeneration ||
                !identical(controller, _activeGpuController)) {
              return;
            }
            if (!ok) _gpuUploadedPolygons = null;
            if (ok != _gpuPolyCommitted) {
              setState(() => _gpuPolyCommitted = ok);
            }
          }),
    );
  }

  void _syncGpuOverlay() {
    final gpuScope = VectorBasemapGpuOverlayScope.maybeOf(context);
    final controller = gpuScope != null && !gpuScope.controller.isDisposed
        ? gpuScope.controller
        : null;

    if (!identical(controller, _activeGpuController)) {
      final previous = _activeGpuController;
      _activeGpuController = controller;
      _gpuUploadedBadgeSignature = null;
      _gpuUploadedPolygons = null;
      _gpuPolygonGeneration++;
      _gpuPolyCommitted = false;
      _gpuBadgeCommitted = false;
      _gpuSyncGeneration++;
      if (previous != null && !previous.isDisposed) {
        unawaited(previous.removeGroup(_gpuPolyGroupId));
        unawaited(previous.removeGroup(_gpuBadgeGroupId));
      }
    }

    if (controller == null) return;

    final alerts = widget.alerts;
    if (alerts.isEmpty) {
      if (_gpuPolyCommitted ||
          _gpuBadgeCommitted ||
          _gpuUploadedBadgeSignature != null ||
          _gpuUploadedPolygons != null) {
        _gpuUploadedBadgeSignature = null;
        _gpuUploadedPolygons = null;
        _gpuPolygonGeneration++;
        _gpuPolyCommitted = false;
        _gpuBadgeCommitted = false;
        _gpuSyncGeneration++;
        unawaited(controller.removeGroup(_gpuPolyGroupId));
        unawaited(controller.removeGroup(_gpuBadgeGroupId));
      }
      return;
    }

    final selectedId = widget.selectedAlert?.id ?? '';
    _syncGpuPolygons(controller, alerts, selectedId);
    // Keep logical marker size; rasterize badge text at least at 2x.
    final dpr = ((MediaQuery.devicePixelRatioOf(context) * 2).round() / 2)
        .clamp(2.0, 3.0);
    final sigBuf = StringBuffer()
      ..write(alerts.length)
      ..write('|')
      ..write(selectedId)
      ..write('|')
      ..write(dpr.toStringAsFixed(1));
    for (final a in alerts) {
      sigBuf
        ..write('|')
        ..write(a.id)
        ..write(':')
        ..writeAll([
          a.aid,
          a.typeCode,
          a.levelCode,
          a.signalType,
          a.signalLevel,
          a.center.latitude,
          a.center.longitude,
        ], ':');
    }
    final sig = sigBuf.toString();
    if (_gpuUploadedBadgeSignature == sig) return;
    _gpuUploadedBadgeSignature = sig;
    final generation = ++_gpuSyncGeneration;

    final badgeFeatures = <Map<String, Object?>>[];
    final imageBuilders =
        <
          String,
          FutureOr<({ui.Image image, double pixelRatio, bool sdf})> Function()
        >{};

    for (var i = 0; i < alerts.length; i++) {
      final alert = alerts[i];
      final isSelected = alert.id == selectedId;
      if (alert.badgeSpec == null) continue;
      final lat = alert.center.latitude;
      final lon = alert.center.longitude;
      if (!lat.isFinite || !lon.isFinite) continue;
      final imgId =
          'rq_wa_catalog1_${alert.typeCode}_${alert.levelCode}_${Uri.encodeComponent(alert.signalType)}_${Uri.encodeComponent(alert.signalLevel)}_${isSelected ? 1 : 0}@${dpr.toStringAsFixed(1)}';
      if (!controller.hasRegisteredImage(imgId) &&
          !imageBuilders.containsKey(imgId)) {
        final sampleAlert = alert;
        final sampleSelected = isSelected;
        imageBuilders[imgId] = () {
          const size = Size(44.0, 40.0);
          final pxW = math.max(1, (size.width * dpr).ceil());
          final pxH = math.max(1, (size.height * dpr).ceil());
          final recorder = ui.PictureRecorder();
          final canvas = Canvas(recorder)..scale(dpr, dpr);
          _WeatherAlertSingleBadgePainter(
            alert: sampleAlert,
            scale: 1.0,
            isSelected: sampleSelected,
          ).paint(canvas, size);
          final picture = recorder.endRecording();
          final image = picture.toImageSync(pxW, pxH);
          picture.dispose();
          return (image: image, pixelRatio: dpr, sdf: false);
        };
      }
      badgeFeatures.add({
        'type': 'Feature',
        'geometry': {
          'type': 'Point',
          'coordinates': [lon, lat],
        },
        'properties': {
          'img': imgId,
          'alertId': alert.id,
          'lod': _lodRankForAlert(alert),
          'sel': isSelected ? 1.15 : 1.0,
          'sk': isSelected ? 10000.0 + i : i.toDouble(),
        },
      });
    }

    const badgeSizeExpr = ml.Expression<num>.raw([
      'interpolate',
      ['linear'],
      ['zoom'],
      2.5,
      [
        '*',
        0.85,
        ['get', 'sel'],
      ],
      8.0,
      [
        '*',
        1.28,
        ['get', 'sel'],
      ],
    ]);

    if (badgeFeatures.isEmpty) {
      if (_gpuBadgeCommitted) setState(() => _gpuBadgeCommitted = false);
      unawaited(controller.removeGroup(_gpuBadgeGroupId));
      return;
    }
    unawaited(
      Future<bool>(() async {
        if (imageBuilders.isNotEmpty) {
          final ok = await controller.ensureImages(imageBuilders);
          if (!ok) return false;
        }
        // A slower atlas upload must not resurrect a stale or withdrawn alert.
        if (!mounted ||
            generation != _gpuSyncGeneration ||
            !identical(controller, _activeGpuController))
          return false;
        return controller.upsertGeoJsonGroup(
          groupId: _gpuBadgeGroupId,
          slot: VectorBasemapGpuLayerSlot.weatherAlerts,
          data: ml.GeoJsonData.json({
            'type': 'FeatureCollection',
            'features': badgeFeatures,
          }),
          buildLayers: (sourceId) => [
            ml.SymbolStyleLayer(
              id: 'rq_lyr_${_gpuBadgeGroupId}_lod0',
              sourceId: sourceId,
              filter: const ml.Expression<bool>.raw([
                '==',
                ['get', 'lod'],
                0,
              ]),
              iconImage: const ml.Expression<String>.raw(['get', 'img']),
              iconSize: badgeSizeExpr,
              sortKey: const ml.Expression<num>.raw(['get', 'sk']),
              zOrder: const ml.Literal(ml.SymbolZOrder.source),
              iconAllowOverlap: const ml.Literal(true),
              iconIgnorePlacement: const ml.Literal(true),
              iconAnchor: const ml.Literal(ml.IconAnchor.center),
              iconPitchAlignment: const ml.Literal(
                ml.IconPitchAlignment.viewport,
              ),
              iconRotationAlignment: const ml.Literal(
                ml.IconRotationAlignment.viewport,
              ),
            ),
            ml.SymbolStyleLayer(
              id: 'rq_lyr_${_gpuBadgeGroupId}_lod1',
              sourceId: sourceId,
              minZoom: 4.0,
              filter: const ml.Expression<bool>.raw([
                '==',
                ['get', 'lod'],
                1,
              ]),
              iconImage: const ml.Expression<String>.raw(['get', 'img']),
              iconSize: badgeSizeExpr,
              sortKey: const ml.Expression<num>.raw(['get', 'sk']),
              zOrder: const ml.Literal(ml.SymbolZOrder.source),
              iconAllowOverlap: const ml.Literal(true),
              iconIgnorePlacement: const ml.Literal(true),
              iconAnchor: const ml.Literal(ml.IconAnchor.center),
              iconPitchAlignment: const ml.Literal(
                ml.IconPitchAlignment.viewport,
              ),
              iconRotationAlignment: const ml.Literal(
                ml.IconRotationAlignment.viewport,
              ),
            ),
            ml.SymbolStyleLayer(
              id: 'rq_lyr_${_gpuBadgeGroupId}_lod2',
              sourceId: sourceId,
              minZoom: 5.8,
              filter: const ml.Expression<bool>.raw([
                '==',
                ['get', 'lod'],
                2,
              ]),
              iconImage: const ml.Expression<String>.raw(['get', 'img']),
              iconSize: badgeSizeExpr,
              sortKey: const ml.Expression<num>.raw(['get', 'sk']),
              zOrder: const ml.Literal(ml.SymbolZOrder.source),
              iconAllowOverlap: const ml.Literal(true),
              iconIgnorePlacement: const ml.Literal(true),
              iconAnchor: const ml.Literal(ml.IconAnchor.center),
              iconPitchAlignment: const ml.Literal(
                ml.IconPitchAlignment.viewport,
              ),
              iconRotationAlignment: const ml.Literal(
                ml.IconRotationAlignment.viewport,
              ),
            ),
          ],
        );
      }).then((ok) {
        if (!mounted ||
            generation != _gpuSyncGeneration ||
            !identical(controller, _activeGpuController)) {
          return;
        }
        if (ok != _gpuBadgeCommitted) {
          setState(() => _gpuBadgeCommitted = ok);
        }
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final alerts = widget.alerts;
    if (alerts.isEmpty) {
      _polygonImage.clear();
      return const SizedBox.shrink();
    }
    final selected = widget.selectedAlert;
    final nativeOnly = VectorBasemapGpuOverlayScope.useNativeLayersOf(context);
    if (nativeOnly && !_gpuBadgeCommitted && selected == null) {
      return const SizedBox.shrink();
    }

    final camera = MapCamera.of(context);
    final zoom = camera.zoom;

    final polygonAlerts = alerts.every((a) => a.hasMapWarningLevel)
        ? alerts
        : alerts.where((a) => a.hasMapWarningLevel).toList();
    final visibleAlerts = nativeOnly
        ? const <WeatherAlertMapItem>[]
        : alerts.where((a) => a.isIconVisibleAtZoom(zoom)).toList();

    return Stack(
      fit: StackFit.expand,
      children: [
        if (!nativeOnly)
          RepaintBoundary(
            child: CustomPaint(
              painter: _WeatherAlertPolygonPainter(
                alerts: polygonAlerts,
                camera: camera,
                selectedAlertId: selected?.id,
                image: _polygonImage,
                pixelRatio: MediaQuery.devicePixelRatioOf(context),
              ),
              size: Size.infinite,
              isComplex: true,
              willChange: false,
            ),
          ),

        if (!nativeOnly)
          () {
            final zoomScale = WeatherAlertMapLayer.getBadgeZoomScale(zoom);
            return MarkerLayer(
              markers: visibleAlerts.map((alert) {
                final isSelected = alert.id == selected?.id;
                final selectedScale = isSelected ? 1.15 : 1.0;
                final totalScale = zoomScale * selectedScale;
                final markerW = 44.0 * totalScale;
                final markerH = 40.0 * totalScale;

                return Marker(
                  point: alert.center,
                  width: markerW,
                  height: markerH,
                  alignment: Alignment.center,
                  child: MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: CustomPaint(
                      painter: _WeatherAlertSingleBadgePainter(
                        alert: alert,
                        scale: totalScale,
                        isSelected: isSelected,
                      ),
                      size: Size.infinite,
                    ),
                  ),
                );
              }).toList(),
            );
          }(),

        if (nativeOnly && _gpuBadgeCommitted)
          MouseRegion(
            opaque: false,
            hitTestBehavior: HitTestBehavior.deferToChild,
            cursor: SystemMouseCursors.click,
            child: CustomPaint(
              painter: _NativeWeatherBadgePointerArea(
                alerts,
                camera,
                selected?.id,
              ),
              size: Size.infinite,
            ),
          ),

        if (selected != null) ...[
          () {
            final cardRect = WeatherAlertMapLayer.getPopupCardRect(
              selected,
              camera,
            );
            if (cardRect == null) return const SizedBox.shrink();

            return Positioned(
              left: cardRect.left,
              top: cardRect.top,
              width: cardRect.width,
              child: _WeatherAlertPopupCard(
                alert: selected,
                onClose: widget.onDismiss ?? () {},
              ),
            );
          }(),
        ],
      ],
    );
  }
}

// Hit-test only, never draws a second copy of the GPU badge. Keeping the
// region local to the symbol also leaves the map cursor elsewhere unchanged.
class _NativeWeatherBadgePointerArea extends CustomPainter {
  const _NativeWeatherBadgePointerArea(
    this.alerts,
    this.camera,
    this.selectedId,
  );

  final List<WeatherAlertMapItem> alerts;
  final MapCamera camera;
  final String? selectedId;

  @override
  bool hitTest(Offset point) {
    final scale = WeatherAlertMapLayer.getBadgeZoomScale(camera.zoom);
    for (final alert in alerts) {
      if (!alert.isIconVisibleAtZoom(camera.zoom)) continue;
      final center = camera.latLngToScreenOffset(
        WorldWrap.latLngClosestToCamera(alert.center, camera),
      );
      final factor = scale * (alert.id == selectedId ? 1.15 : 1);
      final rect = Rect.fromCenter(
        center: center,
        width: 44 * factor,
        height: 40 * factor,
      );
      if (rect.contains(point)) return true;
    }
    return false;
  }

  @override
  void paint(Canvas canvas, Size size) {}

  @override
  bool shouldRepaint(covariant _NativeWeatherBadgePointerArea oldDelegate) =>
      false;
}

class _WeatherAlertPolygonImage extends ChangeNotifier {
  static const _maxZoomDelta = 0.5;
  static const _zoomSettleTime = Duration(milliseconds: 160);
  static const _textureLimit = 4096;
  static const _pixelLimit = 4 * 1024 * 1024;
  final _paint = Paint()..filterQuality = FilterQuality.low;
  ui.Image? _image;
  Rect _bounds = Rect.zero;
  List<WeatherAlertMapItem>? _alerts;
  Crs? _crs;
  double? _zoom;
  double? _pixelRatio;
  double? _rescaledZoom;
  Timer? _settleTimer;
  int _asyncGeneration = 0;
  bool _asyncRendering = false;
  bool _disposed = false;

  bool draw(Canvas canvas, Rect viewport, _WeatherAlertPolygonPainter painter) {
    final camera = painter.camera;
    final zoom = camera.zoom;
    final anchorZoom = _zoom;
    final supportsRescale = camera.crs.runtimeType == Epsg3857;
    if (anchorZoom != null &&
        identical(_alerts, painter.alerts) &&
        _crs == camera.crs &&
        _pixelRatio == painter.pixelRatio) {
      final scale = camera.getZoomScale(zoom, anchorZoom);
      final coverage = Rect.fromPoints(
        _bounds.topLeft * scale,
        _bounds.bottomRight * scale,
      );
      final fullyCovers =
          coverage.left <= viewport.left &&
          coverage.top <= viewport.top &&
          coverage.right >= viewport.right &&
          coverage.bottom >= viewport.bottom;
      final canRescale =
          supportsRescale &&
          (anchorZoom - zoom).abs() <= _maxZoomDelta &&
          (_rescaledZoom != zoom || _settleTimer != null);
      if ((anchorZoom == zoom || canRescale) && fullyCovers) {
        if (anchorZoom != zoom) {
          _settleAt(zoom);
        } else {
          _cancelSettle();
        }
        _drawImage(canvas, coverage.shift(-viewport.topLeft));
        return true;
      }

      // Reuse the existing world-space mask while rasterizing the updated
      // viewport/zoom asynchronously so fast zoom/pan never stalls on toImageSync.
      if (supportsRescale && _image != null && coverage.overlaps(viewport)) {
        _drawImage(canvas, coverage.shift(-viewport.topLeft));
        _scheduleAsyncRaster(viewport, painter);
        return true;
      }
    }

    clear();
    final prepared = _recordScene(viewport, painter);
    if (prepared == null) return false;
    try {
      if (prepared.drawn) {
        _image = prepared.picture.toImageSync(prepared.width, prepared.height);
      }
    } finally {
      prepared.picture.dispose();
    }
    _alerts = painter.alerts;
    _crs = camera.crs;
    _zoom = zoom;
    _pixelRatio = painter.pixelRatio;
    _bounds = prepared.bounds;
    _drawImage(canvas, prepared.bounds.shift(-viewport.topLeft));
    return true;
  }

  ({ui.Picture picture, Rect bounds, int width, int height, bool drawn})?
  _recordScene(Rect viewport, _WeatherAlertPolygonPainter painter) {
    final camera = painter.camera;
    final zoom = camera.zoom;
    final ratio = painter.pixelRatio;
    final supportsRescale = camera.crs.runtimeType == Epsg3857;
    final expansion = supportsRescale
        ? camera.getZoomScale(zoom, zoom - _maxZoomDelta)
        : 1.0;
    final padded = Rect.fromCenter(
      center: viewport.center,
      width: viewport.width * expansion + 96,
      height: viewport.height * expansion + 96,
    );
    final left = (padded.left * ratio).floor() / ratio;
    final top = (padded.top * ratio).floor() / ratio;
    final width = ((padded.right - left) * ratio).ceil();
    final height = ((padded.bottom - top) * ratio).ceil();
    if (width <= 0 ||
        height <= 0 ||
        width > _textureLimit ||
        height > _textureLimit ||
        width * height > _pixelLimit) {
      return null;
    }

    final bounds = Rect.fromLTWH(left, top, width / ratio, height / ratio);
    final recorder = ui.PictureRecorder();
    final scene = Canvas(recorder)
      ..scale(ratio)
      ..translate(-left, -top);
    final drawn = painter.drawWorld(scene, bounds);
    final picture = recorder.endRecording();
    return (
      picture: picture,
      bounds: bounds,
      width: width,
      height: height,
      drawn: drawn,
    );
  }

  void _scheduleAsyncRaster(
    Rect viewport,
    _WeatherAlertPolygonPainter painter,
  ) {
    if (_asyncRendering || _disposed) return;
    final prepared = _recordScene(viewport, painter);
    if (prepared == null) return;
    if (!prepared.drawn) {
      prepared.picture.dispose();
      return;
    }
    _asyncRendering = true;
    final generation = ++_asyncGeneration;
    final alerts = painter.alerts;
    final crs = painter.camera.crs;
    final zoom = painter.camera.zoom;
    final ratio = painter.pixelRatio;
    prepared.picture
        .toImage(prepared.width, prepared.height)
        .then((newImage) {
          prepared.picture.dispose();
          if (_disposed || generation != _asyncGeneration) {
            newImage.dispose();
            return;
          }
          _asyncRendering = false;
          _cancelSettle();
          _image?.dispose();
          _image = newImage;
          _alerts = alerts;
          _crs = crs;
          _zoom = zoom;
          _pixelRatio = ratio;
          _bounds = prepared.bounds;
          notifyListeners();
        })
        .catchError((Object _) {
          prepared.picture.dispose();
          if (!_disposed && generation == _asyncGeneration) {
            _asyncRendering = false;
          }
        });
  }

  void _drawImage(Canvas canvas, Rect destination) {
    final image = _image;
    if (image == null) return;
    canvas.drawImageRect(
      image,
      Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
      destination,
      _paint,
    );
  }

  // This mask only contains warning fills, in world coordinates. It never
  // samples the basemap, labels or glass panels from an earlier frame.
  void _settleAt(double zoom) {
    if (_rescaledZoom == zoom) return;
    _settleTimer?.cancel();
    _rescaledZoom = zoom;
    _settleTimer = Timer(_zoomSettleTime, () {
      _settleTimer = null;
      notifyListeners();
    });
  }

  void _cancelSettle() {
    _settleTimer?.cancel();
    _settleTimer = null;
    _rescaledZoom = null;
  }

  void clear() {
    _asyncGeneration++;
    _asyncRendering = false;
    _cancelSettle();
    _image?.dispose();
    _image = null;
    _alerts = null;
    _crs = null;
    _zoom = null;
    _pixelRatio = null;
    _bounds = Rect.zero;
  }

  @override
  void dispose() {
    _disposed = true;
    clear();
    super.dispose();
  }
}

class _WeatherAlertPolygonPainter extends CustomPainter {
  static const _projectionZoom = 8.0;
  static final _ringProjections =
      Expando<({Crs crs, Rect bounds, Float64List? points})>();
  static final _scaledRings = Expando<({Crs crs, double zoom, Path path})>();
  final List<WeatherAlertMapItem> alerts;
  final MapCamera camera;
  final String? selectedAlertId;
  final _WeatherAlertPolygonImage image;
  final double pixelRatio;

  _WeatherAlertPolygonPainter({
    required this.alerts,
    required this.camera,
    required this.image,
    required this.pixelRatio,
    this.selectedAlertId,
  }) : super(repaint: image);

  @override
  void paint(Canvas canvas, Size size) {
    if (alerts.isEmpty) return;
    final origin = camera.pixelOrigin;
    final viewport = (Offset.zero & size).shift(origin);
    final cached = image.draw(canvas, viewport, this);
    if (cached && selectedAlertId == null) return;
    canvas.save();
    canvas.translate(-origin.dx, -origin.dy);
    final bounds = viewport.inflate(3);
    if (!cached) drawWorld(canvas, bounds);
    if (selectedAlertId != null) {
      drawWorld(canvas, bounds, highlightSelection: true);
    }
    canvas.restore();
  }

  bool drawWorld(
    Canvas canvas,
    Rect viewport, {
    bool highlightSelection = false,
  }) {
    final scale = camera.getZoomScale(camera.zoom, _projectionZoom);
    // EPSG:3857 applies zoom as a final multiplication by its world scale.
    // At zoom 8 that scale is a power of two, so rescaling the cached doubles
    // yields the same coordinates as projecting each vertex at the new zoom.
    final canRescaleProjection = camera.crs.runtimeType == Epsg3857;
    final unscaledViewport = Rect.fromPoints(
      viewport.topLeft / scale - const Offset(0.001, 0.001),
      viewport.bottomRight / scale + const Offset(0.001, 0.001),
    );
    var drawn = false;
    final fillPaint = Paint();
    final selectionStroke = highlightSelection
        ? (Paint()
            ..color = Colors.white
            ..strokeWidth = 2.5
            ..style = PaintingStyle.stroke)
        : null;

    for (final alert in alerts) {
      if (alert.polygons.isEmpty ||
          (highlightSelection && alert.id != selectedAlertId)) {
        continue;
      }
      fillPaint.color = alert.levelColor.withValues(
        alpha: highlightSelection ? 0.28 : 0.38,
      );

      for (final polygon in alert.polygons) {
        if (polygon.length < 3) continue;

        var extent = _ringProjections[polygon];
        if (extent == null || extent.crs != camera.crs) {
          final first = camera.projectAtZoom(polygon.first, _projectionZoom);
          final points = canRescaleProjection
              ? Float64List(polygon.length * 2)
              : null;
          if (points != null) {
            points[0] = first.dx;
            points[1] = first.dy;
          }
          var left = first.dx,
              right = first.dx,
              top = first.dy,
              bottom = first.dy;
          for (var i = 1; i < polygon.length; i++) {
            final point = camera.projectAtZoom(polygon[i], _projectionZoom);
            if (points != null) {
              points[2 * i] = point.dx;
              points[2 * i + 1] = point.dy;
            }
            left = math.min(left, point.dx);
            right = math.max(right, point.dx);
            top = math.min(top, point.dy);
            bottom = math.max(bottom, point.dy);
          }
          extent = (
            crs: camera.crs,
            bounds: Rect.fromLTRB(left, top, right, bottom),
            points: points,
          );
          _ringProjections[polygon] = extent;
        }
        if (!unscaledViewport.overlaps(extent.bounds)) continue;
        var scaled = _scaledRings[polygon];
        if (scaled == null ||
            scaled.crs != camera.crs ||
            scaled.zoom != camera.zoom) {
          final projected = extent.points;
          final vertices = List<Offset>.generate(
            polygon.length,
            projected == null
                ? (i) => camera.projectAtZoom(polygon[i], camera.zoom)
                : (i) => Offset(
                    projected[2 * i] * scale,
                    projected[2 * i + 1] * scale,
                  ),
            growable: false,
          );
          final path = Path()..addPolygon(vertices, true);
          scaled = (crs: camera.crs, zoom: camera.zoom, path: path);
          _scaledRings[polygon] = scaled;
        }
        canvas.drawPath(scaled.path, fillPaint);
        if (selectionStroke != null) {
          canvas.drawPath(scaled.path, selectionStroke);
        }
        drawn = true;
      }
    }
    return drawn;
  }

  @override
  bool shouldRepaint(covariant _WeatherAlertPolygonPainter oldDelegate) {
    return oldDelegate.selectedAlertId != selectedAlertId ||
        oldDelegate.camera != camera ||
        oldDelegate.alerts != alerts ||
        oldDelegate.pixelRatio != pixelRatio;
  }
}

/// Standalone version of the upper-left symbol in the map badge.
class WeatherAlertSymbolPainter extends CustomPainter {
  const WeatherAlertSymbolPainter(this.kind, this.color);

  final WeatherAlertBadgeKind kind;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    _WeatherAlertSingleBadgePainter._drawHazardSymbol(
      canvas,
      Offset.zero & size,
      kind,
      color,
      const Color(0xFFE2E4E8),
      size.shortestSide / 16,
    );
  }

  @override
  bool shouldRepaint(WeatherAlertSymbolPainter oldDelegate) =>
      kind != oldDelegate.kind || color != oldDelegate.color;
}

class _WeatherAlertSingleBadgePainter extends CustomPainter {
  final WeatherAlertMapItem alert;
  final double scale;
  final bool isSelected;

  _WeatherAlertSingleBadgePainter({
    required this.alert,
    required this.scale,
    required this.isSelected,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width / 2;
    final cy = size.height / 2;
    _drawStandardCmaAlertBadge(
      canvas,
      cx,
      cy,
      alert,
      scale,
      isSelected: isSelected,
    );
  }

  @override
  bool shouldRepaint(covariant _WeatherAlertSingleBadgePainter oldDelegate) {
    return oldDelegate.alert != alert ||
        oldDelegate.scale != scale ||
        oldDelegate.isSelected != isSelected;
  }

  /// 绘制国家标准 GB/T 28564-2012 40×36 四宫格气象灾害预警徽章
  static void _drawStandardCmaAlertBadge(
    Canvas canvas,
    double cx,
    double cy,
    WeatherAlertMapItem alert,
    double scale, {
    bool isSelected = false,
  }) {
    final w = 40.0 * scale;
    final h = 36.0 * scale;
    final rect = Rect.fromCenter(center: Offset(cx, cy), width: w, height: h);
    final rrect = RRect.fromRectAndRadius(rect, Radius.circular(3.0 * scale));

    final levelColor = alert.levelColor;
    final textColor = alert.onLevelTextColor;
    final frameBorderColor = isSelected
        ? Colors.white
        : const Color(0xFF3F444E);

    // 1. 整体投影阴影（选中时高亮光晕）
    final shadowPaint = Paint()
      ..color = isSelected
          ? levelColor.withValues(alpha: 0.8)
          : Colors.black.withValues(alpha: 0.5)
      ..maskFilter = MaskFilter.blur(
        BlurStyle.normal,
        (isSelected ? 6.0 : 2.5) * scale,
      );
    canvas.drawRRect(
      rrect.shift(Offset(0, (isSelected ? 0 : 1.2) * scale)),
      shadowPaint,
    );

    // 2. 切割圆角区域并在内部绘制 4 个象限
    canvas.save();
    canvas.clipRRect(rrect);

    final splitX = rect.left + w * 0.52;
    final splitY = rect.top + h * 0.65;

    // 【象限 1：左上 - 图形符号区（浅银灰色背景）】
    final q1Rect = Rect.fromLTRB(rect.left, rect.top, splitX, splitY);
    final q1Background = alert.signalLevel == '白色'
        ? const Color(0xFF48535F)
        : const Color(0xFFE2E4E8);
    final q1Paint = Paint()..color = q1Background;
    canvas.drawRect(q1Rect, q1Paint);

    // 绘制灾害几何图形符号
    final badge = alert.badgeSpec!;
    _drawHazardSymbol(
      canvas,
      q1Rect,
      badge.kind,
      levelColor,
      q1Background,
      scale,
    );

    // 【象限 2：右上 - 竖排中文名称区（等级色背景）】
    final q2Rect = Rect.fromLTRB(splitX, rect.top, rect.right, splitY);
    final q2Paint = Paint()..color = levelColor;
    canvas.drawRect(q2Rect, q2Paint);

    final chars = alert.verticalChineseChars;
    final chineseStyle = TextStyle(
      color: textColor,
      fontWeight: FontWeight.w900,
      fontFamily: 'RQWeatherAlertHan',
      fontFamilyFallback: const [
        'Noto Sans CJK SC',
        'Noto Sans SC',
        'Microsoft YaHei',
        'PingFang SC',
        'MPLUSRounded1c',
      ],
      height: 1,
    );
    final sandstorm = badge.kind == WeatherAlertBadgeKind.sandstorm;
    final q2Text = q2Rect.deflate((sandstorm ? .75 : 1.1) * scale);
    if (chars.length >= 3 && !q2Text.isEmpty) {
      _paintBadgeChineseTitle(
        canvas,
        q2Text,
        chars,
        chineseStyle,
        scale,
        wideGlyphs: sandstorm,
      );
    } else if (chars.isNotEmpty && !q2Text.isEmpty) {
      final lineGap = math.min(
        0.75 * scale,
        q2Text.height / chars.length * .16,
      );
      final glyphFontSize = math.min(
        8.8 * scale,
        (q2Text.height - lineGap * (chars.length - 1)) / chars.length,
      );
      final glyphs = [
        for (final c in chars)
          _badgeTextPainter(c, chineseStyle.copyWith(fontSize: glyphFontSize)),
      ];
      _paintBadgeTextLines(canvas, q2Text, glyphs, lineGap: lineGap);
      for (final glyph in glyphs) {
        glyph.dispose();
      }
    }

    // 【象限 3：左下 - 单字等级区（等级色背景）】
    final q3Rect = Rect.fromLTRB(
      rect.left,
      splitY,
      splitX * 0.95 + rect.left * 0.05,
      rect.bottom,
    );
    canvas.drawRect(q3Rect, Paint()..color = levelColor);
    final levelGlyph = _badgeTextPainter(
      alert.levelSingleChar,
      chineseStyle.copyWith(fontSize: 7.8 * scale),
    );
    _paintBadgeTextLines(canvas, q3Rect.deflate(1.1 * scale), [levelGlyph]);
    levelGlyph.dispose();

    // 【象限 4：右下 - 英文全称区（等级色背景）】
    final q4Rect = Rect.fromLTRB(q3Rect.right, splitY, rect.right, rect.bottom);
    canvas.drawRect(q4Rect, Paint()..color = levelColor);
    _paintEnglishBadgeText(
      canvas,
      q4Rect.deflate(1.0 * scale),
      alert.englishName,
      TextStyle(
        color: textColor,
        fontSize: 5.4 * scale,
        fontWeight: FontWeight.w900,
        fontFamily: 'JetBrainsMono',
        fontFamilyFallback: const ['sans-serif'],
        letterSpacing: -0.15 * scale,
        height: 1,
      ),
    );

    // 绘制内部分割线
    final gridLinePaint = Paint()
      ..color = frameBorderColor
      ..strokeWidth = (isSelected ? 1.4 : 1.0) * scale
      ..style = PaintingStyle.stroke;

    canvas.drawLine(
      Offset(splitX, rect.top),
      Offset(splitX, splitY),
      gridLinePaint,
    );
    canvas.drawLine(
      Offset(rect.left, splitY),
      Offset(rect.right, splitY),
      gridLinePaint,
    );
    canvas.drawLine(
      Offset(q3Rect.right, splitY),
      Offset(q3Rect.right, rect.bottom),
      gridLinePaint,
    );

    canvas.restore();

    // 3. 绘制外部边框
    final framePaint = Paint()
      ..color = frameBorderColor
      ..strokeWidth = (isSelected ? 2.0 : 1.3) * scale
      ..style = PaintingStyle.stroke;
    canvas.drawRRect(rrect, framePaint);
  }

  static void _paintBadgeChineseTitle(
    Canvas canvas,
    Rect box,
    List<String> glyphs,
    TextStyle style,
    double scale, {
    bool wideGlyphs = false,
  }) {
    final cells = layoutWeatherAlertBadgeTitle(
      glyphs,
      box,
      scale,
      gapRatio: wideGlyphs ? .26 : .55,
    );
    if (cells.isEmpty) return;
    var fontSize = 8.8 * scale;
    for (final cell in cells) {
      fontSize = math.min(
        fontSize,
        math.min(cell.bounds.width, cell.bounds.height),
      );
    }
    final painters = [
      for (final cell in cells)
        _badgeTextPainter(cell.glyph, style.copyWith(fontSize: fontSize)),
    ];
    var fit = 1.0;
    for (var i = 0; i < cells.length; i++) {
      fit = math.min(fit, _badgeFit(cells[i].bounds, [painters[i]]));
    }
    canvas.save();
    canvas.clipRect(box);
    for (var i = 0; i < cells.length; i++) {
      final p = painters[i];
      canvas.save();
      final center = cells[i].bounds.center;
      canvas.translate(center.dx, center.dy);
      final widthStretch = wideGlyphs
          ? math.min(1.22, cells[i].bounds.width / (p.width * fit))
          : 1.0;
      canvas.scale(fit * widthStretch, fit);
      p.paint(canvas, Offset(-p.width / 2, -p.height / 2));
      canvas.restore();
      p.dispose();
    }
    canvas.restore();
  }

  static TextPainter _badgeTextPainter(String text, TextStyle style) =>
      TextPainter(
        text: TextSpan(text: text, style: style),
        textDirection: TextDirection.ltr,
        locale: const Locale('zh', 'CN'),
        maxLines: 1,
      )..layout();

  static double _badgeFit(
    Rect box,
    List<TextPainter> lines, {
    double lineGap = 0,
  }) {
    final width = lines.fold<double>(0, (w, p) => math.max(w, p.width));
    final height =
        lines.fold<double>(0, (h, p) => h + p.height) +
        lineGap * (lines.length - 1);
    if (width <= 0 || height <= 0 || box.isEmpty) return 0;
    return math.min(1.0, math.min(box.width / width, box.height / height));
  }

  static void _paintBadgeTextLines(
    Canvas canvas,
    Rect box,
    List<TextPainter> lines, {
    double lineGap = 0,
  }) {
    final fit = _badgeFit(box, lines, lineGap: lineGap);
    if (fit <= 0) return;
    final totalHeight =
        lines.fold<double>(0, (h, p) => h + p.height) +
        lineGap * (lines.length - 1);
    canvas.save();
    // Guard the quadrant after measuring, rather than relying on clipping to fit.
    canvas.clipRect(box.inflate(0.35));
    canvas.translate(box.center.dx, box.center.dy);
    canvas.scale(fit);
    var top = -totalHeight / 2;
    for (final line in lines) {
      line.paint(canvas, Offset(-line.width / 2, top));
      top += line.height + lineGap;
    }
    canvas.restore();
  }

  static void _paintEnglishBadgeText(
    Canvas canvas,
    Rect box,
    String text,
    TextStyle style,
  ) {
    final words = text.trim().split(RegExp(r'\s+'));
    if (words.isEmpty || words.first.isEmpty) return;
    var best = [_badgeTextPainter(words.join(' '), style)];
    var bestFit = _badgeFit(box, best);
    // Prefer complete whole words on two lines when that gives larger text.
    for (var i = 1; i < words.length; i++) {
      final candidate = [
        _badgeTextPainter(words.take(i).join(' '), style),
        _badgeTextPainter(words.skip(i).join(' '), style),
      ];
      final fit = _badgeFit(box, candidate);
      if (fit > bestFit) {
        for (final p in best) {
          p.dispose();
        }
        best = candidate;
        bestFit = fit;
      } else {
        for (final p in candidate) {
          p.dispose();
        }
      }
    }
    _paintBadgeTextLines(canvas, box, best);
    for (final p in best) {
      p.dispose();
    }
  }

  /// 绘制气象国标几何图案符号
  static void _drawHazardSymbol(
    Canvas canvas,
    Rect bounds,
    WeatherAlertBadgeKind kind,
    Color levelColor,
    Color fieldColor,
    double scale,
  ) {
    if (paintWeatherAlertSpecialPictogram(
      canvas,
      bounds,
      kind,
      levelColor,
      fieldColor,
      scale,
    )) {
      return;
    }
    final cx = bounds.center.dx;
    final cy = bounds.center.dy;
    final symbolPaint = Paint()
      ..color = levelColor
      ..isAntiAlias = true
      ..style = PaintingStyle.fill;

    if (kind == WeatherAlertBadgeKind.fog) {
      // 大雾/霾：3 条水平圆角横杠（完全对齐国标与截图）
      final barW = 12.0 * scale;
      final barH = 2.4 * scale;
      final barGap = 1.8 * scale;
      final totalH = 3 * barH + 2 * barGap;
      final startY = cy - totalH / 2;

      for (var i = 0; i < 3; i++) {
        final r = RRect.fromRectAndRadius(
          Rect.fromLTWH(
            cx - barW / 2,
            startY + i * (barH + barGap),
            barW,
            barH,
          ),
          Radius.circular(1.2 * scale),
        );
        canvas.drawRRect(r, symbolPaint);
      }
    } else if (kind == WeatherAlertBadgeKind.lightning) {
      // 雷电：闪电折线
      final boltPath = ui.Path()
        ..moveTo(cx + 1.5 * scale, cy - 7.5 * scale)
        ..lineTo(cx - 4.5 * scale, cy + 0.5 * scale)
        ..lineTo(cx - 0.5 * scale, cy + 0.5 * scale)
        ..lineTo(cx - 3.5 * scale, cy + 8.0 * scale)
        ..lineTo(cx + 4.5 * scale, cy - 0.5 * scale)
        ..lineTo(cx + 0.5 * scale, cy - 0.5 * scale)
        ..close();
      canvas.drawPath(boltPath, symbolPaint);
    } else if (kind == WeatherAlertBadgeKind.rain) {
      // 暴雨/大雨：雨云 + 雨滴
      final cloudPath = ui.Path()
        ..addOval(
          Rect.fromCircle(
            center: Offset(cx - 2.5 * scale, cy - 2.5 * scale),
            radius: 3.5 * scale,
          ),
        )
        ..addOval(
          Rect.fromCircle(
            center: Offset(cx + 2.5 * scale, cy - 2.0 * scale),
            radius: 4.2 * scale,
          ),
        )
        ..addRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(
              cx - 5.5 * scale,
              cy - 3.0 * scale,
              11.0 * scale,
              4.5 * scale,
            ),
            Radius.circular(2.0 * scale),
          ),
        );
      canvas.drawPath(cloudPath, symbolPaint);

      // 下方雨滴线
      final dropPaint = Paint()
        ..color = levelColor
        ..strokeWidth = 1.3 * scale
        ..strokeCap = StrokeCap.round
        ..style = PaintingStyle.stroke;
      canvas.drawLine(
        Offset(cx - 3.5 * scale, cy + 3.0 * scale),
        Offset(cx - 4.5 * scale, cy + 6.5 * scale),
        dropPaint,
      );
      canvas.drawLine(
        Offset(cx, cy + 3.0 * scale),
        Offset(cx - 1.0 * scale, cy + 6.5 * scale),
        dropPaint,
      );
      canvas.drawLine(
        Offset(cx + 3.5 * scale, cy + 3.0 * scale),
        Offset(cx + 2.5 * scale, cy + 6.5 * scale),
        dropPaint,
      );
    } else if (kind == WeatherAlertBadgeKind.snow) {
      // 雪/结冰：六角雪花
      final snowPaint = Paint()
        ..color = levelColor
        ..strokeWidth = 1.3 * scale
        ..strokeCap = StrokeCap.round
        ..style = PaintingStyle.stroke;
      for (var i = 0; i < 3; i++) {
        final rad = i * math.pi / 3;
        final cosV = math.cos(rad) * 6.0 * scale;
        final sinV = math.sin(rad) * 6.0 * scale;
        canvas.drawLine(
          Offset(cx - cosV, cy - sinV),
          Offset(cx + cosV, cy + sinV),
          snowPaint,
        );
      }
    } else {
      assert(false, 'Unimplemented catalog pictogram: $kind');
    }
  }
}

/// 预警详细信息浮动卡片（高质感毛玻璃风格）
class _WeatherAlertPopupCard extends StatefulWidget {
  final WeatherAlertMapItem alert;
  final VoidCallback onClose;

  const _WeatherAlertPopupCard({required this.alert, required this.onClose});

  @override
  State<_WeatherAlertPopupCard> createState() => _WeatherAlertPopupCardState();
}

class _WeatherAlertPopupCardState extends State<_WeatherAlertPopupCard> {
  late Future<WeatherAlertDetail?> _detailFuture;
  bool _isCloseHovered = false;
  bool _isCopyHovered = false;
  bool _isDetailHovered = false;

  @override
  void initState() {
    super.initState();
    _detailFuture = ChinaWeatherAlertMapService().fetchAlertDetail(
      widget.alert.fileId,
    );
  }

  @override
  void didUpdateWidget(covariant _WeatherAlertPopupCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.alert.fileId != widget.alert.fileId) {
      _detailFuture = ChinaWeatherAlertMapService().fetchAlertDetail(
        widget.alert.fileId,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final alert = widget.alert;
    final levelColor = alert.levelColor;

    return Material(
      color: Colors.transparent,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(14),
        child: BackdropFilter(
          filter: ui.ImageFilter.blur(sigmaX: 18, sigmaY: 18),
          child: Container(
            decoration: BoxDecoration(
              // 统一通透毛玻璃底色与精细半透描边
              color: const Color(0x990F1422),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(
                color: Colors.white.withValues(alpha: 0.15),
                width: 1.0,
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.45),
                  blurRadius: 18,
                  offset: const Offset(0, 6),
                ),
              ],
            ),
            padding: const EdgeInsets.all(14),
            child: FutureBuilder<WeatherAlertDetail?>(
              future: _detailFuture,
              builder: (context, snapshot) {
                final detail = snapshot.data;
                final content = detail?.issueContent.isNotEmpty == true
                    ? detail!.issueContent
                    : alert.title;
                final timeText = detail?.issueTime.isNotEmpty == true
                    ? detail!.issueTime
                    : '最新生效中';
                final isLoading =
                    snapshot.connectionState == ConnectionState.waiting;

                return Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // 头部栏：等级标签 + 地区 + 高灵敏度大触控关闭按键
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 3.5,
                          ),
                          decoration: BoxDecoration(
                            color: levelColor.withValues(alpha: 0.20),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: levelColor.withValues(alpha: 0.70),
                              width: 0.8,
                            ),
                          ),
                          child: Text(
                            '${alert.signalType} · ${alert.signalLevel}',
                            style: TextStyle(
                              color: levelColor,
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              letterSpacing: 0.2,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            alert.areaName,
                            style: const TextStyle(
                              color: Colors.white70,
                              fontSize: 12.5,
                              fontWeight: FontWeight.w500,
                            ),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        // 独立高灵敏关闭按键（30x30 大点击命中区）
                        MouseRegion(
                          cursor: SystemMouseCursors.click,
                          onEnter: (_) =>
                              setState(() => _isCloseHovered = true),
                          onExit: (_) =>
                              setState(() => _isCloseHovered = false),
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: widget.onClose,
                            child: AnimatedContainer(
                              duration: const Duration(milliseconds: 120),
                              width: 30,
                              height: 30,
                              decoration: BoxDecoration(
                                color: _isCloseHovered
                                    ? Colors.white.withValues(alpha: 0.25)
                                    : Colors.white.withValues(alpha: 0.09),
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: _isCloseHovered
                                      ? Colors.white.withValues(alpha: 0.45)
                                      : Colors.white.withValues(alpha: 0.18),
                                  width: 0.8,
                                ),
                              ),
                              child: const Center(
                                child: Icon(
                                  Icons.close_rounded,
                                  size: 16,
                                  color: Colors.white,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    // 时间信息行
                    Row(
                      children: [
                        const Icon(
                          Icons.schedule_rounded,
                          size: 12.5,
                          color: Colors.white54,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          '发布时间：$timeText',
                          style: const TextStyle(
                            color: Colors.white54,
                            fontSize: 11.5,
                          ),
                        ),
                        if (isLoading) ...[
                          const SizedBox(width: 8),
                          SizedBox(
                            width: 10,
                            height: 10,
                            child: CircularProgressIndicator(
                              strokeWidth: 1.5,
                              color: levelColor,
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 10),
                    // 细分隔线
                    Container(
                      height: 0.8,
                      color: Colors.white.withValues(alpha: 0.10),
                    ),
                    const SizedBox(height: 10),
                    // 预警完整正文（无多余嵌套容器，直接呈现完整文字）
                    Container(
                      constraints: const BoxConstraints(maxHeight: 220),
                      child: SingleChildScrollView(
                        physics: const BouncingScrollPhysics(),
                        child: SelectableText(
                          content,
                          style: const TextStyle(
                            color: Color(0xFFF1F5F9),
                            fontSize: 13,
                            height: 1.52,
                            letterSpacing: 0.2,
                          ),
                        ),
                      ),
                    ),
                    if (detail?.relieveTime.isNotEmpty == true) ...[
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          const Icon(
                            Icons.timer_off_outlined,
                            size: 12,
                            color: Colors.white38,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            '预计解除：${detail!.relieveTime}',
                            style: const TextStyle(
                              color: Colors.white38,
                              fontSize: 11,
                            ),
                          ),
                        ],
                      ),
                    ],
                    const SizedBox(height: 12),
                    // 底部操作按钮栏
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        MouseRegion(
                          cursor: SystemMouseCursors.click,
                          onEnter: (_) => setState(() => _isCopyHovered = true),
                          onExit: (_) => setState(() => _isCopyHovered = false),
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: () {
                              final messenger = ScaffoldMessenger.maybeOf(
                                context,
                              );
                              final textToCopy =
                                  detail?.issueContent.isNotEmpty == true
                                  ? detail!.issueContent
                                  : alert.title;
                              Clipboard.setData(
                                ClipboardData(text: textToCopy),
                              );
                              messenger?.showSnackBar(
                                const SnackBar(
                                  content: Text('预警信息已复制到剪贴板'),
                                  duration: Duration(seconds: 2),
                                  behavior: SnackBarBehavior.floating,
                                ),
                              );
                            },
                            child: AnimatedContainer(
                              duration: const Duration(milliseconds: 150),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 11,
                                vertical: 6,
                              ),
                              decoration: BoxDecoration(
                                color: _isCopyHovered
                                    ? Colors.white.withValues(alpha: 0.16)
                                    : Colors.white.withValues(alpha: 0.07),
                                borderRadius: BorderRadius.circular(8),
                                border: Border.all(
                                  color: _isCopyHovered
                                      ? Colors.white.withValues(alpha: 0.30)
                                      : Colors.white.withValues(alpha: 0.14),
                                  width: 0.8,
                                ),
                              ),
                              child: const Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.content_copy_rounded,
                                    size: 12,
                                    color: Colors.white70,
                                  ),
                                  SizedBox(width: 5),
                                  Text(
                                    '复制内容',
                                    style: TextStyle(
                                      color: Colors.white70,
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w500,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        MouseRegion(
                          cursor: SystemMouseCursors.click,
                          onEnter: (_) =>
                              setState(() => _isDetailHovered = true),
                          onExit: (_) =>
                              setState(() => _isDetailHovered = false),
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: () async {
                              final url =
                                  detail?.detailWebUrl ??
                                  'http://www.weather.com.cn/alarm/newalarmcontent.shtml?file=${alert.fileId}';
                              final uri = Uri.parse(url);
                              if (await canLaunchUrl(uri)) {
                                await launchUrl(
                                  uri,
                                  mode: LaunchMode.externalApplication,
                                );
                              }
                            },
                            child: AnimatedContainer(
                              duration: const Duration(milliseconds: 150),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 6,
                              ),
                              decoration: BoxDecoration(
                                color: _isDetailHovered
                                    ? levelColor.withValues(alpha: 0.30)
                                    : levelColor.withValues(alpha: 0.18),
                                borderRadius: BorderRadius.circular(8),
                                border: Border.all(
                                  color: _isDetailHovered
                                      ? levelColor.withValues(alpha: 0.90)
                                      : levelColor.withValues(alpha: 0.65),
                                  width: 0.8,
                                ),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.open_in_new_rounded,
                                    size: 12,
                                    color: levelColor,
                                  ),
                                  const SizedBox(width: 5),
                                  Text(
                                    '官方详情 >',
                                    style: TextStyle(
                                      color: levelColor,
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
