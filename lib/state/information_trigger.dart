import 'earthquake_information.dart';

/// Plan 5-1 #6, 5-2 and 5-3: which information fragments may switch the
/// seismic section to the information view. Selection itself is never
/// gated (KEVi: every new fragment selects its earthquake).
enum InformationTriggerKind {
  preliminary('震度速报'),
  hypocenter('震源情报'),
  hypocenterAndIntensity('震源・震度情报'),
  foreign('远地地震情报'),
  hypocenterUpdate('震源要素更新'),
  lpgm('长周期地震动观测情报');

  const InformationTriggerKind(this.label);
  final String label;
}

InformationTriggerKind? informationTriggerKind(InformationUpdate update) {
  if (isForeignInformation(update.event)) return InformationTriggerKind.foreign;
  return switch (update.kind) {
    InformationFragmentKind.preliminary => InformationTriggerKind.preliminary,
    InformationFragmentKind.hypocenter => InformationTriggerKind.hypocenter,
    InformationFragmentKind.hypocenterAndIntensity =>
      InformationTriggerKind.hypocenterAndIntensity,
    InformationFragmentKind.hypocenterUpdate =>
      InformationTriggerKind.hypocenterUpdate,
    InformationFragmentKind.lpgm => InformationTriggerKind.lpgm,
    InformationFragmentKind.cancel || InformationFragmentKind.other => null,
  };
}

/// Intensity in a source's own scale as a comparable number: JMA / CWA
/// shindo (5弱 = 5.0, 5強 = 5.5, 5- / 5+ alike), Chinese intensity and MMI
/// (Arabic or Roman numerals). Null when the text carries no intensity.
double? intensityRank(String? text) {
  final t = (text ?? '').trim();
  if (t.isEmpty || t == '-' || t == '?' || t == '不明') return null;
  const roman = {
    'XII': 12, 'XI': 11, 'X': 10, 'IX': 9, 'VIII': 8, 'VII': 7, //
    'VI': 6, 'V': 5, 'IV': 4, 'III': 3, 'II': 2, 'I': 1,
  };
  const romanGlyph = {
    'Ⅻ': 12, 'Ⅺ': 11, 'Ⅹ': 10, 'Ⅸ': 9, 'Ⅷ': 8, 'Ⅶ': 7, //
    'Ⅵ': 6, 'Ⅴ': 5, 'Ⅳ': 4, 'Ⅲ': 3, 'Ⅱ': 2, 'Ⅰ': 1,
  };
  for (final e in romanGlyph.entries) {
    if (t.startsWith(e.key)) return e.value.toDouble();
  }
  final upper = t.toUpperCase();
  for (final e in roman.entries) {
    if (upper == e.key) return e.value.toDouble();
  }
  final m = RegExp(r'(\d+(?:\.\d+)?)\s*([+\-弱強强])?').firstMatch(t);
  if (m == null) return null;
  var value = double.parse(m.group(1)!);
  switch (m.group(2)) {
    case '+' || '強' || '强':
      value += 0.5;
  }
  return value;
}

/// Per-source scale used by the threshold picker: shindo or 1–12.
bool usesShindoScale(String bucket) =>
    bucket == 'jmaEqlist' || bucket == 'cwaEqlist';

const shindoThresholds = ['1', '2', '3', '4', '5弱', '5強', '6弱', '6強', '7'];
const twelveLevelThresholds = [
  '1', '2', '3', '4', '5', '6', '7', '8', '9', '10', '11', '12', //
];

class InformationTriggerSettings {
  const InformationTriggerSettings({
    this.disabledKinds = const {},
    this.disabledSources = const {},
    this.minIntensity = const {},
    this.onlyOnIntensityChange = false,
    this.onlyOnIntensityRise = false,
  });

  /// Plan 5-2: each information type has a switch, default on.
  final Set<InformationTriggerKind> disabledKinds;

  /// Plan 5-3: each source (list bucket) has a switch, default on.
  final Set<String> disabledSources;

  /// Plan 5-3: per-source threshold in that source's own scale.
  final Map<String, String> minIntensity;

  /// KEVi's two options (plan 5-1 #6).
  final bool onlyOnIntensityChange;
  final bool onlyOnIntensityRise;

  InformationTriggerSettings copyWith({
    Set<InformationTriggerKind>? disabledKinds,
    Set<String>? disabledSources,
    Map<String, String>? minIntensity,
    bool? onlyOnIntensityChange,
    bool? onlyOnIntensityRise,
  }) => InformationTriggerSettings(
    disabledKinds: disabledKinds ?? this.disabledKinds,
    disabledSources: disabledSources ?? this.disabledSources,
    minIntensity: minIntensity ?? this.minIntensity,
    onlyOnIntensityChange: onlyOnIntensityChange ?? this.onlyOnIntensityChange,
    onlyOnIntensityRise: onlyOnIntensityRise ?? this.onlyOnIntensityRise,
  );

  /// Whether [update] may switch to the information view. [before] and
  /// [after] are the earthquake's assembled maximum intensity before and
  /// after this fragment.
  bool allows(InformationUpdate update, {String? before, String? after}) {
    final kind = informationTriggerKind(update);
    if (kind == null || disabledKinds.contains(kind)) return false;
    final bucket = update.key.$1;
    if (disabledSources.contains(bucket)) return false;
    final now = intensityRank(after ?? update.event.maxIntensity);
    final threshold = intensityRank(minIntensity[bucket]);
    if (threshold != null && (now == null || now < threshold)) return false;
    final old = intensityRank(before);
    if (onlyOnIntensityRise &&
        !(now != null && (old == null || now > old))) {
      return false;
    }
    if (onlyOnIntensityChange && now == old) return false;
    return true;
  }
}
