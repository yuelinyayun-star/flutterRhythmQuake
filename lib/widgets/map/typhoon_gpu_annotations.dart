part of 'typhoon_layer.dart';

// Rasterize the already established glyphs into the native atlas only.
// MapLibre, not a Flutter overlay, places the sprites at their geographic
// anchors. All offsets are in logical pixels. No text substitution or new
// collision strategy is introduced.
typedef _TyStamp = ({Object content, Size size, void Function(Canvas) draw});
typedef _TyPlaced = ({String kind, LatLng at, Offset offset, Object content});

class _TyphoonNativeFrame {
  _TyphoonNativeFrame(this.dpr);
  final double dpr;
  int slots = 0;
  final leaders = <({int index, LatLng at, LatLng end, double width})>[];
  final stamps = <Object, _TyStamp>{};
  final points = <_TyPlaced>[];

  void add(
    String kind,
    LatLng at,
    Offset offset,
    Object key,
    Size size,
    void Function(Canvas) draw,
  ) {
    final content = (dpr, key);
    stamps.putIfAbsent(
      content,
      () => (content: content, size: size, draw: draw),
    );
    points.add((kind: kind, at: at, offset: offset, content: content));
  }

  void addMarker(Marker marker, BuildContext context) {
    // These are the two kinds of pointer-transparent markers produced by
    // TyphoonLayer itself. Reuse their decoration and typography by value.
    final child = (marker.child as IgnorePointer).child!;
    final size = Size(marker.width, marker.height);
    final offset = Offset(-size.width / 2, -size.height / 2);
    if (child is DecoratedBox) {
      final decoration = child.decoration;
      add('track', marker.point, offset, (size, decoration), size, (canvas) {
        final painter = decoration.createBoxPainter();
        try {
          painter.paint(canvas, Offset.zero, ImageConfiguration(size: size));
        } finally {
          painter.dispose();
        }
      });
      return;
    }
    final label = child as Text;
    final inherited = DefaultTextStyle.of(context);
    final style = inherited.style.merge(label.style);
    final direction = Directionality.of(context);
    final scaler = MediaQuery.textScalerOf(context);
    final locale = Localizations.maybeLocaleOf(context);
    final text = label.data!;
    final maxLines = inherited.maxLines;
    final widthBasis = inherited.textWidthBasis;
    final heightBehavior = inherited.textHeightBehavior;
    final p = TextPainter(
      text: TextSpan(text: text, style: style),
      textAlign: TextAlign.center,
      textDirection: direction,
      textScaler: scaler,
      locale: locale,
      maxLines: maxLines,
      textWidthBasis: widthBasis,
      textHeightBehavior: heightBehavior,
    )..layout(minWidth: size.width, maxWidth: size.width);
    final extent = Size(size.width, math.max(size.height, p.height));
    p.dispose();
    add(
      'warning',
      marker.point,
      offset,
      (
        size,
        text,
        style,
        direction,
        scaler,
        locale,
        maxLines,
        widthBasis,
        heightBehavior,
      ),
      extent,
      (canvas) {
        final painter = TextPainter(
          text: TextSpan(text: text, style: style),
          textAlign: TextAlign.center,
          textDirection: direction,
          textScaler: scaler,
          locale: locale,
          maxLines: maxLines,
          textWidthBasis: widthBasis,
          textHeightBehavior: heightBehavior,
        )..layout(minWidth: size.width, maxWidth: size.width);
        try {
          painter.paint(canvas, Offset.zero);
        } finally {
          painter.dispose();
        }
      },
    );
  }

  void addEye(LatLng point, Color color, double radius) {
    final stroke = math.max(.8, radius * .18);
    final extent = (radius + stroke / 2 + 1).ceilToDouble();
    add(
      'eye',
      point,
      Offset(-extent, -extent),
      (color, radius),
      Size.square(extent * 2),
      (canvas) {
        final center = Offset(extent, extent);
        canvas.drawCircle(center, radius, Paint()..color = color);
        canvas.drawCircle(
          center,
          radius,
          Paint()
            ..color = Colors.black.withValues(alpha: .82)
            ..style = PaintingStyle.stroke
            ..strokeWidth = stroke,
        );
      },
    );
  }

  void addAnnotation(
    LatLng at,
    String text,
    double fontSize,
    double width,
    _LabelPlacement placement,
    Offset center,
    double labelScale,
    int index,
    MapCamera camera,
  ) {
    // Relative placement: a pan with no edge/collision change must NOT
    // generate another atlas upload or GeoJSON source submission.
    Offset relative(Offset p) => Offset(
      ((p.dx - center.dx) * 1e9).round() / 1e9,
      ((p.dy - center.dy) * 1e9).round() / 1e9,
    );
    final top = relative(placement.topLeft);
    final anchor = relative(placement.anchor);
    final end = camera.unprojectAtZoom(camera.projectAtZoom(at) + anchor);
    leaders.add((
      index: index,
      at: at,
      end: end,
      width: math.max(.7, labelScale),
    ));
    // Leader geometry and sprite offset change at viewport clamps; the
    // heavyweight outlined CJK paragraph bitmap does not.
    final textAlign = placement.labelOnLeft ? TextAlign.right : TextAlign.left;
    const pad = 3.0;
    add(
      'annotation_$index',
      at,
      top - const Offset(pad, pad),
      (text, fontSize, width, textAlign),
      Size(width + 2 * pad, placement.rect.height + 2 * pad),
      (canvas) {
        for (final stroke in [true, false]) {
          final painter = _TyphoonAnnotationPainter._textPainter(
            text,
            fontSize,
            stroke: stroke,
            textAlign: textAlign,
          )..layout(maxWidth: width);
          try {
            painter.paint(canvas, const Offset(pad, pad));
          } finally {
            painter.dispose();
          }
        }
      },
    );
  }
}

class _NativeTyphoonAnnotations extends StatefulWidget {
  const _NativeTyphoonAnnotations({
    super.key,
    required this.controller,
    required this.groupId,
    required this.markers,
    required this.active,
    required this.camera,
  });
  final VectorBasemapGpuOverlayController controller;
  final String groupId;
  final List<Marker> markers;
  final List<TyphoonData> active;
  final MapCamera camera;
  @override
  State<_NativeTyphoonAnnotations> createState() =>
      _NativeTyphoonAnnotationsState();
}

class _NativeTyphoonAnnotationsState extends State<_NativeTyphoonAnnotations> {
  late final _owner = _TyphoonSpriteOwner(widget.controller, widget.groupId);
  _TyphoonNativeFrame? _markers;
  Object? _markerEnv;
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final size = constraints.biggest;
      if (!size.isFinite || size.isEmpty) return const SizedBox.shrink();
      final dpr = MediaQuery.devicePixelRatioOf(context);
      final env = (
        widget.markers,
        dpr,
        DefaultTextStyle.of(context).style,
        DefaultTextStyle.of(context).maxLines,
        DefaultTextStyle.of(context).textWidthBasis,
        DefaultTextStyle.of(context).textHeightBehavior,
        MediaQuery.textScalerOf(context),
        Directionality.of(context),
        Localizations.maybeLocaleOf(context),
      );
      if (_markerEnv != env) {
        _markerEnv = env;
        _markers = _TyphoonNativeFrame(dpr);
        for (final m in widget.markers) {
          _markers!.addMarker(m, context);
        }
      }
      final frame = _TyphoonNativeFrame(dpr)
        ..points.addAll(_markers!.points)
        ..stamps.addAll(_markers!.stamps);
      frame.slots = widget.active.length;
      _TyphoonAnnotationPainter(
        typhoons: widget.active,
        camera: widget.camera,
      )._walk(null, size, frame);
      _owner.replace(frame);
      return const SizedBox.shrink();
    },
  );
  @override
  void dispose() {
    _owner.dispose();
    super.dispose();
  }
}

// Latest-frame queue; at most one atlas build is in flight. IDs belong to this
// group and are released on style/owner withdrawal. Retain the previous set for
// one successful source replacement so an in-flight placement can finish.
class _TyphoonSpriteOwner {
  _TyphoonSpriteOwner(this.controller, this.group);
  final VectorBasemapGpuOverlayController controller;
  final String group;
  final _atlas = <Object, String>{};
  Set<Object> _previous = {}, _current = {};
  List<_TyPlaced>? _applied;
  List<({int index, LatLng at, LatLng end, double width})>? _appliedLeaders;
  int? _appliedSlots;
  bool _matches(_TyphoonNativeFrame f) =>
      _appliedSlots == f.slots &&
      listEquals(_applied, f.points) &&
      listEquals(_appliedLeaders, f.leaders);
  _TyphoonNativeFrame? _pending;
  bool _busy = false, _dead = false;
  int _seq = 0;

  void replace(_TyphoonNativeFrame frame) {
    if (_dead) return;
    if (!_busy && _matches(frame)) return;
    _pending = frame;
    if (!_busy) {
      _busy = true;
      scheduleMicrotask(_drain);
    }
  }

  void dispose() {
    _dead = true;
    _pending = null;
    if (!_busy) {
      _busy = true;
      scheduleMicrotask(_drain);
    }
  }

  Future<void> _drain() async {
    try {
      while (!_dead && !controller.isDisposed && _pending != null) {
        final frame = _pending!;
        _pending = null;
        if (_matches(frame)) continue;
        for (final s in frame.stamps.values) {
          if (_atlas.containsKey(s.content)) continue;
          final id = '${group}_s${++_seq}';
          final rec = ui.PictureRecorder();
          final canvas = Canvas(rec)..scale(frame.dpr);
          s.draw(canvas);
          final picture = rec.endRecording();
          try {
            final img = await picture.toImage(
              math.max(1, (s.size.width * frame.dpr).ceil()),
              math.max(1, (s.size.height * frame.dpr).ceil()),
            );
            try {
              if (_dead || controller.isDisposed) break;
              await controller.style.addImageFromUiImage(
                id: id,
                image: img,
                pixelRatio: frame.dpr,
              );
              _atlas[s.content] = id;
            } finally {
              img.dispose();
            }
          } finally {
            picture.dispose();
          }
        }
        if (_dead || controller.isDisposed) break;
        final features = <Map<String, Object?>>[
          for (final (i, p) in frame.points.indexed)
            {
              'type': 'Feature',
              'geometry': {
                'type': 'Point',
                'coordinates': [p.at.longitude, p.at.latitude],
              },
              'properties': {
                'img': _atlas[p.content]!,
                'xy': [p.offset.dx, p.offset.dy],
                'sort': i,
                'kind': p.kind.startsWith('annotation_')
                    ? 'annotation'
                    : p.kind,
                'part': p.kind.startsWith('annotation_') ? p.kind : 'static',
              },
            },
          for (final line in frame.leaders)
            {
              'type': 'Feature',
              'geometry': {
                'type': 'LineString',
                'coordinates': [
                  [line.at.longitude, line.at.latitude],
                  [line.end.longitude, line.end.latitude],
                ],
              },
              'properties': {
                'kind': 'leader',
                'part': 'leader_${line.index}',
                'width': line.width,
              },
            },
        ];
        final ok = await controller.upsertGeoJsonGroup(
          groupId: group,
          slot: VectorBasemapGpuLayerSlot.typhoon,
          traceLabel: 'typhoonSymbols',
          data: ml.GeoJsonData.json({
            'type': 'FeatureCollection',
            'features': features,
          }),
          rebuildLayers: _appliedSlots != null && _appliedSlots != frame.slots,
          buildLayers: (source) {
            ml.SymbolStyleLayer glyphs(String part) => ml.SymbolStyleLayer(
              id: 'rq_lyr_${group}_$part',
              sourceId: source,
              filter: ml.Expression<bool>.raw([
                '==',
                ['get', 'part'],
                part,
              ]),
              iconImage: const ml.Expression<String>.raw(['get', 'img']),
              iconAnchor: const ml.Literal(ml.IconAnchor.topLeft),
              iconOffset: const ml.Expression<Offset>.raw(['get', 'xy']),
              sortKey: const ml.Expression<num>.raw(['get', 'sort']),
              zOrder: const ml.Literal(ml.SymbolZOrder.source),
              iconAllowOverlap: const ml.Literal(true),
              iconIgnorePlacement: const ml.Literal(true),
              iconPitchAlignment: const ml.Literal(
                ml.IconPitchAlignment.viewport,
              ),
              iconRotationAlignment: const ml.Literal(
                ml.IconRotationAlignment.viewport,
              ),
            );
            return [
              glyphs('static'), // warning labels, history/forecast points, eyes
              for (var i = 0; i < frame.slots; i++) ...[
                ml.LineStyleLayer(
                  id: 'rq_lyr_${group}_leader_$i',
                  sourceId: source,
                  filter: ml.Expression<bool>.raw([
                    '==',
                    ['get', 'part'],
                    'leader_$i',
                  ]),
                  color: const ml.Literal(Colors.white),
                  opacity: const ml.Literal(.42),
                  width: const ml.Expression<num>.raw(['get', 'width']),
                  cap: const ml.Literal(ml.LineCap.butt),
                ),
                glyphs('annotation_$i'), // interleave each leader and its label
              ],
            ];
          },
        );
        if (!_dead && ok) {
          _previous = _current;
          _current = frame.stamps.keys.toSet();
          _applied = frame.points;
          _appliedLeaders = frame.leaders;
          _appliedSlots = frame.slots;
        } else if (!_dead && !controller.isDisposed) {
          // Drop uncommitted image IDs rather than retaining them on failure.
          debugPrint('Typhoon native symbol submission rejected ($group)');
        }
        await _trim();
      }
    } catch (e, st) {
      if (!_dead && !controller.isDisposed) {
        debugPrint('Typhoon native symbols unavailable: $e\n$st');
        await _trim();
      }
    } finally {
      if (_dead && !controller.isDisposed) {
        await controller.removeGroup(group);
        _previous = {};
        _current = {};
        await _trim();
      }
      _busy = false;
      if (!_dead && !controller.isDisposed && _pending != null) {
        _busy = true;
        scheduleMicrotask(_drain);
      }
    }
  }

  Future<void> _trim() async {
    for (final k in _atlas.keys.toList()) {
      if (controller.isDisposed) return;
      if (_current.contains(k) || _previous.contains(k)) continue;
      final id = _atlas[k]!;
      try {
        await controller.style.removeImage(id);
        _atlas.remove(k);
      } catch (e) {
        if (!controller.isDisposed) {
          debugPrint('Typhoon sprite release $id: $e');
        }
      }
    }
  }
}
