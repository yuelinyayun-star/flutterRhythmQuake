import 'dart:async';

import '../core/utils/jian_cea_eew.dart';
import '../models/unified_quake_data.dart';

/// The service's existing hosted notification callback scheduler. The Android
/// entry point still uses this implementation; tests can replace its device
/// callback without starting a Flutter background service or OS notification.
final class HostedNotificationSchedule {
  final Future<void> Function(UnifiedQuakeData) notifyAcceptedEvent;
  final pendingEewNotifications = <String, Timer>{};
  final eewWarnStates = <String, bool>{};

  HostedNotificationSchedule(this.notifyAcceptedEvent);

  void sendUnifiedEvent(UnifiedQuakeData event, bool isUpdate) {
    if (event.isHistory || event.isSnapshot) return;
    if (!event.isEew) {
      if (!isUpdate) unawaited(notifyAcceptedEvent(event));
      return;
    }

    final key = '${event.source}|${event.eventId}';
    final warn = effectiveEewWarn(event);
    final warnUpgrade = warn && eewWarnStates[key] != true;
    eewWarnStates[key] = warn;
    if (eewWarnStates.length > 100) {
      eewWarnStates.remove(eewWarnStates.keys.first);
    }
    pendingEewNotifications.remove(key)?.cancel();
    if (!isUpdate || event.isFinal || event.isCanceled || warnUpgrade) {
      unawaited(notifyAcceptedEvent(event));
    } else {
      pendingEewNotifications[key] = Timer(
        const Duration(milliseconds: 300),
        () {
          pendingEewNotifications.remove(key);
          unawaited(notifyAcceptedEvent(event));
        },
      );
    }
  }

  void cancelPending() {
    for (final timer in pendingEewNotifications.values) {
      timer.cancel();
    }
  }
}
