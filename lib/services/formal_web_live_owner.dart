import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import '../models/unified_quake_data.dart';
import 'rust_unified_event_wire.dart';

@JS()
extension type _FormalLiveFactory(JSObject _) implements JSObject {
  external _FormalLivePort open();
}

@JS()
extension type _FormalLivePort(JSObject _) implements JSObject {
  external JSString dispatch(JSString command);
  external JSBoolean settle();
  external JSString? pulse(JSNumber clock);
  external void close();
}

enum FormalLiveAction {
  list,
  notify,
  accepted,
  discard,
  effects,
  history,
  historyOrder,
  startupHistory,
  removed,
  replay,
  replayCleared,
  stopReplay,
  persist,
  persistSeen,
  persistNoUpdate,
  persistBodies,
}

typedef FormalLiveActionSink = void Function(
  FormalLiveAction name,
  List<Object?> args,
  Map<int, UnifiedQuakeData> pool,
  int nowUs,
);
typedef FormalLiveRender = void Function(
  List<UnifiedQuakeData> active,
  Map<String, dynamic> batch,
  Map<int, UnifiedQuakeData> pool,
);

/// Isolated candidate. The caller is responsible for the existing source/EEW
/// authorization gate and a complete host-action implementation. No real
/// process-wide audio, persistence, transport, or live sources are attached.
final class FormalWebLiveOwner {
  FormalWebLiveOwner._(
    this._port,
    this._render,
    this._action,
    this._problem,
    this._clock,
  );
  factory FormalWebLiveOwner.open({
    required FormalLiveRender render,
    required FormalLiveActionSink action,
    required void Function(Object, StackTrace) problem,
    int Function()? clockUs,
  }) {
    final global = globalContext.getProperty<JSObject?>(
      '__rqFormalLiveCandidate'.toJS,
    );
    if (global == null)
      throw StateError('Formal Web live candidate Wasm bridge unavailable');
    final watch = Stopwatch()..start();
    return FormalWebLiveOwner._(
      _FormalLiveFactory(global).open(),
      render,
      action,
      problem,
      clockUs ?? (() => watch.elapsedMicroseconds),
    );
  }

  final _FormalLivePort _port;
  final FormalLiveRender _render;
  final FormalLiveActionSink _action;
  final void Function(Object, StackTrace) _problem;
  final int Function() _clock;
  final _pool = <int, UnifiedQuakeData>{};
  bool _closed = false, _restored = false;
  final _pending = <int>{};
  List<UnifiedQuakeData> _lastActive = const [];
  Timer? _wake;
  int _nextToken = 0;

  Map<String, dynamic> _encode(UnifiedQuakeData report) {
    final n = ++_nextToken;
    _pool[n] = report;
    _pending.add(n);
    // The canonical codec includes only established admission scalars under
    // sourcePayload (not the raw report). Retain them for Jian identity,
    // explicit CEA warning suppressors, and KMA same-report chronology.
    // Keep KMA original detail bodies on the host (not needed for admission).
    final wire = encodeUnifiedEvent(report, n)
      ..remove(r'$kmaOriginalDetailBase64');
    final sourceScalars = wire['sourcePayload'];
    if (sourceScalars is Map<String, dynamic>) {
      sourceScalars.removeWhere(
        (_, value) => value != null && value is! num &&
            value is! bool && value is! String,
      );
    }
    return wire;
  }

  void restore({
    required List<List<UnifiedQuakeData>> history,
    required int restoredCount,
    required List<int> firstArrivedUs,
    required List<String> eventIds,
    required Map<String, Object?> context,
    Map<String, List<String>> rows = const {},
  }) {
    if (_closed || _restored)
      throw StateError('Formal live candidate cannot restore twice');
    if (restoredCount < 0 || restoredCount > history.length ||
        history.length != firstArrivedUs.length ||
        history.length != eventIds.length ||
        history.any((g) => g.isEmpty)) {
      throw ArgumentError('Invalid formal live history groups');
    }
    final wire = [
      for (final g in history) [for (final event in g) _encode(event)],
    ];
    // Slice transport bytes, not business rows. Rust receives the original
    // full startup command once, so group indices and stable duplicate order
    // survive even when a UTF-8 character or one group crosses packets.
    final bytes = utf8.encode(jsonEncode({
      'op': 'startupHistory',
      'groups': wire,
      'eventIds': eventIds,
      'restoredCount': restoredCount,
      'firstArrivedUs': firstArrivedUs,
      'context': context,
    }));
    _enqueue('startupHistoryBegin', {'bytes': bytes.length});
    const chunkBytes = 512 * 1024;
    for (var offset = 0; !_closed && offset < bytes.length;
        offset += chunkBytes) {
      final remaining = bytes.length - offset;
      final end = offset + (remaining > chunkBytes ? chunkBytes : remaining);
      _enqueue('startupHistoryAppend', {
        'offset': offset,
        'bytesBase64': base64Encode(bytes.sublist(offset, end)),
      });
    }
    if (_closed) return;
    _enqueue('startupHistoryFinalize', const {}, tokens: [
      for (final g in wire)
        for (final row in g) row[r'$token'] as int,
    ]);
    if (_closed) return;
    _enqueue('importRows', {'rows': rows, 'context': context});
    if (_closed) return;
    _enqueue('ready', {'context': context});
    if (!_closed) _restored = true;
  }

  /// Accept only an already authorized public event; admission ordering and
  /// expiry are handled inside the Rust Engine, not here.
  void submitAuthorized(
    UnifiedQuakeData report,
    Map<String, Object?> context, {
    bool alreadyAccepted = false,
    bool suppressEffects = false,
    bool directLpgm = false,
  }) {
    _checkReady();
    _enqueue(
      report.isJmaLpgm ? 'webLpgmInput' : 'admit',
      {
        'event': _encode(report),
        'context': context,
        'alreadyAccepted': alreadyAccepted,
        'suppressEffects': suppressEffects,
        'direct': directLpgm,
      },
      tokens: [_nextToken],
    );
  }

  void dismiss(String key, Map<String, Object?> context) {
    _checkReady();
    _enqueue('dismiss', {'key': key, 'context': context});
  }

  void clearLpgm(String eventId, Map<String, Object?> context) {
    _checkReady();
    _enqueue('clearJmaLpgm', {'eventId': eventId, 'context': context});
  }

  void speechState(bool busy, Map<String, Object?> context) {
    _checkReady();
    _enqueue('jmaLpgmSpeech', {'busy': busy, 'context': context});
  }

  void replaceProduct(
    String source,
    UnifiedQuakeData? event,
    Map<String, Object?> context, {
    required int requestId,
  }) {
    _checkReady();
    _enqueue('replaceProductSlot', {
      'requestId': requestId,
      'source': source,
      'event': event == null ? null : _encode(event),
      'context': context,
    }, tokens: event == null ? const [] : [_nextToken]);
  }

  void presentReplay(UnifiedQuakeData event, Map<String, Object?> context) {
    _checkReady();
    _enqueue(
      'replay',
      {'event': _encode(event), 'context': context},
      tokens: [_nextToken],
    );
  }

  bool get isReady => _restored && !_closed;

  void expireReplay(UnifiedQuakeData event, Map<String, Object?> context) {
    _checkReady();
    _enqueue(
      'expireReplay',
      {'event': _encode(event), 'context': context},
      tokens: [_nextToken],
    );
  }

  void clearReplay(String session, Map<String, Object?> context) {
    _checkReady();
    _enqueue('clearReplay', {'session': session, 'context': context});
  }

  Map<String, dynamic> exportState() {
    _checkReady();
    return _dispatch({
          'kind': 'formalQuery',
          'command': {'op': 'export'},
        })['result']
        as Map<String, dynamic>;
  }

  void pulse() {
    _checkReady();
    _offer({'kind': 'pulse'}, const []);
  }

  void _checkReady() {
    if (_closed || !_restored)
      throw StateError('Formal live candidate not ready');
  }

  void _enqueue(
    String op,
    Map<String, Object?> input, {
    List<int> tokens = const [],
  }) {
    _offer({'kind': 'command','command': {'op': op, ...input}}, tokens);
  }

  Map<String, dynamic> _dispatch(Map<String, Object?> payload) =>
      jsonDecode(_port.dispatch(jsonEncode(payload).toJS).toDart)
          as Map<String, dynamic>;

  void _offer(Map<String,Object?> item, List<int> tokens) {
    if (_closed) return;
    try {
      final clock = _clock();
      final fast = item['kind'] == 'pulse' ? _port.pulse(clock.toJS) : null;
      var reply = fast != null
          ? jsonDecode(fast.toDart) as Map<String, dynamic>
          : _dispatch({'kind':'formalOffer','item':item,'tokens':tokens,'clockUs':clock});
      if (reply['state'] == 'rejected') {
        _pending.removeAll(tokens);
        for (final token in tokens) { _pool.remove(token); }
        // Do not tear down an already-accepted backlog because another delivery
        // was refused. Signal this submitter; no retry, silent loss or Dart queue.
        _problem(StateError(reply['reason'] as String), StackTrace.current);
        return;
      }
      while (!_closed && (reply['state']=='deliver' || (reply['state']==null && reply['batches'] is List))) {
        if (reply['hostTokens'] case final List ack) { _pending.removeAll(ack.cast<int>()); }
        for (final raw in (reply['batches'] as List).cast<Map<String,dynamic>>()) {
          _bind(raw);
          if (_closed) return;
        }
        _arm(reply['nextDeadlineUs'] as int?);
        if (_port.settle().toDart) break;
        reply = _dispatch({'kind':'formalNext','clockUs':_clock()});
      }
    } on Object catch (error,stack) {
      close();
      _problem(error,stack);
    }
  }

  void _arm(int? deadline) {
    _wake?.cancel();
    _wake = null;
    if (deadline == null || _closed) return;
    final wait = deadline - _clock();
    _wake = Timer(Duration(microseconds: wait < 0 ? 0 : wait), () {
      _wake = null;
      if (!_closed && _restored) pulse();
    });
  }

  void _bind(Map<String, dynamic> batch) {
    if (batch['views'] case final List views) {
      final transaction = Map<int, UnifiedQuakeData>.of(_pool);
      for (final row in views.cast<Map>()) {
        transaction[row['id'] as int] = decodeUnifiedEventView(
          row,
          transaction,
        );
      }
      final snapshot = Map<int, UnifiedQuakeData>.unmodifiable(transaction);
      final rows = (batch['jmaLpgmDisplay'] as Map)['active'] as List;
      final active = List<UnifiedQuakeData>.unmodifiable([
        for (final ref in rows) snapshot[ref]!,
      ]);
      final acts = [
        for (final raw in (batch['actions'] as List).cast<List>())
          (
            FormalLiveAction.values.byName(raw.first as String),
            List<Object?>.unmodifiable(raw.skip(1)),
          ),
      ];
      final keep = (batch['retained'] as List).cast<int>().toSet();
      final now = batch['nowUs'] as int;
      _lastActive = active;
      _render(active, Map.unmodifiable(batch), snapshot);
      if (_closed) return;
      for (final (name, args) in acts) {
        _action(name, args, snapshot, now);
        if (_closed) return;
      }
      // Retiring views cannot remove inputs queued reentrantly by a host
      // observer while interpreting the preceding batch.
      _pool.removeWhere(
        (id, _) =>
            transaction.containsKey(id) &&
            !keep.contains(id) &&
            !_pending.contains(id),
      );
      _pool.addEntries(transaction.entries.where((e) => keep.contains(e.key)));
    } else {
      _render(_lastActive, Map.unmodifiable(batch), Map.unmodifiable(_pool));
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _wake?.cancel();
    _wake = null;
    _pool.clear();
    _pending.clear();
    _lastActive = const [];
    try {
      _port.close();
    } on Object catch (error, stack) {
      _problem(error, stack);
    }
  }
}
