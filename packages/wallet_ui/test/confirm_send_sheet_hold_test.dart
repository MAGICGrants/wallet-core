import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_ui/wallet_ui.dart';

const _labels = ConfirmSendLabels(
  title: 'Confirm Send',
  description: 'Check these.',
  amount: 'Amount',
  networkFee: 'Network Fee',
  total: 'Total',
  address: 'Address',
  send: 'Send',
  cancel: 'Cancel',
);

void main() {
  /// The payment on its way, and how the sheet ended; [pending] until it has.
  late Completer<void> payment;
  late int payments;
  Object? result;
  const pending = 'pending';
  late GlobalKey<NavigatorState> navigator;

  tearDown(() => debugIsDesktopModalOverride = null);

  Future<void> open(WidgetTester tester, {bool desktop = false}) async {
    debugIsDesktopModalOverride = desktop;
    tester.view.physicalSize = desktop ? const Size(1200, 900) : const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    payments = 0;
    result = pending;
    navigator = GlobalKey();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        home: const Scaffold(body: Text('the form')),
      ),
    );
    unawaited(
      showConfirmSendSheet(
        context: navigator.currentContext!,
        labels: _labels,
        coinSymbol: 'XMR',
        amountText: '1.5 XMR',
        feeText: '0.01 XMR',
        address: '4${'A' * 94}',
        onConfirm: () {
          payments++;
          payment = Completer();
          return payment.future;
        },
      ).then((r) => result = r),
    );
    await tester.pumpAndSettle();
  }

  // The button spins while it sends, so there is no settling.
  Future<void> wait(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> send(WidgetTester tester) async {
    await tester.tap(find.text('Send'));
    await wait(tester);
  }

  bool isOpen() => find.text('Confirm Send').evaluate().isNotEmpty;

  /// Every way there is of closing a sheet, but its own buttons.
  final ways = <String, Future<void> Function(WidgetTester)>{
    'dragging its title down': (t) => t.drag(find.text('Confirm Send'), const Offset(0, 600)),
    'throwing it down': (t) =>
        t.fling(find.text('Check these.'), const Offset(0, 300), 4000, warnIfMissed: false),
    'dragging its details down': (t) => t.drag(find.text('Amount'), const Offset(0, 600)),
    'dragging it by its edge': (t) async {
      final sheet = t.getRect(find.byType(ConfirmSendView));
      await t.dragFrom(sheet.topLeft + const Offset(4, 60), const Offset(0, 600));
    },
    'Back': (t) => t.binding.handlePopRoute(),
    'a tap beside it': (t) => t.tapAt(const Offset(10, 10)),
  };

  for (final MapEntry(key: way, value: act) in ways.entries) {
    testWidgets('$way closes the sheet before Send, and not while it sends', (tester) async {
      await open(tester);
      await act(tester);
      await tester.pumpAndSettle();
      // The details scroll: a drag there need not close it.
      if (way != 'dragging its details down') expect((isOpen(), result), (false, null));

      await open(tester);
      await send(tester);
      await act(tester);
      await wait(tester);
      expect((isOpen(), result), (true, pending), reason: 'while it sends');

      payment.complete();
      await tester.pumpAndSettle();
      expect((isOpen(), result, payments), (false, true, 1));
    });
  }

  testWidgets('nor does the X on a desktop, or Escape', (tester) async {
    await open(tester, desktop: true);
    await send(tester);
    await tester.tap(find.byIcon(Icons.close));
    await wait(tester);
    await tester.binding.handlePopRoute();
    await wait(tester);
    expect((isOpen(), result), (true, pending));
    payment.complete();
    await tester.pumpAndSettle();
    expect((isOpen(), result), (false, true));

    await open(tester, desktop: true);
    await tester.tap(find.byIcon(Icons.close));
    await tester.pumpAndSettle();
    expect((isOpen(), result), (false, null), reason: 'it does when nothing is being sent');
  });

  testWidgets('a refused payment can be closed again, or sent again', (tester) async {
    await open(tester);
    await send(tester);
    payment.completeError(Exception('refused'));
    await tester.pumpAndSettle();
    expect((isOpen(), result), (true, pending));
    await send(tester);
    expect(payments, 2);
    payment.completeError(Exception('refused'));
    await tester.pumpAndSettle();
    await tester.drag(find.text('Confirm Send'), const Offset(0, 600));
    await tester.pumpAndSettle();
    expect((isOpen(), result), (false, null));
  });

  testWidgets('were it gone all the same, the answer waits for the payment', (tester) async {
    for (final fails in [false, true]) {
      await open(tester);
      await send(tester);
      // Not asked: as a lock screen replacing what is open would.
      navigator.currentState!.pop();
      await wait(tester);
      expect((isOpen(), result), (false, pending), reason: 'not "cancelled"');
      fails ? payment.completeError(Exception('refused')) : payment.complete();
      await tester.pumpAndSettle();
      expect(result, fails ? null : true);
    }
  });
}
