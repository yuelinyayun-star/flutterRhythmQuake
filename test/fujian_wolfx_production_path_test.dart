import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/services/sources/wolfx_service.dart';
import 'package:flutterrhythmquake/widgets/ui/mobile_eew_card_presentation.dart';

class _LoopbackOverrides extends HttpOverrides {
  _LoopbackOverrides(this.port);
  final int port;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      _LoopbackClient(super.createHttpClient(context), port);
}

class _LoopbackClient implements HttpClient {
  _LoopbackClient(this.inner, this.port);

  final HttpClient inner;
  final int port;

  Uri _local(Uri remote) => remote.replace(
    scheme: 'http',
    host: InternetAddress.loopbackIPv4.address,
    port: port,
  );

  @override
  Future<HttpClientRequest> getUrl(Uri url) => inner.getUrl(_local(url));

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) =>
      inner.openUrl(method, _local(url));

  @override
  set badCertificateCallback(
    bool Function(X509Certificate, String, int)? callback,
  ) => inner.badCertificateCallback = callback;

  @override
  set connectionTimeout(Duration? value) => inner.connectionTimeout = value;

  @override
  void close({bool force = false}) => inner.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  for (final hosted in [false, true]) {
    test('Fujian Wolfx reports use production ingress (hosted=$hosted)', () async {
      final archive = jsonDecode(
        File('test/fixtures/eew_identity_20261013/reports.original.json')
            .readAsStringSync(),
      ) as List;
      final capture = archive.singleWhere((e) => e['source'] == 'fj_eew');
      final original = (capture['raw'] as Map).cast<String, dynamic>();
      final packets = <Map<String, dynamic>>[
        // The captured publisher response did not report depth or maximum.
        {'type': 'fj_eew', ...original},
        // Controls change inputs only. An epicentral estimate is not a maximum.
        {
          'type': 'fj_eew',
          ...original,
          'ReportNum': 2,
          'Depth': 12,
          'epicenter_intensity': 8,
        },
        {
          'type': 'fj_eew',
          ...original,
          'ReportNum': 3,
          'Depth': 12,
          'MaxIntensity': 6.8,
          'epicenter_intensity': 3.9,
        },
        {
          'type': 'fj_eew',
          ...original,
          'ReportNum': 4,
          'Depth': 12,
          'maxIntensity': '5.1',
        },
        {
          'type': 'fj_eew',
          ...original,
          'ReportNum': 5,
          'MaxIntensity': 'Infinity',
        },
      ];

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var connections = 0;
      server.listen((request) async {
        if (request.uri.path != '/all_eew' ||
            !WebSocketTransformer.isUpgradeRequest(request)) {
          request.response.statusCode = HttpStatus.serviceUnavailable;
          await request.response.close();
          return;
        }
        connections++;
        final socket = await WebSocketTransformer.upgrade(request);
        socket.listen((_) {});
        for (final packet in packets) {
          socket.add(jsonEncode(packet));
        }
      });

      await HttpOverrides.runWithHttpOverrides(() async {
        final service = WolfxService(
          hostedList: hosted
              ? (String source, TransferableTypedData packet) =>
                    fail('EEW must not be routed to a catalog list')
              : null,
        );
        try {
          final received = service.onUnifiedEvent.take(packets.length).toList();
          service.connect();
          final events = await received.timeout(const Duration(seconds: 10));
          expect(connections, 1);
          expect(events.map((e) => e.source), everyElement('fjEew'));
          expect(events.map((e) => e.apiTypeLabel), everyElement('Wolfx'));
          expect(events.map((e) => e.eventId).toSet(), {'202609150258'});
          expect(events.map((e) => e.sourcePayload), packets);
          expect(events.map((e) => e.depth), [-1, 12, 12, 12, -1]);
          expect(events.map((e) => e.maxIntensity), [
            '-',
            '-',
            '6.8',
            '5.1',
            '-',
          ]);
          expect(events.map((e) => e.isWarn), [
            false,
            false,
            true,
            false,
            false,
          ]);
          final frames = events
              .map(
                (e) => MobileEewCardPresentation(e).frame(
                  local: mobileEewLocalDisplay(
                    e,
                    region: null,
                    latitude: null,
                    longitude: null,
                    intensity: null,
                  ),
                  sCountdown: null,
                ),
              )
              .toList();
          expect(frames[0]['maximum'], '-');
          expect(frames[1]['maximum'], '-');
          expect(frames[2]['maximumLabel'], '最大烈度');
          expect(frames[2]['maximum'], 'VII');
        } finally {
          service.dispose();
        }
      }, _LoopbackOverrides(server.port));
    });
  }
}
