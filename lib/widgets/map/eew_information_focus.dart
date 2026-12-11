import '../../models/unified_quake_data.dart';
import '../../services/native_camera_focus.dart';

/// Sends the original bulletin identifiers and the existing normalized review
/// state to the camera policy. List indices refer to the published snapshot.
({int index, Duration hold})? selectEewInformationFocus(
  List<UnifiedQuakeData> events,
  List<int> changedInformation,
) {
  if (changedInformation.isEmpty) return null;
  final eewSources = {
    for (final event in events)
      if (event.isEew && !event.isCanceled) event.source,
  };
  if (eewSources.isEmpty) return null;

  Map<String, Object?> describe(int index) {
    final event = events[index];
    final raw = event.sourcePayload;
    final issue = raw?['issue'];
    final report = raw?['report'];
    return {
      'index': index,
      'source': event.source,
      'title': event.titleText,
      'product': report is Map
          ? report['product']
          : raw?['product'] ?? raw?['telegram'] ?? raw?['telegramType'],
      'issueType': issue is Map ? issue['type'] : null,
      'review': event.reviewType,
      'canceled': event.isCanceled,
      'isJmaLpgm': event.isJmaLpgm,
      'time': (event.arrivedAt ?? event.reportTime ?? event.originTime)
          ?.microsecondsSinceEpoch,
    };
  }

  final result = NativeCameraFocus.prepare({
    'op': 'eewInformationFocus',
    'eewSources': eewSources.toList(),
    'reports': changedInformation.map(describe).toList(),
  }) as Map?;
  return result == null
      ? null
      : (
          index: result['index'] as int,
          hold: Duration(milliseconds: result['holdMs'] as int),
        );
}
