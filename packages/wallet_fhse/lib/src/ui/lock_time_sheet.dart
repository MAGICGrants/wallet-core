import 'package:flutter/material.dart';
import 'package:wallet_ui/wallet_ui.dart';

/// Asks how long before a lock, with one radio row per time in [options]
/// named by [label], and [current] checked to start with. A tap moves the
/// check; Save resolves to the checked time, and Cancel or a dismissal to null.
///
/// "Lock App After" and "Lock Wallet File After" both ask with it, so the two
/// work alike, and like every other settings sheet.
Future<int?> showLockTimeSheet(
  BuildContext context, {
  required String title,
  required String description,
  required List<int> options,
  required int current,
  required String Function(int minutes) label,
}) => showBrandSheet<int>(
  context: context,
  isScrollControlled: true,
  builder: (_) => _LockTimeSheet(
    title: title,
    description: description,
    options: options,
    current: current,
    label: label,
  ),
);

class _LockTimeSheet extends StatefulWidget {
  const _LockTimeSheet({
    required this.title,
    required this.description,
    required this.options,
    required this.current,
    required this.label,
  });

  final String title;
  final String description;
  final List<int> options;
  final int current;
  final String Function(int minutes) label;

  @override
  State<_LockTimeSheet> createState() => _LockTimeSheetState();
}

class _LockTimeSheetState extends State<_LockTimeSheet> {
  late int _minutes = widget.current;

  @override
  Widget build(BuildContext context) {
    // Save and Cancel are the shared strings, looked up by locale so the
    // sheet needs no delegate beyond the one that gives it its own strings.
    final ui = lookupWalletUiLocalizations(Localizations.localeOf(context));
    // Desktop modal: the card owns the edge padding.
    final hpad = isDesktopModal ? 0.0 : 22.0;
    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxSheetHeight(context)),
        child: Padding(
          padding: EdgeInsets.only(top: isDesktopModal ? 0 : 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SheetHandle(),
              Padding(
                padding: EdgeInsets.fromLTRB(hpad, 0, hpad, BrandSpacing.lg),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        SheetIcon(
                          icon: Icons.lock_clock_outlined,
                          bg: BrandColors.surfaceAccent,
                          color: BrandColors.primaryDeep,
                        ),
                        const SizedBox(width: 11),
                        Expanded(
                          child: Semantics(
                            header: true,
                            namesRoute: true,
                            child: Text(widget.title, style: BrandText.sheetTitle),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 7),
                    // Its own node, so the sheet's heading stays the title alone.
                    Semantics(
                      container: true,
                      child: Text(
                        widget.description,
                        style: BrandText.bodyMuted.copyWith(fontSize: 13, height: 1.5),
                      ),
                    ),
                  ],
                ),
              ),
              Flexible(
                child: SingleChildScrollView(
                  padding: EdgeInsets.symmetric(horizontal: hpad),
                  child: SettingsGroup(
                    tiles: [
                      for (final minutes in widget.options)
                        // One radio button per time, the checked one marked.
                        Semantics(
                          container: true,
                          checked: minutes == _minutes,
                          inMutuallyExclusiveGroup: true,
                          child: InkWell(
                            onTap: () => setState(() => _minutes = minutes),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 14),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Text(widget.label(minutes), style: BrandText.listTitle),
                                  ),
                                  RadioDot(selected: minutes == _minutes),
                                ],
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              Padding(
                padding: EdgeInsets.fromLTRB(hpad, 18, hpad, 8),
                child: SheetActions(
                  primary: BrandButton(
                    label: ui.save,
                    onPressed: () => Navigator.of(context).pop(_minutes),
                  ),
                  secondary: BrandButton.ghost(
                    label: ui.cancel,
                    color: BrandColors.inkMuted,
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
