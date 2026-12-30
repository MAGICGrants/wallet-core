import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_fhse/screenshots.dart';
import 'package:wallet_fhse/security_keys_ui.dart';
import 'package:wallet_infra/testing.dart';
import 'package:wallet_infra/wallet_infra.dart';
import 'package:wallet_ui/wallet_ui.dart';

/// Settings > Advanced Security with two keys set up: what each row says, and
/// what stands behind the two that change something.

class _Manager extends WalletManager {
  _Manager() : super(coins: () => const []);

  @override
  Future<({SeedSource seed, RestorePoint from})?> loadStoredSeed() async => null;
}

void main() {
  final i18n = lookupFhseLocalizations(const Locale('en'));

  setUp(() {
    SharedPreferencesService.store = MemoryPreferenceStore();
    SecurityKeysUi.install(
      SecurityKeysUiConfig(
        appName: 'Test Wallet',
        walletManagerOf: (_) => _Manager(),
        homeRoute: '/home',
        logo: (_) => const SizedBox.shrink(),
      ),
    );
    sampleSecurityKeysState = SecurityKeysState(
      available: true,
      engaged: true,
      keys: [
        SecurityKeyRecord(id: 'a', name: 'Blue', addedAt: DateTime(2026, 12, 7), serial: 28417035),
        SecurityKeyRecord(id: 'b', name: 'Spare', addedAt: DateTime(2026, 12, 7)),
      ],
    );
  });

  tearDown(() {
    sampleSecurityKeysState = null;
    SecurityKeysUi.resetForTesting();
  });

  Future<void> open(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: FhseLocalizations.localizationsDelegates,
        supportedLocales: FhseLocalizations.supportedLocales,
        home: const AdvancedSecurityScreen(),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('each box has its heading, and the keys their dates in the shared style', (
    tester,
  ) async {
    await open(tester);
    for (final heading in [
      i18n.securityKeysYourKeys,
      i18n.securityKeysLockSection,
      i18n.securityKeysManageSection,
    ]) {
      expect(find.widgetWithText(SectionHeader, heading), findsOneWidget, reason: heading);
    }
    expect(find.text('Serial 28417035 · Added 7 Dec 2026'), findsOneWidget);
    expect(find.text('Added 7 Dec 2026'), findsOneWidget);
  });

  testWidgets('the lock row explains itself; no note about locking is left outside it', (
    tester,
  ) async {
    await open(tester);
    final row = find.widgetWithText(SettingsNavTile, fullLockCopy(i18n).label);
    expect(
      find.descendant(of: row, matching: find.text(fullLockRowDescription(i18n))),
      findsOneWidget,
    );
    expect(find.textContaining(fullLockCopy(i18n).description), findsOneWidget);
    // The general advice stays at the bottom.
    expect(find.text(i18n.securityKeysSharedPhraseWarning), findsOneWidget);
  });

  test('on a phone the two lock notes are one description; on desktop there is only one', () {
    final phone = fullLockCopy(i18n, desktop: false).description;
    expect(phone, i18n.securityKeysFullLockDescription('Test Wallet'));
    expect(
      fullLockRowDescription(i18n, desktop: false),
      '$phone ${i18n.securityKeysBackgroundNote}',
    );
    expect(
      fullLockRowDescription(i18n, desktop: true),
      i18n.desktopAutoLockDescription('Test Wallet'),
    );
  });

  testWidgets('Remove a Key opens the setup only after a yes', (tester) async {
    await open(tester);
    final row = find.widgetWithText(SettingsNavTile, i18n.securityKeysRemoveTitle);
    expect(find.descendant(of: row, matching: find.byIcon(Icons.chevron_right)), findsOneWidget);
    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(find.text(i18n.securityKeysRemoveExplain), findsOneWidget);
    expect(find.widgetWithText(BrandButton, i18n.securityKeysSetupAgainTitle), findsOneWidget);

    await tester.tap(find.widgetWithText(BrandButton, i18n.securityKeysCancel));
    await tester.pumpAndSettle();
    expect(find.byType(SecurityKeySetupScreen), findsNothing);
    expect(find.text(i18n.securityKeysRemoveExplain), findsNothing);
  });

  testWidgets('Turn Off Security Keys is red, names itself on the button, and can be cancelled', (
    tester,
  ) async {
    await open(tester);
    final row = find.widgetWithText(SettingsActionTile, i18n.securityKeysTurnOff);
    expect(tester.widget<SettingsActionTile>(row).destructive, isTrue);
    await tester.ensureVisible(row);
    await tester.tap(row);
    await tester.pumpAndSettle();
    final button = tester.widget<BrandButton>(
      find.widgetWithText(BrandButton, i18n.securityKeysTurnOff),
    );
    expect(button.color, BrandColors.error);
    expect(button.variant, BrandButtonVariant.filled);

    await tester.tap(find.widgetWithText(BrandButton, i18n.securityKeysCancel));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(BrandButton, i18n.securityKeysTurnOff), findsNothing);
    expect(row, findsOneWidget, reason: 'still on');
  });
}
