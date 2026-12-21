import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/state/active_alerts.dart';

import 'state_test_events.dart';

void main() {
  group('ActiveAlertsTracker', () {
    test('keeps only live EEWs; information and history never enter', () {
      final tracker = ActiveAlertsTracker();
      final info = testEew('jmaEqlist', 'q1');
      final infoEvent = info.copyWith(isEew: false);
      final snapshot = tracker.update([
        testEew('jmaEew', 'e1'),
        infoEvent,
        testEew('cwaEew', 'h1', history: true),
      ]);
      expect(snapshot.alerts.map((a) => a.key), [('jmaEew', 'e1')]);
      expect(snapshot.primary!.displayIndex, isNull);
    });

    test('transport duplicates of one agency event stay on one alert', () {
      final tracker = ActiveAlertsTracker();
      final snapshot = tracker.update([
        testEew('jmaEew', 'e1', report: '3'),
        testEew('jmaEew', 'e1', report: '2'),
      ]);
      expect(snapshot.alerts, hasLength(1));
      expect(snapshot.primary!.event.reportNumText, '3');
    });

    test('primary is sticky and only a permitted newcomer replaces it', () {
      final calls = <(int, bool)>[];
      var answer = -1;
      final tracker = ActiveAlertsTracker(
        select: (incoming, current) {
          calls.add((incoming.length, current != null));
          return current == null ? 0 : answer;
        },
      );
      final first = testEew('jmaEew', 'e1', secondsAgo: 10);
      tracker.update([first]);
      expect(tracker.snapshot.primary!.key, ('jmaEew', 'e1'));

      // A second EEW arrives; the selector refuses to replace.
      final second = testEew('cwaEew', 'e2');
      tracker.update([first, second]);
      expect(calls.last, (1, true));
      expect(tracker.snapshot.primary!.key, ('jmaEew', 'e1'));
      expect(tracker.lastNewKeys, {('cwaEew', 'e2')});

      // Unchanged input does not consult the selector again.
      final before = calls.length;
      tracker.update([first, second]);
      expect(calls.length, before);

      // An update of the second one (e.g. upgraded to warning) may replace.
      answer = 0;
      final upgraded = testEew('cwaEew', 'e2', warn: true, report: '2');
      tracker.update([first, upgraded]);
      expect(tracker.lastUpdatedKeys, {('cwaEew', 'e2')});
      expect(tracker.snapshot.primary!.key, ('cwaEew', 'e2'));
      expect(tracker.snapshot.others.single.key, ('jmaEew', 'e1'));
    });

    test('when the primary disappears the remaining alerts compete', () {
      final tracker = ActiveAlertsTracker();
      final a = testEew('jmaEew', 'a', secondsAgo: 20);
      final b = testEew('kmaEew', 'b', secondsAgo: 10);
      final c = testEew('cwaEew', 'c', secondsAgo: 5, warn: true);
      tracker.update([a]);
      tracker.update([a, b, c]);
      expect(tracker.snapshot.primary!.key, ('cwaEew', 'c'));
      tracker.update([a, b]);
      // Fallback selector: no warning left, latest arrival wins.
      expect(tracker.snapshot.primary!.key, ('kmaEew', 'b'));
      tracker.update(const []);
      expect(tracker.snapshot.isEmpty, isTrue);
    });

    test('cancelled reports stay listed but do not lead', () {
      final tracker = ActiveAlertsTracker();
      final live = testEew('jmaEew', 'a', secondsAgo: 30);
      final cancelled = testEew('cwaEew', 'b', canceled: true);
      tracker.update([cancelled]);
      expect(tracker.snapshot.primary!.key, ('cwaEew', 'b'));
      tracker.update([cancelled, live]);
      expect(tracker.snapshot.primary!.key, ('jmaEew', 'a'));
      expect(tracker.snapshot.alerts, hasLength(2));
    });

    test('display indices are stable and assigned by occurrence', () {
      final tracker = ActiveAlertsTracker();
      final a = testEew('jmaEew', 'a', secondsAgo: 30);
      final b = testEew('kmaEew', 'b', secondsAgo: 20);
      final c = testEew('cwaEew', 'c', secondsAgo: 10);
      tracker.update([a]);
      expect(tracker.snapshot.primary!.displayIndex, isNull);
      tracker.update([c, b, a]);
      int? index(String id) => tracker.snapshot.alerts
          .firstWhere((alert) => alert.key.$2 == id)
          .displayIndex;
      expect([index('a'), index('b'), index('c')], [1, 2, 3]);
      // b ends; a and c keep their numbers, a newcomer gets the next one.
      final d = testEew('ceaEew', 'd');
      tracker.update([a, c, d]);
      expect([index('a'), index('c'), index('d')], [1, 3, 4]);
      // Back to a single alert: numbering is dropped.
      tracker.update([d]);
      expect(index('d'), isNull);
    });
  });

  test('fallback selector prefers warnings and keeps a shown primary', () {
    final forecast = testEew('jmaEew', 'a');
    final warning = testEew('cwaEew', 'b', warn: true, secondsAgo: 30);
    expect(fallbackActiveAlertSelector([forecast, warning], null), 1);
    expect(fallbackActiveAlertSelector([forecast], warning), -1);
    expect(fallbackActiveAlertSelector([warning], forecast), 0);
  });
}
