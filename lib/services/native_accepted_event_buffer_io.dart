import 'dart:convert';
import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'sources/native_station_core_library_io.dart';

final class NativeAcceptedEventBuffer implements Finalizable {
  NativeAcceptedEventBuffer(List<String> rows, int nowMs)
    : _owner = _restore(rows, nowMs) {
    if (_owner == nullptr) {
      throw StateError('Could not restore Rust accepted-event buffer');
    }
    _finalizer.attach(this, _owner);
  }

  final Pointer<Void> _owner;
  static bool get supported => StationCoreLibrary.supported;
  static DynamicLibrary get _library => StationCoreLibrary.library;

  static final _open = _library
      .lookupFunction<
        Pointer<Void> Function(Pointer<Uint8>, Size, Int64),
        Pointer<Void> Function(Pointer<Uint8>, int, int)
      >('rq_background_accepted_buffer_open');
  static final _finalizer = NativeFinalizer(
    _library.lookup<NativeFunction<Void Function(Pointer<Void>)>>(
      'rq_background_accepted_buffer_close',
    ),
  );
  static final _eligible = _library
      .lookupFunction<Uint8 Function(Uint8), int Function(int)>(
        'rq_background_accepted_buffer_eligible',
      );
  static final _append = _library
      .lookupFunction<
        Uint8 Function(Pointer<Void>, Pointer<Uint8>, Size),
        int Function(Pointer<Void>, Pointer<Uint8>, int)
      >('rq_background_accepted_buffer_append');
  static final _read = _library
      .lookupFunction<
        Pointer<Uint8> Function(Pointer<Void>, Int64, Uint8, Pointer<Size>),
        Pointer<Uint8> Function(Pointer<Void>, int, int, Pointer<Size>)
      >('rq_background_accepted_buffer_read');
  static final _release = _library
      .lookupFunction<
        Void Function(Pointer<Uint8>, Size),
        void Function(Pointer<Uint8>, int)
      >('rq_background_accepted_buffer_release');

  static T _input<T>(String wire, T Function(Pointer<Uint8>, int) call) =>
      using((arena) {
        final bytes = utf8.encode(wire);
        final input = arena<Uint8>(bytes.isEmpty ? 1 : bytes.length);
        input.asTypedList(bytes.length).setAll(0, bytes);
        return call(input, bytes.length);
      });

  static Pointer<Void> _restore(List<String> rows, int nowMs) {
    const required = [
      'rq_background_accepted_buffer_open',
      'rq_background_accepted_buffer_close',
      'rq_background_accepted_buffer_eligible',
      'rq_background_accepted_buffer_append',
      'rq_background_accepted_buffer_read',
      'rq_background_accepted_buffer_release',
    ];
    for (final symbol in required) {
      if (!_library.providesSymbol(symbol)) {
        throw StateError(
          'Station-core ABI 1 is missing accepted-event buffer capability ($symbol)',
        );
      }
    }
    return _input(jsonEncode(rows), (data, size) => _open(data, size, nowMs));
  }

  bool eligible(bool history, bool snapshot) =>
      _eligible((history ? 1 : 0) | (snapshot ? 2 : 0)) != 0;

  bool append(String row) => _input(row, (data, size) {
    return switch (_append(_owner, data, size)) {
      0 => false,
      1 => true,
      _ => throw StateError('Invalid Rust accepted-event row'),
    };
  });

  List<String> checkpoint(int nowMs) => _rows(nowMs, 0);
  List<String> snapshot(int nowMs) => _rows(nowMs, 1);

  List<String> _rows(int nowMs, int projection) => using((arena) {
    final length = arena<Size>();
    final data = _read(_owner, nowMs, projection, length);
    if (data == nullptr) {
      throw StateError('Could not read Rust accepted-event buffer');
    }
    try {
      final rows =
          jsonDecode(utf8.decode(data.asTypedList(length.value))) as List;
      return rows.cast<String>();
    } finally {
      _release(data, length.value);
    }
  });
}
