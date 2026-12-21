import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';

import '../../models/quake_message.dart';
import '../../models/cmt_catalog.dart';
import 'fssn_cmt_layer.dart';
import '../../core/calculator.dart';
import '../../core/utils/world_wrap.dart';
import 'station_gpu_overlay_layers.dart';
import 'vector_basemap_gpu_overlays.dart';

/// 历史地震标记图层
///
/// 该组件负责在地图上显示历史地震事件的标记。
/// 用于在地图上标记已发生的地震位置，便于用户查看历史地震分布。
///
/// 主要功能：
/// - 显示震中位置的十字标记
/// - 显示震级标签
/// - 标记具有发光效果增强可见性
///
/// 与QuakeWaveLayer的区别：
/// - HistoryMarkerLayer: 静态标记，用于历史地震
/// - QuakeWaveLayer: 动态动画，用于当前地震波传播
class HistoryMarkerLayer extends StatelessWidget {
  /// 地震事件数据
  /// 包含震中坐标和震级信息
  final QuakeMessage? event;

  const HistoryMarkerLayer({super.key, required this.event});

  @override
  Widget build(BuildContext context) {
    if (event == null) return const SizedBox.shrink();
    if (!QuakeCalculator.isUsableMapCoordinate(
      event!.latitude,
      event!.longitude,
    )) {
      return const SizedBox.shrink();
    }

    if (cmtCatalogSources.containsValue(event!.source)) {
      return FssnCmtLayer(markers: [FssnCmtMarker.fromQuakeMessage(event!)]);
    }

    final e = event!;
    final isPlum =
        !e.isInfoEvent &&
        e.isAssumption &&
        const {
          QuakeSourceType.wolfx,
          QuakeSourceType.jma_fan,
        }.contains(e.source);
    final label = _resolveHistoryLabel(
      magnitude: e.magnitude,
      infoTypeName: e.infoTypeName,
      isPlum: isPlum,
    );
    if (VectorBasemapGpuOverlayScope.useNativeLayersOf(context)) {
      final spriteSize = _historyMarkerSpriteSize(label);
      return GpuBadgeMarkerLayer(
        slot: VectorBasemapGpuLayerSlot.eventMarkers,
        markers: [
          GpuBadgeMarker(
            coordinate: LatLng(e.latitude, e.longitude),
            spriteKey: 'hist_x_${label.hashCode}_${label.length}',
            logicalSize: spriteSize,
            sortKey: 100.0,
            paintSprite: (canvas, size) =>
                _paintHistoryMarkerSprite(canvas, size, label: label),
          ),
        ],
        fallbackBuilder: (_) => const SizedBox.shrink(),
      );
    }
    return _buildCpuFallback(e, isPlum);
  }

  Widget _buildCpuFallback(QuakeMessage e, bool isPlum) {
    return Builder(
      builder: (innerContext) {
        final camera = MapCamera.of(innerContext);
        return Stack(
          children: [
            CustomPaint(
              painter: HistoryCrossPainter(
                latitude: e.latitude,
                longitude: e.longitude,
                magnitude: e.magnitude,
                infoTypeName: e.infoTypeName,
                isPlum: isPlum,
                camera: camera,
              ),
              size: Size.infinite,
            ),
          ],
        );
      },
    );
  }

  static String _resolveHistoryLabel({
    required double magnitude,
    String? infoTypeName,
    required bool isPlum,
  }) {
    final title = infoTypeName?.trim() ?? '';
    final isForeignVolcano = title.contains('遠地噴火');
    final isForeign = title.contains('遠地地震') || title.contains('海外');
    if (isPlum) return 'PLUM所得假定震源';
    if (isForeignVolcano) return '遠地噴火に関する情報';
    if (isForeign) return '遠地地震に関する情報';
    if (magnitude < 0) return '規模 調査中';
    return 'M${magnitude.toStringAsFixed(1)}';
  }

  static Size _historyMarkerSpriteSize(String label) {
    final tp = TextPainter(
      text: TextSpan(
        text: label,
        style: const TextStyle(
          color: Colors.white,
          fontSize: 11,
          fontWeight: FontWeight.bold,
          shadows: [Shadow(color: Colors.black87, blurRadius: 4)],
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    final halfW = (tp.width / 2 + 8).clamp(24.0, 140.0);
    tp.dispose();
    // Symmetrical height around crosshair center so IconAnchor.center aligns
    // the red X + white dot to the exact epicenter coordinate.
    return Size(halfW * 2, 76.0);
  }

  static void _paintHistoryMarkerSprite(
    Canvas canvas,
    Size size, {
    required String label,
  }) {
    final center = Offset(size.width / 2, size.height / 2);
    final glowPaint = Paint()
      ..color = Colors.red.withValues(alpha: 0.25)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 8.0
      ..strokeCap = StrokeCap.round;
    const gs = 16.0;
    canvas.drawLine(
      Offset(center.dx - gs, center.dy - gs),
      Offset(center.dx + gs, center.dy + gs),
      glowPaint,
    );
    canvas.drawLine(
      Offset(center.dx + gs, center.dy - gs),
      Offset(center.dx - gs, center.dy + gs),
      glowPaint,
    );
    final crossPaint = Paint()
      ..color = Colors.red
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.5
      ..strokeCap = StrokeCap.round;
    const cs = 14.0;
    canvas.drawLine(
      Offset(center.dx - cs, center.dy - cs),
      Offset(center.dx + cs, center.dy + cs),
      crossPaint,
    );
    canvas.drawLine(
      Offset(center.dx + cs, center.dy - cs),
      Offset(center.dx - cs, center.dy + cs),
      crossPaint,
    );
    canvas.drawCircle(center, 3.0, Paint()..color = Colors.white);

    final tp = TextPainter(
      text: TextSpan(
        text: label,
        style: const TextStyle(
          color: Colors.white,
          fontSize: 11,
          fontWeight: FontWeight.bold,
          shadows: [Shadow(color: Colors.black87, blurRadius: 4)],
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    final labelX = center.dx - tp.width / 2;
    final labelY = center.dy - 30;
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(labelX - 4, labelY - 2, tp.width + 8, tp.height + 4),
        const Radius.circular(3),
      ),
      Paint()..color = Colors.black.withValues(alpha: 0.7),
    );
    tp.paint(canvas, Offset(labelX, labelY));
    tp.dispose();
  }
}

/// 历史地震十字标记绘制器
///
/// 负责在Canvas上绘制历史地震的震中标记
class HistoryCrossPainter extends CustomPainter {
  /// 震中纬度
  final double latitude;

  /// 震中经度
  final double longitude;

  /// 地震震级
  final double magnitude;

  /// 情报标题类型
  final String? infoTypeName;
  final bool isPlum;

  /// 地图相机对象
  /// 用于坐标转换
  final MapCamera camera;

  HistoryCrossPainter({
    required this.latitude,
    required this.longitude,
    required this.magnitude,
    this.infoTypeName,
    this.isPlum = false,
    required this.camera,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final centerLatLng = WorldWrap.latLngClosestToCamera(
      LatLng(latitude, longitude),
      camera,
    );
    final center = camera.getOffsetFromOrigin(centerLatLng);

    if (center.dx < -200 ||
        center.dx > size.width + 200 ||
        center.dy < -200 ||
        center.dy > size.height + 200) {
      return;
    }

    _drawGlow(canvas, center);
    _drawCrosshair(canvas, center);
    _drawLabel(canvas, center);
  }

  /// 绘制发光效果
  ///
  /// 在十字标记周围添加发光效果
  /// 增强标记的可见性
  void _drawGlow(Canvas canvas, Offset center) {
    final glowPaint = Paint()
      ..color = Colors.red.withValues(alpha: 0.25)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 8.0
      ..strokeCap = StrokeCap.round;

    final s = 16.0;
    canvas.drawLine(
      Offset(center.dx - s, center.dy - s),
      Offset(center.dx + s, center.dy + s),
      glowPaint,
    );
    canvas.drawLine(
      Offset(center.dx + s, center.dy - s),
      Offset(center.dx - s, center.dy + s),
      glowPaint,
    );
  }

  /// 绘制十字标记
  ///
  /// 使用红色十字标记震中位置
  /// 中心添加白色圆点增强定位精度
  void _drawCrosshair(Canvas canvas, Offset center) {
    final paint = Paint()
      ..color = Colors.red
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.5
      ..strokeCap = StrokeCap.round;

    final s = 14.0;
    canvas.drawLine(
      Offset(center.dx - s, center.dy - s),
      Offset(center.dx + s, center.dy + s),
      paint,
    );
    canvas.drawLine(
      Offset(center.dx + s, center.dy - s),
      Offset(center.dx - s, center.dy + s),
      paint,
    );

    final dotPaint = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.fill;
    canvas.drawCircle(center, 3.0, dotPaint);
  }

  /// 绘制震级标签
  ///
  /// 在震中上方显示震级信息
  void _drawLabel(Canvas canvas, Offset center) {
    final title = infoTypeName?.trim() ?? '';
    final isForeignVolcano = title.contains('遠地噴火');
    final isForeign = title.contains('遠地地震') || title.contains('海外');
    String label;
    if (isPlum) {
      label = 'PLUM所得假定震源';
    } else if (isForeignVolcano) {
      label = '遠地噴火に関する情報';
    } else if (isForeign) {
      label = '遠地地震に関する情報';
    } else if (magnitude < 0) {
      label = '規模 調査中';
    } else {
      label = 'M${magnitude.toStringAsFixed(1)}';
    }
    final bgPaint = Paint()
      ..color = Colors.black.withValues(alpha: 0.7)
      ..style = PaintingStyle.fill;

    final textPainter = TextPainter(
      text: TextSpan(
        text: label,
        style: const TextStyle(
          color: Colors.white,
          fontSize: 11,
          fontWeight: FontWeight.bold,
          shadows: [Shadow(color: Colors.black87, blurRadius: 4)],
        ),
      ),
      textDirection: TextDirection.ltr,
    );
    textPainter.layout();

    final labelX = center.dx - textPainter.width / 2;
    final labelY = center.dy - 30;

    final bgRect = RRect.fromRectAndRadius(
      Rect.fromLTWH(
        labelX - 4,
        labelY - 2,
        textPainter.width + 8,
        textPainter.height + 4,
      ),
      const Radius.circular(3),
    );
    canvas.drawRRect(bgRect, bgPaint);

    textPainter.paint(canvas, Offset(labelX, labelY));
    textPainter.dispose();
  }

  @override
  bool shouldRepaint(covariant HistoryCrossPainter oldDelegate) {
    return oldDelegate.latitude != latitude ||
        oldDelegate.longitude != longitude ||
        oldDelegate.magnitude != magnitude ||
        oldDelegate.infoTypeName != infoTypeName ||
        oldDelegate.camera.center != camera.center ||
        oldDelegate.camera.zoom != camera.zoom ||
        oldDelegate.camera.rotation != camera.rotation ||
        oldDelegate.camera.nonRotatedSize != camera.nonRotatedSize;
  }
}
