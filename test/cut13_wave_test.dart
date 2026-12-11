import 'package:flutter_map/flutter_map.dart';
import 'package:flutterrhythmquake/widgets/map/history_marker_layer.dart';
import 'package:flutterrhythmquake/widgets/map/fssn_cmt_layer.dart';
import 'package:flutterrhythmquake/widgets/map/station_gpu_overlay_layers.dart';
import 'package:flutterrhythmquake/core/utils/quake_time.dart';

import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutterrhythmquake/widgets/map/vector_basemap_gpu_overlays.dart';
import 'package:flutterrhythmquake/core/event_animation_clock.dart';

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/core/travel_time_service.dart';
import 'package:flutterrhythmquake/models/quake_message.dart';
import 'package:flutterrhythmquake/widgets/map/wave_layer.dart';

class PendingController extends Fake
    implements VectorBasemapGpuOverlayController {
  final waits = <Completer<bool>>[];
  @override
  bool get isDisposed => false;
  @override
  Future<void> removeGroup(String id) async {}
  @override
  dynamic noSuchMethod(Invocation call) {
    if (call.memberName == #upsertGeoJsonGroup) {
      final w = Completer<bool>();
      waits.add(w);
      return w.future;
    }
    return super.noSuchMethod(call);
  }
}

QuakeMessage sample() {
  final r = jsonDecode(
    File('test/fixtures/cut13-wave/kumamoto.json').readAsStringSync(),
  );
  final origin = DateTime.parse(
    (r['OriginTime'] as String).replaceAll('/', '-').replaceFirst(' ', 'T') +
        '+09:00',
  );
  return QuakeMessage(
    source: QuakeSourceType.wolfx,
    eventId: r['EventID'],
    location: r['Hypocenter'],
    originTime: origin,
    latitude: r['Latitude'],
    longitude: r['Longitude'],
    depth: (r['Depth'] as num).toDouble(),
    magnitude: r['Magnitude'],
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'captured Kumamoto solution: cold to table then 4 Hz P/S animation',
    () async {
      final e = sample();
      final origin = e.originTime;
      final t = TravelTimeService();
      t.resetForTesting();
      var now = origin.add(const Duration(seconds: 1));
      ({double pRadiusKm, double sRadiusKm}) read() => debugWaveDisplayRadii(
        e,
        now.difference(origin).inMilliseconds / 1000,
      );
      expect(read(), (pRadiusKm: 0.0, sRadiusKm: 0.0));
      expect(
        debugWaveDisplayRadii(e, 1, loadFailed: true).pRadiusKm,
        greaterThan(0),
      );
      await t.ensureLoaded();
      expect(read(), (pRadiusKm: 0.0, sRadiusKm: 0.0));
      var last = read();
      for (var i = 0; i < 40; i++) {
        now = now.add(const Duration(milliseconds: 250));
        final elapsed = now.difference(origin).inMilliseconds / 1000;
        final next = read();
        expect(
          next.pRadiusKm,
          t.calcWaveDistance('jma2001', true, e.depth, elapsed).radius,
        );
        expect(
          next.sRadiusKm,
          t.calcWaveDistance('jma2001', false, e.depth, elapsed).radius,
        );
        expect(next.pRadiusKm, greaterThanOrEqualTo(last.pRadiusKm));
        expect(next.sRadiusKm, greaterThanOrEqualTo(last.sRadiusKm));
        last = next;
      }
      expect(last.sRadiusKm, greaterThan(0));
    },
  );
  testWidgets(
    'pending GPU upload consumes newest tick once; 2Hz clock stays independent',
    (tester) async {
      final e = sample(), c = PendingController();
      await tester.runAsync(() => TravelTimeService().ensureLoaded());
      var elapsed = 4000;
      final reads = <int>[];
      final blink = EventAnimationClock.instance.blink2Fps;
      var pulses = 0;
      void onBlink() => pulses++;
      blink.addListener(onBlink);
      await tester.pumpWidget(
        VectorBasemapGpuOverlayScope(
          controller: c,
          child: QuakeWaveLayer(
            event: e,
            showCrosshair: false,
            showEpicenterLabel: false,
            displayClock: () {
              reads.add(elapsed);
              return QuakeTime.normalizedOriginLocal(e)
                  .add(Duration(milliseconds: elapsed));
            },
          ),
        ),
      );
      expect(c.waits, hasLength(1));
      for (var i = 0; i < 3; i++) {
        elapsed += 250;
        await tester.pump(const Duration(milliseconds: 250));
      }
      expect(c.waits, hasLength(1));
      expect(pulses, inInclusiveRange(1, 2));
      c.waits.first.complete(true);
      await tester.pump();
      expect(c.waits, hasLength(2));
      expect(reads.last, 4750);
      c.waits.last.complete(true);
      await tester.pump();
      expect(c.waits, hasLength(2));
      blink.removeListener(onBlink);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
  testWidgets(
    'GPU wave failure does not paint CPU fallback; global CPU still does',
    (tester) async {
      final e = sample(), c = PendingController();
      await tester.runAsync(() => TravelTimeService().ensureLoaded());
      final wave = QuakeWaveLayer(
        event: e,
        showCrosshair: false,
        showEpicenterLabel: false,
        displayClock: () =>
            QuakeTime.normalizedOriginLocal(e).add(const Duration(seconds: 4)),
      );
      final painter = find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is WavePainter,
      );
      await tester.pumpWidget(
        VectorBasemapGpuOverlayScope(controller: c, child: wave),
      );
      expect(c.waits, hasLength(1));
      expect(painter, findsNothing);
      c.waits.single.complete(false);
      await tester.pump();
      expect(painter, findsNothing);
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: FlutterMap(options: const MapOptions(), children: [wave]),
        ),
      );
      expect(painter, findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
  testWidgets(
    'native pending retains epicenter/history/CMT badges without CPU geometry',
    (tester) async {
      final e = sample();
      final blink = ValueNotifier(false);
      addTearDown(blink.dispose);
      await tester.pumpWidget(
        VectorBasemapOverlayBackendScope(
          useNativeLayers: true,
          child: Stack(
            textDirection: TextDirection.ltr,
            children: [
              QuakeWaveLayer(
                event: e,
                showWaves: false,
                blinkListenable: blink,
              ),
              HistoryMarkerLayer(event: e),
              FssnCmtLayer(markers: [FssnCmtMarker.fromQuakeMessage(e)]),
            ],
          ),
        ),
      );
      expect(find.byType(GpuBadgeMarkerLayer), findsNWidgets(3));
      expect(find.byType(CustomPaint), findsNothing);
      expect(
        tester
            .widget<GpuBadgeMarkerLayer>(find.byType(GpuBadgeMarkerLayer).first)
            .blinkListenable,
        same(blink),
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
