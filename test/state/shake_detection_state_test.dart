import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/state/shake_detection_state.dart';

void main() {
  test('only new detections and level increases switch the view', () {
    final tracker = ShakeDetectionTracker();
    ShakeDetection d(ShakeLevel level, [int regions = 1]) =>
        ShakeDetection(id: 'nied:1', level: level, regions: regions);

    var changes = tracker.update([d(ShakeLevel.weak)]);
    expect(changes.single.isNew, isTrue);
    // New but below the default threshold (medium): no switch.
    expect(changes.single.switchesView(ShakeLevel.medium), isFalse);

    // Same level again: nothing to report.
    expect(tracker.update([d(ShakeLevel.weak)]), isEmpty);

    // Level up to medium: switch.
    changes = tracker.update([d(ShakeLevel.medium)]);
    expect(changes.single.isLevelUp, isTrue);
    expect(changes.single.switchesView(ShakeLevel.medium), isTrue);

    // Region expansion only: reported, but never switches.
    changes = tracker.update([d(ShakeLevel.medium, 3)]);
    expect(changes.single.isRegionExpanded, isTrue);
    expect(changes.single.switchesView(ShakeLevel.medium), isFalse);

    // A dip and recovery to the same peak is not a level-up.
    expect(tracker.update([d(ShakeLevel.weak, 3)]), isEmpty);
    expect(tracker.update([d(ShakeLevel.medium, 3)]), isEmpty);

    // The detection ends; the same id later is new again.
    tracker.update(const []);
    expect(tracker.isActive, isFalse);
    expect(tracker.update([d(ShakeLevel.strong)]).single.isNew, isTrue);
  });
}
