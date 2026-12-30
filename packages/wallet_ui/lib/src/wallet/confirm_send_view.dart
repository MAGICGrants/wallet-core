import 'package:flutter/material.dart';

import '../design/brand.dart';
import '../design/brand_button.dart';
import '../design/brand_card.dart';
import '../design/sheet.dart';
import '../design/warning_callout.dart';
import '../l10n/ui_strings.dart';
import 'coin_mark.dart';

/// Translated strings for [ConfirmSendView]. Injected so the view stays
/// localization-agnostic — each app passes its own generated l10n.
class ConfirmSendLabels {
  final String title;
  final String description;
  final String amount;
  final String networkFee;
  final String total;
  final String address;
  final String openAlias;

  /// The button, which says what it does: "Send 0.25 XMR".
  final String send;
  final String cancel;

  const ConfirmSendLabels({
    required this.title,
    required this.description,
    required this.amount,
    required this.networkFee,
    required this.total,
    required this.address,
    required this.send,
    required this.cancel,
    this.openAlias = 'OpenAlias',
  });
}

/// The "Confirm Send" review, rendered as the body of a brand bottom sheet:
/// amount (with coin mark + fiat), network fee (+ fiat), the two together, an
/// optional OpenAlias row, the whole destination address (+ optional contact
/// name), a high-fee warning, and the Send/Cancel buttons.
///
/// Presentational only — the app builds every display string (amounts, fees,
/// fiat, address), decides whether to show the high-fee warning, and supplies
/// [onConfirm] (its own tx commit). The view owns nothing but the sheet layout;
/// [loading] is injected and blocks dismissal + the buttons.
///
/// The form shows an address shortened, so this is where the whole one is
/// checked. On a small screen or with large text it can start below the edge:
/// Send then waits, and in its place is a button that brings the rest up.
class ConfirmSendView extends StatefulWidget {
  final ConfirmSendLabels labels;

  // Amount row.
  final String coinSymbol;
  final String iconAsset;
  final String amountText;
  final String? amountFiat;

  // Network-fee row.
  final String feeText;
  final String? feeFiat;

  /// Amount and fee together: in the coin, or, when the fee is paid in another
  /// one, only in fiat ([totalFiat]). With neither there is no row.
  final String? totalText;
  final String? totalFiat;

  // Destination.
  final String address;
  final String? openAlias;
  final String? openAliasName;

  /// The contact's name, shown under [address] only when [contactAddress] (the
  /// address that name belongs to) is [address]. So a name never labels another
  /// address, whatever changed in the form after the contact was picked.
  final String? contactName;
  final String? contactAddress;

  // High-fee warning. [highFeeWarning] is the localized sentence with a single
  // occurrence of [highFeeToken]; the view splits on the token and renders
  // [highFeePercent] bold in its place.
  final bool showHighFeeWarning;
  final String? highFeeWarning;
  final String? highFeeToken;
  final String? highFeePercent;

  final Future<void> Function() onConfirm;
  final bool loading;

  const ConfirmSendView({
    super.key,
    required this.labels,
    required this.coinSymbol,
    required this.amountText,
    required this.feeText,
    required this.address,
    required this.onConfirm,
    this.iconAsset = '',
    this.amountFiat,
    this.feeFiat,
    this.totalText,
    this.totalFiat,
    this.openAlias,
    this.openAliasName,
    this.contactName,
    this.contactAddress,
    this.showHighFeeWarning = false,
    this.highFeeWarning,
    this.highFeeToken,
    this.highFeePercent,
    this.loading = false,
  }) : assert(contactName == null || contactAddress != null, 'a contact name needs its address');

  @override
  State<ConfirmSendView> createState() => _ConfirmSendViewState();
}

class _ConfirmSendViewState extends State<ConfirmSendView> {
  final _scroll = ScrollController();

  /// Whether the last line has been on screen; null until it is laid out.
  bool? _seenAll;

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  bool _onMetrics(ScrollMetrics metrics) {
    // Once seen it stays seen.
    final seen = (_seenAll ?? false) || metrics.extentAfter < 1;
    if (seen != _seenAll) setState(() => _seenAll = seen);
    return false;
  }

  void _showRest() => _scroll.animateTo(
    _scroll.position.maxScrollExtent,
    duration: const Duration(milliseconds: 250),
    curve: Curves.easeOut,
  );

  @override
  Widget build(BuildContext context) {
    final ConfirmSendView(
      :labels,
      :coinSymbol,
      :iconAsset,
      :amountText,
      :amountFiat,
      :feeText,
      :feeFiat,
      :totalText,
      :totalFiat,
      :address,
      :openAlias,
      :openAliasName,
      :contactName,
      :contactAddress,
      :showHighFeeWarning,
      :highFeeWarning,
      :highFeeToken,
      :highFeePercent,
      :onConfirm,
      :loading,
    ) = widget;
    final rows = <Widget>[
      _detailRow(
        labels.amount,
        Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                CoinMark(coinSymbol: coinSymbol, iconAsset: iconAsset, size: 22),
                const SizedBox(width: 9),
                // One line at any length: the font shrinks so every digit of
                // the amount being sent stays visible.
                Flexible(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerRight,
                    child: Text(
                      amountText,
                      maxLines: 1,
                      textAlign: TextAlign.end,
                      style: TextStyle(
                        fontFamily: BrandFonts.mono,
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -0.2,
                        color: BrandColors.ink,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            if (amountFiat != null) ...[const SizedBox(height: 4), _fiatText(amountFiat)],
          ],
        ),
      ),
      _detailRow(labels.networkFee, _amounts(feeText, feeFiat)),
      if (totalText != null)
        _detailRow(labels.total, _amounts(totalText, totalFiat, bold: true))
      else if (totalFiat != null)
        _detailRow(labels.total, _amounts(totalFiat, null, bold: true)),
      if (openAlias != null)
        _detailRow(
          labels.openAlias,
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(
                openAlias,
                textAlign: TextAlign.end,
                style: TextStyle(fontSize: 12.5, color: BrandColors.ink),
              ),
              if (openAliasName != null) ...[
                const SizedBox(height: 4),
                _fiatText('($openAliasName)', mono: false),
              ],
            ],
          ),
        ),
      _detailRow(
        labels.address,
        Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            _wholeAddress(address),
            if (contactName != null && contactAddress == address) ...[
              const SizedBox(height: 4),
              _fiatText('($contactName)', mono: false),
            ],
          ],
        ),
      ),
    ];

    // Desktop modal: the card owns the edge padding.
    final hpad = isDesktopModal ? 0.0 : 22.0;

    return SheetHold(
      // The payment is on its way: how it ended is still to be said.
      held: loading,
      child: SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxSheetHeight(context, fraction: 0.95)),
          child: Padding(
            padding: EdgeInsets.only(top: isDesktopModal ? 0 : 10),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const SheetHandle(),
                Padding(
                  padding: EdgeInsets.fromLTRB(hpad, 0, hpad, 16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          SheetIcon(
                            icon: Icons.north_east,
                            bg: BrandColors.surfaceAccent,
                            color: BrandColors.primaryDeep,
                          ),
                          const SizedBox(width: 11),
                          Expanded(
                            child: Semantics(
                              header: true,
                              namesRoute: true,
                              child: Text(labels.title, style: BrandText.sheetTitle),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 7),
                      // Its own node, so the sheet's heading stays the title alone.
                      Semantics(
                        container: true,
                        child: Text(
                          labels.description,
                          style: BrandText.bodyMuted.copyWith(fontSize: 13, height: 1.5),
                        ),
                      ),
                    ],
                  ),
                ),
                Flexible(
                  child: NotificationListener<ScrollMetricsNotification>(
                    onNotification: (n) => _onMetrics(n.metrics),
                    child: NotificationListener<ScrollNotification>(
                      onNotification: (n) => _onMetrics(n.metrics),
                      child: SingleChildScrollView(
                        controller: _scroll,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Padding(
                              padding: EdgeInsets.symmetric(horizontal: hpad),
                              child: BrandCard(
                                radius: 18,
                                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                                child: Column(
                                  children: [
                                    for (var i = 0; i < rows.length; i++) ...[
                                      if (i != 0) Container(height: 1, color: BrandColors.hairline),
                                      rows[i],
                                    ],
                                  ],
                                ),
                              ),
                            ),
                            if (showHighFeeWarning && highFeeWarning != null)
                              Padding(
                                padding: EdgeInsets.fromLTRB(hpad, 12, hpad, 0),
                                child: _highFeeWarning(
                                  highFeeWarning,
                                  highFeeToken ?? '',
                                  highFeePercent ?? '',
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                Padding(
                  padding: EdgeInsets.fromLTRB(hpad, 18, hpad, 8),
                  child: SheetActions(
                    // Two buttons, not one that changes: a key held down on the
                    // first must not go on to send.
                    primary: _seenAll == false
                        ? BrandButton(
                            key: const ValueKey('rest'),
                            label: uiStringsOf(context)?.confirmSendShowRest ?? 'See All Details',
                            icon: Icons.south,
                            iconTrailing: true,
                            onPressed: _showRest,
                          )
                        : BrandButton(
                            key: const ValueKey('send'),
                            label: labels.send,
                            icon: Icons.north_east,
                            iconTrailing: true,
                            loading: loading,
                            onPressed: _seenAll == null ? null : onConfirm,
                          ),
                    secondary: BrandButton.ghost(
                      label: labels.cancel,
                      color: BrandColors.inkMuted,
                      onPressed: loading ? null : () => Navigator.of(context).pop(),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _detailRow(String label, Widget value) {
    // Each label is read with its value, as one line.
    return MergeSemantics(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 14),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              label,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
                height: 1.35,
                color: BrandColors.ink,
              ),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Align(alignment: Alignment.centerRight, child: value),
            ),
          ],
        ),
      ),
    );
  }

  /// A coin amount, and its fiat value under it.
  Widget _amounts(String text, String? fiat, {bool bold = false}) => Column(
    crossAxisAlignment: CrossAxisAlignment.end,
    children: [
      Text(
        text,
        textAlign: TextAlign.end,
        style: TextStyle(
          fontFamily: BrandFonts.mono,
          fontSize: 13,
          fontWeight: bold ? FontWeight.w700 : FontWeight.w500,
          color: BrandColors.ink,
        ),
      ),
      if (fiat != null) ...[const SizedBox(height: 4), _fiatText(fiat)],
    ],
  );

  Widget _fiatText(String text, {bool mono = true}) {
    return Text(
      text,
      textAlign: TextAlign.end,
      style: TextStyle(
        fontFamily: mono ? BrandFonts.mono : null,
        fontSize: 11.5,
        color: BrandColors.inkMuted,
      ),
    );
  }

  /// The whole address, all of it as strong: every character counts, not only
  /// its ends, which a look-alike address copies.
  Widget _wholeAddress(String address) => Text(
    address,
    textAlign: TextAlign.end,
    style: TextStyle(
      fontFamily: BrandFonts.mono,
      fontSize: 12.5,
      height: 1.5,
      fontWeight: FontWeight.w500,
      color: BrandColors.ink,
    ),
  );

  Widget _highFeeWarning(String warning, String token, String percent) {
    // Split the localized string on the placeholder token so the percentage can
    // be bolded regardless of locale. The app inserts a sentinel token (not a
    // space, since the sentence itself has spaces) via its l10n getter.
    final parts = token.isEmpty ? [warning] : warning.split(token);
    // One node: the sentence reads whole, the bold percentage in its place.
    return MergeSemantics(
      child: WarningCard(
        child: Text.rich(
          TextSpan(
            children: [
              TextSpan(text: parts.first),
              TextSpan(
                text: percent,
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
              if (parts.length > 1) TextSpan(text: parts.last),
            ],
          ),
          style: BrandText.body,
        ),
      ),
    );
  }
}

/// Opens [ConfirmSendView] as a brand bottom sheet and resolves to `true` once
/// [onConfirm] succeeds (mirroring the source-of-truth Spice flow), or null if
/// the user dismisses/cancels. [onConfirm] should do the app's own tx commit;
/// the sheet pops `true` after it returns.
///
/// The sheet stays while [onConfirm] runs. Should something else take it away
/// all the same, this still resolves only once [onConfirm] is done, and to how
/// that ended: a payment on its way must not look cancelled.
Future<bool?> showConfirmSendSheet({
  required BuildContext context,
  required ConfirmSendLabels labels,
  required String coinSymbol,
  required String amountText,
  required String feeText,
  required String address,
  required Future<void> Function() onConfirm,
  String iconAsset = '',
  String? amountFiat,
  String? feeFiat,
  String? totalText,
  String? totalFiat,
  String? openAlias,
  String? openAliasName,
  String? contactName,
  String? contactAddress,
  bool showHighFeeWarning = false,
  String? highFeeWarning,
  String? highFeeToken,
  String? highFeePercent,
}) async {
  Future<void>? sending;
  final confirmed = await showBrandSheet<bool>(
    context: context,
    isScrollControlled: true,
    builder: (_) => _ConfirmSendSheet(
      labels: labels,
      coinSymbol: coinSymbol,
      iconAsset: iconAsset,
      amountText: amountText,
      amountFiat: amountFiat,
      feeText: feeText,
      feeFiat: feeFiat,
      totalText: totalText,
      totalFiat: totalFiat,
      address: address,
      openAlias: openAlias,
      openAliasName: openAliasName,
      contactName: contactName,
      contactAddress: contactAddress,
      showHighFeeWarning: showHighFeeWarning,
      highFeeWarning: highFeeWarning,
      highFeeToken: highFeeToken,
      highFeePercent: highFeePercent,
      onConfirm: () => sending = onConfirm(),
    ),
  );
  if (confirmed != null || sending == null) return confirmed;
  try {
    await sending;
    return true;
  } catch (_) {
    // [onConfirm] has said why.
    return null;
  }
}

/// Stateful wrapper that owns the in-flight [loading] flag: runs [onConfirm],
/// and on success pops the sheet with `true`. The app's [onConfirm] surfaces
/// its own errors (snackbars); this just resets loading if it returns without
/// having popped.
class _ConfirmSendSheet extends StatefulWidget {
  final ConfirmSendLabels labels;
  final String coinSymbol;
  final String iconAsset;
  final String amountText;
  final String? amountFiat;
  final String feeText;
  final String? feeFiat;
  final String? totalText;
  final String? totalFiat;
  final String address;
  final String? openAlias;
  final String? openAliasName;
  final String? contactName;
  final String? contactAddress;
  final bool showHighFeeWarning;
  final String? highFeeWarning;
  final String? highFeeToken;
  final String? highFeePercent;
  final Future<void> Function() onConfirm;

  const _ConfirmSendSheet({
    required this.labels,
    required this.coinSymbol,
    required this.iconAsset,
    required this.amountText,
    required this.amountFiat,
    required this.feeText,
    required this.feeFiat,
    required this.totalText,
    required this.totalFiat,
    required this.address,
    required this.openAlias,
    required this.openAliasName,
    required this.contactName,
    required this.contactAddress,
    required this.showHighFeeWarning,
    required this.highFeeWarning,
    required this.highFeeToken,
    required this.highFeePercent,
    required this.onConfirm,
  });

  @override
  State<_ConfirmSendSheet> createState() => _ConfirmSendSheetState();
}

class _ConfirmSendSheetState extends State<_ConfirmSendSheet> {
  bool _loading = false;

  Future<void> _confirm() async {
    setState(() => _loading = true);
    try {
      await widget.onConfirm();
      if (mounted) Navigator.of(context).pop(true);
    } catch (_) {
      // [onConfirm] surfaces its own error (a snackbar) and throws to signal the
      // send did not go through. Swallow it here so a failed send keeps the sheet
      // open for a retry rather than escaping as an unhandled framework error — a
      // dropped connection at confirm time used to crash the app this way.
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ConfirmSendView(
      labels: widget.labels,
      coinSymbol: widget.coinSymbol,
      iconAsset: widget.iconAsset,
      amountText: widget.amountText,
      amountFiat: widget.amountFiat,
      feeText: widget.feeText,
      feeFiat: widget.feeFiat,
      totalText: widget.totalText,
      totalFiat: widget.totalFiat,
      address: widget.address,
      openAlias: widget.openAlias,
      openAliasName: widget.openAliasName,
      contactName: widget.contactName,
      contactAddress: widget.contactAddress,
      showHighFeeWarning: widget.showHighFeeWarning,
      highFeeWarning: widget.highFeeWarning,
      highFeeToken: widget.highFeeToken,
      highFeePercent: widget.highFeePercent,
      loading: _loading,
      onConfirm: _confirm,
    );
  }
}
