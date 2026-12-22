import 'package:flutter/foundation.dart';

import '../models/jma_megaquake_advisory.dart';
import '../models/unified_quake_data.dart';
import '../providers/quake_provider.dart';

enum OtherInformationKind { megaquake, volcano }

/// One row of the "other information" list (plan 3-1): bulletins that are
/// not an earthquake and never go on the map. Opening one shows its text.
@immutable
class OtherInformationItem {
  const OtherInformationItem({
    required this.key,
    required this.kind,
    required this.title,
    required this.label,
    required this.color,
    this.subtitle = '',
    this.source = '',
    this.time,
    this.sections = const [],
    this.canceled = false,
  });

  final String key;
  final OtherInformationKind kind;
  final String title;

  /// Short status tag, e.g. 巨大地震注意 or 噴火警報.
  final String label;
  final int color;
  final String subtitle;
  final String source;
  final DateTime? time;

  /// Detail page body: (heading, text) pairs, empty ones skipped.
  final List<(String, String)> sections;
  final bool canceled;

  String get signature => '$key|$label|${time?.millisecondsSinceEpoch}|'
      '${sections.map((s) => s.$2.hashCode).join(',')}|$canceled';
}

OtherInformationItem otherInformationFromMegaquake(JmaMegaquakeAdvisory a) =>
    OtherInformationItem(
      key: 'megaquake:${a.family.name}:${a.eventId}',
      kind: OtherInformationKind.megaquake,
      title: a.displayTitle,
      label: a.keywordLabel.isEmpty ? a.telegramCode : a.keywordLabel,
      color: jmaMegaquakeKeywordColor(a.keyword).toARGB32(),
      subtitle: a.headline,
      source: a.sourceLabel,
      time: a.reportTime,
      canceled: a.isCanceled,
      sections: [
        ('', a.headline),
        ('', a.bodyText),
        ('次回発表', a.nextAdvisory),
      ],
    );

OtherInformationItem? otherInformationFromVolcano(UnifiedQuakeData event) {
  final v = event.volcanoEvent;
  if (v == null) return null;
  return OtherInformationItem(
    key: 'volcano:${event.source}:${event.eventId}',
    kind: OtherInformationKind.volcano,
    title: v.volcanoName.isEmpty ? v.title : '${v.volcanoName} ${v.title}',
    label: v.kindName.isEmpty ? v.infoTypeName : v.kindName,
    color: 0xFFE57373,
    subtitle: v.headline,
    source: v.publishingOffice,
    time: v.reportTime ?? event.reportTime,
    canceled: event.isCanceled,
    sections: [
      ('', v.headline),
      ('火山活動', v.activity),
      ('防災上の警戒事項', v.prevention),
      ('観測', v.observation),
      ('次回発表', v.nextAdvisory),
    ],
  );
}

/// Merges the megaquake service's bulletins in force and the volcano
/// bulletins seen this session (newest first). Shared by desktop and phone.
class OtherInformationList extends ValueNotifier<List<OtherInformationItem>> {
  OtherInformationList({
    required this._megaquake,
    required this._quake,
    this.retainVolcano = 20,
  }) : super(const []) {
    _megaquake.addListener(_sync);
    _quake.addListener(_onQuake);
    _sync();
    _known.addAll(value.map((i) => i.signature));
    _started = true;
  }

  bool _started = false;

  /// Bulletins that arrived after start-up and were not opened yet: marked
  /// new in the list (plan 5-2 / rule 17).
  final unseen = ValueNotifier<Set<String>>(const {});
  final _known = <String>{};

  void markSeen(OtherInformationItem item) {
    if (!unseen.value.contains(item.signature)) return;
    unseen.value = {...unseen.value}..remove(item.signature);
  }

  final ValueListenable<List<JmaMegaquakeAdvisory>> _megaquake;
  final QuakeProvider _quake;
  final int retainVolcano;
  final _volcano = <String, OtherInformationItem>{};
  int? _revision;

  void _onQuake() {
    if (_revision == _quake.unifiedMapRevision) return;
    _revision = _quake.unifiedMapRevision;
    _sync();
  }

  void _sync() {
    for (final event in _quake.unifiedEvents) {
      final item = otherInformationFromVolcano(event);
      if (item != null) _volcano[item.key] = item;
    }
    final volcano = _volcano.values.toList()..sort(_newestFirst);
    for (final old in volcano.skip(retainVolcano)) {
      _volcano.remove(old.key);
    }
    final next = [
      for (final a in _megaquake.value)
        if (a.isActive() && !a.isRoutineCommentary)
          otherInformationFromMegaquake(a),
      ...volcano.take(retainVolcano),
    ]..sort(_newestFirst);
    if (listEquals(
      next.map((i) => i.signature).toList(),
      value.map((i) => i.signature).toList(),
    )) {
      return;
    }
    value = List.unmodifiable(next);
    if (_started) {
      final fresh = [
        for (final i in next)
          if (_known.add(i.signature)) i.signature,
      ];
      if (fresh.isNotEmpty) unseen.value = {...unseen.value, ...fresh};
    }
  }

  static int _newestFirst(OtherInformationItem a, OtherInformationItem b) {
    final ta = a.time, tb = b.time;
    if (ta == null || tb == null) return ta == null ? 1 : -1;
    return tb.compareTo(ta);
  }

  @override
  void dispose() {
    _megaquake.removeListener(_sync);
    _quake.removeListener(_onQuake);
    unseen.dispose();
    super.dispose();
  }
}
