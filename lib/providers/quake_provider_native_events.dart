part of 'quake_provider.dart';

/// UI/platform binding for the native unified event session. Source decisions
/// and retained rule state must not be recalculated in this binding.
extension _NativeUnifiedEvents on QuakeProvider {
  Future<void> _importNativeUnifiedRows(List<String> keys) async {
    final prefs = await SharedPreferences.getInstance();
    if (_disposed) return;
    _nativeEventOwner.send({
      'op': 'importRows',
      'rows': {
        for (final key in keys)
          key: prefs.getStringList(key) ?? const <String>[],
      },
      'context': _nativeUnifiedContext(),
    });
  }

  NativeUnifiedEventOwner get _nativeEventOwner =>
      _nativeUnified ??= NativeUnifiedEventOwner(
        onBatch: _bindNativeUnifiedBatch,
        onWaves: nativeWaveDisplay?.receive,
        onCatalog: (rows) {
          if (_disposed) return;
          _flatHistory = rows;
          _notifyHistorySlice();
        },
      );

  void _bindNativeWaveReceiver() {
    if (_disposed) return;
    final receiver = LocationService().currentPosition;
    nativeWaveDisplay!.subscribe(
      _nativeEventOwner,
      lat: receiver?.latitude,
      lng: receiver?.longitude,
    );
  }

  void _nativeProjectFlatHistory() {
    if (_disposed) return;
    _nativeEventOwner.projectCatalog(
      historyBySource,
      onCapacityRestored: _nativeProjectFlatHistory,
      sourceFilter: _sourceFilter,
      magnitudeFilter: _magFilter,
      bucketFilters: _catalogBucketFilters(),
    );
  }

  List<Map<String, dynamic>> _nativeReplayReportHeaders(
    EewEventGroup group,
    Map<UnifiedQuakeData, DateTime?>? arrivals,
  ) => [
    for (final report in group.reports)
      {
        ..._nativeEventOwner.describe(report),
        'arrivalMicros': (arrivals == null ? report.arrivedAt : arrivals[report])
            ?.microsecondsSinceEpoch,
        'hasReplayPayload': group.hasReportPayload(report),
        'replayRead': group.storedReports?.payloads[report]?.load != null,
        'storedReportInstant': group.storedReports?.payloads[report]
            ?.reportInstant?.microsecondsSinceEpoch,
        'replaySourceClock': _nativeReplaySourceClock(report.sourcePayload),
      },
  ];

  Future<List<int>> _previewNativeLegacyImportLocal(
    EewEventGroup anchor,
    List<EewEventGroup> locals,
    Map<UnifiedQuakeData, DateTime?> arrivals,
    DateTime? anchorStationEnd,
  ) async {
    final result = await _indexNativeReplayImport('savedReplay', {
      'intent': 'selectLegacyImportLocal',
      // This read-only intent cannot install or control a playback request.
      'request': 1,
      'loadedReports': _nativeReplayReportHeaders(anchor, arrivals),
      'captureEndedUs': anchor.captureEndedAt?.microsecondsSinceEpoch,
      'anchorLastFrameUs': anchorStationEnd?.microsecondsSinceEpoch,
      if (locals.length == 1) 'localFrameKeys': locals.single.storedStations?.frameKeys,
      'linkedGroups': [
        for (final local in locals)
          {
            'reports': _nativeReplayReportHeaders(local, null),
            'captureEndedUs': local.captureEndedAt?.microsecondsSinceEpoch,
            'legacyFrameKeys': local.storedStations?.frameKeys,
          },
      ],
      'context': _nativeUnifiedContext(),
    });
    if (result['selectedCandidates'] case final List values) {
      final indices = values.cast<int>();
      var previous = -1;
      for (final index in indices) {
        if (index <= previous || index >= locals.length) {
          throw const FormatException('Rust 返回无效的旧历史索引');
        }
        previous = index;
      }
      return indices;
    }
    if (locals.length == 1 && result['includeLocal'] is bool) {
      return [if (result['includeLocal'] as bool) 0];
    }
    throw FormatException('Rust 不能预选旧历史：${result['error']}');
  }

  FutureOr<void> _startNativeStoredReplay(
    EewEventGroup group,
    int request,
    List<EewEventGroup>? linkedGroups,
    SavedStationWire stations,
    SavedArrivalWire? imports,
  ) {
    if (_disposed) return null;
    final owner = _nativeEventOwner;
    List<Map<String, dynamic>> reports(EewEventGroup group) =>
        _nativeReplayReportHeaders(group, imports?[group]);
    final command = <String, dynamic>{
      'op': 'savedReplay',
      'intent': 'play',
      'preparedSingle': linkedGroups == null,
      if (imports != null && linkedGroups != null)
        'importPreviewRepeatedSkips': true,
      'request': request,
      'loadedReports': reports(group),
      if (stations[group] case final indexed?)
        'stationFrames': indexed,
      if (group.captureEndedAt case final end?)
        'captureEndedUs': end.microsecondsSinceEpoch,
      if (linkedGroups != null)
        'linkedGroups': [
          for (final candidate in linkedGroups)
            if (!identical(candidate, group))
              {
                'reports': reports(candidate),
                if (stations[candidate] case final indexed?)
                  'stationFrames': indexed,
                if (candidate.captureEndedAt case final end?)
                  'captureEndedUs': end.microsecondsSinceEpoch,
              },
        ],
      'context': _nativeUnifiedContext(),
    };
    final mixedStations = windowsNativeMixedStationImport &&
        linkedGroups != null &&
        linkedGroups.any((group) => group.storedStations != null) &&
        linkedGroups.any((group) => group.stationFrames.isNotEmpty);
    if (imports != null && linkedGroups != null && stations.isNotEmpty &&
        (mixedStations || (windowsStagedImportedReplay && linkedGroups.length > 4))) {
      return owner.sendStagedReplay(command, context: _nativeUnifiedContext);
    }
    owner.send(command);
  }

  /// Only form the raw clock input. The actor selects precedence, checks
  /// consistency and schedules; full original bodies remain bound by token.
  Map<String, Object?> _nativeReplaySourceClock(Map<String, dynamic>? payload) {
    final body=payload?['Data'] is Map
        ? payload!['Data'] as Map
        : payload?['data'] is Map ? payload!['data'] as Map : payload;
    Object raw(Object value) =>
        value is String || value is num || value is bool ? value : false;
    return {
      if(body!=null)
        for(final key in const ['ReportTime','reportTime','AnnouncedTime','createTime','updateTime'])
          if(body[key] case final Object value)
            key: raw(value),
      if(body?['issue'] case final Map issue)
        if(issue['time'] case final Object value) 'issue':{'time':raw(value)},
    };
  }

  void _finishNativeStoredReplayRead(
    int request, int token, UnifiedQuakeData? event, String? error,
  ) {
    if (_disposed) return;
    final owner = _nativeEventOwner;
    owner.send({
      'op':'savedReplay',
      'intent':event == null ? 'readFailed' : 'loaded',
      'request':request,
      'readBase':token,
      if (event != null) 'event':owner.describe(event),
      if (error != null) 'error':error,
      'context':_nativeUnifiedContext(),
    });
  }

  void _controlNativeStoredReplay(String intent,int request) {
    if (_disposed) return;
    final owner = _nativeEventOwner;
    final staged = intent == 'stop' && owner.cancelStagedReplay(request);
    try {
      owner.send({'op':'savedReplay','intent':intent,'request':request});
    } on StateError {
      if (!staged) rethrow;
      // A partial stage now expires; a queued commit's reply retries stop.
    }
  }

  void _answerNativeStationReplay(
    String intent,
    int request,
    int readId,
    String? error,
  ) {
    if (_disposed) return;
    _nativeEventOwner.send({
      'op': 'savedReplay',
      'intent': intent,
      'request': request,
      'readId': readId,
      if (error != null) 'error': error,
    });
  }

  Future<Map> _indexNativeReplayZip(
    String manifest,
    List<List<String>> files,
    List<String?> frames,
  ) => _indexNativeReplayImport('savedReplayZipIndex', {
    'manifest': manifest,
    'files': files,
    'frames': frames,
  });

  Future<Map> _indexNativeLegacyReplay(String manifest) =>
      _indexNativeReplayImport('savedReplayLegacyIndex', {'manifest': manifest});

  Future<Map> _indexNativeReplayImport(
    String op,
    Map<String, dynamic> input,
  ) async {
    if (_disposed) throw StateError('Replay import owner disposed');
    final id = ++_nativeReplayZipIndexSerial;
    final pending = Completer<Map>();
    _nativeReplayZipIndexRequests[id] = pending;
    try {
      _nativeEventOwner.send({'op': op, 'indexId': id, ...input});
      return await pending.future.timeout(const Duration(seconds: 5));
    } finally {
      _nativeReplayZipIndexRequests.remove(id);
    }
  }

  Map<String, dynamic> _nativeUnifiedContext() {
    final now = DateTime.now();
    return {
      'nowUs': now.microsecondsSinceEpoch,
      'nowIso': now.toIso8601String(),
      'sourceNowUs': NtpService().now.microsecondsSinceEpoch,
      'eewNowUs': _eewClock().microsecondsSinceEpoch,
      'localOffsetMinutes': now.timeZoneOffset.inMinutes,
      'volcanoEnabled': _jmaVolcanoPushEnabled,
      'showStale': _showStaleInfoEvent,
      'whitelist': _infoActionWhitelist,
      'blockedSources': [
        if (!AppEdition.hasGlobalQuake) 'globalQuakeEew',
        if (!AppEdition.hasIcl) 'iclEew',
      ],
      'filters': {
        for (final entry in QuakeProvider._unifiedToQst.entries)
          if (_sourceInfoMagFilters[entry.value == QuakeSourceType.cencIr
                  ? QuakeSourceType.cenc
                  : entry.value]
              case final double threshold)
            entry.key: threshold,
        '\u0024unadapted': _sourceInfoMagFilters[QuakeSourceType.unadapted],
      },
      'historyLoaded': _eewHistoryLoaded,
      'speechBusy': TtsService().speakingNotifier.value,
      'historyKeepForever': _eewHistoryRetention.keepForever,
      'historyMaxPerSource': _eewHistoryRetention.maxPerSource,
    };
  }

  Map<String, dynamic> _nativePresentationFields(UnifiedQuakeData event) =>
      _activePresentation[event]?.fields ?? _nativeEventOwner.messageFields(event);

  void _nativeSortUnifiedViews() {
    if (_unifiedEvents.length < 2) return;
    final ordered = _nativeEventOwner.sortViews(_unifiedEvents);
    _unifiedEvents
      ..clear()
      ..addAll(ordered);
  }

  UnifiedQuakeData _nativeMergeForTest(
    UnifiedQuakeData previous,
    UnifiedQuakeData event,
  ) => _nativeEventOwner.merge(previous, event);

  void _bindRustActivePresentation(
    Map<String, dynamic> batch,
    Map<int, UnifiedQuakeData> pool, {
    bool keepUnchangedPresentation = false,
  }) {
    _activeEventKeys = ActiveEventKeys.bind(_unifiedEvents, pool, [
      for (final row in batch['keys'] as List)
        (row[0] as int, row[1] as String),
    ]);
    if (!keepUnchangedPresentation || batch.containsKey('presentationRows')) {
      _activePresentation = Map.identity();
    }

    if (batch['presentationRows'] case final List rows) {
      for (final row in rows.cast<List>()) {
        if (pool[row[0]] case final view?) {
          _activePresentation[view] = (
            fields: Map<String, dynamic>.unmodifiable(row[1] as Map),
            duration: row[2] as int,
            slot: row.length > 3 ? row[3] as String? : null,
            canonical: row.length > 4 ? row[4] as String? : null,
          );
        }
      }
    }
  }

  void _bindNativeUnifiedBatch(
    Map<String, dynamic> batch,
    Map<int, UnifiedQuakeData> pool, {
    bool formalWeb = false,
  }) {
    if (_disposed) return;
    final actions = batch['actions'] as List;
    final oldViews = List<UnifiedQuakeData>.of(_unifiedEvents);
    final oldLinks = Map.of(_jmaLpgmDisplayLinks);
    final display = batch['jmaLpgmDisplay'] as Map;
    _jmaLpgmDisplayLinks.clear();
    for (final row in display['links'] as List) {
      final bulletin = pool[row['companion']]!.jmaLpgmBulletin!;
      final retained = _jmaLpgmCompanions[bulletin.eventId] ?? bulletin;
      for (final token in row['information'] as List) {
        _jmaLpgmDisplayLinks[pool[token]!] = (
          bulletin: retained,
          showRegions: row['showRegions'] as bool,
        );
      }
    }
    _unifiedEvents
      ..clear()
      ..addAll([for (final id in display['active'] as List) pool[id]!]);
    _bindRustActivePresentation(batch, pool);
    if ((batch['savedReplayZipIndex'] ?? batch['savedReplayLegacyIndex'] ??
        batch['savedReplayLegacyImportLocal'])
        case final Map result) {
      _nativeReplayZipIndexRequests
          .remove(result['id'])
          ?.complete(result['index'] as Map);
    }
    if (batch['savedReplay'] case final Map state) {
      historyReplay.acceptNativeStoredReplay(state, pool);
    }
    if (batch['savedReplayStations'] case final Map state) {
      historyReplay.acceptNativeStationReplay(state);
    }
    final lpgmDisplayChanged =
        oldLinks.length != _jmaLpgmDisplayLinks.length ||
        oldLinks.entries.any((e) => _jmaLpgmDisplayLinks[e.key] != e.value);
    if (lpgmDisplayChanged) {
      _currentUnifiedIndex = _unifiedEvents.isEmpty
          ? 0
          : _currentUnifiedIndex.clamp(0, _unifiedEvents.length - 1);
    }
    final ir = _realtimeCencIrData;
    if (ir?.source == CencIrDataSource.nowQuake &&
        !_hasUnifiedCencIrEvent(ir!)) {
      // Release only after the worker has processed this report, including
      // rejection. Unrelated/bootstrap batches must not discard pending data.
      final consumed = batch['consumed'] as List? ?? const [];
      if (consumed.any((id) {
        final report = pool[id];
        return report?.source == 'nowQuakeCencIr' &&
            (report!.eventId == ir.reportId || report.eventId == ir.uniEventId);
      })) {
        _realtimeCencIrData = null;
        _notifyNativeUnifiedListeners();
      }
    }
    final windowsPosts = _windowsNoticeReceiver == null
        ? const <int, NativeForegroundNotice>{}
        : {
            for (final post in NativeForegroundNotice.decode(batch, pool))
              post.actionIndex: post,
          };
    for (final (actionIndex, raw) in actions.indexed) {
      final action = raw as List;
      final kind = action[0] as String;
      final event = action.length > 1 && action[1] is int
          ? pool[action[1]]
          : null;
      switch (kind) {
        case 'startupHistory':
          final original = _nativeStartupGroups!;
          _eewHistory
            ..clear()
            ..addAll([
              for (final row in action[1] as List)
                original[row[0] as int].copyWith(
                  reports: [for (final id in row[1] as List) pool[id]!],
                ),
            ]);
          _nativeStartupGroups = null;
          _eewHistoryRevision++;
          _notifyHistorySlice();
          _schedulePersistEewHistory();
        case 'list':
          _syncUnifiedToListBucket(event!);
        case 'notify':
          _notifyNativeUnifiedListeners();
        case 'history':
          final oldIndex = action[1] as int?;
          final records = [for (final id in action[3] as List) pool[id]!];
          if (oldIndex == null) {
            _eewHistory.insert(
              0,
              EewEventGroup(
                eventId: records.first.eventId,
                reports: records,
                firstArrivedAt: records.first.arrivedAt!,
              ),
            );
          } else {
            final old = _eewHistory[oldIndex];
            _eewHistory[oldIndex] = old.copyWith(
              reports: records,
              storedReports: old.storedReports?.retainReports(records),
            );
          }
          _captureHistoryReportsAt(oldIndex ?? 0);
          _schedulePersistEewHistory();
          _eewHistoryRevision++;
          _notifyHistorySlice();
        case 'discard':
          TtsService().discardEvent(action[2] as String);
        case 'historyOrder':
          final groups = [
            for (final index in action[1] as List) _eewHistory[index as int],
          ];
          _eewHistory
            ..clear()
            ..addAll(groups);
        case 'accepted':
          final current = event!;
          final previous = action[2] == null ? null : pool[action[2]];
          final newInfo = action[3] as bool;
          final suppress = action[4] as bool;
          final immediate = action[6] as bool;
          if (current.isEew && previous != null) {
            _cameraEewKeys[current] = cameraEewEventKey(previous);
          }
          _syncStationHistoryRecording();
          _domesticEewEffects.observe(current);
          if (previous == null && current.isEew) {
            _cameraSourceDisplayKeys = null;
          }
          if (previous == null && _mobileEewCarousel && current.isEew) {
            _mobileCameraInfoKey = null;
          }
          _unifiedMapRevision++;
          if (!suppress) {
            if (newInfo) {
              ObsAutomationInputService().emitUnifiedEvent(
                previous!,
                ObsUnifiedEventPhase.removed,
              );
              ObsAutomationInputService().emitUnifiedEvent(
                current,
                ObsUnifiedEventPhase.added,
              );
            } else {
              ObsAutomationInputService().emitUnifiedEvent(
                current,
                current.isCanceled && (previous == null || !previous.isCanceled)
                    ? ObsUnifiedEventPhase.canceled
                    : previous == null
                    ? ObsUnifiedEventPhase.added
                    : ObsUnifiedEventPhase.updated,
              );
            }
          }
          if (previous == null) _currentUnifiedIndex = 0;
          _startUnifiedCarousel();
          if (current.isEew) {
            _ensureUnifiedCountdownVoiceTimer();
            _publishUnifiedUi(immediate: immediate);
          } else {
            _notifyNativeUnifiedListeners();
          }
        case 'effects':
          _dispatchUnifiedEventEffects(event!, isUpdate: action[2] as bool);
          if (windowsPosts[actionIndex] case final post?) {
            _windowsNoticeReceiver?.call(post);
          }
        case 'removed':
          final removed = event!;
          final key = action[2] as String;
          final endedAt = DateTime.fromMicrosecondsSinceEpoch(
            batch['nowUs'] as int,
            isUtc: true,
          );
          for (final j in (action[3] as List).cast<int>()) {
            _eewHistory[j] = _eewHistory[j].copyWith(captureEndedAt: endedAt);
            _schedulePersistEewHistory();
          }
          ObsAutomationInputService().emitUnifiedEvent(
            removed,
            ObsUnifiedEventPhase.removed,
          );
          _clearRealtimeCencIrForUnifiedEvent(removed);
          _cancelPendingUnifiedUpdateEffects(key);
          if (!removed.isEew) TtsService().discardEvent(key);
          _unifiedCountdownLastSpokenSeconds.remove(key);
          _syncStationHistoryRecording();
          _domesticEewEffects.retainActive(_unifiedEvents);
          _unifiedMapRevision++;
          if (removed.isEew) _clearEewVoice(removed);
          if (_unifiedEvents.isEmpty) {
            _currentUnifiedIndex = 0;
            _unifiedCarouselTimer?.cancel();
            onAllEventsExpired?.call();
          } else {
            _currentUnifiedIndex = _currentUnifiedIndex.clamp(
              0,
              _unifiedEvents.length - 1,
            );
            _startUnifiedCarousel();
          }
          _ensureUnifiedCountdownVoiceTimer();
          _notifyNativeUnifiedListeners();
        case 'replay':
          final previous = pool[action[3]];
          if (event!.isEew && previous != null) {
            _cameraEewKeys[event] = cameraEewEventKey(previous);
          }
          _refreshReplayPresentation();
          _announceUnifiedEvent(event, isFirst: !(action[2] as bool));
          onUnifiedEventNotified?.call(event, action[2] as bool);
        case 'replayCleared':
          for (final id in action[1] as List) {
            final old = pool[id];
            if (old?.isEew == true) _clearEewVoice(old!);
          }
          _refreshReplayPresentation();
        case 'stopReplay':
          historyReplay.stop();
        case 'persist':
          if (formalWeb) {
            unawaited(_persistFormalWebLive());
          } else {
            unawaited(_persistNativeUnifiedState());
          }
      }
      if (_disposed) return;
    }
    // Source product services own their publication/expiry; an otherwise empty
    // batch only binds their prepared slot snapshot.
    if (actions.isEmpty && oldViews.length != _unifiedEvents.length) {
      _currentUnifiedIndex = _unifiedEvents.isEmpty
          ? 0
          : _currentUnifiedIndex.clamp(0, _unifiedEvents.length - 1);
    }
    if (lpgmDisplayChanged) {
      _unifiedMapRevision++;
      _notifyNativeUnifiedListeners();
    }
  }

  Future<void> _persistNativeUnifiedState() async {
    final owner = _nativeUnified;
    if (owner == null) return;
    final snapshot = owner.query('export') as Map;
    final prefs = await SharedPreferences.getInstance();
    if (snapshot['preferenceRows'] case final Map rows) {
      for (final entry in rows.entries) {
        await prefs.setStringList(
          entry.key as String,
          (entry.value as List).cast<String>(),
        );
      }
    }
  }
}
