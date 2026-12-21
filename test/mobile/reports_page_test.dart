import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/mobile/reports/report_actions.dart';
import 'package:flutterrhythmquake/mobile/reports/report_detail_page.dart';
import 'package:flutterrhythmquake/mobile/reports/reports_page.dart';
import 'package:flutterrhythmquake/mobile/state/mobile_feed_scope.dart';
import 'package:flutterrhythmquake/models/quake_message.dart';
import 'package:flutterrhythmquake/providers/page_background_provider.dart';
import 'package:provider/provider.dart';

import 'support/fake_feed.dart';

void main() {
  late FakeSource source;
  final shown = <String>[];

  setUp(() {
    shown.clear();
    source = FakeSource()
      ..catalogBySource = {
        'cencEqlist': [
          catalogItem('c1', QuakeSourceType.cenc, DateTime(2026, 12, 21, 9)),
        ],
        'usgsEqlist': [
          catalogItem('u1', QuakeSourceType.usgs, DateTime(2026, 12, 20, 1)),
        ],
      };
    source.jmaTsunami.value = [tsunami('t', 'warning')];
  });

  Widget app() => ChangeNotifierProvider(
    create: (_) => PageBackgroundProvider(),
    child: MaterialApp(
      home: MobileFeedScope(
        source: source,
        builder: (_) => ReportsPage(
          actions: MobileReportActions(showOnMap: (_, r) => shown.add(r.key)),
        ),
      ),
    ),
  );

  testWidgets('lists all reports and filters by source locally', (
    tester,
  ) async {
    await tester.pumpWidget(app());
    expect(find.byType(ReportTile), findsNWidgets(3));
    expect(find.text('全部'), findsOneWidget);
    expect(find.text('CENC'), findsWidgets);
    expect(find.text('USGS'), findsWidgets);

    await tester.tap(find.byKey(const ValueKey('reports-filter-usgsEqlist')));
    await tester.pump();
    expect(find.byType(ReportTile), findsOneWidget);
    expect(source.sourceFilter, {'jmaEqlist'}); // global filter untouched

    await tester.tap(find.byKey(const ValueKey('reports-filter-all')));
    await tester.pump();
    expect(find.byType(ReportTile), findsNWidgets(3));
  });

  testWidgets('opens detail and shows on map', (tester) async {
    await tester.pumpWidget(app());
    await tester.tap(find.byKey(const ValueKey('catalog:cenc:c1')));
    await tester.pumpAndSettle();
    expect(find.byType(ReportDetailPage), findsOneWidget);
    expect(find.text('震源信息'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('report-show-on-map')));
    expect(shown, ['catalog:cenc:c1']);
    // No image action was provided.
    expect(find.byKey(const ValueKey('report-render-image')), findsNothing);
  });

  testWidgets('new reports update the list and visible page clears unread', (
    tester,
  ) async {
    await tester.pumpWidget(app());
    source.catalogBySource = {
      ...source.catalogBySource,
      'jmaEqlist': [
        catalogItem('j1', QuakeSourceType.jma_fan, DateTime(2026, 12, 21, 11)),
      ],
    };
    source.catalog.value++;
    await tester.pump();
    expect(find.byType(ReportTile), findsNWidgets(4));
    await tester.pump();
    final context = tester.element(find.byType(ReportsPage));
    expect(context.read<ReportFeedModel>().unread.value, 0);
  });
}
