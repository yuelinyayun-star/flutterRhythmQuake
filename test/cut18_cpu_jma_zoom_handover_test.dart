import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:flutterrhythmquake/services/sources/jma_radar_service.dart';
import 'package:flutterrhythmquake/widgets/map/jma_radar_layer.dart';
import 'package:flutterrhythmquake/widgets/map/vector_basemap_layer.dart';

class _GatedTile extends ImageProvider<_GatedTile> {
  _GatedTile(this.data);
  final Future<ui.Image> data;
  @override
  Future<_GatedTile> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);
  @override
  ImageStreamCompleter loadImage(_GatedTile key, ImageDecoderCallback decode) =>
      OneFrameImageStreamCompleter(
        data.then((image) => ImageInfo(image: image.clone())),
      );
}

class _ArchiveProvider extends TileProvider {
  _ArchiveProvider(this.wide, this.detail);
  final ui.Image wide;
  final Map<(int, int), ui.Image> detail;
  final requests = <TileCoordinates>[];
  final fine = <int, Completer<void>>{};
  Completer<void>? lowGate;
  final overrides = <(int, int), ui.Image>{};
  @override
  ImageProvider getImage(TileCoordinates c, TileLayer options) {
    requests.add(c);
    final gate = c.z == 6 ? lowGate?.future : fine[c.x]?.future;
    final data = c.z == 6
        ? wide
        : (overrides[(c.x, c.y)] ?? detail[(c.x, c.y)] ?? wide);
    return _GatedTile(
      gate == null ? SynchronousFuture(data) : gate.then((_) => data),
    );
  }
}

Future<ui.Image> _load(Uint8List bytes) async {
  final c = await ui.instantiateImageCodec(bytes);
  try {
    return (await c.getNextFrame()).image;
  } finally {
    c.dispose();
  }
}

Future<_ArchiveProvider> _archive(WidgetTester t) async {
  const folder = 'test/fixtures/cut18_jma_cpu_20261209';
  final data = File('$folder/jma-20261209133000-6-56-25.png').readAsBytesSync();
  final wide = await t.runAsync(() => _load(data));
  final detail = <(int, int), ui.Image>{};
  for (final x in [226, 227]) {
    for (final y in [102, 103, 104]) {
      final f = File('$folder/jma-20261209133000-8-$x-$y.png');
      if (f.existsSync())
        detail[(x, y)] = (await t.runAsync(() => _load(f.readAsBytesSync())))!;
    }
  }
  expect(detail.keys, containsAll([(226, 103), (227, 103)]));
  addTearDown(() {
    wide!.dispose();
    for (final v in detail.values) {
      v.dispose();
    }
  });
  return _ArchiveProvider(wide!, detail);
}

const _jmaCenter = LatLng(32.79651010951669, 138.834228515625);
const _viewport = Size(180, 130);
const _frame = '20261209133000';

Widget _map(
  GlobalKey clip,
  MapController camera,
  double zoom,
  _ArchiveProvider tiles,
  Stream<void> reset,
  List<Object> errors,
) => MaterialApp(
  home: Align(
    alignment: Alignment.topLeft,
    child: RepaintBoundary(
      key: clip,
      child: SizedBox.fromSize(
        size: _viewport,
        child: ColoredBox(
          color: Colors.black,
          child: FlutterMap(
            mapController: camera,
            options: MapOptions(
              backgroundColor: Colors.black,
              initialCenter: _jmaCenter,
              initialZoom: zoom,
            ),
            children: [
              VectorBasemapLayer(
                preferCpuCanvas: true,
                retainGraphics: false,
                overlayChild: JmaRadarLayer(
                  frame: JmaRadarFrame(
                    basetime: _frame,
                    validtime: _frame,
                    time: DateTime.utc(2026, 12, 9, 13, 30),
                  ),
                  tileProvider: tiles,
                  reset: reset,
                  errorTileCallback: (_, error, _) => errors.add(error),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  ),
);

Future<Uint8List> _shot(WidgetTester t, GlobalKey clip) async =>
    (await t.runAsync(() async {
      final b =
          clip.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final image = await b.toImage(pixelRatio: 1);
      try {
        return (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!
            .buffer
            .asUint8List();
      } finally {
        image.dispose();
      }
    }))!;

int _lit(Uint8List p, {int from = 0, int to = 180}) {
  var n = 0;
  for (var y = 8; y < 122; y++) {
    for (var x = from; x < to; x++) {
      final i = (y * 180 + x) * 4;
      if (p[i] + p[i + 1] + p[i + 2] > 12) n++;
    }
  }
  return n;
}

void main() {
  testWidgets(
    'CPU zoom in keeps old radar during staggered original z8 arrivals and a failed tile',
    (t) async {
      final tiles = await _archive(t);
      final camera = MapController(), clip = GlobalKey();
      final reset = StreamController<void>.broadcast();
      final errors = <Object>[];
      final left = Completer<void>(), right = Completer<void>();
      tiles.fine[226] = left;
      tiles.fine[227] = right;
      await t.pumpWidget(_map(clip, camera, 7.49, tiles, reset.stream, errors));
      await t.pumpAndSettle();
      final oldState = t.state(find.byType(TileLayer));
      final initial = _lit(await _shot(t, clip));
      expect(initial, greaterThan(100));
      final pending = <int>[];
      for (final z in [7.5, 7.51, 7.58, 7.70, 7.82, 7.93, 8.0]) {
        camera.move(_jmaCenter, z);
        await t.pump(const Duration(milliseconds: 17));
        pending.add(_lit(await _shot(t, clip)));
        expect(t.state(find.byType(TileLayer)), same(oldState));
      }
      expect(pending, everyElement(greaterThan(100)));
      expect(tiles.requests.map((r) => r.z).toSet(), {6, 8});
      expect(
        tiles.requests.any((r) => r.z == 8 && r.x == 226 && r.y == 103),
        isTrue,
      );
      expect(
        tiles.requests.any((r) => r.z == 8 && r.x == 227 && r.y == 103),
        isTrue,
      );
      final old = await _shot(t, clip);
      left.complete();
      await t.pumpAndSettle();
      final partial = await _shot(t, clip);
      expect(listEquals(old, partial), isFalse);
      expect(_lit(partial), greaterThan(100));
      right.completeError(StateError('controlled delayed network error'));
      await t.pumpAndSettle();
      final afterError = await _shot(t, clip);
      expect(errors, isNotEmpty);
      expect(_lit(afterError), greaterThan(100));
      expect(listEquals(partial, afterError), isTrue);
      print((
        'CPU_JMA_6_TO_8',
        initial,
        pending,
        _lit(partial),
        _lit(afterError),
      ));
      await t.pumpWidget(const SizedBox());
      await reset.close();
      camera.dispose();
    },
  );

  testWidgets(
    'transparent loaded tile replaces old rain without erasing basemap or pending neighbor',
    (t) async {
      final tiles = await _archive(t);
      final camera = MapController(), clip = GlobalKey();
      final reset = StreamController<void>.broadcast();
      final errors = <Object>[];
      final left = Completer<void>(), right = Completer<void>();
      tiles.fine[226] = left;
      tiles.fine[227] = right;
      final graph = ui.PictureRecorder();
      Canvas(graph, const Rect.fromLTWH(0, 0, 1, 1));
      final picture = graph.endRecording();
      final clear = (await t.runAsync(() => picture.toImage(1, 1)))!;
      picture.dispose();
      addTearDown(clear.dispose);
      for (final y in [102, 103, 104]) {
        tiles.overrides[(226, y)] = clear;
      }
      await t.pumpWidget(_map(clip, camera, 7.49, tiles, reset.stream, errors));
      await t.pumpAndSettle();
      camera.move(_jmaCenter, 7.5);
      await t.pumpAndSettle();
      final old = await _shot(t, clip);
      final center = (65 * 180 + 50) * 4;
      expect(old[center] + old[center + 1] + old[center + 2], greaterThan(12));
      left.complete();
      await t.pumpAndSettle();
      final partial = await _shot(t, clip);
      expect(partial.sublist(center, center + 4), [0, 0, 0, 255]);
      expect(_lit(partial, from: 154, to: 176), greaterThan(100));
      right.complete();
      await t.pumpAndSettle();
      expect(errors, isEmpty);
      print((
        'CPU_JMA_TRANSPARENT',
        partial.sublist(center, center + 4),
        _lit(partial, from: 154, to: 176),
      ));
      await t.pumpWidget(const SizedBox());
      await reset.close();
      camera.dispose();
    },
  );

  testWidgets('CPU zoom out retains loaded z8 until original z6 is ready', (
    t,
  ) async {
    final tiles = await _archive(t);
    final camera = MapController(), clip = GlobalKey();
    final reset = StreamController<void>.broadcast();
    final errors = <Object>[];
    final low = Completer<void>();
    tiles.lowGate = low;
    await t.pumpWidget(_map(clip, camera, 7.65, tiles, reset.stream, errors));
    await t.pumpAndSettle();
    final initial = _lit(await _shot(t, clip));
    expect(initial, greaterThan(100));
    camera.move(_jmaCenter, 7.49);
    await t.pumpAndSettle();
    final pending = _lit(await _shot(t, clip));
    expect(pending, greaterThan(100));
    low.complete();
    await t.pumpAndSettle();
    final done = _lit(await _shot(t, clip));
    expect(done, greaterThan(100));
    print(('CPU_JMA_8_TO_6', initial, pending, done));
    await t.pumpWidget(const SizedBox());
    await reset.close();
    camera.dispose();
  });
}
