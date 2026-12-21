/// One shaking detection as reported by a station network (NIED, KMA, TREM,
/// P-Alert, ...). [level] is the network's detection level mapped onto
/// [ShakeLevel]; [regions] is the number of detected regions.
class ShakeDetection {
  const ShakeDetection({
    required this.id,
    required this.level,
    this.regions = 1,
  });

  final String id;
  final ShakeLevel level;
  final int regions;
}

/// KEVi's KyoshinEventLevel scale. The switch threshold defaults to
/// [ShakeLevel.medium] (about JMA intensity 1 or above), as in KEVi.
enum ShakeLevel { weaker, weak, medium, strong, stronger }

class ShakeDetectionChange {
  const ShakeDetectionChange({
    required this.detection,
    required this.isNew,
    required this.isLevelUp,
    required this.isRegionExpanded,
  });

  final ShakeDetection detection;
  final bool isNew;
  final bool isLevelUp;
  final bool isRegionExpanded;

  /// KEVi's tab switch: a new detection or a level increase at or above the
  /// threshold. Region expansion alone never switches.
  bool switchesView(ShakeLevel threshold) =>
      (isNew || isLevelUp) && detection.level.index >= threshold.index;
}

/// Port of KEVi's KyoshinEventStateTracker: remembers the last level and
/// region count of each detection, reports only new events, level increases
/// and region expansion, and forgets detections that disappeared.
class ShakeDetectionTracker {
  final _seen = <String, ShakeDetection>{};

  bool get isActive => _seen.isNotEmpty;

  List<ShakeDetectionChange> update(Iterable<ShakeDetection> current) {
    final changes = <ShakeDetectionChange>[];
    final ids = <String>{};
    for (final detection in current) {
      ids.add(detection.id);
      final previous = _seen[detection.id];
      final isNew = previous == null;
      final isLevelUp =
          previous != null && detection.level.index > previous.level.index;
      final isRegionExpanded =
          previous != null && detection.regions > previous.regions;
      if (isNew || isLevelUp || isRegionExpanded) {
        changes.add(
          ShakeDetectionChange(
            detection: detection,
            isNew: isNew,
            isLevelUp: isLevelUp,
            isRegionExpanded: isRegionExpanded,
          ),
        );
      }
      // Keep the highest level seen so a dip and recovery is not a level-up.
      _seen[detection.id] =
          previous != null && previous.level.index > detection.level.index
          ? ShakeDetection(
              id: detection.id,
              level: previous.level,
              regions: detection.regions > previous.regions
                  ? detection.regions
                  : previous.regions,
            )
          : ShakeDetection(
              id: detection.id,
              level: detection.level,
              regions: previous != null && previous.regions > detection.regions
                  ? previous.regions
                  : detection.regions,
            );
    }
    _seen.removeWhere((id, _) => !ids.contains(id));
    return changes;
  }
}
