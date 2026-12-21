part of 'quake_provider.dart';

extension _FormalWebLiveBinding on QuakeProvider {
  static const _rowKeys = [
    'seen_no_update_info_events',
    'seen_usgs_info_body_keys',
    'seen_emsc_info_body_keys',
    'seen_cwa_info_body_keys',
    'background_seen_unified_info_events',
    'background_accepted_eew_report_nums',
    'canceled_eew_events',
  ];

  Future<void> _startFormalWebLiveOwner() async {
    if (_disposed || !_formalWebLiveRequested || _formalWebLive != null) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_disposed) return;
      final restored = _formalWebRestoredRows ??
          (throw StateError('Formal Web history load did not finish'));
      final groups = [...restored, ..._eewHistory];
      _formalWebRestoredRows = null;
      final owner = FormalWebLiveOwner.open(
        problem: (error, stack) {
          if (!_disposed)
            debugPrint(
              'Formal Web live candidate halted: ${error.runtimeType}',
            );
        },
        // Validate/resolve once in FormalWebLiveOwner; this binder consumes
        // the complete batch once, including all effects in Rust action order.
        render: (_, batch, pool) {
          if (_disposed || batch['views'] is! List) return;
          if (batch['webLpgmCompanions'] case final List rows) {
            _jmaLpgmCompanions
              ..clear()
              ..addEntries(
                rows.cast<List>().map(
                  (row) => MapEntry(
                    row[0] as String,
                    pool[row[1]]!.jmaLpgmBulletin!,
                  ),
                ),
              );
          }
          _bindNativeUnifiedBatch(batch, pool, formalWeb: true);
        },
        action: (_, _, _, _) {},
      );
      _formalWebLive = owner;
      _nativeStartupGroups = groups;
      owner.restore(
        history: [for (final group in groups) group.reports],
        restoredCount: restored.length,
        firstArrivedUs: [
          for (final group in groups)
            group.firstArrivedAt.microsecondsSinceEpoch,
        ],
        eventIds: [for (final group in groups) group.eventId],
        context: _nativeUnifiedContext(),
        rows: {
          for (final key in _rowKeys)
            if (prefs.getStringList(key) case final rows?) key: rows,
        },
      );
      if (!owner.isReady) {
        _formalWebPendingInputs.clear();
        return;
      }
      while (!_disposed &&
          owner.isReady &&
          _formalWebPendingInputs.isNotEmpty) {
        _formalWebPendingInputs.removeAt(0)();
      }
    } on Object catch (error) {
      _formalWebPendingInputs.clear();
      if (!_disposed)
        debugPrint(
          'Rust Web realtime unavailable; directory remains active; no Dart fallback (${error.runtimeType})',
        );
    } finally {
      _formalWebStarted = true;
    }
  }

  void _withFormalWebLive(void Function(FormalWebLiveOwner) apply) {
    if (_disposed) return;
    final owner = _formalWebLive;
    if (owner?.isReady == true) {
      apply(owner!);
    } else if (!_formalWebStarted && _formalWebPendingInputs.length < 256) {
      _formalWebPendingInputs.add(() {
        final ready = _formalWebLive;
        if (!_disposed && ready?.isReady == true) apply(ready!);
      });
    } else if (!_formalWebLostInput) {
      _formalWebLostInput = true;
      debugPrint(
        'Formal Web live owner not ready or queue full; retained old display',
      );
    }
  }

  void _formalSubmit(
    UnifiedQuakeData event, {
    bool alreadyAccepted = false,
    bool suppressEffects = false,
    bool directLpgm = false,
  }) {
    // Keep authority at the existing host boundary, including when a queued
    // input drains after a channel setting changed during startup.
    if (!AppEdition.allowsUnifiedSource(event.source) ||
        (event.isEew && !isEewChannelEnabled(event.source)))
      return;
    _withFormalWebLive((owner) {
      if (!AppEdition.allowsUnifiedSource(event.source) ||
          (event.isEew && !isEewChannelEnabled(event.source)))
        return;
      owner.submitAuthorized(
        event,
        _nativeUnifiedContext(),
        alreadyAccepted: alreadyAccepted,
        suppressEffects: suppressEffects || QuakeProvider._isWhewsKmaEewSnapshot(event),
        directLpgm: directLpgm,
      );
    });
  }

  Future<void> _persistFormalWebLive() async {
    final owner = _formalWebLive;
    if (owner?.isReady != true) return;
    try {
      final snapshot = owner!.exportState();
      final prefs = await SharedPreferences.getInstance();
      if (snapshot['preferenceRows'] case final Map rows) {
        for (final entry in rows.entries) {
          if (_rowKeys.contains(entry.key)) {
            await prefs.setStringList(
              entry.key as String,
              (entry.value as List).cast<String>(),
            );
          }
        }
      }
    } on Object catch (error) {
      debugPrint(
        'Formal Web live state persistence failed: ${error.runtimeType}',
      );
    }
  }
}
