import 'dart:ui';

import 'package:flutter/material.dart';

/// Phone palette. Values are the ones the desktop panels already use
/// (alert card, earthquake list, map buttons, settings page), so the phone
/// screens read as the same app.
abstract final class MobileColors {
  static const page = Color(0xFF020208);

  /// Alert card body and list background (desktop `0xCC0D0D0D`).
  static const panel = Color(0xCC0D0D0D);

  /// Earthquake list header / filter bar (desktop `0xCC141416`).
  static const panelHeader = Color(0xCC141416);

  /// Map overlay glass (design sketch `#0007`).
  static const glass = Color(0x77000000);

  /// Round map buttons (desktop `0xCC1A1A1A`).
  static const button = Color(0xCC1A1A1A);

  /// Bottom sheet / dialog surface.
  static const glassStrong = Color(0xE6141416);
  static const border = Color(0x14FFFFFF);
  static const hairline = Color(0x0AFFFFFF);
  static const accent = Color(0xFF82B1FF);
  static const buttonIcon = Colors.blueAccent;
  static const textPrimary = Colors.white;
  static const textSecondary = Color(0x80FFFFFF);
  static const textTertiary = Color(0x66FFFFFF);
  static const warning = Color(0xFFDF0F0F);
  static const forecast = Color(0xFFFF8F00);
  static const canceled = Color(0xFF9F9F9F);
}

/// Frosted panel in the desktop style: radius 10, blur 10, thin border.
class MobileGlass extends StatelessWidget {
  const MobileGlass({
    super.key,
    required this.child,
    this.radius = 10,
    this.color = MobileColors.glass,
    this.borderColor = MobileColors.border,
    this.padding = EdgeInsets.zero,
    this.blur = 10,
    this.shadow,
  });

  final Widget child;
  final double radius;
  final Color color;
  final Color borderColor;
  final EdgeInsetsGeometry padding;
  final double blur;
  final List<BoxShadow>? shadow;

  @override
  Widget build(BuildContext context) {
    final shape = BorderRadius.circular(radius);
    return DecoratedBox(
      decoration: BoxDecoration(borderRadius: shape, boxShadow: shadow),
      child: ClipRRect(
        borderRadius: shape,
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: blur, sigmaY: blur),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: color,
              borderRadius: shape,
              border: Border.all(color: borderColor, width: .8),
            ),
            child: Padding(padding: padding, child: child),
          ),
        ),
      ),
    );
  }
}

/// Intensity badge as drawn by the desktop alert card and earthquake list:
/// tinted square, thin border, large value and an optional small caption.
class MobileIntensityBadge extends StatelessWidget {
  const MobileIntensityBadge({
    super.key,
    required this.value,
    required this.color,
    this.caption = '',
    this.size = 52,
    this.radius,
  });

  final String value;
  final Color color;

  /// Small text under the value (alert card: "最大震度").
  final String caption;
  final double size;
  final double? radius;

  @override
  Widget build(BuildContext context) {
    final shown = value.isEmpty ? '-' : value;
    // Shindo with +/- (5+, 6-) draws the sign smaller, like the desktop list.
    final split =
        shown.length == 2 && (shown.endsWith('+') || shown.endsWith('-'));
    final big = TextStyle(
      fontSize: size * (caption.isEmpty ? .47 : .4),
      fontWeight: FontWeight.w900,
      color: color,
      height: 1,
    );
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: color.withValues(alpha: .12),
        borderRadius: BorderRadius.circular(radius ?? size * .08),
        border: Border.all(color: color.withValues(alpha: .4), width: .8),
      ),
      padding: EdgeInsets.symmetric(horizontal: size * .05),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          FittedBox(
            fit: BoxFit.scaleDown,
            child: split
                ? Row(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(shown[0], style: big),
                      Text(
                        shown[1],
                        style: big.copyWith(fontSize: big.fontSize! * .7),
                      ),
                    ],
                  )
                : Text(shown, style: big),
          ),
          if (caption.isNotEmpty) ...[
            SizedBox(height: size * .06),
            Text(
              caption,
              maxLines: 1,
              overflow: TextOverflow.clip,
              style: TextStyle(
                fontSize: size * .17,
                color: color,
                fontWeight: FontWeight.w600,
                height: 1,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Small tinted tag (source label in the desktop list).
class MobileTag extends StatelessWidget {
  const MobileTag({super.key, required this.label, required this.color});
  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
    decoration: BoxDecoration(
      color: color.withValues(alpha: .15),
      borderRadius: BorderRadius.circular(3),
    ),
    child: Text(
      label,
      style: TextStyle(fontSize: 10, color: color, fontWeight: FontWeight.w600),
    ),
  );
}

/// Filter chip in the desktop list style ("JMA(5)").
class MobileFilterChip extends StatelessWidget {
  const MobileFilterChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.color = MobileColors.accent,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      selected: selected,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        // 32dp touch target around a small chip.
        child: Container(
          constraints: const BoxConstraints(minHeight: 32),
          alignment: Alignment.center,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color: selected
                  ? color.withValues(alpha: .2)
                  : Colors.white.withValues(alpha: .04),
              borderRadius: BorderRadius.circular(4),
              border: Border.all(
                color: selected
                    ? color.withValues(alpha: .5)
                    : Colors.white.withValues(alpha: .08),
                width: .5,
              ),
            ),
            child: Text(
              label,
              style: TextStyle(
                fontSize: 12,
                color: selected ? color : Colors.white38,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Round map button as on desktop: dark disc, blue icon.
class MobileRoundButton extends StatelessWidget {
  const MobileRoundButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.size = 40,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  final double size;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: tooltip,
    child: ClipOval(
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 10, sigmaY: 10),
        child: Material(
          color: MobileColors.button,
          shape: const CircleBorder(),
          child: InkWell(
            onTap: onTap,
            customBorder: const CircleBorder(),
            child: SizedBox.square(
              dimension: size,
              child: Icon(
                icon,
                size: size * .5,
                color: MobileColors.buttonIcon,
              ),
            ),
          ),
        ),
      ),
    ),
  );
}
