import 'package:web_socket_channel/web_socket_channel.dart';

import '../../models/source_status.dart';

final class NativeRhythmJmaLifecycle {
  NativeRhythmJmaLifecycle({
    required bool information,
    required Uri uri,
    required WebSocketChannel Function(Uri) openSocket,
    required void Function(SourceStatus) onStatus,
    required void Function(dynamic) onFrame,
    required bool manualClock,
  }) {
    throw UnsupportedError('Native Rhythm JMA lifecycle is not available');
  }

  static bool get supported => false;
  void start() {}
  void stop() {}
  void advanceForTest(Duration elapsed) {}
  void dispose() {}
}
