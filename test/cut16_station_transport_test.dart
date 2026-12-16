import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/services/hosted_station_bus_io.dart';
import 'package:flutterrhythmquake/services/hosted_station_fanout.dart';
import 'package:flutterrhythmquake/services/sources/hosted_station_source_worker.dart';

void main() {
  test('archive source reset orders behind old queued write and before replacement', () async {
    final gate = Completer<void>();
    String? seed;
    Future<void> jobs = gate.future.then<void>((_) {
      seed = 'old';
    });
    jobs = queueHostedArchiveReset(jobs, () {
      expect(seed, 'old');
      seed = null;
    });
    jobs = jobs.then((_) {
      expect(seed, isNull);
      seed = 'new';
    });
    gate.complete();
    await jobs;
    expect(seed, 'new');
  });

  test('typed maps survive odd outer framing and eight-byte alignment', () {
    final bytes = HostedStationWorkerFrame.encodeDisplay({
      'kind': 'snet',
      'xyz': Float64List.fromList([3.5, -7.25]),
      'times': Int64List.fromList([1 << 44]),
    }).materialize().asUint8List();
    for (final pre in [0, 1, 6, 7, 8]) {
      final whole = Uint8List(pre + bytes.length)..setAll(pre, bytes);
      final payload = HostedStationWorkerFrame.decodeDisplay(
        ByteData.sublistView(whole, pre),
      );
      expect(payload['xyz'], orderedEquals([3.5, -7.25]));
      expect(payload['times'], orderedEquals([1 << 44]));
    }
  });

  test('late subscriber cannot resurrect expired P-Alert grid; future genuine frame restores current grid', () async {
    final bus = HostedStationFanout();
    bus.add({
      'kind': 'palert',
      'stations': ['p1'],
      'detectedStationIds': ['p1'],
      'detectionGrid': [1],
    });
    bus.add({'kind': 'signal', 'source': 'palert', 'action': 'expired'});
    bus.add({
      'kind': 'palert',
      'stations': ['p2'],
      'detectedStationIds': ['p1'],
      'detectionGrid': [1],
      HostedPAlertPreparedDisplay.detectionSupersededKey: true,
    });
    final old = await bus.stream.first;
    expect(old['stations'], ['p2']);
    expect(old['detectionGrid'], isEmpty);
    expect(old['detectedStationIds'], isEmpty);
    bus.add({
      'kind': 'palert',
      'stations': ['p2'],
      'detectedStationIds': ['p2'],
      'detectionGrid': [2],
    });
    final current = await bus.stream.first;
    expect(current['detectionGrid'], [2]);
    expect(current['hostedInitialView'], true);
  });

  test('dormant A -> attached hidden reader -> B -> timer: no A replay or signal loss', () {
    final q = DormantStationViews<int>();
    final out = <int>[];
    void emit(String _, int v) => out.add(v);
    q.submit('nied', 1, receiverAvailable: false, emit: emit);
    q.submit('signal', 10, receiverAvailable: false, emit: emit);
    q.submit('whewsSnet', 7, receiverAvailable: false, emit: emit);
    q.submit('niedPrepared', 2, receiverAvailable: true, emit: emit);
    q.submit('signal', 11, receiverAvailable: true, emit: emit);
    q.invalidate('snet');
    q.flush(emit);
    expect(out, [10, 2, 11]);
  });
  test('actual Rust FFI: cold producer, independent Dart isolate, byte fidelity; stale writer rejected', () async {
    final w = HostedStationBus.writer();
    final r = HostedStationBus.reader();
    final packet = Uint8List.fromList(List.generate(10000, (i) => i % 251));
    w.publish(packet);
    final returned = await Isolate.run(() {
      final reader = HostedStationBus.reader();
      try {
        return reader.next();
      } finally {
        reader.close();
      }
    });
    expect(returned, orderedEquals(packet));
    expect(w.hasRecentReader, isTrue);
    expect(r.next(), isNull);
    final first = r.lastEpoch;
    await Isolate.run(() {
      final reader = HostedStationBus.reader();
      try {
        reader.requestNiedPhysical(reader.currentEpoch, 1, true);
      } finally {
        reader.close();
      }
    });
    expect(w.niedPhysicalRequested(1), isTrue);
    expect(w.niedPhysicalRequested(2), isFalse);
    w.clearNiedPhysical();
    expect(w.niedPhysicalRequested(1), isFalse);
    r.requestNiedPhysical(first, 1, true);
    w.publish(Uint8List.fromList([1]));
    final replacement = HostedStationBus.writer();
    expect(replacement.niedPhysicalRequested(1), isFalse);
    r.requestNiedPhysical(first, 1, true);
    expect(replacement.niedPhysicalRequested(1), isFalse);
    expect(r.next(), isNull);
    expect(r.lastEpoch, isNot(first));
    expect(() => w.publish(packet), throwsStateError);
    replacement.publish(Uint8List.fromList([2, 3]));
    expect(r.next(), orderedEquals([2, 3]));
    expect(r.currentEpoch, r.lastEpoch);
    replacement.close();
    w.close();
    r.close();
  }, skip: !Platform.environment.containsKey('RQ_STATION_CORE_LIBRARY'));

  test('two independent subscriber positions; late map restores last view, not alarms', () async {
    final bus = HostedStationFanout();
    final first = <Map<String, dynamic>>[];
    final lateMap = <Map<String, dynamic>>[];
    final a = bus.stream.listen(first.add);
    bus.add({'kind': 'niedPrepared', 'v': 1});
    bus.add({'kind': 'signal', 'v': 'alarm'});
    await Future<void>.delayed(Duration.zero);
    final b = bus.stream.listen(lateMap.add);
    await Future<void>.delayed(Duration.zero);
    expect(lateMap, hasLength(1));
    expect(lateMap.single['hostedInitialView'], true);
    bus.add({'kind': 'niedPrepared', 'v': 2});
    await Future<void>.delayed(Duration.zero);
    expect(first.map((e) => e['v']), [1, 'alarm', 2]);
    expect(lateMap.map((e) => e['v']), [1, 2]);
    await a.cancel();
    bus.add({'kind': 'signal', 'v': 'expiry'});
    await Future<void>.delayed(Duration.zero);
    expect(lateMap.last['v'], 'expiry');
    await b.cancel();
    bus.invalidate('nied');
    final c = bus.stream.listen(lateMap.add);
    await Future<void>.delayed(Duration.zero);
    expect(lateMap, hasLength(3));
    await c.cancel();
  });

  test('catalogue-only admits display, not an observation; missing receipt with real PGA is an error, not a catalogue', () {
    final cat = <String, dynamic>{
      'kind': 'palert',
      'dataTime': null,
      'receivedTime': null,
      'originalJson': {
        'metadata': {'stationList': []},
      },
      'stations': [
        {'id': 'TW1', 'pgaGal': null, 'receivedAt': null},
      ],
    };
    expect(hostedPAlertCatalogueOnly(cat, transition: false), true);
    expect(hostedPAlertArchive(cat), isNull);
    expect(
      hostedPAlertCatalogueOnly({
        ...cat,
        'stations': [
          {'id': 'TW1', 'pgaGal': 0.0},
        ],
      }, transition: false),
      false,
    );
    expect(
      hostedPAlertCatalogueOnly({
        ...cat,
        'originalJson': {'data': {}},
      }, transition: false),
      false,
    );
    expect(
      hostedPAlertCatalogueOnly({
        ...cat,
        'receivedTime': 'invalid',
      }, transition: false),
      false,
    );
    expect(hostedPAlertCatalogueOnly(cat, transition: true), false);
    final t = DateTime.utc(2026, 12, 8);
    expect(
      hostedPAlertArchive({...cat, 'receivedTime': t.toIso8601String()})!
          .receivedAt,
      t,
    );
  });

  test('production entry: no plugin station JSON transport or BasicMessageChannel station display', () {
    final svc = File('lib/services/background_service.dart').readAsStringSync();
    expect(svc, isNot(contains("'foregroundStationData'")));
    expect(svc, isNot(contains("'stationHistoryFrame'")));
    expect(svc, isNot(contains("rq/station_display/binary")));
    expect(svc, contains('HostedStationBus.writer()'));
    final provider = File('lib/providers/quake_provider.dart')
        .readAsStringSync();
    expect(provider, isNot(contains('.sendStationHistoryFrame(')));
  });
}
