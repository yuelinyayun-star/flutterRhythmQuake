import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/models/unified_quake_data.dart';
import 'package:flutterrhythmquake/providers/background_settings_provider.dart';
import 'package:flutterrhythmquake/providers/quake_provider.dart';
import 'package:flutterrhythmquake/widgets/ui/mobile_eew_card_host.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Quakes extends ChangeNotifier implements QuakeProvider {
  @override
  List<UnifiedQuakeData> unifiedEvents = [];

  @override
  int unifiedMapRevision = 0;

  @override
  int? unifiedSCountdown(UnifiedQuakeData _) => 42;

  void publish(UnifiedQuakeData event) {
    unifiedEvents = [event];
    unifiedMapRevision++;
    notifyListeners();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

UnifiedQuakeData _event(String id, String place) => UnifiedQuakeData(
  source: 'cwaEew',
  origin: 0,
  eventId: id,
  isEew: true,
  timeZone: 8,
  titleText: '地震预警',
  reportNumText: '第1报',
  useShindo: false,
  maxIntensity: '4',
  className: 'orange',
  hypocenter: place,
  originTime: DateTime(2026, 12, 10),
  depth: 10,
  magnitude: 4.8,
);

void main() {
  testWidgets('stale dismissal cannot close the replacement popup', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      'external_mobile_eew_card': true,
      'background_enabled': true,
    });
    final prefs = await SharedPreferences.getInstance();
    final settings = MobileEewCardSettings(prefs);
    final policy = BackgroundSettingsProvider();
    await policy.load(prefs);
    final quakes = _Quakes();
    final messenger = tester.binding.defaultBinaryMessenger;
    final outbound = <MethodCall>[];
    messenger.setMockMethodCallHandler(MobileEewCardSettings.channel, (
      call,
    ) async {
      outbound.add(call);
      return null;
    });

    final app = MultiProvider(
      providers: [
        ChangeNotifierProvider<QuakeProvider>.value(value: quakes),
        ChangeNotifierProvider<BackgroundSettingsProvider>.value(value: policy),
        ChangeNotifierProvider<MobileEewCardSettings>.value(value: settings),
      ],
      child: const MaterialApp(
        home: MobileEewCardHost(child: Scaffold(body: Text('main'))),
      ),
    );
    await tester.pumpWidget(app);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);

    final first = _event('one', '第一条预警');
    final second = _event('two', '第二条预警');
    quakes.publish(first);
    await tester.pump();
    final oldId = (outbound.last.arguments as Map)['popupId'];
    quakes.publish(second);
    await tester.pump();
    final id = (outbound.last.arguments as Map)['popupId'];
    expect(id, isNot(oldId));

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);

    Future<void> signal(String method, Object? popupId) async {
      const codec = StandardMethodCodec();
      final result = Completer<ByteData?>();
      unawaited(
        messenger.handlePlatformMessage(
          MobileEewCardSettings.channel.name,
          codec.encodeMethodCall(MethodCall(method, popupId)),
          result.complete,
        ),
      );
      await result.future;
    }

    final before = outbound.length;
    await signal('dismissEewCard', oldId);
    await signal('openEewCardDetails', id);
    await tester.pumpAndSettle();
    expect(outbound.length, before);
    expect(find.text('地震预警详情'), findsNothing);

    await signal('dismissEewCard', id);
    await tester.pumpAndSettle();
    expect(outbound.last.method, 'closeEewCard');

    await tester.pumpWidget(const SizedBox.shrink());
    settings.dispose();
    policy.dispose();
    quakes.dispose();
    messenger.setMockMethodCallHandler(MobileEewCardSettings.channel, null);
  });
}
