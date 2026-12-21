import 'dart:ui';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

/// The four phone tabs. Order matches the bottom navigation bar.
enum MobileTab { live, reports, weather, settings }

/// Lets the screen (and later the alert/notification logic) switch tabs.
class MobileShellController extends ValueNotifier<MobileTab> {
  MobileShellController([super.value = MobileTab.live]);
}

/// Phone shell: one bottom navigation bar and four tab pages.
///
/// The live page holds the only map instance. It stays mounted for the whole
/// session; when another tab covers it, it is hidden with [Offstage] and its
/// animations are paused with [TickerMode]. The weather tab reuses the same map
/// (in its weather viewport) while its full-screen weather map is open.
class MobileShell extends StatefulWidget {
  /// Height of the navigation bar, excluding the bottom safe area.
  static const navigationBarHeight = 56.0;

  const MobileShell({
    super.key,
    required this.controller,
    required this.live,
    required this.reportsBuilder,
    required this.settingsBuilder,
    this.weather,
    this.weatherMapVisible = false,
    this.onWeatherMapBack,
    this.onTabChanged,
    this.reportsBadge,
  });

  final MobileShellController controller;
  final Widget live;
  final WidgetBuilder reportsBuilder;
  final Widget Function(VoidCallback onBack) settingsBuilder;
  final Widget? weather;
  final bool weatherMapVisible;
  final VoidCallback? onWeatherMapBack;
  final ValueChanged<MobileTab>? onTabChanged;

  /// Unread report count shown on the reports tab. Null hides the badge.
  final ValueListenable<int>? reportsBadge;

  @override
  State<MobileShell> createState() => _MobileShellState();
}

class _MobileShellState extends State<MobileShell> {
  late MobileTab _tab = widget.controller.value;
  // Tabs other than live are built on first visit, then kept alive.
  late final Set<MobileTab> _created = {_tab};

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onController);
  }

  @override
  void didUpdateWidget(covariant MobileShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onController);
      widget.controller.addListener(_onController);
      _onController();
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onController);
    super.dispose();
  }

  void _onController() {
    final tab = widget.controller.value;
    if (tab == _tab) return;
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _tab = tab;
      _created.add(tab);
    });
    widget.onTabChanged?.call(tab);
  }

  void _select(MobileTab tab) => widget.controller.value = tab;

  bool get _mapVisible =>
      _tab == MobileTab.live ||
      (_tab == MobileTab.weather &&
          widget.weather != null &&
          widget.weatherMapVisible);

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final navHeight = MobileShell.navigationBarHeight + media.padding.bottom;
    // Pages lay their own bottom controls out above the navigation bar.
    final pageMedia = media.copyWith(
      padding: media.padding.copyWith(bottom: navHeight),
      viewPadding: media.viewPadding.copyWith(bottom: navHeight),
    );
    Widget page(MobileTab tab, Widget child) {
      final active = _tab == tab;
      return Offstage(
        offstage: !active,
        child: TickerMode(
          enabled: active,
          child: ExcludeFocus(excluding: !active, child: child),
        ),
      );
    }

    return PopScope(
      canPop: _tab == MobileTab.live,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_tab == MobileTab.weather &&
            widget.weatherMapVisible &&
            widget.onWeatherMapBack != null) {
          widget.onWeatherMapBack!();
        } else {
          _select(MobileTab.live);
        }
      },
      child: Stack(
        fit: StackFit.expand,
        children: [
          MediaQuery(
            data: pageMedia,
            child: Stack(
              fit: StackFit.expand,
              children: [
                Offstage(
                  key: const ValueKey('mobile-tab-live'),
                  offstage: !_mapVisible,
                  child: TickerMode(
                    enabled: _mapVisible,
                    child: ExcludeFocus(
                      excluding: !_mapVisible,
                      child: widget.live,
                    ),
                  ),
                ),
                if (_created.contains(MobileTab.reports))
                  KeyedSubtree(
                    key: const ValueKey('mobile-tab-reports'),
                    child: page(
                      MobileTab.reports,
                      Builder(builder: widget.reportsBuilder),
                    ),
                  ),
                // Built per visit, as before. While its weather map is open,
                // the shared map underneath is shown in the weather viewport.
                if (_tab == MobileTab.weather)
                  KeyedSubtree(
                    key: const ValueKey('mobile-tab-weather'),
                    child:
                        widget.weather ??
                        const ColoredBox(color: Color(0xFF020208)),
                  ),
                if (_created.contains(MobileTab.settings))
                  KeyedSubtree(
                    key: const ValueKey('mobile-tab-settings'),
                    child: page(
                      MobileTab.settings,
                      widget.settingsBuilder(() => _select(MobileTab.live)),
                    ),
                  ),
              ],
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            height: navHeight,
            child: _MobileNavigationBar(
              selected: _tab,
              bottomInset: media.padding.bottom,
              onSelected: _select,
              reportsBadge: widget.reportsBadge,
            ),
          ),
        ],
      ),
    );
  }
}

class _MobileNavigationBar extends StatelessWidget {
  const _MobileNavigationBar({
    required this.selected,
    required this.bottomInset,
    required this.onSelected,
    this.reportsBadge,
  });

  final MobileTab selected;
  final double bottomInset;
  final ValueChanged<MobileTab> onSelected;
  final ValueListenable<int>? reportsBadge;

  static const _items = [
    (MobileTab.live, '即时', Icons.sensors_outlined, Icons.sensors),
    (MobileTab.reports, '情报', Icons.article_outlined, Icons.article),
    (MobileTab.weather, '气象', Icons.cloud_outlined, Icons.cloud),
    (MobileTab.settings, '设置', Icons.settings_outlined, Icons.settings),
  ];

  @override
  Widget build(BuildContext context) {
    // Same glass as the map overlays (#0007, blur 10, thin top line).
    return ClipRect(
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 10, sigmaY: 10),
        child: DecoratedBox(
          decoration: const BoxDecoration(
            color: Color(0xB3000000),
            border: Border(top: BorderSide(color: Color(0x14FFFFFF))),
          ),
          child: Material(
            type: MaterialType.transparency,
            child: Padding(
              padding: EdgeInsets.only(bottom: bottomInset),
              child: Row(
                children: [
                  for (final (tab, label, icon, activeIcon) in _items)
                    Expanded(
                      child: _NavItem(
                        key: ValueKey('mobile-tab-button-${tab.name}'),
                        label: label,
                        icon: selected == tab ? activeIcon : icon,
                        selected: selected == tab,
                        onTap: () => onSelected(tab),
                        badge: tab == MobileTab.reports ? reportsBadge : null,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _NavItem extends StatelessWidget {
  const _NavItem({
    super.key,
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
    this.badge,
  });

  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;
  final ValueListenable<int>? badge;

  @override
  Widget build(BuildContext context) {
    const accent = Color(0xFF82B1FF);
    final color = selected ? accent : Colors.white54;
    Widget iconWidget = Icon(icon, size: 22, color: color);
    if (badge != null) {
      iconWidget = ValueListenableBuilder<int>(
        valueListenable: badge!,
        child: iconWidget,
        builder: (context, count, child) => Badge(
          isLabelVisible: count > 0,
          label: Text(count > 99 ? '99+' : '$count'),
          backgroundColor: const Color(0xFFDF0F0F),
          textStyle: const TextStyle(fontSize: 9, fontWeight: FontWeight.w700),
          offset: const Offset(8, -4),
          child: child,
        ),
      );
    }
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      excludeSemantics: true,
      child: InkResponse(
        onTap: onTap,
        highlightShape: BoxShape.rectangle,
        containedInkWell: true,
        child: Stack(
          alignment: Alignment.center,
          children: [
            // Selected marker: short accent line at the top edge.
            Positioned(
              top: 0,
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 180),
                width: selected ? 24 : 0,
                height: 2,
                decoration: BoxDecoration(
                  color: accent,
                  borderRadius: BorderRadius.circular(1),
                  boxShadow: const [
                    BoxShadow(color: Color(0x6682B1FF), blurRadius: 6),
                  ],
                ),
              ),
            ),
            Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                iconWidget,
                const SizedBox(height: 3),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 11,
                    color: color,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w400,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
