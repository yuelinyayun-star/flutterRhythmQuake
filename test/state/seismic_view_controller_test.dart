import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/models/tsunami_message.dart';
import 'package:flutterrhythmquake/state/seismic_view_controller.dart';
import 'package:flutterrhythmquake/state/tsunami_state.dart';

const calm = SeismicWorld();
const eew = SeismicWorld(alertsLive: true);
const shaking = SeismicWorld(shakeActive: true);
const tsunamiWarning = SeismicWorld(
  tsunamiActive: true,
  tsunamiWarningLevel: true,
);
const tsunamiAdvisory = SeismicWorld(tsunamiActive: true);

TsunamiChange change(TsunamiChangeKind kind, TsunamiGrade grade) =>
    TsunamiChange(source: TsunamiSource.jma, kind: kind, grade: grade);

void main() {
  late DateTime now;
  late SeismicViewController c;

  setUp(() {
    now = DateTime.utc(2026, 12, 21, 12);
    c = SeismicViewController(clock: () => now)..start(calm);
  });

  void advance(int seconds) => now = now.add(Duration(seconds: seconds));

  test('16: startup prefers live EEW, then tsunami, otherwise live', () {
    expect(c.view, SeismicView.live);
    c.start(tsunamiAdvisory);
    expect(c.view, SeismicView.tsunami);
    c.start(const SeismicWorld(alertsLive: true, tsunamiActive: true));
    expect(c.view, SeismicView.live);
  });

  test('1, 3: a new EEW always takes the live view, updates do not switch', () {
    c.select(SeismicView.information);
    expect(c.onAlerts(hasNew: true, hasUpgrade: false), isTrue);
    expect(c.view, SeismicView.live);
    expect(c.reason, SeismicViewReason.eewAnnounce);
    c.select(SeismicView.information);
    expect(c.onAlerts(hasNew: false, hasUpgrade: false), isFalse); // rule 3
    expect(c.view, SeismicView.information);
  });

  test('4: an upgrade pulls back even during a manual hold', () {
    c.select(SeismicView.information);
    expect(c.onAlerts(hasNew: false, hasUpgrade: true), isTrue);
    expect(c.view, SeismicView.live);
    expect(c.reason, SeismicViewReason.eewUpgrade);
  });

  test('5, 6: shake detection switches only when it qualifies', () {
    c.onInformation(pairedWithLiveEew: false, world: calm);
    expect(c.view, SeismicView.information);
    expect(c.onShake(switches: false, world: shaking), isFalse); // rule 6
    expect(c.onShake(switches: true, world: shaking), isTrue);
    expect(c.view, SeismicView.live);
    // Not during a manual hold, nor away from a warning-level tsunami.
    c.select(SeismicView.information);
    expect(c.onShake(switches: true, world: shaking), isFalse);
    advance(61);
    c.onTsunami([
      change(TsunamiChangeKind.issued, TsunamiGrade.warning),
    ], tsunamiWarning);
    expect(c.view, SeismicView.tsunami);
    expect(c.onShake(switches: true, world: tsunamiWarning), isFalse);
  });

  test('7: paired information during an EEW switches and stays', () {
    c.onAlerts(hasNew: true, hasUpgrade: false);
    expect(c.onInformation(pairedWithLiveEew: true, world: eew), isTrue);
    expect(c.view, SeismicView.information);
    // Later EEW reports without upgrade do not pull back.
    expect(c.onAlerts(hasNew: false, hasUpgrade: false), isFalse);
    expect(c.view, SeismicView.information);
    // Every further fragment keeps it there.
    expect(c.onInformation(pairedWithLiveEew: true, world: eew), isFalse);
  });

  test('7b, 14: unpaired information waits until the EEW ends', () {
    c.onAlerts(hasNew: true, hasUpgrade: false);
    expect(c.onInformation(pairedWithLiveEew: false, world: eew), isFalse);
    expect(c.pending, SeismicView.information);
    expect(c.tick(eew), isFalse);
    expect(c.tick(calm), isTrue);
    expect(c.view, SeismicView.information);
    expect(c.reason, SeismicViewReason.alertsEnded);
  });

  test('7b: information during shake detection also waits', () {
    expect(c.onInformation(pairedWithLiveEew: false, world: shaking), isFalse);
    expect(c.pending, SeismicView.information);
  });

  test('8: information without EEW switches, but waits out a manual hold', () {
    expect(c.onInformation(pairedWithLiveEew: false, world: calm), isTrue);
    c.select(SeismicView.live);
    expect(c.onInformation(pairedWithLiveEew: false, world: calm), isFalse);
    expect(c.pending, SeismicView.information);
    advance(59);
    expect(c.tick(calm), isFalse);
    advance(2);
    expect(c.tick(calm), isTrue);
    expect(c.view, SeismicView.information);
    expect(c.reason, SeismicViewReason.holdExpired);
  });

  test(
    '9: information waits in the tsunami view until the bulletin clears',
    () {
      c.onTsunami([
        change(TsunamiChangeKind.issued, TsunamiGrade.warning),
      ], tsunamiWarning);
      expect(c.view, SeismicView.tsunami);
      expect(
        c.onInformation(pairedWithLiveEew: false, world: tsunamiWarning),
        isFalse,
      );
      expect(c.pending, SeismicView.information);
      expect(c.tick(tsunamiWarning), isFalse);
      // Rule 13: clearing never switches; the tsunami view stays for the
      // "cleared" display, then the waiting information view follows.
      c.onTsunami([change(TsunamiChangeKind.cleared, TsunamiGrade.none)], calm);
      expect(c.tick(calm), isFalse);
      expect(c.view, SeismicView.tsunami);
      now = now.add(const Duration(minutes: 11));
      expect(c.tick(calm), isTrue);
      expect(c.view, SeismicView.information);
    },
  );

  test(
    '10, 11: warning-level tsunami switches, but never interrupts an EEW',
    () {
      c.onInformation(pairedWithLiveEew: false, world: calm);
      expect(
        c.onTsunami([
          change(TsunamiChangeKind.issued, TsunamiGrade.majorWarning),
        ], tsunamiWarning),
        isTrue,
      );
      expect(c.view, SeismicView.tsunami);

      final d = SeismicViewController(clock: () => now)..start(calm);
      d.onAlerts(hasNew: true, hasUpgrade: false);
      const both = SeismicWorld(
        alertsLive: true,
        tsunamiActive: true,
        tsunamiWarningLevel: true,
      );
      expect(
        d.onTsunami([
          change(TsunamiChangeKind.upgraded, TsunamiGrade.warning),
        ], both),
        isFalse,
      );
      expect(d.view, SeismicView.live);
      expect(d.tsunamiWarningProminent, isTrue);
      expect(d.pending, SeismicView.tsunami);
      // Tsunami outranks waiting information; applied when the EEW ends.
      d.onInformation(pairedWithLiveEew: false, world: both);
      expect(d.pending, SeismicView.tsunami);
      expect(d.tick(tsunamiWarning), isTrue);
      expect(d.view, SeismicView.tsunami);
      expect(d.tsunamiWarningProminent, isFalse);
    },
  );

  test('10: warning-level tsunami overrides a manual hold', () {
    c.select(SeismicView.information);
    expect(
      c.onTsunami([
        change(TsunamiChangeKind.issued, TsunamiGrade.warning),
      ], tsunamiWarning),
      isTrue,
    );
  });

  test('12: lower levels switch from the information view, else wait', () {
    expect(
      c.onTsunami([
        change(TsunamiChangeKind.issued, TsunamiGrade.watch),
      ], tsunamiAdvisory),
      isFalse,
    );
    expect(c.view, SeismicView.live);
    expect(c.pending, SeismicView.tsunami);
    expect(c.badges, contains(SeismicView.tsunami));
    // Nothing live ended, so the wait is not applied on its own.
    expect(c.tick(tsunamiAdvisory), isFalse);
    expect(c.view, SeismicView.live);
    c.onInformation(pairedWithLiveEew: false, world: tsunamiAdvisory);
    expect(c.view, SeismicView.information);
    expect(
      c.onTsunami([
        change(TsunamiChangeKind.updated, TsunamiGrade.watch),
      ], tsunamiAdvisory),
      isTrue,
    );
    expect(c.view, SeismicView.tsunami);
  });

  test('12: a warning-level update (not an upgrade) is a lower level', () {
    c.onAlerts(hasNew: true, hasUpgrade: false);
    const both = SeismicWorld(
      alertsLive: true,
      tsunamiActive: true,
      tsunamiWarningLevel: true,
    );
    expect(
      c.onTsunami([
        change(TsunamiChangeKind.updated, TsunamiGrade.warning),
      ], both),
      isFalse,
    );
    expect(c.pending, SeismicView.tsunami);
    expect(c.tsunamiWarningProminent, isFalse);
  });

  test(
    '13: downgrade and clearing never switch; the entry lasts 10 minutes',
    () {
      c.onTsunami([
        change(TsunamiChangeKind.issued, TsunamiGrade.warning),
      ], tsunamiWarning);
      c.select(SeismicView.information);
      advance(61);
      expect(
        c.onTsunami([
          change(TsunamiChangeKind.downgraded, TsunamiGrade.watch),
        ], tsunamiAdvisory),
        isFalse,
      );
      expect(c.view, SeismicView.information);
      expect(
        c.onTsunami([
          change(TsunamiChangeKind.cleared, TsunamiGrade.none),
        ], calm),
        isFalse,
      );
      expect(c.tsunamiAvailable, isTrue);
      expect(c.select(SeismicView.tsunami), isTrue);
      advance(10 * 60 + 1);
      expect(c.tsunamiAvailable, isFalse);
      expect(c.tick(calm), isTrue);
      expect(c.view, SeismicView.live);
      expect(c.select(SeismicView.tsunami), isFalse);
    },
  );

  test('15: disabled triggers only mark the view', () {
    c.settings = const SeismicViewSettings(
      switchOnEewAnnounce: false,
      switchOnInformationUpdate: false,
      switchOnTsunamiUpdate: false,
      switchOnShakeDetect: false,
    );
    expect(c.onInformation(pairedWithLiveEew: false, world: calm), isFalse);
    expect(c.badges, {SeismicView.information});
    c.select(SeismicView.information);
    expect(c.badges, isEmpty);
    expect(c.onAlerts(hasNew: true, hasUpgrade: false), isFalse);
    expect(c.onShake(switches: true, world: shaking), isFalse);
    expect(
      c.onTsunami([
        change(TsunamiChangeKind.issued, TsunamiGrade.warning),
      ], tsunamiWarning),
      isFalse,
    );
    expect(c.badges, {SeismicView.live, SeismicView.tsunami});
  });

  test('17: other information only marks the information view', () {
    c.onOtherInformation();
    expect(c.view, SeismicView.live);
    expect(c.badges, {SeismicView.information});
  });
}
