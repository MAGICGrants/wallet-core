import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_ui/wallet_ui.dart';

/// A screen's title keeps clear of the buttons beside it.
void main() {
  Future<void> pump(
    WidgetTester tester,
    String title, {
    double textScale = 1,
    bool action = true,
  }) => tester.pumpWidget(
    MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(textScaler: TextScaler.linear(textScale)),
        child: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 358,
              child: BrandScreenHeader(
                onBack: () {},
                center: Text(title, style: const TextStyle(fontSize: 16)),
                action: action ? const SizedBox(key: Key('action'), width: 80, height: 36) : null,
              ),
            ),
          ),
        ),
      ),
    ),
  );

  testWidgets('a short title is in the middle of the screen, whatever is beside it', (
    tester,
  ) async {
    await pump(tester, 'Send');
    expect(tester.getCenter(find.text('Send')).dx, closeTo(179, 0.5));
    await pump(tester, 'Send', action: false);
    expect(tester.getCenter(find.text('Send')).dx, closeTo(179, 0.5));
  });

  for (final scale in [1.0, 2.0]) {
    testWidgets('a long one is whole between the buttons at text size $scale', (tester) async {
      const title = 'Recovery Phrase and Keys';
      await pump(tester, title, textScale: scale);
      final rect = tester.getRect(find.text(title));
      expect(rect.left, greaterThanOrEqualTo(tester.getRect(find.byType(IconCircleButton)).right));
      expect(rect.right, lessThanOrEqualTo(tester.getRect(find.byKey(const Key('action'))).left));
      expect(tester.takeException(), isNull);
    });
  }
}
