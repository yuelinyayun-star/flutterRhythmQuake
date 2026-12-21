import 'dart:async';
import 'dart:isolate';

import 'package:flutter/services.dart';

import '../models/quake_message.dart';
import 'debug/map_drag_trace.dart';
import 'hosted_catalogue_pollers.dart';
import 'hosted_list_bus_stub.dart'
    if (dart.library.ffi) 'hosted_list_bus_io.dart';

typedef HostedSourceList = (String, List<QuakeMessage>);
typedef HostedListDelivery = ({int epoch, HostedSourceList frame});
bool isCurrentHostedList(HostedListDelivery delivery) =>
    delivery.epoch != 0 && delivery.epoch == HostedListBus.activeEpoch;
int get hostedListEpoch => HostedListBus.activeEpoch;
const _codec = StandardMessageCodec();
const _knownLists = {'usgs', 'emsc', 'cwa', 'jma', 'fssn', 'fssnCmt', 'cenc'};
String hostedListTraceTag(String key) =>
    _knownLists.contains(key) ? key : 'other';

Uint8List encodeHostedList(HostedSourceList frame) => Uint8List.sublistView(
  _codec.encodeMessage([
    frame.$1,
    [for (final q in frame.$2) q.toMap()],
  ])!,
);

// StandardMessageCodec map containers are Map<Object?,Object?>. Supply the
// same recursive string-keyed maps JSONMethodCodec previously delivered.
Object? _typed(Object? v) => switch (v) {
  Map m => <String, dynamic>{
    for (final e in m.entries) e.key as String: _typed(e.value),
  },
  List l => [for (final e in l) _typed(e)],
  _ => v,
};
HostedSourceList decodeHostedList(Uint8List bytes) {
  final p = _codec.decodeMessage(ByteData.sublistView(bytes)) as List;
  return (
    p[0] as String,
    [
      for (final raw in p[1] as List)
        QuakeMessage.fromMap(_typed(raw) as Map<String, dynamic>),
    ],
  );
}

class HostedListWriter {
  HostedListWriter() : _testDispatch = null;
  HostedListWriter.withDispatcherForTest(this._testDispatch);
  final Future<void> Function(Object?)? _testDispatch;
  Future<void> _tail = Future.value();
  Future<void>? _adjacentClear, _closed;
  Object? _ownershipError;
  Future<void> _queue(Object? cmd) {
    final entry = _tail.then((_) async {
      if (cmd != 'clear' && cmd != 'close' && _ownershipError != null) {
        throw StateError('source-list ownership unavailable: $_ownershipError');
      }
      try {
        await (_testDispatch ?? _dispatch)(cmd);
        if (cmd == 'clear') _ownershipError = null;
      } catch (e) {
        if (cmd == 'clear') _ownershipError = e;
        rethrow;
      }
    });
    // A failed data packet must not prevent a subsequent clear or shutdown.
    _tail = entry.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return entry;
  }

  late final Future<SendPort> _port = _open();
  Future<SendPort> _open() async {
    final ready = ReceivePort();
    try {
      await Isolate.spawn(
        _writeLoop,
        ready.sendPort,
        debugName: 'rq.sourceList.writer',
      );
      final handshake = await ready.first;
      if (handshake is! SendPort) {
        throw StateError('source-list writer: $handshake');
      }
      return handshake;
    } finally {
      ready.close();
    }
  }

  int _inflight = 0;
  Future<void> _command(Object? cmd) async {
    if (_closed != null) throw StateError('source-list writer closed');
    if (_inflight >= 64) throw StateError('source-list worker queue saturated');
    _adjacentClear = null;
    _inflight++;
    try {
      await _queue(cmd);
    } finally {
      _inflight--;
    }
  }

  Future<void> _dispatch(Object? cmd) async {
    final p = await _port;
    final reply = ReceivePort();
    try {
      MapDragTrace.measure(
        'RQ/sourceList.bus.toWriter',
        () => p.send((cmd, reply.sendPort)),
      );
      final error = await reply.first.timeout(const Duration(seconds: 15));
      if (error != null) throw StateError('source-list write: $error');
    } finally {
      reply.close();
    }
  }

  Future<void> send(String s, List<QuakeMessage> items) =>
      _command((s, List<QuakeMessage>.of(items, growable: false)));
  Future<void> sendEncoded(int epoch, String source, TransferableTypedData data) =>
      _command((epoch, source, data));
  Future<void> startPollers(Set<String> enabled, SendPort events) =>
      _command(('startPollers', enabled, events));
  Future<void> replay() => _command('replay');
  Future<void> clear() {
    if (_closed != null)
      return Future.error(StateError('source-list writer closed'));
    final pending = _adjacentClear;
    if (pending != null) return pending;
    // Consecutive clears coalesce; separated clears have at least one of
    // the at most 64 admitted data/replay entries between them. Neither a
    // clear nor the single terminal close consumes a data slot.
    late final Future<void> control;
    control = _queue('clear').whenComplete(() {
      if (identical(_adjacentClear, control)) _adjacentClear = null;
    });
    return _adjacentClear = control;
  }

  Future<void> close() => _closed ??= _queue('close');
}

void _writeLoop(SendPort parent) {
  late HostedListBus bus;
  try {
    bus = HostedListBus.writer();
  } catch (e, st) {
    parent.send('$e\n$st');
    return;
  }
  final input = ReceivePort();
  final cache = <String, Uint8List>{}, pending = <String, Uint8List>{};
  HostedCataloguePollers? pollers;
  Timer? retry;
  void flush() {
    if (!bus.hasRecentReader) return;
    for (final s in pending.keys.toList()) {
      bus.publish(pending[s]!);
      pending.remove(s);
    }
    retry?.cancel();
    retry = null;
  }

  void schedulePending() {
    retry ??= Timer.periodic(const Duration(milliseconds: 100), (_) => flush());
  }

  void deliverBytes(String key, Uint8List bytes) {
    cache[key] = bytes;
    if (bus.hasRecentReader) {
      flush();
      bus.publish(bytes);
    } else {
      pending[key] = bytes;
      schedulePending();
    }
    MapDragTrace.mark('RQ/sourceList.owner.accepted.${hostedListTraceTag(key)}');
  }
  void deliver(String key, List<QuakeMessage> rows) {
    final bytes = MapDragTrace.measure(
      'RQ/sourceList.bus.encode', () => encodeHostedList((key, rows)));
    deliverBytes(key, bytes);
  }

  parent.send(input.sendPort);
  input.listen((request) async {
    final (cmd, reply) = request as (Object?, SendPort);
    try {
      if (cmd is HostedSourceList) {
        deliver(cmd.$1, cmd.$2);
      } else if (cmd is (int, String, TransferableTypedData)) {
        if (cmd.$1 == bus.currentEpoch) {
          deliverBytes(cmd.$2, cmd.$3.materialize().asUint8List());
        }
      } else if (cmd is (String, Set<String>, SendPort) && cmd.$1 == 'startPollers') {
        if (pollers != null) throw StateError('source-list pollers already started');
        pollers = HostedCataloguePollers(cmd.$3, deliver);
        await pollers!.start(cmd.$2);
      } else if (cmd == 'replay') {
        if (bus.hasRecentReader) {
          for (final e in cache.entries) {
            bus.publish(e.value);
            pending.remove(e.key);
          }
        } else {
          pending.addAll(cache);
          if (pending.isNotEmpty) schedulePending();
        }
      } else if (cmd == 'clear') {
        pollers?.stop();
        pollers = null;
        retry?.cancel();
        retry = null;
        // A configuration clear must invalidate native backlog and deliveries
        // already decoded/dispatched by a preceding reader generation.
        bus.reset();
        cache.clear();
        pending.clear();
      } else if (cmd == 'close') {
        pollers?.stop();
        pollers = null;
        retry?.cancel();
        bus.close();
        input.close();
      } else {
        throw ArgumentError.value(cmd);
      }
      reply.send(null);
    } catch (e, st) {
      reply.send('$e\n$st');
    }
  });
}

Stream<HostedListDelivery> readHostedListDeliveries({
  void Function()? onReady,
}) {
  final out = ReceivePort(), errors = ReceivePort(), exits = ReceivePort();
  late StreamController<HostedListDelivery> controller;
  SendPort? stop;
  var cancelled = false;
  Future<void> start() async {
    out.listen((event) {
      if (event is SendPort) {
        stop = event;
        if (cancelled) {
          event.send(null);
        } else {
          onReady?.call();
        }
      } else if (event is HostedListDelivery && !cancelled) {
        controller.add(event);
      } else if (!cancelled) {
        controller.addError(StateError('bad source-list event: $event'));
      }
    });
    errors.listen((e) {
      if (!cancelled) controller.addError(StateError('source-list reader: $e'));
    });
    exits.listen((_) {
      out.close();
      errors.close();
      exits.close();
      if (!cancelled) {
        controller.addError(StateError('source-list reader exited'));
        controller.close();
      }
    });
    try {
      await Isolate.spawn(
        _reader,
        out.sendPort,
        debugName: 'rq.sourceList.reader',
        onError: errors.sendPort,
        onExit: exits.sendPort,
      );
    } catch (e, st) {
      if (!cancelled) {
        controller.addError(e, st);
        controller.close();
      }
      out.close();
      errors.close();
      exits.close();
    }
  }

  controller = StreamController(
    onListen: () => unawaited(start()),
    onCancel: () {
      cancelled = true;
      stop?.send(null);
    },
  );
  return controller.stream;
}

void _reader(SendPort out) {
  final bus = HostedListBus.reader();
  final commands = ReceivePort();
  void drain() {
    for (var i = 0; i < 16; i++) {
      final b = bus.next();
      if (b == null) return;
      final frame = MapDragTrace.measure(
        'RQ/sourceList.bus.decode',
        () => decodeHostedList(b),
      );
      if (bus.lastEpoch == bus.currentEpoch) {
        MapDragTrace.measure(
          'RQ/sourceList.bus.toForeground',
          () => out.send((epoch: bus.lastEpoch, frame: frame)),
        );
      }
    }
  }

  drain();
  final timer = Timer.periodic(
    const Duration(milliseconds: 16),
    (_) => drain(),
  );
  out.send(commands.sendPort);
  commands.listen((_) {
    timer.cancel();
    bus.close();
    commands.close();
  });
}

// Reattach only a bounded number of times after an explicitly reported
// worker exit. A later UI attach/initial-state request can open a fresh budget.
class HostedListReceiver {
  HostedListReceiver({
    required this.open,
    required this.onData,
    required this.onFault,
    required this.onReconnect,
    this.backoff = const Duration(milliseconds: 100),
    this.maxRetries = 3,
  });
  final Stream<HostedListDelivery> Function(void Function() onReady) open;
  final void Function(HostedListDelivery) onData;
  final void Function(Object, StackTrace) onFault;
  final void Function() onReconnect;
  final Duration backoff;
  final int maxRetries;
  StreamSubscription<HostedListDelivery>? _subscription;
  Timer? _retry;
  bool _disposed = false, _everOpened = false, _wanted = false;
  int _attempt = 0, _generation = 0;
  Future<void>? _detaching;

  void attach() {
    if (_disposed) return;
    _wanted = true;
    if (_subscription != null || _retry != null || _detaching != null) return;
    _attempt = 0;
    _open();
  }

  void _open() {
    if (_disposed || !_wanted) return;
    final generation = _generation;
    bool live() => !_disposed && _wanted && generation == _generation;
    final reconnect = _everOpened;
    _everOpened = true;
    var faulted = false;
    void ended() {
      if (!live()) return;
      _subscription = null;
      if (!faulted) {
        onFault(StateError('source-list reader ended'), StackTrace.current);
      }
      if (_attempt >= maxRetries) return;
      final delay = backoff * (1 << _attempt++);
      _retry = Timer(delay, () {
        if (!live()) return;
        _retry = null;
        _open();
      });
    }

    try {
      _subscription = open(() {
        if (reconnect && live()) onReconnect();
      }).listen((frame) {
        if (live()) onData(frame);
      }, onError: (Object e, StackTrace st) {
        if (!live()) return;
        faulted = true;
        onFault(e, st);
      }, onDone: ended);
    } catch (e, st) {
      if (!live()) return;
      faulted = true;
      onFault(e, st);
      ended();
    }
  }

  Future<void> detach() async {
    _wanted = false;
    _generation++;
    _retry?.cancel();
    _retry = null;
    if (_detaching != null) return _detaching!;
    final subscription = _subscription;
    _subscription = null;
    if (subscription == null) return;
    final cancellation = _detaching = subscription.cancel();
    try {
      await cancellation;
    } finally {
      _detaching = null;
      if (_wanted && !_disposed) {
        _attempt = 0;
        _open();
      }
    }
  }

  Future<void> dispose() async {
    _disposed = true;
    await detach();
  }
}
