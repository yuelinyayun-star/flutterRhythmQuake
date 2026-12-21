import 'dart:ffi';

import 'package:ffi/ffi.dart';

import '../../models/quake_message.dart';
import 'native_station_core_library_io.dart';
import 'source_admission_portable.dart' as portable;

export 'source_admission_portable.dart' show SourceAdmission;

portable.SourceAdmission openSourceAdmission() => StationCoreLibrary.supported
    ? _NativeAdmission()
    : portable.openSourceAdmission();

typedef _Accept = Int32 Function(
  Pointer<Void>,
  Uint32,
  Pointer<Utf16>,
  Size,
  Int64,
  Bool,
  Bool,
  Bool,
  Int64,
);

final class _NativeAdmission implements portable.SourceAdmission, Finalizable {
  static final _library = StationCoreLibrary.library;
  static final _open = _library
      .lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
        'rq_source_admission_open',
      );
  static final _release = _library.lookup<NativeFinalizerFunction>(
    'rq_source_admission_close',
  );
  static final _finalizer = NativeFinalizer(_release);
  static final _close = _release.asFunction<void Function(Pointer<Void>)>();
  static final _accept = _library
      .lookupFunction<
        _Accept,
        int Function(
          Pointer<Void>,
          int,
          Pointer<Utf16>,
          int,
          int,
          bool,
          bool,
          bool,
          int,
        )
      >('rq_source_admission_accept');

  late Pointer<Void> _handle;

  _NativeAdmission() {
    for (final symbol in const [
      'rq_source_admission_open',
      'rq_source_admission_accept',
      'rq_source_admission_close',
    ]) {
      if (!_library.providesSymbol(symbol)) {
        throw StateError('Station-core is missing $symbol');
      }
    }
    _handle = _open();
    if (_handle == nullptr) throw StateError('Cannot open source admission');
    _finalizer.attach(this, _handle, detach: this);
  }

  @override
  bool accept(QuakeMessage event) {
    final id = event.eventId.toNativeUtf16(allocator: malloc);
    try {
      final result = _accept(
        _handle,
        event.source.index,
        id,
        event.eventId.length,
        event.reportNumber ?? 0,
        event.reportNumber != null,
        event.isHistory,
        event.isInfoEvent,
        DateTime.now().microsecondsSinceEpoch,
      );
      if (result < 0) throw StateError('Invalid Rust source admission handle');
      return result == 1;
    } finally {
      malloc.free(id);
    }
  }

  @override
  void close() {
    if (_handle == nullptr) return;
    _finalizer.detach(this);
    _close(_handle);
    _handle = nullptr;
  }
}
