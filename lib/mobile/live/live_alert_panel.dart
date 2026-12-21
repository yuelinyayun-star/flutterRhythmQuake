import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../state/mobile_feed.dart';
import '../state/mobile_feed_models.dart';
import 'alert_card.dart';
import 'alert_view_data.dart';

/// Alert area of the live tab. Fills its parent and draws nothing while
/// there is no active alert, so the map stays quiet.
///
/// - forecast: one card at the bottom; several alerts swipe left/right.
/// - warning or strong local shaking: the card grows to near full screen.
///   The user can collapse it; it expands again if the alert escalates.
class LiveAlertPanel extends StatefulWidget {
  const LiveAlertPanel({super.key, this.resolver = resolveAppAlert});

  final AlertResolver resolver;

  static const compactHeight = 206.0;

  @override
  State<LiveAlertPanel> createState() => _LiveAlertPanelState();
}

class _LiveAlertPanelState extends State<LiveAlertPanel> {
  final _pages = PageController();
  String? _currentKey;
  AlertLevel? _topLevel;
  final _collapsed = <String>{};
  Timer? _tick;

  @override
  void dispose() {
    _tick?.cancel();
    _pages.dispose();
    super.dispose();
  }

  /// Countdown refresh. Skipped while the tab is hidden (tickers paused).
  void _syncTimer(bool active) {
    if (active && _tick == null) {
      _tick = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted && TickerMode.valuesOf(context).enabled) setState(() {});
      });
    } else if (!active && _tick != null) {
      _tick!.cancel();
      _tick = null;
    }
  }

  int _pageFor(List<MobileAlert> alerts) {
    final top = alerts.firstOrNull?.level;
    // A more severe alert than before takes the first page.
    final escalated =
        top != null && (_topLevel == null || top.index < _topLevel!.index);
    _topLevel = top;
    if (escalated) return 0;
    final index = alerts.indexWhere((a) => a.key == _currentKey);
    return index < 0 ? 0 : index;
  }

  @override
  Widget build(BuildContext context) {
    // Listens to active alerts only; report updates do not reach here.
    final alerts = context.select<ActiveAlertsModel, List<MobileAlert>>(
      (m) => m.items,
    );
    _syncTimer(alerts.isNotEmpty);
    if (alerts.isEmpty) {
      _currentKey = null;
      _topLevel = null;
      return const SizedBox.shrink();
    }
    final page = _pageFor(alerts);
    _currentKey = alerts[page].key;
    if (_pages.hasClients && _pages.page?.round() != page) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_pages.hasClients) _pages.jumpToPage(page);
      });
    }
    final data = [for (final a in alerts) widget.resolver(context, a)];
    String collapseKey(int i) => '${alerts[i].key}:${data[i].level.name}';
    final expanded =
        data[page].fullScreen && !_collapsed.contains(collapseKey(page));

    return LayoutBuilder(
      builder: (context, constraints) {
        final height = expanded
            ? constraints.maxHeight * .86
            : LiveAlertPanel.compactHeight + (alerts.length > 1 ? 16 : 0);
        return Align(
          alignment: Alignment.bottomCenter,
          child: AnimatedContainer(
            key: const ValueKey('live-alert-panel'),
            duration: const Duration(milliseconds: 280),
            curve: Curves.easeOutCubic,
            height: height,
            child: Column(
              children: [
                Expanded(
                  child: PageView.builder(
                    controller: _pages,
                    itemCount: alerts.length,
                    onPageChanged: (i) =>
                        setState(() => _currentKey = alerts[i].key),
                    itemBuilder: (context, i) {
                      final d = data[i];
                      final full =
                          d.fullScreen && !_collapsed.contains(collapseKey(i));
                      return Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        child: Align(
                          alignment: Alignment.bottomCenter,
                          child: full && expanded
                              ? ExpandedAlertCard(
                                  key: ValueKey('alert-${alerts[i].key}'),
                                  data: d,
                                  onCollapse: () => setState(
                                    () => _collapsed.add(collapseKey(i)),
                                  ),
                                )
                              : CompactAlertCard(
                                  key: ValueKey('alert-${alerts[i].key}'),
                                  data: d,
                                  onExpand: d.fullScreen
                                      ? () => setState(
                                          () =>
                                              _collapsed.remove(collapseKey(i)),
                                        )
                                      : null,
                                ),
                        ),
                      );
                    },
                  ),
                ),
                if (alerts.length > 1)
                  _PageDots(count: alerts.length, current: page, data: data),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _PageDots extends StatelessWidget {
  const _PageDots({
    required this.count,
    required this.current,
    required this.data,
  });
  final int count;
  final int current;
  final List<AlertViewData> data;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: 16,
    child: Row(
      key: const ValueKey('alert-page-dots'),
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        for (var i = 0; i < count; i++)
          AnimatedContainer(
            duration: const Duration(milliseconds: 200),
            margin: const EdgeInsets.symmetric(horizontal: 3),
            width: i == current ? 16 : 6,
            height: 6,
            decoration: BoxDecoration(
              color: switch (data[i].level) {
                AlertLevel.critical => const Color(0xFFDF0F0F),
                AlertLevel.forecast => const Color(0xFFFF8F00),
                AlertLevel.canceled => Colors.white38,
              }.withValues(alpha: i == current ? 1 : .55),
              borderRadius: BorderRadius.circular(3),
            ),
          ),
      ],
    ),
  );
}
