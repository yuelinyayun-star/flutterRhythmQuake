import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../widgets/ui/settings_controls.dart';
import '../components/mobile_glass.dart';
import '../live/alert_view_data.dart';
import '../state/mobile_feed.dart';
import '../state/mobile_feed_models.dart';
import 'mobile_shell.dart';

/// When a new alert arrives while another tab is open.
enum AlertAutoSwitch {
  /// Warnings switch to the live tab; forecasts show a banner. (Default.)
  warnings('仅警报级'),

  /// Every new alert switches to the live tab.
  all('全部预警'),

  /// Never switch; always show the banner.
  never('不切换');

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
    // The live card's title bar, as a one-line banner.
    final color = switch (data.level) {
      AlertLevel.critical => MobileColors.warning,
      AlertLevel.forecast => data.accent,
      AlertLevel.canceled => MobileColors.canceled,
    };
    return MobileGlass(
      color: MobileColors.panel,
      borderColor: data.level == AlertLevel.critical
          ? Colors.red
          : color.withAlpha(80),
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          key: const ValueKey('alert-banner'),
          onTap: onTap,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                height: 28,
                color: color.withAlpha(200),
                padding: const EdgeInsets.only(left: 10),
                child: Row(
                  children: [
                    Icon(
                      data.isTsunami ? Icons.waves : Icons.warning_amber,
                      size: 15,
                      color: Colors.white,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        data.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 12,
                          color: Colors.white,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    GestureDetector(
                      key: const ValueKey('alert-banner-dismiss'),
                      behavior: HitTestBehavior.opaque,
                      onTap: onDismiss,
                      child: const SizedBox(
                        width: 36,
                        height: 28,
                        child: Icon(
                          Icons.close,
                          size: 16,
                          color: Colors.white70,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 7, 10, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        [
                          data.place,
                          data.magnitude,
                        ].where((s) => s.isNotEmpty).join('   '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                          color: Colors.white,
                        ),
                      ),
                    ),
                    const Text(
                      '查看',
                      style: TextStyle(
                        fontSize: 12,
                        color: MobileColors.accent,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const Icon(
                      Icons.chevron_right,
                      size: 16,
                      color: MobileColors.accent,
                    ),
                  ],
                ),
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
      builder: (context, mode, _) => SettingsControlRow(
        title: '收到预警时切换到「即时」页',
        subtitle: '仅手机界面。不切换时在页面顶部显示横幅，点击后切换。',
        leading: Icons.sensors,
        control: Row(
          children: [
            for (final option in AlertAutoSwitch.values) ...[
              if (option != AlertAutoSwitch.values.first)
                const SizedBox(width: 8),
              Expanded(
                child: SettingsGlassAction(
                  key: ValueKey('alert-auto-switch-${option.name}'),
                  label: option.label,
                  emphasized: option == mode,
                  onPressed: () => _preference.set(option),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
