import 'package:flutter/widgets.dart' show BuildContext, Localizations;
import 'package:intl/intl.dart';
import 'package:wallet_domain/wallet_domain.dart' show baseUnitsToDecimalString;
import 'package:wallet_fiat/wallet_fiat.dart' show FiatCurrency;
import 'package:wallet_infra/wallet_infra.dart' show NumberSeparators;

/// Display formatters for the shared wallet widgets and both apps. Fiat
/// formatting takes a [FiatCurrency], so the symbol and precision always come
/// from the shared currency table.
///
/// Every one of them writes numbers with the user's [NumberSeparators], coins and
/// fiat alike. Text that is not for people (an export, a link, the wallet
/// library) comes from `baseUnitsToDecimalString`, which always has a point and
/// no groups; and what an amount field is filled with, from `amountFieldText`,
/// as a field takes no groups.

final _fiatByDecimals = <int, NumberFormat>{};

/// [number], digits with a decimal point as code writes them, as the user reads
/// one: `1234567.891` is `1,234,567.891`. In [separators] rather than the user's,
/// for a sample.
String userNumber(String number, [NumberSeparators? separators]) {
  final marks = separators ?? NumberSeparators.current;
  final point = number.indexOf('.');
  final whole = (point < 0 ? number : number.substring(0, point)).replaceAllMapped(
    _groupEnd,
    (m) => '${m[0]}${marks.digit.mark}',
  );
  return point < 0 ? whole : '$whole${marks.decimal.mark}${number.substring(point + 1)}';
}

/// A digit with whole groups of three after it.
final _groupEnd = RegExp(r'\d(?=(\d{3})+$)');

/// Base units → display double at [decimals] magnitude. Lossy (`double`); for
/// fiat arithmetic and charts only. Coin amounts a user reads go through
/// [formatExactAmount] or [formatTrimmedAmount].
double displayAmount(BigInt units, int decimals) =>
    double.tryParse(baseUnitsToDecimalString(units, decimals)) ?? 0;

/// [units] written out to the last base unit, trailing zeros dropped (`0.25`,
/// `3.141592653589`), optionally suffixed with [symbol].
///
/// For every amount a user checks before or after money moves: the send
/// screen, the confirm sheet and transaction details. Straight from base units,
/// so nothing is ever rounded.
String formatExactAmount(BigInt units, int baseDecimals, {String? symbol}) {
  final text = userNumber(baseUnitsToDecimalString(units, baseDecimals));
  return symbol == null ? text : '$text $symbol';
}

/// [units] for the balance and activity screens: cut to [decimals] places,
/// never rounded, so it never reads higher than the real amount. Null
/// [decimals] (Trim Decimals off, or no price known) is every digit, as
/// [formatExactAmount] writes it.
///
/// A non-zero amount that would read as zero is written as the smallest step
/// shown instead: `<0.00001`. A negative amount gets a leading `-`; callers that
/// draw their own sign pass the magnitude. [decimals] comes from
/// `FiatRateModel.trimDigitsFor`.
String formatTrimmedAmount(BigInt units, int baseDecimals, int? decimals, {String? symbol}) {
  if (decimals == null || baseDecimals <= 0) {
    return formatExactAmount(units, baseDecimals, symbol: symbol);
  }
  final shownDecimals = decimals.clamp(0, baseDecimals);
  final magnitude = units.abs();
  final shown = magnitude ~/ BigInt.from(10).pow(baseDecimals - shownDecimals);
  final String body;
  if (shown == BigInt.zero && magnitude != BigInt.zero) {
    body = '<${shownDecimals == 0 ? '1' : '0.${'0' * (shownDecimals - 1)}1'}';
  } else if (shownDecimals == 0) {
    body = shown.toString();
  } else {
    final digits = shown.toString().padLeft(shownDecimals + 1, '0');
    final point = digits.length - shownDecimals;
    body = '${digits.substring(0, point)}.${digits.substring(point)}';
  }
  final text = userNumber(units.isNegative ? '-$body' : body);
  return symbol == null ? text : '$text $symbol';
}

/// Fiat amount in [currency], at its minor-unit precision:
/// `$1,234.56`, `¥53,412`.
String formatFiat(double amount, FiatCurrency currency) {
  final format = _fiatByDecimals.putIfAbsent(
    currency.decimals,
    () => NumberFormat(currency.decimals == 0 ? '0' : '0.${'0' * currency.decimals}'),
  );
  return '${currency.symbol}${userNumber(format.format(amount))}';
}

/// Middle-truncates a long string (hash / key): `abcdef…uvwxyz`.
String shortenMiddle(String s, {int head = 6, int tail = 6}) =>
    s.length <= head + tail + 1 ? s : '${s.substring(0, head)}…${s.substring(s.length - tail)}';

const _addressEnd = 8;

/// An address where there is no room for all of it: its first and last 8
/// characters, the same on every screen, so the user compares like with like.
/// The whole address is on Confirm Send, Receive and the key screens.
String shortAddress(String address) => shortenMiddle(address, head: _addressEnd, tail: _addressEnd);

/// [shortAddress] as a screen reader says it: [ends] (`a11yAddressEnds`,
/// "starting ..., ending ...") from its two ends. Null when the address is
/// shown whole.
String? shortAddressSpoken(String address, String Function(String start, String end) ends) =>
    address.length <= _addressEnd * 2 + 1
    ? null
    : ends(address.substring(0, _addressEnd), address.substring(address.length - _addressEnd));

// Dates and times, one style everywhere: "7 Dec 2026", "09:38" on a 24-hour
// clock, and "Dec 2026" for a month alone.
//
// Without a [locale] the month's name is English. Pass [dateLocaleOf].

/// The language the app shows, for a date's month; null (English) where its
/// month names are not loaded. Flutter's own localizations load them for the
/// language in use, and nothing else does.
String? dateLocaleOf(BuildContext context) {
  final tag = Localizations.localeOf(context).toLanguageTag();
  try {
    return DateFormat.localeExists(tag) ? tag : null;
  } catch (_) {
    // How intl says that no language is loaded at all.
    return null;
  }
}

/// `7 Dec 2026`.
String formatDate(DateTime at, {String? locale}) => DateFormat('d MMM yyyy', locale).format(at);

/// `09:38`.
String formatTime(DateTime at) => DateFormat('HH:mm').format(at);

/// `29 Sep`.
String formatDayMonth(DateTime at, {String? locale}) => DateFormat('d MMM', locale).format(at);

/// `Dec`.
String formatShortMonth(DateTime at, {String? locale}) => DateFormat('MMM', locale).format(at);

/// `Dec 2026`.
String formatMonth(DateTime at, {String? locale}) => DateFormat('MMM yyyy', locale).format(at);
