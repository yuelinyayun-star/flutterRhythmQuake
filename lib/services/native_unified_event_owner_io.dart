import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'package:ffi/ffi.dart';
import 'package:clock/clock.dart' as test_clock;
import '../models/native_wave_frame.dart';
import '../models/source_payload.dart';
import '../models/unified_quake_data.dart';
import '../models/quake_message.dart';
import 'rust_unified_event_wire.dart';
import 'sources/native_station_core_library_io.dart';

/// Immutable display handles and a codec only. The native session owns event
/// admission, identity, revisions, dismissal, expiry and history ordering.
final class NativeUnifiedEventOwner implements Finalizable {
  NativeUnifiedEventOwner({
    required this.onBatch,
    this.onCatalog,
    this.onWaves,
    bool? manualClock,
  }) : _manual = manualClock ?? Platform.environment['FLUTTER_TEST'] == 'true' {
    _api.requireWithdrawalV2();
    final weak = WeakReference(this);
    _port = RawReceivePort((_) => weak.target?._drain());
    _owner = _api.create(
      _port.sendPort.nativePort,
      NativeApi.postCObject.cast(),
      _manual ? 1 : 0,
    );
    if (_owner == nullptr) {
      _port.close();
      throw StateError('Native unified event allocation failed');
    }
    _finalizer.attach(this, _owner, detach: this);
    _portFinalizer.attach(this, _port, detach: this);
    _liveOwners.removeWhere((w) => w.target == null || w.target!._disposed);
    _liveOwners.add(weak);
  }
  static bool get supported => StationCoreLibrary.supported;
  static final _api = _Bindings();
  static final _finalizer = NativeFinalizer(_api.destroyPointer);
  static final _portFinalizer = Finalizer<RawReceivePort>(
    (port) => port.close(),
  );
  static Map<String, int> get diagnostics => {
    'sessions': _api.sessions(),
    'workers': _api.workers(),
  };
  static final _liveOwners = <WeakReference<NativeUnifiedEventOwner>>[];
  static List<Map<String, dynamic>> get runtimeDiagnostics => [
    for (final weak in _liveOwners)
      if (weak.target case final owner? when !owner._disposed)
        if (owner.queryRaw({'op': 'runtimeStats'}) case final Map native)
        {
          'retainedViews': owner._pool.length,
          'pendingViews': owner._pending.length,
          'catalogViews': owner._catalogPool.length,
          'coalescedCatalogSnapshots': owner._catalogElisions,
          'waitingForCapacity': owner._capacitySignal != null,
          ...owner._withdrawalStats(native),
          'catalogRecoveryAttempts': owner._catalogRecoveryAttempts,
          'catalogRecoveryFailed': owner._catalogRecoveryFailed,
          'pendingCatalogRevisions': owner._catalogPending.length,
          'pendingBucketRequests': owner._bucketRequests.length,
          'native': native,
        },
  ];
  Map<String, dynamic> _withdrawalStats(Map native) => {
    for (final key in const ['heldCancellations', 'heldCancellationBytes', 'recoveredCancellations', 'rejectedCancellations', 'silencedCancellations']) key: native[key],
  };
  final void Function(Map<String, dynamic>, Map<int, UnifiedQuakeData>) onBatch;
  final void Function(List<QuakeMessage>)? onCatalog;
  final void Function(NativeWaveSnapshot, Map<int, UnifiedQuakeData>)? onWaves;
  final _catalogIds = Expando<int>();
  final _catalogDescriptors = Expando<Map<String, dynamic>>();
  final _catalogPool = <int, QuakeMessage>{};
  final _catalogKnown = <int>{}; // Host retention: acknowledged plus in flight.
  Set<int> _lastSubmittedCatalogIds = const {};
  bool _catalogRecoveryArmed = false, _catalogRetrying = false;
  bool _catalogNeedsRefresh = false;
  int _catalogRecoveryAttempts = 0, _catalogRecoveryFailed = 0;
  final _catalogPending = <int, Set<int>>{};
  int _catalogSerial = 0, _catalogRevision = 0;
  // Exact wire identity, never a reference to the caller's mutable lists.
  String? _pendingCatalogShape;
  int _catalogElisions = 0;
  int get lastSubmittedCatalogRevision => _catalogRevision;
  int get coalescedCatalogSnapshots => _catalogElisions;
  Completer<bool>? _capacitySignal;
  /// Shared, bounded signal after a code 3 refusal: true when capacity was
  /// observed, false on disposal. Refresh from authoritative state rather
  /// than blindly resending an old update after a newer cancellation.
  Future<bool>? get capacityRecovery => _capacitySignal?.future;
  final bool _manual;
  bool get usesWorker => !_manual;
  int _bucketRequestSerial = 0;
  final _bucketRequests = <int, Completer<Map<String, dynamic>>>{};
  final _testStartedAt = test_clock.clock.now();
  final _ids = Expando<int>(), _keys = Expando<String>();
  final _messageFields = Expando<Map<String, dynamic>>();
  final _displayRetained = <int>{};
  // Object-retention handles only; slots, ordering and visibility belong to Rust.
  Set<int> _productPins = const {};
  int _productRevision = 0;
  final _pool = <int, UnifiedQuakeData>{};
  int get retainedViewCount => _pool.length;
  bool retainsView(UnifiedQuakeData event) => _pool.containsValue(event);
  // A view may be referenced by several commands before the first batch arrives.
  final _pending = <int, int>{};
  final _descriptors = Expando<Map<String, dynamic>>();
  late final RawReceivePort _port;
  Pointer<Void> _owner = nullptr;
  int _serial = 0, _clock = 0;
  bool _disposed = false, _draining = false;
  Timer? _testDeadline;

  Map<String, dynamic> describe(UnifiedQuakeData e) {
    final token = _ids[e] ??= ++_serial;
    _pool[token] = e;
    return _descriptors[e] ??= encodeUnifiedEvent(e, token);
  }

  void admit(
    UnifiedQuakeData event,
    Map<String, dynamic> context, {
    bool alreadyAccepted = false,
    bool suppressEffects = false,
  }) {
    _send({
      'op': 'admit',
      'event': describe(event),
      'context': context,
      'alreadyAccepted': alreadyAccepted,
      'suppressEffects': suppressEffects,
    }, fromAdmit: true);
  }

  _ReplayTransfer? _replayTransfer;

  /// One in-flight transport piece; Rust still receives the ordinary replay
  /// command atomically. Report handles stay pinned until native consumes it.
  Future<void> sendStagedReplay(
    Map<String, dynamic> command, {
    Map<String, dynamic> Function()? context,
  }) async {
    final request = command['request'] as int;
    if (_disposed || _replayTransfer != null) {
      throw StateError('Rust 回放准备正在进行或已关闭');
    }
    final transfer = _ReplayTransfer(request, [
      for (final row in command['loadedReports'] as List)
        row['\$token'] as int,
      for (final group in command['linkedGroups'] as List)
        for (final row in group['reports'] as List) row['\$token'] as int,
    ]);
    _replayTransfer = transfer;
    for (final token in transfer.tokens) {
      _pending[token] = (_pending[token] ?? 0) + 1;
    }
    Future<void> exchange(String intent, Object expected,
        [Map<String, Object> payload = const {}]) async {
      if (!identical(_replayTransfer, transfer)) {
        throw StateError('Rust 回放准备已停止');
      }
      final done = Completer<void>();
      transfer.waiter = done;
      transfer.expected = expected;
      send({'op':'savedReplay','intent':intent,'request':request,...payload});
      if (intent == 'stageCommit') transfer.commitSent = true;
      if (intent == 'stageCommit') {
        // Once the supported transport has acknowledged the pieces, do not
        // add a new size-dependent commit deadline. Stop can still cancel it.
        await done.future;
      } else {
        await done.future.timeout(const Duration(seconds: 5));
      }
      transfer.waiter = null;
    }
    try {
      final encoded = jsonEncode(command);
      // Both `bytes` and transport pieces speak UTF-8. Do not pass an
      // invalid surrogate if a UTF-16 substring lands between its halves.
      var bytes = 0;
      for (final rune in encoded.runes) {
        bytes += rune <= 0x7f ? 1 : rune <= 0x7ff ? 2 : rune <= 0xffff ? 3 : 4;
      }
      await exchange('stageBegin', 0, {'bytes':bytes});
      int start = 0;
      int part = 0;
      while (start < encoded.length) {
        var end = (start + 128 * 1024).clamp(0, encoded.length);
        if (end < encoded.length &&
            encoded.codeUnitAt(end-1) >= 0xd800 &&
            encoded.codeUnitAt(end-1) <= 0xdbff) {
          end--;
        }
        await exchange('stagePart', part+1, {
          'part':part,'payload':encoded.substring(start,end),
        });
        start = end;
        part++;
      }
      await exchange('stageCommit', 'commit', {
        if (context != null) 'context':context(),
      });
    } finally {
      if (identical(_replayTransfer, transfer)) {
        _replayTransfer = null;
        if (!transfer.committed && !_disposed) {
          try {
            send({'op':'savedReplay','intent':'stageAbort','request':request});
          } catch (_) {
            // Do not hide the original transport failure.
          }
        }
      }
      if (!transfer.committed) {
        for (final token in transfer.tokens) {
          final count = _pending[token];
          if (count == 1) {
            _pending.remove(token);
          } else if (count != null) {
            _pending[token] = count-1;
          }
          if (!_keepView(token, _displayRetained)) _pool.remove(token);
        }
      }
    }
  }

  bool cancelStagedReplay(int request) {
    final transfer = _replayTransfer;
    if (transfer == null || transfer.request != request) return false;
    transfer.canceled = true;
    // Commit may already have produced a batch containing the pinned report
    // handles. Let the reply (or disposal) finish consuming them in order.
    if (transfer.commitSent && !_disposed) return true;
    _replayTransfer = null;
    final waiter = transfer.waiter;
    if (waiter != null && !waiter.isCompleted) {
      waiter.completeError(StateError('Rust 回放准备已停止'));
    }
    return true;
  }

  Map<String, dynamic> _acceptReplayTransfer(Map<String, dynamic> batch) {
    final transfer = _replayTransfer;
    final state = batch['savedReplay'];
    if (state is Map && (state.containsKey('stageNext') ||
        state.containsKey('stageError') || state.containsKey('stageAborted'))) {
      if (transfer != null && transfer.request == state['request']) {
        final waiter = transfer.waiter;
        if (waiter != null && !waiter.isCompleted) {
          if (state['stageNext'] == transfer.expected) {
            waiter.complete();
          } else {
            waiter.completeError(StateError(
              'Rust 回放准备失败：${state['stageError'] ?? '分段确认异常'}',
            ));
          }
        }
      }
      return _hideSuppressedReplay(Map<String,dynamic>.of(batch)..remove('savedReplay'));
    }
    if (transfer != null && batch['savedReplayStageCommit'] == transfer.request) {
      transfer.committed = true;
      final waiter = transfer.waiter;
      if (transfer.canceled && state is Map && state['session'] is String) {
        _suppressedReplaySession = state['session'] as String;
        _suppressedReplayRequest = transfer.request;
        _stagedStopRetry = transfer.request;

      }
      if (waiter != null && !waiter.isCompleted) {
        if (transfer.canceled) {
          waiter.completeError(StateError('Rust 回放准备已停止'));
        } else {
          waiter.complete();
        }
      }
    }
    return _hideSuppressedReplay(batch);
  }

  String? _suppressedReplaySession;
  int? _suppressedReplayRequest;
  int? _stagedStopRetry;
  Map _hideSuppressedWaves(Map waves) {
    final session = _suppressedReplaySession;
    if (session == null) return waves;
    bool visible(Map row) => _pool[row['token']]?.replaySessionId != session;
    return {
      ...waves,
      'rows':(waves['rows'] as List).cast<Map>().where(visible).toList(),
      if (waves['sasmexMask'] case final List mask)
        'sasmexMask':mask.cast<Map>().where(visible).toList(),
    };
  }

  void _retryStagedCommitStop() {
    final request = _stagedStopRetry;
    if (request == null || _disposed) return;
    try {
      // Do not lose a user stop if the shared queue was full just after
      // commit was queued. Stop for an already-cleared request is harmless.
      send({'op':'savedReplay','intent':'stop','request':request});
      _stagedStopRetry = null;
    } on StateError {
      // A following consumer drain can have made room.
    }
  }

  Map<String, dynamic> _hideSuppressedReplay(Map<String, dynamic> batch) {
    final session = _suppressedReplaySession;
    if (session == null) return batch;
    bool visible(Object? key) => _pool[key]?.replaySessionId != session;
    final filtered = Map<String, dynamic>.of(batch);
    filtered['active'] = (batch['active'] as List).where(visible).toList();
    filtered['jmaLpgmDisplay'] = {
      ...(batch['jmaLpgmDisplay'] as Map),
      'active': ((batch['jmaLpgmDisplay'] as Map)['active'] as List)
          .where(visible).toList(),
    };
    filtered['actions'] = [
      for (final row in batch['actions'] as List)
        if (row[0] != 'replay' || visible(row[1])) row,
    ];
    final state = batch['savedReplay'];
    if (state is Map && state['session'] == session) {
      filtered.remove('savedReplay');
      filtered.remove('savedReplayStations');
      if (state['active'] == false) {
        _suppressedReplaySession = null;
        _suppressedReplayRequest = null;
      }
    } else {
      final station = batch['savedReplayStations'];
      if (station is Map && station['request'] == _suppressedReplayRequest) {
        filtered.remove('savedReplayStations');
      }
    }
    return filtered;
  }

  void send(Map<String, dynamic> command) => _send(command);

  void _send(Map<String, dynamic> command, {bool fromAdmit = false}) {
    final tokens = <int>[];
    if (command['event'] case final Map event) {
      if (event['\u0024token'] case final int id) tokens.add(id);
    }
    if (command['groups'] case final List groups) {
      for (final group in groups) {
        for (final event in group as List) {
          tokens.add((event as Map)['\u0024token'] as int);
        }
      }
    }
    if (command['op'] == 'savedReplay') {
      if (command['loadedReports'] case final List reports) {
        for (final event in reports) {
          tokens.add((event as Map)['\u0024token'] as int);
        }
      }
      if (command['linkedGroups'] case final List groups) {
        for (final group in groups) {
          for (final event in (group as Map)['reports'] as List) {
            tokens.add((event as Map)['\u0024token'] as int);
          }
        }
      }
    }
    if (command['op'] == 'rebindHistory') {
      for (final row in command['mappings'] as List<List<int>>) {
        tokens.add(row[1]);
      }
    }
    try {
      _submit(command, fromAdmit: fromAdmit);
    } catch (_) {
      if (!_draining) {
        for (final id in tokens) {
          if (!_keepView(id, _displayRetained)) _pool.remove(id);
        }
      }
      rethrow;
    }
    for (final id in tokens) {
      _pending[id] = (_pending[id] ?? 0) + 1;
    }
    if (_manual) _drain();
  }

  void _submit(Map<String, dynamic> command, {bool fromAdmit = false}) {
    // Raw submits as well as business commands fence catalog equivalence.
    _pendingCatalogShape = null;
    if (_disposed) throw StateError('Native unified event session disposed');
    if (_manual) {
      _clock = test_clock.clock.now().difference(_testStartedAt).inMicroseconds;
    }
    final bytes = JsonUtf8Encoder().convert(command);
    final result = using((arena) {
      final data = arena<Uint8>(bytes.length);
      data.asTypedList(bytes.length).setAll(0, bytes);
      return _api.send(_owner, data, bytes.length, _clock, fromAdmit ? 1 : 0);
    });
    if (result == 0) return;
    if (result == 3 || result == 5) {
      _capacitySignal ??= Completer<bool>();
      if (result == 5) return; // Rust owns this input, but has not ACKed it.
      throw _NativeQueueFull(command['op']);
    }
    throw StateError('Native unified event command rejected ($result)');
  }

  /// Commit a display-only product even when the ordinary worker queue is
  /// full. Only the current product handles are owned outside that queue.
  void replaceProductSlot(String source, UnifiedQuakeData? event) {
    final descriptor = event == null ? null : describe(event);
    final token = descriptor?['\u0024token'] as int?;
    final int revision;
    final Set<int> pins;
    try {
      final result = queryRaw({
        'op': 'replaceProductSlotV2',
        'source': source,
        'event': descriptor,
      });
      if (result is! Map || result['revision'] is! int || result['pins'] is! List) {
        throw StateError('Native unified product slot unavailable: $source');
      }
      revision = result['revision'] as int;
      if (revision <= _productRevision) throw StateError('Non-increasing native product revision');
      pins = (result['pins'] as List).cast<int>().toSet();
    } catch (_) {
      if (token != null && !_keepView(token, _displayRetained)) {
        _pool.remove(token);
      }
      rethrow;
    }
    _productRevision = revision;
    final previous = _productPins;
    _productPins = pins;
    for (final id in previous) {
      if (!_keepView(id, _displayRetained)) _pool.remove(id);
    }
  }

  bool _keepView(int id, Set<int> retained) =>
      retained.contains(id) ||
      _pending.containsKey(id) ||
      _productPins.contains(id);

  Map<String, dynamic> _bindCurrentProductSlots(Map<String, dynamic> batch) {
    if ((batch['productRevision'] as int? ?? 0) >= _productRevision) {
      return batch;
    }
    // Ordinary commands may already have produced snapshots while this
    // isolate was busy. Keep their ordinary events and effects in order, but
    // do not let their old product views undo a synchronous replacement.
    final display = batch['jmaLpgmDisplay'] as Map;
    final active = (batch['active'] as List).cast<int>();
    // Do not serialize entire event descriptions just to order stale visible handles.
    final result = queryRaw({
      'op': 'reconcileProductSnapshotV2',
      'currentRevision': _productRevision,
      'frameRevision': batch['productRevision'] as int? ?? 0,
      'active': active,
      'oldProducts': batch['productTokens'] as List? ?? const [],
      'visible': display['active'],
      'ranks': [
        for (final id in active)
          if (_pool[id] case final event?)
            {
              r'$token': id,
              'isEew': event.isEew,
              r'$replaySessionId': event.replaySessionId,
              'arrivedAt': event.arrivedAt?.toIso8601String(),
            },
      ],
    });
    if (result is! Map || result['active'] is! List || result['visible'] is! List) {
      throw StateError('Rust could not rebind the stale product snapshot');
    }
    if (result['sortFence'] == true) _pendingCatalogShape = null;
    return {
      ...batch,
      'active': result['active'],
      'jmaLpgmDisplay': {...display, 'active': result['visible']},
    };
  }

  dynamic query(
    String op, {
    UnifiedQuakeData? event,
    UnifiedQuakeData? previous,
    Map<String, dynamic> parameters = const {},
  }) {
    final result = queryRaw({
      ...parameters,
      'op': op,
      if (event != null) 'event': describe(event),
      if (previous != null) 'previous': describe(previous),
    });
    if (!_draining) {
      _pool.removeWhere((id, _) => !_keepView(id, _displayRetained));
    }
    return result;
  }

  Map<String, dynamic> messageFields(UnifiedQuakeData event) =>
      _messageFields[event] ??= Map<String, dynamic>.from(
        query('messageFields', event: event) as Map,
      );

  dynamic queryRaw(Map<String, dynamic> command) {
    // Some synchronous queries mutate the engine (e.g. product slots).
    if (command['op'] != 'runtimeStats' && command['op'] != 'reconcileProductSnapshotV2') {
      _pendingCatalogShape = null;
    }
    if (_disposed) throw StateError('Native unified event session disposed');
    final bytes = JsonUtf8Encoder().convert(command);
    return using((arena) {
      final data = arena<Uint8>(bytes.length), size = arena<Size>();
      data.asTypedList(bytes.length).setAll(0, bytes);
      final pointer = _api.query(_owner, data, bytes.length, size);
      if (pointer == nullptr) {
        throw StateError('Native unified event query failed');
      }
      return PackedSourceJson(
        Uint8List.fromList(pointer.asTypedList(size.value)),
      ).root;
    });
  }

  String key(UnifiedQuakeData event) =>
      _keys[event] ?? query('key', event: event) as String;
  void rebindHistory(
    List<UnifiedQuakeData> original,
    List<UnifiedQuakeData> summaries,
  ) {
    if (original.length != summaries.length) {
      throw StateError('History summary changed report layout');
    }
    final mappings = <List<int>>[];
    for (var j = 0; j < original.length; j++) {
      if (identical(original[j], summaries[j])) continue;
      final old = _ids[original[j]];
      if (old == null) continue;
      final next = _ids[summaries[j]] ??= ++_serial;
      _pool[next] = summaries[j];
      mappings.add([old, next]);
      final key = _keys[original[j]];
      if (key != null) _keys[summaries[j]] = key;
    }
    if (mappings.isNotEmpty) {
      send({'op': 'rebindHistory', 'mappings': mappings});
    }
  }

  void projectCatalog(
    Map<String, List<QuakeMessage>> buckets, {
    required Set<String> sourceFilter,
    required double magnitudeFilter,
    required Map<String, double> bucketFilters,
    void Function()? onCapacityRestored,
  }) {
    final rows = <Map<String, dynamic>>[], ids = <int>{};
    final newViews = <int, QuakeMessage>{};
    final names = <Object>[];
    for (final entry in buckets.entries) {
      final tokens = <int>[];
      for (final e in entry.value) {
        final token = _catalogIds[e] ??= ++_catalogSerial;
        // Rust retains just the immediately preceding complete bucket set.
        // Host in-flight retention is a different set: A -> B -> A requires
        // A's descriptor again even before the first acknowledgement arrives.
        if (ids.add(token) && !_lastSubmittedCatalogIds.contains(token)) {
          newViews[token] = e;
          rows.add(_describeCatalog(e));
        }
        tokens.add(token);
      }
      names.add([entry.key, tokens]);
    }
    // Compare token identity/order, bucket order and every filter exactly.
    // Older pending commands own delta descriptors; never replace one.
    final shape = jsonEncode([names, sourceFilter.toList(), magnitudeFilter, bucketFilters]);
    if (rows.isEmpty && _catalogPending.containsKey(_catalogRevision) &&
        _pendingCatalogShape == shape) {
      ++_catalogElisions;
      return; // No revision, token pin, or native ACK was allocated.
    }
    final revision = _catalogRevision + 1;
    try {
      _submit({
        'op': 'catalog',
        'catalogRevision': revision,
        'rows': rows,
        'buckets': names,
        'sourceFilter': sourceFilter.toList(),
        'magnitudeFilter': magnitudeFilter,
        'bucketFilters': bucketFilters,
      });
    } on _NativeQueueFull {
      if (onCapacityRestored == null) rethrow;
      // Never pin the rejected snapshot. Only the provider's zero-arg reader
      // survives; it recomputes current rows/filters after actual capacity.
      if (_catalogRetrying) {
        ++_catalogRecoveryFailed;
        stderr.writeln('[UnifiedQueue] catalog refresh still full; await next source snapshot');
        return;
      }
      _catalogNeedsRefresh = true;
      if (!_catalogRecoveryArmed) {
        _catalogRecoveryArmed = true;
        stderr.writeln('[UnifiedQueue] catalog backpressured; scheduled one current-state refresh');
        unawaited(_capacitySignal!.future.then((available) {
          _catalogRecoveryArmed = false;
          if (!available || _disposed || !_catalogNeedsRefresh) return;
          _catalogNeedsRefresh = false;
          _catalogRetrying = true;
          ++_catalogRecoveryAttempts;
          try {
            onCapacityRestored();
          } finally {
            _catalogRetrying = false;
          }
        }));
      }
      return;
    }
    _catalogNeedsRefresh = false;
    _lastSubmittedCatalogIds = ids;
    _pendingCatalogShape = shape;
    _catalogRevision = revision;
    _catalogPool.addAll(newViews);
    _catalogKnown.addAll(newViews.keys);
    _catalogPending[revision] = ids;
    if (_manual) _drain();
  }

  Map<String, dynamic> _describeCatalog(QuakeMessage e) =>
      _catalogDescriptors[e] ??=
          encodeCatalogEvent(e, _catalogIds[e] ??= ++_catalogSerial);

  List<int?> jmaObservedMapBindings(
    List<QuakeMessage> summaries,
    List<QuakeMessage> reports,
  ) => (queryRaw({
    'op': 'jmaObservedMapBindings',
    'summaries': summaries.map(_describeCatalog).toList(growable: false),
    'reports': reports.map(_describeCatalog).toList(growable: false),
  }) as List).cast<int?>();

  ({List<QuakeMessage> rows, int notifications}) upsertBucket(
    String bucket,
    List<QuakeMessage> current,
    QuakeMessage incoming, {
    required bool replayOnly,
  }) {
    final result =
        queryRaw({
              'op': 'bucketUpsert',
              'bucket': bucket,
              'rows': [for (final e in current) _describeCatalog(e)],
              'incoming': _describeCatalog(incoming),
              'replayOnly': replayOnly,
            })
            as Map;
    return (
      rows: [
        for (final j in result['indices'] as List)
          j == -1 ? incoming : current[j as int],
      ],
      notifications: result['notifications'] as int,
    );
  }

  Future<({List<QuakeMessage> rows, int notifications})> upsertBucketAsync(
    String bucket,
    List<QuakeMessage> current,
    QuakeMessage incoming, {
    required bool replayOnly,
  }) async {
    final request = ++_bucketRequestSerial;
    final completer = Completer<Map<String, dynamic>>();
    _bucketRequests[request] = completer;
    try {
      send({
        'op': 'bucketUpsertAsync',
        'request': request,
        'bucket': bucket,
        'rows': [for (final e in current) _describeCatalog(e)],
        'incoming': _describeCatalog(incoming),
        'replayOnly': replayOnly,
      });
      final result = await completer.future;
      return (
        rows: [
          for (final j in result['indices'] as List)
            j == -1 ? incoming : current[j as int],
        ],
        notifications: result['notifications'] as int,
      );
    } finally {
      _bucketRequests.remove(request);
    }
  }

  List<UnifiedQuakeData> sortViews(List<UnifiedQuakeData> events) {
    final indices =
        queryRaw({
              'op': 'sort',
              'events': [for (final e in events) describe(e)],
            })
            as List;
    return [for (final index in indices) events[index as int]];
  }

  UnifiedQuakeData merge(UnifiedQuakeData previous, UnifiedQuakeData event) {
    final fields =
        query('mergeFields', event: event, previous: previous) as List;
    final base = describe(event)['\u0024token'] as int,
        old = describe(previous)['\u0024token'] as int;
    return _view({
      'id': ++_serial,
      'base': base,
      'inherit': {for (final f in fields) f: old},
      'arrivalUs': event.arrivedAt?.microsecondsSinceEpoch,
      'arrivalUtc': event.arrivedAt?.isUtc ?? false,
    });
  }

  UnifiedQuakeData _view(Map row) {
    final view = decodeUnifiedEventView(row, _pool);
    final id = row['id'] as int;
    _ids[view] = id;
    _pool[id] = view;
    return view;
  }

  void _drain() {
    if (_disposed || _draining) return;
    _draining = true;
    try {
      using((arena) {
        final size = arena<Size>();
        while (!_disposed) {
          final pointer = _api.take(_owner, size);
          if (pointer == nullptr) break;
          final batch =
              PackedSourceJson(
                    Uint8List.fromList(pointer.asTypedList(size.value)),
                  ).root
                  as Map<String, dynamic>;
          if (batch['error'] != null) {
            throw StateError(batch['error'] as String);
          }
          final waves = batch['eewWaves'];
          if (waves is Map && !batch.containsKey('views')) {
            // Wave-only deadlines must not rebind historical event views,
            // repeat notifications, or acknowledge pending business commands.
            onWaves?.call(NativeWaveSnapshot.decode(_hideSuppressedWaves(waves)), _pool);
            if (_manual && !_disposed) _armTestDeadline(batch);
            continue;
          }
          for (final row in batch['views'] as List) {
            _view(row as Map);
          }
          for (final row in batch['keys'] as List) {
            final e = _pool[row[0]];
            if (e != null) _keys[e] = row[1] as String;
          }
          for (final action in batch['actions'] as List) {
            if (action[0] == 'bucketUpsert') {
              _bucketRequests
                  .remove(action[1])
                  ?.complete(Map<String, dynamic>.from(action[2] as Map));
            }
            if (action[0] == 'list') {
              final view = _pool[action[1]];
              if (view != null) {
                _messageFields[view] = Map<String, dynamic>.from(
                  action[2] as Map,
                );
              }
            }
            if (action[0] == 'flat') {
              onCatalog?.call([
                for (final id in action[1] as List) _catalogPool[id]!,
              ]);
            }
          }
          onBatch(_bindCurrentProductSlots(_acceptReplayTransfer(batch)), _pool);
          _retryStagedCommitStop();
          if (!_disposed && waves is Map) {
            onWaves?.call(NativeWaveSnapshot.decode(_hideSuppressedWaves(waves)), _pool);
          }
          if (_disposed) break;
          for (final id in batch['consumed'] as List? ?? const []) {
            final count = _pending[id];
            if (count == null) continue;
            if (count == 1) {
              _pending.remove(id);
            } else {
              _pending[id] = count - 1;
            }
          }
          final retained = (batch['retained'] as List).cast<int>().toSet();
          // Automatic slots have their own retention below. A queued snapshot
          // must not keep an already replaced slot alive after the last batch.
          retained.removeAll(batch['productTokens'] as List? ?? const []);
          _displayRetained
            ..clear()
            ..addAll(retained);
          _pool.removeWhere((id, _) => !_keepView(id, retained));
          final catalogAck = batch['catalogRevision'] as int;
          _catalogPending.removeWhere((revision, _) => revision <= catalogAck);
          if (catalogAck >= _catalogRevision) _pendingCatalogShape = null;
          _catalogKnown
            ..clear()
            ..addAll((batch['catalogRetained'] as List).cast<int>());
          for (final ids in _catalogPending.values) {
            _catalogKnown.addAll(ids);
          }
          _catalogPool.removeWhere((id, _) => !_catalogKnown.contains(id));
          if (_manual) _armTestDeadline(batch);
        }
      });
    } finally {
      _draining = false;
      if (!_disposed && _capacitySignal != null) {
        final code = _api.flushHeld(_owner);
        if (code != 0) throw StateError('Native withdrawal flush failed ($code)');
      }
      final signal = _capacitySignal;
      if (!_disposed && signal != null) {
        final stats = queryRaw({'op': 'runtimeStats'}) as Map;
        if (stats['ordinaryWritable'] == true) {
          _capacitySignal = null;
          signal.complete(true);
        }
      }
    }
  }

  void _armTestDeadline(Map<String, dynamic> batch) {
    _testDeadline?.cancel();
    final next = batch['nextDeadline'] as int?;
    if (next == null) return;
    _testDeadline = Timer(
      Duration(microseconds: (next - _clock).clamp(0, 9223372036854775807)),
      () {
        if (_disposed) return;
        _clock = next;
        send({'op': 'tick'});
      },
    );
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    if (_replayTransfer case final transfer?) cancelStagedReplay(transfer.request);
    _testDeadline?.cancel();
    _port.close();
    _finalizer.detach(this);
    _portFinalizer.detach(this);
    _api.destroy(_owner);
    for (final request in _bucketRequests.values) {
      request.completeError(
        StateError('Native unified event session disposed'),
      );
    }
    _bucketRequests.clear();
    _owner = nullptr;
    _pool.clear();
    _catalogPool.clear();
    _catalogKnown.clear();
    _catalogPending.clear();
    _lastSubmittedCatalogIds = const {};
    _catalogNeedsRefresh = false;
    _pendingCatalogShape = null;
    _capacitySignal?.complete(false);
    _capacitySignal = null;
    _pending.clear();
    _productPins = const {};
  }
}

final class _NativeQueueFull extends StateError {
  _NativeQueueFull(Object? op)
      : super('Native unified event command rejected (3): $op; wait for capacity and resynchronise.');
}

final class _ReplayTransfer {
  _ReplayTransfer(this.request, this.tokens);
  final int request;
  final List<int> tokens;
  Object? expected;
  Completer<void>? waiter;
  bool committed = false;
  bool commitSent = false;
  bool canceled = false;
}

class _Bindings {
  final lib = StationCoreLibrary.library;
  late final create = lib
      .lookupFunction<
        Pointer<Void> Function(Int64, Pointer<Void>, Uint8),
        Pointer<Void> Function(int, Pointer<Void>, int)
      >('rq_unified_event_create');
  late final send = lib
      .lookupFunction<
        Int32 Function(Pointer<Void>, Pointer<Uint8>, Size, Int64, Uint8),
        int Function(Pointer<Void>, Pointer<Uint8>, int, int, int)
      >('rq_unified_event_send_v2');
  late final flushHeld = lib.lookupFunction<
      Int32 Function(Pointer<Void>), int Function(Pointer<Void>)
    >('rq_unified_event_flush_withdrawals_v2');
  void requireWithdrawalV2() {
    // Resolve before allocating a port/session: an old DLL must fail visibly.
    send;
    flushHeld;
  }
  late final query = lib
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
      >('rq_unified_event_query');
  late final take = lib
      .lookupFunction<
        Pointer<Uint8> Function(Pointer<Void>, Pointer<Size>),
        Pointer<Uint8> Function(Pointer<Void>, Pointer<Size>)
      >('rq_unified_event_take');
  late final destroyPointer = lib
      .lookup<NativeFunction<Void Function(Pointer<Void>)>>(
        'rq_unified_event_destroy',
      );
  late final destroy = destroyPointer
      .asFunction<void Function(Pointer<Void>)>();
  late final sessions = lib.lookupFunction<Uint64 Function(), int Function()>(
    'rq_unified_event_sessions',
  );
  late final workers = lib.lookupFunction<Uint64 Function(), int Function()>(
    'rq_unified_event_workers',
  );
}
