import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as h;
import 'package:http/testing.dart';
import 'package:flutterrhythmquake/services/sources/eqlist/cenc_eqlist_service.dart';
import 'package:flutterrhythmquake/services/sources/eqlist/jma_eqlist_service.dart';
import 'package:flutterrhythmquake/services/sources/usgs_eqlist_service.dart';
import 'package:flutterrhythmquake/services/sources/hinet_aqua_cmt_service.dart';
import 'package:flutterrhythmquake/services/sources/fnet_cmt_service.dart';

// Run with and without RQ_STATION_CORE_LIBRARY. Never contact a real endpoint.
class Requests {
  final pending = <Completer<h.Response>>[];
  final methods = <String>[];
  final arrivals = <int, Completer<void>>{};
  MockClient client() => MockClient((req) {
    methods.add(req.method);
    final c = Completer<h.Response>();
    pending.add(c);
    arrivals.remove(pending.length - 1)?.complete();
    return c.future;
  });
  Future<void> wait(int i) async {
    if (pending.length <= i) {
      await arrivals
          .putIfAbsent(i, () => Completer<void>())
          .future
          .timeout(const Duration(seconds: 3));
    }
  }

  Future<void> send(int i, Object body, [int code = 200]) async {
    await wait(i);
    pending[i].complete(
      h.Response(
        jsonEncode(body),
        code,
        headers: {'content-type': 'application/json'},
      ),
    );
    // Let the mock HTTP stream and service callbacks drain before the next event.
    await Future<void>.delayed(Duration.zero);
  }
}

Map<String, dynamic> row(String name) => {
  'id': name,
  'properties': {
    'code': name,
    'place': name,
    'mag': 4.5,
    'time': 1700000000000,
    'updated': 1700000020000,
  },
  'geometry': {
    'coordinates': [138.0, 35.0, 10.0],
  },
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final cenc in [true, false]) {
    final name = cenc ? 'CENC' : 'JMA';
    Object data(String n) => cenc
        ? {
            'No1': {
              'location': n,
              'time': '2026-11-20 12:01:01',
              'latitude': 34,
              'longitude': 130,
              'magnitude': 4.5,
              'depth': 12,
            },
          }
        : [
            {
              'code': 551,
              'earthquake': {
                'time': '2026/11/20 12:01:01',
                'maxScale': 30,
                'hypocenter': {
                  'name': n,
                  'latitude': 34.0,
                  'longitude': 130.0,
                  'magnitude': 4.5,
                  'depth': 12,
                },
              },
            },
          ];
    group(name, () {
      late Requests q;
      late dynamic s;
      late List<String> loc;
      late List<bool> status;
      setUp(() {
        q = Requests();
        s = cenc
            ? CencEqlistService.forTesting(q.client())
            : JmaEqlistService.forTesting(q.client());
        loc = [];
        status = [];
        s.onListUpdated = (dynamic items) {
          loc.add(items.first.location.toString());
        };
        s.onStatusChanged = status.add;
      });
      tearDown(() {
        s.stop();
      });
      test('restart drops stale result and stop drops pending error', () async {
        s.start();
        await q.wait(0);
        s.stop();
        s.start();
        await q.wait(1);
        await q.send(1, data('new'));
        await q.send(0, data('old'));
        final Future<void> stale = s.fetch();
        await q.wait(2);
        s.stop();
        await q.send(2, 'bad', 500);
        await stale;
        expect(loc, ['new']);
        expect(status, [true]);
      });
      test('same session reverse completion and fresh push', () async {
        final Future<void> a = s.fetch();
        await q.wait(0);
        final Future<void> b = s.fetch();
        await q.send(1, data('new'));
        await b;
        await q.send(0, data('old'));
        await a;
        final Future<void> c = s.fetch();
        await q.wait(2);
        s.noteExternalUpdate();
        await q.send(2, data('stale'));
        await c;
        await s.fetch();
        expect(q.methods, hasLength(3));
        expect(loc, ['new']);
        expect(status, [true]);
      });
      if (!cenc) {
        test('manual lookup leaves automatic request eligible', () async {
          final Future<void> auto = s.fetch();
          await q.wait(0);
          final Future<dynamic> manual = s.observedReports();
          await q.send(1, []);
          await manual;
          expect(status, isEmpty);
          expect(loc, isEmpty);
          await q.send(0, data('automatic'));
          await auto;
          expect(status, [true]);
          expect(loc, ['automatic']);
        });
      }
      test('stop in status callback prevents publish', () async {
        s.onStatusChanged = (bool ok) {
          status.add(ok);
          s.stop();
        };
        final Future<void> f = s.fetch();
        await q.send(0, data('obsolete'));
        await f;
        expect(status, [true]);
        expect(loc, isEmpty);
      });
      test(
        'stale exception ignored, live failure reported and can recover',
        () async {
          final Future<void> a = s.fetch();
          await q.wait(0);
          s.stop();
          q.pending[0].completeError(TimeoutException('late'));
          await a;
          expect(status, isEmpty);
          final Future<void> b = s.fetch();
          await q.send(1, 'bad', 503);
          await b;
          final Future<void> c = s.fetch();
          await q.send(2, data('fresh'));
          await c;
          expect(status, [false, true]);
          expect(loc, ['fresh']);
        },
      );
    });
  }
  test('USGS atomic snapshot, restart and late failure', () async {
    final q = Requests(), s = UsgsEqlistService.detached(client: q.client());
    addTearDown(s.stop);
    final events = <String>[];
    s.onListUpdated = (items) => events.add('list=${items.first.eventId}');
    s.onCurrentUpdated = (m) => events.add('current=${m["eventId"]}');
    s.onStatusChanged = (b) => events.add('status=$b');
    s.start();
    await q.wait(0);
    s.stop();
    s.start();
    await q.send(1, {
      'features': [row('new')],
    });
    await q.send(0, {
      'features': [row('old')],
    });
    expect(events, ['status=true', 'current=new', 'list=new']);
    expect(s.latestList.single.eventId, 'new');
    final saved = s.latestList;
    s.start();
    await q.send(2, {
      'features': [row('partial'), 42],
    });
    expect(s.latestList.single.eventId, 'new');
    expect(events, ['status=true', 'current=new', 'list=new', 'status=false']);
    s.start();
    await q.wait(3);
    s.stop();
    await q.send(3, 'error', 500);
    expect(events, hasLength(4));
    s.start();
    await q.send(4, {
      'features': [row('final')],
    });
    expect(s.latestList.single.eventId, 'final');
    expect(saved.single.eventId, 'new');
  });
  test('USGS stops inside current callback', () async {
    final q = Requests(), s = UsgsEqlistService.detached(client: q.client());
    addTearDown(s.stop);
    var current = 0, lists = 0;
    s.onCurrentUpdated = (m) {
      current++;
      s.stop();
    };
    s.onListUpdated = (_) {
      lists++;
    };
    s.start();
    await q.send(0, {
      'features': [row('first')],
    });
    expect(current, 1);
    expect(lists, 0);
  });
  for (final hi in [true, false]) {
    test(
      '${hi ? "Hi-net" : "F-net"} old finally cannot release active request',
      () async {
        final q = Requests();
        final dynamic s = hi
            ? HinetAquaCmtService.forTest(
                httpGet: (u) => q.client().get(u),
                now: DateTime.now,
                nativeForTest: true,
              )
            : FnetCmtService.forTest(
                clientFactory: q.client,
                nativeScheduleForTest: true,
              );
        final status = <bool>[];
        s.onStatusChanged = status.add;
        final Future<void> a = s.fetch();
        await q.wait(0);
        s.stop();
        final Future<void> b = s.fetch();
        await q.wait(1);
        await q.send(0, 'ok');
        expect(q.methods, ['GET', 'GET']);
        await a;
        final Future<void> c = s.fetch();
        await Future<void>.delayed(Duration.zero);
        expect(q.methods, ['GET', 'GET']);
        await c;
        s.stop();
        await q.send(1, 'bad', 500);
        await b;
        expect(status, isEmpty);
        final Future<void> d = s.fetch();
        await q.wait(2);
        await q.send(2, 'ok');
        await q.send(3, 'ok');
        await d;
        expect(q.methods.last, hi ? 'GET' : 'POST');
        final Future<void> e = s.fetch();
        await q.wait(4);
        s.stop();
        await q.send(4, 'error', 500);
        await e;
      },
    );
  }
  test('F-net only live initialization errors are reported', () async {
    final q = Requests(),
        s = FnetCmtService.forTest(
          clientFactory: q.client,
          nativeScheduleForTest: true,
        );
    final status = <bool>[];
    s.onStatusChanged = status.add;
    final a = s.fetch();
    await q.wait(0);
    s.stop();
    await q.send(0, 'error', 500);
    await a;
    expect(status, isEmpty);
    final b = s.fetch();
    await q.send(1, 'error', 500);
    await b;
    expect(status, [false]);
    s.stop();
  });
}
