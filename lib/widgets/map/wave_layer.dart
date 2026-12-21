import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:maplibre/maplibre.dart' as ml;

import '../../models/native_wave_frame.dart';
import '../../models/quake_message.dart';
import '../../models/sasmex_map_geometry.dart';
import '../../core/calculator.dart';
import '../../core/travel_time_service.dart';
import '../../core/utils/world_wrap.dart';
import '../../services/ntp_service.dart';
import '../../core/utils/quake_time.dart';
import '../../core/event_animation_clock.dart';
import 'station_gpu_overlay_layers.dart';
import 'vector_basemap_gpu_overlays.dart';

@visibleForTesting
({double pRadiusKm, double sRadiusKm}) debugWaveDisplayRadii(
  QuakeMessage event,
  double elapsed, {
  bool loadFailed = false,
}) => _QuakeWaveLayerState._computeWaveRadiiKm(event, elapsed, loadFailed);

enum SWaveColorMode { alert, magnitude, intensity }

class QuakeWaveLayer extends StatefulWidget {
  final QuakeMessage event;
  final bool showWaves;
  final LatLng? userPosition;
  final SWaveColorMode colorMode;
  final double frameRate;
  final bool blinkOn;
  final ValueListenable<bool>? blinkListenable;
  final Color? pWaveColor;
  final Color? sWaveColor;
  final bool showCrosshair;
  final bool showEpicenterLabel;

  /// Supplied only by the native event subscription. The renderer never
  /// asks for time or re-evaluates a travel table when this is present.
  final NativeWaveFrame? nativeFrame;

  /// Optional historical display clock; leaves the source event unchanged.
  final DateTime Function()? displayClock;

  const QuakeWaveLayer({
    super.key,
    required this.event,
    this.showWaves = true,
    this.userPosition,
    this.colorMode = SWaveColorMode.alert,
    this.frameRate = 4,
    this.nativeFrame,
    this.blinkOn = true,
    this.blinkListenable,
    this.pWaveColor,
    this.sWaveColor,
    this.showCrosshair = true,
    this.showEpicenterLabel = true,
    this.displayClock,
  });

  @override
  State<QuakeWaveLayer> createState() => _QuakeWaveLayerState();
}

class _QuakeWaveLayerState extends State<QuakeWaveLayer> {
  static int _nextGpuWaveSeq = 0;

  EventAnimationLease? _clockLease;
  Listenable? _gpuWaveClock;
  late final String _gpuWaveGroupId = 'qwave_${++_nextGpuWaveSeq}';
  VectorBasemapGpuOverlayController? _activeGpuController;
  bool _gpuWavesCommitted = false;
  bool _tableLoadFailed = false;
  bool _gpuWaveDirty = false;
  bool _gpuWaveUploadPending = false;
  ({
    double latitude,
    double longitude,
    double pRadius,
    double sRadius,
    double maxRadius,
    Color pColor,
    Color sColor,
    LatLng? user,
  })?
  _uploadedWaveFrame;
  int _gpuWaveGeneration = 0;

  @override
  void initState() {
    super.initState();
    _syncClock();
    _ensureTravelTimes();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncGpuWaves();
  }

  @override
  void didUpdateWidget(covariant QuakeWaveLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    final clockChanged =
        (oldWidget.nativeFrame == null) != (widget.nativeFrame == null);
    if (clockChanged ||
        oldWidget.showWaves != widget.showWaves ||
        oldWidget.frameRate != widget.frameRate) {
      _syncClock();
    }
    if (clockChanged ||
        oldWidget.event != widget.event ||
        oldWidget.showWaves != widget.showWaves) {
      _ensureTravelTimes();
    }
    if (oldWidget.event != widget.event ||
        oldWidget.showWaves != widget.showWaves ||
        oldWidget.userPosition != widget.userPosition ||
        oldWidget.colorMode != widget.colorMode ||
        oldWidget.pWaveColor != widget.pWaveColor ||
        oldWidget.sWaveColor != widget.sWaveColor ||
        oldWidget.displayClock != widget.displayClock ||
        oldWidget.nativeFrame != widget.nativeFrame) {
      _syncGpuWaves();
    }
  }

  @override
  void dispose() {
    _gpuWaveClock?.removeListener(_onGpuWaveTick);
    _gpuWaveClock = null;
    _gpuWaveGeneration++;
    final controller = _activeGpuController;
    _activeGpuController = null;
    if (controller != null && !controller.isDisposed) {
      unawaited(controller.removeGroup(_gpuWaveGroupId));
    }
    TravelTimeService().loadedListenable.removeListener(_onTravelTimesLoaded);
    _clockLease?.dispose();
    super.dispose();
  }

  void _ensureTravelTimes() {
    final travelTimes = TravelTimeService();
    travelTimes.loadedListenable.removeListener(_onTravelTimesLoaded);
    if (widget.nativeFrame != null ||
        !widget.showWaves ||
        widget.event.source == QuakeSourceType.sasmex) {
      return;
    }
    if (travelTimes.isLoaded) return;
    _tableLoadFailed = false;
    travelTimes.loadedListenable.addListener(_onTravelTimesLoaded);
    unawaited(
      travelTimes.ensureLoaded().catchError((Object error, StackTrace stack) {
        if (!mounted) return;
        setState(() => _tableLoadFailed = true);
        _syncGpuWaves();
      }),
    );
  }

  void _onTravelTimesLoaded() {
    if (!mounted || !TravelTimeService().isLoaded) return;
    TravelTimeService().loadedListenable.removeListener(_onTravelTimesLoaded);
    _syncGpuWaves();
    setState(() {});
  }

  void _syncClock() {
    _gpuWaveClock?.removeListener(_onGpuWaveTick);
    _gpuWaveClock = null;
    if (widget.showWaves && widget.nativeFrame == null) {
      _clockLease ??= EventAnimationClock.instance.acquire();
      final listenable = EventAnimationClock.instance.listenableForFrameRate(
        widget.frameRate,
      );
      _gpuWaveClock = listenable;
      listenable.addListener(_onGpuWaveTick);
    } else {
      _clockLease?.dispose();
      _clockLease = null;
    }
  }

  void _onGpuWaveTick() {
    if (!mounted || !widget.showWaves) return;
    final controller = _activeGpuController;
    if (controller == null || controller.isDisposed) return;
    _pushGpuWaveFrame(controller);
  }

  void _syncGpuWaves() {
    final gpuScope = VectorBasemapGpuOverlayScope.maybeOf(context);
    final controller = VectorBasemapGpuOverlayScope.useNativeLayersOf(context)
        ? gpuScope?.controller
        : null;

    if (!identical(controller, _activeGpuController)) {
      final previous = _activeGpuController;
      _activeGpuController = controller;
      _gpuWaveGeneration++;
      _gpuWavesCommitted = false;
      _gpuWaveUploadPending = false;
      _gpuWaveDirty = false;
      _uploadedWaveFrame = null;
      if (previous != null && !previous.isDisposed) {
        unawaited(previous.removeGroup(_gpuWaveGroupId));
      }
    }

    if (controller == null || controller.isDisposed) return;

    if (!widget.showWaves ||
        !QuakeCalculator.isUsableMapCoordinate(
          widget.event.latitude,
          widget.event.longitude,
        )) {
      if (_gpuWavesCommitted || _gpuWaveUploadPending) {
        _gpuWaveGeneration++;
        _gpuWavesCommitted = false;
        _gpuWaveUploadPending = false;
        _gpuWaveDirty = false;
        _uploadedWaveFrame = null;
        unawaited(controller.removeGroup(_gpuWaveGroupId));
      }
      return;
    }

    _pushGpuWaveFrame(controller);
  }

  void _pushGpuWaveFrame(VectorBasemapGpuOverlayController controller) {
    if (_gpuWaveUploadPending) {
      _gpuWaveDirty = true;
      return;
    }
    final event = widget.event;
    final native = widget.nativeFrame;
    final bool started;
    final ({double pRadiusKm, double sRadiusKm}) radii;
    if (native != null) {
      started = native.started;
      radii = (pRadiusKm: native.pRadiusKm, sRadiusKm: native.sRadiusKm);
    } else {
      final elapsed = QuakeCalculator.getElapsedSeconds(
        QuakeTime.normalizedOriginLocal(event),
        widget.displayClock?.call() ?? NtpService().now,
      );
      started = elapsed >= 0;
      radii = started
          ? _computeWaveRadiiKm(event, elapsed, _tableLoadFailed)
          : (pRadiusKm: 0.0, sRadiusKm: 0.0);
    }
    double renderableRadius(double km) =>
        km > 0 && km <= WavePainter._maxRadius2 ? km : 0;
    final frame = (
      latitude: event.latitude,
      longitude: event.longitude,
      pRadius: renderableRadius(radii.pRadiusKm),
      sRadius: renderableRadius(radii.sRadiusKm),
      maxRadius: _calcMaxWaveRadiusForEvent(event),
      pColor: widget.pWaveColor ?? Colors.white,
      sColor: widget.sWaveColor ?? _sWaveColorForEvent(event, widget.colorMode),
      user: started ? widget.userPosition : null,
    );
    if (frame == _uploadedWaveFrame) return;

    final features = <Map<String, Object?>>[];
    final pRadiusKm = frame.pRadius;
    final sRadiusKm = frame.sRadius;
    final maxWaveRadius = frame.maxRadius;

    if (sRadiusKm > 0) {
      final sColorHex = VectorBasemapGpuOverlayController.rgbHex(frame.sColor);
      final sOpacity =
          (sRadiusKm <= maxWaveRadius
                  ? _calcWaveOpacity(sRadiusKm, 0, maxWaveRadius, 0.25, 1.0)
                  : _calcWaveOpacity(
                      sRadiusKm,
                      maxWaveRadius,
                      WavePainter._maxRadius2,
                      0,
                      0.25,
                    ))
              .clamp(0.0, 1.0);
      final ring = _geodesicCircleRing(
        event.latitude,
        event.longitude,
        sRadiusKm,
        segments: 48,
      );
      if (sRadiusKm <= maxWaveRadius) {
        final fillOpacity =
            (_calcWaveOpacity(sRadiusKm, 0, maxWaveRadius) * 0.14).clamp(
              0.0,
              1.0,
            );
        features.add({
          'type': 'Feature',
          'geometry': {
            'type': 'Polygon',
            'coordinates': [ring],
          },
          'properties': {'k': 'sfill', 'c': sColorHex, 'o': fillOpacity},
        });
      }
      features.add({
        'type': 'Feature',
        'geometry': {'type': 'LineString', 'coordinates': ring},
        'properties': {'k': 'line', 'c': sColorHex, 'o': sOpacity, 'w': 2.0},
      });
    }

    if (pRadiusKm > 0) {
      final pColorHex = VectorBasemapGpuOverlayController.rgbHex(frame.pColor);
      final pOpacity =
          (pRadiusKm <= maxWaveRadius
                  ? _calcWaveOpacity(pRadiusKm, 0, maxWaveRadius, 0.25, 1.0)
                  : _calcWaveOpacity(
                      pRadiusKm,
                      maxWaveRadius,
                      WavePainter._maxRadius2,
                      0,
                      0.25,
                    ))
              .clamp(0.0, 1.0);
      final ring = _geodesicCircleRing(
        event.latitude,
        event.longitude,
        pRadiusKm,
        segments: 48,
      );
      features.add({
        'type': 'Feature',
        'geometry': {'type': 'LineString', 'coordinates': ring},
        'properties': {'k': 'line', 'c': pColorHex, 'o': pOpacity, 'w': 2.0},
      });
    }

    final userPos = frame.user;
    if (userPos != null &&
        userPos.latitude.isFinite &&
        userPos.longitude.isFinite) {
      features.add({
        'type': 'Feature',
        'geometry': {
          'type': 'LineString',
          'coordinates': [
            [event.longitude, event.latitude],
            [userPos.longitude, userPos.latitude],
          ],
        },
        'properties': {'k': 'line', 'c': '#ffffff', 'o': 0.12, 'w': 0.6},
      });
    }
    _gpuWaveUploadPending = true;
    final generation = ++_gpuWaveGeneration;
    unawaited(
      controller
          .upsertGeoJsonGroup(
            groupId: _gpuWaveGroupId,
            slot: VectorBasemapGpuLayerSlot.eventWaves,
            data: ml.GeoJsonData.json({
              'type': 'FeatureCollection',
              'features': features,
            }),
            buildLayers: (sourceId) => [
              ml.FillStyleLayer(
                id: 'rq_lyr_${_gpuWaveGroupId}_fill',
                sourceId: sourceId,
                filter: const ml.Expression<bool>.raw([
                  '==',
                  ['get', 'k'],
                  'sfill',
                ]),
                color: const ml.Expression<Color>.raw(['get', 'c']),
                opacity: const ml.Expression<num>.raw(['get', 'o']),
                opacityTransition: const ml.StyleTransition(
                  duration: Duration.zero,
                ),
              ),
              ml.LineStyleLayer(
                id: 'rq_lyr_${_gpuWaveGroupId}_line',
                sourceId: sourceId,
                filter: const ml.Expression<bool>.raw([
                  '==',
                  ['get', 'k'],
                  'line',
                ]),
                color: const ml.Expression<Color>.raw(['get', 'c']),
                opacity: const ml.Expression<num>.raw(['get', 'o']),
                width: const ml.Expression<num>.raw(['get', 'w']),
                opacityTransition: const ml.StyleTransition(
                  duration: Duration.zero,
                ),
              ),
            ],
          )
          .then((ok) {
            if (!mounted ||
                generation != _gpuWaveGeneration ||
                !identical(controller, _activeGpuController)) {
              return;
            }
            _gpuWaveUploadPending = false;
            if (ok) _uploadedWaveFrame = frame;
            _gpuWavesCommitted = ok;
            if (_gpuWaveDirty) {
              _gpuWaveDirty = false;
              if (!controller.isDisposed && widget.showWaves)
                _pushGpuWaveFrame(controller);
            }
          }),
    );
  }

  static ({double pRadiusKm, double sRadiusKm}) _computeWaveRadiiKm(
    QuakeMessage event,
    double elapsed,
    bool allowEstimate,
  ) {
    final tts = TravelTimeService();
    if (event.source == QuakeSourceType.sasmex) {
      return SasmexMapAnimation.waveRadiiAt(
            LatLng(event.latitude, event.longitude),
            elapsed,
            severe: event.isWarn,
            cancelled: event.isCanceled,
          ) ??
          (pRadiusKm: 0, sRadiusKm: 0);
    }
    if (tts.isLoaded) {
      var pInfo = tts.calcWaveDistance('jma2001', true, event.depth, elapsed);
      if (pInfo.radius > WavePainter._maxRadius1) {
        pInfo = tts.calcWaveDistance('jb', true, event.depth, elapsed);
      }
      var sInfo = tts.calcWaveDistance('jma2001', false, event.depth, elapsed);
      if (sInfo.radius > WavePainter._maxRadius1) {
        sInfo = tts.calcWaveDistance('jb', false, event.depth, elapsed);
      }
      return (pRadiusKm: pInfo.radius, sRadiusKm: sInfo.radius);
    }
    if (!allowEstimate) return (pRadiusKm: 0, sRadiusKm: 0);
    final depthFactor = event.depth > 0
        ? (1.0 - (event.depth / 700) * 0.15).clamp(0.85, 1.0)
        : 1.0;
    return (
      pRadiusKm: elapsed * QuakeCalculator.pWaveSpeed * depthFactor,
      sRadiusKm: elapsed * QuakeCalculator.sWaveSpeed * depthFactor,
    );
  }

  static double _calcMaxWaveRadiusForEvent(QuakeMessage event) {
    if (event.source == QuakeSourceType.sasmex) return 2000;
    final m = event.magnitude;
    return min(max(50 * m * m, 200), 2000);
  }

  static double _calcWaveOpacity(
    double radius,
    double minRadius,
    double maxRadius, [
    double minOpacity = 0,
    double maxOpacity = 1,
  ]) {
    if (radius <= minRadius * 0.2 + maxRadius * 0.8) return maxOpacity;
    if (radius >= maxRadius) return minOpacity;
    final k = 5 * (minOpacity - maxOpacity) / (maxRadius - minRadius);
    final b =
        (5 * maxOpacity * maxRadius -
            4 * minOpacity * maxRadius -
            minOpacity * minRadius) /
        (maxRadius - minRadius);
    return (k * radius + b).clamp(minOpacity, maxOpacity);
  }

  static Color _sWaveColorForEvent(QuakeMessage event, SWaveColorMode mode) {
    switch (mode) {
      case SWaveColorMode.alert:
        if (event.isWarn) return Colors.red;
        if (event.isCanceled) return Colors.grey;
        return const Color(0xFFFF9800);
      case SWaveColorMode.magnitude:
        final mag = event.magnitude;
        if (mag >= 7) return const Color(0xFF9C27B0);
        if (mag >= 6) return Colors.red;
        if (mag >= 5) return Colors.orange;
        if (mag >= 4) return Colors.yellow;
        if (mag >= 3) return Colors.green;
        if (mag >= 2) return Colors.blue;
        return Colors.grey;
      case SWaveColorMode.intensity:
        final intensity = event.maxIntensity;
        if (intensity == null) return Colors.orange;
        if (intensity <= 0) return Colors.grey;
        if (intensity <= 2) return const Color(0xFF5FCFFF);
        if (intensity <= 4) return const Color(0xFF3FAFFF);
        if (intensity <= 5) return const Color(0xFF5FDF8F);
        if (intensity <= 6) return const Color(0xFFF7E757);
        if (intensity <= 7) return const Color(0xFFFF8F00);
        if (intensity <= 8) return const Color(0xFFFF4F00);
        if (intensity <= 9) return const Color(0xFFDF0F0F);
        return const Color(0xFF7F007F);
    }
  }

  static List<List<double>> _geodesicCircleRing(
    double latDeg,
    double lonDeg,
    double radiusKm, {
    int segments = 72,
  }) {
    const earthRadiusKm = 6371.0088;
    final lat1 = latDeg * pi / 180.0;
    final lon1 = lonDeg * pi / 180.0;
    final ang = (radiusKm / earthRadiusKm).clamp(0.0, pi * 0.99);
    final sinLat1 = sin(lat1);
    final cosLat1 = cos(lat1);
    final sinAng = sin(ang);
    final cosAng = cos(ang);
    final ring = <List<double>>[];
    for (var i = 0; i <= segments; i++) {
      final brng = (i % segments) * (2.0 * pi / segments);
      final sinLat2 = (sinLat1 * cosAng + cosLat1 * sinAng * cos(brng)).clamp(
        -1.0,
        1.0,
      );
      final lat2 = asin(sinLat2);
      final lon2 =
          lon1 +
          atan2(sin(brng) * sinAng * cosLat1, cosAng - sinLat1 * sinLat2);
      ring.add([lon2 * 180.0 / pi, (lat2 * 180.0 / pi).clamp(-85.0, 85.0)]);
    }
    return ring;
  }

  static String _resolveEpicenterLabel(QuakeMessage event) {
    final title = event.infoTypeName?.trim() ?? '';
    final isForeignVolcano = title.contains('遠地噴火');
    final isForeign = title.contains('遠地地震') || title.contains('海外');
    if (event.isCanceled) return '已取消';
    if (event.isAssumption) {
      return !event.isInfoEvent &&
              const {
                QuakeSourceType.wolfx,
                QuakeSourceType.jma_fan,
              }.contains(event.source)
          ? 'PLUM所得假定震源'
          : '假定震源';
    }
    if (isForeignVolcano) return '遠地噴火に関する情報';
    if (isForeign) return '遠地地震に関する情報';
    if (event.magnitude < 0) return '規模 調査中';
    return 'M${event.magnitude.toStringAsFixed(1)}';
  }

  static Size _epicenterSpriteSize(String? label) {
    if (label == null || label.isEmpty) {
      return const Size(44.0, 44.0);
    }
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
    return Size(halfW * 2, 76.0);
  }

  static void _paintEpicenterSprite(
    Canvas canvas,
    Size size, {
    required bool showCrosshair,
    String? label,
  }) {
    final center = Offset(size.width / 2, size.height / 2);
    if (showCrosshair) {
      const crossSize = 14.0;
      final glowPaint = Paint()
        ..color = Colors.red.withValues(alpha: 0.3)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 6.0
        ..strokeCap = StrokeCap.round;
      canvas.drawLine(
        Offset(center.dx - crossSize, center.dy - crossSize),
        Offset(center.dx + crossSize, center.dy + crossSize),
        glowPaint,
      );
      canvas.drawLine(
        Offset(center.dx + crossSize, center.dy - crossSize),
        Offset(center.dx - crossSize, center.dy + crossSize),
        glowPaint,
      );
      final paint = Paint()
        ..color = Colors.red
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.5
        ..strokeCap = StrokeCap.round;
      canvas.drawLine(
        Offset(center.dx - crossSize, center.dy - crossSize),
        Offset(center.dx + crossSize, center.dy + crossSize),
        paint,
      );
      canvas.drawLine(
        Offset(center.dx + crossSize, center.dy - crossSize),
        Offset(center.dx - crossSize, center.dy + crossSize),
        paint,
      );
    }
    if (label != null && label.isNotEmpty) {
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

  Widget _buildCpuFallback(BuildContext context) =>
      _buildCpuLayer(includeWaves: widget.showWaves, includeMarker: true);

  Widget _buildCpuLayer({
    required bool includeWaves,
    required bool includeMarker,
  }) {
    return Builder(
      builder: (innerContext) {
        final camera = MapCamera.of(innerContext);
        final waveRepaint = includeWaves && widget.nativeFrame == null
            ? EventAnimationClock.instance.listenableForFrameRate(
                widget.frameRate,
              )
            : null;
        return RepaintBoundary(
          child: CustomPaint(
            painter: WavePainter(
              event: widget.event,
              camera: camera,
              showWaves: includeWaves,
              userPosition: widget.userPosition,
              colorMode: widget.colorMode,
              blinkOn: widget.blinkOn,
              blinkListenable: includeMarker ? widget.blinkListenable : null,
              pWaveColor: widget.pWaveColor,
              sWaveColor: widget.sWaveColor,
              showCrosshair: includeMarker && widget.showCrosshair,
              showEpicenterLabel: includeMarker && widget.showEpicenterLabel,
              displayClock: widget.displayClock,
              nativeFrame: widget.nativeFrame,
              allowEstimate: _tableLoadFailed,
              repaint: waveRepaint,
            ),
            size: Size.infinite,
            isComplex: true,
            willChange: includeWaves,
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    if (VectorBasemapGpuOverlayScope.useNativeLayersOf(context)) {
      if (!QuakeCalculator.isUsableMapCoordinate(
        widget.event.latitude,
        widget.event.longitude,
      ))
        return const SizedBox.shrink();
      final hasMarker = widget.showCrosshair || widget.showEpicenterLabel;
      final label = widget.showEpicenterLabel
          ? _resolveEpicenterLabel(widget.event)
          : null;
      return hasMarker
          ? GpuBadgeMarkerLayer(
              slot: VectorBasemapGpuLayerSlot.eventMarkers,
              visible: widget.blinkListenable != null || widget.blinkOn,
              blinkListenable: widget.blinkListenable,
              markers: [
                GpuBadgeMarker(
                  coordinate: LatLng(
                    widget.event.latitude,
                    widget.event.longitude,
                  ),
                  spriteKey:
                      'qw_epi_${widget.showCrosshair ? 1 : 0}_${label?.hashCode ?? 0}_${label?.length ?? 0}',
                  logicalSize: _epicenterSpriteSize(label),
                  sortKey: widget.showWaves ? 110.0 : 100.0,
                  paintSprite: (canvas, size) => _paintEpicenterSprite(
                    canvas,
                    size,
                    showCrosshair: widget.showCrosshair,
                    label: label,
                  ),
                ),
              ],
              fallbackBuilder: (_) => const SizedBox.shrink(),
            )
          : const SizedBox.shrink();
    }
    return _buildCpuFallback(context);
  }
}

class WavePainter extends CustomPainter {
  final QuakeMessage event;
  final MapCamera camera;
  final bool showWaves;
  final LatLng? userPosition;
  final SWaveColorMode colorMode;
  final bool blinkOn;
  final ValueListenable<bool>? blinkListenable;
  final Color? pWaveColor;
  final Color? sWaveColor;
  final bool showCrosshair;
  final bool showEpicenterLabel;
  final DateTime Function()? displayClock;

  final bool allowEstimate;
  final NativeWaveFrame? nativeFrame;

  static const double _maxRadius1 = 2000;
  static const double _maxRadius2 = 10000;

  WavePainter({
    required this.event,
    required this.camera,
    this.showWaves = true,
    this.userPosition,
    this.colorMode = SWaveColorMode.alert,
    this.blinkOn = true,
    this.blinkListenable,
    this.pWaveColor,
    this.sWaveColor,
    this.showCrosshair = true,
    this.showEpicenterLabel = true,
    this.displayClock,
    this.allowEstimate = true,
    this.nativeFrame,
    Listenable? repaint,
  }) : super(
         repaint: blinkListenable == null
             ? repaint
             : Listenable.merge([repaint, blinkListenable]),
       );

  double _calcMaxWaveRadius() {
    if (event.source == QuakeSourceType.sasmex) return 2000;
    final m = event.magnitude;
    return min(max(50 * m * m, 200), 2000);
  }

  double _calcOpacity(
    double radius,
    double minRadius,
    double maxRadius, [
    double minOpacity = 0,
    double maxOpacity = 1,
  ]) {
    if (radius <= minRadius * 0.2 + maxRadius * 0.8) return maxOpacity;
    if (radius >= maxRadius) return minOpacity;
    final k = 5 * (minOpacity - maxOpacity) / (maxRadius - minRadius);
    final b =
        (5 * maxOpacity * maxRadius -
            4 * minOpacity * maxRadius -
            minOpacity * minRadius) /
        (maxRadius - minRadius);
    return (k * radius + b).clamp(minOpacity, maxOpacity);
  }

  @override
  void paint(Canvas canvas, Size size) {
    final native = nativeFrame;
    final elapsed = showWaves && native == null
        ? QuakeCalculator.getElapsedSeconds(
            QuakeTime.normalizedOriginLocal(event),
            displayClock?.call() ?? NtpService().now,
          )
        : null;

    final isValidHypo = QuakeCalculator.isUsableMapCoordinate(
      event.latitude,
      event.longitude,
    );
    if (!isValidHypo) return;

    final centerLatLng = WorldWrap.latLngClosestToCamera(
      LatLng(event.latitude, event.longitude),
      camera,
    );
    final centerPos = camera.getOffsetFromOrigin(centerLatLng);

    if (centerPos.dx < -200 ||
        centerPos.dx > size.width + 200 ||
        centerPos.dy < -200 ||
        centerPos.dy > size.height + 200) {
      return;
    }

    if (!showWaves || !(native?.started ?? (elapsed! >= 0))) {
      _drawEpicenter(canvas, centerPos);
      return;
    }

    final maxWaveRadius = _calcMaxWaveRadius();

    double pRadiusKm = 0;
    double sRadiusKm = 0;

    if (native != null) {
      pRadiusKm = native.pRadiusKm;
      sRadiusKm = native.sRadiusKm;
    } else if (event.source == QuakeSourceType.sasmex) {
      final radii = SasmexMapAnimation.waveRadiiAt(
        centerLatLng,
        elapsed!,
        severe: event.isWarn,
        cancelled: event.isCanceled,
      );
      if (radii == null) {
        _drawEpicenter(canvas, centerPos);
        return;
      }
      pRadiusKm = radii.pRadiusKm;
      sRadiusKm = radii.sRadiusKm;
    } else {
      final radii = _QuakeWaveLayerState._computeWaveRadiiKm(
        event,
        elapsed!,
        allowEstimate,
      );
      pRadiusKm = radii.pRadiusKm;
      sRadiusKm = radii.sRadiusKm;
    }

    final double pRadiusPx = _getPixelRadius(pRadiusKm, centerLatLng.latitude);
    final double sRadiusPx = _getPixelRadius(sRadiusKm, centerLatLng.latitude);

    if (showWaves) {
      if (sRadiusPx > 0 && sRadiusKm <= _maxRadius2) {
        final opacity = sRadiusKm <= maxWaveRadius
            ? _calcOpacity(sRadiusKm, 0, maxWaveRadius, 0.25, 1.0)
            : _calcOpacity(sRadiusKm, maxWaveRadius, _maxRadius2, 0, 0.25);
        _drawSWaveFill(
          canvas,
          centerPos,
          sRadiusPx,
          centerLatLng.latitude,
          opacity,
          sRadiusKm <= maxWaveRadius,
          sRadiusKm,
        );
      }
      if (pRadiusPx > 0 && pRadiusKm <= _maxRadius2) {
        final opacity = pRadiusKm <= maxWaveRadius
            ? _calcOpacity(pRadiusKm, 0, maxWaveRadius, 0.25, 1.0)
            : _calcOpacity(pRadiusKm, maxWaveRadius, _maxRadius2, 0, 0.25);
        _drawPWave(canvas, centerPos, pRadiusPx, opacity);
      }
      if (sRadiusPx > 0 && sRadiusKm <= _maxRadius2) {
        final opacity = sRadiusKm <= maxWaveRadius
            ? _calcOpacity(sRadiusKm, 0, maxWaveRadius, 0.25, 1.0)
            : _calcOpacity(sRadiusKm, maxWaveRadius, _maxRadius2, 0, 0.25);
        _drawSWave(canvas, centerPos, sRadiusPx, opacity);
      }
    }

    if (showWaves && userPosition != null) {
      _drawUserLocationIndicator(canvas, centerLatLng, elapsed, size);
    }

    _drawEpicenter(canvas, centerPos);
  }

  void _drawEpicenter(Canvas canvas, Offset center) {
    final visible = blinkListenable?.value ?? blinkOn;
    if (visible && showCrosshair) {
      _drawCrosshair(canvas, center);
    }

    if (visible && showEpicenterLabel) {
      _drawEpicenterLabel(canvas, center);
    }
  }

  void _drawPWave(
    Canvas canvas,
    Offset center,
    double radiusPx,
    double opacity,
  ) {
    final pPaint = Paint()
      ..color = (pWaveColor ?? Colors.white).withValues(
        alpha: opacity.clamp(0.0, 1.0),
      )
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2;
    canvas.drawCircle(center, radiusPx, pPaint);
  }

  Color _getSWaveColor() {
    switch (colorMode) {
      case SWaveColorMode.alert:
        if (event.isWarn) return Colors.red;
        if (event.isCanceled) return Colors.grey;
        return const Color(0xFFFF9800);
      case SWaveColorMode.magnitude:
        final mag = event.magnitude;
        if (mag >= 7) return const Color(0xFF9C27B0);
        if (mag >= 6) return Colors.red;
        if (mag >= 5) return Colors.orange;
        if (mag >= 4) return Colors.yellow;
        if (mag >= 3) return Colors.green;
        if (mag >= 2) return Colors.blue;
        return Colors.grey;
      case SWaveColorMode.intensity:
        final intensity = event.maxIntensity;
        if (intensity == null) return Colors.orange;
        if (intensity <= 0) return Colors.grey;
        if (intensity <= 2) return const Color(0xFF5FCFFF);
        if (intensity <= 4) return const Color(0xFF3FAFFF);
        if (intensity <= 5) return const Color(0xFF5FDF8F);
        if (intensity <= 6) return const Color(0xFFF7E757);
        if (intensity <= 7) return const Color(0xFFFF8F00);
        if (intensity <= 8) return const Color(0xFFFF4F00);
        if (intensity <= 9) return const Color(0xFFDF0F0F);
        return const Color(0xFF7F007F);
    }
  }

  void _drawSWave(
    Canvas canvas,
    Offset center,
    double radiusPx,
    double opacity,
  ) {
    final Color waveColor = sWaveColor ?? _getSWaveColor();
    final sPaint = Paint()
      ..color = waveColor.withValues(alpha: opacity.clamp(0.0, 1.0))
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2;
    canvas.drawCircle(center, radiusPx, sPaint);
  }

  void _drawSWaveFill(
    Canvas canvas,
    Offset center,
    double radiusPx,
    double latitude,
    double opacity,
    bool showFill,
    double sRadiusKm,
  ) {
    if (!showFill) return;
    final Color waveColor = sWaveColor ?? _getSWaveColor();
    final fillOpacity = _calcOpacity(sRadiusKm, 0, _calcMaxWaveRadius()) * 0.25;
    final gradient = RadialGradient(
      center: Alignment.center,
      radius: 1.0,
      colors: [
        waveColor.withValues(alpha: 0),
        waveColor.withValues(alpha: fillOpacity.clamp(0.0, 1.0)),
      ],
      stops: const [0.0, 1.0],
    );

    final shaderRect = Rect.fromCircle(center: center, radius: radiusPx);
    final sFill = Paint()
      ..shader = gradient.createShader(shaderRect)
      ..style = PaintingStyle.fill;
    canvas.drawCircle(center, radiusPx, sFill);
  }

  void _drawUserLocationIndicator(
    Canvas canvas,
    LatLng epicenter,
    double? elapsed,
    Size size,
  ) {
    final rawUserLatLng = userPosition!;
    final userLatLng = WorldWrap.latLngClosestToCamera(rawUserLatLng, camera);
    final userPos = camera.getOffsetFromOrigin(userLatLng);

    if (userPos.dx < -100 ||
        userPos.dx > size.width + 100 ||
        userPos.dy < -100 ||
        userPos.dy > size.height + 100) {
      return;
    }

    final progress = nativeFrame != null
        ? nativeFrame!.progress
        : _legacyProgress(epicenter, rawUserLatLng, elapsed!);
    if (progress == null) return;
    final (pProgress, sProgress) = progress;
    _drawReceiverProgress(canvas, epicenter, userPos, pProgress, sProgress);
  }

  (double, double)? _legacyProgress(
    LatLng epicenter,
    LatLng rawUserLatLng,
    double elapsed,
  ) {
    final distanceKm = QuakeCalculator.haversineDistance(
      epicenter.latitude,
      epicenter.longitude,
      rawUserLatLng.latitude,
      rawUserLatLng.longitude,
    );

    if (distanceKm <= 0) return null;

    final tts = TravelTimeService();
    double pArrivalTime;
    double sArrivalTime;

    if (event.source == QuakeSourceType.sasmex) {
      pArrivalTime = max(0, distanceKm / 8 - 7);
      sArrivalTime = SasmexMapAnimation.sArrivalSeconds(distanceKm);
    } else if (tts.isLoaded) {
      final tableName = distanceKm <= _maxRadius1 ? 'jma2001' : 'jb';
      pArrivalTime = tts.calcReachTime(
        tableName,
        true,
        event.depth,
        distanceKm,
      );
      sArrivalTime = tts.calcReachTime(
        tableName,
        false,
        event.depth,
        distanceKm,
      );
    } else {
      final depthFactor = event.depth > 0
          ? (1.0 - (event.depth / 700) * 0.15).clamp(0.85, 1.0)
          : 1.0;
      pArrivalTime = distanceKm / (QuakeCalculator.pWaveSpeed * depthFactor);
      sArrivalTime = distanceKm / (QuakeCalculator.sWaveSpeed * depthFactor);
    }

    final double pProgress = elapsed >= pArrivalTime
        ? 1.0
        : (elapsed / pArrivalTime).clamp(0.0, 1.0);
    final double sProgress = elapsed >= sArrivalTime
        ? 1.0
        : (elapsed / sArrivalTime).clamp(0.0, 1.0);

    return (pProgress, sProgress);
  }

  void _drawReceiverProgress(
    Canvas canvas,
    LatLng epicenter,
    Offset userPos,
    double pProgress,
    double sProgress,
  ) {
    final sColor = _getSWaveColor();

    final outerGlow = Paint()
      ..color = Colors.white.withValues(alpha: 0.08)
      ..style = PaintingStyle.fill;
    canvas.drawCircle(userPos, 16, outerGlow);

    final outerRing = Paint()
      ..color = Colors.white.withValues(alpha: 0.25)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0;
    canvas.drawCircle(userPos, 14, outerRing);

    if (pProgress > 0 && pProgress < 1.0) {
      final pArcPaint = Paint()
        ..color = Colors.cyanAccent.withValues(alpha: 0.7)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.5
        ..strokeCap = StrokeCap.round;
      final arcRect = Rect.fromCircle(center: userPos, radius: 14);
      canvas.drawArc(arcRect, -pi / 2, 2 * pi * pProgress, false, pArcPaint);
    }

    if (sProgress > 0 && sProgress < 1.0) {
      final sArcPaint = Paint()
        ..color = sColor.withValues(alpha: 0.9)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.5
        ..strokeCap = StrokeCap.round;
      final arcRect = Rect.fromCircle(center: userPos, radius: 9);
      canvas.drawArc(arcRect, -pi / 2, 2 * pi * sProgress, false, sArcPaint);
    }

    if (sProgress >= 1.0) {
      final arrivedPaint = Paint()
        ..color = Colors.red.withValues(alpha: 0.6)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.5;
      canvas.drawCircle(userPos, 12, arrivedPaint);
    }

    final centerDot = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.fill;
    canvas.drawCircle(userPos, 3.5, centerDot);

    final centerBorder = Paint()
      ..color = Colors.black.withValues(alpha: 0.4)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    canvas.drawCircle(userPos, 3.5, centerBorder);

    if (sProgress < 1.0 && pProgress > 0) {
      final dirPaint = Paint()
        ..color = Colors.white.withValues(alpha: 0.1)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.5;
      final epicenterPos = camera.getOffsetFromOrigin(epicenter);
      canvas.drawLine(epicenterPos, userPos, dirPaint);
    }
  }

  double _getPixelRadius(double km, double latitude) {
    final double zoom = camera.zoom;
    return km * (pow(2, zoom) / (40075.017 * cos(latitude * pi / 180) / 256));
  }

  void _drawCrosshair(Canvas canvas, Offset center) {
    final crossSize = 14.0;

    final glowPaint = Paint()
      ..color = Colors.red.withValues(alpha: 0.3)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 6.0
      ..strokeCap = StrokeCap.round;

    canvas.drawLine(
      Offset(center.dx - crossSize, center.dy - crossSize),
      Offset(center.dx + crossSize, center.dy + crossSize),
      glowPaint,
    );
    canvas.drawLine(
      Offset(center.dx + crossSize, center.dy - crossSize),
      Offset(center.dx - crossSize, center.dy + crossSize),
      glowPaint,
    );

    final paint = Paint()
      ..color = Colors.red
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.5
      ..strokeCap = StrokeCap.round;

    canvas.drawLine(
      Offset(center.dx - crossSize, center.dy - crossSize),
      Offset(center.dx + crossSize, center.dy + crossSize),
      paint,
    );
    canvas.drawLine(
      Offset(center.dx + crossSize, center.dy - crossSize),
      Offset(center.dx - crossSize, center.dy + crossSize),
      paint,
    );
  }

  void _drawEpicenterLabel(Canvas canvas, Offset center) {
    String label;
    final title = event.infoTypeName?.trim() ?? '';
    final isForeignVolcano = title.contains('遠地噴火');
    final isForeign = title.contains('遠地地震') || title.contains('海外');
    if (event.isCanceled) {
      label = '已取消';
    } else if (event.isAssumption) {
      label =
          !event.isInfoEvent &&
              const {
                QuakeSourceType.wolfx,
                QuakeSourceType.jma_fan,
              }.contains(event.source)
          ? 'PLUM所得假定震源'
          : '假定震源';
    } else if (isForeignVolcano) {
      label = '遠地噴火に関する情報';
    } else if (isForeign) {
      label = '遠地地震に関する情報';
    } else if (event.magnitude < 0) {
      label = '規模 調査中';
    } else {
      label = 'M${event.magnitude.toStringAsFixed(1)}';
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
  bool shouldRepaint(covariant WavePainter oldDelegate) {
    if (oldDelegate.blinkListenable != blinkListenable) return true;
    if (!showWaves && !oldDelegate.showWaves) {
      return oldDelegate.event != event ||
          oldDelegate.camera != camera ||
          oldDelegate.userPosition != userPosition ||
          oldDelegate.blinkOn != blinkOn ||
          oldDelegate.showCrosshair != showCrosshair ||
          oldDelegate.showEpicenterLabel != showEpicenterLabel;
    }
    return oldDelegate.event != event ||
        oldDelegate.camera != camera ||
        oldDelegate.displayClock != displayClock ||
        oldDelegate.nativeFrame != nativeFrame ||
        oldDelegate.userPosition != userPosition ||
        oldDelegate.colorMode != colorMode ||
        oldDelegate.blinkOn != blinkOn ||
        oldDelegate.pWaveColor != pWaveColor ||
        oldDelegate.sWaveColor != sWaveColor ||
        oldDelegate.showCrosshair != showCrosshair ||
        oldDelegate.showEpicenterLabel != showEpicenterLabel;
  }
}
