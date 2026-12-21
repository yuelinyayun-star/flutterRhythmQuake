import 'dart:async';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:maplibre_native_ffi/maplibre_native_ffi.dart' as mln;

import '../../services/debug/map_drag_trace.dart';
import 'vector_basemap_gpu_overlays.dart';

/// Submits only currently requested vector tiles to a resident native source.
/// At most one immutable frame can be in flight. Tile packing never runs on
/// the UI isolate, and the source does not rebuild as the camera changes.
class GfsWindNativeRenderer {
  GfsWindNativeRenderer(this.controller, this.id, {double pixelRatio = 1})
    : _pixelRatio = pixelRatio;
  final VectorBasemapGpuOverlayController controller;
  final String id;
  final _tiles = <({int z, int x, int y})>{};
  final _reply = ReceivePort();
  Isolate? _worker;
  SendPort? _send;
  bool _mounted = false, _disposed = false, _busy = false, _visible = false;
  int _generation = 0;
  double _pixelRatio;

  bool get canSubmit =>
      _mounted &&
      !_disposed &&
      _visible &&
      !_busy &&
      _send != null &&
      _tiles.isNotEmpty;

  Future<void> start() async {
    _reply.listen(_receive);
    try {
      final worker = await Isolate.spawn(_windWorker, _reply.sendPort);
      if (_disposed) {
        worker.kill(priority: Isolate.immediate);
        return;
      }
      _worker = worker;
      final initialPixelRatio = _pixelRatio;
      _mounted = await controller.mountWindGroup(
        groupId: id,
        pixelRatio: initialPixelRatio,
        fetchTile: (tile) {
          if (!_disposed) _tiles.add(tile);
        },
        cancelTile: _tiles.remove,
      );
      if (_mounted && !_disposed && _pixelRatio != initialPixelRatio) {
        controller.updateWindStroke(id, _pixelRatio);
      }
    } catch (error) {
      if (!_disposed) debugPrint('GFS native renderer initialization: $error');
    }
  }

  void setPixelRatio(double pixelRatio) {
    if (_disposed || _pixelRatio == pixelRatio) return;
    _pixelRatio = pixelRatio;
    if (_mounted) controller.updateWindStroke(id, pixelRatio);
  }

  void setVisible(bool visible) {
    if (_disposed || _visible == visible) return;
    _visible = visible;
    _generation++;
    if (!visible && _mounted) {
      controller.updateWindTiles(id, {
        for (final tile in _tiles) tile: Uint8List(0),
      });
    }
  }

  void submit(Float64List segments) {
    if (!canSubmit) return;
    _busy = true;
    _send!.send([
      _generation,
      TransferableTypedData.fromList([
        segments.buffer.asUint8List(
          segments.offsetInBytes,
          segments.lengthInBytes,
        ),
      ]),
      [
        for (final t in _tiles) [t.z, t.x, t.y],
      ],
    ]);
  }

  void _receive(dynamic message) {
    if (_disposed) return;
    if (message is SendPort) {
      _send = message;
      return;
    }
    _busy = false;
    final data = message as List;
    if (!_visible || data[0] != _generation) return;
    final result = <({int z, int x, int y}), Uint8List>{};
    for (final packed in data[1] as List) {
      final item = packed as List;
      final tile = (z: item[0] as int, x: item[1] as int, y: item[2] as int);
      if (_tiles.contains(tile)) {
        result[tile] = (item[3] as TransferableTypedData)
            .materialize()
            .asUint8List();
      }
    }
    controller.updateWindTiles(id, result);
    if (MapDragTrace.enabled &&
        result.values.any((bytes) => bytes.isNotEmpty)) {
      MapDragTrace.mark('RQ/wind.native.tiles');
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _tiles.clear();
    _reply.close();
    _worker?.kill(priority: Isolate.immediate);
    if (!controller.isDisposed) unawaited(controller.removeGroup(id));
  }
}

void _windWorker(SendPort parent) {
  final port = ReceivePort();
  parent.send(port.sendPort);
  port.listen((dynamic value) {
    final request = value as List;
    final segments = (request[1] as TransferableTypedData)
        .materialize()
        .asFloat64List();
    parent.send([
      request[0],
      [
        for (final raw in request[2] as List)
          [
            raw[0],
            raw[1],
            raw[2],
            TransferableTypedData.fromList([
              encodeGfsWindTile(
                segments,
                mln.CanonicalTileId(z: raw[0], x: raw[1], y: raw[2]),
              ),
            ]),
          ],
      ],
    ]);
  });
}

/// MVT 2.1 line features grouped by alpha; no JSON or geojson-vt rebuild.
/// Coordinates from the shared trajectory solver are normalized Mercator
/// [x0,y0,x1,y1,headAlpha,tailAlpha]. Use the nearest world copy to each requested tile.
Uint8List encodeGfsWindTile(Float64List segments, mln.CanonicalTileId tile) {
  const extent = 8192;
  const margin = 384;
  final n = 1 << tile.z;
  final middle = (tile.x + 0.5) / n;
  final groups = <int, List<(int, int, int, int)>>{};
  for (var i = 0; i < segments.length; i += 6) {
    final a0 = segments[i + 4], a1 = segments[i + 5];
    if (a0 < 0.5 && a1 < 0.5) continue;
    final x0 = segments[i], x1 = segments[i + 2];
    final wrap = (middle - (x0 + x1) * 0.5).round();
    final ax = ((x0 + wrap) * n - tile.x) * extent;
    final ay = (segments[i + 1] * n - tile.y) * extent;
    final bx = ((x1 + wrap) * n - tile.x) * extent;
    final by = (segments[i + 3] * n - tile.y) * extent;
    if (math.max(ax, bx) < -margin ||
        math.min(ax, bx) > extent + margin ||
        math.max(ay, by) < -margin ||
        math.min(ay, by) > extent + margin) {
      continue;
    }
    // A vector-tile line paint value is constant per feature. Sample the
    // original vertex gradient in the worker, limiting subdivisions for
    // short projected segments and grouping same-alpha paths in one feature.
    final span = math.max((bx - ax).abs(), (by - ay).abs());
    final steps = math.min(
      (span / 8).ceil().clamp(1, 4),
      ((a0 - a1).abs() / 12).ceil().clamp(1, 4),
    );
    var px = ax.round(), py = ay.round();
    for (var step = 0; step < steps; step++) {
      final t = (step + 1) / steps;
      final qx = (ax + (bx - ax) * t).round();
      final qy = (ay + (by - ay) * t).round();
      final alpha = (a0 + (a1 - a0) * ((step + .5) / steps)).round().clamp(
        0,
        255,
      );
      if (alpha != 0 && (px != qx || py != qy)) {
        groups.putIfAbsent(alpha, () => []).add((px, py, qx, qy));
      }
      px = qx;
      py = qy;
    }
  }
  if (groups.isEmpty) return Uint8List(0);
  final layer = _Pbf()
    ..bytes(1, const [119, 105, 110, 100])
    ..bytes(3, const [97])
    ..uint(5, extent)
    ..uint(15, 2);
  var valueIndex = 0;
  for (final alpha in groups.keys.toList()..sort()) {
    final lines = groups[alpha]!;
    final tags = _Pbf()
      ..varint(0)
      ..varint(valueIndex++);
    final geom = _Pbf();
    var x = 0, y = 0;
    for (final (ax, ay, bx, by) in lines) {
      geom
        ..varint(9)
        ..delta(ax - x)
        ..delta(ay - y)
        ..varint(10)
        ..delta(bx - ax)
        ..delta(by - ay);
      x = bx;
      y = by;
    }
    final feature = _Pbf()
      ..bytes(2, tags.take())
      ..uint(3, 2)
      ..bytes(4, geom.take());
    final val = _Pbf()..uint(5, alpha);
    layer
      ..bytes(2, feature.take())
      ..bytes(4, val.take());
  }
  return (_Pbf()..bytes(3, layer.take())).take();
}

class _Pbf {
  final _bytes = BytesBuilder(copy: false);
  void varint(int value) {
    while (value >= 128) {
      _bytes.addByte((value & 127) | 128);
      value >>= 7;
    }
    _bytes.addByte(value);
  }

  void delta(int value) => varint(value < 0 ? (-value * 2) - 1 : value * 2);
  void uint(int field, int value) {
    varint(field << 3);
    varint(value);
  }

  void bytes(int field, List<int> data) {
    varint((field << 3) | 2);
    varint(data.length);
    _bytes.add(data);
  }

  Uint8List take() => _bytes.takeBytes();
}
