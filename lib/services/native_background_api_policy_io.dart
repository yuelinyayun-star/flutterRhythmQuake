import 'dart:convert';
import 'dart:ffi';

import 'sources/native_station_core_library_io.dart';

final _select = StationCoreLibrary.library
    .lookupFunction<
      Uint32 Function(Pointer<Uint32>, Size),
      int Function(Pointer<Uint32>, int)
    >('rq_background_api_select');

int selectNativeBackgroundApis(List<int> rows) {
  final buffer = StationCoreBuffer(rows.length * sizeOf<Uint32>());
  try {
    final input = buffer.pointer.cast<Uint32>();
    input.asTypedList(rows.length).setAll(0, rows);
    return _select(input, rows.length ~/ 3);
  } finally {
    buffer.dispose();
  }
}

bool get nativeBackgroundReloadSupported => StationCoreLibrary.supported;

final _reload = StationCoreLibrary.library
    .lookupFunction<
      Uint32 Function(Pointer<Uint8>, Size),
      int Function(Pointer<Uint8>, int)
    >('rq_background_source_reload_snapshots');

Object? _reloadValue(Object? value) => switch (value) {
  null => null,
  bool v => ['b', v],
  int v => ['i', v],
  double v => ['d', v.toString()],
  String v => ['s', v.codeUnits],
  List v => ['l', v.map(_reloadValue).toList(growable: false)],
  _ => throw StateError('Unsupported background preference value type'),
};

int nativeBackgroundReloadMask(
  Map<String, Object> before,
  Map<String, Object> after,
) {
  final bytes = utf8.encode(
    jsonEncode([
      before.map((k, v) => MapEntry(k, _reloadValue(v))),
      after.map((k, v) => MapEntry(k, _reloadValue(v))),
    ]),
  );
  final buffer = StationCoreBuffer(bytes.length);
  try {
    buffer.pointer.asTypedList(bytes.length).setAll(0, bytes);
    final mask = _reload(buffer.pointer, bytes.length);
    if ((mask & ~127) != 0) {
      throw StateError('Invalid native background reload decision');
    }
    return mask;
  } finally {
    buffer.dispose();
  }
}

final _editionStartPlan = StationCoreLibrary.library
    .lookupFunction<Uint32 Function(Uint32, Uint32), int Function(int, int)>(
      'rq_background_edition_start_plan',
    );

int nativeBackgroundEditionStartPlan(int edition, int enabled) =>
    _editionStartPlan(edition, enabled);

final _backgroundStartStep = StationCoreLibrary.library
    .lookupFunction<
      Uint32 Function(Uint32, Size, Uint32),
      int Function(int, int, int)
    >('rq_background_start_step');
final _backgroundStartDelay = StationCoreLibrary.library
    .lookupFunction<Int64 Function(Int64, Int64), int Function(int, int)>(
      'rq_background_start_delay_ms',
    );
final _backgroundStartAdmit = StationCoreLibrary.library
    .lookupFunction<Uint32 Function(Uint32), int Function(int)>(
      'rq_background_start_admit',
    );

int nativeBackgroundStartStep(int facts, int slot, bool zero) =>
    _backgroundStartStep(facts, slot, zero ? 1 : 0);
int nativeBackgroundStartDelay(int slot, int staggerMs) =>
    _backgroundStartDelay(slot, staggerMs);
bool nativeBackgroundStartAdmit(int facts) => _backgroundStartAdmit(facts) == 1;

typedef _BackgroundClockCallback = Void Function(Uint64);
final _backgroundClockCreate = StationCoreLibrary.library
    .lookupFunction<
      Pointer<Void> Function(Pointer<NativeFunction<_BackgroundClockCallback>>),
      Pointer<Void> Function(Pointer<NativeFunction<_BackgroundClockCallback>>)
    >('rq_background_start_clock_create');
final _backgroundClockSchedule = StationCoreLibrary.library
    .lookupFunction<
      Uint32 Function(Pointer<Void>, Uint64, Int64),
      int Function(Pointer<Void>, int, int)
    >('rq_background_start_clock_schedule');
final _backgroundClockScheduleSourceRetry = StationCoreLibrary.library
    .lookupFunction<
      Uint32 Function(Pointer<Void>, Uint64),
      int Function(Pointer<Void>, int)
    >('rq_background_start_clock_schedule_source_retry');
final _backgroundClockDebounceReload = StationCoreLibrary.library
    .lookupFunction<
      Uint32 Function(Pointer<Void>, Uint64, Uint8, Uint8),
      int Function(Pointer<Void>, int, int, int)
    >('rq_background_start_clock_debounce_reload');
final _backgroundClockCancel = StationCoreLibrary.library
    .lookupFunction<
      Void Function(Pointer<Void>, Uint64),
      void Function(Pointer<Void>, int)
    >('rq_background_start_clock_cancel');
final _backgroundClockClose = StationCoreLibrary.library
    .lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>(
      'rq_background_start_clock_close',
    );

final class NativeBackgroundStartClock {
  NativeBackgroundStartClock(void Function(int) onDue) {
    void handle(int id) {
      if (!_closed) onDue(id);
    }

    _listener = NativeCallable<_BackgroundClockCallback>.listener(handle);
    try {
      _handle = _backgroundClockCreate(_listener.nativeFunction);
      if (_handle == nullptr) {
        throw StateError('Native startup clock creation failed');
      }
    } catch (_) {
      _listener.close();
      rethrow;
    }
  }

  late final NativeCallable<_BackgroundClockCallback> _listener;
  late final Pointer<Void> _handle;
  bool _closed = false;

  void schedule(int id, int delayMs) {
    if (_closed || _backgroundClockSchedule(_handle, id, delayMs) != 1) {
      throw StateError('Native startup clock schedule failed');
    }
  }

  void scheduleSourceRetry(int id) {
    if (_closed || _backgroundClockScheduleSourceRetry(_handle, id) != 1) {
      throw StateError('Native source retry schedule failed');
    }
  }

  bool debounceReload(int id, bool pendingForce, bool requestedForce) {
    if (_closed) throw StateError('Native startup clock is closed');
    return switch (_backgroundClockDebounceReload(
      _handle, id, pendingForce ? 1 : 0, requestedForce ? 1 : 0,
    )) {
      1 => false,
      2 => true,
      _ => throw StateError('Native reload debounce schedule failed'),
    };
  }

  void cancel(int id) {
    if (!_closed) _backgroundClockCancel(_handle, id);
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _backgroundClockClose(_handle);
    _listener.close();
  }
}

final _backgroundStationVisibility = _loadBackgroundStationVisibility();

int Function(int, int, int) _loadBackgroundStationVisibility() {
  const symbol = 'rq_background_station_visibility';
  final library = StationCoreLibrary.library;
  if (!library.providesSymbol(symbol)) {
    throw StateError(
      'Station-core ABI 1 is missing background station visibility ($symbol)',
    );
  }
  return library.lookupFunction<
    Uint64 Function(Uint64, Uint16, Uint8),
    int Function(int, int, int)
  >(symbol);
}

int nativeBackgroundStationVisibility(
  int previousOrder,
  int retained,
  bool visible,
) {
  final plan = _backgroundStationVisibility(
    previousOrder,
    retained,
    visible ? 1 : 0,
  );
  if (plan < 0 || (plan >> 49) != 0) {
    throw StateError('Invalid native background station visibility decision');
  }
  return plan;
}

typedef _ActionOpenC = Pointer<Void> Function(Pointer<NativeFunction<Void Function(Uint64)>>);
final class NativeHostedActionClock {
  NativeHostedActionClock(void Function(int action) onDue) {
    final library=StationCoreLibrary.library;
    for (final name in const ['open','request','take','cancel','close']) {
      final symbol='rq_hosted_action_clock_${name}_v1';
      if(!library.providesSymbol(symbol)) throw StateError('Missing hosted action clock ABI: $symbol');
    }
    final open=library.lookupFunction<_ActionOpenC,Pointer<Void> Function(Pointer<NativeFunction<Void Function(Uint64)>>)>('rq_hosted_action_clock_open_v1');
    _request=library.lookupFunction<Uint32 Function(Pointer<Void>,Uint8),int Function(Pointer<Void>,int)>('rq_hosted_action_clock_request_v1');
    _take=library.lookupFunction<Uint8 Function(Pointer<Void>,Uint64),int Function(Pointer<Void>,int)>('rq_hosted_action_clock_take_v1');
    _cancel=library.lookupFunction<Void Function(Pointer<Void>),void Function(Pointer<Void>)>('rq_hosted_action_clock_cancel_v1');
    _close=library.lookupFunction<Void Function(Pointer<Void>),void Function(Pointer<Void>)>('rq_hosted_action_clock_close_v1');
    _callback=NativeCallable<Void Function(Uint64)>.listener((int token){
      if(_closed)return;
      final action=_take(_handle,token);
      if(action!=0)onDue(action);
    });
    try{
      _handle=open(_callback.nativeFunction);
      if(_handle==nullptr)throw StateError('Could not open hosted action clock');
    }catch(_){_callback.close();rethrow;}
  }
  late final int Function(Pointer<Void>,int) _request,_take;
  late final void Function(Pointer<Void>) _cancel,_close;
  late final Pointer<Void> _handle;
  late final NativeCallable<Void Function(Uint64)> _callback;
  bool _closed=false;
  void retry()=>_submit(1);
  void reload(bool force)=>_submit(force?3:2);
  void _submit(int mode){
    if(_closed || _request(_handle,mode)!=1)throw StateError('Could not post hosted action');
  }
  void cancel(){if(!_closed)_cancel(_handle);}
  void close(){if(_closed)return;_closed=true;_close(_handle);_callback.close();}
}
