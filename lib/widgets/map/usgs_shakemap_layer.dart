import 'dart:ui' as ui;

import 'package:maplibre/maplibre.dart' as ml;
import 'package:flutter/material.dart';

import 'cut17_product_geojson_group.dart';
import 'vector_basemap_gpu_overlays.dart';

import 'package:flutter_map/flutter_map.dart';
import 'package:intl/intl.dart' show DateFormat;
import 'package:latlong2/latlong.dart' show LatLng;

import '../../core/utils/quake_time.dart';
import '../../core/utils/world_wrap.dart';
import '../../models/usgs_shakemap.dart';
import '../../models/quake_message.dart';

class UsgsShakeMapLayer extends StatelessWidget {
  const UsgsShakeMapLayer({
    super.key,
    this.frame,
    this.status,
    this.showLegend = true,
  });
  final UsgsShakeMapFrame? frame;
  final String? status;
  final bool showLegend;

  @override
  Widget build(BuildContext context) {
    final data = frame;
    if (data == null && status == null) return const SizedBox.shrink();
    final product = data?.product;
    final camera = MapCamera.of(context);
    return Stack(
      children: [
        if (data != null &&
            product != null &&
            VectorBasemapGpuOverlayScope.useNativeLayersOf(context))
          _NativeShakeMap(key: ObjectKey(data), frame: data)
        else if (data != null && product != null)
          Positioned.fill(
            child: IgnorePointer(
              child: RepaintBoundary(
                child: CustomPaint(
                  painter: UsgsMmiContourPainter(frame: data, camera: camera),
                  isComplex: true,
                  willChange: false,
                ),
              ),
            ),
          ),
        if (showLegend) UsgsShakeMapLegend(frame: data, status: status),
      ],
    );
  }
}

/// Screen-space metadata is composed after map fills, independently of the
/// geographic contour painter. Cached products outside the camera stay silent.
class UsgsShakeMapLegend extends StatelessWidget {
  const UsgsShakeMapLegend({
    super.key,
    this.frame,
    this.status,
    this.statusEvent,
  });
  final UsgsShakeMapFrame? frame;
  final String? status;
  final QuakeMessage? statusEvent;

  @override
  Widget build(BuildContext context) {
    final camera = MapCamera.of(context);
    final data = frame;
    final product = data?.product;
    final event = data?.event ?? statusEvent;
    if ((data == null && status == null) || event == null) {
      return const SizedBox.shrink();
    }
    final viewport = Offset.zero & camera.nonRotatedSize;
    final epicenter = camera.latLngToScreenOffset(
      WorldWrap.latLngClosestToCamera(
        LatLng(event.latitude, event.longitude),
        camera,
      ),
    );
    if (!viewport.contains(epicenter) &&
        (data == null ||
            !UsgsMmiContourPainter.hasVisibleContour(data, camera))) {
      return const SizedBox.shrink();
    }
    return IgnorePointer(
      child: RepaintBoundary(
        child: Align(
          alignment: Alignment.bottomCenter,
          child: Padding(
            padding: const EdgeInsets.only(bottom: 18, left: 12, right: 12),
            child: Container(
              constraints: const BoxConstraints(maxWidth: 420),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(
                color: const Color(0xDD171717),
                borderRadius: BorderRadius.circular(6),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (data != null && product != null) ...[
                    Text(
                      'USGS ShakeMap · MMI 等烈度线${product.version.isEmpty ? '' : ' · 第${product.version}版'}',
                      style: const TextStyle(color: Colors.white, fontSize: 12),
                    ),
                    Text(
                      '${data.event.location} · ${DateFormat('MM-dd HH:mm:ss').format(product.updated.toLocal())} (${QuakeTime.systemZoneLabel})',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 11,
                      ),
                    ),
                    if (data.contours.isNotEmpty)
                      Wrap(
                        spacing: 12,
                        runSpacing: 2,
                        children: [
                          for (final contour in data.contours)
                            if (contour.value == contour.value.roundToDouble())
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Container(
                                    width: 14,
                                    height: 2,
                                    color: Color(contour.colorArgb),
                                  ),
                                  const SizedBox(width: 4),
                                  Text(
                                    contour.value.toStringAsFixed(0),
                                    style: const TextStyle(
                                      color: Colors.white70,
                                      fontSize: 10,
                                    ),
                                  ),
                                ],
                              ),
                        ],
                      ),
                  ],
                  if (status != null)
                    Text(
                      status!,
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 11,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class UsgsMmiContourPainter extends CustomPainter {
  const UsgsMmiContourPainter({required this.frame, required this.camera});
  final UsgsShakeMapFrame frame;
  final MapCamera camera;

  /// World-copy selection applies only to projection, leaving USGS coordinates
  /// intact. Consecutive points unwrap relative to each other at the date line.
  static List<Offset> projectLine(List<LatLng> line, MapCamera camera) {
    var reference = camera.center.longitude;
    return [
      for (final point in line)
        camera.latLngToScreenOffset(
          LatLng(
            point.latitude,
            reference = WorldWrap.longitudeClosestTo(
              point.longitude,
              reference,
            ),
          ),
        ),
    ];
  }

  static bool hasVisibleContour(UsgsShakeMapFrame frame, MapCamera camera) {
    final viewport = Offset.zero & camera.nonRotatedSize;
    final product = frame.product;
    // Reject distant cached products using four corners before projecting any
    // contour vertices. Mercator plus camera rotation preserves these bounds.
    if (camera.crs is Epsg3857) {
      final middle = (product.west + product.east) / 2;
      final shift =
          WorldWrap.longitudeClosestTo(middle, camera.center.longitude) -
          middle;
      final corners = [
        for (final lat in [product.south, product.north])
          for (final lng in [product.west, product.east])
            camera.latLngToScreenOffset(LatLng(lat, lng + shift)),
      ];
      var bounds = Rect.fromPoints(corners.first, corners.first);
      for (final point in corners.skip(1)) {
        bounds = bounds.expandToInclude(Rect.fromPoints(point, point));
      }
      final margin = frame.contours.fold<double>(
        1,
        (width, contour) => contour.weight > width ? contour.weight : width,
      );
      if (!bounds.inflate(margin + 1).overlaps(viewport)) return false;
    }
    for (final contour in frame.contours) {
      final visible = viewport.inflate(contour.weight + 1);
      for (final line in contour.lines) {
        final points = projectLine(line, camera);
        for (var i = 1; i < points.length; i++) {
          if (_segmentIntersects(points[i - 1], points[i], visible)) {
            return true;
          }
        }
      }
    }
    return false;
  }

  static bool _segmentIntersects(Offset start, Offset end, Rect visible) {
    var from = 0.0, to = 1.0;
    for (final (origin, delta, minimum, maximum) in [
      (start.dx, end.dx - start.dx, visible.left, visible.right),
      (start.dy, end.dy - start.dy, visible.top, visible.bottom),
    ]) {
      if (delta == 0) {
        if (origin < minimum || origin > maximum) return false;
        continue;
      }
      final first = (minimum - origin) / delta;
      final last = (maximum - origin) / delta;
      final entry = first < last ? first : last;
      final exit = first < last ? last : first;
      if (entry > from) from = entry;
      if (exit < to) to = exit;
      if (from > to) return false;
    }
    return true;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final visible = Offset.zero & size;
    final occupied = <Rect>[];
    canvas.save();
    canvas.clipRect(visible);
    for (final contour in frame.contours) {
      Offset? label;
      var bestLength = 70.0;
      for (final line in contour.lines) {
        final points = projectLine(line, camera);
        final path = Path()..moveTo(points.first.dx, points.first.dy);
        var lineLength = 0.0;
        var longestVisible = 0.0;
        Offset? candidate;
        for (var i = 1; i < points.length; i++) {
          path.lineTo(points[i].dx, points[i].dy);
          final length = (points[i] - points[i - 1]).distance;
          final middle = (points[i] + points[i - 1]) / 2;
          lineLength += length;
          if (length > longestVisible && visible.deflate(25).contains(middle)) {
            longestVisible = length;
            candidate = middle;
          }
        }
        if (candidate != null && lineLength > bestLength) {
          bestLength = lineLength;
          label = candidate;
        }
        if (!path.getBounds().inflate(contour.weight).overlaps(visible)) {
          continue;
        }
        canvas.drawPath(
          path,
          Paint()
            ..color = const Color(0x88000000)
            ..style = PaintingStyle.stroke
            ..strokeWidth = contour.weight + 1
            ..strokeJoin = StrokeJoin.round
            ..strokeCap = StrokeCap.round,
        );
        canvas.drawPath(
          path,
          Paint()
            ..color = Color(contour.colorArgb)
            ..style = PaintingStyle.stroke
            ..strokeWidth = contour.weight
            ..strokeJoin = StrokeJoin.round
            ..strokeCap = StrokeCap.round,
        );
      }
      if (label == null) continue;
      final text = TextPainter(
        text: TextSpan(
          text:
              'MMI ${contour.value.toStringAsFixed(contour.value == contour.value.roundToDouble() ? 0 : 1)}',
          style: TextStyle(
            color: Color(contour.colorArgb),
            fontSize: 11,
            fontWeight: FontWeight.w600,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      final rect = Rect.fromCenter(
        center: label,
        width: text.width + 8,
        height: text.height + 4,
      );
      if (occupied.any((r) => r.overlaps(rect.inflate(5)))) {
        text.dispose();
        continue;
      }
      occupied.add(rect);
      canvas.drawRRect(
        RRect.fromRectAndRadius(rect, const Radius.circular(3)),
        Paint()..color = const Color(0xCC171717),
      );
      text.paint(canvas, rect.topLeft + const Offset(4, 2));
      text.dispose();
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant UsgsMmiContourPainter oldDelegate) =>
      !identical(frame, oldDelegate.frame) ||
      camera.center != oldDelegate.camera.center ||
      camera.zoom != oldDelegate.camera.zoom ||
      camera.rotation != oldDelegate.camera.rotation ||
      camera.nonRotatedSize != oldDelegate.camera.nonRotatedSize;
}

class _Anchor {
  const _Anchor(this.id, this.ll, this.length);
  final int id;
  final LatLng ll;
  final double length;
}

class _CandidateLine {
  _CandidateLine(this.length, this.anchors, this.order);
  final double length;
  final List<_Anchor> anchors;
  final int order;
}

class _ContourNative {
  _ContourNative(this.source, this.lines, this.label, this.size);
  final UsgsMmiContour source;
  final List<_CandidateLine> lines;
  final String label;
  final Size size;
}

TextPainter _mmiText(String label, Color color) => TextPainter(
  text: TextSpan(
    text: label,
    style: TextStyle(color: color, fontSize: 11, fontWeight: FontWeight.w600),
  ),
  textDirection: TextDirection.ltr,
)..layout();

class _NativeShakeMap extends StatefulWidget {
  const _NativeShakeMap({super.key, required this.frame});
  final UsgsShakeMapFrame frame;
  @override
  State<_NativeShakeMap> createState() => _NativeShakeMapState();
}

class _NativeShakeMapState extends State<_NativeShakeMap> {
  List<_ContourNative>? _contours;
  Crs? _crs;
  List<_ContourNative> _precompute(MapCamera camera) {
    var nextAnchor = 0;
    final all = <_ContourNative>[];
    for (final contour in widget.frame.contours) {
      final lines = <_CandidateLine>[];
      for (final line in contour.lines) {
        final xy = productLine(line);
        final points = [
          for (final p in xy) camera.projectAtZoom(LatLng(p[1], p[0]), 0),
        ];
        final anchors = <_Anchor>[];
        var sum = 0.0;
        for (var i = 1; i < points.length; i++) {
          final a = points[i - 1], b = points[i], len = (b - a).distance;
          sum += len;
          if (len > 0) {
            anchors.add(
              _Anchor(
                ++nextAnchor,
                camera.unprojectAtZoom((a + b) / 2, 0),
                len,
              ),
            );
          }
        }
        anchors.sort((a, b) {
          final cmp = b.length.compareTo(a.length);
          return cmp == 0 ? a.id.compareTo(b.id) : cmp;
        });
        lines.add(_CandidateLine(sum, anchors, lines.length));
      }
      lines.sort((a, b) {
        final cmp = b.length.compareTo(a.length);
        return cmp == 0 ? a.order.compareTo(b.order) : cmp;
      });
      final label =
          'MMI ${contour.value.toStringAsFixed(contour.value == contour.value.roundToDouble() ? 0 : 1)}';
      final t = _mmiText(label, Color(contour.colorArgb));
      all.add(
        _ContourNative(contour, lines, label, Size(t.width + 8, t.height + 4)),
      );
      t.dispose();
    }
    return all;
  }

  // Same length threshold, longest visible segment, margin and prior-label
  // collision rule as the canvas painter. Candidate lengths are Mercator z0
  // lengths: pan and rotation preserve ordering; zoom is a uniform scale.
  List<int> _select(MapCamera cam, List<_ContourNative> contours) {
    final visible = (Offset.zero & cam.nonRotatedSize).deflate(25);
    final occupied = <Rect>[];
    final scale = cam.crs.scale(cam.zoom) / cam.crs.scale(0);
    return [
      for (final c in contours)
        (() {
          for (final l in c.lines) {
            if (l.length * scale <= 70) break;
            for (final a in l.anchors) {
              final pos = cam.latLngToScreenOffset(
                WorldWrap.latLngClosestToCamera(a.ll, cam),
              );
              if (!visible.contains(pos)) continue;
              final rect = Rect.fromCenter(
                center: pos,
                width: c.size.width,
                height: c.size.height,
              );
              if (occupied.any((r) => r.overlaps(rect.inflate(5)))) return -1;
              occupied.add(rect);
              return a.id;
            }
          }
          return -1;
        })(),
    ];
  }

  String _sprite(_ContourNative c, double dpr) =>
      'rq_mmi_${c.label}_${c.source.colorArgb}_$dpr';
  ProductSprite _bake(_ContourNative c, double dpr) {
    final recorder = ui.PictureRecorder(),
        t = _mmiText(c.label, Color(c.source.colorArgb));
    final w = (c.size.width * dpr).ceil(), h = (c.size.height * dpr).ceil();
    final canvas = Canvas(recorder)..scale(dpr);
    final origin = Offset(
      (w / dpr - c.size.width) / 2,
      (h / dpr - c.size.height) / 2,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(origin & c.size, const Radius.circular(3)),
      Paint()..color = const Color(0xCC171717),
    );
    t.paint(canvas, origin + const Offset(4, 2));
    t.dispose();
    final picture = recorder.endRecording(), img = picture.toImageSync(w, h);
    picture.dispose();
    return (image: img, pixelRatio: dpr, sdf: false);
  }

  @override
  Widget build(BuildContext context) {
    final cam = MapCamera.of(context);
    if (_contours == null || _crs != cam.crs) {
      _contours = _precompute(cam);
      _crs = cam.crs;
    }
    final contours = _contours!,
        selected = _select(cam, contours),
        dpr = MediaQuery.devicePixelRatioOf(context);
    ml.Expression<bool> mask(int id) => ml.Expression<bool>.raw([
      '==',
      ['get', 'a'],
      id,
    ]);
    return ProductGeoJsonGroup(
      group: 'usgsShakeMap',
      slot: VectorBasemapGpuLayerSlot.usgsShakeMap,
      revision: (widget.frame, _crs, dpr),
      propertiesRevision: selected.join(','),
      sprites: () => {
        for (final c in contours) _sprite(c, dpr): () => _bake(c, dpr),
      },
      features: () => [
        for (var i = 0; i < contours.length; i++) ...[
          for (final l in contours[i].source.lines)
            productFeature('LineString', productLine(l), {'cidx': i}),
          for (final l in contours[i].lines)
            for (final a in l.anchors)
              productFeature(
                'Point',
                [a.ll.longitude, a.ll.latitude],
                {'a': a.id},
              ),
        ],
      ],
      layers: (source, id) => [
        for (var i = 0; i < contours.length; i++) ...[
          for (final outer in [true, false])
            ml.LineStyleLayer(
              id: '${id}_${i}_$outer',
              sourceId: source,
              filter: ml.Expression<bool>.raw([
                '==',
                ['get', 'cidx'],
                i,
              ]),
              color: ml.Literal(
                outer
                    ? const Color(0xff000000)
                    : Color(contours[i].source.colorArgb).withAlpha(255),
              ),
              opacity: ml.Literal(
                outer ? 136 / 255 : Color(contours[i].source.colorArgb).a,
              ),
              cap: const ml.Literal(ml.LineCap.round),
              join: const ml.Literal(ml.LineJoin.round),
              width: ml.Literal(contours[i].source.weight + (outer ? 1 : 0)),
            ),
          ml.SymbolStyleLayer(
            id: '${id}_label_$i',
            sourceId: source,
            filter: mask(selected[i]),
            iconImage: ml.Literal(_sprite(contours[i], dpr)),
            iconAllowOverlap: const ml.Literal(true),
            iconIgnorePlacement: const ml.Literal(true),
            iconRotationAlignment: const ml.Literal(
              ml.IconRotationAlignment.viewport,
            ),
            iconPitchAlignment: const ml.Literal(
              ml.IconPitchAlignment.viewport,
            ),
          ),
        ],
      ],
      updateProperties: (layers) {
        var i = 0;
        for (final layer in layers.whereType<ml.SymbolStyleLayer>()) {
          layer.filter = mask(selected[i++]);
        }
      },
    );
  }
}
