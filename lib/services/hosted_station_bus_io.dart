import 'dart:ffi';
import 'dart:typed_data';

import 'sources/native_station_core_library_io.dart';

/// One ordered display/business stream per hosted Android engine; archive has
/// its own background delivery and never competes with this read cursor.
class HostedStationBus {
  HostedStationBus.reader() : _epoch = 0;
  HostedStationBus.writer() : _epoch = _begin() {
    if (_epoch == 0) throw StateError('Cannot open Android station producer');
  }
  final int _epoch;
  StationCoreBuffer? _scratch;
  final _readEpoch = StationCoreBuffer(8);
  int get lastEpoch => _readEpoch.pointer.cast<Uint64>().value;
  static final _getEpoch = StationCoreLibrary.library
      .lookupFunction<Uint64 Function(), int Function()>('rq_hosted_bus_epoch');
  int get currentEpoch => _getEpoch();
  static final _setPhysical = StationCoreLibrary.library.lookupFunction<
    Int32 Function(Uint64, Uint64, Uint8),
    int Function(int, int, int)
  >('rq_hosted_bus_set_nied_physical');
  static final _physical = StationCoreLibrary.library.lookupFunction<
    Int32 Function(Uint64, Uint64),
    int Function(int, int)
  >('rq_hosted_bus_nied_physical');

  void requestNiedPhysical(int epoch, int generation, bool enabled) {
    final rc = _setPhysical(epoch, generation, enabled ? 1 : 0);
    if (rc < 0) throw StateError('NIED physical request failed: $rc');
  }

  void clearNiedPhysical() => requestNiedPhysical(_epoch, 0, false);

  bool niedPhysicalRequested(int generation) {
    final rc = _physical(_epoch, generation);
    if (rc < 0) throw StateError('NIED physical read failed: $rc');
    return rc == 1;
  }
  static final _begin = StationCoreLibrary.library
      .lookupFunction<Uint64 Function(), int Function()>('rq_hosted_bus_begin');
  static final _send = StationCoreLibrary.library
      .lookupFunction<
        Int32 Function(Uint64, Pointer<Uint8>, Uint32),
        int Function(int, Pointer<Uint8>, int)
      >('rq_hosted_bus_publish');
  static final _readerRecent = StationCoreLibrary.library
      .lookupFunction<Int32 Function(), int Function()>(
        'rq_hosted_bus_reader_recent',
      );
  bool get hasRecentReader {
    final rc = _readerRecent();
    if (rc < 0) throw StateError('Android station reader health failed: $rc');
    return rc == 1;
  }

  static final _read = StationCoreLibrary.library
      .lookupFunction<
        Int32 Function(Pointer<Uint8>, Uint32, Pointer<Uint64>),
        int Function(Pointer<Uint8>, int, Pointer<Uint64>)
      >('rq_hosted_bus_read');

  StationCoreBuffer _reserve(int bytes) {
    final old = _scratch;
    if (old != null && old.length >= bytes) return old;
    final next = StationCoreBuffer(bytes);
    _scratch = next;
    old?.dispose();
    return next;
  }

  void publish(Uint8List bytes) {
    final n = bytes.length;
    if (n == 0 || n > 16 * 1024 * 1024) throw RangeError.value(n);
    final out = _reserve(n);
    out.pointer.asTypedList(n).setAll(0, bytes);
    final rc = _send(_epoch, out.pointer, n);
    if (rc != 1)
      throw StateError('Android station publish failed (rc=$rc, bytes=$n)');
  }

  Uint8List? next() {
    // Do not allocate for an empty poll. Reuse the caller-owned FFI buffer;
    // detach only the actual accepted packet before passing it to a consumer.
    var b = _reserve(256);
    var n = _read(b.pointer, b.length, _readEpoch.pointer.cast<Uint64>());
    while (n > b.length) {
      b = _reserve(n);
      n = _read(b.pointer, b.length, _readEpoch.pointer.cast<Uint64>());
    }
    if (n < 0) throw StateError('Android station read failed (rc=$n)');
    if (n == 0) return null;
    // A one-byte envelope precedes StandardMessageCodec; its typed arrays
    // require *absolute* natural alignment. Detach with one copy directly
    // into an offset-7 view so payload byte 0 begins at backing offset 8.
    final bytes = Uint8List.sublistView(Uint8List(n + 7), 7);
    bytes.setAll(0, b.pointer.asTypedList(n));
    return bytes;
  }

  void close() {
    _scratch?.dispose();
    _scratch = null;
    _readEpoch.dispose();
  }
}
