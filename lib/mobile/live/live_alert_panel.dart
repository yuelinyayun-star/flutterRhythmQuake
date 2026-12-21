import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../state/mobile_feed.dart';
import '../state/mobile_feed_models.dart';
import 'alert_card.dart';
import 'alert_view_data.dart';

/// Alert area of the live tab. Fills its parent and draws nothing while
/// there is no active alert.
///
/// The card always sits at the bottom so the map stays visible. Several
/// alerts swipe left/right (most severe first). Swiping the card up (or
/// tapping its title bar) opens the details below it, up to about half the
/// screen; swiping down closes them.
class LiveAlertPanel extends StatefulWidget {
  const LiveAlertPanel({super.key, this.resolver = resolveAppAlert});

  final AlertResolver resolver;

  /// Height of the collapsed panel, for laying out the map buttons.
  static const compactHeight = AlertCard.compactHeight;

  /// Largest share of the available height the pulled-up card may take.
  static const expandedFraction = .55;

  @override
  State<LiveAlertPanel> createState() => _LiveAlertPanelState();
}

class _LiveAlertPanelState extends State<LiveAlertPanel> {
  final _pages = PageController();
  String? _currentKey;
  AlertLevel? _topLevel;
  bool _expanded = false;
  double _drag = 0;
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

  void _goTo(int page) => _pages.animateToPage(
    page,
    duration: const Duration(milliseconds: 260),
    curve: Curves.easeOutCubic,
  );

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
      _expanded = false;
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

    return LayoutBuilder(
      builder: (context, constraints) {
        final height = _expanded
            ? constraints.maxHeight * LiveAlertPanel.expandedFraction
            : LiveAlertPanel.compactHeight;
        return Align(
          alignment: Alignment.bottomCenter,
          child: GestureDetector(
            onVerticalDragStart: (_) => _drag = 0,
            onVerticalDragUpdate: (d) => _drag += d.delta.dy,
            onVerticalDragEnd: (d) {
              final v = d.primaryVelocity ?? 0;
              final up = _drag < -24 || v < -300;
              final down = _drag > 24 || v > 300;
              if (up && !_expanded) setState(() => _expanded = true);
              if (down && _expanded) setState(() => _expanded = false);
            },
            child: AnimatedContainer(
              key: const ValueKey('live-alert-panel'),
              duration: const Duration(milliseconds: 240),
              curve: Curves.easeOutCubic,
              height: height,
              child: PageView.builder(
                controller: _pages,
                itemCount: alerts.length,
                onPageChanged: (i) =>
                    setState(() => _currentKey = alerts[i].key),
                itemBuilder: (context, i) => Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Align(
                    alignment: Alignment.bottomCenter,
                    child: AlertCard(
                      key: ValueKey('alert-${alerts[i].key}'),
                      data: data[i],
                      expanded: _expanded,
                      onToggle: () => setState(() => _expanded = !_expanded),
                      pageIndex: i,
                      pageCount: alerts.length,
                      onPrev: i > 0 ? () => _goTo(i - 1) : null,
                      onNext: i < alerts.length - 1 ? () => _goTo(i + 1) : null,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
