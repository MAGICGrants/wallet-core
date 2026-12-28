import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_ui/wallet_ui.dart';

/// A wallet with only what the notices ask about; nothing else may be asked.
class _Wallet extends ChangeNotifier implements CryptoWallet {
  WalletMigration? migration;
  int accepted = 0;

  @override
  WalletMigration? get pendingMigration => migration;
  @override
  BigInt unsendableBaseUnits = BigInt.zero;
  @override
  BigInt? get totalBalanceBaseUnits => BigInt.from(1500000000000);
  @override
  String get coinSymbol => 'XMR';
  @override
  int get baseUnitDecimals => 12;
  @override
  Future<void> acceptMigration() async {
    accepted++;
    migration = null;
    notifyListeners();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

WalletMigration _migration({
  bool? matched = false,
  int notSent = 0,
  int otherAccounts = 0,
  List<String> unusedFiles = const [],
}) => WalletMigration(
  oldTotal: BigInt.from(2000000000000),
  matched: matched,
  accepted: false,
  notSent: BigInt.from(notSent),
  otherAccounts: BigInt.from(otherAccounts),
  unusedFiles: unusedFiles,
);

void main() {
  late _Wallet wallet;

  setUp(() {
    MigrationNotice.resetForTesting();
    wallet = _Wallet();
  });
  tearDown(() => wallet.dispose());

  Future<void> show(WidgetTester tester, {Locale? locale, WalletFileException? problem}) =>
      tester.pumpWidget(
        MaterialApp(
          locale: locale,
          localizationsDelegates: WalletUiLocalizations.localizationsDelegates,
          supportedLocales: WalletUiLocalizations.supportedLocales,
          home: Scaffold(
            body: ListenableBuilder(
              listenable: wallet,
              builder: (_, _) => SingleChildScrollView(
                child:
                    walletNotices(wallet: wallet, appName: 'Skylight', openProblem: problem) ??
                    const Text('nothing to say'),
              ),
            ),
          ),
        ),
      );

  testWidgets('nothing to say takes no room', (tester) async {
    await show(tester);
    expect(find.text('nothing to say'), findsOneWidget);
  });

  testWidgets('coins that cannot be sent are named for as long as there are any', (tester) async {
    wallet.unsendableBaseUnits = BigInt.from(1500000000000);
    await show(tester);
    expect(find.textContaining("1.5 XMR can't be sent from this app"), findsOneWidget);
    await show(tester, locale: const Locale('pt'));
    await tester.pumpAndSettle();
    expect(find.textContaining('1.5 XMR não podem ser enviados por este app'), findsOneWidget);
  });

  testWidgets('a total that differs: both, what was left out, and a way to accept it', (
    tester,
  ) async {
    wallet.migration = _migration(
      notSent: 100000000000,
      otherAccounts: 200000000000,
      unusedFiles: ['mywallet_node.keys'],
    );
    await show(tester);
    expect(find.text('Check Your Balance'), findsOneWidget);
    expect(find.textContaining('was 2 XMR. Now it is 1.5 XMR'), findsOneWidget);
    expect(find.textContaining("0.1 XMR can't be sent"), findsOneWidget);
    expect(find.textContaining('0.2 XMR is in other accounts'), findsOneWidget);
    expect(find.textContaining('mywallet_node.keys'), findsOneWidget);

    await tester.tap(find.text('This Is Right'));
    await tester.pumpAndSettle();
    expect(wallet.accepted, 1);
    expect(find.text('nothing to say'), findsOneWidget);
  });

  testWidgets('the same total with something left out does not call it another', (tester) async {
    for (final matched in [true, null]) {
      wallet.migration = _migration(matched: matched, otherAccounts: 1000000000000);
      await show(tester);
      expect(find.textContaining('not everything came along'), findsOneWidget);
      expect(find.textContaining('before the update was'), findsNothing);
    }
  });

  testWidgets('"Not Now" hides it until the next launch, and settles nothing', (tester) async {
    wallet.migration = _migration();
    await show(tester);
    await tester.tap(find.text('Not Now'));
    await tester.pumpAndSettle();
    expect(find.text('Check Your Balance'), findsNothing);
    expect(wallet.accepted, 0);
    await show(tester);
    expect(find.text('nothing to say'), findsOneWidget);

    MigrationNotice.resetForTesting(); // the next launch
    await show(tester);
    expect(find.text('Check Your Balance'), findsOneWidget);
  });

  testWidgets('every problem with the files has words, in both languages', (tester) async {
    for (final locale in WalletUiLocalizations.supportedLocales) {
      final strings = lookupWalletUiLocalizations(locale);
      for (final problem in [null, ...WalletFileProblem.values]) {
        final said = walletFileProblemMessage(
          strings,
          problem == null ? null : WalletFileException(problem, 'why'),
          appName: 'Skylight',
        );
        expect(said, isNotEmpty);
        if (problem == WalletFileProblem.newer) expect(said, contains('Skylight'));
        if (problem == WalletFileProblem.other) expect(said, contains('why'));
      }
    }
    await show(tester, problem: const WalletFileException(WalletFileProblem.newer));
    expect(find.textContaining('newer version of Skylight'), findsOneWidget);
  });

  testWidgets('the startup error asks again, and says when it is busy', (tester) async {
    var tries = 0;
    final answer = Completer<void>();
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: WalletUiLocalizations.localizationsDelegates,
        supportedLocales: WalletUiLocalizations.supportedLocales,
        home: StartupErrorView(
          onRetry: () {
            tries++;
            return answer.future;
          },
        ),
      ),
    );
    expect(find.textContaining("can't be read right now"), findsOneWidget);
    await tester.tap(find.text('Try Again'));
    await tester.pump();
    expect(tries, 1);
    expect(find.text('Try Again'), findsNothing, reason: 'busy');
    answer.complete();
    await tester.pumpAndSettle();
    expect(find.text('Try Again'), findsOneWidget);
  });
}
