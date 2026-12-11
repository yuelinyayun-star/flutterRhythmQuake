import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/models/station_history_frame.dart';
import 'package:flutterrhythmquake/services/sources/hosted_station_source_worker.dart';

void main() {
  test('trace distinguishes empty clockless frame, data, invalid receipt and transition', () {
    final empty = <String, dynamic>{'kind': 'palert', 'stations': []};
    final rows = <String, dynamic>{
      ...empty,
      'stations': [
        {'id': 'a'},
      ],
    };
    final raw = <String, dynamic>{
      ...empty,
      'originalJson': {'raw': 1},
    };
    expect(
      hostedPAlertArchiveTraceClass(empty, transition: false),
      'noReceiptEmpty',
    );
    expect(
      hostedPAlertArchiveTraceClass(rows, transition: false),
      'noReceiptWithData',
    );
    expect(
      hostedPAlertArchiveTraceClass(raw, transition: false),
      'noReceiptWithData',
    );
    expect(
      hostedPAlertArchiveTraceClass({
        ...empty,
        'receivedTime': 'bad',
      }, transition: false),
      'invalidReceipt',
    );
    final instant = DateTime.utc(2026, 12, 7);
    expect(
      hostedPAlertArchiveTraceClass({
        ...empty,
        'receivedTime': instant.toIso8601String(),
      }, transition: false),
      'observation',
    );
    expect(
      hostedPAlertArchiveTraceClass(empty, transition: true),
      'transition',
    );
    expect(hostedPAlertArchive(empty), isNull);
    expect(hostedPAlertArchive(raw, transitionAt: instant)?.originalJson, {
      'raw': 1,
    });
  });

  test('P-Alert display drops raw only for an accepted archive', () {
    final payload = <String, dynamic>{
      'kind': 'palert',
      'receivedTime': '2026-12-07T05:00:00.123456Z',
      'dataTime': '2026-12-07T04:59:58Z',
      'layerSignature': 'palert-311',
      'nativeDisplay': true,
      'stations': [
        {'id': 'S001', 'intensity': 1, 'pga': 0.41},
      ],
      'detection': {
        'stationIds': ['S001'],
        'active': true,
      },
      'originalJson': {
        'data': {
          'stations': [
            {'value': 0.4101},
          ],
        },
      },
    };
    final bytes = encodeHostedPAlertDisplay(payload, archived: true);
    final expected = Map<String, dynamic>.of(payload)..remove('originalJson');
    expect(
      HostedStationWorkerFrame.decodeDisplay(ByteData.sublistView(bytes)),
      {...expected, 'backgroundRecorded': true},
    );
    expect(payload.containsKey('originalJson'), isTrue);
    final fallback = encodeHostedPAlertDisplay(payload, archived: false);
    expect(
      HostedStationWorkerFrame.decodeDisplay(ByteData.sublistView(fallback)),
      payload,
    );
  });

  test('worker preserves source receipt, transition arrival and archive display ownership', () {
    final time = DateTime.utc(2026, 12, 7, 3, 2, 1, 123, 456);
    final transition = time.add(const Duration(milliseconds: 800));
    final payload = <String, dynamic>{
      'kind': 'palert',
      'dataTime': time.toIso8601String(),
      'stations': [],
      'receivedTime': time.toIso8601String(),
      'originalJson': {'raw': 'source'},
      'layerSignature': 'sig',
    };
    final data = hostedPAlertArchive(payload)!;
    final event = hostedPAlertArchive(payload, transitionAt: transition)!;
    expect(data.receivedAt, time);
    expect(event.receivedAt, transition);
    expect(event.snapshot['receivedTime'], time.toIso8601String());
    expect(event.snapshot.containsKey('layerSignature'), false);
    expect(event.originalJson, {'raw': 'source'});
    final shortened = Map<String, dynamic>.of(payload)..remove('originalJson');
    final frame = HostedStationWorkerFrame(
      'palert',
      HostedStationWorkerFrame.encodeDisplay(payload)
          .materialize()
          .asUint8List(),
      null,
      HostedStationWorkerFrame.encodeDisplay(shortened)
          .materialize()
          .asUint8List(),
    );
    frame.setArchived(true);
    expect(
      isHostedPAlertBinaryPacket(ByteData.sublistView(frame.display)),
      true,
    );
    expect(frame.legacyDisplay(), {...shortened, 'backgroundRecorded': true});
    frame.setArchived(false);
    expect(
      isHostedPAlertBinaryPacket(ByteData.sublistView(frame.display)),
      true,
    );
    expect(frame.legacyDisplay(), payload);
  });
  for (final kind in ['cwa', 'kma', 'seisjs', 'palert']) {
    test(
      '$kind worker wire preserves display, exact archive, and ownership',
      () async {
        final dataTime = DateTime.utc(2026, 12, 6, 15, 33, 12, 86);
        final arrival = dataTime.add(const Duration(microseconds: 338712));
        final display = <String, dynamic>{
          'kind': kind,
          'layerSignature': 'frame-006',
          'dataTime': dataTime.toIso8601String(),
          'stations': [
            {
              'id': kind == 'cwa' ? 'H-001' : 42,
              'intensity': -1,
              'coordinate': {'lat': 37.195, 'lng': 128.22},
              'lastUpdate': arrival.toIso8601String(),
            },
          ],
        };
        final archive = StationHistoryFrame(
          receivedAt: arrival,
          snapshot: {
            ...display,
            'source': kind == 'cwa' ? 'cwa' : 'pews',
            'detection': null,
          },
          originalJson: {
            'type': 'update',
            'Data': {
              'timestamp': 'upstream unchanged',
              'mmi': [-2, -1, 2],
            },
          },
        );
        final (encodedDisplay, encodedArchive) = await Isolate.run(
          () => (
            HostedStationWorkerFrame.encodeDisplay(display),
            HostedStationWorkerFrame.encodeArchive(archive),
          ),
        );
        final frame = HostedStationWorkerFrame(
          kind,
          encodedDisplay.materialize().asUint8List(),
          encodedArchive,
        );
        final exactDisplay = frame.legacyDisplay();
        expect(exactDisplay, display);
        expect(exactDisplay.containsKey('backgroundRecorded'), isFalse);
        frame.display[0] = 1;
        expect(frame.legacyDisplay(), {...display, 'backgroundRecorded': true});
        final acceptedArchive = frame.takeArchive()!;
        expect(acceptedArchive.receivedAt, arrival);
        expect(acceptedArchive.receivedAt.isUtc, isTrue);
        expect(acceptedArchive.snapshot, archive.snapshot);
        expect(acceptedArchive.originalJson, archive.originalJson);
        expect(
          acceptedArchive.snapshot.containsKey('backgroundRecorded'),
          isFalse,
        );
      },
    );
  }
}
