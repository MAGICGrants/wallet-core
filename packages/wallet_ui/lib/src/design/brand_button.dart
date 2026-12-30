import 'package:flutter/material.dart';

import 'brand.dart';
import '../l10n/ui_strings.dart';

/// - filled: primary fill, white label (primary CTA)
/// - outline: transparent, accent border + label
/// - secondary: sunken tan fill + hairline, accent label
/// - ghost: transparent, no border, accent label
enum BrandButtonVariant { filled, outline, secondary, ghost }

/// Brand button. The accent defaults to the brand primary; pass [color] to
/// recolour (e.g. `BrandColors.error` for a destructive action).
///
/// There are two sizes: large, 50 high, and [dense], 44 high, for a button
/// beside or inside something else. Both heights are the least a button has:
/// it grows with the text. [toolbar] is the bordered button at the top of a
/// desktop page, 42 high.
class BrandButton extends StatelessWidget {
  final String label;
  final VoidCallback? onPressed;
  final BrandButtonVariant variant;
  final IconData? icon;
  final bool iconTrailing;
  final bool expand;
  final bool loading;
  final Color? color;

  /// Overrides just the border colour (outline/secondary), letting it differ
  /// from the label [color] — e.g. a neutral cancel: muted label, hairline edge.
  final Color? borderColor;
  final bool dense;
  final bool toolbar;

  const BrandButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.variant = BrandButtonVariant.filled,
    this.icon,
    this.iconTrailing = false,
    this.expand = true,
    this.loading = false,
    this.color,
    this.borderColor,
    this.dense = false,
  }) : toolbar = false;

  const BrandButton.outline({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
    this.iconTrailing = false,
    this.expand = true,
    this.loading = false,
    this.color,
    this.borderColor,
    this.dense = false,
  }) : variant = BrandButtonVariant.outline,
       toolbar = false;

  const BrandButton.secondary({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
    this.iconTrailing = false,
    this.expand = true,
    this.loading = false,
    this.color,
    this.borderColor,
    this.dense = false,
    this.toolbar = false,
  }) : variant = BrandButtonVariant.secondary;

  const BrandButton.ghost({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
    this.iconTrailing = false,
    this.expand = true,
    this.loading = false,
    this.color,
    this.borderColor,
    this.dense = false,
  }) : variant = BrandButtonVariant.ghost,
       toolbar = false;

  @override
  Widget build(BuildContext context) {
    // `loading` keeps the enabled look but blocks taps and shows a spinner.
    final active = onPressed != null || loading;
    final interactive = onPressed != null && !loading;
    // Primary (filled/outline) uses primary; secondary/ghost use the quieter
    // primaryDeep. `color` overrides both (e.g. error for destructive).
    final primary = variant == BrandButtonVariant.filled || variant == BrandButtonVariant.outline;
    final accent = color ?? (primary ? BrandColors.primary : BrandColors.primaryDeep);

    late final Color bg;
    late final Color fg;
    late BorderSide side;
    switch (variant) {
      case BrandButtonVariant.filled:
        bg = active ? accent : BrandColors.surfaceMuted;
        fg = active ? BrandColors.onPrimary : BrandColors.inkDisabled;
        side = BorderSide.none;
      case BrandButtonVariant.outline:
        bg = Colors.transparent;
        fg = active ? accent : BrandColors.inkDisabled;
        side = BorderSide(color: active ? accent : BrandColors.borderStrong);
      case BrandButtonVariant.secondary:
        bg = BrandColors.surfaceSunken;
        fg = active ? accent : BrandColors.inkDisabled;
        side = BorderSide(color: BrandColors.border);
      case BrandButtonVariant.ghost:
        bg = Colors.transparent;
        fg = active ? accent : BrandColors.inkDisabled;
        side = BorderSide.none;
    }
    if (borderColor != null && side != BorderSide.none) {
      side = BorderSide(color: borderColor!);
    }

    final radius = dense ? 12.0 : (toolbar ? 14.0 : BrandRadii.button);
    final fontSize = dense ? 13.5 : (toolbar ? 14.0 : 16.0);
    final iconSize = dense ? 15.0 : (toolbar ? 16.0 : 18.0);
    final iconGap = dense ? 6.0 : (toolbar ? 9.0 : BrandSpacing.sm);
    final minHeight = dense ? 44.0 : (toolbar ? 42.0 : 50.0);
    final vPad = dense ? 11.0 : (toolbar ? 13.0 : 16.0);
    final hPad = dense ? 14.0 : (toolbar ? 24.0 : BrandSpacing.lg);

    final labelStyle = BrandText.buttonLabel.copyWith(fontSize: fontSize, height: 1, color: fg);

    final child = loading
        // Sized to the label's line height so the button doesn't grow taller
        // when it swaps the text for the spinner.
        ? SizedBox(
            height: fontSize,
            width: fontSize,
            // Still named while it loads, and says it is loading.
            child: CircularProgressIndicator(
              strokeWidth: 2.2,
              color: fg,
              semanticsLabel: label,
              semanticsValue: uiStringsOf(context)?.a11yLoading,
            ),
          )
        : Row(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (icon != null && !iconTrailing) ...[
                Icon(icon, size: iconSize, color: fg),
                SizedBox(width: iconGap),
              ],
              // A label that does not fit on one line takes two, not the edge.
              Flexible(
                child: Text(label, textAlign: TextAlign.center, style: labelStyle),
              ),
              if (icon != null && iconTrailing) ...[
                SizedBox(width: iconGap),
                Icon(icon, size: iconSize, color: fg),
              ],
            ],
          );

    final shape = RoundedRectangleBorder(borderRadius: BorderRadius.circular(radius), side: side);
    final button = Semantics(
      container: true,
      button: true,
      enabled: interactive,
      child: Material(
        color: bg,
        shape: shape,
        child: InkWell(
          mouseCursor: WidgetStateMouseCursor.clickable,
          onTap: interactive ? onPressed : null,
          customBorder: shape,
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: minHeight),
            child: Padding(
              padding: EdgeInsets.symmetric(vertical: vPad, horizontal: hPad),
              child: Center(widthFactor: expand ? null : 1, heightFactor: 1, child: child),
            ),
          ),
        ),
      ),
    );

    return expand ? SizedBox(width: double.infinity, child: button) : button;
  }
}
