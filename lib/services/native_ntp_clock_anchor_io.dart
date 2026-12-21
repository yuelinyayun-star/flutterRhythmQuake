import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'sources/native_station_core_library_io.dart';

final class NativeNtpClockAnchor implements Finalizable {
  NativeNtpClockAnchor() : _owner = _open() {
    if (_owner == nullptr) throw StateError('Cannot create Rust NTP clock');
    _finalizer.attach(this, _owner);
  }

  static Pointer<Void> _open() {
    const exports = [
      'rq_ntp_clock_create',
      'rq_ntp_clock_close',
      'rq_ntp_clock_update',
      'rq_ntp_clock_read',
      'rq_ntp_clock_schedule',
      'rq_ntp_server_plan',
      'rq_ntp_server_label',
      'rq_ntp_packet_request',
      'rq_ntp_packet_offset',
    ];
    for (final symbol in exports) {
      if (!_library.providesSymbol(symbol)) {
        throw StateError(
          'station-core ABI 1 is missing the NTP clock capability ($symbol)',
        );
      }
    }
    return _create();
  }

  static bool get supported => StationCoreLibrary.supported;
  static DynamicLibrary get _library => StationCoreLibrary.library;
  static final _create = _library
      .lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
        'rq_ntp_clock_create',
      );
  static final _finalizer = NativeFinalizer(
    _library.lookup<NativeFunction<Void Function(Pointer<Void>)>>(
      'rq_ntp_clock_close',
    ),
  );
  static final _update = _library
      .lookupFunction<
        Void Function(Pointer<Void>, Uint8, Int64, Int64, Uint8, Uint8),
        void Function(Pointer<Void>, int, int, int, int, int)
      >('rq_ntp_clock_update');
  static final _read = _library
      .lookupFunction<
        Int64 Function(Pointer<Void>, Uint8, Int64),
        int Function(Pointer<Void>, int, int)
      >('rq_ntp_clock_read');
  static final _schedule = _library
      .lookupFunction<
        Int64 Function(Pointer<Void>, Uint8, Int64),
        int Function(Pointer<Void>, int, int)
      >('rq_ntp_clock_schedule');
  static final _serverPlan = _library
      .lookupFunction<
        Uint64 Function(Pointer<Uint16>, Size),
        int Function(Pointer<Uint16>, int)
      >('rq_ntp_server_plan');
  static final _serverLabel = _library
      .lookupFunction<
        Pointer<Utf8> Function(Uint8),
        Pointer<Utf8> Function(int)
      >('rq_ntp_server_label');
  static final _encodePacket = _library
      .lookupFunction<
        Uint8 Function(Int64, Uint8, Pointer<Uint8>, Size),
        int Function(int, int, Pointer<Uint8>, int)
      >('rq_ntp_packet_request');
  static final _decodePacket = _library
      .lookupFunction<
        Uint8 Function(Pointer<Uint8>, Size, Int64, Pointer<Int64>),
        int Function(Pointer<Uint8>, int, int, Pointer<Int64>)
      >('rq_ntp_packet_offset');
  static const _unset = -9223372036854775807 - 1;
  final Pointer<Void> _owner;

  int get offset => _read(_owner, 0, 0);
  DateTime? get sample {
    final stamp = _read(_owner, 1, 0);
    return stamp == _unset
        ? null
        : DateTime.fromMicrosecondsSinceEpoch(
            stamp,
            isUtc: _read(_owner, 2, 0) != 0,
          );
  }

  int state(DateTime now) => _read(_owner, 3, now.microsecondsSinceEpoch);
  int usableOffset(DateTime now) =>
      _read(_owner, 4, now.microsecondsSinceEpoch);
  void restore(int offset, DateTime? at, bool synced) =>
      _set(0, offset, at, synced);
  void accept(int offset, DateTime at) => _set(1, offset, at, true);
  void fail() => _set(2, 0, null, false);

  int? wakeAt(int now) {
    final deadline = _schedule(_owner, 0, now);
    return deadline == _unset ? null : deadline;
  }

  void cancelRetry(int now) => _schedule(_owner, 1, now);
  void scheduleRetry(int now) => _schedule(_owner, 2, now);
  void startPeriodic(int now) => _schedule(_owner, 3, now);
  bool takeWake(int now) => _schedule(_owner, 4, now) != 0;
  bool get hasPeriodic => _schedule(_owner, 5, 0) != 0;
  Iterable<({String server, Duration timeout})> serverAttempts(
    String requested,
  ) sync* {
    final plan = using((arena) {
      final name = arena<Uint16>(requested.isEmpty ? 1 : requested.length);
      name.asTypedList(requested.length).setAll(0, requested.codeUnits);
      return _serverPlan(name, requested.length);
    });
    final timeout = Duration(milliseconds: plan >> 32);
    var ids = plan & 0xffffffff;
    while (ids != 0) {
      final id = ids & 0xf;
      if (id == 1) {
        yield (server: requested, timeout: timeout);
      } else {
        final name = _serverLabel(id);
        if (name == nullptr) throw StateError('Invalid Rust NTP server plan');
        yield (server: name.toDartString(), timeout: timeout);
      }
      ids >>= 4;
    }
  }

  Uint8List encodePacket(int unixMs, int entropy) => using((arena) {
    const packetBytes = 48;
    final output = arena<Uint8>(packetBytes);
    if (_encodePacket(unixMs, entropy, output, packetBytes) == 0) {
      throw StateError('Cannot encode NTP packet');
    }
    return Uint8List.fromList(output.asTypedList(packetBytes));
  });

  int decodePacket(Uint8List bytes, int unixReceivedMs) => using((arena) {
    final input = arena<Uint8>(bytes.isEmpty ? 1 : bytes.length);
    input.asTypedList(bytes.length).setAll(0, bytes);
    final offset = arena<Int64>();
    if (_decodePacket(input, bytes.length, unixReceivedMs, offset) == 0) {
      // Keep the earlier Uint8List bounds error, including its diagnostics.
      return bytes[bytes.length];
    }
    return offset.value;
  });
  void _set(int mode, int offset, DateTime? at, bool synced) => _update(
    _owner,
    mode,
    offset,
    at?.microsecondsSinceEpoch ?? _unset,
    at?.isUtc == true ? 1 : 0,
    synced ? 1 : 0,
  );
}
