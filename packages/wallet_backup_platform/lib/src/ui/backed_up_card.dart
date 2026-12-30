import 'package:flutter/material.dart';
import 'package:wallet_ui/wallet_ui.dart';

import '../l10n/backup_localizations.dart';

/// What the backup holds, while one is on: whether a place has all of it
/// ([saved]) and when that was last checked, the number of payments, contacts
/// and address labels, and, below a line, the sent payments it has no record of.
class BackedUpCard extends StatelessWidget {
  const BackedUpCard({
    super.key,
    required this.payments,
    required this.contacts,
    required this.labels,
    required this.saved,
    this.checkedAt,
    this.unrecorded = 0,
    this.now,
  });

  final int payments;
  final int contacts;
  final int labels;

  /// Whether at least one place that is on holds everything. A place that
  /// refuses files, or has not got them yet, does not make a backup.
  final bool saved;
  final DateTime? checkedAt;
  final int unrecorded;

  /// What "today" is; the clock when null.
  final DateTime? now;

  /// The time, or the date once it is no longer today's.
  String _checked(BuildContext context, DateTime at) {
    final today = DateUtils.isSameDay(at, now ?? DateTime.now());
    return today ? formatTime(at) : formatDate(at, locale: dateLocaleOf(context));
  }

  @override
  Widget build(BuildContext context) {
    final i18n = BackupLocalizations.of(context);
    final checkedAt = this.checkedAt;
    final counts = [
      (i18n.backupPaymentsCount, payments),
      (i18n.backupContactsCount, contacts),
      (i18n.backupLabelsCount, labels),
    ];
    return ListCard(
      radius: 18,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
          child: Row(
            children: [
              ExcludeSemantics(
                child: Container(
                  width: 22,
                  height: 22,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: saved ? BrandColors.successBg : BrandColors.surfaceTinted,
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    saved ? Icons.check : Icons.more_horiz,
                    size: 13,
                    color: saved ? BrandColors.success : BrandColors.inkMuted,
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                // The time goes under the title where the two do not fit.
                child: Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 12,
                  runSpacing: 2,
                  children: [
                    Semantics(
                      container: true,
                      header: true,
                      child: Text(
                        saved ? i18n.backupBackedUp : i18n.backupNotYet,
                        style: BrandText.section,
                      ),
                    ),
                    if (checkedAt != null)
                      Text(
                        i18n.backupLastChecked(_checked(context, checkedAt)),
                        style: BrandText.caption,
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
        // Large text leaves no room for three side by side.
        if (MediaQuery.textScalerOf(context).scale(10) > 13)
          for (final (label, count) in counts) _line(label, count)
        else
          IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final (i, (label, count)) in counts.indexed) ...[
                  if (i > 0)
                    VerticalDivider(width: 1, thickness: 1, color: BrandColors.surfaceTinted),
                  Expanded(child: _column(label, count)),
                ],
              ],
            ),
          ),
        if (unrecorded > 0)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            child: Text(i18n.backupUnrecorded(unrecorded), style: BrandText.caption),
          ),
      ],
    );
  }

  static TextStyle get _number =>
      TextStyle(fontSize: 20, fontWeight: FontWeight.w700, height: 1.3, color: BrandColors.ink);

  // Each number is read with its name.
  Widget _column(String label, int count) => MergeSemantics(
    child: Padding(
      padding: const EdgeInsets.fromLTRB(16, 13, 8, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        // The numbers stay on one line, also when a name takes two.
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(label, style: BrandText.caption),
          const SizedBox(height: 3),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text('$count', style: _number),
          ),
        ],
      ),
    ),
  );

  Widget _line(String label, int count) => MergeSemantics(
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      child: Row(
        children: [
          Expanded(child: Text(label, style: BrandText.caption)),
          const SizedBox(width: 12),
          Text('$count', style: _number),
        ],
      ),
    ),
  );
}
