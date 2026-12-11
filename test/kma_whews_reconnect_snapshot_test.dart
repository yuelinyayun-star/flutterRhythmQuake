import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/core/utils/quake_time.dart';
import 'package:flutterrhythmquake/models/unified_quake_data.dart';
import 'package:flutterrhythmquake/providers/quake_provider.dart';
import 'package:flutterrhythmquake/services/background_event_processor.dart';
import 'package:flutterrhythmquake/services/quake_event_adapter.dart';
import 'package:flutterrhythmquake/services/sources/whews_service.dart';
import 'package:flutterrhythmquake/services/whews_authorization_policy.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/io.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final data = (jsonDecode(
    File('test/fixtures/eew_identity_20261013/reports.original.json')
        .readAsStringSync(),
  ) as List).cast<Map>();
  final raw = Map<String, dynamic>.from(
    data.singleWhere(
          (r) => r['api'] == 'whews-overseas' && r['source'] == 'kma_eew',
        )['raw']
        as Map,
  );
  final original = {
    'source': 'kma_eew',
    'md5': 'archive-fixture-2021007178',
    'Data': raw,
  };
  final clock = QuakeTime.unifiedInstantUtc(
    QuakeEventAdapter.convertWhews('kma_eew', raw)!,
  ).add(const Duration(seconds: 10));

  test(
    'KMA aggregate cache stays a snapshot across real WebSocket reconnect',
    () async {
      WhewsAuthorizationPolicy.storeOverride = MemoryConnectionRetryStore();
      addTearDown(() => WhewsAuthorizationPolicy.storeOverride = null);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final clients = <WebSocket>[];
      server.listen((request) async {
        final socket = await WebSocketTransformer.upgrade(request);
        clients.add(socket);
        socket.listen((_) {});
        socket.add(jsonEncode([original]));
      });
      final service = WhewsService(
        apiToken: 'local-fixture',
        socketFactory: (_) => IOWebSocketChannel.connect(
          Uri.parse('ws://127.0.0.1:${server.port}/ws/all'),
        ),
      );
      addTearDown(service.dispose);
      final delivered = <UnifiedQuakeData>[];
      final sub = service.onUnifiedEvent.listen(delivered.add);
      addTearDown(sub.cancel);
      Future<UnifiedQuakeData> connect() {
        final next = service.onUnifiedEvent.first;
        service.connect();
        return next.timeout(const Duration(seconds: 4));
      }

      final first = await connect();
      expect(first.isSnapshot, isTrue);
      service.disconnect();
      final reconnect = await connect();
      expect(reconnect.eventId, first.eventId);
      expect(reconnect.isSnapshot, isTrue);
      final next = service.onUnifiedEvent.first;
      clients.last.add(
        jsonEncode(original),
      ); // Byte-equivalent cached delivery.
      clients.last.add(
        jsonEncode({
          ...original,
          'md5': 'fresh-live-revision',
          'Data': {...raw, 'updates': 2},
        }),
      );
      final revision = await next.timeout(const Duration(seconds: 4));
      expect(revision.isSnapshot, isFalse);
      expect(revision.reportNumText, '第2報');
      expect(delivered.map((e) => e.isSnapshot), [true, true, false]);
    },
  );

  for (final native in [false, true]) {
    for (final hosted in [false, true]) {
      test(
        'KMA cached state is silent, live correction notifies (native=$native, hosted=$hosted)',
        () async {
          SharedPreferences.setMockInitialValues({});
          final service = WhewsService();
          final background = BackgroundEventProcessor(
            sourceInfoMagFilters: {},
            eewClock: () => clock,
          );
          final provider = QuakeProvider(
            startCatalogServices: false,
            nativeUnifiedEvents: native,
            eewClock: () => clock,
          );
          addTearDown(provider.dispose);
          addTearDown(service.dispose);
          await provider.eewHistoryReadyForTest;
          final notices = <UnifiedQuakeData>[];
          provider.onUnifiedEventNotified = (event, _) => notices.add(event);
          Future<UnifiedQuakeData> ingest(dynamic frame) async {
            final next = service.onUnifiedEvent.first;
            service.handleMessageForTesting(frame);
            final event = await next.timeout(const Duration(seconds: 3));
            if (hosted) {
              final accepted = background.process(event).event;
              expect(accepted, isNotNull);
              final handoff = UnifiedQuakeData.fromMap(
                jsonDecode(jsonEncode(accepted!.toMap()))
                    as Map<String, dynamic>,
              );
              expect(handoff.isSnapshot, event.isSnapshot);
              provider.handleUnifiedEventForTest(
                handoff,
                alreadyAccepted: true,
              );
            } else {
              provider.handleUnifiedEventForTest(event);
            }
            return event;
          }

          final snapshot = await ingest([original]);
          expect(snapshot.isSnapshot, isTrue);
          expect(provider.unifiedEvents.single.isSnapshot, isTrue);
          await Future<void>.delayed(const Duration(milliseconds: 350));
          expect(notices, isEmpty);
          final live = await ingest({
            ...original,
            'md5': 'new-report',
            'Data': {...raw, 'updates': 2},
          });
          expect(live.isSnapshot, isFalse);
          expect(provider.unifiedEvents.single.isSnapshot, isFalse);
          await Future<void>.delayed(const Duration(milliseconds: 400));
          expect(notices.map((e) => e.isSnapshot), [false]);
          expect(notices.single.reportNumText, '第2報');
        },
      );
    }
  }
}
