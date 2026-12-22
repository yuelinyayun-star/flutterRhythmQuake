import 'dart:ui';

import 'package:flutter/material.dart';

import '../../models/jma_tsunami_list.dart';
import '../../models/tsunami_message.dart';
import '../../providers/quake_provider.dart';
import '../../state/seismic_feed.dart';
import '../../state/seismic_view_controller.dart';
import 'alert_module.dart';
import 'jma_tsunami_list_card.dart';
import 'mobile_eew_live_card.dart';
import 'mobile_sections.dart';

/// The seismic section's three views over the shared map (plan section 3):
/// ① live, ② information, ③ tsunami. Phone only; desktop never builds it.
class MobileSeismicViews extends StatelessWidget {
  const MobileSeismicViews({
    super.key,
    required this.feed,
    required this.provider,
    required this.stations,
    required this.sidebarBuilder,
    required this.actions,
    required this.information,
  });

  final SeismicFeed feed;
  final QuakeProvider provider;
  final Widget stations;

  /// The right info drawer with only the pages of [SeismicView].
  final Widget Function(SeismicView view) sidebarBuilder;
  final Widget actions;

  /// The information view's events: information cards and the list.
  final Widget information;

  static const _switcherTop = 66.0;
  static const _switcherHeight = 32.0;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: feed,
      builder: (context, _) {
        final view = feed.view;
        final top = _switcherTop + _switcherHeight + 8;
        final selectedTsunami = view == SeismicView.information
            ? feed.selectedTsunami
            : null;
        final body = switch (view) {
          SeismicView.live => MobileSeismicOverlays(
            key: const ValueKey('mobile-seismic-live'),
            topInset: top,
            stations: stations,
            sidebar: sidebarBuilder(SeismicView.live),
            events: _LiveEvents(feed: feed, provider: provider, actions: actions),
          ),
          SeismicView.information => MobileSeismicOverlays(
            key: const ValueKey('mobile-seismic-information'),
            topInset: top,
            stations: const SizedBox.shrink(),
            sidebar: sidebarBuilder(SeismicView.information),
            events: information,
          ),
          SeismicView.tsunami => MobileSeismicOverlays(
            key: const ValueKey('mobile-seismic-tsunami'),
            topInset: top,
            stations: const SizedBox.shrink(),
            sidebar: sidebarBuilder(SeismicView.tsunami),
            events: MobileTsunamiView(provider: provider),
          ),
        };
        return Stack(
          fit: StackFit.expand,
          children: [
            Positioned.fill(child: body),
            // ② tsunami entry (plan section 4): only when the selected
            // earthquake itself has a bulletin in force.
            if (view == SeismicView.information && selectedTsunami != null)
              Positioned(
                top: MediaQuery.paddingOf(context).top + top,
                left: 12,
                child: MobileTsunamiHint(
                  grade: selectedTsunami.grade,
                  prominent: false,
                  label: '${tsunamiGradeLabel(selectedTsunami.grade)} · 查看海啸',
                  onTap: () => feed.selectView(SeismicView.tsunami),
                ),
              ),
            Positioned(
              top: MediaQuery.paddingOf(context).top + _switcherTop,
              left: 0,
              right: 0,
              height: _switcherHeight,
              child: Center(child: MobileSeismicViewSwitcher(feed: feed)),
            ),
          ],
        );
      },
    );
  }
}

/// ①: the EEW card (floating card UI, swipe between alerts), the tsunami
/// hint and the existing phone actions, at the bottom over the map.
class _LiveEvents extends StatelessWidget {
  const _LiveEvents({
    required this.feed,
    required this.provider,
    required this.actions,
  });

  final SeismicFeed feed;
  final QuakeProvider provider;
  final Widget actions;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisAlignment: MainAxisAlignment.end,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            if (feed.tsunamiActive)
              MobileTsunamiHint(
                grade: feed.tsunamiGrade,
                prominent: feed.tsunamiWarningProminent,
                onTap: () => feed.selectView(SeismicView.tsunami),
              ),
            const Spacer(),
            actions,
          ],
        ),
        // Shake detection (station source estimation) card, KEVi's
        // kyoshin event, shown with or without EEWs; with neither, the
        // original "no active EEW" standby card.
        Align(
          alignment: Alignment.bottomLeft,
          child: AlertModule(
            key: const ValueKey('mobile-live-shake'),
            sourceEstimationOnly: true,
            showStandby: feed.alerts.isEmpty,
            layoutBuilder: (content, strip) => Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  content,
                  if (feed.alerts.isEmpty) ...[
                    const SizedBox(height: 6),
                    strip,
                  ],
                ],
              ),
            ),
          ),
        ),
        if (!feed.alerts.isEmpty) ...[
          const SizedBox(height: 8),
          MobileEewLiveCard(
            alerts: feed.alerts,
            sCountdown: (event) => mobileEewSCountdown(provider, event),
            returnToPrimary: feed.controller.settings.returnToPrimary,
          ),
        ],
      ],
    );
  }
}

String tsunamiGradeLabel(TsunamiGrade grade) => switch (grade) {
  TsunamiGrade.majorWarning => '大海啸警报',
  TsunamiGrade.warning => '海啸警报',
  TsunamiGrade.watch => '海啸注意报',
  TsunamiGrade.forecast => '海啸预报',
  TsunamiGrade.none => '海啸信息',
};

Color tsunamiGradeColor(TsunamiGrade grade) => switch (grade) {
  TsunamiGrade.majorWarning => const Color(0xFFC800FF),
  TsunamiGrade.warning => const Color(0xFFFF2800),
  TsunamiGrade.watch => const Color(0xFFFAF500),
  _ => const Color(0xFF66CCFF),
};

/// ①'s small tsunami hint (plan section 4). Prominent while a warning-level
/// bulletin waits behind a live EEW (rule 11). Tapping opens ③.
class MobileTsunamiHint extends StatelessWidget {
  const MobileTsunamiHint({
    super.key,
    required this.grade,
    required this.prominent,
    required this.onTap,
    this.label,
  });

  final TsunamiGrade grade;
  final bool prominent;
  final VoidCallback onTap;

  /// Overrides the default "(grade) in force" text.
  final String? label;

  @override
  Widget build(BuildContext context) {
    final color = tsunamiGradeColor(grade);
    return Semantics(
      button: true,
      label: '${tsunamiGradeLabel(grade)}生效中，查看海啸',
      child: GestureDetector(
        key: const ValueKey('mobile-tsunami-hint'),
        onTap: onTap,
        child: Container(
          padding: EdgeInsets.symmetric(
            horizontal: prominent ? 14 : 10,
            vertical: prominent ? 8 : 5,
          ),
          decoration: BoxDecoration(
            color: prominent ? color.withAlpha(0xD0) : const Color(0xCC16191D),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: color.withAlpha(0xB0)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.waves,
                size: prominent ? 16 : 13,
                color: prominent ? Colors.black : color,
              ),
              const SizedBox(width: 6),
              Text(
                label ?? '${tsunamiGradeLabel(grade)}生效中',
                style: TextStyle(
                  color: prominent ? Colors.black : Colors.white,
                  fontSize: prominent ? 13 : 11,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The view entry inside the seismic section. ③ is listed only while a
/// tsunami bulletin is in force and for 10 minutes after it clears.
class MobileSeismicViewSwitcher extends StatelessWidget {
  const MobileSeismicViewSwitcher({super.key, required this.feed});

  final SeismicFeed feed;

  @override
  Widget build(BuildContext context) {
    final views = [
      (SeismicView.live, '即时'),
      (SeismicView.information, '情报'),
      if (feed.tsunamiAvailable) (SeismicView.tsunami, '海啸'),
    ];
    return ClipRRect(
      borderRadius: BorderRadius.circular(16),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 12, sigmaY: 12),
        child: Container(
          padding: const EdgeInsets.all(3),
          decoration: BoxDecoration(
            color: const Color(0x8016191D),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: const Color(0x30FFFFFF)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final (view, label) in views)
                _segment(view, label, selected: feed.view == view),
            ],
          ),
        ),
      ),
    );
  }

  Widget _segment(SeismicView view, String label, {required bool selected}) {
    final badge = feed.badges.contains(view);
    final tsunami = view == SeismicView.tsunami;
    return Semantics(
      selected: selected,
      button: true,
      child: GestureDetector(
        key: ValueKey('mobile-seismic-view-${view.name}'),
        behavior: HitTestBehavior.opaque,
        onTap: () => feed.selectView(view),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: selected ? const Color(0x2882B1FF) : Colors.transparent,
            borderRadius: BorderRadius.circular(13),
            border: selected
                ? Border.all(color: const Color(0x5CB5DCFF))
                : null,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (tsunami) ...[
                Icon(
                  Icons.waves,
                  size: 12,
                  color: tsunamiGradeColor(feed.tsunamiGrade),
                ),
                const SizedBox(width: 4),
              ],
              Text(
                label,
                style: TextStyle(
                  color: selected ? const Color(0xFFE6F4FF) : Colors.white70,
                  fontSize: 11,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
                ),
              ),
              if (badge) ...[
                const SizedBox(width: 4),
                Container(
                  key: ValueKey('mobile-seismic-badge-${view.name}'),
                  width: 6,
                  height: 6,
                  decoration: const BoxDecoration(
                    color: Color(0xFFFF5252),
                    shape: BoxShape.circle,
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

/// ③: the tsunami cards (JmaTsunamiListCard), bulletins in force first.
class MobileTsunamiView extends StatelessWidget {
  const MobileTsunamiView({super.key, required this.provider});

  final QuakeProvider provider;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        provider.jmaTsunamiListenable,
        provider.internationalTsunamiListenable,
      ]),
      builder: (context, _) {
        final groups = <JmaTsunamiListGroup>[
          ...provider.jmaTsunamiListenable.value.where(
            (g) => g.grade != 'stationForecast' && g.grade != 'observation',
          ),
          ...provider.internationalTsunamiListenable.value,
        ]..sort((a, b) => (b.pinned ? 1 : 0) - (a.pinned ? 1 : 0));
        return Align(
          alignment: Alignment.bottomCenter,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: 460,
              maxHeight: MediaQuery.sizeOf(context).height * .6,
            ),
            child: Container(
              decoration: BoxDecoration(
                color: const Color(0xE0121318),
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: const Color(0x21FFFFFF)),
              ),
              clipBehavior: Clip.antiAlias,
              child: groups.isEmpty
                  ? const Padding(
                      padding: EdgeInsets.all(20),
                      child: Text(
                        '当前没有生效中的海啸信息',
                        style: TextStyle(color: Colors.white70, fontSize: 13),
                      ),
                    )
                  : ListView(
                      key: const PageStorageKey('mobile-tsunami-list'),
                      shrinkWrap: true,
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      children: [
                        for (final group in groups)
                          JmaTsunamiListCard(
                            key: ValueKey('mobile_tsunami_${group.key}'),
                            group: group,
                            scale: 1,
                          ),
                      ],
                    ),
            ),
          ),
        );
      },
    );
  }
}
