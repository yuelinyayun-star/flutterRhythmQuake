typedef NativeEewVoiceRequest = ({
  String key,
  String dedupe,
  String kind,
  String body,
});

final class NativeEewVoiceReports {
  static bool get supported => false;
  static NativeEewVoiceReports? open() => null;

  NativeEewVoiceRequest? announce({
    required String eventKey,
    required String? replayId,
    required bool isCanceled,
    required bool isFinal,
    required String report,
    required String warnArea,
    required String intensity,
    required String classification,
    required bool warn,
    required String body,
    required bool first,
    Map<String, Object?>? jmaText,
    Map<String, Object?>? sasmexText,
  }) => throw UnsupportedError('Rust EEW voice is unavailable');
  NativeEewVoiceRequest? announceAndroidText({
    required String eventKey,
    required String? replayId,
    required bool isCanceled,
    required bool isFinal,
    required String report,
    required String warnArea,
    required String intensity,
    required String classification,
    required bool warn,
    required bool first,
    required Map<String, Object?> androidText,
  }) => throw UnsupportedError('Rust EEW voice is unavailable');
  int? countdownWake({
    required Iterable<Map<String, Object?>> events,
    required int monotonicMs,
    required bool woke,
  }) => throw UnsupportedError('Rust EEW countdown wake unavailable');

  void pruneCountdowns(Iterable<String> keys) {}
  ({String key, int seconds})? countdown({
    required List<Map<String, Object?>> events,
    required int? selected,
    required double? latitude,
    required double? longitude,
    required DateTime now,
    required bool tablesReady,
  }) => null;

  void forget(String key, String? replayId) {}
  void dispose() {}
}

final class NativeSpeechQueue {
  static NativeSpeechQueue? open() => null;
  Map<String, dynamic> step(String op, Map<String, dynamic> inputs) =>
      throw UnsupportedError('Rust speech queue is unavailable');
}
