import 'dart:convert';
import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'native_station_core_library_io.dart';
import 'wolfx_policy_portable.dart' as portable;

export 'wolfx_policy_portable.dart'
    show
        DetailAction,
        DetailHistory,
        WolfxCatalogue,
        WolfxConnection,
        WolfxSubscriptions;

final _fresh = StationCoreLibrary.library
    .lookupFunction<Bool Function(Int64), bool Function(int)>(
      'rq_wolfx_detail_fresh',
    );
final _currentLpgm = StationCoreLibrary.library
    .lookupFunction<
      Bool Function(Int64, Bool, Int64),
      bool Function(int, bool, int)
    >('rq_wolfx_detail_lpgm_current');

bool detailFresh(int ageUs) =>
    StationCoreLibrary.supported ? _fresh(ageUs) : portable.detailFresh(ageUs);

bool detailLpgmCurrent(int ageUs, bool canceled, int maxLg) =>
    StationCoreLibrary.supported
    ? _currentLpgm(ageUs, canceled, maxLg)
    : portable.detailLpgmCurrent(ageUs, canceled, maxLg);

portable.DetailHistory openDetailHistory() => StationCoreLibrary.supported
    ? _NativeDetailHistory()
    : portable.openDetailHistory();

final class _NativeDetailHistory
    implements portable.DetailHistory, Finalizable {
  static final _library = StationCoreLibrary.library;
  static final _open = _library
      .lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
        'rq_wolfx_detail_open',
      );
  static final _release = _library.lookup<NativeFinalizerFunction>(
    'rq_wolfx_detail_close',
  );
  static final _close = _release.asFunction<void Function(Pointer<Void>)>();
  static final _finalizer = NativeFinalizer(_release);
  static final _history = _library
      .lookupFunction<
        Int32 Function(
          Pointer<Void>,
          Pointer<Uint16>,
          Size,
          Uint32,
          Bool,
          Bool,
          Bool,
        ),
        int Function(Pointer<Void>, Pointer<Uint16>, int, int, bool, bool, bool)
      >('rq_wolfx_detail_history');
  late Pointer<Void> _handle;
  StationCoreBuffer _key = StationCoreBuffer(256);

  _NativeDetailHistory() {
    for (final name in const [
      'rq_wolfx_detail_open',
      'rq_wolfx_detail_close',
      'rq_wolfx_detail_history',
      'rq_wolfx_detail_fresh',
      'rq_wolfx_detail_lpgm_current',
    ]) {
      if (!_library.providesSymbol(name)) {
        throw StateError('Station-core is missing $name');
      }
    }
    _handle = _open();
    if (_handle == nullptr) {
      throw StateError('Cannot open Wolfx detail history');
    }
    _finalizer.attach(this, _handle, detach: this);
  }

  int _call(
    (String, String) key,
    int operation, {
    bool live = false,
    bool previous = false,
    bool lpgm = false,
  }) {
    if (_handle == nullptr) throw StateError('Closed Wolfx detail history');
    final (event, report) = key;
    final split = 2 + event.length;
    final size = split + report.length;
    if (_key.length < size * 2) {
      final larger = StationCoreBuffer(size * 2);
      _key.dispose();
      _key = larger;
    }
    final pointer = _key.pointer.cast<Uint16>();
    final units = pointer.asTypedList(size);
    units[0] = event.length & 0xffff;
    units[1] = event.length >> 16;
    units.setRange(2, split, event.codeUnits);
    units.setRange(split, size, report.codeUnits);
    final result = _history(
      _handle,
      pointer,
      size,
      operation,
      live,
      previous,
      lpgm,
    );
    if (result < 0) throw StateError('Invalid Wolfx detail history key');
    return result;
  }

  @override
  portable.DetailAction action(
    (String, String) key, {
    required bool live,
    required bool previous,
    required bool lpgm,
  }) =>
      portable.DetailAction.values[_call(
        key,
        0,
        live: live,
        previous: previous,
        lpgm: lpgm,
      )];

  @override
  bool add((String, String) key) => _call(key, 1) == 1;

  @override
  void finish() {
    if (_history(_handle, nullptr, 0, 2, false, false, false) != 0) {
      throw StateError('Cannot finish Wolfx detail history');
    }
  }

  @override
  void close() {
    if (_handle == nullptr) return;
    _finalizer.detach(this);
    _close(_handle);
    _handle = nullptr;
    _key.dispose();
  }
}

portable.WolfxCatalogue? openCatalogue() =>
    StationCoreLibrary.supported ? _NativeCatalogue() : null;

final class _NativeCatalogue implements portable.WolfxCatalogue {
  static final _library = StationCoreLibrary.library;
  static final _jma = _library
      .lookupFunction<
        IntPtr Function(Pointer<Uint16>, Size, Size),
        int Function(Pointer<Uint16>, int, int)
      >('rq_wolfx_jma_list_row');
  static final _cenc = _library
      .lookupFunction<
        Int32 Function(Pointer<Uint16>, Size),
        int Function(Pointer<Uint16>, int)
      >('rq_wolfx_cenc_list_review');
  static final _cencId = _library
      .lookupFunction<
        IntPtr Function(Pointer<Uint16>, Size, Size, Double, Double),
        int Function(Pointer<Uint16>, int, int, double, double)
      >('rq_wolfx_cenc_list_id');

  // One scratch allocation per list in the common case. The original map
  // and its strings remain owned by the caller.
  StationCoreBuffer _buffer = StationCoreBuffer(256);

  Pointer<Uint16> _reserve(int size) {
    if (_buffer.length < size * 2) {
      final larger = StationCoreBuffer(size * 2);
      _buffer.dispose();
      _buffer = larger;
    }
    return _buffer.pointer.cast<Uint16>();
  }

  Pointer<Uint16> _write(String first, [String second = '']) {
    final size = first.length + second.length;
    final ptr = _reserve(size);
    final units = ptr.asTypedList(size);
    units.setRange(0, first.length, first.codeUnits);
    if (second.isNotEmpty) {
      units.setRange(first.length, size, second.codeUnits);
    }
    return ptr;
  }

  @override
  String? shindo(String? raw, String location) {
    final text = raw ?? '';
    final ptr = _write(text, location);
    final size = _jma(ptr, text.length + location.length, text.length);
    if (size < 0 || size > text.length) {
      throw StateError('Invalid Wolfx JMA list result');
    }
    return size == 0 ? null : String.fromCharCodes(ptr.asTypedList(size));
  }

  @override
  portable.WolfxReview review(String raw) {
    return switch (_cenc(_write(raw), raw.length)) {
      0 => (type: raw, label: '自动测定'),
      1 => (type: 'reviewed', label: '正式测定'),
      2 => (type: 'automatic', label: '自动测定'),
      _ => throw StateError('Invalid Wolfx CENC review result'),
    };
  }

  @override
  String cencEventId(
    Map<String, dynamic> entry,
    DateTime? originTime,
    double latitude,
    double longitude,
  ) {
    // Keep null and empty aliases distinct. Rust selects the fields, using
    // the same parsed source clock and coordinates as the list DTO.
    final fields = [
      entry['eventId']?.toString(),
      entry['EventID']?.toString(),
      originTime?.toIso8601String(),
      entry['originTime']?.toString(),
      entry['shockTime']?.toString(),
      entry['time']?.toString(),
      entry['location']?.toString(),
      entry['placeName']?.toString(),
      entry['magnitude']?.toString(),
      entry['Magnitude']?.toString(),
      entry['md5']?.toString(),
      entry['ID']?.toString(),
    ];
    var size = fields.length * 2;
    for (final field in fields) {
      size += field?.length ?? 0;
    }
    // Space for two formatted doubles, prefix and separators.
    final ptr = _reserve(size + 64);
    final units = ptr.asTypedList(size);
    var offset = 0;
    for (final field in fields) {
      final length = field?.length ?? 0xffffffff;
      units[offset++] = length & 0xffff;
      units[offset++] = length >> 16;
      if (field != null) {
        units.setRange(offset, offset + length, field.codeUnits);
        offset += length;
      }
    }
    final capacity = _buffer.length ~/ 2;
    final written = _cencId(ptr, size, capacity, latitude, longitude);
    if (written < 0 || written > capacity) {
      throw StateError('Invalid Wolfx CENC event ID result');
    }
    return String.fromCharCodes(ptr.asTypedList(written));
  }

  @override
  void close() => _buffer.dispose();
}

final class _RetryPlan extends Struct {
  @Uint64()
  external int failures;
  @Uint32()
  external int endpoint;
  @Uint32()
  external int delaySeconds;
}

final class _ConnectionState extends Struct {
  @Uint64()
  external int generation;
  external _RetryPlan retry;
  @Uint32()
  external int stopped;
  @Uint32()
  external int failed;
}

enum _Action {
  start,
  stop,
  claimFailure,
  handshakeFailed,
  disconnected,
  recovered,
}

portable.WolfxConnection openConnection() => StationCoreLibrary.supported
    ? _NativeConnection()
    : portable.openConnection();

typedef _Check = Bool Function(_ConnectionState, Uint64);
typedef _CheckDart = bool Function(_ConnectionState, int);

final class _NativeConnection implements portable.WolfxConnection {
  static final _library = StationCoreLibrary.library;
  static final _transition = _library
      .lookupFunction<
        _ConnectionState Function(_ConnectionState, Uint32),
        _ConnectionState Function(_ConnectionState, int)
      >('rq_wolfx_transition');
  static final _current = _library.lookupFunction<_Check, _CheckDart>(
    'rq_wolfx_current',
  );
  static final _canFail = _library.lookupFunction<_Check, _CheckDart>(
    'rq_wolfx_can_fail',
  );
  _ConnectionState _state = Struct.create<_ConnectionState>();

  void _apply(_Action action) {
    _state = _transition(_state, action.index);
    if (_state.stopped > 1) throw StateError('Invalid Wolfx lifecycle action');
  }

  @override
  int get endpoint => _state.retry.endpoint;
  @override
  int get failures => _state.retry.failures;
  @override
  int start() {
    _apply(_Action.start);
    return _state.generation;
  }

  @override
  void stop() => _apply(_Action.stop);
  @override
  bool current(int serial) => _current(_state, serial);
  @override
  bool canFail(int serial) => _canFail(_state, serial);
  @override
  void claimFailure() => _apply(_Action.claimFailure);
  @override
  int retry({required bool handshakeFailed}) {
    _apply(handshakeFailed ? _Action.handshakeFailed : _Action.disconnected);
    return _state.retry.delaySeconds;
  }

  @override
  void recovered() => _apply(_Action.recovered);
}

final portable.WolfxSubscriptions subscriptions = _loadSubscriptions();

portable.WolfxSubscriptions _loadSubscriptions() {
  if (!StationCoreLibrary.supported) return portable.subscriptions;
  final library = StationCoreLibrary.library;
  for (final symbol in const [
    'rq_wolfx_retry_plan',
    'rq_wolfx_subscription_plan',
    'rq_wolfx_transition',
    'rq_wolfx_current',
    'rq_wolfx_can_fail',
    'rq_wolfx_envelope_kind',
    'rq_wolfx_jma_list_row',
    'rq_wolfx_cenc_list_review',
  ]) {
    if (!library.providesSymbol(symbol)) {
      throw StateError('Station-core is missing $symbol');
    }
  }
  // The Rust library owns this immutable string. Decode once per isolate.
  final load = library
      .lookupFunction<Pointer<Utf8> Function(), Pointer<Utf8> Function()>(
        'rq_wolfx_subscription_plan',
      );
  final plan = jsonDecode(load().toDartString()) as Map<String, dynamic>;
  return (
    messages: List<String>.unmodifiable(plan['messages'] as List),
    interval: Duration(microseconds: plan['intervalUs'] as int),
    cycle: Duration(microseconds: plan['cycleUs'] as int),
  );
}
