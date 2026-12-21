import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../components/mobile_glass.dart';
import '../components/mobile_page.dart';
import '../state/mobile_feed.dart';
import '../state/mobile_feed_models.dart';
import 'report_actions.dart';
import 'report_detail_page.dart';
import 'report_view_data.dart';

/// Reports tab: everything that already happened, newest first.
class ReportsPage extends StatefulWidget {
  const ReportsPage({super.key, this.actions = const MobileReportActions()});

  final MobileReportActions actions;

  @override
  State<ReportsPage> createState() => _ReportsPageState();
}

class _ReportsPageState extends State<ReportsPage> {
  /// Null = all sources. View-local: never touches the global source settings.
  String? _bucket;

  @override
  Widget build(BuildContext context) {
    // Listens to the report feed only; alert updates do not reach here.
    final items = context.select<ReportFeedModel, List<MobileReport>>(
      (m) => m.items,
    );
    final feed = context.read<ReportFeedModel>();
    final buckets = feed.buckets;
    // The shell pauses tickers on hidden tabs: visible here means "seen".
    if (TickerMode.valuesOf(context).enabled && feed.unread.value > 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) feed.markAllSeen();
      });
    }
    final bucket = buckets.contains(_bucket) ? _bucket : null;
    final shown = bucket == null
        ? items
        : [
            for (final r in items)
              if (r.bucket == bucket) r,
          ];
    return MobilePanelPage(
      title: '情报',
      trailing: Text(
        '${shown.length} 条',
        style: const TextStyle(fontSize: 11, color: MobileColors.textTertiary),
      ),
      toolbar: SizedBox(
        height: 36,
        child: ListView(
          key: const ValueKey('reports-filters'),
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          children: [
            for (final b in <String?>[null, ...buckets])
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: MobileFilterChip(
                  key: ValueKey('reports-filter-${b ?? 'all'}'),
                  label: b == null ? '全部' : ReportViewData.bucketLabel(b),
                  selected: b == bucket,
                  onTap: () => setState(() => _bucket = b),
                ),
              ),
          ],
        ),
      ),
      child: shown.isEmpty
          ? const _EmptyReports()
          : ListView.separated(
              key: PageStorageKey('reports-list-${bucket ?? 'all'}'),
              padding: const EdgeInsets.symmetric(vertical: 4),
              itemCount: shown.length,
              separatorBuilder: (_, _) => const SizedBox.shrink(),
              findItemIndexCallback: (key) {
                final index = shown.indexWhere((r) => ValueKey(r.key) == key);
                return index < 0 ? null : index;
              },
              itemBuilder: (context, i) => ReportTile(
                key: ValueKey(shown[i].key),
                report: shown[i],
                onTap: () => Navigator.of(context).push<void>(
                  MaterialPageRoute(
                    builder: (_) => ReportDetailPage(
                      report: shown[i],
                      actions: widget.actions,
                    ),
                  ),
                ),
              ),
            ),
    );
  }
}

class _EmptyReports extends StatelessWidget {
  const _EmptyReports();

  @override
  Widget build(BuildContext context) => const Center(
    child: Text(
      '暂无情报',
      style: TextStyle(color: Colors.white24, fontSize: 12),
    ),
  );
}

/// One row, drawn like a row of the desktop earthquake list: intensity
/// badge, place, time, then magnitude, depth and the source tag.
class ReportTile extends StatelessWidget {
  const ReportTile({super.key, required this.report, required this.onTap});

  final MobileReport report;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final v = ReportViewData.of(report);
    final tsunami = report is TsunamiReport;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2, horizontal: 6),
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(6),
          child: Ink(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(6),
              border: Border.all(
                color: v.color.withValues(alpha: .25),
                width: 1.2,
              ),
            ),
            child: Row(
              children: [
                if (tsunami)
                  _TsunamiBadge(color: v.color)
                else
                  MobileIntensityBadge(
                    value: v.intensityValue,
                    color: v.color,
                    size: 56,
                  ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        v.place,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          color: Colors.white,
                          height: 1.2,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        v.time,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 11,
                          color: MobileColors.textTertiary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Row(
                        children: [
                          if (tsunami)
                            Expanded(
                              child: Text(
                                v.detail.isEmpty ? v.title : v.detail,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 12,
                                  color: MobileColors.textSecondary,
                                ),
                              ),
                            )
                          else ...[
                            Text(
                              v.magnitude == null
                                  ? '規模 調査中'
                                  : 'M${v.magnitude!.toStringAsFixed(1)}',
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w800,
                                color: v.magnitude == null
                                    ? MobileColors.textSecondary
                                    : ReportViewData.magnitudeColor(
                                        v.magnitude!,
                                      ),
                              ),
                            ),
                            if (v.depth.isNotEmpty) ...[
                              const SizedBox(width: 12),
                              Text(
                                v.depth,
                                style: const TextStyle(
                                  fontSize: 13,
                                  color: MobileColors.textSecondary,
                                ),
                              ),
                            ],
                            const Spacer(),
                          ],
                          const SizedBox(width: 6),
                          MobileTag(label: v.sourceLabel, color: v.color),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _TsunamiBadge extends StatelessWidget {
  const _TsunamiBadge({required this.color});
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
    width: 56,
    height: 56,
    decoration: BoxDecoration(
      color: color.withValues(alpha: .12),
      borderRadius: BorderRadius.circular(4),
      border: Border.all(color: color.withValues(alpha: .3), width: .5),
    ),
    child: Icon(Icons.waves, color: color, size: 28),
  );
}
