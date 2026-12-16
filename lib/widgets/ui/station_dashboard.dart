import 'map_backdrop_cache.dart';
import 'package:flutter/material.dart';
import 'dart:ui';
import 'dart:typed_data';
import '../../services/sources/seisjs_service.dart';
import '../../services/sources/nied_monitor.dart';
import '../../services/sources/shake_detection_service.dart';
import '../../services/sources/jp_shindo_scale.dart';
import '../../services/sources/cwa_station_service.dart';
import '../../services/sources/kma_monitor.dart';
import '../../services/sources/palert_service.dart';
import '../../models/snet_station.dart';
import '../../core/intensity_calculator.dart';
import '../../core/app_edition.dart';
import '../map/ka_shindo_marker_style.dart';
import 'ui_scale.dart';

@visibleForTesting
String tremDashboardShindoLabel(num instShindo) {
  final level = CwaStationService.gridLevelFromInstShindo(instShindo);
  if (level < 0) return '--';
  const labels = ['0', '1', '2', '3', '4', '5-', '5+', '6-', '6+', '7'];
  final index = JpShindoScale.jmaIndexFromKanameishiLevel(level);
  return labels[index.clamp(0, labels.length - 1)];
}

SeisJsStation? selectSeisJsCurrentMaxStation(Iterable<SeisJsStation> stations) {
  SeisJsStation? selected;
  var maxIntensity = double.negativeInfinity;
  for (final station in stations) {
    final intensity = station.intensity;
    if (!intensity.isFinite || intensity <= maxIntensity) continue;
    maxIntensity = intensity;
    selected = station;
  }
  return selected;
}

List<SnetTopStation> selectSnetSidebarTopStations(
  Iterable<SnetStation> stations,
) {
  // Keep only the five candidates, and read each mutable station value once.
  // The original descending double order (including signed zero) and code tie
  // break are preserved without sorting or copying the complete station list.
  final top = List<SnetStation?>.filled(5, null);
  final values = Float64List(5);
  var count = 0;
  for (final station in stations) {
    if (!station.isActive || station.level < 0) continue;
    final value = station.shindo;
    if (!value.isFinite) continue;
    var index = 0;
    while (index < count) {
      final order = value.compareTo(values[index]);
      if (order > 0 ||
          (order == 0 && station.code.compareTo(top[index]!.code) < 0)) {
        break;
      }
      index++;
    }
    if (index == 5) continue;
    if (count < 5) count++;
    for (var j = count - 1; j > index; j--) {
      top[j] = top[j - 1];
      values[j] = values[j - 1];
    }
    top[index] = station;
    values[index] = value;
  }
  if (count == 0 || JpShindoScale.jmaIndexFromShindo(values[0]) <= 0) {
    return const <SnetTopStation>[];
  }

  return List<SnetTopStation>.generate(
    count,
    (i) => SnetTopStation(
      code: top[i]!.code,
      shindo: values[i],
      jmaIndex: JpShindoScale.jmaIndexFromShindo(values[i]),
    ),
    growable: false,
  );
}

class SnetTopStation {
  final String code;
  final double shindo;
  final int jmaIndex;
  const SnetTopStation({
    required this.code,
    required this.shindo,
    required this.jmaIndex,
  });
}

class LpgmTopStation {
  final String code;
  final double sva;
  final int lpgmClass;
  const LpgmTopStation({
    required this.code,
    required this.sva,
    required this.lpgmClass,
  });
}

class NiedDetectSummary {
  final String stage;
  final int weakCount;
  final int detectedCount;
  final int strongCount;
  final int maxShindo;
  final int visualGridCount;
  final List<DetectedStationEntry> detectedStations;
  final List<NiedDetectVisualArea> visualAreas;
  const NiedDetectSummary({
    required this.stage,
    required this.weakCount,
    required this.detectedCount,
    required this.strongCount,
    required this.maxShindo,
    this.visualGridCount = 0,
    this.detectedStations = const [],
    this.visualAreas = const [],
  });
}

class NiedDetectVisualArea {
  final String name;
  /// Full JMA rank index: 0..9, including separate 5-/5+/6-/6+/7.
  final int jmaShindo;

  const NiedDetectVisualArea({required this.name, required this.jmaShindo});
}

class NiedObservationFooter extends StatelessWidget {
  const NiedObservationFooter({super.key, required this.data, required this.scale});

  final StationSummaryData data;
  final double scale;

  String _format(double? value) {
    if (value == null) return '--';
    return value.toStringAsFixed(value > 0 && value < 0.001 ? 4 : 3);
  }

  @override
  Widget build(BuildContext context) {
    final (pga, pgv, pgd) = data.niedMotion;
    final sva = data.lpgmMaxSva;
    final level = data.lpgmMaxClass;
    final style = DefaultTextStyle.of(context).style.copyWith(
      color: Colors.white.withValues(alpha: 0.9),
      fontSize: 11.5 * scale,
      fontWeight: FontWeight.w600,
      fontFeatures: const [FontFeature.tabularFigures()],
      height: 1.22,
    );
    // Reserve each column's full formatted range even when a layer is missing.
    // The outer scale then depends only on the available width and font.
    Widget pair(String widthSample, String top, [String? bottom]) {
      final width = TextPainter.computeWidth(
        text: TextSpan(text: widthSample, style: style),
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
      );
      return SizedBox(
        width: width.ceilToDouble(),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(top, style: style, maxLines: 1),
            if (bottom != null) Text(bottom, style: style, maxLines: 1),
          ],
        ),
      );
    }

    final phone = UiScale.isPhone(context);
    final gap = SizedBox(width: (phone ? 5 : 10) * scale);
    return Padding(
      padding: EdgeInsets.symmetric(
        horizontal: (phone ? 0 : 8) * scale,
        vertical: 6 * scale,
      ),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        alignment: Alignment.centerLeft,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            pair(
              'SVA：1000.000',
              'SVA：${sva != null && sva > 0 ? sva.toStringAsFixed(3) : '--'}',
              'LPGM：${level != null && level >= 0 ? level : '--'}',
            ),
            gap,
            pair('PGA：1000.000', 'PGA：${_format(pga)}', 'PGV：${_format(pgv)}'),
            gap,
            pair('PGD：0.0000', 'PGD：${_format(pgd)}'),
          ],
        ),
      ),
    );
  }
}

class StationSummaryData {
  String? preparedUiSignature;
  String? preparedDetectUiSignature;
  String? processingIsolate;
  SeisJsStation? seisJsStation;
  SeisJsStation? seisJsMaxStation;
  NiedStation? niedMaxStation;
  NiedMotionPeaks niedMotion = noNiedMotion;
  CwaStation? treaMaxStation;
  KmaStation? kmaMaxStation;
  PAlertStation? pAlertMaxStation;
  DateTime? snetWindowStart;
  DateTime? snetWindowEnd;
  List<SnetTopStation> snetTopStations = const [];
  NiedDetectSummary? niedDetect;
  DateTime? lpgmTime;
  double? lpgmMaxSva;
  int? lpgmMaxClass;
  List<LpgmTopStation> lpgmTopStations = const [];
}

class StationDashboard extends StatelessWidget {
  final StationSummaryData data;
  final bool phoneMode;

  const StationDashboard({
    super.key,
    required this.data,
    this.phoneMode = false,
  });

  double _scale(BuildContext c) {
    if (phoneMode) return 1;
    return UiScale.compact(c);
  }

  double _s(double v, BuildContext c) => v * _scale(c);

  double _widthScale(BuildContext c) => UiScale.sidePanelWidthScale(c);

  double _ws(double v, BuildContext c) => v * _widthScale(c);

  double _combinedWidth(BuildContext c) =>
      _ws(3.0 * 75.0 + 2.0 * 1.0 + 6.0 + 1.0, c);

  @override
  Widget build(BuildContext context) {
    if (phoneMode) {
      // The six cards occupy separate rectangles and use the same filter.
      return BackdropGroup(
        child: Column(
          children: [
            Expanded(child: _buildTopMaxSection(context)),
            Expanded(child: _buildBottomMaxSection(context)),
          ],
        ),
      );
    }
    return Positioned(
      top: UiScale.topBarHeight(context) + _s(phoneMode ? 8 : 12, context),
      left: phoneMode ? _s(10, context) : null,
      right: phoneMode ? null : _s(20, context),
      child: RepaintBoundary(
        child: ClipRRect(
          borderRadius: BorderRadius.circular(_s(10, context)),
          child: CachedMapBackdropFilter.grouped(
            filter: ImageFilter.blur(sigmaX: 8, sigmaY: 8),
            child: Container(
              width: _combinedWidth(context),
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.45),
                borderRadius: BorderRadius.circular(_s(10, context)),
                border: Border.all(
                  color: Colors.white12,
                  width: _s(0.5, context),
                ),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _buildTopMaxSection(context),
                  _buildBottomMaxSection(context),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildTopMaxSection(BuildContext context) {
    return _maxSection(context, [
      _maxCard(
        context,
        'NIED',
        '当前最大震度',
        _niedMaxLabel(data.niedMaxStation),
        const Color(0xFF00DC8C),
        valueColor: _niedMaxColor(),
        useShindo: true,
      ),
      if (!phoneMode)
        Container(
          width: _ws(1, context),
          height: _s(30, context),
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.35),
          ),
        ),
      _maxCard(
        context,
        'S-net',
        '当前最大震度',
        _snetMaxLabel(),
        const Color(0xFF00E5FF),
        valueColor: _snetMaxColor(),
        useShindo: true,
      ),
      if (!phoneMode)
        Container(
          width: _ws(1, context),
          height: _s(30, context),
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.35),
          ),
        ),
      _maxCard(
        context,
        'KMA',
        '当前最大烈度',
        data.kmaMaxStation?.heldIntensity != null &&
                data.kmaMaxStation!.heldIntensity >= 0
            ? data.kmaMaxStation!.heldIntensity.toString()
            : '--',
        const Color(0xFFE67E22),
        valueColor: _csisValueColor(data.kmaMaxStation?.heldIntensity),
      ),
    ]);
  }

  Widget _buildBottomMaxSection(BuildContext context) {
    return _maxSection(context, [
      _maxCard(
        context,
        'SeisJS',
        '当前最大烈度',
        data.seisJsMaxStation != null
            ? data.seisJsMaxStation!.intensity.round().toString()
            : '--',
        const Color(0xFFFF9142),
        valueColor: _csisValueColor(data.seisJsMaxStation?.intensity.round()),
      ),
      if (!phoneMode)
        Container(
          width: _ws(1, context),
          height: _s(30, context),
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.35),
          ),
        ),
      _maxCard(
        context,
        'TREM',
        '当前最大震度',
        data.treaMaxStation?.currentIntensity != null &&
                data.treaMaxStation!.currentIntensity >= 0
            ? tremDashboardShindoLabel(data.treaMaxStation!.currentIntensity)
            : '--',
        const Color(0xFF1ABC9C),
        valueColor: _tremMaxColor(),
        useShindo: true,
      ),
      if (!phoneMode && AppEdition.hasPAlertStations)
        Container(
          width: _ws(1, context),
          height: _s(30, context),
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.35),
          ),
        ),
      if (AppEdition.hasPAlertStations)
        _maxCard(
          context,
          'P-Alert',
          '当前最大震度',
          data.pAlertMaxStation?.shindoLabel ?? '--',
          const Color(0xFFE74C3C),
          valueColor: _pAlertMaxColor(),
          useShindo: true,
        ),
    ]);
  }

  Widget _maxSection(BuildContext context, List<Widget> children) {
    if (!phoneMode) {
      return Padding(
        padding: EdgeInsets.symmetric(
          horizontal: _ws(3, context),
          vertical: _s(5, context),
        ),
        child: Row(children: children),
      );
    }
    return Column(
      children: [
        for (final child in children)
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 3),
              child: RepaintBoundary(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: BackdropFilter.grouped(
                    filter: ImageFilter.blur(sigmaX: 8, sigmaY: 8),
                    child: Container(
                      width: double.infinity,
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: .45),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: Colors.white12, width: .5),
                      ),
                      child: FittedBox(fit: BoxFit.scaleDown, child: child),
                    ),
                  ),
                ),
              ),
            ),
          ),
        // Keep each phone frame in its original slot when a source is hidden.
        for (var i = children.length; i < 3; i++)
          const Expanded(child: SizedBox.shrink()),
      ],
    );
  }

  Widget _maxCard(
    BuildContext context,
    String source,
    String label,
    String value,
    Color accent, {
    Color? valueColor,
    bool useShindo = false,
  }) {
    final valueStyle = TextStyle(
      color: valueColor ?? Colors.white.withValues(alpha: 0.9),
      fontSize: phoneMode ? 18 : _s(14, context),
      fontWeight: FontWeight.w800,
      height: 1.0,
    );
    return Container(
      key: ValueKey('station-max-$source'),
      width: _ws(75, context),
      padding: EdgeInsets.symmetric(
        vertical: _s(2, context),
        horizontal: _ws(4, context),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            source,
            style: TextStyle(
              color: accent,
              fontSize: phoneMode ? 10 : _s(8, context),
              height: phoneMode ? 1 : null,
              fontWeight: FontWeight.w700,
              letterSpacing: 0,
            ),
          ),
          SizedBox(height: _s(2, context)),
          Container(
            width: _s(12, context),
            height: _s(1, context),
            decoration: BoxDecoration(
              color: accent.withValues(alpha: 0.75),
              borderRadius: BorderRadius.circular(_s(1, context)),
            ),
          ),
          SizedBox(height: _s(2, context)),
          Text(
            label,
            style: TextStyle(
              color: Colors.white38,
              fontSize: phoneMode ? 8 : _s(6, context),
              height: phoneMode ? 1 : null,
            ),
          ),
          SizedBox(height: _s(1, context)),
          _buildMaxValue(value, valueStyle, useShindo: useShindo),
        ],
      ),
    );
  }

  Widget _buildMaxValue(
    String value,
    TextStyle style, {
    required bool useShindo,
  }) {
    final hasSuffix =
        useShindo &&
        value.length == 2 &&
        (value[0] == '5' || value[0] == '6') &&
        (value[1] == '+' || value[1] == '-');
    if (!hasSuffix) return Text(value, style: style);
    return Semantics(
      label: value,
      excludeSemantics: true,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        textDirection: TextDirection.ltr,
        children: [
          Text(value[0], style: style),
          Text(
            value[1],
            style: style.copyWith(fontSize: style.fontSize! * .55),
          ),
        ],
      ),
    );
  }

  String _niedMaxLabel(NiedStation? station) {
    if (station == null || station.level < 0) return '--';
    const labels = ['0', '1', '2', '3', '4', '5-', '5+', '6-', '6+', '7'];
    final idx = JpShindoScale.jmaIndexFromKanameishiLevel(station.level);
    return labels[idx.clamp(0, labels.length - 1).toInt()];
  }

  String _snetMaxLabel() {
    if (data.snetTopStations.isEmpty) return '--';
    const labels = ['0', '1', '2', '3', '4', '5-', '5+', '6-', '6+', '7'];
    final idx = data.snetTopStations.first.jmaIndex;
    return labels[idx.clamp(0, labels.length - 1)];
  }

  Color? _niedMaxColor() {
    final station = data.niedMaxStation;
    if (station == null || station.level < 0) return null;
    final shindo = JpShindoScale.rawShindoFromKanameishiLevel(station.level);
    return Color(IntensityCalculator.getJmaShindoColor(shindo));
  }

  Color? _snetMaxColor() {
    if (data.snetTopStations.isEmpty) return null;
    final idx = data.snetTopStations.first.jmaIndex;
    return _jmaIndexValueColor(idx);
  }

  Color? _tremMaxColor() {
    final station = data.treaMaxStation;
    if (station == null || station.currentIntensity < 0) return null;
    final level = CwaStationService.gridLevelFromInstShindo(
      station.currentIntensity,
    );
    final shindo = JpShindoScale.rawShindoFromKanameishiLevel(level);
    return _jmaNumberValueColor(shindo);
  }

  Color? _pAlertMaxColor() {
    final station = data.pAlertMaxStation;
    if (station == null || station.gridLevel < 0) return null;
    return KaShindoMarkerStyle.colorForLevel(station.gridLevel);
  }

  Color? _jmaNumberValueColor(num? value) {
    if (value == null || value < 0) return null;
    final shindo = value.toDouble();
    return Color(IntensityCalculator.getJmaShindoColor(shindo));
  }

  Color? _jmaIndexValueColor(int idx) {
    if (idx < 0) return null;
    const shindoByIndex = [0.0, 1.0, 2.0, 3.0, 4.0, 4.5, 5.0, 5.5, 6.0, 6.5];
    return Color(
      IntensityCalculator.getJmaShindoColor(
        shindoByIndex[idx.clamp(0, shindoByIndex.length - 1)],
      ),
    );
  }

  Color? _csisValueColor(num? value) {
    if (value == null || value < 0) return null;
    return Color(IntensityCalculator.getCsisColor(value.round()));
  }
}
