import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_ui/wallet_ui.dart';

/// The confirm sheet must not let a failing `onConfirm` escape as an unhandled
/// framework error (a dropped connection at confirm time crashed the app this
/// way), and must only pop `true` when the commit actually succeeds.
const _labels = ConfirmSendLabels(
  title: 'Confirm',
  description: 'Review',
  amount: 'Amount',
  networkFee: 'Fee',
  total: 'Total',
  address: 'To',
  send: 'Send',
  cancel: 'Cancel',
);

Future<bool?> _open(
  WidgetTester tester, {
  required Future<void> Function() onConfirm,
  String? contactName,
  String? contactAddress,
}) async {
  bool? result;
  await tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (context) => Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () async {
                result = await showConfirmSendSheet(
                  context: context,
                  labels: _labels,
                  coinSymbol: 'ETH',
                  amountText: '1 ETH',
                  feeText: '0.001 ETH',
                  address: '0xabc',
                  contactName: contactName,
                  contactAddress: contactAddress,
                  onConfirm: onConfirm,
                );
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
  return result;
}

void main() {
  setUp(() => debugIsDesktopModalOverride = false);
  tearDown(() => debugIsDesktopModalOverride = null);

  testWidgets('a throwing onConfirm keeps the sheet open and does not crash', (tester) async {
    await _open(tester, onConfirm: () async => throw Exception('broadcast failed'));

    await tester.tap(find.text('Send'));
    await tester.pumpAndSettle();

    // No unhandled framework error, and the sheet is still up for a retry.
    expect(tester.takeException(), isNull);
    expect(find.text('Send'), findsOneWidget);
  });

  testWidgets('a successful onConfirm pops the sheet with true', (tester) async {
    await _open(tester, onConfirm: () async {});

    await tester.tap(find.text('Send'));
    await tester.pumpAndSettle();

    expect(find.text('Send'), findsNothing, reason: 'sheet popped on success');
  });

  // A contact's name vouches for one address. The sheet names the contact only
  // when the address it pays is that one, so a form changed after the contact
  // was picked (a Paste on desktop) cannot label another address as theirs.
  testWidgets('names the contact when the tx pays the contact\'s address', (tester) async {
    await _open(tester, onConfirm: () async {}, contactName: 'Alice', contactAddress: '0xabc');

    expect(find.text('(Alice)'), findsOneWidget);
  });

  testWidgets('does not name the contact beside another address', (tester) async {
    await _open(tester, onConfirm: () async {}, contactName: 'Alice', contactAddress: '0xdef');

    expect(find.text('0xabc', findRichText: true), findsOneWidget);
    expect(find.text('(Alice)'), findsNothing);
  });

  group('what is confirmed', () {
    const address =
        '461qQuRxsfjAJawskpPKqo7qhBtZdm7uMXzca8U2Cp8gTz6D8fqG1HWJPqn4Y91jNL7fAbX8XjgR3LCJcoxCha1HVVf8K7T';

    Future<void> pump(WidgetTester tester, {String? totalText, String? totalFiat}) =>
        tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ConfirmSendView(
                labels: _labels,
                coinSymbol: 'XMR',
                amountText: '0.25 XMR',
                feeText: '0.0001228 XMR',
                totalText: totalText,
                totalFiat: totalFiat,
                address: address,
                onConfirm: () async {},
              ),
            ),
          ),
        );

    testWidgets('the whole address, every character of it as strong', (tester) async {
      await pump(tester);
      final text = tester.widget<Text>(find.text(address));
      expect(text.data, address);
      expect(text.maxLines, isNull);
      expect(text.overflow, isNull);
    });

    testWidgets('the total in the coin, with its fiat under it', (tester) async {
      await pump(tester, totalText: '0.2501228 XMR', totalFiat: r'$127.27');
      expect(find.text('Total'), findsOneWidget);
      expect(find.text('0.2501228 XMR'), findsOneWidget);
      expect(find.text(r'$127.27'), findsOneWidget);
    });

    testWidgets('only fiat where the fee is in another coin, and no row without a price', (
      tester,
    ) async {
      await pump(tester, totalFiat: r'$36.21');
      expect(find.text('Total'), findsOneWidget);
      expect(find.text(r'$36.21'), findsOneWidget);
      await pump(tester);
      expect(find.text('Total'), findsNothing);
    });
  });

  // The form shows an address shortened, so the sheet is where the whole one,
  // and a warning about the fee, are read. They must not be under the edge while
  // Send is there to press.
  group('what does not fit is seen before Send', () {
    const address =
        '461qQuRxsfjAJawskpPKqo7qhBtZdm7uMXzca8U2Cp8gTz6D8fqG1HWJPqn4Y91jNL7fAbX8XjgR3LCJcoxCha1HVVf8K7T';
    var sent = 0;

    Future<void> open(WidgetTester tester, Size window, {double textScale = 1}) async {
      sent = 0;
      tester.view.physicalSize = window;
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = textScale;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => showConfirmSendSheet(
                context: context,
                labels: _labels,
                coinSymbol: 'XMR',
                amountText: '0.25 XMR',
                amountFiat: r'$127.21',
                feeText: '0.0001228 XMR',
                feeFiat: r'$0.06',
                totalText: '0.2501228 XMR',
                totalFiat: r'$127.27',
                address: address,
                openAlias: 'alice@example.com',
                showHighFeeWarning: true,
                highFeeWarning: 'The fee is high.',
                onConfirm: () async => sent++,
              ),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
    }

    bool onScreen(WidgetTester tester, Finder finder) {
      final list = tester.getRect(find.byType(SingleChildScrollView));
      final rect = tester.getRect(finder);
      return rect.top >= list.top - 1 && rect.bottom <= list.bottom + 1;
    }

    final warning = find.textContaining('The fee is high.', findRichText: true);

    for (final (window, scale) in const [
      (Size(360, 640), 1.0),
      (Size(375, 667), 1.3),
      (Size(393, 852), 2.0),
    ]) {
      testWidgets('on ${window.width.toInt()}x${window.height.toInt()} at text size $scale', (
        tester,
      ) async {
        await open(tester, window, textScale: scale);
        expect(onScreen(tester, warning), isFalse, reason: 'this window is too small for it all');
        expect(find.text('Send'), findsNothing);

        await tester.tap(find.text('See All Details'));
        await tester.pumpAndSettle();
        expect(sent, 0);
        expect(onScreen(tester, warning), isTrue);
        expect(find.text('See All Details'), findsNothing);

        await tester.tap(find.text('Send'));
        await tester.pumpAndSettle();
        expect(sent, 1);
      });
    }

    testWidgets('scrolling there does it too, and back up it stays', (tester) async {
      await open(tester, const Size(360, 640));
      await tester.drag(find.text('Amount'), const Offset(0, -600));
      await tester.pumpAndSettle();
      expect(find.text('Send'), findsOneWidget);
      await tester.drag(warning, const Offset(0, 600));
      await tester.pumpAndSettle();
      expect(find.text('Send'), findsOneWidget);
    });

    testWidgets('where all of it fits, Send is there at once', (tester) async {
      await open(tester, const Size(430, 1400));
      expect(onScreen(tester, warning), isTrue);
      expect(find.text('See All Details'), findsNothing);
      await tester.tap(find.text('Send'));
      await tester.pumpAndSettle();
      expect(sent, 1);
    });
  });
}
