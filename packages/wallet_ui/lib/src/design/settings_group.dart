import 'package:flutter/material.dart';

import 'brand.dart';
import 'click_cursor.dart';
import 'list_card.dart';
import 'section_header.dart';

/// A group of settings: one white box, the heading that names it as its first
/// line, and its rows with hairlines between them.
class SettingsGroup extends StatelessWidget {
  final String? label;
  final IconData? icon;
  final List<Widget> tiles;

  const SettingsGroup({super.key, this.label, this.icon, required this.tiles});

  @override
  Widget build(BuildContext context) {
    // One row alone sits right under its heading: there is no line above it to
    // keep clear of.
    final alone = label != null && tiles.length == 1;
    return ListCard(
      header: label == null
          ? null
          : SectionHeader(
              label: label!,
              icon: icon,
              padding: EdgeInsets.fromLTRB(15, 14, 15, alone ? 0 : 7),
            ),
      children: [if (alone) _UnderHeading(child: tiles.single) else ...tiles],
    );
  }
}

/// Marks the one row of a [SettingsGroup] with a heading.
class _UnderHeading extends InheritedWidget {
  const _UnderHeading({required super.child});

  @override
  bool updateShouldNotify(_UnderHeading old) => false;
}

/// A settings row's padding: 14 above and below its hairline, 9 under a
/// heading that has only this row.
EdgeInsets settingsRowPadding(BuildContext context) => EdgeInsets.fromLTRB(
  15,
  context.getInheritedWidgetOfExactType<_UnderHeading>() == null ? 14 : 9,
  15,
  14,
);

TextStyle get _titleStyle => TextStyle(fontSize: 14.5, height: 1.3, color: BrandColors.ink);
TextStyle get _descStyle => TextStyle(fontSize: 11.5, height: 1.4, color: BrandColors.inkMuted);

/// A row that opens something: its name, the current value on the right, then
/// an arrow. Where the two do not fit side by side (large text, a long
/// translation) the value goes below the name. [description] explains the row
/// under both.
class SettingsNavTile extends StatelessWidget {
  final String title;
  final String? value;

  /// The value is an amount, and set as one.
  final bool valueMono;
  final String? description;
  final VoidCallback onTap;

  const SettingsNavTile({
    super.key,
    required this.title,
    required this.onTap,
    this.value,
    this.valueMono = false,
    this.description,
  });

  @override
  Widget build(BuildContext context) {
    final arrow = Icon(Icons.chevron_right, size: 18, color: BrandColors.inkMuted);
    final Widget name = value == null
        ? Text(title, style: _titleStyle)
        : Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 12,
            runSpacing: 3,
            children: [
              Text(title, style: _titleStyle),
              Text(
                value!,
                style: TextStyle(
                  fontFamily: valueMono ? BrandFonts.mono : BrandFonts.text,
                  fontSize: 13.5,
                  height: 1.4,
                  color: BrandColors.inkMuted,
                ),
              ),
            ],
          );
    final about = description == null ? null : Text(description!, style: _descStyle);
    return Semantics(
      container: true,
      button: true,
      child: InkWell(
        mouseCursor: WidgetStateMouseCursor.clickable,
        onTap: onTap,
        child: Padding(
          padding: settingsRowPadding(context),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    // Without a value the arrow is centred beside both lines.
                    child: about == null || value != null
                        ? name
                        : Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [name, const SizedBox(height: 3), about],
                          ),
                  ),
                  const SizedBox(width: 6),
                  arrow,
                ],
              ),
              if (about != null && value != null) ...[const SizedBox(height: 4), about],
            ],
          ),
        ),
      ),
    );
  }
}

/// A row that does something right away, without an arrow. [destructive] sets it
/// in the error colour, for the rows that delete something and no others;
/// [linkLabel] names the action on the right ("Export").
class SettingsActionTile extends StatelessWidget {
  final String title;
  final String? linkLabel;
  final bool destructive;
  final VoidCallback onTap;

  const SettingsActionTile({
    super.key,
    required this.title,
    required this.onTap,
    this.linkLabel,
    this.destructive = false,
  });

  @override
  Widget build(BuildContext context) {
    return Semantics(
      container: true,
      button: true,
      child: InkWell(
        mouseCursor: WidgetStateMouseCursor.clickable,
        onTap: onTap,
        child: Padding(
          padding: settingsRowPadding(context),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  style: _titleStyle.copyWith(color: destructive ? BrandColors.error : null),
                ),
              ),
              if (linkLabel != null) ...[
                const SizedBox(width: 12),
                Text(
                  linkLabel!,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w500,
                    color: BrandColors.primary,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Row with a title (+ optional description) and a brand toggle.
class SettingsToggleTile extends StatelessWidget {
  final String title;
  final String? description;
  final bool value;
  final ValueChanged<bool> onChanged;

  /// False until the initial (async) preference load settles, so the switch
  /// snaps to its stored position instead of animating on screen entry.
  final bool animate;

  const SettingsToggleTile({
    super.key,
    required this.title,
    required this.value,
    required this.onChanged,
    this.description,
    this.animate = true,
  });

  @override
  Widget build(BuildContext context) {
    // The row is the switch: one node that says its title and on/off, and one
    // tab stop.
    return Semantics(
      container: true,
      toggled: value,
      child: InkWell(
        mouseCursor: WidgetStateMouseCursor.clickable,
        onTap: () => onChanged(!value),
        child: Padding(
          padding: settingsRowPadding(context),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title, style: _titleStyle),
                    if (description != null) ...[
                      const SizedBox(height: 4),
                      Text(description!, style: _descStyle),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 12),
              BrandSwitch(
                value: value,
                onChanged: onChanged,
                animate: animate,
                excludeFromSemantics: true,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Pill toggle — primary when on, matching the design switches.
class BrandSwitch extends StatelessWidget {
  final bool value;
  final ValueChanged<bool> onChanged;
  final bool animate;

  /// What a screen reader calls the switch, when no text beside it is part of
  /// it.
  final String? semanticLabel;

  /// True where a surrounding row already is the switch to screen readers and
  /// the keyboard ([SettingsToggleTile]), so this adds no second one.
  final bool excludeFromSemantics;

  const BrandSwitch({
    super.key,
    required this.value,
    required this.onChanged,
    this.animate = true,
    this.semanticLabel,
    this.excludeFromSemantics = false,
  });

  @override
  Widget build(BuildContext context) {
    return Tappable(
      behavior: HitTestBehavior.opaque,
      onTap: () => onChanged(!value),
      toggled: value,
      semanticLabel: semanticLabel,
      control: !excludeFromSemantics,
      focusRadius: BorderRadius.circular(100),
      child: AnimatedContainer(
        duration: animate ? BrandMotion.transition : Duration.zero,
        width: 46,
        height: 28,
        padding: const EdgeInsets.all(3),
        alignment: value ? Alignment.centerRight : Alignment.centerLeft,
        decoration: BoxDecoration(
          color: value ? BrandColors.primaryDeep : BrandColors.borderStrong,
          borderRadius: BorderRadius.circular(100),
        ),
        child: Container(
          width: 22,
          height: 22,
          decoration: BoxDecoration(color: BrandColors.paper, shape: BoxShape.circle),
        ),
      ),
    );
  }
}
