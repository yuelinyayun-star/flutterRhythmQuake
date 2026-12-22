import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/models/unified_quake_data.dart';
import 'package:flutterrhythmquake/state/earthquake_information.dart';
import 'package:flutterrhythmquake/state/information_trigger.dart';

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
      // A cancel of one fragment kind keeps the earthquake (KEVi).
      expect(
        selected.apply(
          update('jmaEqlist', 'c', canceled: true),
          latest: ('jmaEqlist', 'a'),
        ),
        isFalse,
      );
      expect(selected.key, ('jmaEqlist', 'c'));
      expect(
        selected.apply(
          update('jmaEqlist', 'c', canceled: true),
          latest: ('jmaEqlist', 'a'),
          eventCanceled: true,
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

  group('EarthquakeInformationStore (plan 5-1)', () {
    InformationUpdate up(UnifiedQuakeData e) => InformationUpdate(
      key: informationKey(e),
      event: e,
      kind: informationFragmentKind(e),
      isNew: false,
    );

    test('fragments merge; 速報 until 震源・震度; duplicates ignored', () {
      final store = EarthquakeInformationStore();
      final flash = testInfo(
        'p2pJmaEqlist',
        'e1',
        issueType: 'ScalePrompt',
        maxIntensity: '5弱',
        secondsAgo: 60,
      );
      final event = store.apply(up(flash));
      expect(event.isPreliminary, isTrue);
      expect(event.add(flash), isFalse);
      store.apply(
        up(
          testInfo(
            'p2pJmaEqlist',
            'e1',
            issueType: 'DetailScale',
            maxIntensity: '5強',
          ),
        ),
      );
      expect(event.isPreliminary, isFalse);
      expect(event.compose()!.maxIntensity, '5強');
    });

    test('cancel marks one kind; the event is cancelled only when all are', () {
      final store = EarthquakeInformationStore();
      final flash = testInfo('p2pJmaEqlist', 'e2', issueType: 'ScalePrompt');
      final source = testInfo('p2pJmaEqlist', 'e2', issueType: 'Destination');
      store.apply(up(flash));
      final event = store.apply(up(source));
      store.apply(
        up(
          testInfo(
            'p2pJmaEqlist',
            'e2',
            issueType: 'Destination',
            canceled: true,
            secondsAgo: -1,
          ),
        ),
      );
      expect(event.isCanceled, isFalse);
      expect(event.fragments.where((f) => f.canceled), hasLength(1));
      store.apply(
        up(
          testInfo(
            'p2pJmaEqlist',
            'e2',
            issueType: 'ScalePrompt',
            canceled: true,
            secondsAgo: -2,
          ),
        ),
      );
      expect(event.isCanceled, isTrue);
    });
  });

  group('InformationTriggerSettings (plan 5-2 / 5-3)', () {
    InformationUpdate up(String source, {String? issue, String max = '3'}) {
      final e = testInfo(source, 'x', issueType: issue, maxIntensity: max);
      return InformationUpdate(
        key: informationKey(e),
        event: e,
        kind: informationFragmentKind(e),
        isNew: true,
      );
    }

    test('type, source and threshold', () {
      const all = InformationTriggerSettings();
      expect(all.allows(up('p2pJmaEqlist', issue: 'ScalePrompt')), isTrue);
      final noFlash = all.copyWith(
        disabledKinds: {InformationTriggerKind.preliminary},
      );
      expect(noFlash.allows(up('p2pJmaEqlist', issue: 'ScalePrompt')), isFalse);
      final noCwa = all.copyWith(disabledSources: {'cwaEqlist'});
      expect(noCwa.allows(up('cwaEqlist')), isFalse);
      final min = all.copyWith(minIntensity: {'jmaEqlist': '5弱'});
      expect(min.allows(up('p2pJmaEqlist', max: '4')), isFalse);
      expect(min.allows(up('p2pJmaEqlist', max: '5-')), isTrue);
      expect(min.allows(up('p2pJmaEqlist', max: '5強')), isTrue);
    });

    test('only on change / rise', () {
      final rise = const InformationTriggerSettings().copyWith(
        onlyOnIntensityRise: true,
      );
      expect(rise.allows(up('jmaEqlist'), before: '3', after: '3'), isFalse);
      expect(rise.allows(up('jmaEqlist'), before: '3', after: '4'), isTrue);
      expect(rise.allows(up('jmaEqlist'), before: null, after: '1'), isTrue);
      final change = const InformationTriggerSettings().copyWith(
        onlyOnIntensityChange: true,
      );
      expect(change.allows(up('jmaEqlist'), before: '4', after: '3'), isTrue);
      expect(change.allows(up('jmaEqlist'), before: '4', after: '4'), isFalse);
    });

    test('intensity ranks', () {
      expect(intensityRank('5弱'), 5.0);
      expect(intensityRank('5-'), 5.0);
      expect(intensityRank('6+'), 6.5);
      expect(intensityRank('Ⅵ'), 6);
      expect(intensityRank('VIII'), 8);
      expect(intensityRank('-'), isNull);
    });
  });
}
