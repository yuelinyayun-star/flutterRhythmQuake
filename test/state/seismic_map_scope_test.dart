import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/models/unified_quake_data.dart';
import 'package:flutterrhythmquake/state/active_alerts.dart';
import 'package:flutterrhythmquake/state/earthquake_information.dart';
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

  test('information view draws the selected earthquake only', () {
    final scope = SeismicMapScope(
      view: SeismicView.information,
      selectedInformation: informationKey(info),
    );
    expect(scope.includes(eew), isFalse);
    expect(scope.includes(info), isTrue);
    expect(scope.includes(testInfo('jmaEqlist', 'other')), isFalse);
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
  });

  test('a final EEW dims only while another EEW continues', () {
    ActiveAlert alert(UnifiedQuakeData e) => ActiveAlert(
      key: activeAlertKey(e),
      event: e,
      displayIndex: null,
      isPrimary: false,
    );
    final done = testEew('jmaEew', 'b', canceled: true);
    expect(dimmedAlertKeys([alert(done)]), isEmpty);
    final dimmed = dimmedAlertKeys([alert(done), alert(eew)]);
    expect(dimmed, {activeAlertKey(done)});
    final scope = SeismicMapScope(view: SeismicView.live, dimmed: dimmed);
    expect(scope.dims(done), isTrue);
    expect(scope.dims(eew), isFalse);
  });
}
