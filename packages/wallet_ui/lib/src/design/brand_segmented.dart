import 'package:flutter/material.dart';

import 'brand.dart';
import 'click_cursor.dart';

/// Tinted-track segmented control with a raised pill for the selected option.
/// [dense] is the compact bordered variant (Receive's address-type toggle);
/// the default is the roomier shadowed variant (connection type, send priority).
class BrandSegmented extends StatelessWidget {
  final List<String> labels;
  final int selectedIndex;
  final ValueChanged<int> onSelect;
  final bool dense;

  /// Longer labels get more of the width than shorter ones, for more of them
  /// than fit in equal parts. What still does not fit is drawn smaller.
  final bool byLabel;

  const BrandSegmented({
    super.key,
    required this.labels,
    required this.selectedIndex,
    required this.onSelect,
    this.dense = false,
    this.byLabel = false,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: EdgeInsets.all(dense ? 4 : 3),
      decoration: BoxDecoration(
        color: BrandColors.surfaceTinted,
        border: dense ? Border.all(color: BrandColors.border) : null,
        borderRadius: BorderRadius.circular(dense ? 15 : 14),
      ),
      child: Row(
        children: [
          for (var i = 0; i < labels.length; i++) ...[
            if (i != 0 && dense) const SizedBox(width: 4),
            Expanded(flex: byLabel ? _width(context, labels[i]) : 1, child: _segment(i)),
          ],
        ],
      ),
    );
  }

  TextStyle _style({required bool selected}) => TextStyle(
    fontSize: dense ? 13.5 : 13,
    height: 1,
    fontWeight: selected ? FontWeight.w500 : FontWeight.w400,
    color: selected ? BrandColors.ink : BrandColors.inkMuted,
  );

  /// Of [label] with a little room, as wide as it is when selected, so that no
  /// segment moves when another is.
  int _width(BuildContext context, String label) {
    final painter = TextPainter(
      text: TextSpan(
        text: label,
        style: DefaultTextStyle.of(context).style.merge(_style(selected: true)),
      ),
      textScaler: MediaQuery.textScalerOf(context),
      textDirection: Directionality.of(context),
    )..layout();
    final width = painter.width.ceil() + 6;
    painter.dispose();
    return width;
  }

  Widget _segment(int i) {
    final selected = i == selectedIndex;
    final label = Text(labels[i], style: _style(selected: selected));
    return Tappable(
      behavior: HitTestBehavior.opaque,
      onTap: () => onSelect(i),
      selected: selected,
      focusRadius: BorderRadius.circular(11),
      child: Container(
        padding: EdgeInsets.symmetric(vertical: dense ? 9 : 16),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: selected ? (dense ? BrandColors.card : BrandColors.paper) : Colors.transparent,
          border: dense
              ? Border.all(color: selected ? BrandColors.borderStrong : Colors.transparent)
              : null,
          borderRadius: BorderRadius.circular(11),
          boxShadow: !dense && selected
              ? [
                  BoxShadow(
                    color: BrandColors.ink.withValues(alpha: 0.08),
                    blurRadius: 2,
                    offset: const Offset(0, 1),
                  ),
                ]
              : null,
        ),
        child: byLabel ? FittedBox(fit: BoxFit.scaleDown, child: label) : label,
      ),
    );
  }
}
