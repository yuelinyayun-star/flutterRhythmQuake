import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/services/nied_display_frame.dart';
import 'package:flutterrhythmquake/services/sources/nied_gif_observation.dart';
import 'package:flutterrhythmquake/services/sources/nied_monitor.dart';
import 'package:flutterrhythmquake/widgets/map/nied_display_catalogue.dart';
import 'package:latlong2/latlong.dart';

const stamp = 1796530000123456;

NiedStation st(int id, LatLng position, int level) => NiedStation(
  id: id,
  code: 'test',
  name: 'test',
  coordinate: position,
  network: 'test',
  prefecture: 'test',
  expireSeconds: 5,
  level: level,
);

Uint8List encode(List<NiedStation> stations, {bool replay = false}) =>
    NiedDisplayFrame.encodeStations(
      stations,
      generation: 2,
      frameStampMicros: stamp,
      replay: replay,
    )!;

void main() {
  final good = st(40, const LatLng(30.2, 140.8), -1);
  final missing = st(6, const LatLng(31.4, 141.8), 20)
    ..gifLayerQualityFlags[NiedGifLayer.realtimeShindo] = {'fixture-missing'};
  final catalogue = [good, missing];

  test(
    'live binary preserves station order, exact raw levels and missing bit',
    () {
      final bytes = encode(catalogue);
      expect(bytes.length, 48);
      expect(bytes.take(4), [0x52, 0x51, 0x4e, 0x44]);
      final frame = NiedDisplayFrame.decode(bytes)!;
      expect(frame.generation, 2);
      expect(frame.frameStampMicros, stamp);
      final view = NiedDisplayCatalogue.fromStations(catalogue)!.bind(
        frame,
        generation: 2,
        acceptedFrameStampMicros: stamp,
        authoritativeLiveVisible: true,
      )!;
      expect(view.length, 2);
      for (var i = 0; i < catalogue.length; i++) {
        final s = catalogue[i];
        expect(view[i], (
          id: s.id,
          coordinate: s.coordinate,
          level: s.level,
          missing: s.isRealtimeObservationMissing,
        ));
      }
    },
  );

  test('never mix hidden, replay, stale or wrong-catalogue frames into live overlay', () {
    final view = NiedDisplayCatalogue.fromStations(catalogue)!;
    final frame = NiedDisplayFrame.decode(encode(catalogue))!;
    expect(
      view.bind(
        frame,
        generation: 2,
        acceptedFrameStampMicros: stamp,
        authoritativeLiveVisible: false,
      ),
      isNull,
    );
    expect(
      view.bind(
        frame,
        generation: 3,
        acceptedFrameStampMicros: stamp,
        authoritativeLiveVisible: true,
      ),
      isNull,
    );
    expect(
      view.bind(
        frame,
        generation: 2,
        acceptedFrameStampMicros: stamp + 1,
        authoritativeLiveVisible: true,
      ),
      isNull,
    );
    expect(
      view.bind(
        NiedDisplayFrame.decode(encode(catalogue, replay: true))!,
        generation: 2,
        acceptedFrameStampMicros: stamp,
        authoritativeLiveVisible: true,
      ),
      isNull,
    );
    final changed = [
      st(good.id, const LatLng(30.2001, 140.8), good.level),
      missing,
    ];
    expect(
      view.bind(
        NiedDisplayFrame.decode(encode(changed))!,
        generation: 2,
        acceptedFrameStampMicros: stamp,
        authoritativeLiveVisible: true,
      ),
      isNull,
    );
    expect(
      view.bind(
        NiedDisplayFrame.decode(encode(catalogue.reversed.toList()))!,
        generation: 2,
        acceptedFrameStampMicros: stamp,
        authoritativeLiveVisible: true,
      ),
      isNull,
    );
  });

  test(
    'invalid rows/versions/truncation and duplicate identifiers fail closed',
    () {
      final bytes = encode(catalogue);
      expect(
        NiedDisplayFrame.decode(
          Uint8List.fromList(bytes.take(bytes.length - 1).toList()),
        ),
        isNull,
      );
      expect(
        NiedDisplayFrame.decode(Uint8List.fromList(bytes)..[0] = 0),
        isNull,
      );
      expect(
        NiedDisplayFrame.decode(Uint8List.fromList(bytes)..[37] = 2),
        isNull,
      );
      expect(
        NiedDisplayFrame.encodeStations(
          [good, good],
          generation: 2,
          frameStampMicros: stamp,
        ),
        isNull,
      );
      expect(
        NiedDisplayFrame.encodeStations(
          [st(5, good.coordinate, 21)],
          generation: 2,
          frameStampMicros: stamp,
        ),
        isNull,
      );
    },
  );
}
