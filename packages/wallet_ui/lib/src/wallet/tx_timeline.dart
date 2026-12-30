import 'package:flutter/material.dart';
import 'package:wallet_domain/wallet_domain.dart';

import '../design/brand.dart';
import '../design/list_card.dart';
import '../design/section_header.dart';
import 'tx_activity_row.dart' show TxActivityRow, TxEntry;

/// Newest-first merge of every wallet's history into one multi-coin timeline.
List<TxEntry> combinedTxTimeline(WalletManager manager) => <TxEntry>[
  for (final asset in manager.allWallets)
    for (final tx in asset.txHistory) (tx: tx, asset: asset),
]..sort((a, b) => b.tx.timestamp.compareTo(a.tx.timestamp));

/// One row of the timeline: a transaction, or the year the ones below it are
/// from.
sealed class TxTimelineRow<T> {
  const TxTimelineRow();
}

/// Above the newest transaction of each earlier year. The current year has
/// none.
class TxYearRow<T> extends TxTimelineRow<T> {
  final int year;

  const TxYearRow(this.year);
}

class TxItemRow<T> extends TxTimelineRow<T> {
  final T item;

  /// The first transaction shown of its day: it carries the day's number, and
  /// the line above it runs the whole width.
  final bool startsDay;

  /// The newest of its month: it carries the month's name too.
  final bool startsMonth;

  const TxItemRow(this.item, {required this.startsDay, required this.startsMonth});
}

/// [items], which must already be newest-first, as the timeline's rows;
/// [epochSeconds] reads each item's unix timestamp. Shared, so every list
/// groups by day, month and year identically.
///
/// A transaction without a time (0: not in a block yet, on some servers) starts
/// neither a day nor a year.
List<TxTimelineRow<T>> txTimelineRows<T>(
  List<T> items,
  int Function(T) epochSeconds, {
  DateTime? now,
}) {
  final rows = <TxTimelineRow<T>>[];
  var year = (now ?? DateTime.now()).year;
  DateTime? lastDay;
  for (final item in items) {
    final seconds = epochSeconds(item);
    if (seconds <= 0) {
      rows.add(TxItemRow(item, startsDay: false, startsMonth: false));
      continue;
    }
    final at = DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
    final day = DateTime(at.year, at.month, at.day);
    final previous = lastDay;
    if (at.year < year) {
      rows.add(TxYearRow(at.year));
      year = at.year;
    }
    rows.add(
      TxItemRow(
        item,
        startsDay: day != previous,
        startsMonth: previous == null || previous.year != day.year || previous.month != day.month,
      ),
    );
    lastDay = day;
  }
  return rows;
}

/// The timeline in its one box, for a [CustomScrollView]: only the rows on
/// screen are built, however long the history. [header] is the box's first
/// line ([HistoryHeader]).
class SliverTxTimeline<T> extends StatelessWidget {
  final List<TxTimelineRow<T>> rows;
  final Widget Function(BuildContext context, TxItemRow<T> row) itemBuilder;
  final Widget? header;

  /// Whether the rows show the coin, which moves where the short line between
  /// two transactions of a day starts.
  final bool coinIcons;

  const SliverTxTimeline({
    super.key,
    required this.rows,
    required this.itemBuilder,
    required this.coinIcons,
    this.header,
  });

  @override
  Widget build(BuildContext context) {
    final header = this.header;
    final first = header == null ? 0 : 1;
    return DecoratedSliver(
      decoration: BoxDecoration(
        color: BrandColors.card,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: BrandColors.border),
      ),
      sliver: SliverPadding(
        // The rows stay inside the border.
        padding: const EdgeInsets.all(1),
        sliver: SliverList.builder(
          itemCount: rows.length + first,
          itemBuilder: (context, i) => i < first
              ? header!
              : TxTimelineTile<T>(
                  row: rows[i - first],
                  // The header draws its own line under it.
                  first: i == first,
                  coinIcons: coinIcons,
                  itemBuilder: itemBuilder,
                ),
        ),
      ),
    );
  }
}

/// One [TxTimelineRow] with the line above it.
class TxTimelineTile<T> extends StatelessWidget {
  final TxTimelineRow<T> row;
  final bool first;
  final bool coinIcons;
  final Widget Function(BuildContext context, TxItemRow<T> row) itemBuilder;

  const TxTimelineTile({
    super.key,
    required this.row,
    required this.first,
    required this.coinIcons,
    required this.itemBuilder,
  });

  @override
  Widget build(BuildContext context) {
    final row = this.row;
    // Between two transactions of one day, the line leaves out their day.
    final sameDay = row is TxItemRow<T> && !row.startsDay;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (!first) ListHairline(indent: sameDay ? TxActivityRow.dayWidth(coinIcon: coinIcons) : 0),
        switch (row) {
          TxYearRow<T>() => Padding(
            padding: TxActivityRow.padding,
            // A heading, so a screen reader can jump from year to year.
            child: Semantics(
              container: true,
              header: true,
              child: Text('${row.year}', style: TxActivityRow.dayStyle),
            ),
          ),
          TxItemRow<T>() => itemBuilder(context, row),
        },
      ],
    );
  }
}

/// The first line of a coin page's transactions: "History", and a button that
/// opens them all on the History screen. Without [onViewAll] (there are none yet) it is a
/// plain heading.
class HistoryHeader extends StatelessWidget {
  final String label;
  final String? viewAllLabel;
  final VoidCallback? onViewAll;

  const HistoryHeader({super.key, required this.label, this.viewAllLabel, this.onViewAll});

  @override
  Widget build(BuildContext context) {
    if (onViewAll == null) {
      return SectionHeader(
        label: label,
        icon: HeadingIcons.history,
        padding: const EdgeInsets.fromLTRB(15, 13, 15, 9),
      );
    }
    const corners = BorderRadius.vertical(top: Radius.circular(15));
    return Semantics(
      container: true,
      button: true,
      // Still the list's heading, to jump to.
      header: true,
      child: Material(
        color: BrandColors.surfaceSunken,
        borderRadius: corners,
        child: InkWell(
          mouseCursor: WidgetStateMouseCursor.clickable,
          borderRadius: corners,
          onTap: onViewAll,
          child: Container(
            constraints: const BoxConstraints(minHeight: 46),
            padding: const EdgeInsets.fromLTRB(15, 12, 10, 12),
            decoration: BoxDecoration(
              border: Border(bottom: BorderSide(color: BrandColors.border)),
            ),
            child: Row(
              children: [
                Icon(HeadingIcons.history, size: 18, color: BrandColors.primaryDeep),
                const SizedBox(width: 8),
                Expanded(child: Text(label, style: BrandText.section)),
                const SizedBox(width: 8),
                Text(
                  viewAllLabel ?? '',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w500,
                    height: 20 / 14,
                    color: BrandColors.primary,
                  ),
                ),
                const SizedBox(width: 8),
                Icon(Icons.chevron_right, size: 18, color: BrandColors.primary),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
