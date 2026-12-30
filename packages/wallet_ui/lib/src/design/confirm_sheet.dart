import 'package:flutter/material.dart';

import 'brand.dart';
import 'brand_button.dart';
import 'check_box.dart';
import 'sheet.dart';

/// An "are you sure?" as a brand sheet: a handle, an icon tile + title, a body,
/// then the action, filled, and Cancel: under it on a phone, to its left in a
/// desktop modal, as in every other sheet.
///
/// [confirmLabel] names the action ("Delete Address Book", not "Delete").
/// [confirmColor] defaults to the error colour, for what deletes, removes, or
/// turns off protection; pass the primary for the rest ("Reveal").
/// [acknowledgeLabel] adds a tick box that starts empty each time, and the
/// action stays off until it is ticked.
///
/// Resolves to `true` when the confirm action is tapped, `false` on cancel or
/// dismiss — so callers that need to branch can `await` it. As a convenience for
/// fire-and-forget callers, [onConfirm] (if given) runs after the sheet pops on
/// confirm.
Future<bool> showConfirmSheet({
  required BuildContext context,
  required IconData icon,
  required Color iconBg,
  required Color iconColor,
  required String title,
  required String body,
  required String confirmLabel,
  required String cancelLabel,
  String? acknowledgeLabel,
  VoidCallback? onConfirm,
  Color? confirmColor,
  bool preferCancel = false,
}) async {
  final confirmed = await showBrandSheet<bool>(
    context: context,
    // Large text makes it taller than half the screen.
    isScrollControlled: true,
    builder: (_) => _ConfirmSheet(
      icon: icon,
      iconBg: iconBg,
      iconColor: iconColor,
      title: title,
      body: body,
      confirmLabel: confirmLabel,
      cancelLabel: cancelLabel,
      acknowledgeLabel: acknowledgeLabel,
      confirmColor: confirmColor ?? BrandColors.error,
      preferCancel: preferCancel,
    ),
  );
  if (confirmed ?? false) onConfirm?.call();
  return confirmed ?? false;
}

class _ConfirmSheet extends StatefulWidget {
  final IconData icon;
  final Color iconBg;
  final Color iconColor;
  final String title;
  final String body;
  final String confirmLabel;
  final String cancelLabel;
  final String? acknowledgeLabel;
  final Color confirmColor;
  final bool preferCancel;

  const _ConfirmSheet({
    required this.icon,
    required this.iconBg,
    required this.iconColor,
    required this.title,
    required this.body,
    required this.confirmLabel,
    required this.cancelLabel,
    required this.acknowledgeLabel,
    required this.confirmColor,
    required this.preferCancel,
  });

  @override
  State<_ConfirmSheet> createState() => _ConfirmSheetState();
}

class _ConfirmSheetState extends State<_ConfirmSheet> {
  bool _acknowledged = false;

  @override
  Widget build(BuildContext context) {
    final w = widget;
    final ready = w.acknowledgeLabel == null || _acknowledged;
    final confirm = ready ? () => Navigator.pop(context, true) : null;
    void cancel() => Navigator.pop(context, false);
    return SafeArea(
      top: false,
      // Desktop modal: the card owns the edge padding.
      child: SingleChildScrollView(
        padding: isDesktopModal ? EdgeInsets.zero : const EdgeInsets.fromLTRB(22, 8, 22, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SheetHandle(),
            Row(
              children: [
                SheetIcon(icon: w.icon, bg: w.iconBg, color: w.iconColor),
                const SizedBox(width: 11),
                // The sheet's heading, and the name screen readers give it.
                Expanded(
                  child: Semantics(
                    container: true,
                    header: true,
                    namesRoute: true,
                    child: Text(w.title, style: BrandText.sheetTitle),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 7),
            Text(w.body, style: BrandText.bodyMuted.copyWith(fontSize: 13, height: 1.5)),
            if (w.acknowledgeLabel != null) ...[
              const SizedBox(height: 9),
              BrandCheckRow(
                checked: _acknowledged,
                label: w.acknowledgeLabel!,
                onTap: () => setState(() => _acknowledged = !_acknowledged),
              ),
              const SizedBox(height: 9),
            ] else
              const SizedBox(height: 18),
            SheetActions(
              gap: 4,
              primary: w.preferCancel
                  ? BrandButton(label: w.cancelLabel, onPressed: cancel)
                  : BrandButton(label: w.confirmLabel, color: w.confirmColor, onPressed: confirm),
              secondary: w.preferCancel
                  ? BrandButton.ghost(
                      label: w.confirmLabel,
                      color: BrandColors.inkMuted,
                      onPressed: confirm,
                    )
                  : BrandButton.ghost(
                      label: w.cancelLabel,
                      color: BrandColors.inkMuted,
                      onPressed: cancel,
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
