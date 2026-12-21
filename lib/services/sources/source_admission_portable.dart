import '../../models/quake_message.dart';
import 'source_admission_interface.dart';
export 'source_admission_interface.dart' show SourceAdmission;

SourceAdmission openSourceAdmission() => _PortableAdmission();

// Platforms without station-core retain the existing QuakeMessage rules.
final class _PortableAdmission implements SourceAdmission {
  final _processedIds = <String, DateTime>{};

  @override
  bool accept(QuakeMessage event) {
    if (!event.isHistory && !event.isInfoEvent) {
      final id = event.eventId.trim();
      if (id.isNotEmpty) {
        final key = '${event.source.name}|$id|${event.reportNumber ?? -1}';
        if (_processedIds.containsKey(key)) return false;
        _processedIds[key] = DateTime.now();
      }
    }
    _processedIds.removeWhere(
      (key, time) => DateTime.now().difference(time).inHours > 1,
    );
    return true;
  }

  @override
  void close() => _processedIds.clear();
}
