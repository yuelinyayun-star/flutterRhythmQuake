import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../models/quake_message.dart';
import '../../providers/map_state_provider.dart';
import '../../providers/quake_provider.dart';
import '../../widgets/ui/event_render_page.dart';
import '../shell/mobile_shell.dart';
import '../state/mobile_feed_models.dart';

/// What a report can do besides being read. Tests pass their own callbacks.
class MobileReportActions {
  const MobileReportActions({this.showOnMap, this.renderImage});

  /// Switch to the live tab and focus the event on the single map.
  final void Function(BuildContext context, MobileReport report)? showOnMap;

  /// Open the existing event image renderer (static poster, own map).
  final void Function(BuildContext context, MobileReport report)? renderImage;

  static bool supportsMap(MobileReport report) => switch (report) {
    CatalogReport() || TsunamiReport() => true,
    LiveInfoReport(:final event) => event.rawEvent != null,
    EndedEewReport() => false,
  };

  static bool supportsImage(MobileReport report) => switch (report) {
    CatalogReport() => true,
    LiveInfoReport(:final event) => !event.isVolcanoEvent,
    _ => false,
  };

  /// Actions backed by the app's providers, as the desktop list uses them.
  factory MobileReportActions.app(MobileShellController shell) =>
      MobileReportActions(
        showOnMap: (context, report) {
          final map = context.read<MapStateProvider>();
          final QuakeMessage? message = switch (report) {
            CatalogReport(:final message) => message,
            LiveInfoReport(:final event) => event.rawEvent,
            _ => null,
          };
          if (message != null) {
            map.selectHistoryEvent(message);
            map.resumeAutoZoom();
          }
          Navigator.of(context).popUntil((route) => route.isFirst);
          shell.value = MobileTab.live;
        },
        renderImage: (context, report) {
          final provider = context.read<QuakeProvider>();
          final (event, usgs) = switch (report) {
            CatalogReport(:final message) => (
              provider.informationMapEventFor(message),
              message.source == QuakeSourceType.usgs ? message : null,
            ),
            LiveInfoReport(:final event) => (event, null),
            _ => throw StateError('No image for ${report.runtimeType}'),
          };
          final target = provider.associatedJmaInformationFor(event);
          Navigator.of(context).push<void>(
            MaterialPageRoute(
              builder: (_) => EventRenderPage(
                event: target,
                usgsEvent: usgs,
                eventMatcher: provider.matchesInformationRenderEvent,
                cencIrMatcher: provider.informationRenderCencIrBinding,
                retainedCencIr: provider.retainedInformationRenderCencIr(
                  target,
                ),
              ),
            ),
          );
        },
      );
}
