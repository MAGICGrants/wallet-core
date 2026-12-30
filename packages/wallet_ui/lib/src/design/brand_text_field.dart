import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'brand.dart';
import 'desktop_layout.dart';

/// Inset text field on a sunken warm ground. [label] is Material's floating label
/// inside it; a heading above it is the page's own.
class BrandTextField extends StatelessWidget {
  final TextEditingController? controller;
  final String? hint;
  final String? label;
  final bool obscureText;
  final TextInputType? keyboardType;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;
  final Widget? suffix;
  final int? maxLines;

  /// A secret is typed here (a password, a PIN, a recovery phrase): no
  /// autocorrect, no suggestions, no smart punctuation, and nothing for the
  /// keyboard to learn or remember. Set it on every field that can be
  /// obscured too: [obscureText] covers this only until a show button turns
  /// it off.
  final bool sensitive;

  /// Takes focus when it appears. For the one field a desktop screen is for
  /// (an unlock password, a PIN); on a phone it would raise the keyboard
  /// unasked, so pass `isDesktopLayout` there.
  final bool autofocus;
  final FocusNode? focusNode;

  /// Characters the field takes, enforced as they are typed; no counter is
  /// shown.
  final int? maxLength;
  final TextCapitalization textCapitalization;
  final TextInputAction? textInputAction;

  /// The field's name to screen readers where [label] does not give one.
  final String? semanticLabel;

  const BrandTextField({
    super.key,
    this.controller,
    this.hint,
    this.label,
    this.obscureText = false,
    this.keyboardType,
    this.onChanged,
    this.onSubmitted,
    this.suffix,
    this.maxLines = 1,
    this.sensitive = false,
    this.autofocus = false,
    this.focusNode,
    this.maxLength,
    this.textCapitalization = TextCapitalization.none,
    this.textInputAction,
    this.semanticLabel,
  });

  @override
  Widget build(BuildContext context) {
    final field = TextField(
      controller: controller,
      obscureText: obscureText,
      keyboardType: keyboardType,
      onChanged: onChanged,
      onSubmitted: onSubmitted,
      // Desktop: Enter submits and the field keeps focus, so a wrong password
      // or PIN is typed again straight away. A phone keeps closing its
      // keyboard on Enter, and a field whose action moves on (next) still
      // moves on.
      onEditingComplete:
          isDesktopLayout && (textInputAction == null || textInputAction == TextInputAction.done)
          ? () {}
          : null,
      autofocus: autofocus,
      focusNode: focusNode,
      textCapitalization: textCapitalization,
      textInputAction: textInputAction,
      inputFormatters: maxLength == null ? null : [LengthLimitingTextInputFormatter(maxLength)],
      maxLines: obscureText ? 1 : maxLines,
      autocorrect: !sensitive,
      enableSuggestions: !sensitive,
      enableIMEPersonalizedLearning: !sensitive,
      smartDashesType: sensitive ? SmartDashesType.disabled : null,
      smartQuotesType: sensitive ? SmartQuotesType.disabled : null,
      style: BrandText.body,
      decoration: InputDecoration(
        labelText: label,
        hintText: hint,
        hintStyle: BrandText.bodyMuted,
        suffixIcon: suffix,
        filled: true,
        fillColor: BrandColors.surfaceSunken,
        contentPadding: const EdgeInsets.symmetric(horizontal: BrandSpacing.lg, vertical: 15),
        enabledBorder: OutlineInputBorder(
          borderRadius: BrandRadii.rField,
          borderSide: BorderSide(color: BrandColors.border, width: 1),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BrandRadii.rField,
          borderSide: BorderSide(color: BrandColors.primary, width: 1),
        ),
      ),
    );

    // A name the hint already gives is not added again ("Password, Password").
    final name = semanticLabel;
    return name == null || name == hint ? field : Semantics(label: name, child: field);
  }
}
