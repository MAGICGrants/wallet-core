import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_ui/wallet_ui.dart';

/// History's filter panels sit above the list with no scroll of their own, so
/// Done has to stay on screen however much is above it.
void main() {
  Future<void> pump(WidgetTester tester, Widget child, {double textScale = 1}) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(
            size: const Size(390, 844),
            textScaler: TextScaler.linear(textScale),
          ),
          child: Scaffold(
            body: Column(
              children: [
                child,
                const Text('Done'),
                const Expanded(child: SizedBox()),
              ],
            ),
          ),
        ),
      ),
    );
  }

  testWidgets('thirty labeled addresses scroll, with Done still under them', (tester) async {
    await pump(
      tester,
      FilterPanelBody(
        child: Column(
          children: [for (var i = 0; i < 30; i++) SizedBox(height: 48, child: Text('Label $i'))],
        ),
      ),
    );
    expect(tester.takeException(), isNull);
    expect(find.text('Done').hitTestable(), findsOneWidget);
    await tester.scrollUntilVisible(find.text('Label 29'), 200);
    expect(find.text('Label 29').hitTestable(), findsOneWidget);
  });

  testWidgets('a short panel is as high as what it holds', (tester) async {
    await pump(tester, const FilterPanelBody(child: SizedBox(height: 120)));
    expect(tester.getSize(find.byType(FilterPanelBody)).height, 120);
  });

  testWidgets('the buttons go under the label when they do not fit beside it', (tester) async {
    Widget row() => Padding(
      padding: const EdgeInsets.symmetric(horizontal: 46),
      child: EmptyAddressRow(
        mark: const SizedBox(width: 30, height: 30),
        label: const Text('Any', key: Key('label')),
        buttons: [
          for (final label in ['Paste', 'Scan'])
            MiniActionButton(icon: Icons.add, label: label, onTap: () {}),
        ],
      ),
    );
    double under() => tester.getTopLeft(find.text('Paste')).dy;
    double label() => tester.getBottomLeft(find.byKey(const Key('label'))).dy;

    await pump(tester, row());
    expect(under(), lessThan(label()));
    await pump(tester, row(), textScale: 2);
    expect(under(), greaterThan(label()));
    expect(tester.takeException(), isNull);
  });
}
