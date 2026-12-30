import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_ui/wallet_ui.dart';

Widget _host(void Function(BuildContext) onOpen) => MaterialApp(
  home: Builder(
    builder: (context) => Scaffold(
      body: Center(
        child: ElevatedButton(onPressed: () => onOpen(context), child: const Text('open')),
      ),
    ),
  ),
);

void _open(BuildContext context, {required VoidCallback onConfirm}) => showConfirmSheet(
  context: context,
  icon: Icons.delete_outline,
  iconBg: const Color(0xFFFFE9E9),
  iconColor: const Color(0xFFD32F2F),
  title: 'Delete Wallet',
  body: 'Are you sure? You will lose access to your funds.',
  confirmLabel: 'Delete',
  cancelLabel: 'Cancel',
  onConfirm: onConfirm,
);

void main() {
  testWidgets('renders injected labels and fires onConfirm on the filled action', (tester) async {
    var confirmed = 0;
    await tester.pumpWidget(_host((context) => _open(context, onConfirm: () => confirmed++)));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.text('Delete Wallet'), findsOneWidget);
    expect(find.text('Are you sure? You will lose access to your funds.'), findsOneWidget);

    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(confirmed, 1);
    // The sheet pops itself before running onConfirm.
    expect(find.text('Delete Wallet'), findsNothing);
  });

  testWidgets('cancel dismisses without confirming', (tester) async {
    var confirmed = 0;
    await tester.pumpWidget(_host((context) => _open(context, onConfirm: () => confirmed++)));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(confirmed, 0);
    expect(find.text('Delete Wallet'), findsNothing);
  });

  testWidgets('the action is first and filled, Cancel below it, or to its left on desktop', (
    tester,
  ) async {
    addTearDown(() => debugIsDesktopModalOverride = null);
    for (final desktop in [false, true]) {
      debugIsDesktopModalOverride = desktop;
      await tester.pumpWidget(_host((context) => _open(context, onConfirm: () {})));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      final action = find.widgetWithText(BrandButton, 'Delete');
      final cancel = find.widgetWithText(BrandButton, 'Cancel');
      expect(tester.widget<BrandButton>(action).variant, BrandButtonVariant.filled);
      expect(tester.widget<BrandButton>(cancel).variant, BrandButtonVariant.ghost);
      if (desktop) {
        expect(tester.getCenter(cancel).dx, lessThan(tester.getCenter(action).dx));
      } else {
        expect(tester.getCenter(cancel).dy, greaterThan(tester.getCenter(action).dy));
      }
      await tester.tap(cancel);
      await tester.pumpAndSettle();
    }
  });

  testWidgets('with a tick box, the action stays off until it is ticked, each time', (
    tester,
  ) async {
    var confirmed = 0;
    await tester.pumpWidget(
      _host(
        (context) => showConfirmSheet(
          context: context,
          icon: Icons.delete_outline,
          iconBg: const Color(0xFFFFE9E9),
          iconColor: const Color(0xFFD32F2F),
          title: 'Delete Wallet',
          body: 'Are you sure?',
          acknowledgeLabel: 'I have my recovery phrase.',
          confirmLabel: 'Delete It',
          cancelLabel: 'Cancel',
          onConfirm: () => confirmed++,
        ),
      ),
    );
    for (var time = 1; time <= 2; time++) {
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete It'));
      await tester.pumpAndSettle();
      expect(confirmed, time - 1, reason: 'not ticked');
      expect(find.text('Are you sure?'), findsOneWidget, reason: 'still open');

      await tester.tap(find.text('I have my recovery phrase.'));
      await tester.pump();
      await tester.tap(find.text('Delete It'));
      await tester.pumpAndSettle();
      expect(confirmed, time);
    }
  });

  testWidgets('where the text recommends the other choice, that one is the filled button', (
    tester,
  ) async {
    var confirmed = false;
    await tester.pumpWidget(
      _host(
        (context) => showConfirmSheet(
          context: context,
          icon: Icons.warning_amber_rounded,
          iconBg: const Color(0xFFFFF3E0),
          iconColor: const Color(0xFFB26A00),
          title: 'Use Only One Key?',
          body: 'We recommend two.',
          confirmLabel: 'Use One Key',
          cancelLabel: 'Add Another Key',
          preferCancel: true,
          onConfirm: () => confirmed = true,
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    final actions = tester.widget<SheetActions>(find.byType(SheetActions));
    expect((actions.primary as BrandButton).label, 'Add Another Key');
    expect((actions.secondary as BrandButton).label, 'Use One Key');
    await tester.tap(find.text('Use One Key'));
    await tester.pumpAndSettle();
    expect(confirmed, isTrue);
  });
}
