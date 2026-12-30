import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_fiat/wallet_fiat.dart';
import 'package:wallet_infra/testing.dart';
import 'package:wallet_infra/wallet_infra.dart';
import 'package:wallet_ui/wallet_ui.dart';

class _Quotes extends ChangeNotifier implements FiatQuoteSource {
  FiatQuote? quote = (currency: FiatCurrency.usd, rate: 356.03);

  @override
  FiatQuote? quoteFor(String coinSymbol) => quote;

  void set(FiatQuote? next) {
    quote = next;
    notifyListeners();
  }
}

const _labels = SendLabels(
  title: 'Send',
  toLabel: 'To',
  amount: 'Amount',
  priorityHeading: 'Priority',
  networkFee: 'Network fee',
  sendButton: 'Send',
  cancel: 'Cancel',
  pasteButton: 'Paste',
  scanButton: 'Scan',
  contactsButton: 'Contacts',
  maxButton: 'MAX',
  addressHint: 'Address',
  priorityLabels: ['Low', 'Normal', 'High'],
  switchUnit: 'Switch amount unit',
);

void main() {
  late _Quotes quotes;
  late AmountEntryController amount;

  setUp(() {
    SharedPreferencesService.store = MemoryPreferenceStore();
    quotes = _Quotes();
    amount = AmountEntryController(
      quotes: quotes,
      coinSymbol: 'XMR',
      coinDecimals: 12,
      restoreUnit: false,
    );
  });

  tearDown(() {
    amount.dispose();
    NumberSeparators.setForTesting();
    SharedPreferencesService.resetForTesting();
  });

  Future<void> pump(
    WidgetTester tester, {
    String? availableText = '1.23 available',
    double width = 360,
    String amountError = '',
  }) async {
    tester.view.physicalSize = Size(width, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [WalletUiLocalizations.delegate],
        home: SendView(
          labels: _labels,
          onBack: () {},
          toCard: SendToCard(
            labels: _labels,
            controller: TextEditingController(),
            isAddress: (_) => false,
            coinSymbol: 'XMR',
            iconAsset: '',
            error: '',
            onPaste: () {},
            onPickContact: () {},
            onClear: () {},
          ),
          amountCard: SendAmountCard(
            label: _labels.amount,
            amount: amount,
            error: amountError,
            maxLabel: _labels.maxButton,
            switchUnitLabel: _labels.switchUnit,
            onMax: () => amount.setMax(BigInt.parse('1234567890123')),
            availableText: availableText,
          ),
          priorityCard: SendPriorityCard(
            labels: _labels,
            selected: 1,
            onSelect: (_) {},
            feeValue: const Text('—'),
          ),
          onCancel: () {},
          onSend: null,
        ),
      ),
    );
  }

  Finder amountFieldFinder() =>
      find.byWidgetPredicate((w) => w is TextField && w.controller == amount.field);

  double amountFontSize(WidgetTester tester) {
    final field = tester.widget<TextField>(
      find.byWidgetPredicate((w) => w is TextField && w.controller == amount.field),
    );
    return field.style!.fontSize!;
  }

  testWidgets('the unit chip swaps entry and shows the other unit underneath', (tester) async {
    await pump(tester);
    await tester.enterText(
      find.byWidgetPredicate((w) => w is TextField && w.controller == amount.field),
      '0.5',
    );
    await tester.pump();

    expect(find.text('XMR'), findsOneWidget);
    expect(find.text('≈ \$178.02 at \$356.03/XMR'), findsOneWidget);

    await tester.tap(find.text('XMR'));
    await tester.pump();

    expect(amount.unit, AmountUnit.fiat);
    expect(find.text('USD'), findsOneWidget);
    expect(find.text('\$'), findsOneWidget); // the prefix
    // Exact, so without the ≈.
    expect(find.text('0.5 XMR at \$356.03/XMR'), findsOneWidget);
  });

  testWidgets('tapping the converted amount swaps too', (tester) async {
    await pump(tester);
    amount.field.text = '0.5';
    await tester.pump();

    await tester.tap(find.textContaining('≈ \$178.02'));
    await tester.pump();
    expect(amount.unit, AmountUnit.fiat);
  });

  testWidgets('a long amount shrinks to fit instead of scrolling', (tester) async {
    // The test font's glyphs are 1em wide, twice Ubuntu Mono's, so this uses
    // the view's full 480px to stand in for a phone with the real font.
    await pump(tester, width: 480);
    amount.field.text = '1';
    await tester.pump();
    expect(amountFontSize(tester), 26);

    amount.field.text = '12345678.123456789012';
    await tester.pump();

    expect(tester.takeException(), isNull);
    final size = amountFontSize(tester);
    expect(size, lessThan(26));

    // The whole amount is laid out within the field: nothing to scroll to.
    final scrollable = tester.state<ScrollableState>(
      find.descendant(of: amountFieldFinder(), matching: find.byType(Scrollable)),
    );
    expect(scrollable.position.maxScrollExtent, 0);
  });

  testWidgets('with no rate there is no chip, conversion, or rate line', (tester) async {
    quotes.set(null);
    await pump(tester);
    amount.field.text = '0.5';
    await tester.pump();

    expect(find.byIcon(Icons.swap_vert), findsNothing);
    expect(find.textContaining('≈'), findsNothing);
    expect(find.text('XMR'), findsOneWidget);
  });

  testWidgets('losing the rate mid-entry hides the swap and keeps the amount', (tester) async {
    await pump(tester);
    amount.swap();
    amount.field.text = '150';
    await tester.pump();

    quotes.set(null);
    await tester.pump();

    expect(amount.unit, AmountUnit.coin);
    expect(amount.field.text, '0.421312810718');
    expect(find.byIcon(Icons.swap_vert), findsNothing);
    expect(find.textContaining('≈'), findsNothing);
  });

  group('an amount that starts with its point', () {
    /// Types [keys] at the caret, as a keyboard does: one edit for each.
    Future<void> type(WidgetTester tester, String keys) async {
      await tester.showKeyboard(amountFieldFinder());
      for (final key in keys.split('')) {
        final now = amount.field.value;
        final caret = now.selection.isValid
            ? now.selection
            : TextSelection.collapsed(offset: now.text.length);
        tester.testTextInput.updateEditingValue(
          now
              .copyWith(selection: caret)
              .replaced(TextRange(start: caret.start, end: caret.end), key),
        );
        await tester.pump();
      }
    }

    /// The field after an edit that leaves [text] with the caret at [caret].
    Future<void> edit(WidgetTester tester, String text, int caret) async {
      await tester.showKeyboard(amountFieldFinder());
      tester.testTextInput.updateEditingValue(
        TextEditingValue(
          text: text,
          selection: TextSelection.collapsed(offset: caret),
        ),
      );
      await tester.pump();
    }

    testWidgets('gets its zero as it is typed', (tester) async {
      await pump(tester);
      await type(tester, '.');
      expect(amount.field.text, '0.');
      await type(tester, '05');
      expect(amount.field.text, '0.05');
      expect(amount.coinText, '0.05');
    });

    testWidgets('and when pasted', (tester) async {
      await pump(tester);
      await edit(tester, '.05', 3);
      expect(amount.field.text, '0.05');
      expect(amount.coinText, '0.05');
    });

    testWidgets('and when the zero before it is deleted', (tester) async {
      await pump(tester);
      await type(tester, '0.05');
      await edit(tester, '.05', 0);
      expect(amount.field.text, '0.05');
      expect(amount.coinText, '0.05');
    });

    testWidgets('a digit typed in place of the one deleted goes before the point', (tester) async {
      await pump(tester);
      await type(tester, '1.5');
      await edit(tester, '.5', 0);
      expect(amount.coinText, '0.5');
      await type(tester, '2');
      expect(amount.coinText, '2.5');
    });

    testWidgets('can still be cleared', (tester) async {
      await pump(tester);
      await type(tester, '.');
      await edit(tester, '0', 1);
      await edit(tester, '', 0);
      expect(amount.field.text, isEmpty);
      expect(amount.isEmpty, isTrue);
    });

    testWidgets('the same in a currency', (tester) async {
      await pump(tester);
      amount.swap();
      await tester.pump();
      await type(tester, '.05');
      expect(amount.field.text, '0.05');
      expect(amount.fiatMinorUnits, BigInt.from(5));
    });

    testWidgets('a currency without decimals refuses one', (tester) async {
      quotes.set((currency: FiatCurrency.jpy, rate: 53412));
      await pump(tester);
      amount.swap();
      await tester.pump();
      await type(tester, '5.5');
      expect(amount.field.text, '5.5');
      expect((amount.refused, amount.baseUnits), (true, BigInt.zero));
    });

    testWidgets('other amounts are as they were', (tester) async {
      await pump(tester);
      for (final typed in ['5', '0.05', '12.5', '0.123456789012']) {
        await edit(tester, '', 0);
        await type(tester, typed);
        expect(amount.field.text, typed);
        expect(amount.coinText, typed);
      }
    });
  });

  group('the decimal separator', () {
    const refusal =
        'Please do not use digit group separators. '
        'You can change your decimal separator in display settings.';

    /// The field after [text] is typed, one key at a time, or pasted.
    Future<void> enter(WidgetTester tester, String text, {required bool paste}) async {
      amount.clear();
      await tester.showKeyboard(amountFieldFinder());
      for (final part in paste ? [text] : text.split('')) {
        final now = amount.field.value;
        final caret = TextRange.collapsed(now.text.length);
        tester.testTextInput.updateEditingValue(
          now
              .copyWith(selection: TextSelection.collapsed(offset: now.text.length))
              .replaced(caret, part),
        );
        await tester.pump();
      }
    }

    // What is entered; the field, or null where it stays as entered and is
    // refused; and the amount that would be sent.
    const cases = {
      DecimalSeparator.point: [
        ('0.05', '0.05', '0.05'),
        ('.05', '0.05', '0.05'),
        ('5', '5', '5'),
        ('0,05', null, '0'),
        (',05', null, '0'),
        ('1,5', null, '0'),
        ('1,234.56', null, '0'),
        ('1.234,56', null, '0'),
        ('1.2.3', null, '0'),
      ],
      DecimalSeparator.comma: [
        ('0,05', '0,05', '0.05'),
        (',05', '0,05', '0.05'),
        ('5', '5', '5'),
        ('0.05', null, '0'),
        ('.05', null, '0'),
        ('1.5', null, '0'),
        ('1.234,56', null, '0'),
        ('1,234.56', null, '0'),
        ('1,2,3', null, '0'),
      ],
    };
    for (final MapEntry(key: separator, value: rows) in cases.entries) {
      for (final paste in [false, true]) {
        testWidgets('${separator.name}, ${paste ? 'pasted' : 'typed'}: takes it, and only it', (
          tester,
        ) async {
          NumberSeparators.setForTesting(NumberSeparators(decimal: separator));
          await pump(tester);
          for (final (entered, shown, sent) in rows) {
            await enter(tester, entered, paste: paste);
            expect(amount.field.text, shown ?? entered, reason: entered);
            expect(amount.coinText, sent, reason: entered);
            expect(amount.refused, shown == null, reason: entered);
            expect(find.text(refusal), shown == null ? findsOneWidget : findsNothing);
          }
        });
      }
    }

    testWidgets('groups pasted with other marks are refused too, a unit or a space is not', (
      tester,
    ) async {
      await pump(tester);
      for (final text in ['1 234.56', '1\u00a0234.56', "1'234.56", '1’234.56', '1\u202f234']) {
        await enter(tester, text, paste: true);
        expect((amount.field.text, amount.refused), (text, true));
      }
      for (final text in ['0.05 XMR', ' 0.05', '0.05\n', '\$0.05']) {
        await enter(tester, text, paste: true);
        expect((amount.field.text, amount.refused), ('0.05', false), reason: text);
      }
      for (final text in ['-5', '1e3', 'abc', '٥']) {
        await enter(tester, text, paste: true);
        expect(amount.field.text, isEmpty, reason: text);
      }
    });

    testWidgets('the digit separator is for reading: none is taken, whichever is chosen', (
      tester,
    ) async {
      quotes.set((currency: FiatCurrency.usd, rate: 53412.5));
      await pump(tester);
      for (final decimal in DecimalSeparator.values) {
        for (final digit in NumberSeparators(decimal: decimal).digitChoices) {
          final separators = NumberSeparators(decimal: decimal, digit: digit);
          NumberSeparators.setForTesting(separators);
          for (final paste in [false, true]) {
            final grouped = userNumber('1234.56');
            // None has nothing to refuse.
            if (digit == DigitSeparator.none) break;
            await enter(tester, grouped, paste: paste);
            expect((amount.refused, amount.coinText), (true, '0'), reason: '$grouped, $paste');
            expect(amount.field.text, grouped);
            expect(find.text(refusal), findsOneWidget);
          }
          // Without it, the same number is taken, and shown with it.
          await enter(tester, '1234${decimal.mark}56', paste: false);
          expect((amount.refused, amount.coinText), (false, '1234.56'));
          expect(find.textContaining('at \$${userNumber('53412.50')}/XMR'), findsOneWidget);
        }
      }
    });

    testWidgets('an amount the app fills in has no groups, and is taken; the other unit has them', (
      tester,
    ) async {
      final max = BigInt.parse('12345678901234567'); // 12345.678901234567
      await pump(tester);
      for (final decimal in DecimalSeparator.values) {
        for (final digit in NumberSeparators(decimal: decimal).digitChoices) {
          NumberSeparators.setForTesting(NumberSeparators(decimal: decimal, digit: digit));
          final reason = '${decimal.name} ${digit.name}';
          quotes.set((currency: FiatCurrency.usd, rate: 100));
          amount
            ..clear()
            ..setMax(max);
          await tester.pump();
          expect(amount.field.text, '12345${decimal.mark}678901234567', reason: reason);
          expect((amount.refused, amount.baseUnits), (false, max), reason: reason);

          amount.swap();
          await tester.pump();
          expect(amount.field.text, '1234567${decimal.mark}89', reason: reason);
          expect((amount.refused, amount.baseUnits), (false, max), reason: reason);
          expect(
            find.text('${userNumber('12345.678901234567')} XMR at \$${userNumber('100.00')}/XMR'),
            findsOneWidget,
          );

          // Without a price any more, it is in coins again.
          quotes.set(null);
          await tester.pump();
          expect(amount.field.text, '12345${decimal.mark}678901234567', reason: reason);
          expect((amount.refused, amount.baseUnits), (false, max), reason: reason);
        }
      }
    });

    testWidgets('another digit separator leaves the amount typed as it is', (tester) async {
      await pump(tester);
      await enter(tester, '0.5', paste: false);
      NumberSeparators.setForTesting(const NumberSeparators(digit: DigitSeparator.apostrophe));
      expect((amount.field.text, amount.coinText), ('0.5', '0.5'));
    });

    testWidgets('correcting a refused amount brings it back', (tester) async {
      await pump(tester);
      await enter(tester, '1,234.5', paste: false);
      expect(amount.refused, isTrue);
      await tester.enterText(amountFieldFinder(), '1234.5');
      await tester.pump();
      expect((amount.refused, amount.coinText), (false, '1234.5'));
      expect(find.text(refusal), findsNothing);
    });

    testWidgets('a refused amount stays through a swap and a new price', (tester) async {
      await pump(tester);
      await enter(tester, '0,05', paste: false);
      amount.swap();
      expect((amount.unit, amount.field.text), (AmountUnit.coin, '0,05'));
      quotes.set((currency: FiatCurrency.usd, rate: 400));
      await tester.pump();
      expect((amount.field.text, amount.refused, amount.baseUnits), ('0,05', true, BigInt.zero));
    });

    testWidgets('a comma is everywhere on the card, and never in what is sent', (tester) async {
      NumberSeparators.setForTesting(const NumberSeparators(decimal: DecimalSeparator.comma));
      quotes.set((currency: FiatCurrency.usd, rate: 53412.5));
      await pump(tester);
      expect(find.text('0,000000'), findsOneWidget, reason: 'the hint');
      await enter(tester, '0,5', paste: false);
      expect(find.text('≈ \$26.706,25 at \$53.412,50/XMR'), findsOneWidget);
      amount.swap();
      await tester.pump();
      expect(amount.field.text, '26706,25');
      expect(find.text('0,5 XMR at \$53.412,50/XMR'), findsOneWidget);
      expect((amount.coinText, amount.fiatMinorUnits), ('0.5', BigInt.from(2670625)));
      amount.setMax(BigInt.parse('1234567890123'));
      amount.swap();
      expect((amount.field.text, amount.coinText), ('1,234567890123', '1.234567890123'));
    });

    test('an amount from a link has a point, whatever the setting', () {
      for (final (separator, shown) in [
        (DecimalSeparator.point, '0.05'),
        (DecimalSeparator.comma, '0,05'),
      ]) {
        NumberSeparators.setForTesting(NumberSeparators(decimal: separator));
        amount.setCoinText('0.05');
        expect((amount.field.text, amount.coinText), (shown, '0.05'));
        // A link that has a comma is wrong, in either setting.
        amount.setCoinText('0,05');
        expect((amount.refused, amount.baseUnits), (true, BigInt.zero));
      }
    });

    test('an amount already typed follows the setting', () {
      amount.setCoinText('0.05');
      NumberSeparators.setForTesting(const NumberSeparators(decimal: DecimalSeparator.comma));
      expect((amount.field.text, amount.coinText), ('0,05', '0.05'));
      NumberSeparators.setForTesting();
      expect((amount.field.text, amount.coinText), ('0.05', '0.05'));
    });
  });

  testWidgets('the line is there before an amount, in either unit, so nothing jumps', (
    tester,
  ) async {
    await pump(tester, availableText: null);
    final field = tester.getSize(find.byType(SendAmountCard));
    expect(find.text('≈ \$0.00 at \$356.03/XMR'), findsOneWidget);
    amount.swap();
    await tester.pump();
    expect(find.text('0 XMR at \$356.03/XMR'), findsOneWidget);
    amount.field.text = '20';
    await tester.pump();
    expect(tester.getSize(find.byType(SendAmountCard)), field);
  });

  testWidgets('what is wrong is the last line of the box, and a refused number has no value', (
    tester,
  ) async {
    await pump(tester, amountError: 'Insufficient balance.');
    amount.field.text = '25';
    await tester.pump();
    final box = tester.getRect(find.byType(SendAmountCard));
    final error = tester.getRect(find.text('Insufficient balance.'));
    expect(box.contains(error.topLeft) && box.contains(error.bottomRight), isTrue);
    expect(error.top, greaterThan(tester.getRect(find.text('1.23 available')).bottom));

    amount.field.text = '1,234.56';
    await tester.pump();
    expect(find.textContaining('/XMR'), findsNothing);
    expect(find.textContaining('digit group separators'), findsOneWidget);
  });
}
