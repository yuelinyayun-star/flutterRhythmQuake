import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import 'sources/native_station_core_library_io.dart';
import 'native_whews_connection_portable.dart' as portable;

abstract final class NativeWhewsConnection {
  static bool get windowsDefault => Platform.isWindows && supported;
  static bool get supported => StationCoreLibrary.supported;
  static final _library = StationCoreLibrary.library;
  static final _prepare = _library
      .lookupFunction<
        Pointer<Uint8> Function(Pointer<Uint8>, Size, Pointer<Size>),
        Pointer<Uint8> Function(Pointer<Uint8>, int, Pointer<Size>)
      >('rq_whews_connection_prepare');
  static final _free = _library
      .lookupFunction<
        Void Function(Pointer<Uint8>, Size),
        void Function(Pointer<Uint8>, int)
      >('rq_whews_connection_free');
  static final _outputs = _library
      .lookupFunction<Size Function(), int Function()>(
        'rq_whews_connection_outputs',
      );
  static int get outputs => supported ? _outputs() : 0;
  static Map<dynamic, dynamic>? _features;

  static void requireFeature(String feature) {
    if (!supported) {
      throw UnsupportedError(
        'WHEWS Rust feature unavailable on this host: $feature',
      );
    }
    final features = _features ??= Map<dynamic, dynamic>.from(
      prepare({'op': 'features'}) as Map,
    );
    if (features['version'] != 1 || features[feature] != true) {
      throw StateError('WHEWS Rust feature missing or incompatible: $feature');
    }
    if (feature == 'nativeDeadline' || feature == 'periodicDeadline') {
      NativeWhewsDeadline.validateSymbols(
        periodic: feature == 'periodicDeadline',
      );
    }
  }

  static dynamic prepare(Map<String, dynamic> request) {
    if (!supported) return portable.NativeWhewsConnection.prepare(request);
    final bytes = JsonUtf8Encoder().convert(request);
    return using((arena) {
      final input = arena<Uint8>(bytes.length), length = arena<Size>();
      input.asTypedList(bytes.length).setAll(0, bytes);
      final result = _prepare(input, bytes.length, length);
      if (result == nullptr) {
        throw StateError('Native WHEWS connection policy failed');
      }
      try {
        final decoded = jsonDecode(
          utf8.decode(result.asTypedList(length.value)),
        );
        if (decoded is Map && decoded['error'] != null) {
          throw StateError(
            'Native WHEWS connection policy: ${decoded['error']}',
          );
        }
        return decoded;
      } finally {
        _free(result, length.value);
      }
    });
  }
}

typedef _RetryCallback = Void Function(Uint64);

class NativeWhewsDeadline {
  NativeWhewsDeadline(
    int seconds,
    int generation,
    void Function(int) fire, {
    bool periodic = false,
  }) {
    void handle(int generation) {
      try {
        fire(generation);
      } finally {
        if (periodic && _handle != nullptr) _ack(_handle);
      }
    }

    _callback = NativeCallable<_RetryCallback>.listener(handle);
    try {
      _handle = (periodic ? _startPeriodic : _start)(
        seconds,
        generation,
        _callback.nativeFunction,
      );
      if (_handle == nullptr) {
        throw StateError('Native WHEWS retry deadline failed');
      }
    } catch (_) {
      _callback.close();
      rethrow;
    }
  }

  static final _start = StationCoreLibrary.library
      .lookupFunction<
        Pointer<Void> Function(
          Uint64,
          Uint64,
          Pointer<NativeFunction<_RetryCallback>>,
        ),
        Pointer<Void> Function(
          int,
          int,
          Pointer<NativeFunction<_RetryCallback>>,
        )
      >('rq_whews_retry_deadline_start');
  static final _startPeriodic = StationCoreLibrary.library
      .lookupFunction<
        Pointer<Void> Function(
          Uint64,
          Uint64,
          Pointer<NativeFunction<_RetryCallback>>,
        ),
        Pointer<Void> Function(
          int,
          int,
          Pointer<NativeFunction<_RetryCallback>>,
        )
      >('rq_whews_periodic_deadline_start');
  static final _ack = StationCoreLibrary.library
      .lookupFunction<
        Void Function(Pointer<Void>),
        void Function(Pointer<Void>)
      >('rq_whews_periodic_deadline_ack');
  static final _cancel = StationCoreLibrary.library
      .lookupFunction<
        Void Function(Pointer<Void>),
        void Function(Pointer<Void>)
      >('rq_whews_retry_deadline_cancel');

  static void validateSymbols({required bool periodic}) {
    final existing = _symbols;
    if (periodic && !_periodicSymbols) {
      throw StateError('WHEWS periodic deadline symbols unavailable');
    }
    if (!existing) throw StateError('WHEWS deadline symbols unavailable');
  }

  static final bool _symbols = <Function>[_start, _cancel].length == 2;
  static final bool _periodicSymbols =
      <Function>[_startPeriodic, _ack].length == 2;

  late final NativeCallable<_RetryCallback> _callback;
  Pointer<Void> _handle = nullptr;

  void cancel() {
    if (_handle == nullptr) return;
    _cancel(_handle);
    _handle = nullptr;
    _callback.close();
  }
}
