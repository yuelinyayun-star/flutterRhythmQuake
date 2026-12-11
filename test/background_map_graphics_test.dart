import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/services/background_service.dart';
import 'package:flutterrhythmquake/widgets/map/background_map_graphics.dart';

void main() {
  test('Android focus churn is not a visibility or background transition', () {
    (AppLifecycleStateExt, bool) step(AppLifecycleState state) => (
      BackgroundService.lifecycleStateFor(state, android: true),
      BackgroundService.isAndroidMapUiVisible(state),
    );

    final resumed = step(AppLifecycleState.resumed);
    final inactive = step(AppLifecycleState.inactive);
    final hidden = step(AppLifecycleState.hidden);
    final paused = step(AppLifecycleState.paused);
    expect(resumed, (AppLifecycleStateExt.foreground, true));
    expect(inactive, resumed);
    expect(hidden, (AppLifecycleStateExt.background, false));
    expect(paused, hidden);
    expect(step(AppLifecycleState.detached), (AppLifecycleStateExt.unknown, false));
    expect(
      BackgroundService.lifecycleStateFor(AppLifecycleState.inactive, android: false),
      AppLifecycleStateExt.background,
    );
  });

  testWidgets('an unfocused visible map keeps its graphics', (tester) async {
    final changes = <bool>[];
    final graphics = BackgroundMapGraphics(onRetentionChanged: changes.add);
    addTearDown(graphics.dispose);

    void send(AppLifecycleState state) {
      graphics.setWindowVisible(BackgroundService.isAndroidMapUiVisible(state));
    }

    send(AppLifecycleState.inactive);
    await tester.pump(BackgroundMapGraphics.releaseDelay);
    expect(graphics.retained, isTrue);

    send(AppLifecycleState.hidden);
    await tester.pump(const Duration(milliseconds: 100));
    send(AppLifecycleState.inactive);
    await tester.pump(BackgroundMapGraphics.releaseDelay);
    expect(changes, isEmpty);

    send(AppLifecycleState.hidden);
    send(AppLifecycleState.paused);
    await tester.pump(BackgroundMapGraphics.releaseDelay);
    expect(changes, [false]);
    expect(graphics.retained, isFalse);

    send(AppLifecycleState.inactive);
    expect(changes, [false, true]);
    expect(graphics.retained, isTrue);
  });
}
