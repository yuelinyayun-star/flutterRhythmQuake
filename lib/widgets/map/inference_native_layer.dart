part of 'quake_map_view.dart';

/// Same painter distribution as the Flutter marker. Only its geographic
/// placement is native; there is no visible Flutter overlay during upload.
class _InferenceMarkers extends StatelessWidget {
  const _InferenceMarkers({
    required this.markers,
    required this.slot,
    this.eventIds = const [],
    this.candidateLabel,
  });
  final List<Marker> markers;
  final VectorBasemapGpuLayerSlot slot;
  final List<String> eventIds;
  final String? candidateLabel;

  @override
  Widget build(BuildContext context) {
    if (!VectorBasemapGpuOverlayScope.useNativeLayersOf(context))
      return MarkerLayer(markers: markers);
    final zoom = MapInheritedModel.maybeZoomOf(context) ?? 4.0;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    // Atlas rasterization only changes at a physical pixel boundary, not every
    // fractional camera zoom. Geometry/placement still tracks every GPU frame.
    double rasterDiameter(double d) => (d * dpr).roundToDouble() / dpr;
    final sprites = <TsunamiNativeSprite>[];
    final revisions = <Object>[];
    for (var i = 0; i < markers.length; i++) {
      final m = markers[i], child = m.child;
      final event = i < eventIds.length ? eventIds[i] : '';
      late Widget ink;
      late Object key;
      var shift = Offset.zero;
      double pad = 16;
      if (child is _NiedHypMapCandidateMarkerVisual) {
        final d = rasterDiameter(_NiedHypMapCandidateMarkerVisual.diameterAt(zoom));
        ink = _NiedHypMapCandidateMarkerVisual(
          label: child.label,
          depthText: child.depthText,
          color: child.color,
          temporary: child.temporary,
          selected: child.selected,
          renderDiameter: d,
        );
        key = (
          'hyp',
          child.label,
          child.depthText,
          child.color,
          child.temporary,
          child.selected,
          d,
        );
      } else if (child is _EstimatedEpicenterMarkerVisual) {
        if (!child.visible) continue;
        final d = rasterDiameter(_EstimatedEpicenterMarkerVisual.diameterAt(zoom));
        ink = _EstimatedEpicenterMarkerVisual(
          color: child.color,
          maxShindo: child.maxShindo,
          depthKm: child.depthKm,
          sourceError: child.sourceError,
          renderDiameter: d,
        );
        key = (
          'estimate',
          child.color,
          child.maxShindo,
          child.depthKm,
          child.sourceError,
          d,
        );
        // The existing Row deliberately permits overflow (large text and shadow).
        // Measure its actual intrinsic width using the original inherited font.
        final scaler = MediaQuery.textScalerOf(context);
        final style = DefaultTextStyle.of(context).style;
        final direction = Directionality.of(context);
        final label = child.depthKm == null
            ? '--'
            : '${child.depthKm!.round()}km';
        final err = child.sourceError == null
            ? '--'
            : child.sourceError!.toStringAsFixed(2);
        double width(String s, double fs, FontWeight w) {
          final tp = TextPainter(
            text: TextSpan(
              text: s,
              style: style.copyWith(fontSize: fs, fontWeight: w, height: 1),
            ),
            textDirection: direction,
            textScaler: scaler,
            locale: Localizations.maybeLocaleOf(context),
          )..layout();
          try {
            return tp.width;
          } finally {
            tp.dispose();
          }
        }

        final total =
            width(
              child.maxShindo < 0 ? '--' : '${child.maxShindo}',
              11,
              FontWeight.w900,
            ) +
            5 +
            width('$label  误差$err', 10, FontWeight.w800);
        pad = math.max(
          pad,
          (total + d / 2 + 4 - m.width / 2 + 16).ceilToDouble(),
        );
      } else {
        // The candidate label is already built with its original DecoratedBox,
        // padding and Text. Move its explicit translate into the native anchor.
        final transform = (child as IgnorePointer).child! as Transform;
        final t = transform.transform.getTranslation();
        ink = transform.child!;
        shift = Offset(t.x, t.y);
        key = ('candidate', candidateLabel);
      }
      final alignment = m.alignment ?? Alignment.center;
      final offset =
          shift + Offset(m.width * alignment.x / 2, m.height * alignment.y / 2);
      final body = Padding(padding: EdgeInsets.all(pad), child: ink);
      final size = Size(m.width + 2 * pad, m.height + 2 * pad);
      final key2 = (key, pad);
      sprites.add(
        TsunamiNativeSprite(
          latitude: m.point.latitude,
          longitude: m.point.longitude,
          size: size,
          body: body,
          offset: offset,
          visualKey: key2,
          attributes: {
            'sourceEventId': event,
            'rqProduct': slot.name,
            'rqRole': child is _NiedHypMapCandidateMarkerVisual
                ? 'hyp'
                : child is _EstimatedEpicenterMarkerVisual
                ? 'epicenter'
                : 'candidateLabel',
          },
        ),
      );
      revisions.add((key2, m.point.latitude, m.point.longitude, event, offset));
    }
    if (sprites.isEmpty) return const SizedBox.shrink();
    return TsunamiNativeMarkerLayer(
      groupPrefix: slot.name,
      revision: _InferenceRevision(revisions),
      slot: slot,
      sprites: sprites,
      controls: const SizedBox.shrink(),
      keepRecentSprites: 32,
    );
  }
}

class _InferenceRevision {
  const _InferenceRevision(this.rows);
  final List<Object> rows;
  @override
  bool operator ==(Object o) =>
      o is _InferenceRevision && listEquals(rows, o.rows);
  @override
  int get hashCode => Object.hashAll(rows);
}

class _InferenceShapes extends StatefulWidget {
  const _InferenceShapes({
    required this.slot,
    this.circles = const [],
    this.dots = const [],
    this.eventId = '',
  });
  final VectorBasemapGpuLayerSlot slot;
  final List<CircleMarker<Object>> circles;
  final List<StationDot> dots;
  final String eventId;

  @override
  State<_InferenceShapes> createState() => _InferenceShapesState();
}

class _InferenceShapesState extends State<_InferenceShapes> {
  static int seq = 0;
  late final group = '${widget.slot.name}_${++seq}';
  VectorBasemapGpuOverlayController? ctrl;
  Object? previous;
  int epoch = 0;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    sync();
  }

  @override
  void didUpdateWidget(_InferenceShapes old) {
    super.didUpdateWidget(old);
    sync();
  }

  @override
  void dispose() {
    ++epoch;
    final c = ctrl;
    if (c != null && !c.isDisposed) unawaited(c.removeGroup(group));
    super.dispose();
  }

  void sync() {
    final gpu = VectorBasemapGpuOverlayScope.useNativeLayersOf(context);
    final c = gpu
        ? VectorBasemapGpuOverlayScope.maybeOf(context)?.controller
        : null;
    if (!identical(ctrl, c)) {
      final old = ctrl;
      ctrl = c;
      previous = null;
      ++epoch;
      if (old != null && !old.isDisposed) unawaited(old.removeGroup(group));
    }
    if (c == null || c.isDisposed) return;
    final phase = widget.slot == VectorBasemapGpuLayerSlot.niedInferencePhases;
    final zoom = widget.circles.isEmpty
        ? 0
        : (MapInheritedModel.maybeZoomOf(context) ?? 4).ceil();
    final revision = (
      widget.eventId,
      _InferenceRevision([
        for (final row in widget.circles)
          (
            row.point,
            row.radius,
            row.color,
            row.borderColor,
            row.borderStrokeWidth,
            zoom,
          ),
        for (final dot in widget.dots)
          (
            dot.coordinate,
            dot.radius,
            dot.color,
            dot.fillOpacity,
            dot.borderOpacity,
            dot.borderWidth,
          ),
      ]),
    );
    if (previous == revision) return;
    previous = revision;
    final id = ++epoch;
    if (widget.circles.isEmpty && widget.dots.isEmpty) {
      unawaited(c.removeGroup(group));
      return;
    }
    final data = phase
        ? stationDotsReferenceGeoJson(widget.dots, false)
        : {
            'type': 'FeatureCollection',
            'features': [
              for (final row in widget.circles)
                {
                  'type': 'Feature',
                  'geometry': {
                    'type': 'Polygon',
                    'coordinates': [
                      inferenceProjectedRing(row.point, row.radius, zoom),
                    ],
                  },
                  'properties': {
                    'fc': VectorBasemapGpuOverlayController.rgbHex(row.color),
                    'fo': row.color.a,
                    'lc': VectorBasemapGpuOverlayController.rgbHex(
                      row.borderColor,
                    ),
                    'lo': row.borderColor.a,
                    'lw': row.borderStrokeWidth,
                    'sourceEventId': widget.eventId,
                    'rqProduct': widget.slot.name,
                  },
                },
            ],
          };
    unawaited(
      c
          .upsertGeoJsonGroup(
            groupId: group,
            slot: widget.slot,
            traceLabel: widget.slot.name,
            data: ml.GeoJsonData.json(data),
            buildLayers: (src) => phase
                ? [
                    buildStationDotCircleStyle(
                      id: 'rq_lyr_$group',
                      sourceId: src,
                      sizeWithCameraZoom: false,
                    ),
                  ]
                : [
                    // CirclePainter paints transparent-centred strokes before translucent fill.
                    ml.LineStyleLayer(
                      id: 'rq_lyr_${group}_stroke',
                      sourceId: src,
                      color: const ml.Expression<Color>.raw(['get', 'lc']),
                      opacity: const ml.Expression<num>.raw(['get', 'lo']),
                      width: const ml.Expression<num>.raw(['get', 'lw']),
                      join: const ml.Literal(ml.LineJoin.round),
                    ),
                    ml.FillStyleLayer(
                      id: 'rq_lyr_${group}_fill',
                      sourceId: src,
                      color: const ml.Expression<Color>.raw(['get', 'fc']),
                      opacity: const ml.Expression<num>.raw(['get', 'fo']),
                    ),
                  ],
          )
          .then((ok) {
            if (!ok && mounted && id == epoch && !c.isDisposed) {
              previous = null;
              FlutterError.reportError(
                FlutterErrorDetails(
                  exception: StateError('MapLibre rejected $group'),
                ),
              );
            }
          }),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (VectorBasemapGpuOverlayScope.useNativeLayersOf(context))
      return const SizedBox.shrink();
    if (widget.slot == VectorBasemapGpuLayerSlot.niedInferencePhases)
      return StationDotPainterLayer(dots: widget.dots);
    return CircleLayer(circles: widget.circles);
  }
}

/// FlutterMap CirclePainter uses Distance.offset(south), then draws a flat
/// *Mercator screen circle*. A geodesic longitude/latitude ring would silently
/// change that existing convention. Preserve unwrapped longitude at ±180°;
/// bound chord error to 0.08 logical pixel up to the next whole zoom.
List<List<double>> inferenceProjectedRing(
  LatLng at,
  double meters,
  int ceilZoom,
) {
  const crs = Epsg3857();
  final center = crs.latLngToOffset(at, 0);
  final south = crs.latLngToOffset(const Distance().offset(at, meters, 180), 0);
  final r = (center - south).distance;
  final radiusPixels = r * math.pow(2, ceilZoom);
  final n = math.max(
    32,
    (math.pi /
            math.acos(
              (1 - 0.08 / math.max(radiusPixels, 0.08)).clamp(-1.0, 1.0),
            ))
        .ceil(),
  );
  final points = <List<double>>[];
  for (var k = 0; k < n; k++) {
    final theta = k * (2 * math.pi / n);
    final x = center.dx + r * math.cos(theta),
        y = center.dy + r * math.sin(theta);
    final pt = crs.offsetToLatLng(Offset(x, y), 0);
    points.add([x / 256 * 360 - 180, pt.latitude]);
  }
  points.add(points.first);
  return points;
}

/// Offstage cannot hide MapLibre layers. Unmount their owners when the same
/// existing diagnostic suppression selects none/withoutInference, removing
/// the corresponding native groups instead of leaving a ghost on the map.
class _InferencePaintGate extends StatelessWidget {
  const _InferencePaintGate({required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context) {
    if (!VectorBasemapGpuOverlayScope.useNativeLayersOf(context)) {
      return RuntimePaintGate(
        mapOnly: false,
        hideWhen: ProbePainting.withoutInference,
        child: child,
      );
    }
    return ValueListenableBuilder<ProbePainting>(
      valueListenable: RuntimeRenderingProbe.painting,
      child: child,
      builder: (_, mode, content) =>
          mode == ProbePainting.none || mode == ProbePainting.withoutInference
          ? const SizedBox.shrink()
          : content!,
    );
  }
}

// Receives the already-filtered visible events; no source policy is duplicated.
Widget buildPAlertInferenceMapLayers(List<SeismicActiveEvent> palertSources) {
  if (palertSources.isEmpty) {
    return const SizedBox.shrink();
  }
  return Stack(
    children: [
      for (final event in palertSources)
        buildNiedEstimateMapLayers(
          estimate: event.estimate!,
          maxShindo: event.maxShindo,
          accent: const Color(0xFFFFA000),
          waveColor: const Color(0xFFFFA000),
          palert: true,
          eventId: event.eventId,
        ),
      _InferenceMarkers(
        slot: VectorBasemapGpuLayerSlot.palertInferenceMarker,
        eventIds: [for (final event in palertSources) event.eventId],
        markers: [
          for (final event in palertSources)
            Marker(
              width: 220,
              height: 56,
              point: LatLng(
                event.estimate!.latitude,
                event.estimate!.longitude,
              ),
              alignment: Alignment.center,
              child: _NiedHypMapCandidateMarkerVisual(
                label:
                    event.estimate!.diagnostics['nied_dart_hyp_selected'] ==
                        true
                    ? '当前'
                    : '震源 ${event.estimate!.diagnostics['selected_detection_id'] ?? ''}',
                depthText: _QuakeMapViewState._niedHypMapSourceDetail(
                  event.estimate!,
                ),
                color: const Color(0xFFFFA000),
                temporary: false,
                selected:
                    event.estimate!.diagnostics['nied_dart_hyp_selected'] ==
                    true,
              ),
            ),
        ],
      ),
    ],
  );
}
