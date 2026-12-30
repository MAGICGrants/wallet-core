import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_infra/testing.dart';
import 'package:wallet_infra/wallet_infra.dart';
import 'package:wallet_ui/wallet_ui.dart';

/// What a Send form says when the wallet couldn't build the transaction.
void main() {
  for (final locale in const [Locale('en'), Locale('pt')]) {
    final strings = lookupWalletUiLocalizations(locale);

    test('${locale.languageCode}: not connected says to check the connection', () {
      expect(
        strings.txBuildFailureMessage(
          const TxBuildFailure(TxBuildProblem.notConnected, detail: 'Tx construction: x'),
        ),
        strings.sendNoConnectionError,
      );
    });

    test('${locale.languageCode}: unverified coins say nothing was sent and name the server', () {
      expect(
        strings.txBuildFailureMessage(
          const TxBuildFailure(
            TxBuildProblem.coinsNotVerified,
            detail: 'the server misreported an input',
          ),
        ),
        strings.sendCoinsNotVerifiedError,
      );
    });

    test('${locale.languageCode}: a refused payment that may be out says where to look', () {
      for (final (problem, words) in [
        (TxBuildProblem.refusedPaymentWentOut, strings.sendRefusedPaymentWentOutError),
        (TxBuildProblem.refusedPaymentCoinGone, strings.sendRefusedPaymentCoinGoneError),
      ]) {
        expect(strings.txBuildFailureMessage(TxBuildFailure(problem, detail: 'x')), words);
        expect(words, isNot(strings.unknownError));
      }
    });

    test('${locale.languageCode}: anything else stays unknown, without the backend text', () {
      for (final error in [
        const TxBuildFailure(TxBuildProblem.other, detail: 'Invalid destination address'),
        Exception('insufficient funds for gas'),
        StateError('x'),
      ]) {
        expect(strings.txBuildFailureMessage(error), strings.unknownError);
      }
    });
  }

  group('showTxBuildFailure', () {
    final strings = lookupWalletUiLocalizations(const Locale('en'));
    late MemoryLogSink logs;

    setUp(() {
      SharedPreferencesService.store = MemoryPreferenceStore();
      logs = MemoryLogSink();
      WalletLog.sink = logs;
      WalletLog.isLoggingOn = () async => true;
    });

    tearDown(() {
      debugIsDesktopModalOverride = null;
      WalletLog.resetForTesting();
      SharedPreferencesService.resetForTesting();
    });

    /// Presses a button that shows [error]. Whether that has returned.
    Future<bool Function()> show(WidgetTester tester, Object error) async {
      var done = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () async {
                    await showTxBuildFailure(context, strings, error);
                    done = true;
                  },
                  child: const Text('send'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('send'));
      await tester.pumpAndSettle();
      return () => done;
    }

    for (final desktop in [false, true]) {
      for (final (problem, words) in [
        (TxBuildProblem.refusedPaymentWentOut, strings.sendRefusedPaymentWentOutError),
        (TxBuildProblem.refusedPaymentCoinGone, strings.sendRefusedPaymentCoinGoneError),
      ]) {
        testWidgets('${problem.name} is there until it is closed '
            '(${desktop ? 'desktop' : 'phone'})', (tester) async {
          debugIsDesktopModalOverride = desktop;
          var read = 0;
          final done = await show(tester, TxBuildFailure(problem, onShown: () async => read++));
          expect(find.byType(desktop ? DesktopModalCard : BottomSheet), findsOneWidget);
          await tester.pump(const Duration(minutes: 5));
          expect(find.text(strings.warning), findsOneWidget);
          expect(find.text(words), findsOneWidget);
          expect((read, done()), (0, false));

          await tester.tap(find.widgetWithText(BrandButton, strings.close));
          await tester.pumpAndSettle();
          expect(find.text(words), findsNothing);
          expect((read, done()), (1, true));
        });
      }
    }

    testWidgets('that it was read could not be noted: it goes to the log', (tester) async {
      debugIsDesktopModalOverride = false;
      final done = await show(
        tester,
        TxBuildFailure(
          TxBuildProblem.refusedPaymentWentOut,
          onShown: () async => throw StateError('no space left'),
        ),
      );
      await tester.tap(find.widgetWithText(BrandButton, strings.close));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(done(), isTrue);
      expect(logs.records.single.line, contains('StateError'));
    });

    testWidgets('any other is a toast', (tester) async {
      debugIsDesktopModalOverride = false;
      final done = await show(tester, const TxBuildFailure(TxBuildProblem.notConnected));
      expect(find.text(strings.sendNoConnectionError), findsOneWidget);
      expect(find.byType(BottomSheet), findsNothing);
      expect(done(), isTrue);
      await tester.pump(const Duration(seconds: 10));
      await tester.pumpAndSettle();
      expect(find.text(strings.sendNoConnectionError), findsNothing);
    });
  });
}
