import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../components/mobile_glass.dart';
import '../state/mobile_feed.dart';
import 'alert_view_data.dart';
import 'live_alert_panel.dart';

/// Everything drawn above the map on the live tab, laid out like the phone
/// sketch in `design/mobile-sections-review.html`:
///
/// - top left: connection status;
/// - left column: station summary (existing widget);
/// - top right: information carousel (existing widget; it hides itself when
///   there is nothing to show);
/// - bottom right: map buttons;
/// - bottom: alert card ([LiveAlertPanel]).
///
/// The map stays visible in every state.
class LiveOverlay extends StatelessWidget {
  const LiveOverlay({
    super.key,
    required this.stations,
    required this.infoPanel,
    required this.onOpenSources,
    required this.onRecenter,
    required this.onOpenHistory,
    required this.sourceRevision,
    required this.connectedSources,
    this.resolver = resolveAppAlert,
  });

  /// Existing station summary (phone mode), 76 wide.
  final Widget stations;

  /// Existing information carousel (detection, tsunami, volcano, ...).
  final Widget infoPanel;
  final VoidCallback onOpenSources;
  final VoidCallback onRecenter;
  final VoidCallback onOpenHistory;

  /// Fires when source statuses change; [connectedSources] reads the count.
  final ValueListenable<Object?> sourceRevision;
  final int Function() connectedSources;
  final AlertResolver resolver;

  static const stationsWidth = 76.0;
  static const infoWidth = 170.0;
  static const _edge = 12.0;
  static const _statusHeight = 28.0;

  @override
  Widget build(BuildContext context) {
    final padding = MediaQuery.paddingOf(context);
    final hasAlerts = context.select<ActiveAlertsModel, bool>(
      (m) => !m.isEmpty,
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final top = padding.top + 8;
        final columnsTop = top + _statusHeight + 8;
        final alertTop =
            constraints.maxHeight -
            padding.bottom -
            8 -
            (hasAlerts ? LiveAlertPanel.compactHeight + 8 : 0);
        // Same proportions as the old phone layout: the side columns use the
        // upper part of the map and leave the centre free.
        final columnsHeight = math.max(
          0.0,
          math.min(
            alertTop - columnsTop - 56,
            ((constraints.maxHeight - columnsTop) * .5).clamp(264.0, 340.0),
          ),
        );
        final infoWidth = math.min(
          LiveOverlay.infoWidth,
          constraints.maxWidth - stationsWidth - _edge * 3 - 40,
        );
        return Stack(
          children: [
            Positioned(
              top: top,
              left: _edge,
              child: _StatusPill(
                revision: sourceRevision,
                connected: connectedSources,
                onTap: onOpenSources,
              ),
            ),
            Positioned(
              key: const ValueKey('live-stations'),
              top: columnsTop,
              left: _edge,
              width: stationsWidth,
              height: columnsHeight,
              child: stations,
            ),
            if (infoWidth > 100)
              Positioned(
                key: const ValueKey('live-info-panel'),
                top: columnsTop,
                right: _edge,
                width: infoWidth,
                height: columnsHeight,
                child: Align(alignment: Alignment.topRight, child: infoPanel),
              ),
            AnimatedPositioned(
              duration: const Duration(milliseconds: 240),
              curve: Curves.easeOutCubic,
              right: _edge,
              bottom: constraints.maxHeight - alertTop + 4,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  MobileRoundButton(
                    icon: Icons.history,
                    tooltip: '查看历史',
                    onTap: onOpenHistory,
                  ),
                  const SizedBox(height: 8),
                  MobileRoundButton(
                    icon: Icons.my_location,
                    tooltip: '回到中心',
                    onTap: onRecenter,
                  ),
                ],
              ),
            ),
            Positioned(
              left: 0,
              right: 0,
              top: columnsTop,
              bottom: padding.bottom + 8,
              child: LiveAlertPanel(resolver: resolver),
            ),
          ],
        );
      },
    );
  }
}

class _StatusPill extends StatelessWidget {
  const _StatusPill({
    required this.revision,
    required this.connected,
    required this.onTap,
  });
  final ValueListenable<Object?> revision;
  final int Function() connected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<Object?>(
      valueListenable: revision,
      builder: (context, _, _) {
        final count = connected();
        final ok = count > 0;
        return GestureDetector(
          key: const ValueKey('live-status-capsule'),
          onTap: onTap,
          child: MobileGlass(
            radius: 6,
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: SizedBox(
              height: LiveOverlay._statusHeight,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.sensors,
                    size: 14,
                    color: ok
                        ? const Color(0xFF5FDF8F)
                        : const Color(0xFFFF8F00),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    ok ? '监测中 · $count 个来源连线' : '等待来源连线',
                    style: const TextStyle(
                      fontSize: 12,
                      color: Color(0xFFDDDDDD),
                    ),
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
