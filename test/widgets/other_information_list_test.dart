import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/models/jma_megaquake_advisory.dart';
import 'package:flutterrhythmquake/state/other_information.dart';
import 'package:flutterrhythmquake/widgets/ui/other_information_list.dart';

void main() {
  final advisory = JmaMegaquakeAdvisory(
    id: 'a',
    eventId: 'e1',
    family: JmaMegaquakeFamily.nankai,
    telegramCode: 'VYSE51',
    keyword: JmaMegaquakeKeyword.megaquakeAdvisory,
    title: '南海トラフ地震臨時情報',
    headline: '巨大地震注意の見出し',
    bodyText: '本文テキスト',
    reportTime: DateTime.utc(2026, 12, 21, 3),
  );

  test('megaquake advisory maps to a list item without map data', () {
    final item = otherInformationFromMegaquake(advisory);
    expect(item.kind, OtherInformationKind.megaquake);
    expect(item.label, '巨大地震注意');
    expect(item.sections.map((s) => s.$2), contains('本文テキスト'));
  });

  testWidgets('strip hides when empty; row opens the detail page', (
    tester,
  ) async {
    final items = ValueNotifier<List<OtherInformationItem>>(const []);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: OtherInformationStrip(items: items)),
      ),
    );
    expect(find.text('其他情报'), findsNothing);

    items.value = [otherInformationFromMegaquake(advisory)];
    await tester.pump();
    expect(find.text('其他情报'), findsOneWidget);
    expect(find.text('南海トラフ地震臨時情報'), findsOneWidget);

    await tester.tap(find.text('南海トラフ地震臨時情報'));
    await tester.pumpAndSettle();
    expect(find.byType(OtherInformationDetailPage), findsOneWidget);
    expect(find.text('本文テキスト'), findsOneWidget);
  });
}
