import 'package:flutter/material.dart';

import '../../widgets/ui/app_page_background.dart';
import 'mobile_glass.dart';

/// Page frame for the phone tabs that do not show the map: the app's page
/// background image (as on the settings page) with one panel on top, a
/// header row and the content below, like the desktop earthquake list.
///
/// The panel is semi-opaque instead of blurred: the background is a static
/// image, and a live blur would re-run on every scroll frame.
class MobilePanelPage extends StatelessWidget {
  const MobilePanelPage({
    super.key,
    required this.title,
    required this.child,
    this.onBack,
    this.trailing,
    this.toolbar,
  });

  final String title;
  final Widget child;
  final VoidCallback? onBack;
  final Widget? trailing;

  /// Optional row under the header (filters).
  final Widget? toolbar;

  static const headerHeight = 48.0;

  @override
  Widget build(BuildContext context) {
    final padding = MediaQuery.paddingOf(context);
    return Stack(
      children: [
        const AppPageBackground(),
        Padding(
          padding: EdgeInsets.fromLTRB(
            10,
            padding.top + 8,
            10,
            padding.bottom + 10,
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: MobileColors.panel,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: MobileColors.border, width: .8),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Container(
                    color: MobileColors.panelHeader,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SizedBox(
                          height: headerHeight,
                          child: Row(
                            children: [
                              if (onBack != null)
                                IconButton(
                                  tooltip: '返回',
                                  onPressed: onBack,
                                  icon: const Icon(Icons.arrow_back, size: 20),
                                  color: MobileColors.accent,
                                )
                              else
                                const SizedBox(width: 14),
                              Expanded(
                                child: Text(
                                  title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 15,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                              ?trailing,
                              const SizedBox(width: 12),
                            ],
                          ),
                        ),
                        ?toolbar,
                      ],
                    ),
                  ),
                  const Divider(
                    height: 1,
                    thickness: .5,
                    color: MobileColors.border,
                  ),
                  Expanded(child: child),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}
