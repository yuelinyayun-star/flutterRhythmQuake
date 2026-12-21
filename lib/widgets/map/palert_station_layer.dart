import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';

import '../../services/sources/palert_detection_grid.dart';
import '../../services/sources/palert_service.dart';
import '../../services/sources/native_station_display.dart';
import 'ka_shindo_marker_style.dart';
import 'map_style_zoom.dart';
import 'station_dot_painter_layer.dart';
import 'station_gpu_overlay_layers.dart';

class PAlertStationLayer extends StatelessWidget {
  final List<PAlertStation> stations;
  final bool displayShindo0;
  final List<PAlertDetectionGridCell> detectionGridCells;
  final bool hideGrid;
  final bool blinkOn;
  final ValueListenable<bool>? blinkListenable;
  final DateTime? observationTime;
  final List<NativeStationGrid>? preparedGrids;

  const PAlertStationLayer({
    super.key,
    required this.stations,
    this.displayShindo0 = false,
    this.detectionGridCells = const [],
    this.hideGrid = false,
    this.blinkOn = true,
    this.blinkListenable,
    this.observationTime,
    this.preparedGrids,
  });

  static const Color _idleColor = Color(0x804466AA);
  static const Duration _realtimeHold = Duration(seconds: 12);

  @override
  Widget build(BuildContext context) {
    if (stations.isEmpty) return const SizedBox.shrink();

    final zoom = mapStyleZoomOf(context);

    final overview = _overviewFactor(zoom);
    final idleDotSize = (0.9 + (zoom - 3) * 0.95).clamp(0.9, 7.5);
    final idleBorderWidth = (0.35 + overview * 0.55).clamp(0.35, 0.9);
    final nowUtc = (observationTime ?? DateTime.now()).toUtc();

    final dots = <StationDot>[];
    final markers = <Marker>[];
    final gpuBadges = <GpuBadgeMarker>[];

    for (final station in stations) {
      final recent =
          station.preparedMapRecent ??
          (station.receivedAt != null &&
              nowUtc.difference(station.receivedAt!.toUtc()) <= _realtimeHold);
      final level = station.gridLevel;
      final showMarker =
          recent &&
          level >= 0 &&
          KaShindoMarkerStyle.shouldShowMarker(
            level: level,
            zoom: zoom,
            displayShindo0: displayShindo0,
          );
      if (showMarker) {
        final markerColor = KaShindoMarkerStyle.colorForLevel(level);
        final label = KaShindoMarkerStyle.labelForLevel(level);
        final fg = KaShindoMarkerStyle.foregroundForLevel(level);
        final isHigh = level >= 17;
        final size = _markerSize(level);
        markers.add(
          Marker(
            width: size,
            height: size,
            point: station.coordinate,
            child: _PAlertIntensityMarker(
              color: markerColor,
              label: label,
              level: level,
            ),
          ),
        );
        gpuBadges.add(
          GpuBadgeMarker(
            coordinate: station.coordinate,
            spriteKey: 'ka_shindo_v2_$level',
            logicalSize: const Size.square(kStationBadgeMaxLogicalSize),
            sortKey: level.toDouble(),
            paintSprite: (canvas, s) => paintCircularStationBadge(
              canvas,
              s,
              fillColor: markerColor,
              borderColor: isHigh
                  ? Colors.white
                  : Colors.white.withValues(alpha: 0.5),
              borderWidth: (isHigh ? 2.0 : 1.0) * kStationBadgeSpriteScale,
              label: label,
              textColor: fg,
              fontSize: (level >= 16 ? 8 : 7) * kStationBadgeSpriteScale,
            ),
          ),
        );
      } else if (level >= 0) {
        final dotColor = KaShindoMarkerStyle.colorForLevel(level);
        dots.add(
          StationDot(
            coordinate: station.coordinate,
            color: dotColor,
            radius: idleDotSize / 2,
            fillOpacity: 0.14 + overview * 0.22,
            borderOpacity: 0.45 + overview * 0.45,
            borderWidth: idleBorderWidth,
          ),
        );
      } else {
        dots.add(
          StationDot(
            coordinate: station.coordinate,
            color: _idleColor,
            radius: idleDotSize / 2,
            fillOpacity: 0.08 + overview * 0.10,
            borderOpacity: 0.22 + overview * 0.38,
            borderWidth: idleBorderWidth,
          ),
        );
      }
    }

    return Stack(
      children: [
        if ((preparedGrids?.isNotEmpty ?? detectionGridCells.isNotEmpty) &&
            !hideGrid)
          GpuDetectionGridLayer(
            cells: _buildGpuGridCells(),
            blinkOn: blinkOn,
            blinkListenable: blinkListenable,
            visibleOpacity: 1.0,
            fallbackBuilder: (_) => PolygonLayer(
              polygons: _buildGridPolygons(blinkListenable?.value ?? blinkOn),
            ),
          ),
        StationDotPainterLayer(
          traceLabel: 'palertDots',
          dots: dots,
          sizeWithCameraZoom: true,
        ),
        GpuBadgeMarkerLayer(
          traceLabel: 'palertBadges',
          markers: gpuBadges,
          iconSizeExpression: kStationBadgeZoomSizeExpression,
          fallbackBuilder: (_) => markers.isEmpty
              ? const SizedBox.shrink()
              : MarkerLayer(markers: markers),
        ),
      ],
    );
  }

  List<GpuDetectionGridCell> _buildGpuGridCells() {
    final cells = alignTaiwanDetectionCells(
      preparedGrids?.map(
            (g) => PAlertDetectionGridCell(center: g.center, level: g.level),
          ) ??
          detectionGridCells,
    );
    return [
      for (final cell in cells)
        GpuDetectionGridCell(
          points: taiwanDetectionGridVertices(cell.center),
          color: _gridColor(cell.level),
          strokeWidth: 2.0,
        ),
    ];
  }

  List<Polygon> _buildGridPolygons(bool blinkOn) {
    final cells = alignTaiwanDetectionCells(
      preparedGrids?.map(
            (g) => PAlertDetectionGridCell(center: g.center, level: g.level),
          ) ??
          detectionGridCells,
    );
    return [
      for (final cell in cells)
        Polygon(
          points: taiwanDetectionGridVertices(cell.center),
          borderStrokeWidth: 2.0,
          borderColor: blinkOn
              ? _gridColor(cell.level)
              : _gridColor(cell.level).withValues(alpha: 0),
          color: Colors.transparent,
        ),
    ];
  }

  static double _markerSize(int level) => 14.0;
  static Color _gridColor(int level) => level <= 7
      ? const Color(0xFF008000)
      : level <= 13
      ? const Color(0xFFFFFF00)
      : const Color(0xFFFF0000);

  static double _overviewFactor(double zoom) {
    return ((zoom - 3.2) / 3.8).clamp(0.0, 1.0).toDouble();
  }
}

class _PAlertIntensityMarker extends StatelessWidget {
  final Color color;
  final String label;
  final int level;

  const _PAlertIntensityMarker({
    required this.color,
    required this.label,
    required this.level,
  });

  @override
  Widget build(BuildContext context) {
    final isHigh = level >= 17;

    return Container(
      decoration: BoxDecoration(
        color: color,
        shape: BoxShape.circle,
        border: Border.all(
          color: isHigh ? Colors.white : Colors.white.withValues(alpha: 0.5),
          width: isHigh ? 2.0 : 1.0,
        ),
      ),
      child: Center(
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            label,
            style: TextStyle(
              color: KaShindoMarkerStyle.foregroundForLevel(level),
              fontSize: level >= 16 ? 8 : 7,
              fontWeight: FontWeight.bold,
              height: 1.0,
            ),
            textAlign: TextAlign.center,
          ),
        ),
      ),
    );
  }
}
