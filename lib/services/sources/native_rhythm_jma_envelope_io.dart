import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import 'native_station_core_library_io.dart';

abstract final class NativeRhythmJmaEnvelope {
  static bool get enabled =>
      StationCoreLibrary.supported &&
      ((Platform.isWindows &&
              const bool.fromEnvironment('RQ_RHYTHM_JMA_ENVELOPE_RUST_CANDIDATE', defaultValue: true)) ||
          (Platform.isAndroid &&
              const bool.fromEnvironment('RQ_RHYTHM_JMA_ENVELOPE_ANDROID_RUST_CANDIDATE', defaultValue: true)));

  static final _route = StationCoreLibrary.library.lookupFunction<
      Uint8 Function(Pointer<Uint8>, Size, Uint8),
      int Function(Pointer<Uint8>, int, int)>(
        'rq_rhythm_jma_envelope_class_v1',
      );

  static void requireAbi() {
    if (!enabled) return;
    try {
      _route;
    } on ArgumentError catch (error) {
      throw StateError('Required native Rhythm JMA envelope ABI unavailable: $error');
    }
  }

  static int route(
    Object? kind,
    Object? product,
    Object? classification,
    bool information,
  ) => using((arena) {
    // A field containing NUL cannot match any accepted literal. Encode it as
    // a known nonmatching field rather than letting it change the framing.
    String field(Object? input) =>
        input is String && !input.contains('\u0000') ? input : '';
    final bytes = utf8.encode(
      '${field(kind)}\u0000${field(product)}\u0000${field(classification)}',
    );
    final data = arena<Uint8>(bytes.length);
    data.asTypedList(bytes.length).setAll(0, bytes);
    return _route(data, bytes.length, information ? 1 : 0);
  });
}
