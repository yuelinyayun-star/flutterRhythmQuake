import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/state/active_alerts.dart';
import 'package:flutterrhythmquake/state/seismic_map_scope.dart';
import 'package:flutterrhythmquake/state/seismic_view_controller.dart';

import 'state_test_events.dart';

void main() {
  final eew = testEew('jmaEew', 'a');
  final info = testInfo('jmaEqlist', 'q');

  test('live view draws EEW and stations, not information', () {
    const scope = SeismicMapScope(view: SeismicView.live);
    expect(scope.includes(eew), isTrue);
    expect(scope.includes(info), isFalse);
    expect(scope.showsStations, isTrue);
    expect(scope.showsTsunami, isFalse);
  });

  test('information view draws information only', () {
    const scope = SeismicMapScope(view: SeismicView.information);
    expect(scope.includes(eew), isFalse);
    expect(scope.includes(info), isTrue);
    expect(scope.showsStations, isFalse);
  });

  test('tsunami view draws neither', () {
    const scope = SeismicMapScope(view: SeismicView.tsunami);
    expect(scope.includes(eew), isFalse);
    expect(scope.includes(info), isFalse);
    expect(scope.showsTsunami, isTrue);
  });

  test('numbers come from layer A; finals and cancels dim', () {
    final scope = SeismicMapScope(
      view: SeismicView.live,
      indices: {activeAlertKey(eew): 2},
    );
    expect(scope.displayIndexOf(eew), 2);
    expect(scope.displayIndexOf(info), isNull);
    expect(scope.dims(eew), isFalse);
    expect(scope.dims(testEew('jmaEew', 'b', canceled: true)), isTrue);
  });
}
