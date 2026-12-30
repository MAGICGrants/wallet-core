import 'package:flutter/material.dart';

import 'brand.dart';
import 'click_cursor.dart';

/// The square check of a yes-or-no choice, drawn only: the row around it is
/// the control.
class BrandCheckBox extends StatelessWidget {
  final bool checked;

  const BrandCheckBox({super.key, required this.checked});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 22,
      height: 22,
      decoration: BoxDecoration(
        color: checked ? BrandColors.primary : BrandColors.card,
        borderRadius: BorderRadius.circular(6),
        border: checked ? null : Border.all(color: BrandColors.inputBorder),
      ),
      child: checked ? const Icon(Icons.check, size: 15, color: BrandColors.onPrimary) : null,
    );
  }
}

/// A [BrandCheckBox] with what it says beside it, tapped as one: a checkbox to
/// screen readers, named by [label]. Null [onTap] dims it.
class BrandCheckRow extends StatelessWidget {
  final bool checked;
  final VoidCallback? onTap;
  final String label;
  final EdgeInsetsGeometry padding;

  const BrandCheckRow({
    super.key,
    required this.checked,
    required this.onTap,
    required this.label,
    this.padding = const EdgeInsets.symmetric(vertical: 11),
  });

  @override
  Widget build(BuildContext context) {
    final enabled = onTap != null;
    return Tappable(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      checked: checked,
      enabled: enabled,
      focusRadius: BorderRadius.circular(6),
      cursor: enabled ? null : SystemMouseCursors.forbidden,
      child: Padding(
        padding: padding,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            BrandCheckBox(checked: checked),
            const SizedBox(width: 11),
            Flexible(
              child: Text(
                label,
                style: TextStyle(
                  fontSize: 14,
                  height: 1.3,
                  color: enabled ? BrandColors.ink : BrandColors.inkFaint,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
