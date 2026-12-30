import 'package:flutter/material.dart';

import 'brand.dart';
import 'click_cursor.dart';

/// Copy, or Scan, beside the value it is for: a 44 × 44 button with one icon.
/// The one look for both, on every screen.
class SquareIconButton extends StatelessWidget {
  final IconData icon;
  final VoidCallback? onTap;

  /// What a screen reader calls it: the icon alone says nothing to one.
  final String? semanticLabel;

  const SquareIconButton({
    super.key,
    required this.icon,
    required this.onTap,
    required this.semanticLabel,
  });

  static const size = 44.0;

  @override
  Widget build(BuildContext context) {
    return Tappable(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      semanticLabel: semanticLabel,
      focusRadius: BorderRadius.circular(12),
      child: Container(
        width: size,
        height: size,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: BrandColors.surfaceSunken,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: BrandColors.border),
        ),
        child: Icon(
          icon,
          size: 18,
          color: onTap == null ? BrandColors.inkDisabled : BrandColors.primaryDeep,
        ),
      ),
    );
  }
}
