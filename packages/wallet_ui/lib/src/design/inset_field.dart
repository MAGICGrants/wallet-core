import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'brand.dart';
import 'section_header.dart';

/// A one-line field in a box, under the heading that names it: a server's
/// address, a port. [trailing] (Scan) is centred beside both lines. A tap
/// anywhere in the box puts the caret in the field: inside a card that takes
/// taps itself, the thin line of text alone reads as out of reach.
class InsetField extends StatefulWidget {
  final String? label;
  final IconData? icon;
  final TextEditingController controller;
  final String hint;
  final bool enabled;

  /// Takes digits only.
  final bool number;
  final TextInputType? keyboardType;
  final ValueChanged<String>? onChanged;
  final Widget? trailing;

  /// Sits inside a card of its own (External Tor's port): on the page's
  /// ground, and a little tighter.
  final bool nested;

  const InsetField({
    super.key,
    required this.controller,
    required this.hint,
    this.label,
    this.icon,
    this.enabled = true,
    this.number = false,
    this.keyboardType,
    this.onChanged,
    this.trailing,
    this.nested = false,
  });

  @override
  State<InsetField> createState() => _InsetFieldState();
}

class _InsetFieldState extends State<InsetField> {
  final _focusNode = FocusNode();

  @override
  void dispose() {
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final InsetField(:label, :icon, :hint, :enabled, :number, :trailing, :nested) = widget;
    final size = nested ? 14.0 : 13.5;
    TextStyle style(Color color) =>
        TextStyle(fontFamily: BrandFonts.text, fontSize: size, height: 1.2, color: color);
    // Disabled dims the whole box below, so the text keeps its normal colour.
    final field = TextField(
      controller: widget.controller,
      focusNode: _focusNode,
      enabled: enabled,
      onChanged: widget.onChanged,
      keyboardType: number ? TextInputType.number : widget.keyboardType,
      textInputAction: TextInputAction.done,
      inputFormatters: number ? [FilteringTextInputFormatter.digitsOnly] : null,
      style: style(BrandColors.ink),
      cursorColor: BrandColors.primary,
      decoration: InputDecoration(
        isCollapsed: true,
        border: InputBorder.none,
        hintText: hint,
        hintStyle: style(BrandColors.inkMuted),
      ),
    );

    final box = Container(
      padding: nested
          ? const EdgeInsets.symmetric(horizontal: 13, vertical: 11)
          : const EdgeInsets.symmetric(horizontal: 14, vertical: 16),
      decoration: BoxDecoration(
        color: nested ? BrandColors.paper : BrandColors.card,
        borderRadius: BorderRadius.circular(nested ? BrandRadii.tile : 14),
        border: Border.all(color: nested ? BrandColors.border : BrandColors.inputBorder),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // The heading names the field to screen readers, so it is not
                // also read on its own.
                if (label != null)
                  ExcludeSemantics(
                    child: SectionHeader(
                      label: label,
                      icon: icon,
                      padding: EdgeInsets.only(bottom: nested ? 6 : 9),
                    ),
                  ),
                Semantics(label: label ?? hint, child: field),
              ],
            ),
          ),
          if (trailing != null) ...[const SizedBox(width: 10), trailing],
        ],
      ),
    );
    if (!enabled) return Opacity(opacity: 0.45, child: box);
    // Only puts the caret in the field, which is its own named control.
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: _focusNode.requestFocus,
      excludeFromSemantics: true,
      child: MouseRegion(cursor: SystemMouseCursors.text, child: box),
    );
  }
}
