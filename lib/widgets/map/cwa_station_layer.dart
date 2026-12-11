import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';

import '../../services/sources/cwa_station_service.dart';
import 'ka_shindo_marker_style.dart';
import 'map_style_zoom.dart';
import 'nied_resident_station_dots.dart';
import 'station_dot_painter_layer.dart';
import 'station_gpu_overlay_layers.dart';
import '../../services/sources/native_station_display.dart';
import '../../services/sources/palert_detection_grid.dart';

bool get _cwaResidentDotsEnabled =>
    !kIsWeb &&
    defaultTargetPlatform == TargetPlatform.android;

/// An opaque numeric feature ID derived from the source's real string ID, not
/// the station code or its current array position. Duplicate/colliding IDs
/// invalidate the resident snapshot and use the unchanged fallback.
int _cwaResidentFeatureId(String stationId) {
  var hash = 0x811c9dc5;
  for (var i = 0; i < stationId.length; i++) {
    final unit = stationId.codeUnitAt(i);
    hash = ((hash ^ (unit & 0xff)) * 0x01000193) & 0xffffffff;
    hash = ((hash ^ (unit >> 8)) * 0x01000193) & 0xffffffff;
  }
  return hash;
}

class CwaStationLayer extends StatefulWidget {
  final List<CwaStation>? stations;
  final List<NativeStationGrid>? preparedGrids;
  final bool hideGrid;
  final bool blinkOn;
  final ValueListenable<bool>? blinkListenable;
  final bool displayShindo0;
  final void Function(List<LatLng> centers)? onGridCellsChanged;

  const CwaStationLayer({
    super.key,
    this.stations,
    this.preparedGrids,
    this.hideGrid = false,
    this.blinkOn = true,
    this.blinkListenable,
    this.displayShindo0 = false,
    this.onGridCellsChanged,
  });

  @override
  State<CwaStationLayer> createState() => _CwaStationLayerState();
}

class _CwaStationLayerState extends State<CwaStationLayer>
    with GridCentersEmitMixin {
  final Map<String, _CwaGridCell> _heldGridCells = {};

  // Snapshot render values because services can mutate station lists in place.
  final _symbolSnapshot =
      <(LatLng, int, bool, StationDot?, Marker?, GpuBadgeMarker?, String)>[];
  List<Widget>? _symbolWidgets;
  double? _symbolZoom;
  bool? _symbolDisplay0;
  bool _residentBlockedByBadges = false;

  static const Color _idleColor = Color(0x804466AA);

  @override
  void dispose() {
    _heldGridCells.clear();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final data = widget.stations;
    if (data == null || data.isEmpty) {
      _symbolSnapshot.clear();
      _symbolWidgets = null;
      _residentBlockedByBadges = false;
      return const SizedBox.shrink();
    }

    final zoom = mapStyleZoomOf(context);

    final prepared = widget.preparedGrids;
    if (prepared == null) {
      _syncHeldGridCells(data.where((s) => s.hasAlert).toList());
    }
    final showGrids =
        (prepared?.isNotEmpty ?? _heldGridCells.isNotEmpty) && !widget.hideGrid;

    emitGridCentersIfChanged(
      prepared
              ?.map((c) => taiwanDetectionGridCenter(c.center))
              .toSet()
              .toList(growable: false) ??
          _heldGridCells.values.map((c) => c.center).toList(growable: false),
      widget.onGridCellsChanged,
    );

    return Stack(
      children: [
        if (showGrids)
          GpuDetectionGridLayer(
            cells: _buildGpuGridCells(),
            blinkOn: widget.blinkOn,
            blinkListenable: widget.blinkListenable,
            visibleOpacity: 0.8,
            fallbackBuilder: (_) => PolygonLayer(
              polygons: _buildGridPolygons(
                widget.blinkListenable?.value ?? widget.blinkOn,
              ),
            ),
          ),
        ..._stationSymbols(zoom),
      ],
    );
  }

  List<Widget> _stationSymbols(double zoom) {
    final data = widget.stations!;
    final snapshot = _symbolSnapshot;
    final residentEnabled =
        _cwaResidentDotsEnabled && !_residentBlockedByBadges;
    final reuseStyle =
        _symbolZoom == zoom && _symbolDisplay0 == widget.displayShindo0;
    final rebuild =
        !reuseStyle || _symbolWidgets == null || snapshot.length != data.length;
    final overview = _overviewFactor(zoom);
    final idleDotSize = (0.9 + (zoom - 3) * 0.95).clamp(0.9, 7.5);
    final idleBorderWidth = (0.35 + overview * 0.55).clamp(0.35, 0.9);
    List<StationDot>? dots = rebuild ? [] : null;
    List<Marker>? iconMarkers = rebuild ? [] : null;
    List<GpuBadgeMarker>? gpuBadges = rebuild ? [] : null;

    for (var i = 0; i < data.length; i++) {
      final station = data[i];
      final coordinate = station.coordinate;
      final level =
          station.preparedGridLevel ??
          CwaStationService.gridLevelFromInstShindo(station.currentIntensity);
      final hasAlert = station.hasAlert;
      final cached = i < snapshot.length ? snapshot[i] : null;
      if (reuseStyle &&
          cached != null &&
          cached.$1 == coordinate &&
          cached.$2 == level &&
          cached.$3 == hasAlert &&
          (!residentEnabled || cached.$7 == station.id)) {
        if (cached.$4 case final dot?) dots?.add(dot);
        if (cached.$5 case final marker?) iconMarkers?.add(marker);
        if (cached.$6 case final badge?) gpuBadges?.add(badge);
        continue;
      }
      // Allocate output lists only at the first change. Earlier entries are
      // already checked, and their immutable symbols can be appended directly.
      if (dots == null) {
        dots = [];
        iconMarkers = [];
        gpuBadges = [];
        for (var j = 0; j < i; j++) {
          final earlier = snapshot[j];
          if (earlier.$4 case final dot?) dots.add(dot);
          if (earlier.$5 case final marker?) iconMarkers.add(marker);
          if (earlier.$6 case final badge?) gpuBadges.add(badge);
        }
      }
      // Keep the pre-change KA colours and dot styling. Source triggering
      // only selects whether this station can enter the numeric-marker path.
      final showMarker =
          hasAlert &&
          KaShindoMarkerStyle.shouldShowMarker(
            level: level,
            zoom: zoom,
            displayShindo0: widget.displayShindo0,
          );

      StationDot? dot;
      Marker? marker;
      GpuBadgeMarker? badge;

      if (showMarker) {
        final markerColor = KaShindoMarkerStyle.colorForLevel(level);
        final label = KaShindoMarkerStyle.labelForLevel(level);
        final fg = KaShindoMarkerStyle.foregroundForLevel(level);
        final isHigh = level >= 17;
        final size = _getSize(level);
        marker = Marker(
          width: size,
          height: size,
          point: coordinate,
          child: _CwaIntensityMarker(
            color: markerColor,
            label: label,
            level: level,
          ),
        );
        badge = GpuBadgeMarker(
          coordinate: coordinate,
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
        );
      } else if (level >= 0) {
        final dotColor = KaShindoMarkerStyle.colorForLevel(level);
        dot = StationDot(
          coordinate: coordinate,
          color: dotColor,
          radius: idleDotSize / 2,
          fillOpacity: 0.14 + overview * 0.22,
          borderOpacity: 0.45 + overview * 0.45,
          borderWidth: idleBorderWidth,
        );
      } else {
        dot = StationDot(
          coordinate: coordinate,
          color: _idleColor,
          radius: idleDotSize / 2,
          fillOpacity: 0.08 + overview * 0.10,
          borderOpacity: 0.22 + overview * 0.38,
          borderWidth: idleBorderWidth,
        );
      }
      final next = (
        coordinate,
        level,
        hasAlert,
        dot,
        marker,
        badge,
        station.id,
      );
      if (i < snapshot.length) {
        snapshot[i] = next;
      } else {
        snapshot.add(next);
      }
      if (dot != null) dots.add(dot);
      if (marker != null) iconMarkers!.add(marker);
      if (badge != null) gpuBadges!.add(badge);
    }

    if (dots == null) return _symbolWidgets!;
    if (snapshot.length > data.length) {
      snapshot.removeRange(data.length, snapshot.length);
    }
    _symbolZoom = zoom;
    _symbolDisplay0 = widget.displayShindo0;
    final legacyDots = StationDotPainterLayer(
      traceLabel: 'cwaDots',
      dots: dots,
      sizeWithCameraZoom: true,
    );
    final badges = gpuBadges!;
    // The badge atlas is assembled asynchronously. Do not mix resident
    // feature-state removal with a newly eligible badge's separate upload,
    // or switch back and forth as stations cross their alert threshold.
    if (residentEnabled && badges.isNotEmpty) _residentBlockedByBadges = true;
    final useResident =
        residentEnabled &&
        !_residentBlockedByBadges &&
        data.every((s) => s.id.isNotEmpty);
    return _symbolWidgets = [
      if (useResident)
        ResidentStationDotLayer(
          source: ResidentDotSource.cwa,
          preserveLegacyZoomAlpha: true,
          snapshot: ResidentStationDotSnapshot([
            for (var i = 0; i < data.length; i++)
              (
                id: _cwaResidentFeatureId(data[i].id),
                coordinate: snapshot[i].$1,
                dot: snapshot[i].$4,
              ),
          ]),
          fallback: legacyDots,
        )
      else
        legacyDots,
      GpuBadgeMarkerLayer(
        traceLabel: 'cwaBadges',
        markers: badges,
        iconSizeExpression: kStationBadgeZoomSizeExpression,
        fallbackBuilder: (_) => iconMarkers!.isEmpty
            ? const SizedBox.shrink()
            : MarkerLayer(markers: iconMarkers),
      ),
    ];
  }

  void _syncHeldGridCells(List<CwaStation> alertStations) {
    if (alertStations.isEmpty) {
      _heldGridCells.clear();
      return;
    }
    final currentGridCells = <String, _CwaGridCell>{};
    for (final station in alertStations) {
      final center = taiwanDetectionGridCenter(station.coordinate);
      final latRounded = center.latitude;
      final lngRounded = center.longitude;
      final key = '$latRounded,$lngRounded';
      final level = CwaStationService.gridLevelFromInstShindo(
        station.alertIntensity,
      );
      final existing = currentGridCells[key];
      if (existing == null || level > existing.level) {
        currentGridCells[key] = _CwaGridCell(
          LatLng(latRounded, lngRounded),
          level,
        );
      }
    }

    _heldGridCells
      ..clear()
      ..addAll(currentGridCells);
  }

  List<GpuDetectionGridCell> _buildGpuGridCells() {
    if (widget.preparedGrids case final prepared?) {
      return [
        for (final cell in alignTaiwanDetectionCells(
          prepared.map(
            (g) => PAlertDetectionGridCell(center: g.center, level: g.level),
          ),
        ))
          GpuDetectionGridCell(
            points: taiwanDetectionGridVertices(cell.center),
            color: _gridColor(cell.level),
            strokeWidth: 2.0,
          ),
      ];
    }
    return [
      for (final cell in _heldGridCells.values)
        GpuDetectionGridCell(
          points: taiwanDetectionGridVertices(cell.center),
          color: _gridColor(cell.level),
          strokeWidth: 2.0,
        ),
    ];
  }

  List<Polygon> _buildGridPolygons(bool blinkOn) {
    if (widget.preparedGrids case final prepared?) {
      return [
        for (final cell in alignTaiwanDetectionCells(
          prepared.map(
            (g) => PAlertDetectionGridCell(center: g.center, level: g.level),
          ),
        ))
          Polygon(
            points: taiwanDetectionGridVertices(cell.center),
            borderStrokeWidth: 2.0,
            borderColor: _gridColor(cell.level)
                .withValues(alpha: blinkOn ? 0.8 : 0.0),
            color: Colors.transparent,
          ),
      ];
    }
    final grids = _heldGridCells.values.toList(growable: false);
    final polygons = <Polygon>[];
    if (grids.isEmpty) return polygons;
    final blinkAlpha = blinkOn ? 1.0 : 0.0;
    for (final cell in grids) {
      final center = cell.center;
      final color = _gridColor(cell.level);
      polygons.add(
        Polygon(
          points: taiwanDetectionGridVertices(center),
          borderStrokeWidth: 2.0,
          borderColor: color.withValues(alpha: 0.8 * blinkAlpha),
          color: Colors.transparent,
        ),
      );
    }
    return polygons;
  }

  Color _gridColor(int level) {
    const colorGreen = Color(0xFF3DAA7E);
    const colorYellow = Color(0xFFEBC033);
    const colorRed = Color(0xFFE74C3C);
    if (level <= 7) return colorGreen;
    if (level <= 13) return colorYellow;
    return colorRed;
  }

  double _getSize(int level) {
    return 14.0;
  }

  static double _overviewFactor(double zoom) {
    return ((zoom - 3.2) / 3.8).clamp(0.0, 1.0).toDouble();
  }
}

class _CwaIntensityMarker extends StatelessWidget {
  final Color color;
  final String label;
  final int level;

  const _CwaIntensityMarker({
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

class _CwaGridCell {
  final LatLng center;
  final int level;

  _CwaGridCell(this.center, this.level);
}
