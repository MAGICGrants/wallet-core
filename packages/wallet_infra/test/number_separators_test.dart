import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_infra/testing.dart';
import 'package:wallet_infra/wallet_infra.dart';

void main() {
  setUp(() => SharedPreferencesService.store = MemoryPreferenceStore());
  tearDown(() {
    NumberSeparators.setForTesting();
    SharedPreferencesService.resetForTesting();
  });

  const swiss = NumberSeparators(digit: DigitSeparator.apostrophe);

  test('a point, and a comma between groups, until the user picks', () async {
    await NumberSeparators.load();
    final now = NumberSeparators.current;
    expect((now.decimal, now.digit), (DecimalSeparator.point, DigitSeparator.comma));
  });

  test('a choice is told at once, and kept for the next launch', () async {
    var told = 0;
    void listener() => told++;
    NumberSeparators.changes.addListener(listener);
    addTearDown(() => NumberSeparators.changes.removeListener(listener));

    final saved = NumberSeparators.choose(swiss);
    expect((NumberSeparators.current, told), (swiss, 1));
    await saved;

    NumberSeparators.setForTesting();
    await NumberSeparators.load();
    expect(NumberSeparators.current, swiss);
  });

  test('stored values no version wrote are the default', () async {
    await SharedPreferencesService.set<String>(SettingsKeys.decimalSeparator, 'semicolon');
    await SharedPreferencesService.set<String>(SettingsKeys.digitSeparator, 'apostrophe');
    await NumberSeparators.load();
    expect(NumberSeparators.current, swiss);
  });

  test('the two are never the same mark', () async {
    for (final decimal in DecimalSeparator.values) {
      for (final digit in DigitSeparator.values) {
        final both = NumberSeparators(decimal: decimal, digit: digit);
        expect(both.decimal, decimal, reason: 'the decimal one stands');
        expect(both.digit.mark, isNot(decimal.mark));
        if (digit.mark != decimal.mark) expect(both.digit, digit);
      }
      expect(NumberSeparators(decimal: decimal).digitChoices, hasLength(4));
    }
    await SharedPreferencesService.set<String>(SettingsKeys.decimalSeparator, 'comma');
    await SharedPreferencesService.set<String>(SettingsKeys.digitSeparator, 'comma');
    await NumberSeparators.load();
    expect(NumberSeparators.current.digit, DigitSeparator.point);
  });

  test('the decimal one taking the mark between groups changes places with it', () {
    final comma = NumberSeparators.initial.copyWith(decimal: DecimalSeparator.comma);
    expect((comma.decimal, comma.digit), (DecimalSeparator.comma, DigitSeparator.point));
    expect(comma.copyWith(decimal: DecimalSeparator.point), NumberSeparators.initial);
    // One that is in no one's way stays.
    expect(swiss.copyWith(decimal: DecimalSeparator.comma).digit, DigitSeparator.apostrophe);
  });
}
