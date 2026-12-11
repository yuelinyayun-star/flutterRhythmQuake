import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import '../lib/services/foreground_nied_snapshot_bridge.dart';

void main() {
  testWidgets(
    'binary NIED mailbox skips hidden polling and emits only the latest version',
    (tester) async {
      expect(ForegroundNiedSnapshotBridge.available, isFalse);
      var visible = false;
      final updates = <(int, Uint8List)>[];
      final dispose = ForegroundNiedSnapshotBridge.listen(
        (version, value) => updates.add((version, value)),
        visible: () => visible,
      );
      try {
        final result = await tester.runAsync(
          () => Isolate.run(() {
            final succeeded1 = ForegroundNiedSnapshotBridge.tryPublish(
              Uint8List.fromList([0, 255, 1]),
            );
            final succeeded2 = ForegroundNiedSnapshotBridge.tryPublish(
              Uint8List.fromList([2, 128, 4, 255]),
            );
            return succeeded1 && succeeded2;
          }),
        );
        expect(result, isTrue);
        await tester.pump(const Duration(milliseconds: 300));
        expect(updates, isEmpty);

        visible = true;
        await tester.pump(const Duration(milliseconds: 100));
        expect(updates, hasLength(1));
        final (firstVersion, latest) = updates.single;
        expect(latest, [2, 128, 4, 255]);
        await tester.pump(const Duration(milliseconds: 400));
        expect(updates, hasLength(1));

        expect(
          ForegroundNiedSnapshotBridge.tryPublish(Uint8List.fromList([5])),
          isTrue,
        );
        await tester.pump(const Duration(milliseconds: 100));
        expect(updates, hasLength(2));
        expect(updates.last.$1, greaterThan(firstVersion));
        expect(updates.last.$2, [5]);
        expect(latest, [2, 128, 4, 255]);
      } finally {
        dispose();
      }
      expect(ForegroundNiedSnapshotBridge.available, isFalse);
      expect(
        ForegroundNiedSnapshotBridge.tryPublish(Uint8List.fromList([6])),
        isFalse,
      );
    },
    skip: !Platform.environment.containsKey('RQ_STATION_CORE_LIBRARY'),
  );
  testWidgets(
    'Yahoo takeover requires a read ack for the Yahoo key',
    (tester) async {
      var accepted = 0;
      final dispose = ForegroundNiedSnapshotBridge.listen((version, bytes) {
        expectSync(
          ForegroundNiedSnapshotBridge.requestTakeover(
            generation: 42,
            sourceToken: ForegroundNiedSnapshotBridge.yahooSourceToken,
          ),
          isTrue,
        );
        expectSync(
          ForegroundNiedSnapshotBridge.acknowledge(
            version: version,
            generation: 42,
            sourceToken: 2,
          ),
          isFalse,
        );
        expectSync(
          ForegroundNiedSnapshotBridge.acknowledge(
            version: version,
            generation: 42,
            sourceToken: ForegroundNiedSnapshotBridge.yahooSourceToken,
          ),
          isTrue,
        );
        accepted++;
      }, visible: () => true);
      try {
        final sent = await tester.runAsync(
          () => Isolate.run(() {
            if (ForegroundNiedSnapshotBridge.canBypass(
              generation: 42,
              sourceToken: ForegroundNiedSnapshotBridge.yahooSourceToken,
            ))
              return false;
            return ForegroundNiedSnapshotBridge.tryPublish(
              Uint8List.fromList([9, 8]),
              generation: 42,
              sourceToken: ForegroundNiedSnapshotBridge.yahooSourceToken,
            );
          }),
        );
        expect(sent, isTrue);
        expect(
          ForegroundNiedSnapshotBridge.canBypass(
            generation: 42,
            sourceToken: ForegroundNiedSnapshotBridge.yahooSourceToken,
          ),
          isFalse,
        );
        await tester.pump(const Duration(milliseconds: 100));
        expect(accepted, 1);
        expect(
          ForegroundNiedSnapshotBridge.canBypass(
            generation: 42,
            sourceToken: ForegroundNiedSnapshotBridge.yahooSourceToken,
          ),
          isTrue,
        );
        expect(
          ForegroundNiedSnapshotBridge.canBypass(
            generation: 43,
            sourceToken: ForegroundNiedSnapshotBridge.yahooSourceToken,
          ),
          isFalse,
        );
        ForegroundNiedSnapshotBridge.updateVisibility(false);
        expect(
          ForegroundNiedSnapshotBridge.canBypass(
            generation: 42,
            sourceToken: ForegroundNiedSnapshotBridge.yahooSourceToken,
          ),
          isFalse,
        );
      } finally {
        dispose();
      }
    },
    skip:
        !ForegroundNiedSnapshotBridge.takeoverEnabled ||
        !Platform.environment.containsKey('RQ_STATION_CORE_LIBRARY'),
  );
}
