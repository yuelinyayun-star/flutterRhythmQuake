import 'tsunami_state.dart';

/// The three views inside the seismic section (plan section 3). Weather and
/// settings are separate sections and are never switched to or from here.
enum SeismicView { live, information, tsunami }

/// Why a view was chosen or is waiting.
enum SeismicViewReason {
  startup,
  user,
  eewAnnounce,
  eewUpgrade,
  shakeDetect,
  informationUpdate,
  tsunamiUpdate,
  alertsEnded,
  holdExpired,
}

/// Per-trigger switches (plan rule 15). Defaults: all on.
class SeismicViewSettings {
  const SeismicViewSettings({
    this.switchOnEewAnnounce = true,
    this.switchOnShakeDetect = true,
    this.switchOnInformationUpdate = true,
    this.switchOnTsunamiUpdate = true,
    this.manualHold = const Duration(seconds: 60),
    this.tsunamiEntryAfterClear = const Duration(minutes: 10),
  });

  final bool switchOnEewAnnounce;
  final bool switchOnShakeDetect;
  final bool switchOnInformationUpdate;
  final bool switchOnTsunamiUpdate;

  SeismicViewSettings copyWith({
    bool? switchOnEewAnnounce,
    bool? switchOnShakeDetect,
    bool? switchOnInformationUpdate,
    bool? switchOnTsunamiUpdate,
  }) => SeismicViewSettings(
    switchOnEewAnnounce: switchOnEewAnnounce ?? this.switchOnEewAnnounce,
    switchOnShakeDetect: switchOnShakeDetect ?? this.switchOnShakeDetect,
    switchOnInformationUpdate:
        switchOnInformationUpdate ?? this.switchOnInformationUpdate,
    switchOnTsunamiUpdate: switchOnTsunamiUpdate ?? this.switchOnTsunamiUpdate,
    manualHold: manualHold,
    tsunamiEntryAfterClear: tsunamiEntryAfterClear,
  );

  /// After a manual switch, only the highest priority (new or upgraded EEW,
  /// warning-level tsunami) may take the view away for this long.
  final Duration manualHold;

  /// The tsunami view stays reachable this long after the last bulletin
  /// clears, so "cleared" can be seen.
  final Duration tsunamiEntryAfterClear;
}

/// What the switcher knows about the rest of the world at each input.
class SeismicWorld {
  const SeismicWorld({
    this.alertsLive = false,
    this.shakeActive = false,
    this.tsunamiActive = false,
    this.tsunamiWarningLevel = false,
  });

  final bool alertsLive;
  final bool shakeActive;
  final bool tsunamiActive;
  final bool tsunamiWarningLevel;
}

/// The view switcher (layer E). Pure state with an injected clock; every row
/// of the plan's rule table (section 6-1) maps onto one input below and is
/// covered by a unit test. It only reads changes of layers A, C, D and the
/// shake detection, never the provider's carousel indices.
class SeismicViewController {
  SeismicViewController({
    this.settings = const SeismicViewSettings(),
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  SeismicViewSettings settings;
  final DateTime Function() _clock;

  SeismicView _view = SeismicView.live;
  SeismicViewReason _reason = SeismicViewReason.startup;
  SeismicView? _pending;
  SeismicViewReason? _pendingReason;
  DateTime? _holdUntil;
  DateTime? _tsunamiEntryUntil;
  bool _tsunamiActive = false;
  bool _tsunamiWarningProminent = false;
  final _badges = <SeismicView>{};

  SeismicView get view => _view;
  SeismicViewReason get reason => _reason;
  SeismicView? get pending => _pending;
  SeismicViewReason? get pendingReason => _pendingReason;

  /// Views with unseen activity (disabled triggers, rule 15; other
  /// information, rule 17). Cleared when the view is shown.
  Set<SeismicView> get badges => Set.unmodifiable(_badges);

  /// Rule 11: a warning-level tsunami waits while an EEW is live; the live
  /// view shows its tsunami hint prominently.
  bool get tsunamiWarningProminent => _tsunamiWarningProminent;

  bool get isHolding {
    final until = _holdUntil;
    return until != null && _clock().isBefore(until);
  }

  /// The tsunami view's entry is shown only while a bulletin is in force and
  /// for a while after it clears (rule 13).
  bool get tsunamiAvailable {
    if (_tsunamiActive) return true;
    final until = _tsunamiEntryUntil;
    return until != null && _clock().isBefore(until);
  }

  bool _show(SeismicView view, SeismicViewReason reason) {
    final changed = _view != view;
    _view = view;
    _reason = reason;
    _badges.remove(view);
    if (_pending == view) {
      _pending = null;
      _pendingReason = null;
    }
    if (view == SeismicView.tsunami) _tsunamiWarningProminent = false;
    return changed;
  }

  void _wait(SeismicView view, SeismicViewReason reason) {
    if (_view == view) return;
    // The tsunami view outranks the information view while waiting.
    if (_pending == SeismicView.tsunami && view == SeismicView.information) {
      return;
    }
    _pending = view;
    _pendingReason = reason;
  }

  /// Rule 16.
  void start(SeismicWorld world) {
    _tsunamiActive = world.tsunamiActive;
    _pending = null;
    _pendingReason = null;
    _holdUntil = null;
    if (world.alertsLive) {
      _show(SeismicView.live, SeismicViewReason.startup);
    } else if (world.tsunamiActive) {
      _show(SeismicView.tsunami, SeismicViewReason.startup);
    } else {
      _show(SeismicView.live, SeismicViewReason.startup);
    }
  }

  /// A manual switch is always honoured and starts the hold.
  bool select(SeismicView view) {
    if (view == SeismicView.tsunami && !tsunamiAvailable) return false;
    _holdUntil = _clock().add(settings.manualHold);
    return _show(view, SeismicViewReason.user);
  }

  /// Rules 1, 3, 4. [hasNew]: an EEW event appeared; [hasUpgrade]: a live
  /// one became a warning or its local estimate rose.
  bool onAlerts({required bool hasNew, required bool hasUpgrade}) {
    if (!hasNew && !hasUpgrade) return false; // rule 3
    if (!settings.switchOnEewAnnounce) {
      if (_view != SeismicView.live) _badges.add(SeismicView.live);
      return false;
    }
    _holdUntil = null;
    return _show(
      SeismicView.live,
      hasNew ? SeismicViewReason.eewAnnounce : SeismicViewReason.eewUpgrade,
    );
  }

  /// Rules 5 and 6. [switches]: a new detection or a level increase at or
  /// above the threshold (see ShakeDetectionChange.switchesView).
  bool onShake({required bool switches, required SeismicWorld world}) {
    if (!switches || _view == SeismicView.live) return false;
    if (!settings.switchOnShakeDetect) {
      _badges.add(SeismicView.live);
      return false;
    }
    if (isHolding) return false;
    if (_view == SeismicView.tsunami && world.tsunamiWarningLevel) {
      return false;
    }
    return _show(SeismicView.live, SeismicViewReason.shakeDetect);
  }

  /// Rules 7, 7b, 8, 9. Call only for fragments that select an earthquake.
  /// [pairedWithLiveEew]: rule 7's pairing (plan 6-5).
  bool onInformation({
    required bool pairedWithLiveEew,
    required SeismicWorld world,
  }) {
    if (_view == SeismicView.information) return false;
    if (!settings.switchOnInformationUpdate) {
      _badges.add(SeismicView.information);
      return false;
    }
    if (_view == SeismicView.tsunami && world.tsunamiActive) {
      _wait(SeismicView.information, SeismicViewReason.informationUpdate);
      return false; // rule 9
    }
    final eewOrShake = world.alertsLive || world.shakeActive;
    final allowed =
        pairedWithLiveEew &&
            world
                .alertsLive // rule 7
        ? true
        : !eewOrShake; // rule 8; otherwise 7b
    if (!allowed || isHolding) {
      _wait(SeismicView.information, SeismicViewReason.informationUpdate);
      return false;
    }
    return _show(SeismicView.information, SeismicViewReason.informationUpdate);
  }

  /// Rules 10 to 13.
  bool onTsunami(List<TsunamiChange> changes, SeismicWorld world) {
    _tsunamiActive = world.tsunamiActive;
    if (!world.tsunamiActive &&
        changes.any((c) => c.kind == TsunamiChangeKind.cleared)) {
      _tsunamiEntryUntil = _clock().add(settings.tsunamiEntryAfterClear);
      if (_pending == SeismicView.tsunami) {
        _pending = null;
        _pendingReason = null;
      }
      _tsunamiWarningProminent = false;
    }
    final switching = changes.where((c) => c.switchesView).toList();
    if (switching.isEmpty || _view == SeismicView.tsunami) return false;
    if (!settings.switchOnTsunamiUpdate) {
      _badges.add(SeismicView.tsunami);
      return false;
    }
    final highPriority = switching.any(
      (c) =>
          c.isWarningLevel &&
          (c.kind == TsunamiChangeKind.issued ||
              c.kind == TsunamiChangeKind.upgraded),
    );
    if (highPriority) {
      if (world.alertsLive) {
        // Rule 11: never interrupts a live EEW.
        _tsunamiWarningProminent = true;
        _wait(SeismicView.tsunami, SeismicViewReason.tsunamiUpdate);
        return false;
      }
      _holdUntil = null;
      return _show(SeismicView.tsunami, SeismicViewReason.tsunamiUpdate);
    }
    // Rule 12: lower levels switch only from the information view.
    if (_view == SeismicView.information && !isHolding) {
      return _show(SeismicView.tsunami, SeismicViewReason.tsunamiUpdate);
    }
    if (world.alertsLive || world.shakeActive || isHolding) {
      _wait(SeismicView.tsunami, SeismicViewReason.tsunamiUpdate);
    } else {
      _badges.add(SeismicView.tsunami);
    }
    return false;
  }

  /// Rule 17: other information (megaquake advisories, volcano, ...).
  void onOtherInformation() {
    if (_view != SeismicView.information) _badges.add(SeismicView.information);
  }

  /// Rule 14, the end of a manual hold, and expiry of the tsunami entry.
  /// Call when live EEWs / shake detection change and periodically.
  bool tick(SeismicWorld world) {
    _tsunamiActive = world.tsunamiActive;
    if (_pending == SeismicView.tsunami && !tsunamiAvailable) {
      _pending = null;
      _pendingReason = null;
    }
    if (_view == SeismicView.tsunami && !tsunamiAvailable) {
      return _show(SeismicView.live, SeismicViewReason.holdExpired);
    }
    final pending = _pending;
    if (pending == null || isHolding) return false;
    if (world.alertsLive || world.shakeActive) return false;
    if (_view != SeismicView.live && pending == SeismicView.information) {
      // Waiting information only applies from the live view (rule 14);
      // from the tsunami view it waits for the bulletin to clear.
      if (_view == SeismicView.tsunami && world.tsunamiActive) return false;
    }
    final reason = _holdUntil != null
        ? SeismicViewReason.holdExpired
        : SeismicViewReason.alertsEnded;
    _holdUntil = null;
    return _show(pending, reason);
  }
}
