import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/models/tsunami_message.dart';
import 'package:flutterrhythmquake/state/tsunami_state.dart';

import 'state_test_events.dart';

TsunamiMessage bulletin(
  TsunamiGrade grade, {
  String id = 't1',
  int report = 1,
  String title = '',
}) => TsunamiMessage(
  source: TsunamiSource.jma,
  id: id,
  reportNumber: report,
  grade: grade,
  title: title,
);

void main() {
  test('issued, updated, upgraded, downgraded and cleared like KEVi', () {
    final tracker = TsunamiTracker();
    List<TsunamiChangeKind> kinds(TsunamiMessage? m) =>
        tracker.update([m], testNow).map((c) => c.kind).toList();

    expect(kinds(bulletin(TsunamiGrade.watch)), [TsunamiChangeKind.issued]);
    expect(tracker.isActive, isTrue);
    expect(kinds(bulletin(TsunamiGrade.watch)), isEmpty);
    expect(kinds(bulletin(TsunamiGrade.watch, report: 2)), [
      TsunamiChangeKind.updated,
    ]);
    final up = tracker.update([
      bulletin(TsunamiGrade.majorWarning, report: 3),
    ], testNow);
    expect(up.single.kind, TsunamiChangeKind.upgraded);
    expect(up.single.isWarningLevel, isTrue);
    expect(up.single.switchesView, isTrue);
    final down = tracker.update([
      bulletin(TsunamiGrade.warning, report: 4),
    ], testNow);
    expect(down.single.kind, TsunamiChangeKind.downgraded);
    expect(down.single.switchesView, isFalse);
    expect(kinds(bulletin(TsunamiGrade.none, report: 5, title: '津波警報解除')), [
      TsunamiChangeKind.cleared,
    ]);
    expect(tracker.isActive, isFalse);
    expect(tracker.lastClearedAt, testNow);
  });

  test('a source that stops publishing clears', () {
    final tracker = TsunamiTracker()
      ..update([bulletin(TsunamiGrade.warning)], testNow);
    expect(
      tracker.update(const [], testNow).single.kind,
      TsunamiChangeKind.cleared,
    );
  });
}
