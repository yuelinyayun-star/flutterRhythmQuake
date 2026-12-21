import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as h;
import 'package:http/testing.dart';
import 'package:flutterrhythmquake/services/sources/usgs_dyfi_service.dart';
import 'package:flutterrhythmquake/models/quake_message.dart';

QuakeMessage row(String id, int revision) => QuakeMessage(
  source: QuakeSourceType.usgs,
  eventId: id,
  location: id,
  magnitude: 5.0,
  latitude: 35,
  longitude: 136,
  depth: 12,
  originTime: DateTime.utc(2026),
  usgsDetailUrl: 'https://example.invalid/$id',
  usgsProductTypes: 'dyfi',
  usgsUpdated: revision,
);
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  h.Response detail(String id, int? version) => h.Response(
    jsonEncode({
      'id': id,
      'properties': {
        'code': id,
        'products': {
          if (version != null)
            'dyfi': [
              {
                'code': id,
                'source': 'us',
                'status': 'UPDATE',
                'updateTime': version,
                'properties': {'maxmmi': '5.2'},
                'contents': {},
              },
            ],
        },
      },
    }),
    200,
  );
  for (final same in [false, true]) {
    for (final outcome in ['empty', 'failed', 'older product']) {
      test('late $outcome, sameId=$same', () async {
        final pending = Completer<h.Response>(), started = Completer<void>();
        final calls = <String>[];
        final s = UsgsDyfiService(
          client: MockClient((req) async {
            final id = req.url.pathSegments.last;
            calls.add(id);
            if (calls.length == 1) {
              started.complete();
              return pending.future;
            }
            return detail(id, 2000);
          }),
        );
        addTearDown(s.dispose);
        final old = row('A', 1), fresh = row(same ? 'A' : 'B', 2);
        final a = s.observe([old]);
        await started.future;
        final b = s.observe([fresh]);
        await b.timeout(const Duration(seconds: 3));
        expect(s.frameFor(fresh)?.product.updated.millisecondsSinceEpoch, 2000);
        pending.complete(
          outcome == 'failed'
              ? h.Response('', 503)
              : detail('A', outcome == 'empty' ? null : 1000),
        );
        await a;
        expect(s.errorFor(old), isNull);
        expect(s.frameFor(fresh)?.product.updated.millisecondsSinceEpoch, 2000);
        await s.observe([fresh]);
        expect(calls, ['A', fresh.eventId]);
      });
    }
  }
  test('same version dedupes and can retry current failure', () async {
    final pending = Completer<h.Response>(), started = Completer<void>();
    var count = 0;
    final s = UsgsDyfiService(
      client: MockClient((req) async {
        if (++count == 1) {
          started.complete();
          return pending.future;
        }
        return detail('A', 2000);
      }),
    );
    addTearDown(s.dispose);
    final v = row('A', 1);
    final a = s.observe([v]);
    await started.future;
    final b = s.observe([v]);
    pending.complete(h.Response('', 500));
    await Future.wait([a, b]);
    expect(count, 1);
    expect(s.errorFor(v), isNotNull);
    await s.observe([v]);
    expect(count, 2);
    expect(s.errorFor(v), isNull);
    expect(s.frameFor(v), isNotNull);
  });
  test(
    'selected event follows revision; late failure cannot change status',
    () async {
      final started = Completer<void>(), p = Completer<h.Response>();
      var count = 0;
      final s = UsgsDyfiService(
        client: MockClient((req) async {
          if (++count == 1) {
            started.complete();
            return p.future;
          }
          return detail('A', 2000);
        }),
      );
      addTearDown(s.dispose);
      final old = s.select(row('A', 1));
      await started.future;
      await s.observe([row('A', 2)]);
      p.complete(h.Response('', 500));
      await old;
      expect(s.manualFrame?.event.usgsUpdated, 2);
      expect(s.status, isNull);
      expect(count, 2);
    },
  );
  test('product withdrawn on new revision', () async {
    var count = 0;
    final s = UsgsDyfiService(
      client: MockClient(
        (req) async => detail('A', ++count == 1 ? 1000 : null),
      ),
    );
    addTearDown(s.dispose);
    final a = row('A', 1);
    await s.observe([a]);
    expect(s.frameFor(a), isNotNull);
    await s.observe([row('A', 2)]);
    expect(s.frameFor(a), isNull);
  });
  test('late response after dispose cannot notify or cache', () async {
    final started = Completer<void>(), p = Completer<h.Response>();
    var count = 0;
    final s = UsgsDyfiService(
      client: MockClient((req) async {
        started.complete();
        return p.future;
      }),
    );
    final a = row('A', 1);
    s.addListener(() {
      count++;
    });
    final job = s.observe([a]);
    await started.future;
    s.dispose();
    p.complete(detail('A', 2000));
    await job;
    expect(s.frameFor(a), isNull);
    expect(count, 0);
  });

  test(
    'a new manual selection keeps ownership when earlier request finishes',
    () async {
      final started = Completer<void>(), p = Completer<h.Response>();
      final s = UsgsDyfiService(
        client: MockClient((req) async {
          if (req.url.path == '/A') {
            started.complete();
            return p.future;
          }
          return detail('B', 2000);
        }),
      );
      addTearDown(s.dispose);
      final old = s.select(row('A', 1));
      await started.future;
      await s.select(row('B', 1));
      p.complete(detail('A', 1000));
      await old;
      expect(s.manualFrame?.event.eventId, 'B');
      expect(s.frameFor(row('A', 1)), isNull);
    },
  );
  test('superseded catalogue stops scheduling subsequent blocks', () async {
    final started = Completer<void>(), p = Completer<h.Response>();
    final calls = <String>[];
    final s = UsgsDyfiService(
      client: MockClient((req) async {
        final id = req.url.pathSegments.last;
        calls.add(id);
        if (id == 'A') {
          started.complete();
          return p.future;
        }
        return detail(id, null);
      }),
    );
    addTearDown(s.dispose);
    final old = s.observe([
      for (final id in ['A', 'B', 'C', 'D']) row(id, 1),
    ]);
    await started.future;
    await s.observe([row('E', 2)]);
    p.complete(detail('A', null));
    await old;
    expect(calls, contains('E'));
    expect(calls, isNot(contains('D')));
  });
}
