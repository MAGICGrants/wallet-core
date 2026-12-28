import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_ui/wallet_ui.dart';

class _Wallet implements CryptoWallet {
  /// Whether the server lacks it, and how often that was asked.
  bool lacks = false;
  int asked = 0;

  /// Every send handed over again, and how the next one ends.
  final List<TxDetails> resent = [];
  late Completer<void> sending;

  @override
  Future<bool> canResend(TxDetails tx) async {
    asked++;
    return lacks;
  }

  @override
  Future<void> resendTx(TxDetails tx) {
    resent.add(tx);
    return (sending = Completer()).future;
  }

  @override
  String get coinSymbol => 'XMR';
  @override
  String get feeCoinSymbol => 'XMR';
  @override
  String get iconAsset => '';
  @override
  int get baseUnitDecimals => 12;
  @override
  int get feeBaseUnitDecimals => 12;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const _labels = TxDetailsSheetLabels(
  title: 'Transaction Details',
  hash: 'Hash',
  amount: 'Amount',
  networkFee: 'Network Fee',
  timeAndDate: 'Time and Date',
  confirmationHeight: 'Height',
  confirmations: 'Confirmations',
  viewKey: 'View Key',
  recipients: 'Recipients',
  changeRecipient: 'Change',
  close: 'Close',
  copied: 'Copied!',
  received: 'Received',
  sent: 'Sent',
  copyHint: 'tap any value to copy',
);

void main() {
  late _Wallet wallet;
  setUp(() {
    debugIsDesktopModalOverride = false;
    wallet = _Wallet();
  });
  tearDown(() => debugIsDesktopModalOverride = null);

  Future<TxDetails> open(
    WidgetTester tester, {
    int direction = txDirectionOutgoing,
    int height = 0,
    TxStatus status = TxStatus.unknown,
  }) async {
    final tx = TxDetails(
      index: 0,
      direction: direction,
      hash: 'ab' * 32,
      amountBaseUnits: BigInt.from(1500000000000),
      feeBaseUnits: BigInt.from(7000000000),
      recipients: const [],
      accountIndex: 0,
      subaddrIndexList: const [],
      timestamp: 1700000000,
      height: height,
      confirmations: 0,
      key: '',
      status: status,
    );
    tester.view.physicalSize = const Size(400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    late BuildContext screen;
    await tester.pumpWidget(
      MaterialApp(
        key: UniqueKey(),
        localizationsDelegates: const [WalletUiLocalizations.delegate],
        home: Builder(
          builder: (context) {
            screen = context;
            return const Scaffold();
          },
        ),
      ),
    );
    showTxDetailsSheet(context: screen, wallet: wallet, tx: tx, labels: _labels);
    await tester.pumpAndSettle();
    return tx;
  }

  final button = find.text('Retry Sending');
  bool isOpen() => find.text('Transaction Details').evaluate().isNotEmpty;

  testWidgets('it is there only while the server does not have it', (tester) async {
    await open(tester);
    expect((wallet.asked, button.evaluate().length), (1, 0));
    wallet.lacks = true;
    await tester.pump(const Duration(seconds: 11));
    await tester.pump();
    expect(button, findsOneWidget);
    expect(find.textContaining('so you cannot pay twice'), findsOneWidget);
    wallet.lacks = false;
    await tester.pump(const Duration(seconds: 11));
    await tester.pump();
    expect(button, findsNothing, reason: 'the server has it now');
  });

  testWidgets('and is not even asked about for any but a send that waits', (tester) async {
    wallet.lacks = true;
    await open(tester, direction: txDirectionIncoming);
    await open(tester, height: 3000000, status: TxStatus.ok);
    await open(tester, status: TxStatus.failed);
    expect((wallet.asked, button.evaluate().length), (0, 0));
    await open(tester, status: TxStatus.ok);
    expect(button, findsOneWidget, reason: 'pending, and gone from the server');
  });

  testWidgets('it sends that transaction, once however often it is tapped', (tester) async {
    wallet.lacks = true;
    final tx = await open(tester);
    await tester.tap(button);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.byType(BrandButton).first, warnIfMissed: false);
    await tester.pump(const Duration(milliseconds: 50));
    expect(wallet.resent, [same(tx)]);
    wallet.sending.complete();
    await tester.pumpAndSettle();
    expect(isOpen(), isFalse, reason: 'what it said of the payment is no longer so');
    expect(find.text('Transaction successfully sent!'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  });

  testWidgets('when that does not work it says so, and stays', (tester) async {
    wallet.lacks = true;
    await open(tester);
    await tester.tap(button);
    await tester.pump(const Duration(milliseconds: 50));
    wallet.sending.completeError(const BroadcastFailure(BroadcastOutcome.unknown));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('Still not confirmed as sent'), findsOneWidget);
    expect((isOpen(), button.evaluate().length), (true, 1));
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  });

  testWidgets('closing the sheet stops the asking', (tester) async {
    await open(tester);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 60));
    expect(wallet.asked, 1);
  });
}
