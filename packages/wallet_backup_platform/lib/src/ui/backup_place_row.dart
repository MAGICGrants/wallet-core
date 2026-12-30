import 'package:flutter/material.dart';
import 'package:wallet_ui/wallet_ui.dart';

/// One place a backup can go, as a row of the Automatic or Manual box: an icon
/// tile, its name and what it does, a switch where it can be turned on, and
/// under them, in line with the name, what belongs to it (a status, a link).
///
/// The row itself is not tapped; with [enabled] false it is faded and nothing
/// in it answers.
class BackupPlaceRow extends StatelessWidget {
  const BackupPlaceRow({
    super.key,
    required this.icon,
    required this.title,
    required this.description,
    this.trailing,
    this.child,
    this.enabled = true,
  });

  final IconData icon;
  final String title;
  final String description;
  final Widget? trailing;
  final Widget? child;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final main = Row(
      children: [
        Container(
          width: 46,
          height: 46,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: BrandColors.surfaceSunken,
            borderRadius: BorderRadius.circular(14),
          ),
          child: Icon(icon, color: BrandColors.primary, size: 22),
        ),
        const SizedBox(width: 13),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: BrandColors.ink),
              ),
              const SizedBox(height: 3),
              Text(description, style: BrandText.caption),
            ],
          ),
        ),
        if (trailing != null) ...[const SizedBox(width: BrandSpacing.sm), trailing!],
      ],
    );
    final row = Semantics(
      container: true,
      enabled: enabled ? null : false,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Read as its switch, named by the place.
            trailing == null ? main : MergeSemantics(child: main),
            if (child != null) ...[
              const SizedBox(height: 6),
              // Its own controls and status, not part of the row's name.
              Semantics(
                container: true,
                explicitChildNodes: true,
                child: Padding(padding: const EdgeInsets.only(left: 59), child: child),
              ),
            ],
          ],
        ),
      ),
    );
    if (enabled) return row;
    return ExcludeFocus(
      child: IgnorePointer(child: Opacity(opacity: 0.55, child: row)),
    );
  }
}
