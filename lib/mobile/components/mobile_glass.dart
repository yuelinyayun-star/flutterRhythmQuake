import 'dart:ui';

import 'package:flutter/material.dart';

/// Shared phone palette, taken from the existing glass panels.
abstract final class MobileColors {
  static const page = Color(0xFF020208);
  static const glass = Color(0xB316191D);
  static const glassStrong = Color(0xE6141416);
  static const border = Color(0x38FFFFFF);
  static const hairline = Color(0x14FFFFFF);
  static const accent = Color(0xFF82B1FF);
  static const accentFill = Color(0x2082B1FF);
  static const accentBorder = Color(0x5CB5DCFF);
  static const textPrimary = Color(0xFFE6F4FF);
  static const textSecondary = Colors.white70;
  static const textTertiary = Colors.white38;
  static const warning = Color(0xFFDF0F0F);
  static const forecast = Color(0xFFFF8F00);
  static const canceled = Color(0xFF5A5F66);
}

/// Frosted glass container used across the phone UI.
class MobileGlass extends StatelessWidget {
  const MobileGlass({
    super.key,
    required this.child,
    this.radius = 16,
    this.color = MobileColors.glass,
    this.borderColor = MobileColors.border,
    this.padding = EdgeInsets.zero,
    this.blur = 16,
  });

  final Widget child;
  final double radius;
  final Color color;
  final Color borderColor;
  final EdgeInsetsGeometry padding;
  final double blur;

  @override
  Widget build(BuildContext context) {
    final shape = BorderRadius.circular(radius);
    return ClipRRect(
      borderRadius: shape,
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: blur, sigmaY: blur),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: color,
            borderRadius: shape,
            border: Border.all(color: borderColor),
          ),
          child: Padding(padding: padding, child: child),
        ),
      ),
    );
  }
}

/// Square intensity badge: small label on top, large value below.
class MobileIntensityBadge extends StatelessWidget {
  const MobileIntensityBadge({
    super.key,
    required this.label,
    required this.value,
    required this.color,
    this.size = 52,
  });

  final String label;
  final String value;
  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) {
    final shown = value.isEmpty ? '-' : value;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: color.withValues(alpha: .16),
        borderRadius: BorderRadius.circular(size * .18),
        border: Border.all(color: color.withValues(alpha: .55)),
      ),
      padding: EdgeInsets.symmetric(horizontal: size * .06),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          if (label.isNotEmpty)
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.clip,
              style: TextStyle(
                fontSize: size * .17,
                color: Colors.white70,
                height: 1.1,
              ),
            ),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              shown,
              style: TextStyle(
                fontSize: size * .44,
                fontWeight: FontWeight.w900,
                color: color,
                height: 1.05,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Pill-shaped filter chip in the app's selected/unselected style.
class MobileFilterChip extends StatelessWidget {
  const MobileFilterChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      selected: selected,
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: onTap,
          customBorder: const StadiumBorder(),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
            decoration: ShapeDecoration(
              color: selected
                  ? MobileColors.accentFill
                  : const Color(0x0FFFFFFF),
              shape: StadiumBorder(
                side: BorderSide(
                  color: selected
                      ? MobileColors.accentBorder
                      : MobileColors.hairline,
                ),
              ),
            ),
            child: Text(
              label,
              style: TextStyle(
                fontSize: 13,
                color: selected
                    ? MobileColors.textPrimary
                    : MobileColors.textSecondary,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
