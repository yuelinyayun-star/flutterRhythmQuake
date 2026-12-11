import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutterrhythmquake/services/hosted_station_bus_io.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/models/quake_message.dart';
import 'package:flutterrhythmquake/services/hosted_source_lists.dart';
import 'package:flutterrhythmquake/services/hosted_list_bus_io.dart';

void main() {
  test('disabled hosting cancels polling and late delivery; enabling reattaches',
      () async {
    final streams = <StreamController<HostedListDelivery>>[];
    final callbacks = <void Function()>[];
    final seen = <int>[];
    var closes = 0, replays = 0;
    final reader = HostedListReceiver(
      open: (onReady) {
        callbacks.add(onReady);
        final stream = StreamController<HostedListDelivery>(
          onCancel: () { closes++; },
        );
        streams.add(stream);
        return stream.stream;
      },
      onData: (frame) => seen.add(frame.epoch),
      onFault: (error, _) => fail('$error'),
      onReconnect: () { replays++; },
    );
    expect(streams, isEmpty);
    reader.attach();
    expect(streams, hasLength(1));
    streams.first.add((epoch: 1, frame: ('jma', <QuakeMessage>[])));
    await Future<void>.delayed(Duration.zero);
    await reader.detach();
    callbacks.first();
    streams.first.add((epoch: 2, frame: ('jma', <QuakeMessage>[])));
    await Future<void>.delayed(Duration.zero);
    expect(seen, [1]);
    expect(closes, 1);
    expect(replays, 0);
    reader.attach();
    expect(streams, hasLength(2));
    callbacks.last();
    expect(replays, 1);
    streams.last.add((epoch: 3, frame: ('jma', <QuakeMessage>[])));
    await Future<void>.delayed(Duration.zero);
    expect(seen, [1, 3]);
    await reader.dispose();
    expect(closes, 2);
    for (final stream in streams) {
      await stream.close();
    }
  });


  TestWidgetsFlutterBinding.ensureInitialized();
  final raw =
      (jsonDecode(
            File('test/fixtures/cut17_cmt/us6000u0xi-unified.json')
                .readAsStringSync(),
          ) as Map)['rawEvent']
          as Map<String, dynamic>;
  final q = QuakeMessage.fromMap(raw);
  test('real tensor fixture: complete canonical message parity, ordered repeat + empty snapshots', () {
    final expected = QuakeMessage.fromMap(
      jsonDecode(jsonEncode(q.toMap())) as Map<String, dynamic>,
    ).toMap();
    for (final s in ['usgs', 'emsc', 'cwa', 'jma', 'fssn', 'fssnCmt', 'cenc']) {
      final f = decodeHostedList(encodeHostedList((s, [q, q])));
      expect(f.$1, s);
      expect(f.$2.map((x) => x.toMap()), [expected, expected]);
      expect(
        decodeHostedList(encodeHostedList((s, <QuakeMessage>[]))).$2,
        isEmpty,
      );
    }
  });
  test('large real-fixture repeat exercises >497652-byte cross-boundary size without truncation', () {
    final batch = List<QuakeMessage>.filled(600, q);
    final bytes = encodeHostedList(('usgs', batch));
    expect(bytes.length, greaterThan(497652));
    final out = decodeHostedList(bytes);
    expect(out.$2.length, 600);
    for (final event in out.$2) {
      expect(event.toMap(), q.toMap());
    }
  });
  test('workers/real FFI FIFO, complete frame, replay, clear, empty', () async {
    final writer = HostedListWriter();
    final frames = <HostedSourceList>[];
    final deliveries = <HostedListDelivery>[];
    final waiter = StreamController<int>.broadcast();
    final sub = readHostedListDeliveries().listen((delivery) {
      deliveries.add(delivery);
      frames.add(delivery.frame);
      waiter.add(frames.length);
    }, onError: waiter.addError);
    Future<void> count(int n) async {
      if (frames.length < n)
        await waiter.stream
            .firstWhere((k) => k >= n)
            .timeout(const Duration(seconds: 8));
    }

    try {
      await writer.clear();
      final probe = HostedListBus.reader();
      try {
        for (var i = 0; !probe.hasRecentReader && i < 100; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(probe.hasRecentReader, isTrue);
      } finally {
        probe.close();
      }
      await writer.send('cwa', [q]);
      await writer.send('jma', []);
      await count(2);
      await writer.replay();
      await count(4);
      expect(frames.map((x) => x.$1), ['cwa', 'jma', 'cwa', 'jma']);
      expect(frames[2].$2.single.toMap(), q.toMap());
      expect(frames.last.$2, isEmpty);
      expect(isCurrentHostedList(deliveries.last), isTrue);
      await writer.clear();
      expect(
        isCurrentHostedList(deliveries.last),
        isFalse,
        reason: 'held after decoding, cleared before foreground merge',
      );
      await writer.replay();
      await writer.send('jma', [q]);
      await count(5);
      expect(frames.last.$1, 'jma');
    } finally {
      await writer.close();
      await sub.cancel();
      await waiter.close();
    }
  }, skip: Platform.environment['RQ_STATION_CORE_LIBRARY'] == null);
  test('source list begin/restart/replay does not mutate station queue or station epoch', () {
    final station = HostedStationBus.writer(), sr = HostedStationBus.reader();
    final lists = HostedListBus.writer(), lr = HostedListBus.reader();
    try {
      station.publish(Uint8List.fromList([1, 2, 3]));
      lists.publish(Uint8List.fromList([17, 16]));
      expect(lr.next(), [17, 16]);
      final epoch = sr.currentEpoch;
      final restarted = HostedListBus.writer();
      expect(
        lists.reset,
        throwsStateError,
        reason: 'a retired writer cannot invalidate the new producer',
      );
      final active = restarted.currentEpoch;
      restarted.reset();
      expect(restarted.currentEpoch, isNot(active));
      restarted.close();
      expect(sr.currentEpoch, epoch);
      expect(sr.next(), [1, 2, 3]);
    } finally {
      station.close();
      sr.close();
      lists.close();
      lr.close();
    }
  }, skip: Platform.environment['RQ_STATION_CORE_LIBRARY'] == null);
  test('native clear invalidates unread backlog; absent-reader replay coalesces without duplicates', () async {
    final writer = HostedListWriter(), manual = HostedListBus.reader();
    try {
      await writer.clear();
      expect(manual.next(), isNull);
      await writer.send('usgs', [q]); // leave queued
      await writer.clear();
      expect(manual.next(), isNull);
      await Future<void>.delayed(const Duration(milliseconds: 2100));
      expect(manual.hasRecentReader, isFalse);
      await writer.send('cwa', [q]);
      await writer.send('cwa', []);
      for (var i = 0; i < 8; i++) {
        await writer.replay();
      }
      expect(
        manual.next(),
        isNull,
        reason: 'no physical packets enqueued while absent',
      );
      await Future<void>.delayed(const Duration(milliseconds: 220));
      expect(decodeHostedList(manual.next()!).$2, isEmpty);
      expect(manual.next(), isNull, reason: 'only last cwa value flushed once');
    } finally {
      await writer.close();
      manual.close();
    }
  }, skip: Platform.environment['RQ_STATION_CORE_LIBRARY'] == null);
  test(
    'reader exit is explicit, bounded, and subsequent attach reopens',
    () async {
      var opens = 0, reconnects = 0, errors = 0;
      final stable = StreamController<HostedListDelivery>();
      final ready = Completer<void>();
      final recv = HostedListReceiver(
        backoff: const Duration(milliseconds: 1),
        maxRetries: 1,
        open: (onReady) {
          opens++;
          scheduleMicrotask(onReady);
          return opens < 3 ? Stream.error(StateError('fault')) : stable.stream;
        },
        onFault: (_, __) => errors++,
        onReconnect: () => reconnects++,
        onData: (_) => ready.complete(),
      );
      try {
        recv.attach();
        await Future<void>.delayed(const Duration(milliseconds: 60));
        expect(opens, 2);
        expect(errors, 2);
        recv.attach();
        await Future<void>.delayed(Duration.zero);
        stable.add((epoch: 1, frame: ('usgs', [q])));
        await ready.future;
        expect(opens, 3);
        expect(reconnects, 2);
      } finally {
        await recv.dispose();
        await stable.close();
      }
    },
  );
  test(
    '64 pending data cannot reject or overtake reserved clear/close',
    () async {
      final release = Completer<void>(), observed = <String>[];
      final w = HostedListWriter.withDispatcherForTest((cmd) async {
        if (observed.isEmpty) await release.future;
        observed.add(cmd is HostedSourceList ? cmd.$1 : cmd.toString());
      });
      final jobs = [
        for (var i = 0; i < 64; i++) w.send('s$i', [q]),
      ];
      await expectLater(w.send('overflow', [q]), throwsStateError);
      final clear = w.clear();
      final duplicate = w.clear();
      expect(identical(clear, duplicate), isTrue);
      final close = w.close();
      expect(identical(close, w.close()), isTrue);
      release.complete();
      await Future.wait([...jobs, clear, close]);
      expect(observed, [for (var i = 0; i < 64; i++) 's$i', 'clear', 'close']);
      await expectLater(w.send('late', [q]), throwsStateError);
    },
  );
  test('failed reset cannot attach new ownership, publish old epoch, or replay; later successful reset restores it', () async {
    var fail = true, attached = 0;
    final observed = <String>[];
    final w = HostedListWriter.withDispatcherForTest((cmd) async {
      if (cmd == 'clear' && fail) {
        throw StateError('stale native epoch');
      }
      observed.add(cmd is HostedSourceList ? cmd.$1 : cmd.toString());
    });
    Future<void> reload() async {
      await w.clear();
      attached++;
    }

    final blocked = expectLater(reload(), throwsStateError);
    final concurrent = expectLater(w.send('new-data', [q]), throwsStateError);
    await Future.wait([blocked, concurrent]);
    await expectLater(w.replay(), throwsStateError);
    expect(observed, isEmpty);
    expect(attached, 0);
    fail = false;
    await reload();
    await w.send('new-data', [q]);
    await w.close();
    expect(attached, 1);
    expect(observed, ['clear', 'new-data', 'close']);
  });
}
