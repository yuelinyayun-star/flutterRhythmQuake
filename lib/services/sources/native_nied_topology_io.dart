import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import '../../models/source_payload.dart';
import 'native_station_core_library_io.dart';

class NativeNiedTopology {
  static bool get supported => StationCoreLibrary.supported;
  static bool get requiresArrayDirectory =>
      Platform.isWindows || Platform.isAndroid;
  static final _api = _Bindings();
  static final _frameOutput =
      !supported ||
          !StationCoreLibrary.library.providesSymbol('rq_nied_frame_output_v1')
      ? null
      : StationCoreLibrary.library.lookupFunction<
          Int32 Function(Pointer<Int64>, Size, Int32, Pointer<Int64>),
          int Function(Pointer<Int64>, int, int, Pointer<Int64>)
        >('rq_nied_frame_output_v1');
  static bool get frameOutputSupported => _frameOutput != null;
  static (int, int, List<(int, int, int, int, int)>) frameOutput(
    List<int> rows,
    bool chooseReceipt,
  ) => using((arena) {
    final n = rows.length ~/ 6;
    final input = arena<Int64>(rows.isEmpty ? 1 : rows.length);
    final output = arena<Int64>(n * 5 + 3);
    input.asTypedList(rows.length).setAll(0, rows);
    if (_frameOutput!(input, n, chooseReceipt ? 1 : 0, output) != 1) {
      throw StateError('Native NIED frame output preparation failed');
    }
    return (
      output[0],
      output[1],
      [
        for (var i = 0; i < output[2]; i++)
          (
            output[3 + i * 5],
            output[4 + i * 5],
            output[5 + i * 5],
            output[6 + i * 5],
            output[7 + i * 5],
          ),
      ],
    );
  });
  static final _arrayDirectory = _loadArrayDirectory();
  static int Function(Pointer<Uint8>, int)? _loadArrayDirectory() {
    if (!supported) return null;
    try {
      final lib = StationCoreLibrary.library;
      const symbol = 'rq_nied_array_directory_v1';
      if (!lib.providesSymbol(symbol)) return null;
      return lib.lookupFunction<
        Int32 Function(Pointer<Uint8>, Size),
        int Function(Pointer<Uint8>, int)
      >(symbol);
    } on ArgumentError {
      return null;
    } on StateError {
      return null;
    }
  }

  static bool get arrayDirectorySupported => _arrayDirectory != null;
  static int arrayDirectory(Map<String, Object?> request) => using((arena) {
    final data = JsonUtf8Encoder().convert(request);
    final input = arena<Uint8>(data.length);
    input.asTypedList(data.length).setAll(0, data);
    return _arrayDirectory!(input, data.length);
  });
  static List<dynamic> build(
    List<int> ids,
    List<double> coordinates,
    List<String> codes,
  ) {
    if (ids.length != codes.length || coordinates.length != ids.length * 2) {
      throw ArgumentError('Mismatched NIED directory columns');
    }
    return using((arena) {
      final names = JsonUtf8Encoder().convert(codes);
      final id = arena<Int64>(ids.isEmpty ? 1 : ids.length);
      final xy = arena<Double>(coordinates.isEmpty ? 1 : coordinates.length);
      final text = arena<Uint8>(names.length), size = arena<Size>();
      id.asTypedList(ids.length).setAll(0, ids);
      xy.asTypedList(coordinates.length).setAll(0, coordinates);
      text.asTypedList(names.length).setAll(0, names);
      final owner = _api.build(id, xy, ids.length, text, names.length);
      if (owner == nullptr) {
        throw StateError('Native NIED topology preparation failed');
      }
      try {
        final bytes = _api.bytes(owner, size);
        return PackedSourceJson(
              Uint8List.fromList(bytes.asTypedList(size.value)),
            ).root
            as List<dynamic>;
      } finally {
        _api.free(owner);
      }
    });
  }
}

class _Bindings {
  final lib = StationCoreLibrary.library;
  late final build = lib
      .lookupFunction<
        Pointer<Void> Function(
          Pointer<Int64>,
          Pointer<Double>,
          Size,
          Pointer<Uint8>,
          Size,
        ),
        Pointer<Void> Function(
          Pointer<Int64>,
          Pointer<Double>,
          int,
          Pointer<Uint8>,
          int,
        )
      >('rq_nied_topology_build');
  late final bytes = lib
      .lookupFunction<
        Pointer<Uint8> Function(Pointer<Void>, Pointer<Size>),
        Pointer<Uint8> Function(Pointer<Void>, Pointer<Size>)
      >('rq_nied_topology_bytes');
  late final free = lib
      .lookupFunction<
        Void Function(Pointer<Void>),
        void Function(Pointer<Void>)
      >('rq_nied_topology_free');
}
