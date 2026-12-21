import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../../models/unified_quake_data.dart';

/// Proposed notification classes for phones, so users can tune each one in
/// the system settings.
///
/// NOT WIRED YET: posting lives in lib/services/background_service.dart
/// (`_show` always uses channel `rhythmquake_background`), which this UI
/// change may not modify. To adopt, background_service should create these
/// channels at init and pass `channelFor(event).androidDetails(...)` /
/// `darwinDetails` when posting. See the mobile redesign report.
enum MobileNotificationChannel {
  /// EEW warnings and tsunami warnings. Highest importance; on iOS a
  /// Time Sensitive notification (needs the time-sensitive entitlement).
  emergencyAlert(
    id: 'rq_emergency_alert',
    name: '紧急预警',
    description: '地震预警（警报）与海啸警报',
    importance: Importance.max,
    interruptionLevel: InterruptionLevel.timeSensitive,
  ),

  /// EEW forecasts and earthquake information.
  earthquakeReport(
    id: 'rq_earthquake_report',
    name: '地震情报',
    description: '地震预警（预报）、地震速报与目录更新',
    importance: Importance.high,
    interruptionLevel: InterruptionLevel.active,
  ),

  /// Tsunami information/advisories and volcano bulletins.
  tsunamiVolcano(
    id: 'rq_tsunami_volcano',
    name: '海啸与火山',
    description: '海啸注意报、海啸情报与火山情报',
    importance: Importance.high,
    interruptionLevel: InterruptionLevel.active,
  ),

  /// Connection and background-service state.
  systemStatus(
    id: 'rq_system_status',
    name: '系统状态',
    description: '数据源连接与后台运行状态',
    importance: Importance.low,
    interruptionLevel: InterruptionLevel.passive,
  );

  const MobileNotificationChannel({
    required this.id,
    required this.name,
    required this.description,
    required this.importance,
    required this.interruptionLevel,
  });

  final String id;
  final String name;
  final String description;
  final Importance importance;
  final InterruptionLevel interruptionLevel;

  AndroidNotificationChannel get androidChannel => AndroidNotificationChannel(
    id,
    name,
    description: description,
    importance: importance,
    enableVibration: this == emergencyAlert,
  );

  AndroidNotificationDetails androidDetails() => AndroidNotificationDetails(
    id,
    name,
    channelDescription: description,
    importance: importance,
    priority: switch (importance) {
      Importance.max => Priority.max,
      Importance.high => Priority.high,
      _ => Priority.low,
    },
    enableVibration: this == emergencyAlert,
    category: this == emergencyAlert
        ? AndroidNotificationCategory.alarm
        : AndroidNotificationCategory.event,
  );

  DarwinNotificationDetails get darwinDetails => DarwinNotificationDetails(
    presentAlert: true,
    presentSound: this != systemStatus,
    presentBadge: this != systemStatus,
    interruptionLevel: interruptionLevel,
  );

  /// Channel for an earthquake-type event.
  static MobileNotificationChannel forEvent(UnifiedQuakeData event) {
    if (event.isVolcanoEvent) return tsunamiVolcano;
    if (event.isEew && event.isWarn && !event.isCanceled) {
      return emergencyAlert;
    }
    return earthquakeReport;
  }

  /// Channel for a tsunami bulletin grade (`majorWarning`, `warning`,
  /// `watch`, `forecast`, ...).
  static MobileNotificationChannel forTsunamiGrade(String grade) =>
      grade == 'majorWarning' || grade == 'warning'
      ? emergencyAlert
      : tsunamiVolcano;
}
