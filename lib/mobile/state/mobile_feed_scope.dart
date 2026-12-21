import 'package:flutter/widgets.dart';
import 'package:provider/provider.dart';

import '../../providers/quake_provider.dart';
import 'mobile_feed.dart';

export 'mobile_feed.dart';
export 'mobile_feed_models.dart';

/// Provides [ActiveAlertsModel] and [ReportFeedModel] to the phone UI.
///
/// Pages listen to exactly one of them, e.g.
/// `context.select<ActiveAlertsModel, List<MobileAlert>>((m) => m.items)`,
/// so an alert update does not rebuild the reports list and vice versa.
class MobileFeedScope extends StatelessWidget {
  const MobileFeedScope({super.key, required this.builder, this.source});

  final WidgetBuilder builder;

  /// Defaults to the app's [QuakeProvider]. Tests pass a fake.
  final MobileFeedSource? source;

  @override
  Widget build(BuildContext context) {
    MobileFeedSource feed(BuildContext context) =>
        source ?? QuakeProviderFeedSource(context.read<QuakeProvider>());
    return MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (c) => ActiveAlertsModel(feed(c))),
        ChangeNotifierProvider(create: (c) => ReportFeedModel(feed(c))),
      ],
      child: Builder(builder: builder),
    );
  }
}
