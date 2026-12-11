import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/services/foreground_station_payload.dart';
import 'package:flutterrhythmquake/services/sources/hosted_station_source_worker.dart';

Map<String, dynamic> frame(int revision, {bool archived = false}) => {
  'kind': 'palert',
  'revision': revision,
  'stations': [
    {'id': 'S001', 'value': -0.0, 'active': true},
  ],
  'detection': {
    'stationIds': ['S001'],
    'value': null,
  },
  if (archived) 'backgroundRecorded': true,
  'originalJson': {
    'reading': '原始資料',
    'samples': Uint8List.fromList([1, 2, 3]),
  },
};

void main() {
  test('already-encoded source worker frames share the FIFO and never re-encode', () async {
    final ack = Completer<ByteData?>();
    final order = <int>[];
    final queue = HostedPAlertDisplayQueue(
      maxQueuedBinary: 1,
      canUseBinary: (_) => true,
      encode: (_, {required archived}) => throw StateError('unexpected re-encode'),
      sendLegacy: (_) => throw StateError('unexpected generic fallback'),
      sendBinary: (bytes) {
        expect(isHostedPAlertBinaryPacket(bytes), true);
        order.add(HostedStationWorkerFrame.decodeDisplay(bytes)['revision'] as int);
        return ack.future;
      });
    HostedStationWorkerFrame packet(int n) => HostedStationWorkerFrame('palert',
      encodeHostedPAlertDisplay(frame(n), archived:false), null)..setArchived(false);
    final first = queue.enqueuePrepared(packet(1), false, () => order.add(-1));
    final second = queue.enqueuePrepared(packet(2), false, () => order.add(-2));
    await Future<void>.delayed(Duration.zero);
    expect(order, [1]);
    ack.complete(ByteData(1)..setUint8(0,1));
    await Future.wait([first,second]);
    expect(order,[1,-2]);
  });

  test('worker dates exactly match ordinary P-Alert decoding in each frame',
      () async {
    final decoder = HostedPAlertForegroundDecoder();
    addTearDown(decoder.close);
    const dates = [
      '2026-12-07T05:00:00.123456Z', '2026-12-07T13:00:00.123456+08:00',
      '2026-12-07T05:00:00.123456', 'bad', null, '', 20261207,
    ];
    for (var offset = 0; offset < 2; offset++) {
      final rows = List.generate(70, (i) => {
        'id': 'S$i',
        'coordinate': {'lat': 23.5, 'lng': 121.2},
        'dataTime': dates[(offset + i) % dates.length],
        'receivedAt': dates[(offset + i + 1) % dates.length],
      });
      final payload = {...frame(offset), 'stations': rows};
      final wire = ByteData.sublistView(
        encodeHostedPAlertDisplay(payload, archived: false),
      );
      final ordinary = ForegroundStationPayload.decodePAlert(rows);
      final raw = await decoder.decode(wire);
      final typed = raw.remove(HostedPAlertPreparedDisplay.payloadKey)
          as HostedPAlertPreparedDisplay;
      expect(raw, HostedStationWorkerFrame.decodeDisplay(wire));
      expect(typed.stations.length, ordinary.length);
      for (var i = 0; i < ordinary.length; i++) {
        final a = typed.stations[i], b = ordinary[i];
        expect(a.id, b.id);
        for (final (actual, expected) in [
          (a.dataTime, b.dataTime), (a.receivedAt, b.receivedAt),
        ]) {
          expect(actual?.microsecondsSinceEpoch, expected?.microsecondsSinceEpoch);
          expect(actual?.isUtc, expected?.isUtc);
        }
      }
    }
  });

  test(
    'marked foreground packet preserves records and prepares native rows',
    () async {
      final decoder = HostedPAlertForegroundDecoder();
      addTearDown(decoder.close);
      const stamp = '2026-12-07T05:00:00.123456Z';
      final payload = <String, dynamic>{
        ...frame(1),
        'dataTime': stamp,
        'receivedTime': stamp,
        'nativeDisplay': true,
        'stations': [
          {
            'id': 'S001',
            'coordinate': {'lat': 23.5, 'lng': 121.2},
            'pgaGal': -0.0,
            'sampledLevel': -1,
            'mapRecent': false,
            'dataTime': stamp,
          },
        ],
      };
      for (final archived in [false, true, false]) {
        final bytes = encodeHostedPAlertDisplay(payload, archived: archived);
        expect(bytes.first, archived ? 0x03 : 0x02);
        final data = ByteData.sublistView(
          Uint8List.fromList([42, ...bytes]),
          1,
        );
        expect(isHostedPAlertBinaryPacket(data), isTrue);
        final result = await decoder.decode(data);
        final typed = result.remove(
          HostedPAlertPreparedDisplay.payloadKey,
        ) as HostedPAlertPreparedDisplay;
        expect(result, HostedStationWorkerFrame.decodeDisplay(data));
        expect(result.containsKey('originalJson'), !archived);
        expect(result['backgroundRecorded'], archived ? true : null);
        expect(typed.dataTime, DateTime.parse(stamp));
        expect(typed.receivedTime, DateTime.parse(stamp));
        expect(typed.stations.single.id, 'S001');
        expect(typed.stations.single.pgaGal!.isNegative, isTrue);
        expect(typed.stations.single.coordinate.latitude, 23.5);
        expect(typed.stations.single.dataTime, DateTime.parse(stamp));
        expect(typed.stations.single.preparedMapRecent, isFalse);
      }

      final invalidKind = ByteData.sublistView(
        encodeHostedPAlertDisplay({'kind': 'cwa'}, archived: false),
      );
      await expectLater(decoder.decode(invalidKind), throwsStateError);
      final unmarked = ByteData.sublistView(
        encodeHostedPAlertDisplay(payload, archived: false)..[0] = 0,
      );
      expect(isHostedPAlertBinaryPacket(unmarked), isFalse);
      expect(() => decoder.decode(unmarked), throwsArgumentError);
    },
  );

  test(
    'sideband supersedes detection without dropping a prepared frame',
    () async {
      final decoder = HostedPAlertForegroundDecoder();
      addTearDown(decoder.close);
      final data = ByteData.sublistView(
        encodeHostedPAlertDisplay(frame(1), archived: false),
      );
      final handoff = HostedPAlertForegroundHandoff();
      final pending = Completer<Map<String, dynamic>>();
      final emitted = <Map<String, dynamic>>[];
      final first = handoff.accept(
        decode: () => pending.future,
        canAccept: () => true,
        emit: emitted.add,
      );
      final expiry = {
        'kind': 'signal',
        'source': 'palert',
        'action': 'expired',
      };
      handoff.observeSideband(expiry);
      emitted.add(expiry);
      expect(emitted, [expiry]);
      pending.complete(await decoder.decode(data));
      expect(await first, isTrue);
      expect(
        emitted.last[HostedPAlertPreparedDisplay.detectionSupersededKey],
        isTrue,
      );
      expect(emitted.last['revision'], 1);
      expect(emitted.last['stations'], isNotEmpty);
      expect(emitted.last['originalJson'], isNotNull);

      final second = Completer<Map<String, dynamic>>();
      final oldLifecycle = handoff.accept(
        decode: () => second.future,
        canAccept: () => true,
        emit: emitted.add,
      );
      handoff.invalidateLifecycle();
      second.complete(await decoder.decode(data));
      expect(await oldLifecycle, isFalse);
      expect(emitted, hasLength(2));

      final third = Completer<Map<String, dynamic>>();
      var canAccept = true;
      final listenerGone = handoff.accept(
        decode: () => third.future,
        canAccept: () => canAccept,
        emit: emitted.add,
      );
      canAccept = false;
      third.complete(await decoder.decode(data));
      expect(await listenerGone, isFalse);
      expect(emitted, hasLength(2));
    },
  );

  test(
    'reused isolate produces byte-identical maps with optional raw data',
    () async {
      final encoder = HostedPAlertDisplayEncoder();
      addTearDown(encoder.close);
      for (final archived in [true, false, true]) {
        final payload = frame(1, archived: archived);
        expect(
          await encoder.encode(payload, archived: archived),
          orderedEquals(encodeHostedPAlertDisplay(payload, archived: archived)),
        );
        expect(payload['originalJson'], isNotNull);
      }
      await expectLater(
        encoder.encode({
          ...frame(2),
          'invalidWireValue': Object(),
        }, archived: true),
        throwsStateError,
      );
      final payload = frame(3);
      expect(
        await encoder.encode(payload, archived: false),
        orderedEquals(encodeHostedPAlertDisplay(payload, archived: false)),
      );
    },
  );

  test(
    'frame ACK cannot delay alert signals; overloaded frames stay FIFO',
    () async {
      final firstAck = Completer<ByteData?>();
      final sentFirst = Completer<void>();
      final ordered = <Object>[];
      final waitingLegacy = frame(3);
      final rejectedLegacy = frame(2);
      final queue = HostedPAlertDisplayQueue(
        maxQueuedBinary: 2,
        canUseBinary: (_) => true,
        encode: (payload, {required archived}) async =>
            encodeHostedPAlertDisplay(payload, archived: archived),
        sendBinary: (data) async {
          final revision = HostedStationWorkerFrame.decodeDisplay(
            data,
          )['revision'];
          ordered.add('binary:$revision');
          if (revision == 1) {
            sentFirst.complete();
            return firstAck.future;
          }
          return ByteData(2)..setUint8(0, 1); // malformed ACK is not success
        },
        sendLegacy: (payload) => ordered.add(payload),
      );
      final signal = {
        'kind': 'signal',
        'source': 'palert',
        'action': 'expired',
      };
      final pending = [
        queue.enqueueIfFrame(frame(1))!,
        queue.enqueueIfFrame(rejectedLegacy)!,
        queue.enqueueIfFrame(waitingLegacy)!,
      ];
      await sentFirst.future;
      expect(ordered, ['binary:1']);
      // Same nullable routing decision as the service: while the frame ACK
      // is still pending, the signal takes the immediate path.
      final queuedSignal = queue.enqueueIfFrame(signal);
      expect(queuedSignal, isNull);
      if (queuedSignal == null) ordered.add(signal);
      expect(ordered, ['binary:1', signal]);
      firstAck.complete(ByteData(1)..setUint8(0, 1));
      await Future.wait(pending);
      expect(ordered, [
        'binary:1',
        signal,
        'binary:2',
        rejectedLegacy,
        waitingLegacy,
      ]);
      expect(identical(ordered[3], rejectedLegacy), isTrue);
      expect(identical(ordered[4], waitingLegacy), isTrue);
    },
  );

  test(
    'recording/visibility change during encode keeps full legacy map',
    () async {
      var canSend = true;
      final payload = frame(1);
      final ordered = <Object>[];
      final queue = HostedPAlertDisplayQueue(
        canUseBinary: (_) => canSend,
        encode: (payload, {required archived}) async {
          canSend = false;
          return encodeHostedPAlertDisplay(payload, archived: archived);
        },
        sendBinary: (_) async => throw StateError('Must not send after change'),
        sendLegacy: (value) => ordered.add(value),
      );
      await queue.enqueueIfFrame(payload)!;
      expect(ordered, [same(payload)]);
    },
  );
}
