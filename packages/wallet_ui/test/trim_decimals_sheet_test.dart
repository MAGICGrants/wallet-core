import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_fiat/wallet_fiat.dart';
import 'package:wallet_infra/testing.dart';
import 'package:wallet_infra/wallet_infra.dart';
import 'package:wallet_ui/wallet_ui.dart';

final _strings = lookupWalletUiLocalizations(const Locale('en'));

void main() {
  setUp(() => SharedPreferencesService.store = MemoryPreferenceStore());
  tearDown(SharedPreferencesService.resetForTesting);

  Future<FiatRateModel> open(WidgetTester tester, {List<TrimPreviewCoin>? coins}) async {
    // A phone's size.
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final fiatRate = FiatRateModel();
    addTearDown(fiatRate.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => showTrimDecimalsSheet(
                context,
                fiatRate: fiatRate,
                strings: _strings,
                coins: coins ?? const [(coinSymbol: 'XMR', baseUnitDecimals: 12)],
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    return fiatRate;
  }

  testWidgets('offers Off and the three levels in the display currency', (tester) async {
    await open(tester);
    expect(find.text('Trim Decimals'), findsOneWidget);
    expect(find.text('Off'), findsOneWidget);
    expect(find.text(r'Below $0.01'), findsOneWidget);
    expect(find.text(r'Below $0.10'), findsOneWidget);
    expect(find.text(r'Below $1.00'), findsOneWidget);
  });

  testWidgets('with no price yet, the sample shows every digit and says why', (tester) async {
    await open(tester);
    expect(find.text('1.234567891234 XMR'), findsOneWidget);
    final note = find.textContaining('Prices are still loading');
    expect(find.descendant(of: find.byType(SampleBox), matching: note), findsOneWidget);
  });

  testWidgets('several coins sit two to a row, and one to a row with every digit', (tester) async {
    await open(
      tester,
      coins: const [
        (coinSymbol: 'BTC', baseUnitDecimals: 8),
        (coinSymbol: 'ETH', baseUnitDecimals: 18),
        (coinSymbol: 'XMR', baseUnitDecimals: 12),
      ],
    );
    double top(String coin) => tester.getCenter(find.textContaining(' $coin')).dy;
    expect(top('ETH'), top('BTC'));
    expect(top('XMR'), greaterThan(top('BTC')));

    await tester.tap(find.text('Off'));
    await tester.pumpAndSettle();
    expect(find.text('1.234567891234567891 ETH'), findsOneWidget);
    expect(top('ETH'), greaterThan(top('BTC')));
  });

  testWidgets('the sample follows the checked level, from saved digits while prices load', (
    tester,
  ) async {
    await SharedPreferencesService.set<String>(
      SettingsKeys.trimDigits,
      SavedTrimDigits.empty.withRate('XMR', 152.37, FiatCurrency.usd).encode(),
    );
    await FiatRateModel.saveFiatApiMode(FiatApiMode.disabled);
    final fiatRate = await open(tester);
    // Loaded as a disabled API, so nothing is fetched; then switched back on
    // in memory the way the app's own start would leave it.
    await FiatRateModel.saveFiatApiMode(FiatApiMode.torOnly);
    await tester.runAsync(() async {
      FiatRates.getTorProxy = () async => null;
      await fiatRate.startService();
    });
    await tester.pumpAndSettle();
    for (final (level, sample) in const [
      (r'Below $0.01', '1.23456 XMR'),
      (r'Below $0.10', '1.2345 XMR'),
      (r'Below $1.00', '1.234 XMR'),
      ('Off', '1.234567891234 XMR'),
    ]) {
      // The test font is wider than the app's, so the sheet scrolls.
      await tester.ensureVisible(find.text(level));
      await tester.tap(find.text(level));
      await tester.pumpAndSettle();
      expect(find.text(sample), findsOneWidget, reason: level);
    }

    // Stops the poll and retry timers the start armed.
    await tester.runAsync(() async {
      await FiatRateModel.saveFiatApiMode(FiatApiMode.disabled);
      await fiatRate.startService();
    });
  });

  testWidgets('a tapped level applies only once saved', (tester) async {
    final fiatRate = await open(tester);
    expect(fiatRate.trimDecimals, TrimDecimals.belowOne);

    await tester.tap(find.text(r'Below $0.10'));
    await tester.pumpAndSettle();
    expect(fiatRate.trimDecimals, TrimDecimals.belowOne);
    expect(await SharedPreferencesService.get<String>(SettingsKeys.trimDecimals), isNull);

    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    expect(find.text('Trim Decimals'), findsNothing);
    expect(fiatRate.trimDecimals, TrimDecimals.belowTen);
    expect(await SharedPreferencesService.get<String>(SettingsKeys.trimDecimals), '10');
  });

  testWidgets('Cancel leaves the level as it was', (tester) async {
    final fiatRate = await open(tester);

    await tester.tap(find.text('Off'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(find.text('Trim Decimals'), findsNothing);
    expect(fiatRate.trimDecimals, TrimDecimals.belowOne);
    expect(await SharedPreferencesService.get<String>(SettingsKeys.trimDecimals), isNull);
  });

  test('the row value names the level in the display currency', () {
    expect(trimDecimalsValue(_strings, TrimDecimals.off, FiatCurrency.usd), 'Off');
    expect(trimDecimalsValue(_strings, TrimDecimals.belowOne, FiatCurrency.usd), r'Below $0.01');
    expect(trimDecimalsValue(_strings, TrimDecimals.belowOne, FiatCurrency.jpy), 'Below ¥1');
    expect(trimDecimalsValue(_strings, TrimDecimals.belowHundred, FiatCurrency.eur), 'Below €1.00');
  });
}
