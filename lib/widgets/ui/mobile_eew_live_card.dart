import 'dart:async';

import 'package:flutter/material.dart';

import '../../models/unified_quake_data.dart';
import '../../providers/quake_provider.dart';
import '../../services/location_service.dart';
import '../../services/native_eew_shindo.dart';
import '../../state/active_alerts.dart';
import '../../state/seismic_map_scope.dart' show dimmedAlertKeys;
import 'mobile_eew_card_host.dart' show mobileEewLocalIntensity;
import 'mobile_eew_card_presentation.dart';

/// S-wave countdown exactly as the floating card host computes it.
int? mobileEewSCountdown(QuakeProvider provider, UnifiedQuakeData event) =>
    event.depth >= 0 && !event.isAssumption
    ? provider.unifiedSCountdown(event)
    : null;

final _regions = <String, String?>{};
Object? _regionsAt;
final _localDisplays = Expando<(Object?, MobileEewLocalDisplay)>();

/// Local estimate exactly as the floating card host shows it, cached per
/// report and position like the host does.
MobileEewLocalDisplay mobileEewLocalDisplayForEvent(UnifiedQuakeData event) {
  final position = LocationService().currentPosition;
  final at = position == null ? null : (position.latitude, position.longitude);
  final cached = _localDisplays[event];
  if (cached != null && cached.$1 == at) return cached.$2;
  if (_regionsAt != at) {
    _regions.clear();
    _regionsAt = at;
  }
  final region = position == null
      ? null
      : _regions.putIfAbsent(
          event.source,
          () => NativeEewShindo.region(
            event.source,
            position.latitude,
            position.longitude,
          ),
        );
  final display = mobileEewLocalDisplay(
    event,
    region: region,
    latitude: position?.latitude,
    longitude: position?.longitude,
    intensity: region == null ? mobileEewLocalIntensity(event) : null,
  );
  _localDisplays[event] = (at, display);
  return display;
}

/// The live view's EEW card: the Android floating card
/// (MobileEewCardWindow.kt) in Flutter, fed by the same frame. The primary
/// alert is shown; others are reached by swiping left or right (no arrows)
/// and the card returns to the primary 8 seconds after the last swipe. With
/// two or more alerts each card carries its stable number.
class MobileEewLiveCard extends StatefulWidget {
  const MobileEewLiveCard({
    super.key,
    required this.alerts,
    required this.sCountdown,
    this.returnToPrimary = const Duration(seconds: 8),
  });

  final ActiveAlertsSnapshot alerts;

  /// See [mobileEewSCountdown].
  final int? Function(UnifiedQuakeData event) sCountdown;
  final Duration returnToPrimary;

  @override
  State<MobileEewLiveCard> createState() => _MobileEewLiveCardState();
}

class _MobileEewLiveCardState extends State<MobileEewLiveCard> {
  final _pages = PageController();
  Timer? _clock;
  Timer? _return;
  ActiveAlertKey? _primary;
  final _presentations = Expando<MobileEewCardPresentation>();

  @override
  void initState() {
    super.initState();
    _primary = widget.alerts.primary?.key;
    _clock = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void didUpdateWidget(MobileEewLiveCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    final primary = widget.alerts.primary?.key;
    if (primary != _primary) {
      _primary = primary;
      _return?.cancel();
      if (_pages.hasClients) _pages.jumpToPage(0);
    }
  }

  void _onPageChanged(int page) {
    _return?.cancel();
    if (page == 0) return;
    _return = Timer(widget.returnToPrimary, () {
      if (mounted && _pages.hasClients) {
        _pages.animateToPage(
          0,
          duration: const Duration(milliseconds: 280),
          curve: Curves.easeOut,
        );
      }
    });
  }

  @override
  void dispose() {
    _clock?.cancel();
    _return?.cancel();
    _pages.dispose();
    super.dispose();
  }

  Set<ActiveAlertKey> _dimmed = const {};

  @override
  Widget build(BuildContext context) {
    final alerts = widget.alerts.alerts;
    if (alerts.isEmpty) return const SizedBox.shrink();
    _dimmed = dimmedAlertKeys(alerts);
    final wide = MediaQuery.sizeOf(context).width >= 640;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: wide ? 8 : 0),
          child: _MeasuredPageView(
            controller: _pages,
            onPageChanged: _onPageChanged,
            children: [
              for (final alert in alerts)
                _card(alert, otherCount: alerts.length - 1),
            ],
          ),
        ),
      ),
    );
  }

  Widget _card(ActiveAlert alert, {required int otherCount}) {
    final event = alert.event;
    final presentation = _presentations[event] ??= MobileEewCardPresentation(
      event,
    );
    final frame = presentation.frame(
      local: mobileEewLocalDisplayForEvent(event),
      sCountdown: widget.sCountdown(event),
    );
    return _EewCardView(
      key: ValueKey(alert.key),
      frame: frame,
      displayIndex: alert.displayIndex,
      otherCount: alert.isPrimary ? otherCount : 0,
      dimmed: _dimmed.contains(alert.key),
      seconds: widget.sCountdown(event),
    );
  }
}

/// A PageView sized to its current child, so the card keeps its natural
/// height above the map.
class _MeasuredPageView extends StatefulWidget {
  const _MeasuredPageView({
    required this.controller,
    required this.onPageChanged,
    required this.children,
  });

  final PageController controller;
  final ValueChanged<int> onPageChanged;
  final List<Widget> children;

  @override
  State<_MeasuredPageView> createState() => _MeasuredPageViewState();
}

class _MeasuredPageViewState extends State<_MeasuredPageView> {
  final _heights = <int, double>{};
  int _page = 0;

  @override
  Widget build(BuildContext context) {
    if (widget.children.length == 1) return widget.children.single;
    final height = _heights[_page] ?? _heights.values.fold<double>(0, _max);
    return AnimatedContainer(
      duration: const Duration(milliseconds: 200),
      height: height == 0 ? 220 : height,
      child: PageView(
        controller: widget.controller,
        onPageChanged: (page) {
          setState(() => _page = page);
          widget.onPageChanged(page);
        },
        children: [
          for (var i = 0; i < widget.children.length; i++)
            OverflowBox(
              alignment: Alignment.topCenter,
              minHeight: 0,
              maxHeight: double.infinity,
              child: _SizeReporter(
                onSize: (size) {
                  if (_heights[i] != size.height) {
                    setState(() => _heights[i] = size.height);
                  }
                },
                child: widget.children[i],
              ),
            ),
        ],
      ),
    );
  }

  static double _max(double a, double b) => a > b ? a : b;
}

class _SizeReporter extends StatefulWidget {
  const _SizeReporter({required this.onSize, required this.child});
  final ValueChanged<Size> onSize;
  final Widget child;

  @override
  State<_SizeReporter> createState() => _SizeReporterState();
}

class _SizeReporterState extends State<_SizeReporter> {
  @override
  Widget build(BuildContext context) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final size = context.size;
      if (mounted && size != null) widget.onSize(size);
    });
    return widget.child;
  }
}

/// MobileEewCardWindow.kt's card body.
class _EewCardView extends StatelessWidget {
  const _EewCardView({
    super.key,
    required this.frame,
    required this.displayIndex,
    required this.otherCount,
    required this.dimmed,
    required this.seconds,
  });

  final Map<String, Object?> frame;
  final int? displayIndex;
  final int otherCount;
  final bool dimmed;
  final int? seconds;

  static const _primaryText = Color(0xFFE2E8F0);
  static const _secondaryText = Color(0xFF94A3B8);

  String _field(String key) => frame[key] as String? ?? '';

  @override
  Widget build(BuildContext context) {
    final title = _field('title');
    final time = _field('time');
    final place = _field('place');
    final magnitude = _field('magnitude');
    final depth = _field('depth');
    final sasmexType = _field('sasmexType');
    final sasmexSeverity = _field('sasmexSeverity');
    final special = _field('parameters');
    final countdown = _field('countdown');
    final urgent = seconds != null && seconds! <= 10;
    return Opacity(
      opacity: dimmed ? .62 : 1,
      child: Container(
        margin: const EdgeInsets.only(bottom: 4),
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
        decoration: BoxDecoration(
          color: const Color(0xF0121318),
          borderRadius: BorderRadius.circular(24),
          border: Border.all(color: const Color(0x21FFFFFF)),
          boxShadow: const [
            BoxShadow(color: Color(0x66000000), blurRadius: 13, offset: Offset(0, 6)),
          ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                if (displayIndex != null) ...[
                  _IndexBadge(index: displayIndex!, accent: Color(frame['accent'] as int)),
                  const SizedBox(width: 8),
                ],
                Expanded(
                  child: Text(
                    title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: _primaryText,
                      fontSize: 12,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
                if (otherCount > 0) ...[
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                    decoration: BoxDecoration(
                      color: const Color(0x1FFFFFFF),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      '另有 $otherCount 条',
                      style: const TextStyle(
                        color: _primaryText,
                        fontSize: 10,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ],
                if (time.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      time,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: _secondaryText,
                        fontSize: 10,
                      ),
                    ),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 10),
            IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (place.isNotEmpty)
                          Text(
                            place,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: _primaryText,
                              fontSize: 21,
                              height: 1.375,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        if (magnitude.isNotEmpty || depth.isNotEmpty)
                          _pair(magnitude, depth),
                        if (sasmexType.isNotEmpty || sasmexSeverity.isNotEmpty)
                          _pair(sasmexType, sasmexSeverity),
                        if (special.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text(
                              special,
                              maxLines: 3,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: _secondaryText,
                                fontSize: 13,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 14),
                  const VerticalDivider(width: 1, thickness: 1, color: Color(0x1AFFFFFF)),
                  const SizedBox(width: 14),
                  Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      const Text(
                        'S波倒计时',
                        style: TextStyle(color: _secondaryText, fontSize: 10),
                      ),
                      AnimatedScale(
                        scale: seconds != null && seconds! <= 5 ? 1.05 : 1,
                        duration: const Duration(milliseconds: 230),
                        child: Text(
                          countdown,
                          style: TextStyle(
                            color: urgent ? const Color(0xFFFBBF24) : _primaryText,
                            fontSize: 28,
                            fontWeight: FontWeight.bold,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(child: _localBox()),
                const SizedBox(width: 8),
                Expanded(
                  child: _metric(
                    label: _field('maximumLabel'),
                    value: _field('maximum'),
                    background: const BoxDecoration(color: Color(0x0FFFFFFF)),
                    stroke: const Color(0x14FFFFFF),
                    labelColor: const Color(0xFFCBD5E1),
                    valueColor: _primaryText,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Center(
              child: Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: const Color(0x38FFFFFF),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _pair(String a, String b) => Padding(
    padding: const EdgeInsets.only(top: 4),
    child: Wrap(
      spacing: 10,
      children: [
        for (final text in [a, b])
          if (text.isNotEmpty)
            Text(
              text,
              style: const TextStyle(
                color: _secondaryText,
                fontSize: 13,
                fontWeight: FontWeight.w500,
              ),
            ),
      ],
    ),
  );

  Widget _localBox() {
    final value = _field('local');
    final neutral = value.isEmpty || value == '—';
    final accent = Color(frame['localAccent'] as int? ?? 0xFF64748B);
    return _metric(
      label: _field('localLabel'),
      value: value,
      background: neutral
          ? const BoxDecoration(color: Color(0x0FFFFFFF))
          : BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  accent.withAlpha(0x47),
                  accent.withAlpha(0x24),
                ],
              ),
            ),
      stroke: neutral ? const Color(0x14FFFFFF) : accent.withAlpha(0x73),
      labelColor: neutral ? const Color(0xFFCBD5E1) : const Color(0xE6FFFFFF),
      valueColor: neutral ? _secondaryText : _primaryText,
    );
  }

  Widget _metric({
    required String label,
    required String value,
    required BoxDecoration background,
    required Color stroke,
    required Color labelColor,
    required Color valueColor,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: background.copyWith(
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: stroke),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              maxLines: 2,
              style: TextStyle(color: labelColor, fontSize: 12),
            ),
          ),
          Text(
            value,
            style: TextStyle(
              color: valueColor,
              fontSize: 24,
              fontWeight: FontWeight.bold,
            ),
          ),
        ],
      ),
    );
  }
}

class _IndexBadge extends StatelessWidget {
  const _IndexBadge({required this.index, required this.accent});
  final int index;
  final Color accent;

  @override
  Widget build(BuildContext context) => Container(
    width: 20,
    height: 20,
    alignment: Alignment.center,
    decoration: BoxDecoration(
      color: accent.withAlpha(0x40),
      shape: BoxShape.circle,
      border: Border.all(color: accent.withAlpha(0xB0)),
    ),
    child: Text(
      '$index',
      style: const TextStyle(
        color: Colors.white,
        fontSize: 11,
        fontWeight: FontWeight.bold,
      ),
    ),
  );
}
