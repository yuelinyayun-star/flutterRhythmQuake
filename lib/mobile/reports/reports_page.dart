import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../components/mobile_glass.dart';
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
    final padding = MediaQuery.paddingOf(context);
    return ColoredBox(
      color: MobileColors.page,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(height: padding.top + 12),
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 20),
            child: Text(
              '情报',
              style: TextStyle(
                fontSize: 24,
                fontWeight: FontWeight.w700,
                color: MobileColors.textPrimary,
              ),
            ),
          ),
          const SizedBox(height: 10),
          SizedBox(
            height: 36,
            child: ListView(
              key: const ValueKey('reports-filters'),
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              children: [
                for (final b in <String?>[null, ...buckets])
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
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
          const SizedBox(height: 8),
          Expanded(
            child: shown.isEmpty
                ? const _EmptyReports()
                : ListView.separated(
                    key: PageStorageKey('reports-list-${bucket ?? 'all'}'),
                    padding: EdgeInsets.fromLTRB(
                      16,
                      4,
                      16,
                      padding.bottom + 16,
                    ),
                    itemCount: shown.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 8),
                    findItemIndexCallback: (key) {
                      final index = shown.indexWhere(
                        (r) => ValueKey(r.key) == key,
                      );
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
          ),
        ],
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
      style: TextStyle(color: MobileColors.textTertiary, fontSize: 14),
    ),
  );
}

/// One row: intensity badge, source and title, place, magnitude and time.
class ReportTile extends StatelessWidget {
  const ReportTile({super.key, required this.report, required this.onTap});

  final MobileReport report;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final v = ReportViewData.of(report);
    return Material(
      color: const Color(0x0DFFFFFF),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: const BorderSide(color: MobileColors.hairline),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            children: [
              if (report is TsunamiReport)
                _TsunamiBadge(color: v.color)
              else
                MobileIntensityBadge(
                  label: v.intensityLabel,
                  value: v.intensityValue,
                  color: v.color,
                ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        _SourceTag(label: v.sourceLabel, color: v.color),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            v.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 12,
                              color: MobileColors.textSecondary,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      v.place,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                        color: MobileColors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      v.time,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 12,
                        color: MobileColors.textTertiary,
                      ),
                    ),
                  ],
                ),
              ),
              if (v.magnitude case final m?) ...[
                const SizedBox(width: 8),
                Text(
                  'M${m.toStringAsFixed(1)}',
                  style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w800,
                    color: MobileColors.textPrimary,
                  ),
                ),
              ],
            ],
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
    width: 52,
    height: 52,
    decoration: BoxDecoration(
      color: color.withValues(alpha: .16),
      borderRadius: BorderRadius.circular(9),
      border: Border.all(color: color.withValues(alpha: .55)),
    ),
    child: Icon(Icons.waves, color: color, size: 26),
  );
}

class _SourceTag extends StatelessWidget {
  const _SourceTag({required this.label, required this.color});
  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
    decoration: BoxDecoration(
      color: color.withValues(alpha: .18),
      borderRadius: BorderRadius.circular(4),
    ),
    child: Text(
      label,
      style: const TextStyle(
        fontSize: 11,
        fontWeight: FontWeight.w600,
        color: MobileColors.textPrimary,
      ),
    ),
  );
}
