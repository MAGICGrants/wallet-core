import 'dart:async';

import 'package:flutter/material.dart';

import 'package:wallet_domain/wallet_domain.dart'
    show CryptoWallet, TxDetails, TxRecipient, TxStatus, txDirectionIncoming, txDirectionOutgoing;
import 'package:wallet_fiat/wallet_fiat.dart' show FiatRateModel;
import 'package:wallet_infra/wallet_infra.dart' show SecureClipboard;

import '../design/brand.dart';
import '../design/click_cursor.dart';
import '../design/toast.dart';
import '../design/brand_button.dart';
import '../design/brand_card.dart';
import '../design/sheet.dart';
import '../l10n/ui_strings.dart';
import 'coin_mark.dart';
import 'format.dart';

/// Translated strings for [showTxDetailsSheet]. The app builds this from its own
/// l10n and passes it in — the package carries no localization of its own.
class TxDetailsSheetLabels {
  final String title;
  final String hash;
  final String amount;
  final String networkFee;
  final String timeAndDate;
  final String confirmationHeight;
  final String confirmations;
  final String viewKey;
  final String recipients;
  final String changeRecipient;
  final String close;
  final String copied;
  final String received;
  final String sent;

  /// Shown in the status banner when the chain reports that a payment to us
  /// failed: mined, and the transfer did not happen. Not for one of ours: that
  /// it failed is the server's word, and someone might pay again on it, so the
  /// sheet says so in words of this package. The same goes for one that was only
  /// given up on, and is in no block.
  ///
  /// Nullable, unlike its siblings, and that is deliberate. This package carries
  /// no localization of its own, so a *required* field would fail both apps'
  /// builds until each added a string, and until then the sheet would present a
  /// failed transaction as a completed one. A non-localized fallback is worse
  /// than translated text and much better than silence, so the status is
  /// displayed either way and the apps can localize on their own schedule.
  final String? failed;

  /// Shown when the chain reports the transaction reverted. Same nullability
  /// reasoning as [failed].
  final String? reverted;

  /// Shown when the broadcast's outcome was never observed. Same nullability
  /// reasoning as [failed].
  final String? unknownStatus;

  /// Address-list header on an incoming tx (the addresses are our own, not who
  /// was paid). Nullable; falls back to [recipients].
  final String? receivedAt;

  /// Shown in place of a mempool tx's height/date. Nullable; falls back to English.
  final String? unconfirmed;

  const TxDetailsSheetLabels({
    required this.title,
    required this.hash,
    required this.amount,
    required this.networkFee,
    required this.timeAndDate,
    required this.confirmationHeight,
    required this.confirmations,
    required this.viewKey,
    required this.recipients,
    required this.changeRecipient,
    required this.close,
    required this.copied,
    required this.received,
    required this.sent,
    this.failed,
    this.reverted,
    this.unknownStatus,
    this.receivedAt,
    this.unconfirmed,
  });
}

/// Read-only details for a single transaction, as a brand bottom sheet. Every
/// value is tappable to copy (SecureClipboard, so the clip is treated as
/// sensitive). Amounts/fee format per the [wallet]'s own decimals/symbols. A
/// status banner is shown at the top for failed/reverted/unknown txs.
///
/// A send that is not mined, and that the server says it does not have, can be
/// sent again from here ([CryptoWallet.resendTx]).
///
/// Presentational: the app injects its translated [labels]; no app l10n here.
///
/// [fiatRate] adds what the amount is worth at the price now, the only one the
/// app has; left out while prices are off or have not loaded.
///
/// [addressLabel] names the wallet's own addresses an incoming transaction
/// arrived at, from the user's address labels; [onOpenAddress], when given,
/// makes a label tappable: the sheet closes and the app opens that address.
void showTxDetailsSheet({
  required BuildContext context,
  required CryptoWallet wallet,
  required TxDetails tx,
  required TxDetailsSheetLabels labels,
  FiatRateModel? fiatRate,
  String? Function(String address)? addressLabel,
  void Function(String address)? onOpenAddress,
}) {
  final rate = fiatRate == null || fiatRate.isDisabled ? null : fiatRate.rateFor(wallet.coinSymbol);
  final valueToday = rate == null
      ? null
      : formatFiat(
          displayAmount(tx.amountBaseUnits, wallet.baseUnitDecimals) * rate,
          fiatRate!.fiatCurrency,
        );
  showBrandSheet<void>(
    context: context,
    isScrollControlled: true,
    maxWidth: 460,
    builder: (context) => _TxDetailsSheet(
      wallet: wallet,
      tx: tx,
      labels: labels,
      valueToday: valueToday,
      addressLabel: addressLabel,
      onOpenAddress: onOpenAddress,
    ),
  );
}

class _TxDetailsSheet extends StatelessWidget {
  final CryptoWallet wallet;
  final TxDetails tx;
  final TxDetailsSheetLabels labels;
  final String? valueToday;
  final String? Function(String address)? addressLabel;
  final void Function(String address)? onOpenAddress;

  const _TxDetailsSheet({
    required this.wallet,
    required this.tx,
    required this.labels,
    this.valueToday,
    this.addressLabel,
    this.onOpenAddress,
  });

  static TextStyle get _labelStyle =>
      TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: BrandColors.ink);
  static TextStyle get _valueStyle =>
      TextStyle(fontFamily: BrandFonts.mono, fontSize: 13, color: BrandColors.ink);
  static TextStyle get _mutedMono =>
      TextStyle(fontFamily: BrandFonts.mono, fontSize: 12.5, color: BrandColors.inkMuted);
  static TextStyle get _mutedText => TextStyle(fontSize: 12.5, color: BrandColors.inkMuted);

  void _copy(BuildContext context, String text) {
    SecureClipboard.copy(text);
    showCopyToast(context, labels.copied);
  }

  /// Every digit: transaction details are the record of what moved, so they
  /// never trim or round.
  String _fmtAmount(BigInt units) =>
      formatExactAmount(units, wallet.baseUnitDecimals, symbol: wallet.coinSymbol);

  /// Status-banner text, or null when there is nothing to warn about. Falls
  /// back to English when the app has not supplied a string: see
  /// [TxDetailsSheetLabels.failed] for why that is the right trade here.
  String? _statusBanner(BuildContext context) => switch (tx.status) {
    TxStatus.ok => null,
    // In no block, so nothing shows that it failed: no server has it, which is
    // not to say that nobody was paid.
    TxStatus.failed when tx.height <= 0 =>
      uiStringsOf(context)?.txDetailsNotSeen ??
          'Your server has not seen this payment, so it was probably not sent. '
              'Check with the recipient before you pay again.',
    TxStatus.failed when tx.direction == txDirectionOutgoing =>
      uiStringsOf(context)?.txDetailsPaymentFailed ??
          'Your server says this payment failed, so the recipient was probably not paid. '
              'Check with the recipient and a trusted block explorer before you pay again.',
    TxStatus.failed => labels.failed ?? 'This transaction failed. The funds were not sent.',
    TxStatus.unknown =>
      labels.unknownStatus ??
          'This transaction was not confirmed as sent. Check before sending again.',
  };

  @override
  Widget build(BuildContext context) {
    // Desktop: centered modal card (no drag handle, no bottom Close/SafeArea).
    final desktop = isDesktopModal;
    final incoming = tx.direction == txDirectionIncoming;
    final statusBanner = _statusBanner(context);
    final valueTodayLabel = uiStringsOf(context)?.txDetailsValueToday;
    final date = DateTime.fromMillisecondsSinceEpoch(tx.timestamp * 1000);
    final feeText = formatExactAmount(
      tx.feeBaseUnits,
      wallet.feeBaseUnitDecimals,
      symbol: wallet.feeCoinSymbol,
    );
    // A mempool tx has no block/timestamp; shown raw they read as 0 / 31 Dec 1969.
    final unconfirmed = labels.unconfirmed ?? 'Unconfirmed';
    final heightText = tx.height <= 0 ? unconfirmed : userNumber('${tx.height}');
    final dateText = tx.timestamp <= 0
        ? unconfirmed
        : '${formatTime(date)} · ${formatDate(date, locale: dateLocaleOf(context))}';
    // Read without the dot.
    final dateSpoken = dateText.replaceAll(' · ', ', ');

    final recipients = tx.recipients.where((r) => !r.isChange).toList();
    final change = tx.recipients.where((r) => r.isChange).toList();

    final inner = ConstrainedBox(
      constraints: BoxConstraints(maxHeight: MediaQuery.of(context).size.height * 0.86),
      child: Padding(
        // Desktop: the modal card owns the edge padding.
        padding: desktop ? EdgeInsets.zero : const EdgeInsets.fromLTRB(16, 10, 16, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (!desktop) const SheetHandle(),
            _header(context, incoming),
            if (statusBanner != null) ...[const SizedBox(height: 14), _banner(statusBanner)],
            if (tx.direction == txDirectionOutgoing &&
                tx.height <= 0 &&
                tx.status != TxStatus.failed)
              _Resend(wallet: wallet, tx: tx),
            const SizedBox(height: 18),
            Flexible(
              child: SingleChildScrollView(
                child: _card(context, [
                  _row(context, labels.amount, _fmtAmount(tx.amountBaseUnits), bold: true),
                  if (valueToday != null && valueTodayLabel != null)
                    _row(context, valueTodayLabel, valueToday!, bold: true),
                  // The fee is only paid by the sender; received txs don't show it.
                  if (!incoming) _row(context, labels.networkFee, feeText),
                  _row(context, labels.hash, shortenMiddle(tx.hash), copyText: tx.hash),
                  _row(context, labels.timeAndDate, dateText, mono: false, spoken: dateSpoken),
                  _row(context, labels.confirmationHeight, heightText, mono: false),
                  _row(context, labels.confirmations, '${tx.confirmations}', mono: false),
                  if (tx.key.isNotEmpty)
                    _row(
                      context,
                      labels.viewKey,
                      shortenMiddle(tx.key, head: 6, tail: 4),
                      copyText: tx.key,
                    ),
                  if (recipients.isNotEmpty)
                    _addressList(
                      context,
                      incoming ? (labels.receivedAt ?? labels.recipients) : labels.recipients,
                      recipients,
                      ownAddresses: incoming,
                    ),
                  if (change.isNotEmpty) _addressList(context, labels.changeRecipient, change),
                ]),
              ),
            ),
            if (!desktop) ...[
              const SizedBox(height: 14),
              BrandButton.ghost(
                label: labels.close,
                color: BrandColors.inkMuted,
                onPressed: () => Navigator.pop(context),
              ),
            ],
          ],
        ),
      ),
    );

    return desktop ? inner : SafeArea(top: false, child: inner);
  }

  /// A reverted transaction is not one more attribute of a successful one:
  /// everything below reads as a receipt, so the warning leads.
  Widget _banner(String text) {
    // One node, so the warning reads whole before the receipt below it.
    return Semantics(
      container: true,
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: BrandColors.errorBg,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: BrandColors.error.withValues(alpha: 0.3)),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.warning_rounded, size: 18, color: BrandColors.error),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                text,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  height: 1.35,
                  color: BrandColors.error,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _header(BuildContext context, bool incoming) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        SizedBox(
          width: 42,
          height: 42,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              CoinMark(coinSymbol: wallet.coinSymbol, iconAsset: wallet.iconAsset, size: 40),
              Positioned(
                right: -1,
                bottom: -1,
                child: Container(
                  width: 18,
                  height: 18,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: BrandColors.paper,
                    shape: BoxShape.circle,
                    border: Border.all(color: BrandColors.hairline, width: 1.5),
                  ),
                  child: Icon(
                    incoming ? Icons.south : Icons.north,
                    size: 11,
                    color: incoming ? BrandColors.success : BrandColors.primary,
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: 14),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Semantics(
                header: true,
                namesRoute: true,
                child: Text(labels.title, style: BrandText.sheetTitle),
              ),
              const SizedBox(height: 3),
              // Its own node, so the sheet's heading stays the title alone.
              Semantics(
                container: true,
                child: Text(
                  incoming ? labels.received : labels.sent,
                  style: BrandText.caption.copyWith(fontSize: 12.5, color: BrandColors.inkMuted),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _card(BuildContext context, List<Widget> rows) {
    return BrandCard(
      padding: const EdgeInsets.symmetric(horizontal: 15),
      child: Column(
        children: [
          for (var i = 0; i < rows.length; i++) ...[
            if (i != 0) Container(height: 1, color: BrandColors.hairline),
            rows[i],
          ],
        ],
      ),
    );
  }

  Widget _row(
    BuildContext context,
    String label,
    String value, {
    bool mono = true,
    bool bold = false,
    String? copyText,
    String? spoken,
  }) {
    // One button named for what it copies ("Copy Hash"), then the value as
    // shown; the label's own text would only repeat the name.
    final copyLabel = uiStringsOf(context)?.a11yCopyValue(label);
    return Tappable(
      behavior: HitTestBehavior.opaque,
      onTap: () => _copy(context, copyText ?? value),
      semanticLabel: copyLabel,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 14),
        child: Row(
          children: [
            ExcludeSemantics(
              excluding: copyLabel != null,
              child: Text(label, style: _labelStyle),
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Text(
                value,
                semanticsLabel: spoken,
                textAlign: TextAlign.end,
                style: mono
                    ? _valueStyle.copyWith(
                        fontWeight: bold ? FontWeight.w700 : FontWeight.w400,
                        fontSize: bold ? 15 : 13,
                      )
                    : TextStyle(fontSize: 13, color: BrandColors.ink),
              ),
            ),
            const SizedBox(width: 10),
            Icon(Icons.copy_outlined, size: 15, color: BrandColors.inkFaint),
          ],
        ),
      ),
    );
  }

  Widget _copyIcon(
    BuildContext context,
    String text, {
    required String? semanticLabel,
    EdgeInsetsGeometry padding = const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
  }) => Tappable(
    behavior: HitTestBehavior.opaque,
    onTap: () => _copy(context, text),
    semanticLabel: semanticLabel,
    child: Padding(
      padding: padding,
      child: Icon(Icons.copy_outlined, size: 15, color: BrandColors.inkFaint),
    ),
  );

  /// gets the same line, rather than an address-only row with no amount.
  ///
  /// [ownAddresses]: the entries are the wallet's own (an incoming
  /// transaction's), so a label the user gave one is shown above it.
  Widget _addressList(
    BuildContext context,
    String label,
    List<TxRecipient> entries, {
    bool ownAddresses = false,
  }) {
    final strings = uiStringsOf(context);
    final copyAddress = strings?.a11yCopyValue(strings.address);
    final copyAmount = strings?.a11yCopyValue(labels.amount);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // The list's heading, read with its count.
          MergeSemantics(
            child: Semantics(
              header: true,
              child: Row(
                children: [
                  Text(label, style: _labelStyle),
                  const Spacer(),
                  Text('${entries.length}', style: _mutedText),
                ],
              ),
            ),
          ),
          for (final r in entries) ...[
            if (ownAddresses ? addressLabel?.call(r.address) : null case final name?)
              Padding(
                padding: const EdgeInsets.only(top: 10),
                child: _addressLabelChip(context, name, r.address),
              ),
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Row(
                children: [
                  Text(
                    shortAddress(r.address),
                    // Its two ends, without the ellipsis between them.
                    semanticsLabel: strings == null
                        ? null
                        : shortAddressSpoken(r.address, strings.a11yAddressEnds),
                    style: _mutedMono,
                  ),
                  _copyIcon(context, r.address, semanticLabel: copyAddress),
                  // Laid out like [_row]'s value: all the spare width, the text at
                  // its end, then a 10px gap and the icon flush right, so the
                  // amount lines up with the column above. A Flexible address
                  // beside a Spacer split that width, and when the address was
                  // shorter than its half the rest landed after the amount.
                  Expanded(
                    child: Text(
                      _fmtAmount(r.amountBaseUnits),
                      textAlign: TextAlign.end,
                      style: _valueStyle,
                    ),
                  ),
                  _copyIcon(
                    context,
                    _fmtAmount(r.amountBaseUnits),
                    semanticLabel: copyAmount,
                    padding: const EdgeInsets.only(left: 10, top: 6, bottom: 6),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// The label of one of the wallet's own addresses, as a tag chip; tappable
  /// when the app can open the address.
  Widget _addressLabelChip(BuildContext context, String name, String address) {
    final chip = Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
      decoration: BoxDecoration(color: BrandColors.surfaceAccent, borderRadius: BrandRadii.rPill),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.sell_outlined, size: 13, color: BrandColors.primaryDeep),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500, color: BrandColors.ink),
            ),
          ),
          if (onOpenAddress != null) ...[
            const SizedBox(width: 4),
            Icon(Icons.chevron_right, size: 15, color: BrandColors.inkMuted),
          ],
        ],
      ),
    );
    final open = onOpenAddress;
    if (open == null) return Align(alignment: Alignment.centerLeft, child: chip);
    return Align(
      alignment: Alignment.centerLeft,
      // A button to screen readers and the keyboard (Tappable).
      child: Tappable(
        onTap: () {
          Navigator.pop(context);
          open(address);
        },
        child: chip,
      ),
    );
  }
}

/// "Retry Sending", for as long as the server says it does not have [tx]: asked
/// when the sheet opens, and again while it is open, as either can change.
class _Resend extends StatefulWidget {
  final CryptoWallet wallet;
  final TxDetails tx;

  const _Resend({required this.wallet, required this.tx});

  @override
  State<_Resend> createState() => _ResendState();
}

class _ResendState extends State<_Resend> {
  static const _askAgainAfter = Duration(seconds: 10);

  Timer? _next;
  bool _offered = false;
  bool _sending = false;

  @override
  void initState() {
    super.initState();
    unawaited(_ask());
  }

  @override
  void dispose() {
    _next?.cancel();
    super.dispose();
  }

  Future<void> _ask() async {
    final offered = await widget.wallet.canResend(widget.tx);
    if (!mounted) return;
    if (!_sending) setState(() => _offered = offered);
    _next = Timer(_askAgainAfter, _ask);
  }

  Future<void> _resend() async {
    final strings = uiStringsOf(context);
    setState(() => _sending = true);
    try {
      await widget.wallet.resendTx(widget.tx);
    } catch (_) {
      // Still where it was, and as safe to try again.
      if (!mounted) return;
      setState(() => _sending = false);
      if (strings != null) showBrandToast(context, strings.txResendFailed);
      return;
    }
    if (!mounted) return;
    // What the sheet shows of it is no longer so.
    if (strings != null) showBrandToast(context, strings.sendTransactionSuccessfullySent);
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final strings = uiStringsOf(context);
    if (!_offered || strings == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            strings.txResendNote,
            style: BrandText.bodyMuted.copyWith(fontSize: 13, height: 1.5),
          ),
          const SizedBox(height: 10),
          BrandButton(
            label: strings.txResend,
            icon: Icons.refresh_rounded,
            loading: _sending,
            onPressed: _resend,
          ),
        ],
      ),
    );
  }
}
