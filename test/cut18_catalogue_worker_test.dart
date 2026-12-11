import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:flutterrhythmquake/models/quake_message.dart';
import 'package:flutterrhythmquake/models/unified_quake_data.dart';
import 'package:flutterrhythmquake/services/epicenter_region_service.dart';
import 'package:flutterrhythmquake/services/hosted_list_bus_io.dart';
import 'package:flutterrhythmquake/services/hosted_source_lists.dart';
import 'package:flutterrhythmquake/services/hosted_catalogue_pollers.dart';
import 'package:flutterrhythmquake/services/quake_event_adapter.dart';
import 'package:flutterrhythmquake/services/sources/eqlist/jma_eqlist_service.dart';
import 'package:flutterrhythmquake/services/sources/eqlist/cwa_eqlist_service.dart';
import 'package:flutterrhythmquake/services/sources/eqlist/cenc_eqlist_service.dart';
import 'package:flutterrhythmquake/services/sources/usgs_eqlist_service.dart';
import 'package:flutterrhythmquake/services/sources/hosted_wolfx_ingress.dart';

const _base = 'test/fixtures/cut18_catalogue/';
const _jma = 'test/fixtures/jma_camera_20261030/p2p_history.original.json';
MockClient _client() => MockClient((req) async {
  final url = req.url;
  final file = switch (url.host) {
    'api.p2pquake.net' => _jma,
    'earthquake.usgs.gov' => '${_base}usgs-summary.original.geojson',
    'api.wolfx.jp' => '${_base}wolfx-cenc.original.json',
    'api.core.exptech.dev' =>
      url.path.endsWith('/report')
          ? '${_base}cwa-list.original.json'
          : '${_base}cwa-detail.original.json',
    _ => throw StateError('unexpected request $url'),
  };
  return http.Response.bytes(
    await File(file).readAsBytes(),
    200,
    headers: {'content-type': 'application/json; charset=utf-8'},
  );
});

// Delivers from the actual production poller owner. The only substitute is
// captured transport (original bytes) instead of public HTTP. The parent
// receives typed *current* events, but never the full mutable lists.
Future<void> _runFixtureOwner(SendPort parent) async {
  final port = ReceivePort();
  parent.send(port.sendPort);
  final owner = HostedCataloguePollers(parent, (key, rows) {
    parent.send((
      key,
      TransferableTypedData.fromList([encodeHostedList((key, rows))]),
    ));
  });
  port.listen((_) {
    owner.stop();
    port.close();
  });
  await http.runWithClient(
    () => owner.start({'jma', 'usgs', 'cwa', 'cenc'}),
    _client,
  );
}

Future<void> _wait(bool Function() done) async {
  final until = DateTime.now().add(const Duration(seconds: 20));
  while (!done() && DateTime.now().isBefore(until)) {
    await Future<void>.delayed(const Duration(milliseconds: 8));
  }
  expect(done(), isTrue);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'real JMA 100/CWA list+detail/USGS/CENC parity including originals, per-source order and typed current events across isolate',
    () async {
      await EpicenterRegionService.instance.load();
      final rx = ReceivePort();
      final streams = <String, List<dynamic>>{};
      final currents = <String, UnifiedQuakeData>{};
      final order = <String>[];
      final errs = <Object?>[];
      SendPort? quit;
      rx.listen((msg) {
        if (msg is SendPort) {
          quit = msg;
          return;
        }
        if (msg is (String, TransferableTypedData)) {
          final (source, rows) = decodeHostedList(
            msg.$2.materialize().asUint8List(),
          );
          order.add('list.$source');
          streams[source] = rows.map((q) => q.toMap()).toList();
          return;
        }
        if (msg is (String, UnifiedQuakeData)) {
          order.add('current.${msg.$2.source}');
          currents[msg.$2.source] = msg.$2;
          return;
        }
        if (msg != null) errs.add(msg);
      });
      final isolate = await Isolate.spawn(
        _runFixtureOwner,
        rx.sendPort,
        onError: rx.sendPort,
        debugName: 'test.rq.official.fixture',
      );
      try {
        await _wait(
          () => errs.isNotEmpty || streams.length == 4 && currents.length == 2,
        );
        expect(errs, isEmpty);
        final expected = <String, List<dynamic>>{};
        final expectedCurrent = <String, Map<String, dynamic>>{};
        final j = JmaEqlistService.hosted(),
            u = UsgsEqlistService.hosted(),
            w = CwaEqlistService.hosted(),
            c = CencEqlistService.hosted();
        void add(String source, List<QuakeMessage> rows) {
          expected[source] = rows.map((r) => r.toMap()).toList();
        }

        void current(String source, Map<String, dynamic> row) {
          final event = QuakeEventAdapter.convert(source, row, 0)!;
          expectedCurrent[event.source] = event.toMap();
        }

        j.onListUpdated = (v) => add('jma', v);
        u.onListUpdated = (v) => add('usgs', v);
        w.onListUpdated = (v) => add('cwa', v);
        c.onListUpdated = (v) => add('cenc', v);
        u.onCurrentUpdated = (v) => current('usgsEqlist', v);
        w.onCurrentUpdated = (v) => current('cwaEqlist', v);
        try {
          http.runWithClient(() {
            j.start();
            u.start();
            w.start();
            c.start();
          }, _client);
          await _wait(
            () => expected.length == 4 && expectedCurrent.length == 2,
          );
          expect(streams, expected);
          expect(
            currents.map((k, v) => MapEntry(k, v.toMap())),
            expectedCurrent,
          );
          expect(
            order.indexOf('current.usgsEqlist'),
            lessThan(order.indexOf('list.usgs')),
          );
          expect(
            order.indexOf('list.cwa'),
            lessThan(order.indexOf('current.cwaEqlist')),
          );
          print(
            'cut18 capture: rows=${streams.map((k, v) => MapEntry(k, v.length))} order=$order',
          );
        } finally {
          j.stop();
          u.stop();
          w.stop();
          c.stop();
        }
      } finally {
        quit?.send(null);
        isolate.kill();
        rx.close();
      }
    },
    skip: Platform.environment['RQ_STATION_CORE_LIBRARY'] == null,
  );
  test(
    'Wolfx ingress: original list bodies in transport envelopes, same results + No1 with CENC off, heartbeat unchanged and FIFO',
    () async {
      final j = File('${_base}wolfx-jma.original.json').readAsStringSync();
      final c = File('${_base}wolfx-cenc.original.json').readAsStringSync();
      String wrapped(String raw, String key) =>
          '{"type":"$key",${raw.trimLeft().substring(1)}';
      final cj = wrapped(c, 'cenc_eqlist'), jj = wrapped(j, 'jma_eqlist');
      final seen = <WolfxIngressFrame>[], errors = <Object>[];
      final ingress = HostedWolfxIngress((serial, m) {
        expect(serial, 51);
        seen.add(m);
      }, errors.add);
      try {
        ingress.add(51, false, cj);
        ingress.add(51, true, cj);
        ingress.add(51, true, '{"type":"heartbeat","timestamp":"1089"}');
        ingress.add(51, true, jj);
        await _wait(() => seen.length == 4 || errors.isNotEmpty);
        expect(errors, isEmpty);
        expect(seen.map((m) => m.type), [
          'cenc_eqlist',
          'cenc_eqlist',
          'heartbeat',
          'jma_eqlist',
        ]);
        expect(seen[0].firstEntry, jsonDecode(c)['No1']);
        expect(seen[0].listBytes, isNull);
        expect(seen[1].firstEntry, jsonDecode(c)['No1']);
        expect(seen[1].payload, isNull);
        expect(seen[2].payload, {'type': 'heartbeat', 'timestamp': '1089'});
        for (final (index, expected) in [
          (1, QuakeEventAdapter.convertWolfxCencEqlist(jsonDecode(cj))),
          (3, QuakeEventAdapter.convertWolfxJmaEqlist(jsonDecode(jj))),
        ]) {
          final got = decodeHostedList(
            seen[index].listBytes!.materialize().asUint8List(),
          );
          expect(got.$1, index == 1 ? 'cenc' : 'jma');
          expect(got.$2.map((q) => q.toMap()), expected.map((q) => q.toMap()));
        }
      } finally {
        ingress.close();
      }
    },
  );
  test(
    'writer uses real Rust FIFO; stale encoded Wolfx across reset rejected and replay contains only current epoch',
    () async {
      final w = HostedListWriter(), reader = HostedListBus.reader();
      TransferableTypedData frame(String s) => TransferableTypedData.fromList([
        encodeHostedList((s, <QuakeMessage>[])),
      ]);
      try {
        await w.clear();
        final old = hostedListEpoch;
        reader.next();
        await w.sendEncoded(old, 'jma', frame('jma'));
        expect(decodeHostedList(reader.next()!).$1, 'jma');
        await w.clear();
        reader.next();
        await w.sendEncoded(old, 'jma', frame('jma'));
        expect(reader.next(), isNull);
        await w.sendEncoded(hostedListEpoch, 'cenc', frame('cenc'));
        expect(decodeHostedList(reader.next()!).$1, 'cenc');
        await w.replay();
        expect(decodeHostedList(reader.next()!).$1, 'cenc');
        expect(reader.next(), isNull);
      } finally {
        await w.close();
        reader.close();
      }
    },
    skip: Platform.environment['RQ_STATION_CORE_LIBRARY'] == null,
  );
}
