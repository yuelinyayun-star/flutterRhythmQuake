import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/mobile/shell/mobile_shell.dart';

class _Probe extends StatefulWidget {
  const _Probe(this.label);
  final String label;
  static int created = 0;
  @override
  State<_Probe> createState() => _ProbeState();
}

class _ProbeState extends State<_Probe> {
  @override
  void initState() {
    super.initState();
    _Probe.created++;
  }

  @override
  Widget build(BuildContext context) => Text(widget.label);
}

void main() {
  late MobileShellController controller;
  late List<MobileTab> changes;
  var reportsBuilt = 0;

  Widget app({bool weatherMap = false}) => MaterialApp(
    home: Scaffold(
      body: MobileShell(
        controller: controller,
        live: const _Probe('live-map'),
        reportsBuilder: (_) {
          reportsBuilt++;
          return const Text('reports-page');
        },
        weather: const Text('weather-page'),
        weatherMapVisible: weatherMap,
        settingsBuilder: (onBack) =>
            TextButton(onPressed: onBack, child: const Text('settings-page')),
        onTabChanged: changes.add,
        reportsBadge: ValueNotifier(3),
      ),
    ),
  );

  setUp(() {
    controller = MobileShellController();
    changes = [];
    reportsBuilt = 0;
    _Probe.created = 0;
  });

  bool tickerEnabled(WidgetTester tester, String text) =>
      TickerMode.valuesOf(tester.element(find.text(text, skipOffstage: false)))
          .enabled;

  testWidgets('four tabs, map instance kept and paused when hidden', (
    tester,
  ) async {
    await tester.pumpWidget(app());
    for (final label in ['即时', '情报', '气象', '设置']) {
      expect(find.text(label), findsOneWidget);
    }
    expect(find.text('live-map'), findsOneWidget);
    expect(tickerEnabled(tester, 'live-map'), isTrue);
    expect(reportsBuilt, 0);

    await tester.tap(find.byKey(const ValueKey('mobile-tab-button-reports')));
    await tester.pump();
    expect(changes, [MobileTab.reports]);
    expect(find.text('reports-page'), findsOneWidget);
    expect(find.text('live-map'), findsNothing); // offstage
    expect(tickerEnabled(tester, 'live-map'), isFalse);

    await tester.tap(find.byKey(const ValueKey('mobile-tab-button-settings')));
    await tester.pump();
    expect(find.text('settings-page'), findsOneWidget);
    expect(find.text('reports-page'), findsNothing);
    expect(tickerEnabled(tester, 'reports-page'), isFalse);

    await tester.tap(find.byKey(const ValueKey('mobile-tab-button-live')));
    await tester.pump();
    expect(find.text('live-map'), findsOneWidget);
    expect(tickerEnabled(tester, 'live-map'), isTrue);
    // One map state for the whole session.
    expect(_Probe.created, 1);
  });

  testWidgets('weather tab shows shared map only while its map is open', (
    tester,
  ) async {
    await tester.pumpWidget(app());
    controller.value = MobileTab.weather;
    await tester.pump();
    expect(find.text('weather-page'), findsOneWidget);
    expect(find.text('live-map'), findsNothing);

    await tester.pumpWidget(app(weatherMap: true));
    expect(find.text('live-map'), findsOneWidget);
    expect(tickerEnabled(tester, 'live-map'), isTrue);
    expect(_Probe.created, 1);
  });

  testWidgets('controller switches tabs and back returns to live', (
    tester,
  ) async {
    await tester.pumpWidget(app());
    controller.value = MobileTab.settings;
    await tester.pump();
    expect(find.text('settings-page'), findsOneWidget);

    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(controller.value, MobileTab.live);
    expect(find.text('live-map'), findsOneWidget);
  });

  testWidgets('reports badge shows unread count', (tester) async {
    await tester.pumpWidget(app());
    expect(find.text('3'), findsOneWidget);
  });

  testWidgets('pages see the navigation bar as bottom padding', (tester) async {
    late EdgeInsets padding;
    await tester.pumpWidget(
      MaterialApp(
        home: MobileShell(
          controller: controller,
          live: Builder(
            builder: (context) {
              padding = MediaQuery.paddingOf(context);
              return const SizedBox();
            },
          ),
          reportsBuilder: (_) => const SizedBox(),
          settingsBuilder: (_) => const SizedBox(),
        ),
      ),
    );
    expect(padding.bottom, MobileShell.navigationBarHeight);
  });
}
