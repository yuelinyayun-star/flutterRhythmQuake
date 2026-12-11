import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:maplibre/maplibre.dart' as ml;
import 'package:flutterrhythmquake/core/utils/topojson_loader.dart';
import 'package:flutterrhythmquake/services/quake_event_adapter.dart';
import 'package:flutterrhythmquake/widgets/map/intensity_fill_layer.dart';
import 'package:flutterrhythmquake/widgets/map/vector_basemap_gpu_overlays.dart';

import 'support/unified_ui_fonts.dart';

class Probe implements VectorBasemapGpuOverlayController {
  final ready = Completer<bool>();
  int prepares = 0;
  final rebuilds = <bool>[];
  List<ml.StyleLayer> active = [];
  int propertyUpdates = 0;
  final mounts = <String>[], removes = <String>[];
  final slots = <VectorBasemapGpuLayerSlot>[];
  @override
  dynamic noSuchMethod(Invocation i) {
    if (i.memberName == #isDisposed) return false;
    if (i.memberName == #hasRegisteredImage) return false;
    if (i.memberName == #ensureImages) {
      final atlas = i.positionalArguments.single as Map;
      expect(atlas, isNotEmpty);
      for (final fn in atlas.values) {
        final v = fn();
        expect(v.image.width, greaterThan(0));
        v.image.dispose();
      }
      prepares++;
      return ready.future;
    }
    if (i.memberName == #upsertGeoJsonGroup) {
      final args = i.namedArguments;
      mounts.add(args[#groupId] as String);
      rebuilds.add(args[#rebuildLayers] == true);
      final build = args[#buildLayers] as List<ml.StyleLayer> Function(String);
      final layers = active = build('paired-source');
      final slot =
          args[#layerSlot] as VectorBasemapGpuLayerSlot Function(ml.StyleLayer);
      slots.addAll(layers.map(slot));
      expect(layers.first, isA<ml.FillStyleLayer>());
      expect(layers.last, isA<ml.SymbolStyleLayer>());
      return Future.value(true);
    }
    if (i.memberName == #updateExistingLayersOnly) {
      final callback =
          i.positionalArguments[1] as void Function(List<ml.StyleLayer>);
      propertyUpdates++;
      callback(active);
      return Future.value(true);
    }
    if (i.memberName == #removeGroup) {
      removes.add(i.positionalArguments.single as String);
      return Future<void>.value();
    }
    return super.noSuchMethod(i);
  }
}

void main() {
  for (final (withdraw, ready) in [(false, true)]) {
    testWidgets(
      'real DetailScale 251 points: update opacity and viewport in place; rebuild only for border',
      (tester) async {
        await tester.runAsync(loadUnifiedUiFonts);
        await tester.runAsync(TopoJsonLoader.loadJpEew);
        final raw =
            (jsonDecode(
                  File(
                    'test/fixtures/jma_camera_20261030/p2p_history.original.json',
                  ).readAsStringSync(),
                ) as List)[23]
                as Map;
        expect(raw['id'], '6adff059e88ee598246bf435');
        expect(raw['points'], hasLength(251));
        final event = QuakeEventAdapter.convert(
          'jmaEqlist',
          Map<String, dynamic>.from(raw),
          2,
        )!;
        final probe = Probe();
        Widget host(
          bool on, {
          bool pending = false,
          double opacity = .55,
          bool border = false,
        }) => MaterialApp(
          home: FlutterMap(
            options: const MapOptions(
              initialCenter: LatLng(37.4, 141.5),
              initialZoom: 7,
            ),
            children: [
              (pending
                  ? (Widget child) => VectorBasemapOverlayBackendScope(
                      useNativeLayers: true,
                      child: child,
                    )
                  : (Widget child) => VectorBasemapGpuOverlayScope(
                      controller: probe,
                      child: child,
                    ))(
                IntensityFillLayer(
                  enabled: on,
                  source: 'jp',
                  mode: IntensityFillMode.jma,
                  magnitude: event.magnitude,
                  depth: event.depth,
                  hypoLat: event.lat!,
                  hypoLng: event.lng!,
                  warnAreaJson: event.warnArea,
                  opacity: opacity,
                  showBorder: border,
                  showRegionValues: true,
                ),
              ),
            ],
          ),
        );
        tester.view.physicalSize = const Size(1200, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        await tester.pumpWidget(host(true, pending: true));
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump();
        await tester.pump();
        expect(probe.prepares, 0);
        expect(find.byType(PolygonLayer), findsNothing);
        await tester.pumpWidget(host(true));
        await tester.pump();
        expect(probe.prepares, 1);
        expect(probe.mounts, isEmpty);
        expect(find.byType(PolygonLayer), findsNothing);
        if (withdraw) {
          await tester.pumpWidget(host(false));
          await tester.pump();
        }
        probe.ready.complete(ready);
        await tester.pump();
        await tester.pump();
        if (withdraw) {
          expect(probe.mounts, isEmpty);
          expect(probe.removes, hasLength(1));
        } else if (!ready) {
          expect(probe.mounts, isEmpty);
          expect(probe.removes, hasLength(1));
          expect(find.byType(PolygonLayer), findsNothing);
        } else {
          expect(probe.mounts, hasLength(1));
          expect(probe.slots.first, VectorBasemapGpuLayerSlot.intensityFill);
          expect(
            probe.slots.last,
            VectorBasemapGpuLayerSlot.intensityFillBadges,
          );
          expect(find.byType(PolygonLayer), findsNothing);
          expect(probe.rebuilds, [false]);
          final firstFill = probe.active.first as ml.FillStyleLayer;
          final firstBadge = probe.active.last as ml.SymbolStyleLayer;
          final beforeSize = firstBadge.iconSize.toJson().toString();
          await tester.pumpWidget(host(true, opacity: .54));
          await tester.pump();
          await tester.pump();
          expect(probe.rebuilds, [false]);
          expect(probe.prepares, 1);
          expect(probe.propertyUpdates, 1);
          expect(firstFill.opacity.toJson(), .54);
          tester.view.physicalSize = const Size(1200, 899);
          await tester.pump();
          await tester.pump();
          expect(probe.rebuilds, [false]);
          expect(probe.prepares, 1);
          expect(probe.propertyUpdates, 2);
          expect(identical(probe.active.first, firstFill), isTrue);
          expect(identical(probe.active.last, firstBadge), isTrue);
          expect(firstBadge.iconSize.toJson().toString(), isNot(beforeSize));
          expect(probe.removes, isEmpty);
          await tester.pumpWidget(host(true, opacity: .54, border: true));
          await tester.pump();
          await tester.pump();
          expect(probe.rebuilds, [false, true]);
          expect(probe.active.whereType<ml.LineStyleLayer>(), hasLength(1));
          await tester.pumpWidget(host(false));
          await tester.pump();
          expect(probe.removes, [probe.mounts.first]);
        }
      },
    );
  }
}
