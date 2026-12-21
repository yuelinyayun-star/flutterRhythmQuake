import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../components/mobile_glass.dart';
import '../state/mobile_feed.dart';
import 'alert_view_data.dart';
import 'live_alert_panel.dart';

/// Everything drawn above the map on the live tab.
///
/// Calm state: map, a small status capsule, a few round buttons. Alerts
/// appear from the bottom ([LiveAlertPanel]). The station list and the
/// information panels are opened on demand instead of always on screen.
class LiveOverlay extends StatefulWidget {
  const LiveOverlay({
    super.key,
    required this.stations,
    required this.infoPanelBuilder,
    required this.onOpenSources,
    required this.onRecenter,
    required this.onOpenHistory,
    required this.sourceRevision,
    required this.connectedSources,
    this.resolver = resolveAppAlert,
  });

  /// Existing station summary (phone mode).
  final Widget stations;

  /// Existing information panels (tsunami, volcano, LPGM, CMT, ...), shown
  /// full width in a bottom sheet.
  final WidgetBuilder infoPanelBuilder;
  final VoidCallback onOpenSources;
  final VoidCallback onRecenter;
  final VoidCallback onOpenHistory;

  /// Fires when source statuses change; [connectedSources] reads the count.
  final ValueListenable<Object?> sourceRevision;
  final int Function() connectedSources;
  final AlertResolver resolver;

  @override
  State<LiveOverlay> createState() => _LiveOverlayState();
}

class _LiveOverlayState extends State<LiveOverlay> {
  bool _stationsOpen = false;

  void _openInfo() => showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    builder: (context) => FractionallySizedBox(
      heightFactor: .8,
      child: MobileGlass(
        radius: 20,
        color: MobileColors.glassStrong,
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
        child: Column(
          children: [
            Container(
              width: 36,
              height: 4,
              margin: const EdgeInsets.only(bottom: 8),
              decoration: BoxDecoration(
                color: Colors.white30,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            Expanded(child: widget.infoPanelBuilder(context)),
          ],
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final padding = MediaQuery.paddingOf(context);
    final hasAlerts = context.select<ActiveAlertsModel, bool>(
      (m) => !m.isEmpty,
    );
    return Stack(
      children: [
        Positioned(
          top: padding.top + 8,
          left: 0,
          right: 0,
          child: Center(
            child: _StatusCapsule(
              revision: widget.sourceRevision,
              connected: widget.connectedSources,
              onTap: widget.onOpenSources,
            ),
          ),
        ),
        Positioned(
          top: padding.top + 52,
          left: 12,
          bottom: padding.bottom + 12,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _RoundButton(
                key: const ValueKey('live-stations-toggle'),
                icon: _stationsOpen ? Icons.chevron_left : Icons.sensors,
                tooltip: _stationsOpen ? '收起测站' : '测站',
                selected: _stationsOpen,
                onTap: () => setState(() => _stationsOpen = !_stationsOpen),
              ),
              const SizedBox(height: 8),
              if (_stationsOpen)
                Flexible(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxHeight: MediaQuery.sizeOf(context).height * .45,
                    ),
                    child: SizedBox(
                      key: const ValueKey('live-stations'),
                      width: 76,
                      child: widget.stations,
                    ),
                  ),
                ),
            ],
          ),
        ),
        // Buttons move out of the way while an alert card is up.
        AnimatedPositioned(
          duration: const Duration(milliseconds: 280),
          curve: Curves.easeOutCubic,
          right: 12,
          bottom:
              padding.bottom +
              12 +
              (hasAlerts ? LiveAlertPanel.compactHeight + 24 : 0),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              _RoundButton(
                icon: Icons.info_outline,
                tooltip: '信息面板',
                onTap: _openInfo,
              ),
              const SizedBox(height: 8),
              _RoundButton(
                icon: Icons.history,
                tooltip: '预警历史',
                onTap: widget.onOpenHistory,
              ),
              const SizedBox(height: 8),
              _RoundButton(
                icon: Icons.my_location,
                tooltip: '回到中心',
                onTap: widget.onRecenter,
              ),
            ],
          ),
        ),
        Positioned(
          left: 0,
          right: 0,
          top: padding.top + 52,
          bottom: padding.bottom + 8,
          child: LiveAlertPanel(resolver: widget.resolver),
        ),
      ],
    );
  }
}

class _StatusCapsule extends StatelessWidget {
  const _StatusCapsule({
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
            radius: 18,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: ok
                        ? const Color(0xFF5FDF8F)
                        : const Color(0xFFFF8F00),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  ok ? '监测中 · $count 个来源连线' : '等待来源连线',
                  style: const TextStyle(
                    fontSize: 13,
                    color: MobileColors.textPrimary,
                  ),
                ),
                const SizedBox(width: 4),
                const Icon(
                  Icons.chevron_right,
                  size: 16,
                  color: MobileColors.textTertiary,
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _RoundButton extends StatelessWidget {
  const _RoundButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.selected = false,
  });
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  final bool selected;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: tooltip,
    child: MobileGlass(
      radius: 22,
      color: selected ? MobileColors.accentFill : MobileColors.glass,
      borderColor: selected ? MobileColors.accentBorder : MobileColors.border,
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: onTap,
          child: SizedBox.square(
            dimension: 44,
            child: Icon(icon, size: 20, color: MobileColors.textPrimary),
          ),
        ),
      ),
    ),
  );
}
