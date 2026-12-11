import 'map_drag_trace_stub.dart'
    if (dart.library.ffi) 'map_drag_trace_ffi.dart'
    as backend;

/// Optional Android Perfetto markers. Off in normal builds. Use fixed labels,
/// and close sections before awaiting to keep the thread-local stack balanced.
abstract final class MapDragTrace {
  static const enabled = bool.fromEnvironment('RQ_MAP_DRAG_TRACE');

  static bool begin(String label) => enabled && backend.begin(label);

  static void end(bool active) {
    if (active) backend.end();
  }

  static void mark(String label) => end(begin(label));

  static T measure<T>(String label, T Function() body) {
    final section = begin(label);
    try {
      return body();
    } finally {
      end(section);
    }
  }
}
