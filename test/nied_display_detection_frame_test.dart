import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';

import '../lib/services/nied_display_detection_frame.dart';
import '../lib/services/nied_display_frame.dart';
import '../lib/services/sources/nied_monitor.dart';
import '../lib/services/sources/shake_detection_service.dart';

const snapshot = ShakeDetectionSnapshot(
  stage: ShakeDetectStage.strong,
  weakCount: 4,
  detectedCount: 2,
  strongCount: 1,
  maxShindo: 6,
  detectedStations: [
    DetectedStationEntry(
      code: 'A01',
      prefecture: '京都',
      level: 16,
      jmaShindo: 6,
      detectState: 2,
      detectReason: '異常なし',
    ),
  ],
  hypoLat: 35.001,
  hypoDepth: 8.5000000123,
  hypoConfidence: -0.0,
  subAreaShindo: {2: 4.125000001},
  gridCells: {
    'grid-a': NiedDetectionGridCell(
      center: LatLng(35.00000000001, 135.125000000001),
      level: 15,
      shindo: 5.1250000001,
    ),
  },
);

Uint8List encode({int generation = 11}) => NiedDisplayDetectionFrame.encode(
  snapshot,
  generation: generation,
  catalogueSignature: 0xfedcba98,
  frameStampMicros: 1796516812580001,
)!;

void main() {
  test('preserves typed summary, ordered findings, nullable hypocenter and raw grid', () {
    final view = NiedDisplayDetectionFrame.decode(encode())!;
    expect(view.generation, 11);
    expect(view.catalogueSignature, 0xfedcba98);
    expect(view.frameStampMicros, 1796516812580001);
    expect(view.stage, ShakeDetectStage.strong);
    expect(
      [view.weakCount, view.detectedCount, view.strongCount, view.maxShindo],
      [4, 2, 1, 6],
    );
    expect(view.stationCount, 1);
    expect(
      [
        view.stationCodeAt(0),
        view.stationPrefectureAt(0),
        view.stationDetectReasonAt(0),
      ],
      ['A01', '京都', '異常なし'],
    );
    expect(
      [
        view.stationLevelAt(0),
        view.stationJmaShindoAt(0),
        view.stationDetectStateAt(0),
      ],
      [16, 6, 2],
    );
    expect(view.hypoLat, snapshot.hypoLat);
    expect(view.hypoLng, isNull);
    expect(view.hypoDepth, snapshot.hypoDepth);
    expect(view.hypoConfidence!.isNegative, isTrue);
    expect(view.areaIdAt(0), 2);
    expect(view.areaShindoAt(0), 4.125000001);
    expect(view.gridKeyAt(0), 'grid-a');
    expect(view.gridLatitudeAt(0), 35.00000000001);
    expect(view.gridLongitudeAt(0), 135.125000000001);
    expect(view.gridShindoAt(0), 5.1250000001);
    expect(view.gridLevelAt(0), 15);
    expect(() => view.gridShindoAt(1), throwsRangeError);
  });

  test('rejects mismatched or truncated metadata and string bounds', () {
    final bytes = Uint8List.fromList(encode());
    expect(
      NiedDisplayDetectionFrame.decode(
        Uint8List.sublistView(bytes, 0, bytes.length - 1),
      ),
      isNull,
    );
    final data = ByteData.sublistView(bytes);
    data.setUint32(100, 0xffffffff, Endian.little);
    expect(NiedDisplayDetectionFrame.decode(bytes), isNull);
    final epoch = NiedDisplayDetectionFrame.decode(encode(generation: 12))!;
    final stations = [
      NiedStation(
        id: 1,
        code: 'A01',
        name: '',
        coordinate: const LatLng(35, 135),
        network: '',
        prefecture: '',
        expireSeconds: 30,
      ),
    ];
    final stationFrame = NiedDisplayFrame.decode(
      NiedDisplayFrame.encodeStations(
        stations,
        generation: 11,
        frameStampMicros: 1796516812580001,
      )!,
    )!;
    expect(epoch.matchesStationFrame(stationFrame), isFalse);
    final paired = NiedDisplayDetectionFrame.decode(
      NiedDisplayDetectionFrame.encode(
        snapshot,
        generation: stationFrame.generation,
        catalogueSignature: stationFrame.catalogueSignature,
        frameStampMicros: stationFrame.frameStampMicros,
      )!,
    )!;
    expect(paired.matchesStationFrame(stationFrame), isTrue);
  });
}
