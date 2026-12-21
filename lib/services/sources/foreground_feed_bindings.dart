import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../core/utils/eew_cancellation.dart';
import '../../models/tsunami_message.dart';
import '../../models/unified_quake_data.dart';
import 'base_source.dart';
import 'chinaeew_icl_service.dart';
import 'fan_service.dart';
import 'fssn_service.dart';
import 'global_quake_service.dart';
import 'jian_icl_service.dart';
import 'kma_pews_eew_service.dart';
import 'p2pquake_service.dart';
import 'rhythm_jma_service.dart';
import 'sasmex_service.dart';
import 'source_manager.dart';
import 'wolfx_service.dart';

/// Capture broadcasts before post-frame connection. Only this provider waits
/// for history, filters and the event owner. Live delivery stays synchronous
/// with the listener once startup has completed.
class ForegroundFeedBindings {
  ForegroundFeedBindings({
    required this.onEvent,
    required this.onTsunami,
    required this.sameEew,
  });

  final void Function(UnifiedQuakeData, {required bool suppressEffects})
  onEvent;
  final bool Function(UnifiedQuakeData, UnifiedQuakeData) sameEew;
  final void Function(TsunamiMessage) onTsunami;
  // Keep even a stalled startup bounded. Leave headroom for ready and catalog
  // commands on the 256-entry worker. Prefer EEWs and tsunami bulletins.
  static const startupLimit = 128;
  final _pending = <({BaseSourceService source, Object message})>[];
  bool _ready = false;
  final _bound =
      Map<BaseSourceService, List<StreamSubscription<dynamic>>>.identity();
  bool _disposed = false;

  // Jian, WHEWS and NowQuake already have dedicated early bindings.
  Iterable<BaseSourceService> _sources(SourceManager manager) sync* {
    final feeds = <BaseSourceService?>[
      manager.getSource<WolfxService>(),
      manager.getSource<FanService>(),
      manager.getSource<FssnService>(),
      manager.getSource<P2PQuakeService>(),
      manager.getSource<GlobalQuakeService>(),
      manager.getSource<KmaPewsEewService>(),
      manager.getSource<RhythmKmaEewService>(),
      ...manager.getSources<RhythmJmaService>(),
      manager.getSource<SasmexService>(),
      manager.getSource<JianIclService>(),
      manager.getSource<ChinaEewIclService>(),
    ];
    yield* feeds.whereType<BaseSourceService>();
  }

  void bind(
    SourceManager manager, {
    required bool hosted,
    required bool ready,
  }) {
    if (_disposed) return;
    final active = Set<BaseSourceService>.identity();
    if (!hosted) active.addAll(_sources(manager));
    for (final old in _bound.keys.toList()) {
      if (!active.contains(old)) _cancel(old);
    }
    for (final source in active) {
      _bound.putIfAbsent(
        source,
        () => [
          source.onUnifiedEvent.listen((event) => _receive(source, event)),
          if (source is WolfxService ||
              source is P2PQuakeService ||
              source is FanService)
            source.onTsunamiEvent.listen((event) => _receive(source, event)),
        ],
      );
    }
    if (!ready || _ready) return;
    _ready = true;
    final backlog = _pending
        .where((item) => active.contains(item.source))
        .map((item) => item.message)
        .toList();
    _pending.clear();
    for (var i = 0; i < backlog.length && !_disposed; i++) {
      final message = backlog[i];
      // Keep all reports in order for history and admission. An EEW already
      // withdrawn before startup completes must not trigger a new alarm.
      Zone.current.runGuarded(() {
        final withdrawn =
            message is UnifiedQuakeData &&
            message.isEew &&
            !message.isCanceled &&
            backlog
                .skip(i + 1)
                .whereType<UnifiedQuakeData>()
                .any(
                  (next) =>
                      !next.isHistory &&
                      isEewCancellationTransition(message, next) &&
                      sameEew(message, next),
                );
        _deliver(message, suppressEffects: withdrawn);
      });
    }
  }

  void _receive(BaseSourceService source, Object message) {
    if (_disposed) return;
    if (_ready) {
      _deliver(message, suppressEffects: false);
      return;
    }
    _pending.add((source: source, message: message));
    if (_pending.length > startupLimit) {
      final dropped = _pending.removeAt(_evictionIndex());
      debugPrint(
        'ForegroundFeedBindings: startup buffer full, dropped ${dropped.message.runtimeType} from ${dropped.source.runtimeType}',
      );
    }
  }

  // Only on overflow. Keep the first and last live reports for each
  // explicit source identity when possible. Never query the event owner
  // here: it may still be loading history. Retained items stay in FIFO order.
  int _evictionIndex() {
    int? oldestLive;
    int? redundant;
    final previous = <(BaseSourceService, String, String), int>{};
    final repeated = <(BaseSourceService, String, String)>{};
    for (var i = 0; i < _pending.length; i++) {
      final item = _pending[i];
      final message = item.message;
      if (message is! UnifiedQuakeData) continue; // Tsunami
      if (!message.isEew || message.isHistory || message.isReplay ||
          message.isSnapshot) {
        return i;
      }
      if (message.isCanceled) continue;
      oldestLive ??= i;
      if (message.eventId.trim().isEmpty) continue;
      final key = (item.source, message.source, message.eventId);
      final prior = previous[key];
      if (prior != null && !repeated.add(key)) redundant ??= prior;
      previous[key] = i;
    }
    // Only withdrawals and tsunami messages left: retain the newest window.
    return redundant ?? oldestLive ?? 0;
  }

  void _deliver(Object message, {required bool suppressEffects}) {
    if (message is UnifiedQuakeData) {
      onEvent(message, suppressEffects: suppressEffects);
    } else {
      onTsunami(message as TsunamiMessage);
    }
  }

  void _cancel(BaseSourceService source) {
    _pending.removeWhere((item) => identical(item.source, source));
    for (final subscription in _bound.remove(source)!) {
      unawaited(subscription.cancel());
    }
  }

  void dispose() {
    _disposed = true;
    _pending.clear();
    for (final source in _bound.keys.toList()) {
      _cancel(source);
    }
  }
}
