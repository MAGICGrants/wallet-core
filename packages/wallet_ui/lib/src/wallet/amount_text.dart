import 'package:flutter/services.dart';
import 'package:wallet_infra/wallet_infra.dart'
    show DecimalSeparator, DigitSeparator, NumberSeparators;

/// What an amount field takes: digits, and the user's [DecimalSeparator] with up
/// to [decimals] digits after it. Their digit separator is for reading: it is no
/// more taken than another.
///
/// A mark is never dropped from inside a number. `0,05` without its comma is
/// `005`, a hundred times as much, and `1.234,56` without either is no better.
/// So a number with the other separator, two of them, or any mark between
/// groups of digits stays in the field as it was typed or pasted, and is
/// refused ([amountTextRefused]): the field says why, and nothing can be sent.
class AmountTextFormatter extends TextInputFormatter {
  const AmountTextFormatter({required this.decimals});

  /// Digits after the separator: the coin's, or the currency's. With none, no
  /// separator is taken either.
  final int decimals;

  /// Longer than any amount with its groups; what is refused stays, but not a
  /// page of it.
  static const _maxRefused = 60;

  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue newValue) {
    var value = newValue;
    TextEditingValue cut(int start, int end) =>
        value.replaced(TextRange(start: start, end: end), '');

    // A currency sign, a unit, or a space around the number says nothing of
    // it. A minus does, and is not taken. While typing, a space or an
    // apostrophe at the end stays: the next digit makes it one between groups.
    final typed = newValue.text.length - oldValue.text.length <= 1;
    final after = (typed ? _unitAfter : _anythingAfter).firstMatch(value.text);
    if (after != null) value = cut(after.start, after.end);
    final before = RegExp(r'^[^\d.,-]+').firstMatch(value.text);
    if (before != null) value = cut(before.start, before.end);

    if (!_isAmount(value.text, decimals)) {
      return _numberLike.hasMatch(value.text) && value.text.length <= _maxRefused
          ? value
          : oldValue;
    }
    final mark = NumberSeparators.current.decimal.mark;
    // `.05` is `0.05`. The caret moves along, so a digit typed next goes after
    // the zero.
    if (value.text.startsWith(mark)) value = value.replaced(const TextRange.collapsed(0), '0');
    final point = value.text.indexOf(mark);
    if (point >= 0 && value.text.length > point + 1 + decimals) {
      value = cut(point + 1 + decimals, value.text.length);
    }
    return value;
  }
}

/// What people write between groups of digits, besides a point and a comma: with
/// the joiner that [DigitSeparator.space] has, for an amount the app showed.
const _groupMarks = "\\s'’_\u066b\u066c\u2060";

final _numberLike = RegExp('^[\\d.,$_groupMarks]+\$');
final _unitAfter = RegExp('[^\\d.,$_groupMarks]+\$');
final _anythingAfter = RegExp(r'[^\d.,]+$');

bool _isAmount(String text, int decimals) {
  final mark = RegExp.escape(NumberSeparators.current.decimal.mark);
  return RegExp(decimals > 0 ? '^\\d*($mark\\d*)?\$' : r'^\d*$').hasMatch(text);
}

/// Whether [text] is a number written in a way the field does not take: with
/// the other [DecimalSeparator], or with marks between groups of digits.
bool amountTextRefused(String text, {required int decimals}) {
  final trimmed = text.trim();
  return trimmed.isNotEmpty && !_isAmount(trimmed, decimals) && _numberLike.hasMatch(trimmed);
}

/// [text] with points for its commas, and commas for its points: a number typed
/// with one [DecimalSeparator], written with the other. One that was refused
/// still is.
String otherDecimalSeparator(String text) =>
    text.replaceAllMapped(RegExp('[.,]'), (m) => m[0] == '.' ? ',' : '.');

/// A number as code writes it, for the field; and the field's, for code.
String amountFieldText(String text) =>
    NumberSeparators.current.decimal == DecimalSeparator.point ? text : otherDecimalSeparator(text);
