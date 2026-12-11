import '../../core/cwa_intensity_prediction.dart';
import '../../core/intensity_calculator.dart';
import '../../core/intensity_class.dart';
import '../../models/intensity_theme.dart';
import '../../models/unified_event_presentation.dart';
import '../../models/unified_quake_data.dart';
import '../../services/native_eew_shindo.dart';
import '../map/ka_shindo_marker_style.dart';
import 'unified_intensity_badge_style.dart';

typedef MobileEewLocalDisplay = ({String label, String value, int accent});

MobileEewLocalDisplay mobileEewLocalDisplay(
  UnifiedQuakeData event, {
  required String? region,
  required double? latitude,
  required double? longitude,
  required double? intensity,
}) {
  final missingAccent = unifiedIntensityClassColor('gray').toARGB32();
  if (region != null && event.source == 'cwaEew') {
    final rank = cwaForecastForEvent(event)?.townRanks[region];
    return (
      label: '本地预估震度',
      value: rank == null ? '—' : CwaIntensityPrediction.labels[rank],
      accent: rank == null
          ? missingAccent
          : KaShindoMarkerStyle.colorForLevel(
              CwaIntensityPrediction.markerLevels[rank],
            ).toARGB32(),
    );
  }
  if (region != null && event.source == 'jmaEew') {
    final reported = NativeEewShindo.jmaReportedRank(event.warnArea, region);
    const jmaGrades = ['0', '1', '2', '3', '4', '5-', '5+', '6-', '6+', '7'];
    String? grade = reported == null ? null : jmaGrades[reported];
    if (grade == null &&
        !event.isAssumption &&
        event.magnitude.isFinite &&
        event.magnitude > 0 &&
        event.depth >= 0 &&
        event.depth <= IntensityCalculator.maxJmaShindoPredictionDepthKm &&
        event.lat?.isFinite == true &&
        event.lng?.isFinite == true &&
        latitude != null &&
        longitude != null) {
      final value = IntensityCalculator.calcJmaShindo(
        event.magnitude,
        event.depth,
        event.lat!,
        event.lng!,
        latitude,
        longitude,
      );
      if (value.isFinite) grade = IntensityCalculator.getJmaShindoLevel(value);
    }
    const jmaClassValues = [0.0, 1.0, 2.0, 3.0, 4.0, 5.0, 5.5, 6.0, 6.5, 7.0];
    return (
      label: '本地预估震度',
      value: grade ?? '—',
      accent: grade == null
          ? missingAccent
          : unifiedIntensityClassColor(
              intensityClassName(
                jmaClassValues[jmaGrades.indexOf(grade)],
                useShindo: true,
              ),
            ).toARGB32(),
    );
  }
  return (
    label: '本地预估烈度',
    value: intensity?.toStringAsFixed(0) ?? '—',
    accent: intensity == null
        ? missingAccent
        : IntensityTheme.getColor(intensity).toARGB32(),
  );
}

class MobileEewCardPresentation {
  MobileEewCardPresentation(UnifiedQuakeData event)
    : this._(event, UnifiedEventPresentation.fromEvent(event));

  MobileEewCardPresentation._(UnifiedQuakeData event, this._presentation)
    : _title = _cardTitle(event, _presentation),
      _badge = _maximumBadge(event, _presentation),
      _accent = unifiedIntensityBadgeColor(event).toARGB32(),
      _depthOverride = _overrideDepth(event),
      _parameters = event.source == 'sasmex'
          ? const ['']
          : _presentation.secondaryText.split('  ·  ');

  final UnifiedEventPresentation _presentation;
  final String _title;
  final ({String label, String value}) _badge;
  final int _accent;
  final String? _depthOverride;
  final List<String> _parameters;
  static final _depthLabel = RegExp(r'^(?:深度|深さ)\s*[:：]?\s*');

  static String _cardTitle(
    UnifiedQuakeData event,
    UnifiedEventPresentation presentation,
  ) {
    final report = event.reportNumText.trim();
    return switch (event.source) {
      // Match the concise subtitle title so the narrow EEW card header does not
      // wrap or overflow.
      'sa' =>
        report.isEmpty ? '美国ShakeAlert地震预警' : '美国ShakeAlert地震预警 $report',
      // The intensity badge already labels estimated maximum intensity; keep
      // the card header compact and single-line.
      'iclEew' => () {
        final compactReport = report
            .replaceFirst(RegExp(r'[（(]烈度估算[）)]$'), '')
            .trim();
        return compactReport.isEmpty
            ? '高新减灾所地震预警'
            : '高新减灾所地震预警 $compactReport';
      }(),
      _ => presentation.title,
    };
  }

  static String? _overrideDepth(UnifiedQuakeData event) {
    if (event.source == 'globalQuakeEew') {
      return event.depth >= 0 ? '${event.depth.toStringAsFixed(0)}km' : '—';
    }
    if (event.source != 'jmaEew' && event.depthText.contains('ごく浅い')) {
      return event.depth >= 0 ? '${event.depth.toInt()}km' : '--';
    }
    return null;
  }

  static ({String label, String value}) _maximumBadge(
    UnifiedQuakeData event,
    UnifiedEventPresentation presentation,
  ) {
    final badge = unifiedIntensityBadgeText(event, presentation);
    final label = switch (badge.label) {
      '震度' => '最大震度',
      '烈度' when _adapterEstimatedIntensity(event) => '预估最大烈度',
      '烈度' => '最大烈度',
      '预估震度' => '预估最大震度',
      '预估烈度' => '预估最大烈度',
      _ => badge.label,
    };
    return (label: label, value: badge.value);
  }

  static bool _adapterEstimatedIntensity(UnifiedQuakeData event) {
    if (event.source == 'iclEew') {
      return event.reportNumText.endsWith('（烈度估算）');
    }
    final raw = event.sourcePayload;
    // FAN can fill maxIntensity before the shared badge sees the event.
    return event.origin == 1 &&
        const {
          'ceaEew',
          'scEew',
          'fjEew',
          'kmaEew',
          'sa',
        }.contains(event.source) &&
        raw != null &&
        double.tryParse(event.maxIntensity) != null &&
        int.tryParse('${raw['maxIntensity']}') == null &&
        double.tryParse('${raw['epiIntensity']}') == null;
  }

  Map<String, Object?> frame({
    required MobileEewLocalDisplay local,
    required int? sCountdown,
  }) {
    final parameters = _parameters.first;
    final hasMagnitude = parameters.startsWith('M');
    return {
      'title': _title,
      'place': _presentation.primaryText,
      'magnitude': hasMagnitude ? parameters : '',
      'depth': _parameters.length == 2
          ? _depthOverride ?? _parameters.last.replaceFirst(_depthLabel, '')
          : '',
      'parameters': hasMagnitude ? '' : parameters,
      if (_presentation.sasmexStatus case final status?) ...{
        'sasmexType': status.type,
        'sasmexSeverity': status.severity,
      },
      'maximumLabel': _badge.label,
      'maximum': _badge.value.trim().isEmpty ? '—' : _badge.value,
      'accent': _accent,
      'localLabel': local.label,
      'local': local.value,
      'localAccent': local.accent,
      'time': _presentation.timeText,
      'countdown': sCountdown == null
          ? '—'
          : '${(sCountdown ~/ 60).toString().padLeft(2, '0')}:'
                '${(sCountdown % 60).toString().padLeft(2, '0')}',
    };
  }
}
