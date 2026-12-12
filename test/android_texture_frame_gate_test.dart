import 'package:flutter/scheduler.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maplibre_native/src/android/android_target.dart';

void main() {
  testWidgets(
    'drag and momentum both wait for scene submission in the same tick',
    (tester) async {
      final gate = AndroidTextureFrameGate();
      final phases = <SchedulerPhase>[];
      void request() => phases.add(SchedulerBinding.instance.schedulerPhase);
      gate.defer(request);
      await tester.pump();
      expect(phases, [SchedulerPhase.postFrameCallbacks]);
      expect(gate.pending, isFalse);
      gate.defer(request);
      await tester.pump();
      expect(phases, [
        SchedulerPhase.postFrameCallbacks,
        SchedulerPhase.postFrameCallbacks,
      ]);
    },
  );

  testWidgets('a pending post-frame demand cannot escape cancellation', (
    tester,
  ) async {
    final gate = AndroidTextureFrameGate();
    final calls = <int>[];
    gate.defer(() => calls.add(1));
    SchedulerBinding.instance.scheduleFrameCallback((_) {
      expect(gate.pending, isTrue);
      gate.defer(() => calls.add(2));
      gate.cancel();
      gate.defer(() => calls.add(3));
    });
    await tester.pump();
    expect(calls, isEmpty);
    await tester.pump();
    expect(calls, [3]);
  });

  testWidgets(
    'initial demand is free and resubmission waits for the next tick',
    (tester) async {
      final gate = AndroidTextureFrameGate();
      var calls = 0;
      expect(gate.pending, isFalse);
      void request() {
        expect(gate.pending, isFalse);
        calls++;
        if (calls == 1) gate.defer(request);
      }

      gate.defer(request);
      gate.defer(request);
      expect(gate.pending, isTrue);
      expect(calls, 0);
      await tester.pump();
      expect(calls, 1);
      expect(gate.pending, isTrue);
      await tester.pump();
      expect(calls, 2);
      expect(gate.pending, isFalse);
      await tester.pump();
      expect(calls, 2);
    },
  );

  testWidgets('ending a session cannot wake it after a replacement attaches', (
    tester,
  ) async {
    final gate = AndroidTextureFrameGate();
    final sessions = <int>[];
    gate.defer(() => sessions.add(1));
    gate.cancel();
    gate.cancel();
    expect(gate.pending, isFalse);
    gate.defer(() => sessions.add(2));
    await tester.pump();
    expect(sessions, [2]);
    gate.defer(() => sessions.add(3));
    gate.cancel();
    await tester.pump();
    expect(sessions, [2]);
  });
}
