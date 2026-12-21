import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/state/earthquake_information.dart';

import 'state_test_events.dart';

void main() {
  group('informationFragmentKind', () {
    test('JMA telegram types', () {
      InformationFragmentKind kind({
        String title = '',
        String? issue,
        String? product,
      }) => informationFragmentKind(
        testInfo(
          'p2pJmaEqlist',
          'e',
          title: title,
          issueType: issue,
          product: product,
        ),
      );
      expect(kind(issue: 'ScalePrompt'), InformationFragmentKind.preliminary);
      expect(kind(product: 'VXSE51'), InformationFragmentKind.preliminary);
      expect(kind(issue: 'Destination'), InformationFragmentKind.hypocenter);
      expect(kind(title: '遠地地震に関する情報'), InformationFragmentKind.hypocenter);
      expect(
        kind(issue: 'ScaleAndDestination'),
        InformationFragmentKind.hypocenterAndIntensity,
      );
      expect(
        kind(issue: 'DetailScale'),
        InformationFragmentKind.hypocenterAndIntensity,
      );
      expect(kind(product: 'VXSE61'), InformationFragmentKind.hypocenterUpdate);
      expect(kind(title: 'その他の情報'), InformationFragmentKind.other);
      expect(kind(title: '遠地噴火に関する情報'), InformationFragmentKind.other);
      expect(
        informationFragmentKind(testInfo('jmaEqlist', 'e', canceled: true)),
        InformationFragmentKind.cancel,
      );
    });

    test('other agencies: automatic is preliminary, otherwise reviewed', () {
      expect(
        informationFragmentKind(testInfo('cencEqlist', 'c', report: '自动测定')),
        InformationFragmentKind.preliminary,
      );
      expect(
        informationFragmentKind(testInfo('cencEqlist', 'c', report: '正式测定')),
        InformationFragmentKind.hypocenterAndIntensity,
      );
    });
  });

  group('InformationUpdateTracker', () {
    test('first call primes, later calls report changes oldest first', () {
      final tracker = InformationUpdateTracker();
      final old = testInfo('jmaEqlist', 'a', secondsAgo: 600);
      expect(tracker.update([old, testEew('jmaEew', 'x')]), isEmpty);

      final sokuhou = testInfo(
        'p2pJmaEqlist',
        'b',
        issueType: 'ScalePrompt',
        secondsAgo: 5,
      );
      final cwa = testInfo('cwaEqlist', 'c', secondsAgo: 1);
      var updates = tracker.update([old, sokuhou, cwa]);
      expect(updates.map((u) => u.key), [
        ('jmaEqlist', 'b'),
        ('cwaEqlist', 'c'),
      ]);
      expect(updates.first.isNew, isTrue);
      expect(updates.first.kind, InformationFragmentKind.preliminary);

      // Same earthquake, next fragment: an update, not new.
      final detail = testInfo(
        'p2pJmaEqlist',
        'b',
        issueType: 'ScaleAndDestination',
      );
      updates = tracker.update([old, detail, cwa]);
      expect(updates.single.key, ('jmaEqlist', 'b'));
      expect(updates.single.isNew, isFalse);

      // Unchanged input reports nothing; EEWs never appear.
      expect(
        tracker.update([old, detail, cwa, testEew('jmaEew', 'y')]),
        isEmpty,
      );
    });
  });

  group('SelectedEarthquake', () {
    InformationUpdate update(
      String source,
      String id, {
      String? issue,
      bool canceled = false,
    }) => InformationUpdate(
      key: informationKey(testInfo(source, id)),
      event: testInfo(source, id, issueType: issue, canceled: canceled),
      kind: informationFragmentKind(
        testInfo(source, id, issueType: issue, canceled: canceled),
      ),
      isNew: true,
    );

    test(
      'latest by default, every fragment selects, user pick holds until then',
      () {
        final selected = SelectedEarthquake();
        const a = ('jmaEqlist', 'a'), b = ('jmaEqlist', 'b');
        expect(selected.ensure(latest: a, exists: (_) => false), isTrue);
        expect(selected.origin, SelectionOrigin.latest);
        // Still listed: ensure keeps it.
        expect(selected.ensure(latest: b, exists: (k) => k == a), isFalse);
        expect(selected.key, a);

        selected.select(b);
        expect(selected.origin, SelectionOrigin.user);
        // A new fragment of another earthquake takes the selection.
        expect(
          selected.apply(update('p2pJmaEqlist', 'c', issue: 'ScalePrompt')),
          isTrue,
        );
        expect(selected.key, ('jmaEqlist', 'c'));
        expect(selected.origin, SelectionOrigin.update);

        // "Other" information never selects.
        expect(
          selected.apply(update('jmaEqlist', 'z', issue: 'Other')),
          isFalse,
        );
        expect(selected.key, ('jmaEqlist', 'c'));
      },
    );

    test('cancellation of the selection falls back to the latest', () {
      final selected = SelectedEarthquake()..select(('jmaEqlist', 'c'));
      expect(
        selected.apply(
          update('jmaEqlist', 'c', canceled: true),
          latest: ('jmaEqlist', 'a'),
        ),
        isTrue,
      );
      expect(selected.key, ('jmaEqlist', 'a'));
      // Cancelling something else changes nothing.
      expect(selected.apply(update('jmaEqlist', 'q', canceled: true)), isFalse);
    });
  });

  group('isPairedWithLiveEew', () {
    InformationUpdate u(String source, {String? issue, String title = ''}) {
      final e = testInfo(source, 'i', issueType: issue, title: title);
      return InformationUpdate(
        key: informationKey(e),
        event: e,
        kind: informationFragmentKind(e),
        isNew: true,
      );
    }

    test('before the Rust gate only JMA paired with a live JMA EEW passes', () {
      final jma = testEew('jmaEew', 'e');
      final cwa = testEew('cwaEew', 'w');
      expect(
        isPairedWithLiveEew(u('p2pJmaEqlist', issue: 'ScalePrompt'), [jma]),
        isTrue,
      );
      expect(
        isPairedWithLiveEew(u('p2pJmaEqlist', issue: 'ScalePrompt'), [cwa]),
        isFalse,
      );
      expect(isPairedWithLiveEew(u('cwaEqlist'), [cwa]), isFalse);
      expect(
        isPairedWithLiveEew(u('jmaEqlist', title: '遠地地震に関する情報'), [jma]),
        isFalse,
      );
      expect(
        isPairedWithLiveEew(u('jmaEqlist'), [
          testEew('jmaEew', 'e', canceled: true),
        ]),
        isFalse,
      );
      // With all pairs admitted (after the gate), CWA pairs with CWA.
      expect(
        isPairedWithLiveEew(
          u('cwaEqlist'),
          [cwa],
          admittedSources: eewInformationPairs.values.expand((s) => s).toSet(),
        ),
        isTrue,
      );
    });
  });
}
