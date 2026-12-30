import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:wallet_ui/wallet_ui.dart';

void main() {
  setUpAll(() => initializeDateFormatting('en'));
  setUp(() => debugIsDesktopModalOverride = false);
  tearDown(() => debugIsDesktopModalOverride = null);

  bool enabled(WidgetTester tester, String button) =>
      tester.widget<BrandButton>(find.widgetWithText(BrandButton, button)).onPressed != null;

  testWidgets('Wallet Setup: Continue is off until one is picked, and goes where it says', (
    tester,
  ) async {
    final went = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: CreateWalletView(
          labels: const CreateWalletLabels(
            title: 'Wallet Setup',
            subtitle: 'Which one?',
            createNew: 'Create New Wallet',
            createNewDesc: 'A new phrase.',
            restore: 'Restore Existing Wallet',
            restoreDesc: 'One you have.',
            continueText: 'Continue',
          ),
          stepCount: 4,
          stepIndex: 2,
          onCreateNew: () => went.add('new'),
          onRestore: () => went.add('restore'),
        ),
      ),
    );
    expect(enabled(tester, 'Continue'), isFalse);
    await tester.tap(find.text('Restore Existing Wallet'));
    await tester.pump();
    expect(went, isEmpty, reason: 'picking is not going');
    await tester.tap(find.text('Continue'));
    await tester.tap(find.text('Create New Wallet'));
    await tester.pump();
    await tester.tap(find.text('Continue'));
    expect(went, ['restore', 'new']);
  });

  group('Scan From', () {
    ({DateTime? date})? result;

    Future<void> open(WidgetTester tester, {DateTime? initial}) async {
      result = null;
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [WalletUiLocalizations.delegate],
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () async => result = await showScanFromSheet(
                context: context,
                initial: initial,
                labels: const ScanFromSheetLabels(
                  title: 'When?',
                  description: 'About the first month.',
                  pickMonth: 'Pick a Month',
                  notSure: "I'm Not Sure",
                  notSureDesc: 'Scan everything.',
                  done: 'Done',
                  locale: 'en',
                ),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
    }

    Future<void> pick(WidgetTester tester, String box, String value) async {
      // The label lies over the box, which takes the tap.
      await tester.tap(find.text(box), warnIfMissed: false);
      await tester.pumpAndSettle();
      await tester.tap(find.text(value).last);
      await tester.pumpAndSettle();
    }

    testWidgets('opens on "not sure", with Done ready: nothing is skipped unasked', (tester) async {
      await open(tester);
      expect(find.text('Month'), findsNothing);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(result, isNotNull);
      expect(result!.date, isNull);
    });

    testWidgets('a month starts empty, and Done waits for both parts', (tester) async {
      await open(tester);
      await tester.tap(find.text('Pick a Month'));
      await tester.pumpAndSettle();
      expect(enabled(tester, 'Done'), isFalse);
      await pick(tester, 'Month', 'March');
      expect(enabled(tester, 'Done'), isFalse);
      await pick(tester, 'Year', '${DateTime.now().year}');
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(result!.date, DateTime(DateTime.now().year, 3));
    });

    testWidgets('a month picked before is still there', (tester) async {
      await open(tester, initial: DateTime(2021, 5));
      expect(find.text('May'), findsOneWidget);
      expect(find.text('2021'), findsOneWidget);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(result!.date, DateTime(2021, 5));
    });
  });

  testWidgets("a settings row's value goes below its name when they do not fit side by side", (
    tester,
  ) async {
    Future<void> pump(double scale) => tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(textScaler: TextScaler.linear(scale)),
          child: Center(
            child: SizedBox(
              width: 358,
              child: SettingsGroup(
                label: 'General',
                icon: HeadingIcons.general,
                tiles: [
                  SettingsNavTile(title: 'Theme', value: 'System', onTap: () {}),
                  SettingsNavTile(title: 'Language', onTap: () {}),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await pump(1);
    final name = tester.getRect(find.text('Theme'));
    final value = tester.getRect(find.text('System'));
    expect(value.center.dy, moreOrLessEquals(name.center.dy, epsilon: 1));
    expect(value.left, greaterThan(name.right));

    await pump(3);
    expect(tester.takeException(), isNull);
    expect(
      tester.getRect(find.text('System')).top,
      greaterThanOrEqualTo(tester.getRect(find.text('Theme')).bottom),
    );
    expect(find.byIcon(Icons.chevron_right), findsNWidgets(2));
  });
}
