import 'package:flutter/foundation.dart';

import '../logging.dart';
import '../storage/preferences.dart';

/// The mark before the decimals of a number.
enum DecimalSeparator {
  point('.'),
  comma(',');

  const DecimalSeparator(this.mark);

  final String mark;
}

/// The mark between groups of three digits, before the decimals.
enum DigitSeparator {
  comma(','),
  point('.'),

  /// A thin space, and a word joiner: a line may break at the space alone. (The
  /// one that joins by itself, U+202F, is half of each font's own space: too
  /// narrow in Ubuntu, and more than a thin space in Ubuntu Mono.)
  space('\u2009\u2060'),
  apostrophe("'"),

  /// `1000000.345`.
  none('');

  const DigitSeparator(this.mark);

  final String mark;
}

/// How the user wants numbers written ("Decimal Separators" in settings).
///
/// [decimal] is in every amount the app shows, and the only one it takes in an
/// amount typed. [digit] is only for showing: an amount typed has none.
///
/// Only for people. What the app keeps, sends, exports, or hands to a wallet
/// library always has a point, and no groups.
///
/// [current] is held for the whole isolate, as the formatters read it wherever
/// they are called. The app loads it before its first screen; a background
/// isolate, before it writes a notification.
///
/// Until the user picks, it is the default for their language and currency
/// ([defaultNumberSeparators]). [settle] keeps that one for good, so that
/// changing either later changes no amount: an app that starts to refuse the
/// decimal separator someone types, because of a price setting, would be a trap.
@immutable
class NumberSeparators {
  /// The same mark for both would make `1.234.56`: [digit] then gives way.
  const NumberSeparators({
    this.decimal = DecimalSeparator.point,
    DigitSeparator digit = DigitSeparator.comma,
  }) : digit = digit == DigitSeparator.comma && decimal == DecimalSeparator.comma
           ? DigitSeparator.point
           : digit == DigitSeparator.point && decimal == DecimalSeparator.point
           ? DigitSeparator.comma
           : digit;

  final DecimalSeparator decimal;
  final DigitSeparator digit;

  /// What [digit] can be: any but the mark [decimal] is.
  List<DigitSeparator> get digitChoices => [
    for (final choice in DigitSeparator.values)
      if (choice.mark != decimal.mark) choice,
  ];

  NumberSeparators copyWith({DecimalSeparator? decimal, DigitSeparator? digit}) =>
      NumberSeparators(decimal: decimal ?? this.decimal, digit: digit ?? this.digit);

  /// `1,234.56`.
  static const initial = NumberSeparators();

  static final _current = ValueNotifier<NumberSeparators>(initial);

  static NumberSeparators get current => _current.value;

  /// Tells of another choice. What is on the screen has to be built again.
  static ValueListenable<NumberSeparators> get changes => _current;

  /// Reads what is stored, and the default for what is not. Stores nothing.
  static Future<void> load() async => await _load();

  /// [load]; then keeps the default as if the user had picked it, if they have
  /// picked nothing. For the app, once there is a wallet: before that, the
  /// language and the currency are still being chosen.
  static Future<void> settle() async {
    if (await _load() case false) await choose(current);
  }

  /// Whether both were stored; null when they could not be read, and [current]
  /// is as it was.
  static Future<bool?> _load() async {
    try {
      Future<String?> read(String key) => SharedPreferencesService.get<String>(key);
      final decimal = DecimalSeparator.values
          .asNameMap()[await read(SettingsKeys.decimalSeparator)];
      final digit = DigitSeparator.values.asNameMap()[await read(SettingsKeys.digitSeparator)];
      final standard = defaultNumberSeparators(
        // The app's language, as `LanguageModel` has it: the device's until one
        // is picked.
        language:
            await read(SettingsKeys.language) ?? PlatformDispatcher.instance.locale.languageCode,
        currency: await read(SettingsKeys.fiatCurrency) ?? 'USD',
      );
      _current.value = NumberSeparators(
        decimal: decimal ?? standard.decimal,
        digit: digit ?? standard.digit,
      );
      return decimal != null && digit != null;
    } catch (e) {
      log(LogLevel.warn, 'Could not read the number separators: ${e.runtimeType}');
      return null;
    }
  }

  static Future<void> choose(NumberSeparators separators) async {
    _current.value = separators;
    await SharedPreferencesService.set<String>(
      SettingsKeys.decimalSeparator,
      separators.decimal.name,
    );
    await SharedPreferencesService.set<String>(SettingsKeys.digitSeparator, separators.digit.name);
  }

  @visibleForTesting
  static void setForTesting([NumberSeparators separators = initial]) => _current.value = separators;

  @override
  bool operator ==(Object other) =>
      other is NumberSeparators && other.decimal == decimal && other.digit == digit;

  @override
  int get hashCode => Object.hash(decimal, digit);
}

/// The separators a user starts with, by the app's [language] and fiat
/// [currency], from [numberSeparatorDefaults]. A language the app is not
/// translated to is English, which the app is then in: a device's, until the
/// user picks one on the welcome screen. A currency not listed is USD.
NumberSeparators defaultNumberSeparators({required String language, required String currency}) {
  final row = numberSeparatorDefaults[language] ?? numberSeparatorDefaults['en']!;
  return row[currency] ?? row['USD']!;
}

/// Which separators each language and currency starts with. The language says how
/// someone writes numbers, and the currency where they are.
///
/// |            | USD, CAD, AUD, GBP, JPY | EUR        | CHF        |
/// |------------|-------------------------|------------|------------|
/// | English    | `1,234.56`              | `1,234.56` | `1'234.56` |
/// | Portuguese | `1.234,56`              | `1 234,56` | `1 234,56` |
///
/// - **English** is as in each of those countries, Ireland for the euro.
/// - **Portuguese** is as in Brazil, whose currency is not among them; with the
///   euro, as in Portugal, and with the franc, as Portuguese is in Switzerland.
///
/// A language added to the app needs a row, and a currency a column: a test in
/// wallet_ui says so.
const numberSeparatorDefaults = {
  'en': {
    'USD': _commaPoint,
    'EUR': _commaPoint,
    'CAD': _commaPoint,
    'AUD': _commaPoint,
    'GBP': _commaPoint,
    'CHF': _apostrophePoint,
    'JPY': _commaPoint,
  },
  'pt': {
    'USD': _pointComma,
    'EUR': _spaceComma,
    'CAD': _pointComma,
    'AUD': _pointComma,
    'GBP': _pointComma,
    'CHF': _spaceComma,
    'JPY': _pointComma,
  },
};

/// `1,234.56`.
const _commaPoint = NumberSeparators();

/// `1.234,56`.
const _pointComma = NumberSeparators(decimal: DecimalSeparator.comma, digit: DigitSeparator.point);

/// `1 234,56`.
const _spaceComma = NumberSeparators(decimal: DecimalSeparator.comma, digit: DigitSeparator.space);

/// `1'234.56`.
const _apostrophePoint = NumberSeparators(digit: DigitSeparator.apostrophe);
