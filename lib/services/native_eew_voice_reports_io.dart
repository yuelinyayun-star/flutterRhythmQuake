import 'dart:convert';
import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'sources/native_station_core_library_io.dart';

typedef NativeEewVoiceRequest = ({
  String key,
  String dedupe,
  String kind,
  String body,
});

final class NativeEewVoiceReports {
  NativeEewVoiceReports._(this._id);

  final int _id;

  static bool get supported => StationCoreLibrary.supported;

  static NativeEewVoiceReports? open() {
    if (!supported) return null;
    final opened = _call({'op': 'open'})!;
    return NativeEewVoiceReports._(opened['id'] as int);
  }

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
  }) {
    final sourceText = jmaText ?? sasmexText;
    final response = _call({
      'op': jmaText != null
          ? 'announce-jma-text'
          : sasmexText != null
          ? 'announce-sasmex-text'
          : 'announce',
      'id': _id,
      'key': eventKey,
      'event': {
        'isEew': true,
        'isCanceled': isCanceled,
        'isFinal': isFinal,
        'reportNumText': report,
        'warnArea': warnArea,
        r'$replaySessionId': replayId,
      },
      if (sourceText == null) 'intensity': intensity,
      'class': classification,
      'warn': warn,
      if (sourceText == null) 'body': body,
      if (jmaText != null) 'jmaText': jmaText,
      if (sasmexText != null) 'sasmexText': sasmexText,
      'first': first,
    });
    if (response == null) return null;
    return (
      key: response['key'] as String,
      dedupe: response['dedupe'] as String,
      kind: response['kind'] as String,
      body: response['body'] as String,
    );
  }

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
  }) {
    final response = _call({
      'op': 'announce-android-text',
      'id': _id,
      'key': eventKey,
      'event': {
        'isEew': true,
        'isCanceled': isCanceled,
        'isFinal': isFinal,
        'reportNumText': report,
        'warnArea': warnArea,
        r'$replaySessionId': replayId,
      },
      'intensity': intensity,
      'class': classification,
      'warn': warn,
      'first': first,
      'androidText': androidText,
    });
    if (response == null) return null;
    return (
      key: response['key'] as String,
      dedupe: response['dedupe'] as String,
      kind: response['kind'] as String,
      body: response['body'] as String,
    );
  }

  int? countdownWake({
    required Iterable<Map<String, Object?>> events,
    required int monotonicMs,
    required bool woke,
  }) {
    final result = _call({
      'op': 'countdown-wake',
      'id': _id,
      'events': events.toList(),
      'monoMs': monotonicMs,
      'woke': woke,
    });
    if (result == null) {
      throw StateError('Windows Rust EEW countdown wake ABI unavailable');
    }
    return result['deadline'] as int?;
  }

  void pruneCountdowns(Iterable<String> keys) {
    _call({'op': 'prune-countdown', 'id': _id, 'keys': keys.toList()});
  }

  ({String key, int seconds})? countdown({
    required List<Map<String, Object?>> events,
    required int? selected,
    required double? latitude,
    required double? longitude,
    required DateTime now,
    required bool tablesReady,
  }) {
    final result = _call({
      'op': 'countdown-tick',
      'id': _id,
      'events': events,
      'selected': selected,
      'lat': latitude,
      'lng': longitude,
      'nowUs': now.microsecondsSinceEpoch,
      'tablesReady': tablesReady,
    });
    return result == null
        ? null
        : (key: result['key'] as String, seconds: result['seconds'] as int);
  }

  void forget(String key, String? replayId) {
    _call({
      'op': 'forget',
      'id': _id,
      'key': key,
      'event': {r'$replaySessionId': replayId},
    });
  }

  void dispose() {
    _call({'op': 'dispose', 'id': _id});
  }

  static final _request = StationCoreLibrary.library
      .lookupFunction<
        Pointer<Uint8> Function(Pointer<Uint8>, Size, Pointer<Size>),
        Pointer<Uint8> Function(Pointer<Uint8>, int, Pointer<Size>)
      >('rq_eew_voice_reports_v1');
  static final _free = StationCoreLibrary.library
      .lookupFunction<
        Void Function(Pointer<Uint8>, Size),
        void Function(Pointer<Uint8>, int)
      >('rq_eew_voice_reports_free_v1');

  static Map<String, dynamic>? _call(Map<String, dynamic> value) {
    final bytes = JsonUtf8Encoder().convert(value);
    return using((arena) {
      final buffer = arena<Uint8>(bytes.length);
      final outLength = arena<Size>();
      buffer.asTypedList(bytes.length).setAll(0, bytes);
      final output = _request(buffer, bytes.length, outLength);
      if (output == nullptr) throw StateError('Rust EEW voice request failed');
      try {
        final result = jsonDecode(
          utf8.decode(output.asTypedList(outLength.value)),
        );
        if (result == null) return null;
        final row = Map<String, dynamic>.from(result as Map);
        if (row['error'] != null) {
          throw StateError('Rust EEW voice: ${row['error']}');
        }
        return row;
      } finally {
        _free(output, outLength.value);
      }
    });
  }
}

final class NativeSpeechQueue {
  NativeSpeechQueue._(this._id);

  final int _id;

  static NativeSpeechQueue? open() {
    if (!NativeEewVoiceReports.supported) return null;
    final response = NativeEewVoiceReports._call({'op': 'queue:open'})!;
    return NativeSpeechQueue._(response['id'] as int);
  }

  Map<String, dynamic> step(String op, Map<String, dynamic> inputs) =>
      NativeEewVoiceReports._call({'op': 'queue:$op', 'id': _id, ...inputs})!;
}
