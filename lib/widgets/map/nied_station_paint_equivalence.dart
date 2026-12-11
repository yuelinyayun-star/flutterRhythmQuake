import '../../services/sources/jp_shindo_scale.dart';
import '../../services/sources/shake_detection_service.dart';
import 'nied_display_catalogue.dart';

/// NIED style-equivalent over all of its paint modes: zoom below/above the
/// numeric threshold, show-shindo-0 on/off, and information-focus dots. Low
/// levels 0..5 have distinct dot palette entries. Higher levels are either
/// the capped dot palette, or a JMA-colored dot / badge keyed by rank.
/// Preserve the separate zero/nonzero marker thresholds even if the JMA
/// mapping changes. Missing observations always paint as missing.
int niedStationGlyphKey(int level, bool missing) {
  if (missing) return -2;
  if (level < 6) return level;
  return (level < 8 ? 16 : 32) +
      JpShindoScale.jmaIndexFromKanameishiLevel(level);
}

final _glyphKeys = List<int>.generate(
  22,
  (i) => niedStationGlyphKey(i - 1, false),
  growable: false,
);

/// No hash collision or per-station point construction: an identical validated
/// catalogue guarantees the exact ordered IDs and point coordinates. The
/// compact pack is compared for paint only; its clock/active flags still
/// advance independently with every accepted authoritative frame.
bool sameNiedTypedStationPaint(NiedDisplayView before, NiedDisplayView next) {
  if (!identical(before.catalogue, next.catalogue) ||
      before.frame.generation != next.frame.generation ||
      before.length != next.length)
    return false;
  final a = before.frame, b = next.frame;
  for (var i = 0; i < next.length; i++) {
    final am = a.missingAt(i), bm = b.missingAt(i);
    if (am != bm) return false;
    if (!am && _glyphKeys[a.levelAt(i) + 1] != _glyphKeys[b.levelAt(i) + 1]) {
      return false;
    }
  }
  return true;
}

/// Uses the detected grid's actual three border colors. Raw levels and
/// intensities remain available to camera/summary code; iteration order is
/// retained for coincident polygons and the grid-centre focus callback.
bool sameNiedGridPaint(
  Map<String, NiedDetectionGridCell> before,
  Map<String, NiedDetectionGridCell> next,
) {
  if (identical(before, next)) return true;
  if (before.length != next.length) return false;
  int bucket(int level) => level <= 7 ? 0 : (level <= 13 ? 1 : 2);
  final a = before.entries.iterator;
  for (final b in next.entries) {
    if (!a.moveNext() ||
        a.current.key != b.key ||
        a.current.value.center != b.value.center ||
        bucket(a.current.value.level) != bucket(b.value.level))
      return false;
  }
  return true;
}
