import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_fiat/wallet_fiat.dart';
import 'package:wallet_infra/testing.dart';
import 'package:wallet_infra/wallet_infra.dart';
import 'package:wallet_ui/wallet_ui.dart';

class _Wallet implements CryptoWallet {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Manager extends WalletManager {
  _Manager() : super(coins: () => []);

  bool made = false;

  @override
  List<CryptoWallet> get loadedWallets => [if (made) _Wallet()];

  void tell() => notifyListeners();
}

/// An app's root, as far as its services go.
class _App extends StatefulWidget {
  const _App(this.manager, {required this.walletExists});

  final WalletManager manager;
  final bool walletExists;

  @override
  State<_App> createState() => _AppState();
}

class _AppState extends State<_App> with WidgetsBindingObserver, WalletAppServices<_App> {
  final _fiat = FiatRateModel();

  @override
  WalletManager get appWalletManager => widget.manager;
  @override
  FiatRateModel get appFiatRates => _fiat;

  @override
  void dispose() {
    _fiat.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    startWalletServices(walletExists: widget.walletExists);
    return const SizedBox();
  }
}

void main() {
  String sample({required String language, required String currency}) => userNumber(
    '1234.56',
    defaultNumberSeparators(language: language, currency: currency),
  ).replaceAll(DigitSeparator.space.mark, ' ');

  group('the matrix', () {
    test('has a cell for every language of the app in every currency', () {
      expect(numberSeparatorDefaults.keys, {
        for (final locale in WalletUiLocalizations.supportedLocales) locale.languageCode,
      });
      for (final row in numberSeparatorDefaults.values) {
        expect(row.keys, {for (final currency in FiatCurrency.all) currency.code});
      }
    });

    test('is as decided', () {
      const table = {
        'en': {
          'USD': '1,234.56',
          'EUR': '1,234.56',
          'CAD': '1,234.56',
          'AUD': '1,234.56',
          'GBP': '1,234.56',
          'CHF': "1'234.56",
          'JPY': '1,234.56',
        },
        'pt': {
          'USD': '1.234,56',
          'EUR': '1 234,56',
          'CAD': '1.234,56',
          'AUD': '1.234,56',
          'GBP': '1.234,56',
          'CHF': '1 234,56',
          'JPY': '1.234,56',
        },
      };
      for (final MapEntry(key: language, value: row) in table.entries) {
        for (final MapEntry(key: currency, value: expected) in row.entries) {
          expect(
            sample(language: language, currency: currency),
            expected,
            reason: '$language $currency',
          );
        }
      }
      // A device's language the app does not have: the app is in English.
      expect(sample(language: 'de', currency: 'EUR'), '1,234.56');
      expect(
        sample(language: 'pt', currency: 'BRL'),
        '1.234,56',
        reason: 'as with the dollar',
      );
    });
  });

  group('is kept once there is a wallet', () {
    late _Manager manager;

    Future<void> chosen({String? language, String? currency}) async {
      if (language != null) {
        await SharedPreferencesService.set<String>(SettingsKeys.language, language);
      }
      if (currency != null) {
        await SharedPreferencesService.set<String>(SettingsKeys.fiatCurrency, currency);
      }
    }

    String shown() => userNumber('1234.56').replaceAll(DigitSeparator.space.mark, ' ');

    /// What the next launch shows.
    Future<String> nextLaunch() async {
      NumberSeparators.setForTesting();
      await NumberSeparators.load();
      return shown();
    }

    Future<void> launch(WidgetTester tester, {required bool walletExists}) async {
      await NumberSeparators.load();
      await tester.pumpWidget(_App(manager, walletExists: walletExists));
      await tester.pumpAndSettle();
    }

    setUp(() async {
      SharedPreferencesService.store = MemoryPreferenceStore();
      await SharedPreferencesService.set<String>(
        SettingsKeys.fiatApiMode,
        FiatApiMode.disabled.name,
      );
      await SharedPreferencesService.set<String>(SettingsKeys.torMode, TorMode.disabled.name);
      manager = _Manager();
    });
    tearDown(() {
      manager.dispose();
      NumberSeparators.setForTesting();
      SharedPreferencesService.resetForTesting();
    });

    testWidgets('a current user: from the first launch, by what they have', (tester) async {
      await chosen(language: 'pt', currency: 'EUR');
      await launch(tester, walletExists: true);
      expect(shown(), '1 234,56');
      await chosen(language: 'en', currency: 'CHF');
      expect(await nextLaunch(), '1 234,56');
    });

    testWidgets('a new user: by what they chose in onboarding, once the wallet is made', (
      tester,
    ) async {
      await chosen(language: 'en');
      await launch(tester, walletExists: false);
      expect(shown(), '1,234.56');
      // Told of something else than a wallet: nothing is kept yet.
      manager.tell();
      await tester.pumpAndSettle();
      await chosen(language: 'pt', currency: 'EUR');
      expect(await nextLaunch(), '1 234,56');

      await chosen(currency: 'GBP');
      manager
        ..made = true
        ..tell();
      await tester.pumpAndSettle();
      expect(shown(), '1.234,56');

      await chosen(language: 'en', currency: 'CHF');
      manager.tell();
      await tester.pumpAndSettle();
      expect(await nextLaunch(), '1.234,56');
    });

    testWidgets('a user who picked their own keeps it', (tester) async {
      const own = NumberSeparators(digit: DigitSeparator.space);
      await NumberSeparators.choose(own);
      await chosen(language: 'pt', currency: 'CHF');
      await launch(tester, walletExists: true);
      expect(NumberSeparators.current, own);
      expect(await nextLaunch(), '1 234.56');
    });

    testWidgets('and one who picks later is not reset by the next launch', (tester) async {
      await chosen(language: 'pt', currency: 'USD');
      await launch(tester, walletExists: true);
      expect(shown(), '1.234,56');
      await NumberSeparators.choose(NumberSeparators.initial);
      await tester.pumpWidget(const SizedBox());
      await launch(tester, walletExists: true);
      expect(shown(), '1,234.56');
    });
  });
}
