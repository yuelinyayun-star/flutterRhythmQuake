/// Stub for non-FFI targets (e.g. Web). Windows and Android always use the
/// native Rust scheduler via `native_weather_playback_scheduler_io.dart`.
final class NativeWeatherPlaybackScheduler {
  NativeWeatherPlaybackScheduler() {
    throw UnsupportedError(
      'Rust weather playback scheduler requires native FFI support',
    );
  }

  String? get source => null;
  int? get sourceKind => null;
  bool get supported => false;
  int get index => 0;
  bool get loading => false;
  bool get playing => false;
  bool get disposed => true;
  String? get error => null;

  Map<String, dynamic> send(Map<String, Object?> command) => const {
    'actions': <Object?>[],
    'accepted': false,
    'decision': 'ignore',
  };

  void close() {}
}
