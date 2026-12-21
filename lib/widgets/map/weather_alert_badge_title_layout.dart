import 'dart:math' as math;
import 'dart:ui';

typedef WeatherAlertBadgeTitleCell = ({String glyph, Rect bounds});

/// Lays out the name in the badge's existing top-right cell.
/// Three characters use one vertical column; four use two rows read
/// left-to-right, as in the road-icing, forest-fire and thunder-gust examples.
List<WeatherAlertBadgeTitleCell> layoutWeatherAlertBadgeTitle(
  List<String> glyphs,
  Rect bounds,
  double scale, {
  double gapRatio = .55,
}) {
  final count = glyphs.length;
  if (count < 3 || bounds.isEmpty) return const [];
  final desiredGap = gapRatio * scale;
  List<int> rows;
  if (count == 3) {
    rows = const [1, 1, 1];
  } else if (count == 4) {
    rows = const [2, 2];
  } else if (count == 5) {
    // A five-character name stays in two rows without isolating one glyph.
    rows = const [3, 2];
  } else if (glyphs.join() == '地质灾害气象风险') {
    // Keep the four compound words intact at small marker sizes.
    rows = const [2, 2, 2, 2];
  } else {
    // There is no single official template for arbitrary longer source
    // labels. Maximize usable glyph size without abbreviation or ellipsis.
    var bestColumns = 2;
    var bestCellSize = 0.0;
    for (var columns = 2; columns <= (count + 1) ~/ 2; columns++) {
      final rowCount = (count + columns - 1) ~/ columns;
      final gapX = math.min(desiredGap, bounds.width / (columns * 4));
      final gapY = math.min(desiredGap, bounds.height / (rowCount * 4));
      final cellSize = math.min(
        (bounds.width - gapX * (columns - 1)) / columns,
        (bounds.height - gapY * (rowCount - 1)) / rowCount,
      );
      if (cellSize > bestCellSize) {
        bestCellSize = cellSize;
        bestColumns = columns;
      }
    }
    final rowCount = (count + bestColumns - 1) ~/ bestColumns;
    rows = [
      for (var row = 0; row < rowCount; row++)
        count ~/ rowCount + (row < count % rowCount ? 1 : 0),
    ];
  }
  final columns = rows.reduce(math.max);
  final gapX = math.min(desiredGap, bounds.width / (columns * 4));
  final gapY = math.min(desiredGap, bounds.height / (rows.length * 4));
  final cellWidth = (bounds.width - gapX * (columns - 1)) / columns;
  final cellHeight = (bounds.height - gapY * (rows.length - 1)) / rows.length;
  final result = <WeatherAlertBadgeTitleCell>[];
  var index = 0;
  for (var row = 0; row < rows.length; row++) {
    final width = rows[row] * cellWidth + (rows[row] - 1) * gapX;
    final left = bounds.center.dx - width / 2;
    final top = bounds.top + row * (cellHeight + gapY);
    for (var col = 0; col < rows[row]; col++) {
      result.add((
        glyph: glyphs[index++],
        bounds: Rect.fromLTWH(
          left + col * (cellWidth + gapX),
          top,
          cellWidth,
          cellHeight,
        ),
      ));
    }
  }
  return result;
}
