import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../design/brand.dart';
import '../design/click_cursor.dart';
import '../design/brand_button.dart';
import '../design/contact_tile.dart';
import '../design/brand_screen_header.dart';
import '../design/brand_segmented.dart';
import '../design/mini_action_button.dart';
import '../design/section_header.dart';
import '../l10n/ui_strings.dart';
import 'amount_entry_controller.dart';
import 'amount_text.dart';
import 'coin_mark.dart';
import 'format.dart';

/// Translated strings for [SendView]. Injected so the view stays
/// localization-agnostic — each app passes its own generated l10n.
class SendLabels {
  final String title;
  final String toLabel;
  final String amount;
  final String priorityHeading;
  final String networkFee;
  final String sendButton;
  final String cancel;
  final String pasteButton;
  final String scanButton;
  final String contactsButton;
  final String maxButton;

  /// In the empty To field, where a name can be typed; null leaves only the
  /// buttons (a coin without OpenAlias, or OpenAlias turned off in settings).
  final String? addressHint;
  final List<String> priorityLabels;

  /// Screen-reader label for the unit chip that swaps coin and fiat entry.
  final String switchUnit;

  const SendLabels({
    required this.title,
    required this.toLabel,
    required this.amount,
    required this.priorityHeading,
    required this.networkFee,
    required this.sendButton,
    required this.cancel,
    required this.pasteButton,
    required this.scanButton,
    required this.contactsButton,
    required this.maxButton,
    required this.addressHint,
    required this.priorityLabels,
    required this.switchUnit,
  });
}

/// The send screen body: a header; an optional asset/"From" section (Spice's
/// multicoin dropdown, injected as [assetSection]); the [SendToCard]; the
/// [SendAmountCard]; the [SendPriorityCard]; and a Cancel/Review row.
///
/// Presentational only — the app owns every controller, all validation, fee
/// calculation, OpenAlias resolution, contact resolution, and the send/confirm
/// flow. The view renders injected state and calls back. The apps' desktop
/// forms lay out the same three cards.
class SendView extends StatelessWidget {
  final SendLabels labels;
  final VoidCallback onBack;

  /// Spice's "From" asset dropdown widget (with its own section label), or null
  /// to omit the section entirely (Skylight, single-coin).
  final Widget? assetSection;

  final Widget toCard;
  final Widget amountCard;
  final Widget priorityCard;

  // Review / cancel.
  final VoidCallback onCancel;
  final VoidCallback? onSend;
  final bool sendLoading;

  const SendView({
    super.key,
    required this.labels,
    required this.onBack,
    required this.toCard,
    required this.amountCard,
    required this.priorityCard,
    required this.onCancel,
    required this.onSend,
    this.assetSection,
    this.sendLoading = false,
  });

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: BrandColors.paper,
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                  child: BrandScreenHeader(
                    onBack: onBack,
                    center: Text(labels.title, style: BrandText.appBar.copyWith(fontSize: 16)),
                  ),
                ),
                Expanded(
                  child: ListView(
                    padding: const EdgeInsets.fromLTRB(16, 26, 16, 16),
                    children: [
                      if (assetSection != null) ...[assetSection!, const SizedBox(height: 14)],
                      toCard,
                      const SizedBox(height: 14),
                      amountCard,
                      const SizedBox(height: 14),
                      priorityCard,
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                  child: Row(
                    children: [
                      BrandButton.ghost(
                        label: labels.cancel,
                        color: BrandColors.inkMuted,
                        expand: false,
                        onPressed: onCancel,
                      ),
                      const SizedBox(width: 9),
                      Expanded(
                        child: BrandButton(
                          label: labels.sendButton,
                          loading: sendLoading,
                          onPressed: onSend,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// What is wrong with a field, as the last line of its box, spoken as it
/// appears.
class _ErrorLine extends StatelessWidget {
  final String text;

  const _ErrorLine(this.text);

  @override
  Widget build(BuildContext context) => Semantics(
    container: true,
    liveRegion: true,
    child: Text(
      text,
      style: TextStyle(
        fontSize: 12.5,
        fontWeight: FontWeight.w500,
        height: 1.36,
        color: BrandColors.error,
      ),
    ),
  );
}

/// "To": who is paid. While there is no address, a field for an OpenAlias name
/// over Paste, Scan and Contacts; once there is one, however it got there, the
/// coin's logo with the short address (or the contact, or the name that was
/// looked up) and a button that clears it. Confirm Send shows the whole
/// address.
///
/// It reads what it shows from [controller], which is also what the app sends
/// to, so the two cannot differ.
class SendToCard extends StatefulWidget {
  final SendLabels labels;
  final TextEditingController controller;
  final FocusNode? focusNode;

  /// Whether a text is a whole address of this coin.
  final bool Function(String text) isAddress;

  /// The OpenAlias name that was looked up and found; it stands for the
  /// address while the field holds it.
  final String? openAlias;

  /// A lookup is in flight.
  final bool resolving;
  final String coinSymbol;
  final String iconAsset;

  /// The contact the address was picked from; the app drops it as soon as the
  /// field holds another address.
  final String? contactName;
  final String error;
  final VoidCallback onPaste;

  /// Null hides Scan (desktop).
  final VoidCallback? onScan;
  final VoidCallback onPickContact;

  /// Empties [controller], and drops the contact.
  final VoidCallback onClear;

  /// The desktop form's: the buttons keep their own width.
  final bool wide;

  const SendToCard({
    super.key,
    required this.labels,
    required this.controller,
    required this.isAddress,
    required this.coinSymbol,
    required this.iconAsset,
    required this.error,
    required this.onPaste,
    required this.onPickContact,
    required this.onClear,
    this.focusNode,
    this.openAlias,
    this.resolving = false,
    this.contactName,
    this.onScan,
    this.wide = false,
  });

  @override
  State<SendToCard> createState() => _SendToCardState();
}

class _SendToCardState extends State<SendToCard> {
  FocusNode? _ownNode;
  FocusNode get _node => widget.focusNode ?? (_ownNode ??= FocusNode());

  @override
  void dispose() {
    _ownNode?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final w = widget;
    return SectionCard(
      label: w.labels.toLabel,
      icon: HeadingIcons.to,
      gap: w.wide ? 14 : 12,
      padding: w.wide
          ? const EdgeInsets.symmetric(horizontal: 16, vertical: 15)
          : const EdgeInsets.fromLTRB(14, 13, 14, 12),
      borderColor: w.error.isEmpty ? null : BrandColors.error,
      child: ListenableBuilder(
        listenable: Listenable.merge([w.controller, _node]),
        builder: (context, _) {
          final settled = _settled(context, w.controller.text);
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: settled != null
                ? [
                    settled,
                    if (w.error.isNotEmpty) ...[const SizedBox(height: 9), _ErrorLine(w.error)],
                  ]
                : _entry(context),
          );
        },
      ),
    );
  }

  /// The row that stands for [text] once it says who is paid; null before.
  Widget? _settled(BuildContext context, String text) {
    final w = widget;
    if (text.isEmpty) return null;
    final ends = uiStringsOf(context)?.a11yAddressEnds;
    final spoken = ends == null ? null : shortAddressSpoken(text, ends);
    final contact = w.contactName;
    final logo = CoinMark(coinSymbol: w.coinSymbol, iconAsset: w.iconAsset, size: 34);
    if (contact != null) {
      return _row(
        ContactTile(name: contact, size: 34),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              contact,
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w500, color: BrandColors.ink),
            ),
            const SizedBox(height: 3),
            Text(
              shortAddress(text),
              semanticsLabel: spoken,
              style: TextStyle(
                fontFamily: BrandFonts.mono,
                fontSize: 11,
                color: BrandColors.inkMuted,
              ),
            ),
          ],
        ),
      );
    }
    if (w.isAddress(text)) {
      return _row(
        logo,
        Text(
          shortAddress(text),
          semanticsLabel: spoken,
          style: TextStyle(
            fontFamily: BrandFonts.mono,
            fontSize: 14.5,
            height: 20 / 14.5,
            fontWeight: FontWeight.w700,
            color: BrandColors.ink,
          ),
        ),
      );
    }
    // Not while it is being typed: a shorter name can be one too.
    if (text == w.openAlias && !_node.hasFocus) {
      return _row(
        logo,
        Text(
          text,
          style: TextStyle(
            fontSize: 14.5,
            height: 20 / 14.5,
            fontWeight: FontWeight.w700,
            color: BrandColors.ink,
          ),
        ),
      );
    }
    return null;
  }

  Widget _row(Widget mark, Widget name) => Row(
    children: [
      mark,
      const SizedBox(width: 11),
      Expanded(
        // Spoken as it takes the field's place.
        child: Semantics(container: true, liveRegion: true, child: MergeSemantics(child: name)),
      ),
      const SizedBox(width: 11),
      Tappable(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onClear,
        semanticLabel: uiStringsOf(context)?.a11yClear,
        focusRadius: BorderRadius.circular(17),
        child: Container(
          width: 34,
          height: 34,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: BrandColors.surfaceSunken,
            shape: BoxShape.circle,
            border: Border.all(color: BrandColors.border),
          ),
          child: Icon(Icons.close, size: 15, color: BrandColors.ink),
        ),
      ),
    ],
  );

  List<Widget> _entry(BuildContext context) {
    final w = widget;
    final hint = w.labels.addressHint;
    TextStyle style(Color color) => TextStyle(fontSize: 14, height: 20 / 14, color: color);
    return [
      // With no name to type, a field only for what was pasted and is no
      // address, so it can be seen and corrected.
      if (hint != null || w.controller.text.isNotEmpty) ...[
        // Named like the heading above it; the hint alone leaves the field
        // nameless once it holds something.
        Semantics(
          label: w.labels.toLabel,
          child: TextField(
            controller: w.controller,
            focusNode: _node,
            maxLines: null,
            textInputAction: TextInputAction.done,
            autocorrect: false,
            style: style(BrandColors.ink),
            decoration: InputDecoration(
              isCollapsed: true,
              border: InputBorder.none,
              hintText: hint,
              hintMaxLines: 3,
              hintStyle: style(BrandColors.inkMuted),
              suffixIconConstraints: const BoxConstraints(minWidth: 0, minHeight: 0),
              suffixIcon: w.resolving
                  ? Padding(
                      padding: const EdgeInsets.only(left: 8),
                      child: SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(
                          strokeWidth: 1.8,
                          color: BrandColors.primary,
                          semanticsLabel: uiStringsOf(context)?.a11yLoading,
                        ),
                      ),
                    )
                  : null,
            ),
          ),
        ),
        if (w.error.isNotEmpty) _ErrorLine(w.error),
        SizedBox(height: w.wide ? 14 : 12),
      ] else if (w.error.isNotEmpty) ...[
        _ErrorLine(w.error),
        const SizedBox(height: 12),
      ],
      _buttons(context),
    ];
  }

  static const _buttonGap = 7.0;

  Widget _buttons(BuildContext context) {
    final w = widget;
    final buttons = [
      MiniActionButton(
        icon: Icons.content_paste_outlined,
        label: w.labels.pasteButton,
        onTap: w.onPaste,
        padding: w.wide ? 14 : 6,
      ),
      if (w.onScan != null)
        MiniActionButton(
          icon: Icons.qr_code_scanner,
          label: w.labels.scanButton,
          onTap: w.onScan!,
          padding: w.wide ? 14 : 6,
        ),
      MiniActionButton(
        icon: w.wide ? Icons.people_outline : Icons.person_outline,
        label: w.labels.contactsButton,
        onTap: w.onPickContact,
        padding: w.wide ? 14 : 6,
      ),
    ];
    if (w.wide) return Wrap(spacing: 8, runSpacing: 8, children: buttons);
    // Side by side and equally wide, or under each other where a word would
    // break: large text, a small phone, another language.
    return LayoutBuilder(
      builder: (context, constraints) {
        final each = (constraints.maxWidth - _buttonGap * (buttons.length - 1)) / buttons.length;
        if (buttons.any((b) => b.widthIn(context) > each)) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: _buttonGap,
            children: buttons,
          );
        }
        return Row(
          spacing: _buttonGap,
          children: [for (final b in buttons) Expanded(child: b)],
        );
      },
    );
  }
}

/// "Amount": the amount field (with the fiat-symbol prefix and decimals-limited
/// input), the tappable unit chip that swaps coin/fiat entry, MAX, one line with
/// the value in the other unit and the price it was worked out at, an optional
/// available line, and, last, what is wrong. Reads everything it shows from
/// [amount], so both apps render fiat identically, on the phone and on desktop.
class SendAmountCard extends StatelessWidget {
  const SendAmountCard({
    super.key,
    required this.label,
    required this.amount,
    required this.maxLabel,
    required this.switchUnitLabel,
    required this.onMax,
    this.error = '',
    this.availableText,
    this.availableLeading,
    this.onAvailableTap,
    this.wide = false,
  });

  final String label;
  final AmountEntryController amount;
  final String maxLabel;

  /// Screen-reader label for the unit chip that swaps coin and fiat entry.
  final String switchUnitLabel;
  final VoidCallback onMax;
  final String error;

  /// Available-balance line (Skylight: `x available`, tappable for MAX). Null on
  /// Spice, where available lives on the "From" card.
  final String? availableText;

  /// Optional leading widget on the available line (Skylight's Monero glyph).
  final Widget? availableLeading;

  /// Tapping the available line sets MAX; null makes it inert.
  final VoidCallback? onAvailableTap;

  /// The desktop form's paddings.
  final bool wide;

  static const _corners = BorderRadius.all(Radius.circular(12));

  @override
  Widget build(BuildContext context) =>
      ListenableBuilder(listenable: amount, builder: (context, _) => _card(context));

  Widget _card(BuildContext context) {
    final quote = amount.quote;
    final fiatEntry = amount.unit == AmountUnit.fiat && quote != null;
    final value = _valueLine(context);
    final fiatDecimals = quote?.currency.decimals ?? 0;
    final refused = amount.refused ? uiStringsOf(context)?.sendAmountFormatError : null;
    final wrong = refused ?? (error.isEmpty ? null : error);

    return SectionCard(
      label: label,
      icon: HeadingIcons.amount,
      gap: 9,
      padding: wide
          ? const EdgeInsets.symmetric(horizontal: 16, vertical: 15)
          : const EdgeInsets.fromLTRB(14, 15, 14, 14),
      borderColor: wrong == null ? null : BrandColors.error,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 44),
            child: Row(
              children: [
                Expanded(
                  child: _AmountField(
                    amount: amount,
                    name: _fieldName(context, fiatEntry ? quote.currency.code : amount.coinSymbol),
                    prefix: fiatEntry ? quote.currency.symbol : '',
                    hint: userNumber(
                      fiatEntry
                          ? (fiatDecimals == 0 ? '0' : '0.${'0' * fiatDecimals}')
                          : '0.000000',
                    ),
                    decimals: fiatEntry ? fiatDecimals : amount.coinDecimals,
                  ),
                ),
                const SizedBox(width: 10),
                if (quote != null)
                  _unitChip(fiatEntry ? quote.currency.code : amount.coinSymbol)
                else
                  Text(amount.coinSymbol, style: _unitStyle),
                const SizedBox(width: 10),
                Tappable(
                  behavior: HitTestBehavior.opaque,
                  onTap: onMax,
                  semanticLabel: _spokenMax,
                  excludeSemantics: true,
                  focusRadius: _corners,
                  child: _chip(
                    color: BrandColors.surfaceAccent,
                    child: Text(
                      maxLabel,
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w700,
                        color: BrandColors.primaryDeep,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (value != null) ...[
            const SizedBox(height: 9),
            // Tapping the other unit swaps to it, like the chip.
            Tappable(
              behavior: HitTestBehavior.opaque,
              onTap: amount.swap,
              semanticLabel: switchUnitLabel,
              child: SizedBox(
                width: double.infinity,
                // Kept while empty, so nothing moves as the amount is typed.
                height: MediaQuery.textScalerOf(context).scale(17),
                child: value.isEmpty
                    ? null
                    : FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Text(value, maxLines: 1, style: _lineStyle),
                      ),
              ),
            ),
          ],
          if (availableText != null) ...[SizedBox(height: value == null ? 9 : 5), _availableLine()],
          if (wrong != null) ...[const SizedBox(height: 9), _ErrorLine(wrong)],
        ],
      ),
    );
  }

  static TextStyle get _lineStyle =>
      TextStyle(fontFamily: BrandFonts.mono, fontSize: 12, color: BrandColors.inkMuted);

  /// [maxLabel] as a word: shown in capitals, which a screen reader can spell
  /// out letter by letter.
  String get _spokenMax =>
      maxLabel.isEmpty ? maxLabel : maxLabel[0] + maxLabel.substring(1).toLowerCase();

  /// The amount field's name, with the unit being typed: "Amount, XMR".
  String? _fieldName(BuildContext context, String unit) {
    final name = uiStringsOf(context)?.amount;
    return name == null ? null : '$name, $unit';
  }

  TextStyle get _unitStyle => TextStyle(
    fontFamily: BrandFonts.mono,
    fontSize: 13,
    fontWeight: FontWeight.w700,
    color: BrandColors.inkMuted,
  );

  /// The two buttons beside the field, 44 high like every small button.
  Widget _chip({required Color color, required Widget child, bool bordered = false}) => Container(
    constraints: const BoxConstraints(minHeight: 44),
    padding: const EdgeInsets.symmetric(horizontal: 11),
    decoration: BoxDecoration(
      color: color,
      borderRadius: _corners,
      border: bordered ? Border.all(color: BrandColors.border) : null,
    ),
    child: Center(widthFactor: 1, heightFactor: 1, child: child),
  );

  /// The unit being typed, tappable to swap to the other one.
  Widget _unitChip(String label) {
    // Named for what it does, then the unit it shows.
    return Tappable(
      behavior: HitTestBehavior.opaque,
      onTap: amount.swap,
      semanticLabel: switchUnitLabel,
      focusRadius: _corners,
      child: _chip(
        color: BrandColors.surfaceSunken,
        bordered: true,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(label, style: _unitStyle),
            const SizedBox(width: 4),
            Icon(Icons.swap_vert, size: 15, color: BrandColors.inkMuted),
          ],
        ),
      ),
    );
  }

  /// The amount in the unit not being typed, and the price it was worked out
  /// at: `≈ $150.00 at $300.00/XMR` for a coin amount, `0.5 XMR at $300.00/XMR`
  /// for a fiat one, which stands for an exact amount of coins. Empty while the
  /// field holds a number it refuses; null without a rate, when there is
  /// nothing to convert to.
  String? _valueLine(BuildContext context) {
    final quote = amount.quote;
    if (quote == null) return null;
    if (amount.refused) return '';
    final String value;
    if (amount.unit == AmountUnit.fiat) {
      value = formatExactAmount(amount.baseUnits, amount.coinDecimals, symbol: amount.coinSymbol);
    } else {
      final minor = amount.fiatMinorUnits ?? BigInt.zero;
      value =
          '≈ ${formatFiat(minor.toDouble() / math.pow(10, quote.currency.decimals), quote.currency)}';
    }
    final price = formatFiat(quote.rate, quote.currency);
    return uiStringsOf(context)?.sendValueAtRate(value, price, amount.coinSymbol) ??
        '$value at $price/${amount.coinSymbol}';
  }

  Widget _availableLine() {
    final line = Row(
      children: [
        // A coin glyph beside the amount: decoration.
        if (availableLeading != null) ...[
          ExcludeSemantics(child: availableLeading!),
          const SizedBox(width: 6),
        ],
        Flexible(
          child: Text(availableText!, overflow: TextOverflow.ellipsis, style: _lineStyle),
        ),
      ],
    );
    if (onAvailableTap == null) return line;
    // A button that sends the whole balance (MAX), read with the balance.
    return Tappable(
      behavior: HitTestBehavior.opaque,
      onTap: onAvailableTap,
      semanticLabel: _spokenMax,
      child: line,
    );
  }
}

/// "Priority": low, normal or high, with the network fee that goes with it.
class SendPriorityCard extends StatelessWidget {
  final SendLabels labels;
  final int selected;
  final ValueChanged<int> onSelect;

  /// The rendered fee (spinner / dash / `~amount · fiat`).
  final Widget feeValue;

  /// The desktop form's.
  final bool wide;

  const SendPriorityCard({
    super.key,
    required this.labels,
    required this.selected,
    required this.onSelect,
    required this.feeValue,
    this.wide = false,
  });

  @override
  Widget build(BuildContext context) {
    return SectionCard(
      label: labels.priorityHeading,
      icon: HeadingIcons.priority,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          BrandSegmented(
            labels: labels.priorityLabels,
            selectedIndex: selected,
            onSelect: onSelect,
          ),
          Padding(
            padding: wide ? const EdgeInsets.only(top: 12) : const EdgeInsets.fromLTRB(4, 11, 4, 0),
            // The fee read with its label.
            child: MergeSemantics(
              child: Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 12,
                runSpacing: 3,
                children: [
                  Text(
                    labels.networkFee,
                    style: TextStyle(fontSize: wide ? 12.5 : 12, color: BrandColors.inkMuted),
                  ),
                  feeValue,
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// The amount input, sized to fit. The font shrinks until the whole amount and
/// its fiat prefix fit the width, so every digit stays visible and the field
/// never scrolls.
class _AmountField extends StatelessWidget {
  const _AmountField({
    required this.amount,
    required this.name,
    required this.prefix,
    required this.hint,
    required this.decimals,
  });

  final AmountEntryController amount;

  /// What a screen reader calls the field, unit included; the prefix symbol
  /// and the placeholder do not name it.
  final String? name;

  /// The fiat symbol while typing fiat; empty for the coin.
  final String prefix;
  final String hint;

  /// Fraction digits the field accepts: the coin's, or the currency's.
  final int decimals;

  static const _baseSize = 26.0;
  static const _minSize = 8.0;

  /// Room for the caret after the last digit.
  static const _caretAllowance = 4.0;

  /// Letter spacing is pinned so a theme's (Material 3's own is 0.5) can't widen the drawn text past what [_fittedSize] measured.
  static TextStyle _style(double size, Color color) => TextStyle(
    fontFamily: BrandFonts.mono,
    fontSize: size,
    fontWeight: FontWeight.w700,
    height: 1,
    letterSpacing: 0,
    color: color,
  );

  @override
  Widget build(BuildContext context) {
    final scaler = MediaQuery.textScalerOf(context);
    return SizedBox(
      // Fixed at the full size so the card doesn't shrink as digits are added.
      height: scaler.scale(_baseSize),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final shown = amount.field.text.isEmpty ? hint : amount.field.text;
          final size = _fittedSize(context, '$prefix$shown', constraints.maxWidth);
          final style = _style(size, BrandColors.ink);
          return Row(
            children: [
              if (prefix.isNotEmpty) ExcludeSemantics(child: Text(prefix, style: style)),
              Expanded(
                child: Semantics(
                  label: name,
                  child: TextField(
                    controller: amount.field,
                    keyboardType: TextInputType.numberWithOptions(decimal: decimals > 0),
                    textInputAction: TextInputAction.done,
                    inputFormatters: [AmountTextFormatter(decimals: decimals)],
                    style: style,
                    decoration: InputDecoration(
                      isCollapsed: true,
                      border: InputBorder.none,
                      hintText: hint,
                      hintStyle: _style(size, BrandColors.inkFaint),
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  double _fittedSize(BuildContext context, String text, double maxWidth) {
    final scaler = MediaQuery.textScalerOf(context);
    final direction = Directionality.of(context);
    double widthAt(double size) {
      final painter = TextPainter(
        text: TextSpan(text: text, style: _style(size, BrandColors.ink)),
        textDirection: direction,
        textScaler: scaler,
        maxLines: 1,
      )..layout();
      final width = painter.width;
      painter.dispose();
      return width + _caretAllowance;
    }

    // Width is close to linear in font size, so one proportional step nearly
    // always lands; the extra passes absorb non-linear system text scaling.
    var size = _baseSize;
    for (var pass = 0; pass < 3 && size > _minSize; pass++) {
      final width = widthAt(size);
      if (width <= maxWidth) break;
      size = math.max(_minSize, (size * maxWidth / width).floorToDouble());
    }
    return size;
  }
}
