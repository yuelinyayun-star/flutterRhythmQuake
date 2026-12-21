import 'package:flutter/material.dart';

import '../components/mobile_glass.dart';
import '../state/mobile_feed_models.dart';
import 'alert_view_data.dart';

String _levelLabel(AlertViewData d) => switch (d.level) {
  AlertLevel.canceled => '已取消',
  AlertLevel.critical => d.isTsunami ? '海啸警报' : '警报',
  AlertLevel.forecast => d.isTsunami ? '海啸注意' : '预报',
};

Color _levelColor(AlertLevel level) => switch (level) {
  AlertLevel.critical => MobileColors.warning,
  AlertLevel.forecast => MobileColors.forecast,
  AlertLevel.canceled => MobileColors.canceled,
};

String _countdownText(int? seconds) {
  if (seconds == null) return '—';
  if (seconds <= 0) return '到达';
  return '$seconds';
}

/// Bottom card for a forecast-level alert (and the collapsed critical card).
class CompactAlertCard extends StatelessWidget {
  const CompactAlertCard({super.key, required this.data, this.onExpand});

  final AlertViewData data;
  final VoidCallback? onExpand;

  @override
  Widget build(BuildContext context) {
    final levelColor = _levelColor(data.level);
    return MobileGlass(
      radius: 20,
      color: MobileColors.glassStrong,
      borderColor: levelColor.withValues(alpha: .7),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              _LevelChip(label: _levelLabel(data), color: levelColor),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  data.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 13,
                    color: MobileColors.textSecondary,
                  ),
                ),
              ),
              if (onExpand != null)
                IconButton(
                  key: const ValueKey('alert-expand'),
                  visualDensity: VisualDensity.compact,
                  onPressed: onExpand,
                  icon: const Icon(Icons.open_in_full, size: 18),
                  color: MobileColors.textSecondary,
                  tooltip: '展开',
                ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            data.place,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 20,
              fontWeight: FontWeight.w700,
              color: data.level == AlertLevel.canceled
                  ? MobileColors.textTertiary
                  : MobileColors.textPrimary,
              decoration: data.level == AlertLevel.canceled
                  ? TextDecoration.lineThrough
                  : null,
            ),
          ),
          if (data.isTsunami)
            ..._tsunamiLines(data)
          else ...[
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: _Metric(
                    label: data.maximumLabel,
                    value: data.maximum,
                    color: data.accent,
                    caption: [
                      data.magnitude,
                      data.depth,
                    ].where((s) => s.isNotEmpty).join(' · '),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _Metric(
                    label: data.localLabel,
                    value: data.local,
                    color: data.localAccent,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _Metric(
                    key: const ValueKey('alert-countdown'),
                    label: 'S波到达',
                    value: _countdownText(data.countdownSeconds),
                    color: (data.countdownSeconds ?? 0) > 0
                        ? MobileColors.textPrimary
                        : levelColor,
                    caption: (data.countdownSeconds ?? 0) > 0 ? '秒' : '',
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

/// Near full-screen card for warnings and strong local shaking: countdown
/// and local intensity are the largest elements.
class ExpandedAlertCard extends StatelessWidget {
  const ExpandedAlertCard({super.key, required this.data, this.onCollapse});

  final AlertViewData data;
  final VoidCallback? onCollapse;

  @override
  Widget build(BuildContext context) {
    final levelColor = _levelColor(data.level);
    return MobileGlass(
      radius: 24,
      color: const Color(0xF0140808),
      borderColor: levelColor,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            color: levelColor,
            padding: const EdgeInsets.fromLTRB(16, 10, 4, 10),
            child: Row(
              children: [
                const Icon(Icons.warning_amber_rounded, color: Colors.white),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    data.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 16,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
                if (onCollapse != null)
                  IconButton(
                    key: const ValueKey('alert-collapse'),
                    onPressed: onCollapse,
                    icon: const Icon(Icons.close_fullscreen, size: 20),
                    color: Colors.white,
                    tooltip: '收起',
                  ),
              ],
            ),
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 16),
              child: data.isTsunami
                  ? _ExpandedTsunami(data: data)
                  : LayoutBuilder(
                      // Scale down instead of overflowing while the card
                      // animates open or on short (landscape) screens.
                      builder: (context, c) => FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.topCenter,
                        child: SizedBox(
                          width: c.maxWidth,
                          height: c.maxHeight < _minEewHeight
                              ? _minEewHeight
                              : c.maxHeight,
                          child: _ExpandedEew(
                            data: data,
                            levelColor: levelColor,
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

const _minEewHeight = 420.0;

class _ExpandedEew extends StatelessWidget {
  const _ExpandedEew({required this.data, required this.levelColor});
  final AlertViewData data;
  final Color levelColor;

  @override
  Widget build(BuildContext context) {
    final arrived = (data.countdownSeconds ?? 1) <= 0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          data.place,
          textAlign: TextAlign.center,
          maxLines: 2,
          style: const TextStyle(
            fontSize: 24,
            fontWeight: FontWeight.w700,
            color: MobileColors.textPrimary,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          [
            data.magnitude,
            data.depth,
            if (data.maximum.isNotEmpty) '${data.maximumLabel} ${data.maximum}',
          ].where((s) => s.isNotEmpty).join('  ·  '),
          textAlign: TextAlign.center,
          style: const TextStyle(
            fontSize: 15,
            color: MobileColors.textSecondary,
          ),
        ),
        const Spacer(),
        Text(
          arrived ? 'S波已到达' : 'S波到达倒计时',
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 15, color: Colors.white70),
        ),
        FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            key: const ValueKey('alert-countdown'),
            data.countdownSeconds == null
                ? '—'
                : arrived
                ? '!'
                : '${data.countdownSeconds}',
            style: TextStyle(
              fontSize: 120,
              height: 1.0,
              fontWeight: FontWeight.w900,
              color: arrived ? levelColor : Colors.white,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
        if (!arrived && data.countdownSeconds != null)
          const Text(
            '秒',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 18, color: Colors.white70),
          ),
        const Spacer(),
        Container(
          padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 16),
          decoration: BoxDecoration(
            color: data.localAccent.withValues(alpha: .16),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: data.localAccent.withValues(alpha: .6)),
          ),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  data.localLabel,
                  style: const TextStyle(
                    fontSize: 16,
                    color: MobileColors.textPrimary,
                  ),
                ),
              ),
              Text(
                data.local,
                style: TextStyle(
                  fontSize: 56,
                  height: 1,
                  fontWeight: FontWeight.w900,
                  color: data.localAccent,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        Text(
          data.time,
          textAlign: TextAlign.center,
          style: const TextStyle(
            fontSize: 12,
            color: MobileColors.textTertiary,
          ),
        ),
      ],
    );
  }
}

class _ExpandedTsunami extends StatelessWidget {
  const _ExpandedTsunami({required this.data});
  final AlertViewData data;

  @override
  Widget build(BuildContext context) {
    return ListView(
      children: [
        Icon(Icons.waves, size: 72, color: data.accent),
        const SizedBox(height: 8),
        Text(
          data.place,
          textAlign: TextAlign.center,
          style: const TextStyle(
            fontSize: 22,
            fontWeight: FontWeight.w700,
            color: MobileColors.textPrimary,
          ),
        ),
        const SizedBox(height: 12),
        for (final line in data.lines)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Text(
              line,
              style: const TextStyle(
                fontSize: 16,
                color: MobileColors.textPrimary,
              ),
            ),
          ),
        const SizedBox(height: 8),
        Text(
          data.time,
          textAlign: TextAlign.center,
          style: const TextStyle(
            fontSize: 12,
            color: MobileColors.textTertiary,
          ),
        ),
      ],
    );
  }
}

List<Widget> _tsunamiLines(AlertViewData data) => [
  const SizedBox(height: 6),
  for (final line in data.lines.take(3))
    Text(
      line,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: const TextStyle(fontSize: 13, color: MobileColors.textSecondary),
    ),
];

class _LevelChip extends StatelessWidget {
  const _LevelChip({required this.label, required this.color});
  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
    decoration: BoxDecoration(
      color: color,
      borderRadius: BorderRadius.circular(6),
    ),
    child: Text(
      label,
      style: const TextStyle(
        color: Colors.white,
        fontSize: 12,
        fontWeight: FontWeight.w800,
      ),
    ),
  );
}

class _Metric extends StatelessWidget {
  const _Metric({
    super.key,
    required this.label,
    required this.value,
    required this.color,
    this.caption = '',
  });
  final String label;
  final String value;
  final Color color;
  final String caption;

  @override
  Widget build(BuildContext context) => Container(
    height: 76,
    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
    decoration: BoxDecoration(
      color: color.withValues(alpha: .12),
      borderRadius: BorderRadius.circular(12),
      border: Border.all(color: color.withValues(alpha: .4)),
    ),
    child: Column(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 11, color: Colors.white70),
        ),
        Expanded(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              value.isEmpty ? '—' : value,
              style: TextStyle(
                fontSize: 30,
                fontWeight: FontWeight.w900,
                color: color,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ),
        if (caption.isNotEmpty)
          Text(
            caption,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 10, color: Colors.white60),
          ),
      ],
    ),
  );
}
