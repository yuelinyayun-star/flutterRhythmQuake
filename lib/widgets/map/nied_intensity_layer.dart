import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';

import '../../services/sources/jp_shindo_scale.dart';
import '../../services/debug/runtime_rendering_probe.dart';
import '../../services/debug/map_drag_trace.dart';
import '../../services/sources/nied_monitor.dart';
import '../../services/sources/shake_detection_service.dart';
import 'map_style_zoom.dart';
import 'nied_display_catalogue.dart';
import 'nied_station_paint_equivalence.dart';
import 'nied_resident_station_dots.dart';
import 'station_dot_painter_layer.dart';
import 'station_gpu_overlay_layers.dart';

class NiedIntensityLayer extends StatefulWidget {
  final List<NiedStation>? stations;
  final NiedDisplayView? preparedDisplay;
  final bool hideGrid;
  final bool blinkOn;
  final ValueListenable<bool>? blinkListenable;
  final bool displayShindo0;

  /// Presentation only, while an EEW yields to a JMA/P2P information report.
  final bool informationFocusDotsOnly;
  final Map<String, NiedDetectionGridCell>? detectionGridCells;
  final void Function(List<LatLng> centers)? onGridCellsChanged;

  const NiedIntensityLayer({
    super.key,
    this.stations,
    this.preparedDisplay,
    this.hideGrid = false,
    this.blinkOn = true,
    this.blinkListenable,
    this.displayShindo0 = false,
    this.informationFocusDotsOnly = false,
    this.detectionGridCells,
    this.onGridCellsChanged,
  });

  @override
  State<NiedIntensityLayer> createState() => _NiedIntensityLayerState();
}

class _NiedIntensityLayerState extends State<NiedIntensityLayer>
    with GridCentersEmitMixin {
  final Map<String, _HeldGridCell> _gridCells = {};
  double? _symbolZoom;
  bool? _symbolDisplay0;
  bool? _symbolInformationFocusDotsOnly;
  List<(LatLng, int, bool, int)> _symbolSnapshot = const [];
  List<Widget>? _symbolWidgets;

  @override
  void initState() {
    super.initState();
    if (RuntimeRenderingProbe.mapBisectEnabled) {
      RuntimeRenderingProbe.niedResidentDots.addListener(_residentModeChanged);
    }
  }

  @override
  void dispose() {
    if (RuntimeRenderingProbe.mapBisectEnabled) {
      RuntimeRenderingProbe.niedResidentDots.removeListener(
        _residentModeChanged,
      );
    }
    super.dispose();
  }

  void _residentModeChanged() {
    if (mounted) setState(() => _symbolWidgets = null);
  }

  static const Color _idleColor = Color(0x4D0003CF);
  static const Color _missingColor = Color(0x4D888888);

  static const List<Color> _niedDotColors = [
    Color(0x4D0003CF),
    Color(0x4D0014DA),
    Color(0x4D0037F0),
    Color(0x4D006CDC),
    Color(0x4D00B3A2),
    Color(0x4D12DC72),
  ];

  static const List<Color> _jmaColors = [
    Color(0xFF888888),
    Color(0xFF8282FF),
    Color(0xFF46B4FF),
    Color(0xFF00DC8C),
    Color(0xFFFFFF00),
    Color(0xFFFFB400),
    Color(0xFFFF6400),
    Color(0xFFFF0000),
    Color(0xFFB40000),
    Color(0xFF640096),
  ];

  static Color _borderColorForJmaIndex(int idx, Color color) {
    if (idx >= 7) {
      final hsl = HSLColor.fromColor(color);
      return hsl
          .withLightness((hsl.lightness * 0.55).clamp(0.08, 0.45))
          .toColor();
    }
    return Colors.white.withValues(alpha: 0.5);
  }

  static Color _textColorForJmaIndex(int idx) {
    // Black text on bright yellow/orange (4, 5-, 5+); crisp white on cool hues
    // (0..3) and deep red/crimson/purple (6-, 6+, 7).
    return idx >= 4 && idx <= 6 ? Colors.black : Colors.white;
  }

  static const List<String> _jmaLabels = [
    '0',
    '1',
    '2',
    '3',
    '4',
    '5-',
    '5+',
    '6-',
    '6+',
    '7',
  ];

  @override
  Widget build(BuildContext context) {
    final data = widget.stations;
    final prepared = widget.preparedDisplay;
    final count = prepared?.length ?? data?.length ?? 0;
    if (count == 0) {
      _symbolSnapshot = const [];
      _symbolWidgets = null;
      return const SizedBox.shrink();
    }

    // Avoid MapCamera InheritedWidget — continuous EEW follow would otherwise
    // rebuild hundreds of station dots on every camera tick.
    final zoom = mapStyleZoomOf(context);

    final detectionCells = widget.detectionGridCells;
    final hasDetectionCells =
        detectionCells != null && detectionCells.isNotEmpty;
    if (hasDetectionCells) {
      _replaceGridCellsFromDetection(detectionCells);
    } else {
      _gridCells.clear();
    }

    emitGridCentersIfChanged(
      _gridCells.values.map((c) => c.center).toList(growable: false),
      widget.onGridCellsChanged,
    );

    return Stack(
      children: [
        if (_gridCells.isNotEmpty && !widget.hideGrid)
          GpuDetectionGridLayer(
            cells: _buildGpuGridCells(),
            blinkOn: widget.blinkOn,
            blinkListenable: widget.blinkListenable,
            visibleOpacity: 1.0,
            fallbackBuilder: (_) => PolygonLayer(
              polygons: _buildGridPolygons(
                widget.blinkListenable?.value ?? widget.blinkOn,
              ),
            ),
          ),
        ..._stationSymbols(data, prepared, count, zoom),
      ],
    );
  }

  List<Widget> _stationSymbols(
    List<NiedStation>? data,
    NiedDisplayView? prepared,
    int count,
    double zoom,
  ) {
    NiedDisplayObservation observationAt(int index) {
      if (prepared != null) return prepared[index];
      final station = data![index];
      return (
        id: station.id,
        coordinate: station.coordinate,
        level: station.level,
        missing: station.isRealtimeObservationMissing,
      );
    }

    final residentEnabled = niedResidentDotsEnabled;
    final useGlyphKey = prepared != null && !residentEnabled;
    // Blink affects the detection grid only. Compare value snapshots because
    // incoming station objects and lists can be updated in place.
    if (_symbolWidgets != null &&
        _symbolZoom == zoom &&
        _symbolDisplay0 == widget.displayShindo0 &&
        _symbolInformationFocusDotsOnly == widget.informationFocusDotsOnly &&
        _symbolSnapshot.length == count) {
      var same = true;
      for (var i = 0; i < count; i++) {
        final station = observationAt(i);
        final previous = _symbolSnapshot[i];
        final samePaint = useGlyphKey
            ? niedStationGlyphKey(previous.$2, previous.$3) ==
                  niedStationGlyphKey(station.level, station.missing)
            : previous.$2 == station.level && previous.$3 == station.missing;
        if (previous.$1 != station.coordinate ||
            !samePaint ||
            (residentEnabled && previous.$4 != station.id)) {
          same = false;
          break;
        }
      }
      if (same) {
        if (useGlyphKey) MapDragTrace.mark('RQ/niedDots.visualSkip');
        return _symbolWidgets!;
      }
    }
    if (useGlyphKey) MapDragTrace.mark('RQ/niedDots.visualChanged');
    final overview = _overviewFactor(zoom);
    final dotSize = (0.9 + (zoom - 3) * 0.95).clamp(0.9, 7.5);
    final dotBorderWidth = (0.35 + overview * 0.55).clamp(0.35, 0.9);
    final dots = <StationDot>[];
    final iconMarkers = <Marker>[];
    final gpuBadges = <GpuBadgeMarker>[];
    final resident = residentEnabled ? <NiedDotFeature>[] : null;

    final nextSnapshot = <(LatLng, int, bool, int)>[];
    for (var i = 0; i < count; i++) {
      final station = observationAt(i);
      final level = station.level;
      nextSnapshot.add((
        station.coordinate,
        level,
        station.missing,
        station.id,
      ));
      final previousDotCount = dots.length;

      if (station.missing) {
        dots.add(
          StationDot(
            coordinate: station.coordinate,
            color: _missingColor,
            radius: dotSize / 2,
            fillOpacity: 0.14 + overview * 0.22,
            borderOpacity: 0.45 + overview * 0.45,
            borderWidth: dotBorderWidth,
          ),
        );
      } else if (level < 0) {
        dots.add(
          StationDot(
            coordinate: station.coordinate,
            color: _idleColor,
            radius: dotSize / 2,
            fillOpacity: 0.08 + overview * 0.10,
            borderOpacity: 0.22 + overview * 0.38,
            borderWidth: dotBorderWidth,
          ),
        );
      } else if (widget.informationFocusDotsOnly ||
          level < (widget.displayShindo0 ? 6 : 8) ||
          zoom < 4) {
        final dotColor =
            widget.informationFocusDotsOnly &&
                level >= (widget.displayShindo0 ? 6 : 8)
            ? _jmaColors[_levelToJmaIndex(level)]
            : _niedDotColors[level.clamp(0, _niedDotColors.length - 1)];
        dots.add(
          StationDot(
            coordinate: station.coordinate,
            color: dotColor,
            radius: dotSize / 2,
            fillOpacity: 0.14 + overview * 0.22,
            borderOpacity: 0.45 + overview * 0.45,
            borderWidth: dotBorderWidth,
          ),
        );
      } else {
        final idx = _levelToJmaIndex(level);
        final color = _jmaColors[idx];
        final label = _jmaLabels[idx];
        final isHigh = idx >= 7;
        final borderColor = _borderColorForJmaIndex(idx, color);
        final textColor = _textColorForJmaIndex(idx);
        iconMarkers.add(
          Marker(
            width: NiedIntensityNumberMarker.markerSize,
            height: NiedIntensityNumberMarker.markerSize,
            point: station.coordinate,
            child: NiedIntensityNumberMarker(
              color: color,
              label: label,
              level: level,
              borderColor: borderColor,
              foregroundColor: textColor,
            ),
          ),
        );
        gpuBadges.add(
          GpuBadgeMarker(
            coordinate: station.coordinate,
            spriteKey: 'nied_jma_v3_$idx',
            logicalSize: const Size.square(kStationBadgeMaxLogicalSize),
            sortKey: idx.toDouble(),
            paintSprite: (canvas, size) => paintCircularStationBadge(
              canvas,
              size,
              fillColor: color.withValues(alpha: 0.92),
              borderColor: borderColor,
              borderWidth: 1.0 * kStationBadgeSpriteScale,
              label: label,
              textColor: textColor,
              fontSize: (isHigh ? 8.2 : 7.0) * kStationBadgeSpriteScale,
              fontWeight: isHigh ? FontWeight.w900 : FontWeight.bold,
            ),
          ),
        );
      }
      resident?.add((
        id: station.id,
        coordinate: station.coordinate,
        dot: dots.length == previousDotCount ? null : dots.last,
      ));
    }

    _symbolSnapshot = nextSnapshot;
    _symbolZoom = zoom;
    _symbolDisplay0 = widget.displayShindo0;
    _symbolInformationFocusDotsOnly = widget.informationFocusDotsOnly;
    final dotLayer = StationDotPainterLayer(
      dots: dots,
      sizeWithCameraZoom: true,
      traceLabel: 'niedDots',
    );
    return _symbolWidgets = [
      if (resident == null)
        dotLayer
      else
        NiedResidentStationDotLayer(
          snapshot: NiedResidentSnapshot(resident),
          fallback: dotLayer,
        ),
      GpuBadgeMarkerLayer(
        markers: gpuBadges,
        traceLabel: 'niedBadges',
        iconSizeExpression: kStationBadgeZoomSizeExpression,
        fallbackBuilder: (_) => iconMarkers.isEmpty
            ? const SizedBox.shrink()
            : MarkerLayer(markers: iconMarkers),
      ),
    ];
  }

  void _replaceGridCellsFromDetection(
    Map<String, NiedDetectionGridCell> detectionCells,
  ) {
    _gridCells
      ..clear()
      ..addEntries(
        detectionCells.entries.map(
          (entry) => MapEntry(
            entry.key,
            _HeldGridCell(
              center: entry.value.center,
              shindo: entry.value.shindo,
              level: entry.value.level,
            ),
          ),
        ),
      );
  }

  List<GpuDetectionGridCell> _buildGpuGridCells() {
    const step = 0.99;
    return [
      for (final cell in _gridCells.values)
        GpuDetectionGridCell(
          points: [
            LatLng(
              cell.center.latitude - step / 2,
              cell.center.longitude - step / 2,
            ),
            LatLng(
              cell.center.latitude + step / 2,
              cell.center.longitude - step / 2,
            ),
            LatLng(
              cell.center.latitude + step / 2,
              cell.center.longitude + step / 2,
            ),
            LatLng(
              cell.center.latitude - step / 2,
              cell.center.longitude + step / 2,
            ),
          ],
          color: _gridBorderColorFromKanameishiLevel(cell.level),
          strokeWidth: 2.0,
        ),
    ];
  }

  List<Polygon> _buildGridPolygons(bool blinkOn) {
    final polygons = <Polygon>[];
    const step = 0.99;

    for (final cell in _gridCells.values) {
      final color = _gridBorderColorFromKanameishiLevel(cell.level);
      final center = cell.center;
      polygons.add(
        Polygon(
          points: [
            LatLng(center.latitude - step / 2, center.longitude - step / 2),
            LatLng(center.latitude + step / 2, center.longitude - step / 2),
            LatLng(center.latitude + step / 2, center.longitude + step / 2),
            LatLng(center.latitude - step / 2, center.longitude + step / 2),
          ],
          borderStrokeWidth: 2.0,
          borderColor: blinkOn ? color : color.withValues(alpha: 0),
          color: Colors.transparent,
        ),
      );
    }
    return polygons;
  }

  Color _gridBorderColorFromKanameishiLevel(int level) {
    if (level <= 7) return const Color(0xFF008000);
    if (level <= 13) return const Color(0xFFFFFF00);
    return const Color(0xFFFF0000);
  }

  static int _levelToJmaIndex(int level) {
    return JpShindoScale.jmaIndexFromKanameishiLevel(level);
  }

  static double _overviewFactor(double zoom) {
    return ((zoom - 3.2) / 3.8).clamp(0.0, 1.0).toDouble();
  }
}

class NiedIntensityNumberMarker extends StatelessWidget {
  static const double markerSize = 14.0;
  final Color color;
  final String label;
  final int level;
  final bool? highIntensity;
  final Color? foregroundColor;
  final Color? borderColor;

  const NiedIntensityNumberMarker({
    super.key,
    required this.color,
    required this.label,
    required this.level,
    this.highIntensity,
    this.foregroundColor,
    this.borderColor,
  });

  @override
  Widget build(BuildContext context) {
    final idx = JpShindoScale.jmaIndexFromKanameishiLevel(level);
    final isHigh = highIntensity ?? idx >= 7;
    final resolvedBorderColor =
        borderColor ??
        (isHigh
            ? HSLColor.fromColor(color)
                  .withLightness(
                    (HSLColor.fromColor(color).lightness * 0.55).clamp(
                      0.08,
                      0.45,
                    ),
                  )
                  .toColor()
            : Colors.white.withValues(alpha: 0.5));
    final resolvedTextColor =
        foregroundColor ?? (idx >= 4 && idx <= 6 ? Colors.black : Colors.white);

    return Container(
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.92),
        shape: BoxShape.circle,
        border: Border.all(color: resolvedBorderColor, width: 1.0),
      ),
      child: Center(
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            label,
            style: TextStyle(
              color: resolvedTextColor,
              fontSize: isHigh ? 8.2 : 7.0,
              fontWeight: isHigh ? FontWeight.w900 : FontWeight.bold,
              height: 1.0,
            ),
            textAlign: TextAlign.center,
          ),
        ),
      ),
    );
  }
}

class _HeldGridCell {
  final LatLng center;
  final double shindo;
  final int level;

  const _HeldGridCell({
    required this.center,
    required this.shindo,
    required this.level,
  });
}
