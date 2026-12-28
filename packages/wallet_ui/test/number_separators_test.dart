import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_fiat/wallet_fiat.dart';
import 'package:wallet_infra/testing.dart';
import 'package:wallet_infra/wallet_infra.dart';
import 'package:wallet_ui/wallet_ui.dart';

void main() {
  setUp(() => SharedPreferencesService.store = MemoryPreferenceStore());
  tearDown(() {
    NumberSeparators.setForTesting();
    SharedPreferencesService.resetForTesting();
  });

  final units = BigInt.parse('1234567890123456789'); // 1234567.890123456789

  test('every formatter writes them, coins and fiat alike', () {
    String all() => [
      formatExactAmount(units, 12, symbol: 'XMR'),
      formatTrimmedAmount(units, 12, 3, symbol: 'XMR'),
      formatTrimmedAmount(-units, 12, 0),
      formatTrimmedAmount(BigInt.one, 12, 5),
      formatFiat(1234567.891, FiatCurrency.usd),
      formatFiat(53412, FiatCurrency.jpy),
    ].join(' | ');
    for (final decimal in DecimalSeparator.values) {
      for (final digit in NumberSeparators(decimal: decimal).digitChoices) {
        NumberSeparators.setForTesting(NumberSeparators(decimal: decimal, digit: digit));
        final (d, g) = (decimal.mark, digit.mark);
        expect(
          all(),
          '1${g}234${g}567${d}890123456789 XMR | 1${g}234${g}567${d}890 XMR | -1${g}234${g}567 | '
          '<0${d}00001 | \$1${g}234${g}567${d}89 | ¥53${g}412',
          reason: '${decimal.name} ${digit.name}',
        );
      }
    }
  });

  test('only whole groups of three are marked, and never the decimals', () {
    for (final (number, expected) in [
      ('0', '0'),
      ('999', '999'),
      ('1000', '1,000'),
      ('-999.5', '-999.5'),
      ('-1000.5', '-1,000.5'),
      ('100000', '100,000'),
      ('1000000.345', '1,000,000.345'),
      ('0.000000123456', '0.000000123456'),
      ('1000.', '1,000.'),
    ]) {
      expect(userNumber(number), expected);
    }
    expect(
      userNumber('1000000.345', const NumberSeparators(digit: DigitSeparator.none)),
      '1000000.345',
    );
  });

  test('the space is a thin one, and a number with it stays on one line', () {
    NumberSeparators.setForTesting(const NumberSeparators(digit: DigitSeparator.space));
    final amount = formatExactAmount(units, 12);
    expect(amount.runes, contains(0x2009));

    TextPainter paint(String text) => TextPainter(
      text: TextSpan(text: text, style: const TextStyle(fontSize: 10)),
      textDirection: TextDirection.ltr,
    );
    final painter = paint('Sent $amount');
    addTearDown(painter.dispose);
    // Room for all but the last few digits.
    final short = paint('Sent ${amount.substring(0, amount.length - 4)}')..layout();
    addTearDown(short.dispose);
    painter.layout(maxWidth: short.width);
    expect(painter.getLineBoundary(const TextPosition(offset: 0)).end, 'Sent '.length);
  });

  test('an export keeps its point', () {
    NumberSeparators.setForTesting(const NumberSeparators(decimal: DecimalSeparator.comma));
    expect(decimalAmount(units, 12), '1234567.890123456789');
  });

  test('a large balance is split where its decimals start', () {
    for (final (decimal, whole) in [
      (DecimalSeparator.point, '\$1,234'),
      (DecimalSeparator.comma, '\$1.234'),
    ]) {
      NumberSeparators.setForTesting(NumberSeparators(decimal: decimal));
      final text = BalanceText.split(formatFiat(1234.56, FiatCurrency.usd));
      expect((text.whole, text.fraction, text.separator), (whole, '56', decimal.mark));
      // Without decimals, a group is not taken for one.
      expect(BalanceText.split(formatFiat(53412, FiatCurrency.jpy)).fraction, isEmpty);
    }
  });

  testWidgets('more choices than fit in equal parts share the width by their names', (
    tester,
  ) async {
    const labels = ['Comma', 'Space', 'Apostrophe', 'None'];
    for (final selected in [0, 2]) {
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: SizedBox(
              width: 360,
              child: BrandSegmented(
                labels: labels,
                selectedIndex: selected,
                onSelect: (_) {},
                byLabel: true,
              ),
            ),
          ),
        ),
      );
      for (final label in labels) {
        final text = tester.renderObject<RenderParagraph>(find.text(label));
        expect(text.size.height, 13, reason: '$label is on one line');
        // Drawn at its own size: nothing had to shrink.
        final drawn = tester.getRect(find.text(label));
        expect(drawn.width, moreOrLessEquals(text.size.width), reason: label);
      }
    }
  });

  testWidgets('picked on the card, they are kept, and screens already open follow', (tester) async {
    late BuildContext screen;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [WalletUiLocalizations.delegate],
        builder: (_, child) => NumberSeparatorsScope(child: child!),
        home: Builder(
          builder: (context) {
            screen = context;
            return const Scaffold(body: _Amount());
          },
        ),
      ),
    );
    expect(find.text('\$1,234.50'), findsOneWidget);

    Future<void> open() async {
      showNumberSeparatorsSheet(
        screen,
        strings: WalletUiLocalizations.of(screen),
        currency: FiatCurrency.usd,
      ).ignore();
      await tester.pumpAndSettle();
      expect(find.text('Decimal Separators'), findsOneWidget);
    }

    Future<void> tap(Finder what) async {
      await tester.tap(what);
      await tester.pumpAndSettle();
    }

    /// The names in the two rows, top to bottom.
    List<List<String>> rows() => [
      for (final row in tester.widgetList<BrandSegmented>(find.byType(BrandSegmented))) row.labels,
    ];

    await open();
    expect(find.text('\$1,234,567.89'), findsOneWidget);
    expect(rows(), [
      ['Point', 'Comma'],
      ['Comma', 'Space', 'Apostrophe', 'None'],
    ]);
    // Taken for the decimals, the comma changes places with the point.
    await tap(find.text('Comma').first);
    expect(find.text('\$1.234.567,89'), findsOneWidget);
    expect(rows().last, ['Point', 'Space', 'Apostrophe', 'None']);
    await tap(find.text('Cancel'));
    expect(NumberSeparators.current, NumberSeparators.initial);

    await open();
    await tap(find.text('Apostrophe'));
    expect(find.text("\$1'234'567.89"), findsOneWidget);
    await tap(find.text('Comma').first);
    expect(find.text("\$1'234'567,89"), findsOneWidget);
    await tap(find.text('Save'));
    expect(find.text("\$1'234,50"), findsOneWidget, reason: 'the screen beneath');

    NumberSeparators.setForTesting();
    await NumberSeparators.load();
    expect(numberSeparatorsValue(NumberSeparators.current), "1'234,56");

    await open();
    await tap(find.text('None'));
    expect(find.text('\$1234567,89'), findsOneWidget);
    await tap(find.text('Save'));
    expect(find.text('\$1234,50'), findsOneWidget);
    NumberSeparators.setForTesting();
    await NumberSeparators.load();
    expect(numberSeparatorsValue(NumberSeparators.current), '1234,56');
  });
}

/// Const, as many widgets are: nothing but the scope would build it again.
class _Amount extends StatelessWidget {
  const _Amount();

  @override
  Widget build(BuildContext context) => Text(formatFiat(1234.5, FiatCurrency.usd));
}
