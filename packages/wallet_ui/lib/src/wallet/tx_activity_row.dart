import 'package:flutter/material.dart';
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_fiat/wallet_fiat.dart' show FiatRateModel;

import '../design/brand.dart';
import '../design/click_cursor.dart';
import '../l10n/ui_strings.dart';
import 'coin_mark.dart';
import 'format.dart';

/// A single transaction paired with the asset it belongs to, for a merged
/// activity timeline (coin home + global history).
typedef TxEntry = ({TxDetails tx, CryptoWallet asset});

/// The translated "Received" / "Sent" labels, injected so this widget stays
/// localization-agnostic (each app passes its own generated strings).
class TxActivityLabels {
  final String received, sent;
  const TxActivityLabels({required this.received, required this.sent});
}

/// One activity row: the day, the coin or the direction, "Received/Sent" with
/// the time under it, and the signed amount with its fiat value.
class TxActivityRow extends StatelessWidget {
  final TxDetails tx;
  final CryptoWallet asset;
  final TxActivityLabels labels;
  final FiatRateModel fiatRate;

  /// Shows the day's number, on the first transaction of a day, and the month
  /// under it, on the newest of a month (`TxItemRow`). Every row says its date
  /// to screen readers.
  final bool showDay;
  final bool showMonth;

  /// When false, a plain arrow stands in for the coin — for a list with one
  /// coin only.
  final bool showCoinIcon;
  final VoidCallback onTap;

  const TxActivityRow({
    super.key,
    required this.tx,
    required this.asset,
    required this.labels,
    required this.fiatRate,
    required this.showDay,
    required this.showMonth,
    this.showCoinIcon = true,
    required this.onTap,
  });

  static const padding = EdgeInsets.symmetric(horizontal: 15, vertical: 9);
  static const _dayColumn = 26.0;
  static double _gap(bool coinIcon) => coinIcon ? 10 : 6;

  /// From the box's edge to the end of the day column, where the line between
  /// two transactions of one day starts.
  static double dayWidth({required bool coinIcon}) => padding.left + _dayColumn + _gap(coinIcon);

  /// The day's number, and an earlier year.
  static TextStyle get dayStyle => TextStyle(
    fontSize: 14,
    fontWeight: FontWeight.w500,
    height: _line / 14,
    color: BrandColors.ink,
  );

  /// Both lines of a row are this high.
  static const _line = 18.0;

  @override
  Widget build(BuildContext context) {
    final incoming = tx.direction == txDirectionIncoming;
    final coinRate = fiatRate.rateFor(asset.coinSymbol);
    // The fiat figure only; the coin amount is written from base units below.
    final amount = displayAmount(tx.amountBaseUnits, asset.baseUnitDecimals);
    final amountFiat = coinRate != null && !fiatRate.isDisabled ? amount * coinRate : null;
    final amountText = formatTrimmedAmount(
      tx.amountBaseUnits.abs(),
      asset.baseUnitDecimals,
      fiatRate.trimDigitsOf(asset),
      symbol: asset.coinSymbol,
    );
    final confirmed = asset.isTxConfirmed(tx);
    final amountColor = incoming ? BrandColors.success : BrandColors.ink;

    // Leading status cue: a failed or unresolved send must not read as an
    // ordinary pending. Null = nothing to flag (confirmed, or a healthy mempool
    // tx shows the hourglass). The tx details sheet carries the full wording.
    final (IconData, Color)? statusCue = switch (tx.status) {
      TxStatus.failed => (Icons.error_outline_rounded, BrandColors.error),
      TxStatus.unknown => (Icons.warning_rounded, BrandColors.warning),
      TxStatus.ok => confirmed ? null : (Icons.hourglass_top_rounded, BrandColors.primaryDeep),
    };
    // The cue in words, read with the row: the icon alone says nothing to a
    // screen reader, and a failed send must not sound like a sent one.
    final strings = uiStringsOf(context);
    final String? statusWords = switch (tx.status) {
      TxStatus.failed => strings?.a11yTxFailed,
      TxStatus.unknown => strings?.a11yTxUnknown,
      TxStatus.ok => confirmed ? null : strings?.pending,
    };
    // Not in a block yet, and the server gave no time for it.
    final date = tx.timestamp <= 0
        ? null
        : DateTime.fromMillisecondsSinceEpoch(tx.timestamp * 1000);
    final gap = SizedBox(width: _gap(showCoinIcon));
    final locale = dateLocaleOf(context);

    TextStyle amountStyle({required bool bold, required Color color}) => TextStyle(
      fontFamily: BrandFonts.mono,
      fontSize: 13.5,
      fontWeight: bold ? FontWeight.w700 : FontWeight.w400,
      height: _line / 13.5,
      color: color,
      fontFeatures: const [FontFeature.tabularFigures()],
    );

    return Tappable(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Padding(
        padding: padding,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Semantics(
              label: date == null ? null : formatDate(date, locale: locale),
              child: ExcludeSemantics(
                child: ConstrainedBox(
                  // Wider only when large text needs it. Beside a logo the day
                  // is centered on it; beside an arrow it is on the first line.
                  constraints: BoxConstraints(
                    minWidth: _dayColumn,
                    minHeight: showCoinIcon ? TxActivityIcon.logoSize : 0,
                  ),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (date != null && showDay) Text('${date.day}', style: dayStyle),
                      if (date != null && showMonth)
                        Text(
                          formatShortMonth(date, locale: locale),
                          style: dayStyle.copyWith(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            height: _line / 12,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
            gap,
            TxActivityIcon(asset: asset, incoming: incoming, showCoinIcon: showCoinIcon),
            gap,
            Expanded(
              child: Wrap(
                // With large text the amounts go under the label rather than
                // squeeze it.
                alignment: WrapAlignment.spaceBetween,
                spacing: 8,
                children: [
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(incoming ? labels.received : labels.sent, style: dayStyle),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (statusCue != null) ...[
                            Icon(
                              statusCue.$1,
                              size: 12,
                              color: statusCue.$2,
                              semanticLabel: statusWords,
                            ),
                            const SizedBox(width: 4),
                          ],
                          Flexible(
                            child: Text(
                              date == null ? '' : formatTime(date),
                              style: TextStyle(
                                fontSize: 12,
                                height: _line / 12,
                                color: BrandColors.inkMuted,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                  // Every digit of an 18-decimal amount is long: past this width it
                  // wraps too.
                  ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: _line * 2, maxWidth: 200),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Text(
                          '${incoming ? '+' : '−'}$amountText',
                          textAlign: TextAlign.end,
                          style: amountStyle(bold: amountFiat == null, color: amountColor),
                        ),
                        if (amountFiat != null)
                          Text(
                            formatFiat(amountFiat, fiatRate.fiatCurrency),
                            textAlign: TextAlign.end,
                            style: amountStyle(bold: true, color: BrandColors.inkMuted),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// The asset's chain tile with a small direction badge (receive / send). When
/// [showCoinIcon] is false, just the arrow, beside the row's first line.
class TxActivityIcon extends StatelessWidget {
  final CryptoWallet asset;
  final bool incoming;
  final bool showCoinIcon;

  static const logoSize = 36.0;

  const TxActivityIcon({
    super.key,
    required this.asset,
    required this.incoming,
    this.showCoinIcon = true,
  });

  @override
  Widget build(BuildContext context) {
    if (!showCoinIcon) {
      return SizedBox(
        height: 18,
        child: Icon(
          incoming ? Icons.arrow_downward_rounded : Icons.arrow_upward_rounded,
          size: 16,
          color: incoming ? BrandColors.success : BrandColors.primary,
        ),
      );
    }
    return SizedBox(
      width: 38,
      height: logoSize,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          CoinMark(coinSymbol: asset.coinSymbol, iconAsset: asset.iconAsset, size: logoSize),
          Positioned(
            right: -2,
            bottom: -4,
            child: Container(
              width: 17,
              height: 17,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: BrandColors.paper,
                shape: BoxShape.circle,
                border: Border.all(color: BrandColors.hairline, width: 1.5),
              ),
              child: Icon(
                incoming ? Icons.south : Icons.north,
                size: 10,
                color: incoming ? BrandColors.success : BrandColors.primary,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
