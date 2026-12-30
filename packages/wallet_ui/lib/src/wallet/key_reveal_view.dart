import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../design/brand.dart';
import '../design/click_cursor.dart';
import '../design/brand_card.dart';
import '../design/brand_screen_header.dart';
import '../design/section_header.dart';
import '../design/sheet.dart' show isDesktopModal;
import '../design/square_icon_button.dart';
import '../design/warning_callout.dart';
import '../l10n/ui_strings.dart';

/// One labelled value in a [KeyRevealView] — an address, key, seed phrase or
/// height. [revealable] blurs the value behind a tap-to-reveal overlay (used
/// for secret keys / seeds).
class KeyRevealField {
  final String label;
  final String value;
  final bool revealable;

  /// In front of the label, from [HeadingIcons].
  final IconData? icon;

  /// The value is words to read (a recovery phrase), not characters to check.
  final bool words;

  const KeyRevealField({
    required this.label,
    required this.value,
    this.revealable = false,
    this.icon,
    this.words = false,
  });
}

/// A read-only screen of labelled value cards, each with a copy button and an
/// optional blur-to-reveal — the shared style behind the LWS-keys and
/// secret-keys screens. Presentational: the view owns per-field reveal state;
/// the app supplies the values, [onCopy], and optionally [onBack] / a [footer].
class KeyRevealView extends StatefulWidget {
  final String title;
  final String? description;
  final List<KeyRevealField> fields;
  final String revealLabel;
  final String? warning;
  final Widget? headerIcon;
  final void Function(String value) onCopy;
  final VoidCallback? onBack;
  final Widget? footer;

  /// Content-only render for a desktop modal (no Scaffold, header or back).
  final bool asModal;

  /// Just the value cards — no title, description, warning or footer. For
  /// embedding in another chrome (e.g. the onboarding scaffold's content slot).
  final bool fieldsOnly;

  /// Onboarding shows the title big (below the header), with the margins of the
  /// other setup steps; settings shows it small in the header centre.
  final bool largeTitle;

  const KeyRevealView({
    super.key,
    required this.title,
    required this.fields,
    required this.revealLabel,
    required this.onCopy,
    this.description,
    this.warning,
    this.headerIcon,
    this.onBack,
    this.footer,
    this.largeTitle = false,
    this.asModal = false,
    this.fieldsOnly = false,
  });

  @override
  State<KeyRevealView> createState() => _KeyRevealViewState();
}

class _KeyRevealViewState extends State<KeyRevealView> {
  final _revealed = <int>{};

  @override
  Widget build(BuildContext context) {
    // Desktop modal: the card owns the edge padding, so content drops its own.
    final setup = widget.largeTitle;
    final hpad = isDesktopModal ? 0.0 : (setup ? BrandSpacing.xl : 20.0);
    final fieldInset = isDesktopModal ? 0.0 : (setup ? BrandSpacing.xl : 16.0);
    final scrollChildren = <Widget>[
      if (widget.description != null)
        Padding(
          padding: EdgeInsets.fromLTRB(hpad, 4, hpad, 20),
          child: Text(
            widget.description!,
            style: TextStyle(fontSize: 13.5, height: 1.6, color: BrandColors.inkMuted),
          ),
        ),
      for (var i = 0; i < widget.fields.length; i++)
        _KeyField(
          field: widget.fields[i],
          onCopy: () => widget.onCopy(widget.fields[i].value),
          revealLabel: widget.revealLabel,
          hidden: widget.fields[i].revealable && !_revealed.contains(i),
          onReveal: widget.fields[i].revealable ? () => setState(() => _revealed.add(i)) : null,
          horizontalInset: fieldInset,
        ),
      if (widget.warning != null)
        Padding(
          // Desktop modal: the card owns the bottom inset, so drop this one.
          padding: EdgeInsets.fromLTRB(hpad, 6, hpad, isDesktopModal ? 0 : 20),
          child: WarningCard.text(widget.warning!),
        ),
    ];

    // Just the value cards, host-supplied chrome (e.g. onboarding content slot).
    if (widget.fieldsOnly) {
      return ListView(
        padding: EdgeInsets.zero,
        children: [
          for (var i = 0; i < widget.fields.length; i++)
            _KeyField(
              field: widget.fields[i],
              onCopy: () => widget.onCopy(widget.fields[i].value),
              revealLabel: widget.revealLabel,
              hidden: widget.fields[i].revealable && !_revealed.contains(i),
              onReveal: widget.fields[i].revealable ? () => setState(() => _revealed.add(i)) : null,
              horizontalInset: 0,
            ),
        ],
      );
    }

    // Desktop modal: title (the modal supplies the card + close), scroll, footer.
    if (widget.asModal) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(hpad, 2, isDesktopModal ? 0 : 44, 14),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (widget.headerIcon != null) ...[widget.headerIcon!, const SizedBox(width: 8)],
                Expanded(
                  child: Semantics(
                    header: true,
                    namesRoute: true,
                    child: Text(widget.title, style: BrandText.title),
                  ),
                ),
              ],
            ),
          ),
          Flexible(
            child: SingleChildScrollView(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: scrollChildren),
            ),
          ),
          if (widget.footer != null)
            Padding(padding: EdgeInsets.fromLTRB(hpad, 6, hpad, 4), child: widget.footer!),
        ],
      );
    }

    return Scaffold(
      backgroundColor: BrandColors.paper,
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 500),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                  child: BrandScreenHeader(
                    onBack: widget.onBack,
                    center: widget.largeTitle
                        ? null
                        : Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (widget.headerIcon != null) ...[
                                widget.headerIcon!,
                                const SizedBox(width: 8),
                              ],
                              Text(widget.title, style: BrandText.appBar.copyWith(fontSize: 16)),
                            ],
                          ),
                  ),
                ),
                Expanded(
                  child: SingleChildScrollView(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (widget.largeTitle)
                          Padding(
                            padding: EdgeInsets.fromLTRB(hpad, 4, hpad, 6),
                            child: Semantics(
                              header: true,
                              namesRoute: true,
                              child: Text(widget.title, style: BrandText.title),
                            ),
                          ),
                        ...scrollChildren,
                      ],
                    ),
                  ),
                ),
                if (widget.footer != null)
                  Padding(
                    padding: setup
                        ? const EdgeInsets.fromLTRB(BrandSpacing.xl, 6, BrandSpacing.xl, 8)
                        : const EdgeInsets.fromLTRB(16, 6, 16, 12),
                    child: widget.footer!,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// A read-only value in a box, under its heading, with a copy button beside
/// both. [hidden] blurs the value behind a "tap to reveal" overlay, which takes
/// every tap in the box, and leaves the copy button out for keyboards and
/// screen readers: nothing is copied before it is shown.
class _KeyField extends StatelessWidget {
  final KeyRevealField field;
  final VoidCallback onCopy;
  final bool hidden;
  final VoidCallback? onReveal;
  final String? revealLabel;
  final double horizontalInset;

  const _KeyField({
    required this.field,
    required this.onCopy,
    this.hidden = false,
    this.onReveal,
    this.revealLabel,
    this.horizontalInset = 16,
  });

  @override
  Widget build(BuildContext context) {
    final valueText = Text(
      field.value,
      style: TextStyle(
        fontFamily: field.words ? BrandFonts.text : BrandFonts.mono,
        fontSize: 12.5,
        height: 1.6,
        color: BrandColors.ink,
      ),
    );

    final covered = hidden && onReveal != null;
    final Widget value = !hidden
        ? valueText
        : Stack(
            alignment: Alignment.center,
            children: [
              // The blur hides a secret only from the eye: kept out of the
              // semantics tree, no screen reader or accessibility service can
              // read it until the user reveals it.
              SizedBox(
                width: double.infinity,
                child: ExcludeSemantics(
                  child: ImageFiltered(
                    imageFilter: ui.ImageFilter.blur(sigmaX: 5, sigmaY: 5),
                    child: valueText,
                  ),
                ),
              ),
              // Drawn here, tapped through the overlay below.
              if (onReveal != null) ExcludeSemantics(child: _RevealPill(label: revealLabel ?? '')),
            ],
          );

    return Padding(
      padding: EdgeInsets.fromLTRB(horizontalInset, 0, horizontalInset, 14),
      child: BrandCard(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
        child: Stack(
          children: [
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SectionHeader(
                        label: field.label,
                        icon: field.icon,
                        padding: const EdgeInsets.only(bottom: 9),
                      ),
                      value,
                    ],
                  ),
                ),
                const SizedBox(width: 10),
                // Named by the field's label ("Copy Secret View Key"), never by
                // its value.
                ExcludeFocus(
                  excluding: covered,
                  child: ExcludeSemantics(
                    excluding: covered,
                    child: SquareIconButton(
                      icon: Icons.copy_outlined,
                      onTap: onCopy,
                      semanticLabel: uiStringsOf(context)?.a11yCopyValue(field.label),
                    ),
                  ),
                ),
              ],
            ),
            if (covered)
              Positioned.fill(
                child: Tappable(
                  behavior: HitTestBehavior.opaque,
                  onTap: onReveal,
                  // Named for the value it reveals; the pill's own text ("Tap
                  // to Reveal") does not say which.
                  semanticLabel: revealLabel == null ? null : '$revealLabel, ${field.label}',
                  excludeSemantics: true,
                  child: const SizedBox.expand(),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _RevealPill extends StatelessWidget {
  final String label;

  const _RevealPill({required this.label});

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 7),
    decoration: BoxDecoration(
      color: BrandColors.inverseSurface,
      borderRadius: BorderRadius.circular(100),
    ),
    child: Text(
      label,
      style: const TextStyle(
        fontSize: 13,
        fontWeight: FontWeight.w500,
        color: BrandColors.onPrimary,
      ),
    ),
  );
}
