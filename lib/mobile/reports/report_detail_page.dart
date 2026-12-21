import 'package:flutter/material.dart';

import '../../models/jma_tsunami_list.dart';
import '../../models/unified_quake_data.dart';
import '../components/mobile_glass.dart';
import '../components/mobile_page.dart';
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
      body: MobilePanelPage(
        title: v.sourceLabel,
        onBack: () => Navigator.of(context).maybePop(),
        child: ListView(
          padding: const EdgeInsets.fromLTRB(10, 10, 10, 16),
          children: [
            _Header(report: report, data: v),
            if (canMap || canImage) ...[
              const SizedBox(height: 10),
              Row(
                children: [
                  if (canMap)
                    Expanded(
                      child: _ActionButton(
                        key: const ValueKey('report-show-on-map'),
                        icon: Icons.near_me_outlined,
                        label: '在即时地图中查看',
                        highlight: true,
                        onTap: () => actions.showOnMap!(context, report),
                      ),
                    ),
                  if (canMap && canImage) const SizedBox(width: 8),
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
            ],
            const SizedBox(height: 10),
            if (event != null) ..._eventFacts(event, v),
            if (report case TsunamiReport(:final group)) _TsunamiRows(group),
          ],
        ),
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
              fontSize: 13,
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
                      fontSize: 13,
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

/// Same layout as the live alert card: coloured title bar, badge, place.
class _Header extends StatelessWidget {
  const _Header({required this.report, required this.data});
  final MobileReport report;
  final ReportViewData data;

  @override
  Widget build(BuildContext context) {
    final tsunami = report is TsunamiReport;
    final params = [
      if (data.magnitude case final m?) 'M${m.toStringAsFixed(1)}',
      if (data.depth.isNotEmpty) '深度 ${data.depth}',
    ].join('   ');
    return ClipRRect(
      borderRadius: BorderRadius.circular(10),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: MobileColors.panel,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: data.color.withAlpha(80)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              height: 30,
              color: data.color.withAlpha(200),
              padding: const EdgeInsets.symmetric(horizontal: 10),
              child: Row(
                children: [
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: data.color,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      data.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.all(10),
              child: Row(
                children: [
                  if (tsunami)
                    Container(
                      width: 64,
                      height: 64,
                      decoration: BoxDecoration(
                        color: data.color.withValues(alpha: .12),
                        borderRadius: BorderRadius.circular(5),
                        border: Border.all(
                          color: data.color.withValues(alpha: .4),
                          width: .8,
                        ),
                      ),
                      child: Icon(Icons.waves, size: 32, color: data.color),
                    )
                  else
                    MobileIntensityBadge(
                      value: data.intensityValue,
                      caption: data.intensityLabel,
                      color: data.color,
                      size: 64,
                    ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          data.place,
                          style: const TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w700,
                            color: Colors.white,
                            height: 1.2,
                          ),
                        ),
                        if (params.isNotEmpty)
                          Text(
                            params,
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w500,
                              color: Colors.white70,
                              height: 1.4,
                            ),
                          ),
                        if (tsunami && data.detail.isNotEmpty)
                          Text(
                            data.detail,
                            style: const TextStyle(
                              fontSize: 13,
                              color: Colors.white70,
                              height: 1.4,
                            ),
                          ),
                        Text(
                          data.time,
                          style: const TextStyle(
                            fontSize: 11,
                            color: Colors.white38,
                            height: 1.4,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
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
    padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
    decoration: BoxDecoration(
      color: Colors.white.withValues(alpha: .03),
      borderRadius: BorderRadius.circular(6),
      border: Border.all(color: MobileColors.border, width: .8),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: const TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w700,
            color: Colors.white,
          ),
        ),
        const SizedBox(height: 6),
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
    padding: const EdgeInsets.symmetric(vertical: 3),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 88,
          child: Text(
            label,
            style: const TextStyle(fontSize: 12, color: Colors.white38),
          ),
        ),
        Expanded(
          child: Text(
            value,
            style: const TextStyle(fontSize: 13, color: Colors.white),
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
    const head = TextStyle(fontSize: 11, color: Colors.white38);
    const cell = TextStyle(fontSize: 13, color: Colors.white);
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

/// Button in the desktop list's action style (tinted, radius 4).
class _ActionButton extends StatelessWidget {
  const _ActionButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.highlight = false,
  });
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool highlight;

  @override
  Widget build(BuildContext context) {
    final color = highlight ? MobileColors.accent : Colors.white70;
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(4),
        child: Ink(
          height: 38,
          decoration: BoxDecoration(
            color: color.withValues(alpha: highlight ? .15 : .06),
            borderRadius: BorderRadius.circular(4),
            border: Border.all(color: color.withValues(alpha: .4), width: .8),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 16, color: color),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  fontSize: 13,
                  color: color,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
