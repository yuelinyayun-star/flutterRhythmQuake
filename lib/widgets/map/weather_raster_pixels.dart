import 'dart:async';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as im;
import '../../services/vector_basemap_local_tile_bridge.dart';

// Both FAN's CPU OverlayImage and NSMC's preprojected full frame are linear
// rectangles in Web Mercator, not rectangles with linear latitude rows.
double mercatorWeatherY(double lat) {
  final r = lat.clamp(-85.0511287798066, 85.0511287798066) * math.pi / 180;
  return (1 - math.log(math.tan(r) + 1 / math.cos(r)) / math.pi) / 2;
}

class ProjectedWeatherPixels {
  ProjectedWeatherPixels(Uint8List bytes, List<double> bounds)
    : west = (bounds[0] + 180) / 360,
      east = (bounds[2] + 180) / 360,
      north = mercatorWeatherY(bounds[3]),
      south = mercatorWeatherY(bounds[1]) {
    final source = im.decodeImage(bytes);
    if (source == null) throw const FormatException('Invalid weather frame');
    if (west >= east || north >= south)
      throw const FormatException('Invalid weather bounds');
    _mips.add(
      source.convert(
        format: im.Format.uint8,
        numChannels: 4,
        withPalette: false,
      ),
    );
  }
  final double west, east, north, south;
  final _mips = <im.Image>[];
  int get maxZoom =>
      (math.log(
                math.max(
                      _mips[0].width / (east - west),
                      _mips[0].height / (south - north),
                    ) /
                    256,
              ) /
              math.ln2)
          .ceil()
          .clamp(0, 20) +
      1;

  Uint8List tile(int z, int x, int y) {
    final side = 1 << z;
    // Mips are derived from the original, fixed world-rect, never the view.
    // Overscale one level above original resolution before GL overzooms.
    var k = 0;
    while (math.min(
          _mips[k].width / ((east - west) * side * 256),
          _mips[k].height / ((south - north) * side * 256),
        ) >=
        2) {
      final src = _mips[k];
      if (src.width < 2 || src.height < 2) break;
      if (_mips.length == ++k)
        _mips.add(
          im.copyResize(
            src,
            width: (src.width + 1) ~/ 2,
            height: (src.height + 1) ~/ 2,
            interpolation: im.Interpolation.average,
          ),
        );
    }
    final src = _mips[k],
        dst = im.Image(width: 256, height: 256, numChannels: 4);
    final scale = side * 256;
    // Sample pixel centres in a continuous world grid, independent of tile
    // edges. The native renderer only ever draws ordinary integer XYZ tiles.
    for (var row = 0; row < 256; row++) {
      final v = ((y * 256 + row + 0.5) / scale - north) / (south - north);
      if (v < 0 || v >= 1) continue;
      final sy = (v * src.height - .5).clamp(0.0, src.height - 1.0);
      for (var col = 0; col < 256; col++) {
        final u = ((x * 256 + col + 0.5) / scale - west) / (east - west);
        if (u < 0 || u >= 1) continue;
        final sx = (u * src.width - .5).clamp(0.0, src.width - 1.0);
        dst.setPixel(
          col,
          row,
          src.getPixelInterpolate(
            sx,
            sy,
            interpolation: im.Interpolation.linear,
          ),
        );
      }
    }
    return im.encodePng(dst, level: 1);
  }
}

// One decode and mip chain per live frame, not one decode per tile or an
// isolate per camera event. The owner kills the retired worker on frame swap.
class WeatherFrameTileWorker {
  WeatherFrameTileWorker._(this._rx);
  final ReceivePort _rx;
  Isolate? _isolate;
  late final SendPort _send;
  int _next = 0;
  late final int maxZoom;
  final _pending = <int, Completer<LocalTileResult?>>{};
  final _tiles = <String, Future<LocalTileResult?>>{};
  static Future<WeatherFrameTileWorker> open(
    Uint8List bytes,
    List<double> bounds,
  ) async {
    final rx = ReceivePort(),
        self = WeatherFrameTileWorker._(rx),
        ready = Completer<void>();
    rx.listen((dynamic msg) {
      if (msg is! List || msg.length < 2) {
        final error = StateError('Weather frame worker exited before handoff');
        if (!ready.isCompleted) ready.completeError(error);
        self.dispose();
        return;
      }
      if (msg[0] == 'ready') {
        self._send = msg[1] as SendPort;
        self.maxZoom = msg[2] as int;
        ready.complete();
        return;
      }
      if (msg[0] == 'error') {
        if (!ready.isCompleted)
          ready.completeError(FormatException('${msg[1]}'));
        return;
      }
      if (msg[0] is! int) {
        if (!ready.isCompleted) ready.completeError(StateError('${msg[0]}'));
        self.dispose();
        return;
      }
      final c = self._pending.remove(msg[0]);
      if (c == null) return;
      if (msg[1] is TransferableTypedData) {
        c.complete((
          bytes: (msg[1] as TransferableTypedData).materialize().asUint8List(),
          contentType: 'image/png',
        ));
      } else {
        c.completeError(StateError('${msg[1]}'));
      }
    });
    try {
      self._isolate = await Isolate.spawn(
        _run,
        [
          rx.sendPort,
          TransferableTypedData.fromList([bytes]),
          bounds,
        ],
        debugName: 'rq.weather.projectedTiles',
        onError: rx.sendPort,
        onExit: rx.sendPort,
      );
      await ready.future;
      return self;
    } catch (_) {
      self.dispose();
      rethrow;
    }
  }

  static void _run(List<dynamic> args) {
    final send = args[0] as SendPort, rx = ReceivePort();
    try {
      final image = ProjectedWeatherPixels(
        (args[1] as TransferableTypedData).materialize().asUint8List(),
        args[2] as List<double>,
      );
      send.send(['ready', rx.sendPort, image.maxZoom]);
      rx.listen((dynamic m) {
        try {
          final out = image.tile(m[1] as int, m[2] as int, m[3] as int);
          send.send([
            m[0],
            TransferableTypedData.fromList([out]),
          ]);
        } catch (e) {
          send.send([m[0], e.toString()]);
        }
      });
    } catch (e) {
      send.send(['error', e.toString()]);
      rx.close();
    }
  }

  Future<LocalTileResult?> load(int z, int x, int y) {
    if (_isolate == null) return Future.value();
    final key = '$z/$x/$y', cached = _tiles[key];
    if (cached != null) return cached;
    if (_tiles.length >= 64) _tiles.remove(_tiles.keys.first);
    final id = ++_next, c = Completer<LocalTileResult?>();
    _pending[id] = c;
    _send.send([id, z, x, y]);
    return _tiles[key] = c.future;
  }

  void dispose() {
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
    _rx.close();
    for (final c in _pending.values) {
      c.complete(null);
    }
    _pending.clear();
    _tiles.clear();
  }
}

// The official nowcast returns transparent images for all odd levels. The
// native source has a continuous 4–10 range; odd XYZ requests select one
// quadrant from their actual even-zoom parent without manufacturing detail.
Future<LocalTileResult?> jmaRadarDisplayTile(
  int z,
  int x,
  int y,
  LocalTileHandler fetchEven,
) async {
  if (z < 4 || z > 10) return null;
  if (z.isEven) return fetchEven(z, x, y);
  final parent = await fetchEven(z - 1, x >> 1, y >> 1);
  if (parent == null) return null;
  final bytes = await compute(_quadrant, (parent.bytes, x & 1, y & 1));
  return (bytes: bytes, contentType: 'image/png');
}

Uint8List _quadrant((Uint8List, int, int) m) {
  final src = im.decodePng(m.$1);
  if (src == null) throw const FormatException('Invalid JMA radar PNG');
  // Transparent 1x1 no-data PNGs are already valid for all four children.
  if (src.width < 2 || src.height < 2) return m.$1;
  final w = src.width ~/ 2, h = src.height ~/ 2;
  return im.encodePng(
    im.copyCrop(src.convert(format: im.Format.uint8, numChannels: 4, withPalette: false), x: m.$2 * w, y: m.$3 * h, width: w, height: h),
    level: 1,
  );
}
