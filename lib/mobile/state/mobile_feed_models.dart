import '../../core/utils/quake_time.dart';
import '../../models/eew_event_group.dart';
import '../../models/jma_tsunami_list.dart';
import '../../models/quake_message.dart';
import '../../models/unified_quake_data.dart';

/// How loudly an active alert is presented on the live tab.
///
/// Order matters: lower index = more severe.
enum AlertLevel {
  /// EEW warning (警報) or tsunami warning / major warning.
  critical,

  /// EEW forecast (予報) or tsunami advisory (注意報).
  forecast,

  /// Cancelled EEW, still shown briefly so the cancel is seen.
  canceled,
}

/// Something happening now that needs a reaction. Shown only on the live tab.
sealed class MobileAlert {
  const MobileAlert();
  String get key;
  AlertLevel get level;
}

final class EewAlert extends MobileAlert {
  const EewAlert(this.event);
  final UnifiedQuakeData event;

  @override
  String get key => 'eew:${event.source}:${event.eventId}';

  @override
  AlertLevel get level => event.isCanceled
      ? AlertLevel.canceled
      : event.isWarn
      ? AlertLevel.critical
      : AlertLevel.forecast;
}

final class TsunamiAlert extends MobileAlert {
  const TsunamiAlert(this.group);
  final JmaTsunamiListGroup group;

  /// Grades the live tab treats as alerts. Everything else (forecast, none,
  /// station forecasts, observations) stays in the reports list only.
  static const alertGrades = {'majorWarning', 'warning', 'watch'};

  static bool isAlert(JmaTsunamiListGroup group) =>
      group.pinned && alertGrades.contains(group.grade);

  @override
  String get key => 'tsunami:${group.key}';

  @override
  AlertLevel get level =>
      group.grade == 'watch' ? AlertLevel.forecast : AlertLevel.critical;
}

/// Something that already happened and can be read at leisure.
sealed class MobileReport {
  const MobileReport();

  /// Stable per event (not per revision) so lists keep scroll position.
  String get key;

  /// Filter bucket, e.g. `jmaEqlist`, `tsunami`, `volcano`, `eew`.
  String get bucket;

  /// Instant used for ordering, UTC.
  DateTime get instant;

  /// Identity of the current revision; changes when the report is updated.
  Object get revision;
}

/// A catalog entry (EqlistManager list: JMA, CENC, USGS, CWA, ...).
final class CatalogReport extends MobileReport {
  const CatalogReport(this.message, this.bucket);
  final QuakeMessage message;

  @override
  final String bucket;

  @override
  String get key => 'catalog:${message.source.name}:${message.eventId}';

  @override
  DateTime get instant => QuakeTime.eventInstantUtc(message);

  @override
  Object get revision => message;
}

/// A live information bulletin (earthquake information, volcano bulletin,
/// long-period ground motion, ...), i.e. a non-EEW entry of the live list.
final class LiveInfoReport extends MobileReport {
  const LiveInfoReport(this.event);
  final UnifiedQuakeData event;

  @override
  String get bucket => event.isVolcanoEvent ? 'volcano' : 'info';

  @override
  String get key => 'info:${event.source}:${event.eventId}';

  @override
  DateTime get instant => event.originTime != null
      ? QuakeTime.unifiedInstantUtc(event)
      : (event.reportTime ?? event.arrivedAt ?? DateTime.now()).toUtc();

  @override
  Object get revision => event;
}

/// A tsunami bulletin group (JMA or international).
final class TsunamiReport extends MobileReport {
  const TsunamiReport(this.group);
  final JmaTsunamiListGroup group;

  @override
  String get bucket => 'tsunami';

  @override
  String get key => 'tsunami:${group.key}';

  @override
  DateTime get instant => parseReportInstant(group.reportTime, group.timeZone);

  @override
  Object get revision => group;
}

/// An EEW that has ended. Kept so an alert "moves" into the reports list.
final class EndedEewReport extends MobileReport {
  const EndedEewReport(this.group);
  final EewEventGroup group;
  UnifiedQuakeData get latest => group.latest;

  @override
  String get bucket => 'eew';

  @override
  String get key => 'eew:${latest.source}:${group.eventId}';

  @override
  DateTime get instant => latest.originTime != null
      ? QuakeTime.unifiedInstantUtc(latest)
      : group.firstArrivedAt.toUtc();

  @override
  Object get revision => latest;
}

/// Parses a bulletin time that is either ISO-8601 with offset or a wall
/// clock in [timeZoneHours]. Unparseable values sort last.
DateTime parseReportInstant(String value, int timeZoneHours) {
  final text = value.trim().replaceAll('/', '-');
  final parsed = DateTime.tryParse(text);
  if (parsed == null) {
    return DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
  }
  final hasOffset = RegExp(r'(Z|[+-]\d\d:?\d\d)$').hasMatch(text);
  if (hasOffset) return parsed.toUtc();
  return QuakeTime.wallClockToUtc(parsed, Duration(hours: timeZoneHours));
}
