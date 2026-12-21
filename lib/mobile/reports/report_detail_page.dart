import 'package:flutter/material.dart';

import '../../models/jma_tsunami_list.dart';
import '../../models/unified_quake_data.dart';
import '../components/mobile_glass.dart';
import '../state/mobile_feed_models.dart';
import 'report_actions.dart';
import 'report_view_data.dart';

/// Full-screen detail of one report.
///
/// No map is created here: the interactive map lives on the live tab
/// ("在即时地图中查看"), and the existing event renderer makes the static
/// image ("生成事件图").
class ReportDetailPage extends StatelessWidget {
  const ReportDetailPage({
    super.key,
    required this.report,
    this.actions = const MobileReportActions(),
  });

  final MobileReport report;
  final MobileReportActions actions;

  @override
  Widget build(BuildContext context) {
    final v = ReportViewData.of(report);
    final event = v.event;
    final canMap =
        actions.showOnMap != null && MobileReportActions.supportsMap(report);
    final canImage =
        actions.renderImage != null &&
        MobileReportActions.supportsImage(report);
    return Scaffold(
      backgroundColor: MobileColors.page,
      appBar: AppBar(
        backgroundColor: MobileColors.page,
        foregroundColor: MobileColors.textPrimary,
        elevation: 0,
        title: Text(v.sourceLabel, style: const TextStyle(fontSize: 17)),
      ),
      body: ListView(
        padding: EdgeInsets.fromLTRB(
          16,
          8,
          16,
          MediaQuery.paddingOf(context).bottom + 24,
        ),
        children: [
          _Header(report: report, data: v),
          const SizedBox(height: 16),
          if (canMap || canImage)
            Row(
              children: [
                if (canMap)
                  Expanded(
                    child: _ActionButton(
                      key: const ValueKey('report-show-on-map'),
                      icon: Icons.map_outlined,
                      label: '在即时地图中查看',
                      onTap: () => actions.showOnMap!(context, report),
                    ),
                  ),
                if (canMap && canImage) const SizedBox(width: 10),
                if (canImage)
                  Expanded(
                    child: _ActionButton(
                      key: const ValueKey('report-render-image'),
                      icon: Icons.image_outlined,
                      label: '生成事件图',
                      onTap: () => actions.renderImage!(context, report),
                    ),
                  ),
              ],
            ),
          const SizedBox(height: 16),
          if (event != null) ..._eventFacts(event, v),
          if (report case TsunamiReport(:final group)) _TsunamiRows(group),
        ],
      ),
    );
  }

  List<Widget> _eventFacts(UnifiedQuakeData e, ReportViewData v) {
    final facts = <(String, String)>[
      if (v.time.isNotEmpty) ('时间', v.time),
      if (e.magnitude >= 0) ('震级', 'M${e.magnitude.toStringAsFixed(1)}'),
      if (e.depthText.isNotEmpty)
        ('深度', e.depthText.replaceFirst(_depthLabel, ''))
      else if (e.depth >= 0)
        ('深度', '${e.depth.toStringAsFixed(0)} km'),
      if (e.lat != null && e.lng != null)
        ('震中', '${e.lat!.toStringAsFixed(2)}°, ${e.lng!.toStringAsFixed(2)}°'),
      if (v.intensityValue.isNotEmpty && v.intensityValue != '-')
        (
          v.intensityLabel.isEmpty ? '最大震度' : v.intensityLabel,
          v.intensityValue,
        ),
      if (e.reportedMaxIntensityAreas.isNotEmpty)
        ('最大震度地区', e.reportedMaxIntensityAreas.join('、')),
      if (e.warnArea.isNotEmpty) ('警报区域', e.warnArea),
      if (e.reportNumText.isNotEmpty) ('报数', e.reportNumText),
      if (e.apiTypeLabel.isNotEmpty) ('接入', e.apiTypeLabel),
    ];
    final mechanism = [
      if (e.nodalPlane1 case final p? when p.isNotEmpty) '节面 1：$p',
      if (e.nodalPlane2 case final p? when p.isNotEmpty) '节面 2：$p',
      if (e.centroidDepth case final d?) '矩心深度：${d.toStringAsFixed(0)} km',
    ];
    return [
      _Section(
        title: '震源信息',
        child: Column(
          children: [for (final (k, val) in facts) _FactRow(k, val)],
        ),
      ),
      // For earthquakes the summary line only repeats magnitude and depth.
      if (v.detail.isNotEmpty &&
          !(e.magnitude >= 0 && v.detail.startsWith('M'))) ...[
        const SizedBox(height: 12),
        _Section(
          title: '说明',
          child: Text(
            v.detail,
            style: const TextStyle(
              color: MobileColors.textSecondary,
              fontSize: 14,
              height: 1.5,
            ),
          ),
        ),
      ],
      if (mechanism.isNotEmpty) ...[
        const SizedBox(height: 12),
        _Section(
          title: '震源机制',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final line in mechanism)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 3),
                  child: Text(
                    line,
                    style: const TextStyle(
                      color: MobileColors.textSecondary,
                      fontSize: 14,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
    ];
  }
}

final _depthLabel = RegExp(r'^(?:深度|深さ)\s*[:：]?\s*');

class _Header extends StatelessWidget {
  const _Header({required this.report, required this.data});
  final MobileReport report;
  final ReportViewData data;

  @override
  Widget build(BuildContext context) {
    return MobileGlass(
      padding: const EdgeInsets.all(16),
      borderColor: data.color.withValues(alpha: .45),
      child: Row(
        children: [
          if (report is TsunamiReport)
            Icon(Icons.waves, size: 56, color: data.color)
          else
            MobileIntensityBadge(
              label: data.intensityLabel,
              value: data.intensityValue,
              color: data.color,
              size: 72,
            ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  data.title,
                  style: const TextStyle(
                    fontSize: 13,
                    color: MobileColors.textSecondary,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  data.place,
                  style: const TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.w700,
                    color: MobileColors.textPrimary,
                  ),
                ),
                if (data.magnitude case final m?) ...[
                  const SizedBox(height: 4),
                  Text(
                    'M${m.toStringAsFixed(1)}',
                    style: const TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.w800,
                      color: MobileColors.textPrimary,
                    ),
                  ),
                ],
                if (report is TsunamiReport && data.detail.isNotEmpty)
                  Text(
                    data.detail,
                    style: const TextStyle(
                      fontSize: 13,
                      color: MobileColors.textSecondary,
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _Section extends StatelessWidget {
  const _Section({required this.title, required this.child});
  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    padding: const EdgeInsets.all(14),
    decoration: BoxDecoration(
      color: const Color(0x0DFFFFFF),
      borderRadius: BorderRadius.circular(14),
      border: Border.all(color: MobileColors.hairline),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: const TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w600,
            color: MobileColors.accent,
          ),
        ),
        const SizedBox(height: 8),
        child,
      ],
    ),
  );
}

class _FactRow extends StatelessWidget {
  const _FactRow(this.label, this.value);
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 4),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 96,
          child: Text(
            label,
            style: const TextStyle(
              fontSize: 14,
              color: MobileColors.textTertiary,
            ),
          ),
        ),
        Expanded(
          child: Text(
            value,
            style: const TextStyle(
              fontSize: 14,
              color: MobileColors.textPrimary,
            ),
          ),
        ),
      ],
    ),
  );
}

class _TsunamiRows extends StatelessWidget {
  const _TsunamiRows(this.group);
  final JmaTsunamiListGroup group;

  @override
  Widget build(BuildContext context) {
    const head = TextStyle(fontSize: 12, color: MobileColors.textTertiary);
    const cell = TextStyle(fontSize: 14, color: MobileColors.textPrimary);
    return _Section(
      title: group.headline.isEmpty ? '海啸区域' : group.headline,
      child: Column(
        children: [
          Row(
            children: [
              Expanded(flex: 3, child: Text(group.nameLabel, style: head)),
              Expanded(flex: 2, child: Text(group.timeLabel, style: head)),
              Expanded(flex: 2, child: Text(group.heightLabel, style: head)),
            ],
          ),
          const Divider(color: MobileColors.hairline),
          for (final row in group.rows)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                children: [
                  Expanded(flex: 3, child: Text(row.name, style: cell)),
                  Expanded(
                    flex: 2,
                    child: Text(
                      row.arrivalTime.isEmpty
                          ? row.arrivalLabel
                          : row.arrivalTime,
                      style: cell,
                    ),
                  ),
                  Expanded(flex: 2, child: Text(row.height, style: cell)),
                ],
              ),
            ),
          if (group.rows.isEmpty) const Text('暂无区域', style: head),
        ],
      ),
    );
  }
}

class _ActionButton extends StatelessWidget {
  const _ActionButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
  });
  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => OutlinedButton.icon(
    onPressed: onTap,
    icon: Icon(icon, size: 18),
    label: Text(label),
    style: OutlinedButton.styleFrom(
      foregroundColor: MobileColors.textPrimary,
      backgroundColor: MobileColors.accentFill,
      side: const BorderSide(color: MobileColors.accentBorder),
      padding: const EdgeInsets.symmetric(vertical: 12),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
    ),
  );
}
