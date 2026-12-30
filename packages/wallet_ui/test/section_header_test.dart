import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_ui/wallet_ui.dart';

/// What sits beside a heading goes under it before the heading would break.
void main() {
  testWidgets('beside the heading where it fits, else under it', (tester) async {
    Future<void> pump(double width) => tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: width,
              child: const SectionHeader(
                label: 'Subaddresses',
                icon: Icons.sell_outlined,
                trailing: SizedBox(key: Key('beside'), width: 120, height: 32),
              ),
            ),
          ),
        ),
      ),
    );
    final heading = find.text('Subaddresses');
    final beside = find.byKey(const Key('beside'));

    await pump(400);
    expect(tester.getRect(beside).right, 400);
    expect(tester.getCenter(beside).dy, closeTo(tester.getCenter(heading).dy, 1));
    final oneLine = tester.getSize(heading).height;

    await pump(300);
    expect(tester.getRect(beside).top, greaterThan(tester.getRect(heading).bottom));
    expect(tester.getSize(heading).height, oneLine);
  });
}
