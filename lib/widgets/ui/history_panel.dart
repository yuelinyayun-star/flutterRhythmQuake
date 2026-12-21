import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:latlong2/latlong.dart';
import '../../providers/quake_provider.dart';
import '../../providers/map_state_provider.dart';
import '../../core/calculator.dart';
import '../../models/eew_event_group.dart';
import '../../core/utils/quake_time.dart';
import '../../models/unified_quake_data.dart';
import '../../models/unified_event_presentation.dart';
import '../../core/cwa_intensity_prediction.dart';
import '../../core/intensity_class.dart';
import '../map/ka_shindo_marker_style.dart';
import '../../services/debug/history_replay.dart';
import 'history_replay_controls.dart';
import 'settings_controls.dart';

class HistoryPanel extends StatelessWidget {
  const HistoryPanel({super.key, this.active = true});
  final bool active;

  @override
  Widget build(BuildContext context) {
    final provider = context.read<QuakeProvider>();
    return ValueListenableBuilder<int>(
      valueListenable: provider.historyListenable,
      builder: (context, _, child) {
        final groups = provider.eewHistory;

        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
              child: HistoryReplayControls(
                controller: provider.historyReplay,
                allowImport: false,
                onPlaybackStarted: () =>
                    Scaffold.maybeOf(context)?.closeDrawer(),
              ),
            ),
            Expanded(
              child: groups.isEmpty
                  ? const Center(
                      child: Text(
                        '暂无历史记录',
                        style: TextStyle(color: SettingsControlStyle.muted),
                      ),
                    )
                  : ListView.separated(
                      padding: const EdgeInsets.all(12),
                      itemCount: groups.length,
                      separatorBuilder: (context, index) =>
                          const SizedBox(height: 8),
                      itemBuilder: (context, index) {
                        return _EewEventGroupCard(
                          key: ValueKey(
                            '${groups[index].latest.source}:${groups[index].eventId}',
                          ),
                          group: groups[index],
                          active: active,
                        );
                      },
                    ),
            ),
          ],
        );
      },
    );
  }
}

class _EewEventGroupCard extends StatefulWidget {
  final EewEventGroup group;
  final bool active;

  const _EewEventGroupCard({
    super.key,
    required this.group,
    required this.active,
  });

  @override
  State<_EewEventGroupCard> createState() => _EewEventGroupCardState();
}

class _EewEventGroupCardState extends State<_EewEventGroupCard> {
  static const double _badgeSize = 42;
  bool _expanded = false;
  bool _exporting = false;
  bool _loading = false;
  int _loadGeneration = 0;
  EewEventGroup? _loadedGroup;

  @override
  void dispose() {
    _loadGeneration++;
    _loadedGroup = null;
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant _EewEventGroupCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.active || !identical(oldWidget.group, widget.group)) {
      _loadGeneration++;
      _loadedGroup = null;
      _loading = false;
      if (!widget.active) _expanded = false;
      if (_expanded) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _expanded && widget.active) _loadExpandedReports();
        });
      }
    }
  }

  EewEventGroup _current(QuakeProvider provider) =>
      provider.eewHistory.firstWhere(
        (group) =>
            group.eventId == widget.group.eventId &&
            group.latest.source == widget.group.latest.source,
        orElse: () => widget.group,
      );

  Future<void> _loadExpandedReports() async {
    final provider = context.read<QuakeProvider>();
    final current = _current(provider);
    if (!current.hasDeferredReports) return;
    // Directory records already retain the exact display summary and badge
    // metadata. Expanding report rows must not hydrate every original body.
    if (current.storedReports!.payloads.values.every(
      (ref) => ref.fileId != null,
    )) {
      return;
    }
    final generation = ++_loadGeneration;
    setState(() => _loading = true);
    try {
      final loaded = await provider.loadHistoryReports(current);
      if (!mounted ||
          generation != _loadGeneration ||
          !_expanded ||
          !widget.active) {
        return;
      }
      setState(() {
        _loadedGroup = loaded;
        _loading = false;
      });
    } catch (error) {
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _loading = false;
        _expanded = false;
        _loadedGroup = null;
      });
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('历史报文加载失败：$error')));
    }
  }

  void _toggleExpanded() {
    setState(() {
      _expanded = !_expanded;
      if (!_expanded) {
        _loadGeneration++;
        _loadedGroup = null;
        _loading = false;
      }
    });
    if (_expanded) _loadExpandedReports();
  }

  Future<void> _replayAction({required bool export}) async {
    if (_exporting) return;
    setState(() => _exporting = true);
    try {
      final provider = context.read<QuakeProvider>();
      final current = _current(provider);
      if (export) {
        final loaded =
            current.storedStations == null && !current.hasDeferredReports
            ? current
            : await provider.loadHistoryStationFrames(current);
        if (!mounted) return;
        final package = HistoryReplayPackage.fromGroup(loaded);
        setState(() => _exporting = true);
        final saved = await exportHistoryReplay(package);
        if (mounted && saved) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(const SnackBar(content: Text('回放包已导出')));
        }
      } else {
        final controller = context.read<QuakeProvider>().historyReplay;
        controller.loadStoredGroup(current, provider.eewHistory);
        await controller.playPrepared();
        if (controller.active && mounted) {
          Scaffold.maybeOf(context)?.closeDrawer();
        }
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${export ? '导出' : '回放'}失败：$error')),
        );
      }
    } finally {
      if (mounted && _exporting) setState(() => _exporting = false);
    }
  }

  Color _colorFromClass(String className) {
    switch (className) {
      case 'purple':
        return const Color(0xFF7F007F);
      case 'dark-red':
        return const Color(0xFFAF0000);
      case 'red':
        return const Color(0xFFDF0F0F);
      case 'dark-orange':
        return const Color(0xFFFF4F00);
      case 'orange':
        return const Color(0xFFFF8F00);
      case 'yellow':
        return const Color(0xFFF7E757);
      case 'green':
        return const Color(0xFF5FDF8F);
      case 'blue':
        return const Color(0xFF3FAFFF);
      case 'sky-blue':
        return const Color(0xFF5FCFFF);
      case 'dark-gray':
        return const Color(0xFF9F9F9F);
      case 'gray':
      default:
        return const Color(0xFFCFCFCF);
    }
  }

  Color _eventColor(UnifiedQuakeData event) {
    final cwa = cwaEewBadgeIntensity(event);
    if (cwa != null) {
      return KaShindoMarkerStyle.colorForLevel(
        CwaIntensityPrediction.markerLevels[cwa.rank],
      );
    }
    final estimated = estimatedNewApiEewBadgeIntensity(event);
    final forcedInfo = forcedInfoIntensityValue(event);
    return _colorFromClass(
      estimated == null
          ? (forcedInfo == null
                ? event.className
                : intensityClassName(double.parse(forcedInfo)))
          : intensityClassName(estimated.toDouble()),
    );
  }

  UnifiedEventPresentation _presentation(UnifiedQuakeData event) =>
      UnifiedEventPresentation.fromEvent(
        event,
        sourceSummary:
            widget.group.storedReports?.payloads[event]?.sasmexFields,
      );

  @override
  Widget build(BuildContext context) {
    final latest = widget.group.latest;
    final color = _eventColor(latest);
    final reports = (_loadedGroup ?? widget.group).reports;
    final hasMultiple = reports.length > 1;
    final savedReports = widget.group.savedReportCount;

    return Material(
      color: SettingsControlStyle.field,
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        onTap: () {
          final dest = LatLng(latest.lat ?? 0, latest.lng ?? 0);
          if (QuakeCalculator.isUsableMapCoordinate(
            dest.latitude,
            dest.longitude,
          )) {
            final mapState = context.read<MapStateProvider>();
            mapState.pauseAutoZoom();
            mapState.animatedMove(dest, 7.0);
          }
        },
        borderRadius: BorderRadius.circular(8),
        child: Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: color.withValues(alpha: 0.3), width: 1),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              _buildMainRow(latest, color),
              SizedBox(
                height: 32 + MediaQuery.textScalerOf(context).scale(11) * 1.4,
                child: Row(
                  children: [
                    Expanded(
                      child: InkWell(
                        onTap: hasMultiple ? _toggleExpanded : null,
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Flexible(
                              child: Text(
                                '${widget.group.latestReportNumber}报'
                                '${savedReports > 0 && savedReports < reports.length ? ' · $savedReports 报有报文' : ''}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: color.withValues(alpha: 0.8),
                                  fontSize: 11,
                                  height: 1.4,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                            if (hasMultiple) ...[
                              const SizedBox(width: 4),
                              Icon(
                                _expanded
                                    ? Icons.expand_less
                                    : Icons.expand_more,
                                color: color.withValues(alpha: 0.6),
                                size: 14,
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: savedReports > 0 ? '回放已保存报文' : '未保存原始报文',
                      onPressed: savedReports > 0 && !_exporting
                          ? () => _replayAction(export: false)
                          : null,
                      icon: const Icon(Icons.play_arrow, size: 20),
                    ),
                    IconButton(
                      tooltip: '导出回放包',
                      onPressed: savedReports > 0 && !_exporting
                          ? () => _replayAction(export: true)
                          : null,
                      icon: const Icon(Icons.file_download_outlined, size: 20),
                    ),
                  ],
                ),
              ),
              if (hasMultiple && _expanded)
                if (_loading)
                  const Padding(
                    padding: EdgeInsets.all(12),
                    child: SizedBox(
                      height: 16,
                      width: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  )
                else
                  _buildReportList(reports, color),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildMainRow(UnifiedQuakeData event, Color color) {
    final sasmex = event.source == 'sasmex' ? _presentation(event) : null;
    final scaler = MediaQuery.textScalerOf(context);
    final titleHeight = scaler.scale(13) * 1.35 * 2;
    final infoHeight = scaler.scale(11) * 1.4;
    final apiHeight = scaler.scale(9) * 1.4;
    final magnitude = event.magnitude >= 0
        ? 'M${event.magnitude.toStringAsFixed(1)}'
        : '規模 調査中';
    final depth = event.isAssumption
        ? '仮定震源要素'
        : event.depthText.isNotEmpty
        ? event.depthText
        : event.depth >= 0
        ? '深${event.depth.round()}km'
        : '深度 --';

    return SizedBox(
      key: ValueKey('history-summary-${widget.group.eventId}'),
      height: 24 + titleHeight + 4 + infoHeight * 3 + 2 + apiHeight,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          children: [
            _buildBadge(event, color),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(
                    height: titleHeight,
                    child: Row(
                      children: [
                        Expanded(
                          child: Tooltip(
                            message: event.displayTitleText,
                            child: Text(
                              event.displayTitleText,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 13,
                                height: 1.35,
                                fontWeight: FontWeight.w600,
                              ),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ),
                        if (event.displayReportNumText.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(left: 6),
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 90),
                              child: Tooltip(
                                message: event.displayReportNumText,
                                child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 6,
                                      vertical: 1,
                                    ),
                                    decoration: BoxDecoration(
                                      color: color.withValues(alpha: 0.2),
                                      borderRadius: BorderRadius.circular(4),
                                    ),
                                    child: Text(
                                      event.displayReportNumText,
                                      style: TextStyle(
                                        color: color,
                                        fontSize: 10,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 4),
                  _summaryLine(
                    sasmex?.timeText ??
                        QuakeTime.formatUnifiedOriginClock(
                          event,
                          includeSeconds: false,
                        ),
                    infoHeight,
                  ),
                  _summaryLine(
                    sasmex?.secondaryText ?? event.plumMissingParametersText ?? '$magnitude  $depth',
                    infoHeight,
                  ),
                  _summaryLine(
                    !event.hasKmaDisplayLocation && _isInvestigatingHypocenter(event.hypocenter)
                        ? '震源 調査中'
                        : event.displayHypocenter,
                    infoHeight,
                  ),
                  const SizedBox(height: 2),
                  _summaryLine(event.apiTypeLabel, apiHeight, api: true),
                ],
              ),
            ),
            const Icon(
              Icons.location_searching,
              color: Colors.white24,
              size: 18,
            ),
          ],
        ),
      ),
    );
  }

  Widget _summaryLine(String text, double height, {bool api = false}) {
    return SizedBox(
      height: height,
      width: double.infinity,
      child: Tooltip(
        message: text,
        child: Text(
          text,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: api ? Colors.white54 : SettingsControlStyle.muted,
            fontSize: api ? 9 : 11,
            height: 1.4,
            fontWeight: api ? FontWeight.w600 : FontWeight.normal,
          ),
        ),
      ),
    );
  }

  Widget _buildBadge(UnifiedQuakeData event, Color color) {
    final estimated = estimatedEewIntensityValue(event);
    final forcedInfoIntensity = forcedInfoIntensityValue(event);
    final sasmex = event.source == 'sasmex' ? _presentation(event) : null;
    final intensity =
        sasmex?.intensityValue ??
        (event.isEew
            ? unifiedEewIntensityValue(event)
            : forcedInfoIntensity ?? event.maxIntensity);
    if (event.useShindo) {
      final text = intensity;
      final hasSub =
          text.length > 1 && (text.contains('弱') || text.contains('強'));
      final mainChar = hasSub ? text.substring(0, 1) : text;
      final subChar = hasSub ? text.substring(1) : '';

      return Container(
        width: _badgeSize,
        height: _badgeSize,
        decoration: BoxDecoration(
          color: color.withOpacity(0.15),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: color.withOpacity(0.4), width: 1),
        ),
        alignment: Alignment.center,
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              FittedBox(
                fit: BoxFit.scaleDown,
                child: subChar.isEmpty
                    ? Text(
                        mainChar,
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w900,
                          color: color,
                          height: 1,
                        ),
                      )
                    : Row(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            mainChar,
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w900,
                              color: color,
                              height: 1,
                            ),
                          ),
                          Text(
                            subChar,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w900,
                              color: color,
                              height: 1,
                            ),
                          ),
                        ],
                      ),
              ),
              Text(
                estimated == null ? '震度' : '预估震度',
                style: TextStyle(
                  fontSize: 6,
                  fontWeight: FontWeight.w500,
                  color: color,
                  height: 1,
                ),
              ),
            ],
          ),
        ),
      );
    }

    final value = double.tryParse(intensity);
    final display = isKmaEewReportedZeroIntensity(event)
        ? '0'
        : value != null
        ? (estimated != null && value == 0
              ? '0'
              : unifiedRomanIntensityLabel(intensity))
        : intensity;

    return Container(
      width: _badgeSize,
      height: _badgeSize,
      decoration: BoxDecoration(
        color: color.withOpacity(0.15),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: color.withOpacity(0.4), width: 1),
      ),
      alignment: Alignment.center,
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                display,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w900,
                  color: color,
                  height: 1,
                ),
              ),
            ),
            Text(
              sasmex?.intensityLabel ??
                  (estimated == null && forcedInfoIntensity == null
                      ? '烈度'
                      : '预估烈度'),
              style: TextStyle(
                fontSize: 6,
                fontWeight: FontWeight.w500,
                color: color,
                height: 1,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildReportList(List<UnifiedQuakeData> reports, Color color) {
    return Container(
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.12),
        borderRadius: const BorderRadius.vertical(bottom: Radius.circular(8)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Divider(height: 1, color: SettingsControlStyle.divider),
          ...reports.map((report) => _buildReportRow(report, color)),
        ],
      ),
    );
  }

  Widget _buildReportRow(UnifiedQuakeData report, Color groupColor) {
    final reportColor = _eventColor(report);

    return InkWell(
      onTap: () {
        final dest = LatLng(report.lat ?? 0, report.lng ?? 0);
        if (QuakeCalculator.isUsableMapCoordinate(
          dest.latitude,
          dest.longitude,
        )) {
          final mapState = context.read<MapStateProvider>();
          mapState.pauseAutoZoom();
          mapState.animatedMove(dest, 7.0);
        }
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _buildBadge(report, reportColor),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 4,
                    runSpacing: 2,
                    children: [
                      if (report.displayReportNumText.isNotEmpty)
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 1,
                          ),
                          decoration: BoxDecoration(
                            color: groupColor.withOpacity(0.2),
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Text(
                            report.displayReportNumText,
                            style: TextStyle(
                              color: groupColor,
                              fontSize: 10,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      if (report.isFinal) ...[
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 4,
                            vertical: 0.5,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.green.withOpacity(0.2),
                            borderRadius: BorderRadius.circular(3),
                          ),
                          child: const Text(
                            '最終',
                            style: TextStyle(
                              color: Colors.green,
                              fontSize: 9,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                      if (report.isCanceled) ...[
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 4,
                            vertical: 0.5,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.grey.withOpacity(0.2),
                            borderRadius: BorderRadius.circular(3),
                          ),
                          child: const Text(
                            '取消',
                            style: TextStyle(
                              color: Colors.grey,
                              fontSize: 9,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                      if (report.isWarn) ...[
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 4,
                            vertical: 0.5,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.red.withOpacity(0.2),
                            borderRadius: BorderRadius.circular(3),
                          ),
                          child: const Text(
                            '警報',
                            style: TextStyle(
                              color: Colors.red,
                              fontSize: 9,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 3),
                  Text(
                    !report.hasKmaDisplayLocation && _isInvestigatingHypocenter(report.hypocenter)
                        ? '震源 調査中'
                        : report.displayHypocenter,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                    ),
                    softWrap: true,
                  ),
                  const SizedBox(height: 2),
                  Text(
                    _formatInfo(report),
                    style: const TextStyle(color: Colors.white54, fontSize: 11),
                  ),
                  if (report.apiTypeLabel.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      report.apiTypeLabel,
                      style: TextStyle(
                        color: Colors.white38,
                        fontSize: 9,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const Icon(
              Icons.location_searching,
              color: Colors.white24,
              size: 16,
            ),
          ],
        ),
      ),
    );
  }

  String _formatInfo(UnifiedQuakeData event) {
    if (event.plumMissingParametersText case final text?) {
      return '${event.hypocenter}  $text';
    }
    if (event.source == 'sasmex') {
      final display = _presentation(event);
      return '${display.secondaryText}\n${display.timeText}';
    }
    final hypocenterInvestigating = _isInvestigatingHypocenter(
      event.hypocenter,
    );
    final magnitudeInvestigating = event.magnitude < 0;
    if (hypocenterInvestigating && magnitudeInvestigating) {
      return '震源 調査中  規模 調査中';
    }
    if (event.isAssumption) return '${event.hypocenter}  仮定震源要素';
    final magStr = !magnitudeInvestigating
        ? 'M${event.magnitude.toStringAsFixed(1)}'
        : '規模 調査中';
    final depthStr = event.depthText.isNotEmpty
        ? event.depthText
        : (event.depth >= 0 ? '深${event.depth.round()}km' : '深度 --');
    final timeStr = QuakeTime.formatUnifiedOriginClock(
      event,
      includeSeconds: false,
    );
    final locationText = hypocenterInvestigating ? '' : event.displayHypocenter;
    return [
      timeStr,
      magStr,
      depthStr,
      locationText,
    ].where((item) => item.isNotEmpty).join('  ');
  }

  bool _isInvestigatingHypocenter(String value) {
    final text = value.trim();
    return text.isEmpty ||
        text.contains('調査中') ||
        text.contains('调查中') ||
        text == '不明' ||
        text == '不詳' ||
        text.toLowerCase() == 'unknown';
  }
}
