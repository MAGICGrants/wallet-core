import 'package:flutter/material.dart';

import 'brand.dart';
import 'click_cursor.dart';

/// Small tan icon+label button (Paste / Scan / Contacts), 44 high like every
/// other small button and taller with large text. [bordered] adds a hairline.
/// Wrap in [Expanded] to fill a row.
class MiniActionButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool bordered;

  /// Between the edge and the label; a button that keeps its own width wants
  /// more than one that shares a row.
  final double? padding;

  /// Fill color; defaults to [defaultFill] (or the tan sunken surface).
  final Color? color;

  /// App-wide default fill, resolved live each build so it tracks dark mode.
  /// Set once from the app's `main()` (e.g. `() => BrandColors.orangeBg`);
  /// null falls back to the sunken surface. Per-instance [color] still wins.
  static Color Function()? defaultFill;

  const MiniActionButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.bordered = false,
    this.padding,
    this.color,
  });

  static const _iconSize = 15.0;
  static const _gap = 6.0;
  static TextStyle get _style => TextStyle(
    fontSize: 13.5,
    fontWeight: FontWeight.w500,
    height: 1.3,
    color: BrandColors.primaryDeep,
  );

  double get _side => padding ?? (bordered ? 13 : 6);

  /// How wide this is with its label on one line, at the user's text size.
  double widthIn(BuildContext context) {
    final painter = TextPainter(
      text: TextSpan(text: label, style: DefaultTextStyle.of(context).style.merge(_style)),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
    )..layout();
    final text = painter.width;
    painter.dispose();
    return _side * 2 + _iconSize + _gap + text.ceilToDouble() + (bordered ? 2 : 0);
  }

  @override
  Widget build(BuildContext context) {
    return Tappable(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        constraints: const BoxConstraints(minHeight: 44),
        padding: EdgeInsets.symmetric(horizontal: _side, vertical: 4),
        decoration: BoxDecoration(
          color: color ?? defaultFill?.call() ?? BrandColors.surfaceSunken,
          border: bordered ? Border.all(color: BrandColors.border) : null,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: _iconSize, color: BrandColors.primaryDeep),
            const SizedBox(width: _gap),
            Flexible(
              child: Text(label, textAlign: TextAlign.center, style: _style),
            ),
          ],
        ),
      ),
    );
  }
}
