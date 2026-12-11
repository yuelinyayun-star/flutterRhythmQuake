import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/models/cmt_moment_tensor.dart';
import 'package:flutterrhythmquake/widgets/map/fssn_cmt_layer.dart';

import 'fixtures/cut18_cmt_pixel_reference.dart';

void main() {
  testWidgets('original painter against cached ball from screenshot fixture', (
    tester,
  ) async {
    final event = jsonDecode(
      File('test/fixtures/cut18_cmt_cache/us6000uh7x-usgs-detail.json')
          .readAsStringSync(),
    );
    final p =
        event['properties']['products']['moment-tensor'][0]['properties']
            as Map;
    final tensor = CmtMomentTensor.fromRtpMap({
      for (final k in ['mrr', 'mtt', 'mpp', 'mrt', 'mrp', 'mtp'])
        k: p['tensor-$k'],
    })!;
    String plane(int i) =>
        ['strike', 'dip', 'rake'].map((v) => p['nodal-plane-$i-$v']).join('/');
    for (final settings in [
      (76.0, 1.0),
      (76.0, 1.25),
      (76.0, 2.0),
      (42.0, 1.0),
    ]) {
      final (diameter, dpr) = settings;
      Future<List<int>> capture(Widget ball) async {
        final key = GlobalKey();
        await tester.pumpWidget(
          MediaQuery(
            data: MediaQueryData(devicePixelRatio: dpr),
            child: Center(
              child: RepaintBoundary(
                key: key,
                child: SizedBox.square(
                  dimension: 96,
                  child: Center(child: ball),
                ),
              ),
            ),
          ),
        );
        return (await tester.runAsync(() async {
          final f =
              key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
          final image = await f.toImage(pixelRatio: dpr);
          try {
            return (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!
                .buffer
                .asUint8List();
          } finally {
            image.dispose();
          }
        }))!;
      }

      final a = await capture(
        ReferenceCmtBall(
          diameter: diameter,
          tensor: tensor,
          plane1: plane(1),
          plane2: plane(2),
        ),
      );
      final b = await capture(
        CmtBeachball(
          diameter: diameter,
          momentTensor: tensor,
          nodalPlane: plane(1),
          nodalPlane2: plane(2),
        ),
      );
      expect(a.length, b.length);
      var altered = 0, minor = 0, maxDelta = 0;
      for (var i = 0; i < a.length; i += 4) {
        var delta = 0;
        for (var c = 0; c < 4; c++) {
          final v = (a[i + c] - b[i + c]).abs();
          if (v > delta) delta = v;
        }
        if (delta > 0) minor++;
        if (delta > 4) altered++;
        if (delta > maxDelta) maxDelta = delta;
      }
      debugPrint(
        'CMT_PIXEL diameter=$diameter DPR=$dpr pixels=${a.length ~/ 4} differ=$minor delta>4=$altered max=$maxDelta',
      );
      expect(altered, lessThanOrEqualTo((a.length ~/ 4) * .015));
      expect(b.where((v) => v != 0).length, greaterThan(100));
    }
  });
}
