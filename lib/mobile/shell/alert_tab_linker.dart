import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../components/mobile_glass.dart';
import '../live/alert_view_data.dart';
import '../state/mobile_feed.dart';
import '../state/mobile_feed_models.dart';
import 'mobile_shell.dart';

/// When a new alert arrives while another tab is open.
enum AlertAutoSwitch {
  /// Warnings switch to the live tab; forecasts show a banner. (Default.)
  warnings('警报级自动切换'),

  /// Every new alert switches to the live tab.
  all('全部自动切换'),

  /// Never switch; always show the banner.
  never('只显示横幅');

  const AlertAutoSwitch(this.label);
  final String label;
}

/// Phone-only preference, stored with the app's other preferences.
class AlertAutoSwitchPreference extends ValueNotifier<AlertAutoSwitch> {
  AlertAutoSwitchPreference._() : super(AlertAutoSwitch.warnings);

  static final instance = AlertAutoSwitchPreference._();
  static const key = 'mobile_alert_auto_switch';
  bool _loaded = false;

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    final prefs = await SharedPreferences.getInstance();
    value =
        AlertAutoSwitch.values.asNameMap()[prefs.getString(key)] ??
        AlertAutoSwitch.warnings;
  }

  Future<void> set(AlertAutoSwitch mode) async {
    value = mode;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(key, mode.name);
  }
}

/// Links alerts to tabs: a new alert either switches to the live tab or
/// shows a top banner (tap to switch), per [AlertAutoSwitchPreference].
/// New reports never interrupt; they only raise the reports badge.
class AlertTabLinker extends StatefulWidget {
  const AlertTabLinker({
    super.key,
    required this.controller,
    required this.child,
    this.resolver = resolveAppAlert,
    this.preference,
  });

  final MobileShellController controller;
  final Widget child;
  final AlertResolver resolver;

  /// Defaults to [AlertAutoSwitchPreference.instance].
  final ValueNotifier<AlertAutoSwitch>? preference;

  @override
  State<AlertTabLinker> createState() => _AlertTabLinkerState();
}

class _AlertTabLinkerState extends State<AlertTabLinker> {
  late final ActiveAlertsModel _alerts;
  late final ValueNotifier<AlertAutoSwitch> _preference;

  /// `key:level` pairs already acted on, so updates of the same alert do not
  /// re-trigger, but an escalation (forecast → warning) does.
  final _handled = <String>{};
  MobileAlert? _banner;

  @override
  void initState() {
    super.initState();
    _preference = widget.preference ?? AlertAutoSwitchPreference.instance;
    if (widget.preference == null) {
      AlertAutoSwitchPreference.instance.load();
    }
    _alerts = context.read<ActiveAlertsModel>()..addListener(_onAlerts);
    widget.controller.addListener(_onTab);
    // Alerts present at start-up are shown on the live tab already.
    _handled.addAll(_alerts.items.map(_id));
  }

  @override
  void dispose() {
    _alerts.removeListener(_onAlerts);
    widget.controller.removeListener(_onTab);
    super.dispose();
  }

  static String _id(MobileAlert a) => '${a.key}:${a.level.name}';

  void _onTab() {
    if (widget.controller.value == MobileTab.live && _banner != null) {
      setState(() => _banner = null);
    }
  }

  void _onAlerts() {
    final items = _alerts.items;
    final fresh = [
      for (final a in items)
        if (!_handled.contains(_id(a)) && a.level != AlertLevel.canceled) a,
    ];
    _handled
      ..retainAll(items.map(_id))
      ..addAll(items.map(_id));
    // Drop a banner whose alert has ended.
    if (_banner != null && !items.any((a) => a.key == _banner!.key)) {
      setState(() => _banner = null);
    }
    if (fresh.isEmpty || widget.controller.value == MobileTab.live) return;
    final top = fresh.first; // items are sorted most severe first
    final auto = switch (_preference.value) {
      AlertAutoSwitch.all => true,
      AlertAutoSwitch.warnings => top.level == AlertLevel.critical,
      AlertAutoSwitch.never => false,
    };
    if (auto) {
      _goLive();
    } else {
      setState(() => _banner = top);
    }
  }

  void _goLive() {
    Navigator.of(context).popUntil((route) => route.isFirst);
    widget.controller.value = MobileTab.live;
    if (_banner != null) setState(() => _banner = null);
  }

  @override
  Widget build(BuildContext context) {
    final banner = _banner;
    return Stack(
      fit: StackFit.expand,
      children: [
        widget.child,
        if (banner != null)
          Positioned(
            top: MediaQuery.paddingOf(context).top + 8,
            left: 12,
            right: 12,
            child: _AlertBanner(
              data: widget.resolver(context, banner),
              onTap: _goLive,
              onDismiss: () => setState(() => _banner = null),
            ),
          ),
      ],
    );
  }
}

class _AlertBanner extends StatelessWidget {
  const _AlertBanner({
    required this.data,
    required this.onTap,
    required this.onDismiss,
  });
  final AlertViewData data;
  final VoidCallback onTap;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final color = data.level == AlertLevel.critical
        ? MobileColors.warning
        : MobileColors.forecast;
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        key: const ValueKey('alert-banner'),
        onTap: onTap,
        borderRadius: BorderRadius.circular(16),
        child: MobileGlass(
          color: MobileColors.glassStrong,
          borderColor: color,
          padding: const EdgeInsets.fromLTRB(12, 10, 4, 10),
          child: Row(
            children: [
              Icon(
                data.isTsunami ? Icons.waves : Icons.warning_amber_rounded,
                color: color,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      data.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 12,
                        color: MobileColors.textSecondary,
                      ),
                    ),
                    Text(
                      [
                        data.place,
                        data.magnitude,
                      ].where((s) => s.isNotEmpty).join('  '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: MobileColors.textPrimary,
                      ),
                    ),
                  ],
                ),
              ),
              const Text(
                '查看',
                style: TextStyle(fontSize: 13, color: MobileColors.accent),
              ),
              IconButton(
                key: const ValueKey('alert-banner-dismiss'),
                onPressed: onDismiss,
                icon: const Icon(Icons.close, size: 18),
                color: MobileColors.textTertiary,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Settings tile for [AlertAutoSwitchPreference]; shown on phones only.
class AlertAutoSwitchSettingTile extends StatefulWidget {
  const AlertAutoSwitchSettingTile({super.key});

  @override
  State<AlertAutoSwitchSettingTile> createState() =>
      _AlertAutoSwitchSettingTileState();
}

class _AlertAutoSwitchSettingTileState
    extends State<AlertAutoSwitchSettingTile> {
  final _preference = AlertAutoSwitchPreference.instance;

  @override
  void initState() {
    super.initState();
    _preference.load();
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<AlertAutoSwitch>(
      valueListenable: _preference,
      builder: (context, mode, _) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '收到预警时切换到「即时」页',
            style: TextStyle(fontSize: 14, color: Colors.white),
          ),
          const SizedBox(height: 4),
          const Text(
            '仅手机界面。不切换时在页面顶部显示横幅，点击后切换。',
            style: TextStyle(fontSize: 12, color: Colors.white54),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final option in AlertAutoSwitch.values)
                MobileFilterChip(
                  key: ValueKey('alert-auto-switch-${option.name}'),
                  label: option.label,
                  selected: option == mode,
                  onTap: () => _preference.set(option),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
