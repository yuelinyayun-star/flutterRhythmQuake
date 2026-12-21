import 'package:flutter/material.dart';

import '../../models/cmt_catalog.dart';
import '../../models/unified_event_presentation.dart';
import '../../models/unified_quake_data.dart';
import '../../models/whews_catalog.dart';
import '../../services/quake_event_adapter.dart';
import '../../widgets/ui/unified_intensity_badge_style.dart';
import '../state/mobile_feed_models.dart';

/// Display fields for one report row. Built from the app's existing
/// presentation helpers; nothing here re-derives intensity or wording.
class ReportViewData {
  const ReportViewData({
    required this.sourceLabel,
    required this.title,
    required this.place,
    required this.detail,
    required this.time,
    required this.intensityLabel,
    required this.intensityValue,
    required this.color,
    this.magnitude,
    this.depth = '',
    this.event,
  });

  final String sourceLabel;
  final String title;
  final String place;
  final String detail;
  final String time;
  final String intensityLabel;
  final String intensityValue;
  final Color color;
  final double? magnitude;

  /// Depth as the desktop list writes it ("10km", "極浅"); empty if unknown.
  final String depth;

  /// Unified event for earthquake-type reports (null for tsunami).
  final UnifiedQuakeData? event;

  static final _cache = Expando<ReportViewData>();

  /// Cached per report revision, so list rebuilds are cheap.
  static ReportViewData of(MobileReport report) =>
      _cache[report.revision] ??= _build(report);

  static ReportViewData _build(MobileReport report) => switch (report) {
    CatalogReport(:final message, :final bucket) => _fromEvent(
      QuakeEventAdapter.catalogInfo(message, bucket),
      bucketLabel(bucket),
    ),
    LiveInfoReport(:final event) => _fromEvent(
      event,
      event.isVolcanoEvent ? '火山' : '情报',
    ),
    EndedEewReport(:final latest) => _fromEvent(latest, '预警记录'),
    TsunamiReport(:final group) => ReportViewData(
      sourceLabel: '海啸',
      title: group.label.isEmpty ? group.headline : group.label,
      place: group.headline,
      detail: [
        if (group.caption.isNotEmpty) group.caption,
        if (group.regionCount > 0) '${group.regionCount} 个${group.countLabel}',
      ].join(' · '),
      time: group.reportTime,
      intensityLabel: '',
      intensityValue: '',
      color: unifiedIntensityClassColor(group.className),
    ),
  };

  static ReportViewData _fromEvent(UnifiedQuakeData event, String label) {
    final p = UnifiedEventPresentation.fromEvent(event);
    final badge = unifiedIntensityBadgeText(event, p);
    return ReportViewData(
      sourceLabel: label,
      title: p.title,
      place: p.primaryText.isEmpty ? event.displayHypocenter : p.primaryText,
      detail: p.compactSecondaryText,
      time: p.timeText,
      intensityLabel: badge.label,
      intensityValue: badge.value,
      color: unifiedIntensityBadgeColor(event),
      magnitude: event.magnitude > 0 ? event.magnitude : null,
      depth: event.depth > 0
          ? '${event.depth.toStringAsFixed(0)}km'
          : event.depth == 0
          ? '極浅'
          : '',
      event: event,
    );
  }

  /// Magnitude colour of the desktop earthquake list.
  static Color magnitudeColor(double m) {
    if (m >= 7) return const Color(0xFFE74C3C);
    if (m >= 6) return const Color(0xFFE67E22);
    if (m >= 5) return const Color(0xFFEBC033);
    if (m >= 4) return const Color(0xFF2E9B5F);
    return const Color(0xFF4B7BB1);
  }

  /// Short label for a filter bucket, matching the desktop list's labels.
  static String bucketLabel(String bucket) {
    const fixed = {
      'eew': '预警记录',
      'info': '情报',
      'tsunami': '海啸',
      'volcano': '火山',
      'jmaEqlist': 'JMA',
      'cencEqlist': 'CENC',
      'usgsEqlist': 'USGS',
      'fssnEqlist': 'FSSN',
      'kmaEqlist': 'KMA',
      'cwaEqlist': 'CWA',
      'emscEqlist': 'EMSC',
    };
    if (fixed[bucket] case final label?) return label;
    if (cmtCatalogSources[bucket] case final source?) {
      return cmtCatalogLabel(source);
    }
    if (unifiedCatalogSources[bucket] case final source?) {
      return whewsCatalogLabel(source);
    }
    return bucket;
  }
}
