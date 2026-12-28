import 'package:flutter/material.dart';
import 'package:wallet_fiat/wallet_fiat.dart' show FiatCurrency, FiatRateModel, TrimDecimals;
import 'package:wallet_infra/wallet_infra.dart'
    show DecimalSeparator, DigitSeparator, NumberSeparators;

import '../l10n/wallet_ui_localizations.dart';
import '../wallet/format.dart';
import 'brand.dart';
import 'click_cursor.dart';
import 'brand_button.dart';
import 'brand_segmented.dart';
import 'mode_select_card.dart';
import 'radio_dot.dart';
import 'section_header.dart';
import 'sheet.dart';

/// Chrome strings for the theme and language picker sheets: the title, the
/// intro under it, and the Save and Cancel buttons.
class SettingsPickerLabels {
  final String title;
  final String subtitle;
  final String save;
  final String cancel;

  const SettingsPickerLabels({
    required this.title,
    required this.subtitle,
    required this.save,
    required this.cancel,
  });
}

/// Colours for a theme option's 38×38 preview tile. Per-app, since each app's
/// light/dark grounds differ (and a swatch must show its own theme regardless of
/// the theme currently in effect).
class ThemeSwatchSpec {
  final Color? ground;
  final Gradient? gradient;
  final Color barColor;
  final Color accentColor;

  const ThemeSwatchSpec({
    this.ground,
    this.gradient,
    required this.barColor,
    required this.accentColor,
  });
}

/// One selectable theme (value + label + description + preview swatch).
class ThemePickerOption {
  final String value;
  final String label;
  final String description;
  final ThemeSwatchSpec swatch;

  const ThemePickerOption({
    required this.value,
    required this.label,
    required this.description,
    required this.swatch,
  });
}

/// One selectable language (locale code + native and English display names).
class LanguagePickerOption {
  final String code;
  final String native;
  final String english;

  const LanguagePickerOption({required this.code, required this.native, required this.english});
}

/// Theme picker sheet — Light / Dark / System as [ModeSelectCard]s with a mini
/// preview swatch. A tap moves the check; Save applies the checked theme
/// through [onSelect] once the sheet has closed, and Cancel leaves it as it was.
Future<void> showThemePickerSheet(
  BuildContext context, {
  required SettingsPickerLabels labels,
  required List<ThemePickerOption> options,
  required String selected,
  required ValueChanged<String> onSelect,
  Color? iconBg,
  Color? iconColor,
}) async {
  final picked = await showBrandSheet<String>(
    context: context,
    isScrollControlled: true,
    builder: (_) => _ThemePickerSheet(
      labels: labels,
      options: options,
      selected: selected,
      iconBg: iconBg,
      iconColor: iconColor,
    ),
  );
  if (picked != null && picked != selected) onSelect(picked);
}

/// Language picker sheet — the supported locales as native + English name rows
/// with a [RadioDot]. A tap moves the check; Save applies the checked language
/// through [onSelect] once the sheet has closed, and Cancel leaves it as it was.
///
/// The option names are deliberately not localized: each locale is listed in
/// its own language, plus English.
Future<void> showLanguagePickerSheet(
  BuildContext context, {
  required SettingsPickerLabels labels,
  required List<LanguagePickerOption> options,
  required String selected,
  required ValueChanged<String> onSelect,
  Color? iconBg,
  Color? iconColor,
}) async {
  final picked = await showBrandSheet<String>(
    context: context,
    isScrollControlled: true,
    builder: (_) => _LanguagePickerSheet(
      labels: labels,
      options: options,
      selected: selected,
      iconBg: iconBg,
      iconColor: iconColor,
    ),
  );
  if (picked != null && picked != selected) onSelect(picked);
}

/// A coin the Trim Decimals sheet previews.
typedef TrimPreviewCoin = ({String coinSymbol, int baseUnitDecimals});

/// The Trim Decimals row's value: "Off", or "Below $0.01" in [currency].
String trimDecimalsValue(
  WalletUiLocalizations strings,
  TrimDecimals level,
  FiatCurrency currency,
) => level == TrimDecimals.off
    ? strings.trimDecimalsOff
    : strings.trimDecimalsBelow(formatFiat(level.thresholdIn(currency), currency));

/// Trim Decimals picker: Off and the three levels as [ModeSelectCard]s, each
/// showing a sample amount of the first of [coins] at that level. With several
/// coins, a preview lists each at the checked level. A tap moves the check;
/// Save applies it through [FiatRateModel.setTrimDecimals], and Cancel leaves
/// the level as it was.
///
/// [coins] are the priced coins the wallet holds. Only offered while fiat is
/// on: the setting needs a price.
Future<void> showTrimDecimalsSheet(
  BuildContext context, {
  required FiatRateModel fiatRate,
  required WalletUiLocalizations strings,
  required List<TrimPreviewCoin> coins,
  Color? iconBg,
  Color? iconColor,
}) async {
  final picked = await showBrandSheet<TrimDecimals>(
    context: context,
    isScrollControlled: true,
    builder: (_) => _TrimDecimalsSheet(
      fiatRate: fiatRate,
      strings: strings,
      coins: coins,
      iconBg: iconBg,
      iconColor: iconColor,
    ),
  );
  if (picked != null && picked != fiatRate.trimDecimals) {
    await fiatRate.setTrimDecimals(picked);
  }
}

class _TrimDecimalsSheet extends StatefulWidget {
  final FiatRateModel fiatRate;
  final WalletUiLocalizations strings;
  final List<TrimPreviewCoin> coins;
  final Color? iconBg;
  final Color? iconColor;

  const _TrimDecimalsSheet({
    required this.fiatRate,
    required this.strings,
    required this.coins,
    this.iconBg,
    this.iconColor,
  });

  @override
  State<_TrimDecimalsSheet> createState() => _TrimDecimalsSheetState();
}

class _TrimDecimalsSheetState extends State<_TrimDecimalsSheet> {
  /// 1.234567891234567891234, with 21 decimals: the amount every preview
  /// shows, cut to each coin's base unit.
  static final _sample = BigInt.parse('1234567891234567891234');
  static const _sampleDecimals = 21;

  late TrimDecimals _selected = widget.fiatRate.trimDecimals;

  @override
  void initState() {
    super.initState();
    // Follows prices arriving while the sheet is open.
    widget.fiatRate.addListener(_changed);
  }

  @override
  void dispose() {
    widget.fiatRate.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  int? _digits(TrimPreviewCoin coin, TrimDecimals level) => widget.fiatRate.trimDigitsFor(
    coin.coinSymbol,
    baseUnitDecimals: coin.baseUnitDecimals,
    level: level,
  );

  String _sampleOf(TrimPreviewCoin coin, int? digits) {
    final decimals = coin.baseUnitDecimals.clamp(0, _sampleDecimals);
    final units = _sample ~/ BigInt.from(10).pow(_sampleDecimals - decimals);
    return formatTrimmedAmount(units, decimals, digits, symbol: coin.coinSymbol);
  }

  String _description(TrimDecimals level) {
    final s = widget.strings;
    if (level == TrimDecimals.off) return s.trimDecimalsEveryDigit;
    if (widget.coins.isEmpty) return '';
    final first = widget.coins.first;
    final digits = _digits(first, level);
    return digits == null ? s.trimDecimalsWaiting : _sampleOf(first, digits);
  }

  String? _note() {
    final s = widget.strings;
    if (widget.coins.isEmpty) return null;
    if (widget.coins.any((c) => widget.fiatRate.quoteFor(c.coinSymbol) == null)) {
      return s.trimDecimalsLoadingNote;
    }
    return widget.coins.length > 1 ? s.trimDecimalsEachCoinNote : null;
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.strings;
    final fiatRate = widget.fiatRate;
    final selected = _selected;
    final note = _note();
    return _PickerSheet(
      icon: Icons.tune_rounded,
      labels: SettingsPickerLabels(
        title: s.trimDecimalsLabel,
        subtitle: s.trimDecimalsSheetSubtitle,
        save: s.save,
        cancel: s.cancel,
      ),
      onSave: () => Navigator.of(context).pop(selected),
      iconBg: widget.iconBg,
      iconColor: widget.iconColor,
      children: [
        for (final level in TrimDecimals.values) ...[
          ModeSelectCard(
            title: trimDecimalsValue(s, level, fiatRate.fiatCurrency),
            description: _description(level),
            selected: selected == level,
            onTap: () => setState(() => _selected = level),
          ),
          const SizedBox(height: 10),
        ],
        if (widget.coins.length > 1) ...[
          const SizedBox(height: 8),
          Semantics(container: true, child: SectionHeader(label: s.trimDecimalsPreviewSection)),
          for (final coin in widget.coins)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Text(
                _sampleOf(coin, _digits(coin, selected)),
                style: BrandText.mono.copyWith(fontSize: 13.5),
              ),
            ),
        ],
        if (note != null) ...[const SizedBox(height: 10), Text(note, style: BrandText.caption)],
      ],
    );
  }
}

/// The Decimal Separators row's value: a number written with them.
String numberSeparatorsValue(NumberSeparators separators) => userNumber('1234.56', separators);

/// Decimal Separators picker: the decimal separator and the digit separator,
/// each a [BrandSegmented], under a sample with both. The digit separators
/// offered are those the decimal one leaves; one that is taken for the decimals
/// changes places with it. Save applies both, and Cancel leaves them as they
/// were.
Future<void> showNumberSeparatorsSheet(
  BuildContext context, {
  required WalletUiLocalizations strings,
  required FiatCurrency currency,
  Color? iconBg,
  Color? iconColor,
}) async {
  final picked = await showBrandSheet<NumberSeparators>(
    context: context,
    isScrollControlled: true,
    builder: (_) => _NumberSeparatorsSheet(
      strings: strings,
      currency: currency,
      iconBg: iconBg,
      iconColor: iconColor,
    ),
  );
  if (picked != null && picked != NumberSeparators.current) {
    await NumberSeparators.choose(picked);
  }
}

class _NumberSeparatorsSheet extends StatefulWidget {
  final WalletUiLocalizations strings;
  final FiatCurrency currency;
  final Color? iconBg;
  final Color? iconColor;

  const _NumberSeparatorsSheet({
    required this.strings,
    required this.currency,
    this.iconBg,
    this.iconColor,
  });

  @override
  State<_NumberSeparatorsSheet> createState() => _NumberSeparatorsSheetState();
}

class _NumberSeparatorsSheetState extends State<_NumberSeparatorsSheet> {
  NumberSeparators _selected = NumberSeparators.current;

  String _digitName(DigitSeparator separator) {
    final s = widget.strings;
    return switch (separator) {
      DigitSeparator.comma => s.separatorComma,
      DigitSeparator.point => s.separatorPoint,
      DigitSeparator.space => s.separatorSpace,
      DigitSeparator.apostrophe => s.separatorApostrophe,
      DigitSeparator.none => s.separatorNone,
    };
  }

  /// A row of choices under its name.
  List<Widget> _choice(
    String label,
    List<String> names,
    int selected,
    ValueChanged<int> onSelect,
  ) => [
    const SizedBox(height: 18),
    Semantics(container: true, child: SectionHeader(label: label)),
    BrandSegmented(labels: names, selectedIndex: selected, onSelect: onSelect, byLabel: true),
  ];

  @override
  Widget build(BuildContext context) {
    final s = widget.strings;
    final digits = _selected.digitChoices;
    return _PickerSheet(
      icon: Icons.numbers_rounded,
      labels: SettingsPickerLabels(
        title: s.numberSeparatorsLabel,
        subtitle: s.numberSeparatorsSheetSubtitle,
        save: s.save,
        cancel: s.cancel,
      ),
      onSave: () => Navigator.of(context).pop(_selected),
      iconBg: widget.iconBg,
      iconColor: widget.iconColor,
      children: [
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 18),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: BrandColors.surfaceSunken,
            borderRadius: BorderRadius.circular(14),
          ),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              '${widget.currency.symbol}${userNumber('1234567.89', _selected)}',
              style: BrandText.mono.copyWith(fontSize: 24, fontWeight: FontWeight.w700),
            ),
          ),
        ),
        ..._choice(
          s.decimalSeparatorLabel,
          [
            for (final separator in DecimalSeparator.values)
              separator == DecimalSeparator.point ? s.separatorPoint : s.separatorComma,
          ],
          _selected.decimal.index,
          (i) =>
              setState(() => _selected = _selected.copyWith(decimal: DecimalSeparator.values[i])),
        ),
        ..._choice(
          s.digitSeparatorLabel,
          [for (final separator in digits) _digitName(separator)],
          digits.indexOf(_selected.digit),
          (i) => setState(() => _selected = _selected.copyWith(digit: digits[i])),
        ),
      ],
    );
  }
}

class _ThemePickerSheet extends StatefulWidget {
  final SettingsPickerLabels labels;
  final List<ThemePickerOption> options;
  final String selected;
  final Color? iconBg;
  final Color? iconColor;

  const _ThemePickerSheet({
    required this.labels,
    required this.options,
    required this.selected,
    this.iconBg,
    this.iconColor,
  });

  @override
  State<_ThemePickerSheet> createState() => _ThemePickerSheetState();
}

class _ThemePickerSheetState extends State<_ThemePickerSheet> {
  late String _selected = widget.selected;

  @override
  Widget build(BuildContext context) {
    return _PickerSheet(
      icon: Icons.wb_sunny_outlined,
      labels: widget.labels,
      onSave: () => Navigator.of(context).pop(_selected),
      iconBg: widget.iconBg,
      iconColor: widget.iconColor,
      children: [
        for (final option in widget.options) ...[
          ModeSelectCard(
            title: option.label,
            description: option.description,
            selected: _selected == option.value,
            leading: _ThemeSwatch(spec: option.swatch),
            onTap: () => setState(() => _selected = option.value),
          ),
          const SizedBox(height: 10),
        ],
      ],
    );
  }
}

/// The 38×38 rounded preview tile — ground colour + two bars hinting at text.
class _ThemeSwatch extends StatelessWidget {
  final ThemeSwatchSpec spec;

  const _ThemeSwatch({required this.spec});

  static const _r = BorderRadius.all(Radius.circular(2));

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 38,
      height: 38,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(
        color: spec.ground,
        gradient: spec.gradient,
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: BrandColors.borderStrong),
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            height: 4,
            decoration: BoxDecoration(color: spec.barColor, borderRadius: _r),
          ),
          const SizedBox(height: 4),
          FractionallySizedBox(
            widthFactor: 0.6,
            child: Container(
              height: 4,
              decoration: BoxDecoration(color: spec.accentColor, borderRadius: _r),
            ),
          ),
        ],
      ),
    );
  }
}

class _LanguagePickerSheet extends StatefulWidget {
  final SettingsPickerLabels labels;
  final List<LanguagePickerOption> options;
  final String selected;
  final Color? iconBg;
  final Color? iconColor;

  const _LanguagePickerSheet({
    required this.labels,
    required this.options,
    required this.selected,
    this.iconBg,
    this.iconColor,
  });

  @override
  State<_LanguagePickerSheet> createState() => _LanguagePickerSheetState();
}

class _LanguagePickerSheetState extends State<_LanguagePickerSheet> {
  late String _selected = widget.selected;

  @override
  Widget build(BuildContext context) {
    return _PickerSheet(
      icon: Icons.language,
      labels: widget.labels,
      onSave: () => Navigator.of(context).pop(_selected),
      iconBg: widget.iconBg,
      iconColor: widget.iconColor,
      children: [
        for (final option in widget.options)
          _LanguageRow(
            native: option.native,
            english: option.english,
            selected: _selected == option.code,
            onTap: () => setState(() => _selected = option.code),
          ),
      ],
    );
  }
}

class _LanguageRow extends StatelessWidget {
  final String native;
  final String english;
  final bool selected;
  final VoidCallback onTap;

  const _LanguageRow({
    required this.native,
    required this.english,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Tappable(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      checked: selected,
      inMutuallyExclusiveGroup: true,
      focusRadius: BrandRadii.rTile,
      child: Container(
        decoration: BoxDecoration(
          border: Border(bottom: BorderSide(color: BrandColors.surfaceTinted)),
        ),
        padding: const EdgeInsets.symmetric(vertical: 13, horizontal: 4),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    native,
                    style: TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w500,
                      height: 1.3,
                      color: BrandColors.ink,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(english, style: BrandText.caption.copyWith(fontSize: 12.5)),
                ],
              ),
            ),
            const SizedBox(width: 13),
            RadioDot(selected: selected),
          ],
        ),
      ),
    );
  }
}

/// Shared chrome for the theme, language and Trim Decimals sheets: handle,
/// icon tile + title + subtitle, a scrollable body, and Save and Cancel, like
/// every other settings sheet. [onSave] closes the sheet with the choice;
/// Cancel closes it with nothing.
class _PickerSheet extends StatelessWidget {
  final IconData icon;
  final SettingsPickerLabels labels;
  final VoidCallback onSave;
  final List<Widget> children;
  final Color? iconBg;
  final Color? iconColor;

  const _PickerSheet({
    required this.icon,
    required this.labels,
    required this.onSave,
    required this.children,
    this.iconBg,
    this.iconColor,
  });

  @override
  Widget build(BuildContext context) {
    // Desktop modal: the card owns the edge padding.
    final hpad = isDesktopModal ? 0.0 : 22.0;
    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.of(context).size.height * 0.82),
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
                          icon: icon,
                          bg: iconBg ?? BrandColors.surfaceAccent,
                          color: iconColor ?? BrandColors.primary,
                        ),
                        const SizedBox(width: 11),
                        // The sheet's heading, and the name screen readers
                        // give it.
                        Expanded(
                          child: Semantics(
                            container: true,
                            header: true,
                            namesRoute: true,
                            child: Text(labels.title, style: BrandText.sheetTitle),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 7),
                    Text(
                      labels.subtitle,
                      style: BrandText.bodyMuted.copyWith(fontSize: 13, height: 1.5),
                    ),
                  ],
                ),
              ),
              Flexible(
                child: SingleChildScrollView(
                  padding: EdgeInsets.symmetric(horizontal: hpad),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: children),
                ),
              ),
              Padding(
                padding: EdgeInsets.fromLTRB(hpad, 18, hpad, 8),
                child: SheetActions(
                  primary: BrandButton(label: labels.save, onPressed: onSave),
                  secondary: BrandButton.ghost(
                    label: labels.cancel,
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
