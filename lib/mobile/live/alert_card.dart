import 'package:flutter/material.dart';

import '../components/mobile_glass.dart';
import '../state/mobile_feed_models.dart';
import 'alert_view_data.dart';

/// Alert card in the desktop alert-module style: a coloured title bar over a
/// dark body with the intensity badge on the left.
///
/// [expanded] adds the detail section below (pulled up by the user). The
/// compact part is identical in both states so the card grows instead of
/// changing shape.
class AlertCard extends StatelessWidget {
  const AlertCard({
    super.key,
    required this.data,
    this.expanded = false,
    this.onToggle,
    this.pageIndex = 0,
    this.pageCount = 1,
    this.onPrev,
    this.onNext,
  });

  final AlertViewData data;
  final bool expanded;
  final VoidCallback? onToggle;
  final int pageIndex;
  final int pageCount;
  final VoidCallback? onPrev;
  final VoidCallback? onNext;

  /// Title bar + body; the panel reserves this much for a compact card.
  static const titleHeight = 30.0;
  static const bodyHeight = 78.0;
  static const compactHeight = titleHeight + bodyHeight;

  Color get _header => switch (data.level) {
    AlertLevel.canceled => MobileColors.canceled,
    _ => data.accent,
  };

  @override
  Widget build(BuildContext context) {
    final critical = data.level == AlertLevel.critical;
    return MobileGlass(
      color: MobileColors.panel,
      borderColor: critical ? Colors.red : _header.withAlpha(80),
      shadow: critical
          ? [
              BoxShadow(
                color: Colors.red.withAlpha(40),
                blurRadius: 20,
                spreadRadius: 1,
              ),
            ]
          : null,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _TitleBar(
            title: data.title,
            color: _header,
            expanded: expanded,
            onToggle: onToggle,
            pageIndex: pageIndex,
            pageCount: pageCount,
            onPrev: onPrev,
            onNext: onNext,
          ),
          SizedBox(
            height: bodyHeight,
            child: data.isTsunami ? _TsunamiBody(data) : _EewBody(data),
          ),
          if (expanded)
            Flexible(
              child: data.isTsunami
                  ? _TsunamiDetails(data)
                  : _EewDetails(data),
            ),
        ],
      ),
    );
  }
}

class _TitleBar extends StatelessWidget {
  const _TitleBar({
    required this.title,
    required this.color,
    required this.expanded,
    required this.onToggle,
    required this.pageIndex,
    required this.pageCount,
    required this.onPrev,
    required this.onNext,
  });

  final String title;
  final Color color;
  final bool expanded;
  final VoidCallback? onToggle;
  final int pageIndex;
  final int pageCount;
  final VoidCallback? onPrev;
  final VoidCallback? onNext;

  @override
  Widget build(BuildContext context) {
    const iconColor = Colors.white70;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onToggle,
      child: Container(
        height: AlertCard.titleHeight,
        color: color.withAlpha(200),
        padding: const EdgeInsets.only(left: 10),
        child: Row(
          children: [
            Container(
              width: 6,
              height: 6,
              decoration: BoxDecoration(shape: BoxShape.circle, color: color),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            if (pageCount > 1)
              Row(
                key: const ValueKey('alert-pager'),
                mainAxisSize: MainAxisSize.min,
                children: [
                  _BarIcon(Icons.chevron_left, onPrev, iconColor),
                  Text(
                    '${pageIndex + 1}/$pageCount',
                    style: const TextStyle(color: iconColor, fontSize: 11),
                  ),
                  _BarIcon(Icons.chevron_right, onNext, iconColor),
                ],
              ),
            if (onToggle != null)
              _BarIcon(
                expanded ? Icons.keyboard_arrow_down : Icons.keyboard_arrow_up,
                onToggle,
                iconColor,
                key: ValueKey(expanded ? 'alert-collapse' : 'alert-expand'),
              )
            else
              const SizedBox(width: 6),
          ],
        ),
      ),
    );
  }
}

class _BarIcon extends StatelessWidget {
  const _BarIcon(this.icon, this.onTap, this.color, {super.key});
  final IconData icon;
  final VoidCallback? onTap;
  final Color color;

  @override
  Widget build(BuildContext context) => GestureDetector(
    behavior: HitTestBehavior.opaque,
    onTap: onTap,
    child: SizedBox(
      width: 30,
      height: AlertCard.titleHeight,
      child: Icon(icon, size: 18, color: color),
    ),
  );
}

const _place = TextStyle(
  color: Colors.white,
  fontSize: 16,
  fontWeight: FontWeight.w700,
  height: 1.2,
);
const _params = TextStyle(
  color: Colors.white70,
  fontSize: 13,
  fontWeight: FontWeight.w500,
  height: 1.3,
);
const _time = TextStyle(color: Colors.white38, fontSize: 11, height: 1.3);

class _EewBody extends StatelessWidget {
  const _EewBody(this.data);
  final AlertViewData data;

  @override
  Widget build(BuildContext context) {
    final params = [
      if (data.magnitude.isNotEmpty) data.magnitude,
      if (data.depth.isNotEmpty) '深度 ${data.depth}',
    ].join('   ');
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 10, 10, 10),
      child: Row(
        children: [
          MobileIntensityBadge(
            value: data.maximum,
            caption: data.maximumLabel,
            color: data.accent,
            size: 58,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  data.place,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: _place,
                ),
                if (params.isNotEmpty)
                  Text(params, maxLines: 1, style: _params),
                Text(data.time, maxLines: 1, style: _time),
              ],
            ),
          ),
          _LocalSummary(data),
        ],
      ),
    );
  }
}

/// Right side of the compact EEW card: S-wave countdown and local estimate.
class _LocalSummary extends StatelessWidget {
  const _LocalSummary(this.data);
  final AlertViewData data;

  @override
  Widget build(BuildContext context) {
    final seconds = data.countdownSeconds;
    final hasLocal = data.local.isNotEmpty && data.local != '—';
    if (seconds == null && !hasLocal) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(left: 8),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          if (seconds != null)
            Text.rich(
              key: const ValueKey('alert-countdown'),
              TextSpan(
                children: [
                  TextSpan(
                    text: seconds > 0 ? '$seconds' : '0',
                    style: TextStyle(
                      fontSize: 26,
                      fontWeight: FontWeight.w900,
                      color: seconds > 0 ? Colors.white : Colors.white54,
                      height: 1,
                    ),
                  ),
                  const TextSpan(
                    text: ' 秒',
                    style: TextStyle(fontSize: 11, color: Colors.white54),
                  ),
                ],
              ),
            ),
          if (hasLocal) ...[
            const SizedBox(height: 4),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: data.localAccent.withValues(alpha: .15),
                borderRadius: BorderRadius.circular(3),
              ),
              child: Text(
                '本地 ${data.local}',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: data.localAccent,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _TsunamiBody extends StatelessWidget {
  const _TsunamiBody(this.data);
  final AlertViewData data;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.all(10),
    child: Row(
      children: [
        Container(
          width: 58,
          height: 58,
          decoration: BoxDecoration(
            color: data.accent.withValues(alpha: .12),
            borderRadius: BorderRadius.circular(5),
            border: Border.all(
              color: data.accent.withValues(alpha: .4),
              width: .8,
            ),
          ),
          child: Icon(Icons.waves, color: data.accent, size: 30),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                data.place,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: _place,
              ),
              if (data.lines.isNotEmpty)
                Text(
                  data.lines.length > 1
                      ? '${data.lines.first} 等 ${data.lines.length} 处'
                      : data.lines.first,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: _params,
                ),
              Text(data.time, maxLines: 1, style: _time),
            ],
          ),
        ),
      ],
    ),
  );
}

/// Pulled-up part of an EEW card: local estimate and countdown at a readable
/// size, then the event parameters as rows.
class _EewDetails extends StatelessWidget {
  const _EewDetails(this.data);
  final AlertViewData data;

  @override
  Widget build(BuildContext context) {
    final seconds = data.countdownSeconds;
    return ListView(
      shrinkWrap: true,
      padding: const EdgeInsets.fromLTRB(10, 0, 10, 12),
      children: [
        const Divider(height: 1, thickness: .5, color: Colors.white12),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: _Metric(
                label: data.localLabel.isEmpty ? '本地预估' : data.localLabel,
                value: data.local.isEmpty ? '—' : data.local,
                color: data.localAccent,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: _Metric(
                label: 'S波到达',
                value: seconds == null
                    ? '—'
                    : seconds > 0
                    ? '$seconds 秒'
                    : '已到达',
                color: Colors.white,
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        _Row('震中', data.place),
        if (data.magnitude.isNotEmpty) _Row('规模', data.magnitude),
        if (data.depth.isNotEmpty) _Row('深度', data.depth),
        if (data.maximum.isNotEmpty)
          _Row(
            data.maximumLabel.isEmpty ? '最大' : data.maximumLabel,
            data.maximum,
          ),
        if (data.time.isNotEmpty) _Row('时刻', data.time),
      ],
    );
  }
}

class _TsunamiDetails extends StatelessWidget {
  const _TsunamiDetails(this.data);
  final AlertViewData data;

  @override
  Widget build(BuildContext context) => ListView(
    shrinkWrap: true,
    padding: const EdgeInsets.fromLTRB(10, 0, 10, 12),
    children: [
      const Divider(height: 1, thickness: .5, color: Colors.white12),
      const SizedBox(height: 6),
      for (final line in data.lines)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Text(
            line,
            style: const TextStyle(fontSize: 13, color: Colors.white70),
          ),
        ),
    ],
  );
}

class _Metric extends StatelessWidget {
  const _Metric({
    required this.label,
    required this.value,
    required this.color,
  });
  final String label;
  final String value;
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
    decoration: BoxDecoration(
      color: color.withValues(alpha: .1),
      borderRadius: BorderRadius.circular(6),
      border: Border.all(color: color.withValues(alpha: .3), width: .8),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(fontSize: 11, color: Colors.white54),
        ),
        const SizedBox(height: 2),
        Text(
          value,
          maxLines: 1,
          style: TextStyle(
            fontSize: 24,
            fontWeight: FontWeight.w900,
            color: color,
            height: 1.1,
          ),
        ),
      ],
    ),
  );
}

class _Row extends StatelessWidget {
  const _Row(this.label, this.value);
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 4),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 72,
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
