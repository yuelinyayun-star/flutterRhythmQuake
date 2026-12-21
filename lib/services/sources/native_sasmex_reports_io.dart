import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import 'native_station_core_library_io.dart';

/// The preferences host gives/takes bytes. Rust owns report acceptance,
/// numbering, history limits and the compatibility checkpoint.
final class NativeSasmexReports implements Finalizable {
  NativeSasmexReports({bool requireParser = false})
    : _handle = _openVerified(requireParser) {
    if (_handle == nullptr) {
      throw StateError('Cannot create SASMEX report owner');
    }
    _finalizer.attach(this, _handle, detach: this);
  }
  static Pointer<Void> _openVerified(bool requireParser) {
    try {
      _api.restore;
      _api.apply;
      _api.take;
      _api.close;
      if (requireParser) _api.parse;
      return _api.create();
    } on ArgumentError catch (error) {
      throw StateError('Required native SASMEX report ABI unavailable: $error');
    }
  }

  static bool get windowsDefault =>
      Platform.isWindows && StationCoreLibrary.supported;
  static bool get enabled =>
      windowsDefault ||
      (const bool.fromEnvironment('RQ_NATIVE_SASMEX_REPORTS') &&
          StationCoreLibrary.supported);
  static bool get parserEnabled =>
      windowsDefault ||
      (enabled && const bool.fromEnvironment('RQ_NATIVE_SASMEX_PARSE'));
  static final _api = _Bindings();
  static final _finalizer = NativeFinalizer(_api.closePointer);

  Pointer<Void> _handle;
  int _bytes(String text, int Function(Pointer<Void>, Pointer<Uint8>, int) fn) {
    if (_handle == nullptr) throw StateError('SASMEX reports are closed');
    final bytes = utf8.encode(text);
    return using((arena) {
      final data = arena<Uint8>(bytes.length + 1);
      data.asTypedList(bytes.length).setAll(0, bytes);
      return fn(_handle, data, bytes.length);
    });
  }

  void restore(String encoded) {
    if (_bytes(encoded, _api.restore) != 1) {
      throw const FormatException('Invalid SASMEX report sequence');
    }
  }

  int? accept({
    required String id,
    required int? time,
    required bool snapshot,
    required String canonical,
  }) {
    final result = _bytes(
      jsonEncode({
        'id': id,
        'time': time,
        'snapshot': snapshot,
        'body': canonical,
      }),
      _api.apply,
    );
    if (result < 0) {
      throw const FormatException('Invalid SASMEX report identity');
    }
    return result == 0 ? null : result;
  }

  Map<String, dynamic>? parse(Map<String, dynamic> frame) {
    final body = frame['Data'];
    if (_handle == nullptr || body is! Map) return null;
    // Preserve the old Dart boundary representation of unusual scalars
    // (double strings, numeric IDs and original text). Rust validates them.
    final wire = utf8.encode(
      jsonEncode({
        'type': frame['type'] is String ? frame['type'] : null,
        'body': {
          'type': body['type'] is String ? body['type'] : null,
          'isSimulation': body['isSimulation'] == true,
          'isReplay': body['isReplay'] == true,
          for (final key in const [
            'eventId',
            'id',
            'epochMs',
            'sent',
            'updated',
            'lat',
            'lng',
            'severity',
            'region',
            'place',
            'location',
          ])
            key: body[key]?.toString(),
        },
      }),
    );
    return using((arena) {
      final data = arena<Uint8>(wire.length);
      data.asTypedList(wire.length).setAll(0, wire);
      final size = arena<Size>();
      final result = _api.parse(_handle, data, wire.length, size);
      return result == nullptr
          ? null
          : jsonDecode(utf8.decode(result.asTypedList(size.value)))
                as Map<String, dynamic>;
    });
  }

  String? takeCheckpoint() => using((arena) {
    final count = arena<Size>();
    final data = _api.take(_handle, count);
    return data == nullptr ? null : utf8.decode(data.asTypedList(count.value));
  });

  void dispose() {
    if (_handle == nullptr) return;
    _finalizer.detach(this);
    _api.close(_handle);
    _handle = nullptr;
  }
}

class _Bindings {
  final lib = StationCoreLibrary.library;
  late final create = lib
      .lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
        'rq_sasmex_reports_create',
      );
  late final restore = lib
      .lookupFunction<
        Int32 Function(Pointer<Void>, Pointer<Uint8>, Size),
        int Function(Pointer<Void>, Pointer<Uint8>, int)
      >('rq_sasmex_reports_restore');
  late final apply = lib
      .lookupFunction<
        Int64 Function(Pointer<Void>, Pointer<Uint8>, Size),
        int Function(Pointer<Void>, Pointer<Uint8>, int)
      >('rq_sasmex_reports_apply');
  late final parse = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_sasmex_reports_parse');
  late final take = lib
      .lookupFunction<
        Pointer<Uint8> Function(Pointer<Void>, Pointer<Size>),
        Pointer<Uint8> Function(Pointer<Void>, Pointer<Size>)
      >('rq_sasmex_reports_take');
  late final closePointer = lib
      .lookup<NativeFunction<Void Function(Pointer<Void>)>>(
        'rq_sasmex_reports_close',
      );
  late final close = closePointer.asFunction<void Function(Pointer<Void>)>();
}
