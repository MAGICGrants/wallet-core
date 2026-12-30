import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_backup/wallet_backup.dart' show MetadataBackupService;
import 'package:wallet_backup_platform/backup_ui.dart';
import 'package:wallet_backup_platform/wallet_backup_platform.dart';
import 'package:wallet_backup_platform/src/ui/backed_up_card.dart';
import 'package:wallet_backup_platform/src/ui/backup_place_row.dart';
import 'package:wallet_ui/wallet_ui.dart' show BrandButton, BrandSwitch;
import 'package:wallet_domain/testing.dart';
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_infra/testing.dart';
import 'package:wallet_infra/wallet_infra.dart';

import 'support/fake_sync_folder.dart';

/// Settings > Backup, with the real service (no platform locations on the
/// test host): the manual backup file, and what is kept on this device.

void main() {
  setUpAll(() => MoneroSeedCodec.current = const RecordedSeedCodec());
  tearDownAll(() => MoneroSeedCodec.current = null);

  late Directory tmp;

  setUp(() async {
    SharedPreferencesService.store = MemoryPreferenceStore();
    WalletSecrets.store = MemorySecretStore();
    tmp = await Directory.systemTemp.createTemp('metadata_backup_screen_test');
    WalletAppConfig.install(WalletAppConfig.skylight, directories: FixedDirectories(tmp));
  });

  tearDown(() async {
    MetadataBackupSetup.resetForTesting();
    WalletSecrets.resetForTesting();
    await tmp.delete(recursive: true);
  });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 30; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
  }

  late MetadataBackupService service;
  late FakeSyncFolder syncFolder;
  final i18n = lookupBackupLocalizations(const Locale('en'));

  /// The copy on this device (`MetadataBackupSetup`'s local root).
  Directory localCopy() => Directory('${tmp.path}/metadata_backup_local');
  Future<bool> isEmptyDir(Directory dir) async => !await dir.exists() || await dir.list().isEmpty;

  /// Built and opened outside the fake clock, as the app does at unlock.
  Future<void> openScreen(
    WidgetTester tester, {
    Future<bool> Function()? exportFile,
    Future<Uint8List?> Function()? pickFile,
    bool enabledBefore = false,
  }) async {
    syncFolder = FakeSyncFolder();
    MetadataBackupSetup.syncFolderForTesting = syncFolder;
    service = (await tester.runAsync(() async {
      final service = MetadataBackupSetup.install(
        const MetadataBackupConfig(
          appName: 'Skylight',
          iCloudContainer: 'iCloud.org.magicgrants.test',
          exportFileStem: 'skylight-backup',
        ),
      );
      await service.open(const PolyseedSeed(raven), wallets: const []);
      if (enabledBefore) await service.setEnabled(true);
      return service;
    }))!;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: BackupLocalizations.localizationsDelegates,
        supportedLocales: BackupLocalizations.supportedLocales,
        home: MetadataBackupScreen(exportFile: exportFile, pickFile: pickFile),
      ),
    );
    await settle(tester);
  }

  /// Settles until the screen is idle again: its buttons are disabled while a
  /// save, import or delete is under way.
  Future<void> waitIdle(WidgetTester tester) async {
    bool idle() =>
        tester.widget<BrandButton>(find.widgetWithText(BrandButton, i18n.backupExport)).onPressed !=
        null;
    for (var i = 0; i < 40; i++) {
      await settle(tester);
      if (idle()) return;
    }
  }

  /// Waits for the service's queued work. A tap queues it under the test's fake
  /// clock, where it only moves on while [settle] pumps: awaiting it in runAsync
  /// hangs when any is left.
  Future<void> serviceIdle(WidgetTester tester) async {
    var done = false;
    unawaited(service.idle().then((_) => done = true));
    for (var i = 0; i < 40 && !done; i++) {
      await settle(tester);
    }
    expect(done, isTrue, reason: 'the queued work finished');
  }

  /// One contact in the address book, so turning a location on writes a file.
  Future<void> addContact(WidgetTester tester) => tester.runAsync(
    () => writeEncodedContacts([
      json.encode(const Contact(id: 'c1', name: 'Alice', addresses: {}).toJson()),
    ]),
  );

  /// The switch in the row titled [title].
  Finder switchOf(String title) => find.descendant(
    of: find.widgetWithText(BackupPlaceRow, title),
    matching: find.byType(BrandSwitch),
  );

  /// What a backup holds, shown while one is on, can push the switch out of
  /// view.
  Future<void> tapSwitch(WidgetTester tester, String title) async {
    await tester.ensureVisible(switchOf(title));
    await tester.tap(switchOf(title));
  }

  Future<void> tapText(WidgetTester tester, String text) async {
    await tester.ensureVisible(find.text(text));
    await tester.tap(find.text(text));
    await waitIdle(tester);
  }

  testWidgets('nothing on: the places, the file, the reminders, and nothing kept', (tester) async {
    await openScreen(tester);

    expect(service.enabled, isFalse);
    expect(find.textContaining(i18n.backupSeedWarningBold, findRichText: true), findsOneWidget);
    expect(find.text(i18n.backupSecurityNote), findsOneWidget);
    expect(find.text(i18n.backupLws), findsOneWidget);
    expect(find.text(i18n.backupComingSoon), findsOneWidget);
    expect(find.text(i18n.backupExport), findsOneWidget);
    expect(find.text(i18n.backupImport), findsOneWidget);
    expect(find.byType(BackedUpCard), findsNothing, reason: 'nothing is backed up');

    await tester.runAsync(service.close);
  });

  testWidgets('Android: says it restores, and does not sync between devices', (tester) async {
    MetadataBackupSetup.androidForTesting = true;
    await openScreen(tester);
    expect(
      find.text(
        'For restoring on a new phone or after reinstalling. Does not sync between devices. '
        'Not protected with Tor.',
      ),
      findsOneWidget,
    );
    await tester.runAsync(service.close);
  });

  testWidgets('sync folder: offered here, with the network drive wording on a desktop OS', (
    tester,
  ) async {
    await openScreen(tester);
    expect(find.text(i18n.backupSyncFolder), findsOneWidget);
    expect(find.text(i18n.backupSyncFolderDescriptionNas), findsOneWidget);
    expect(await tester.runAsync(MetadataBackupSetup.automaticBackupOn), isFalse);
    await tester.runAsync(service.close);
  });

  testWidgets('sync folder: on asks for the folder, and a cancelled pick leaves it off', (
    tester,
  ) async {
    await addContact(tester);
    await openScreen(tester);
    syncFolder.next = null;
    await tapSwitch(tester, i18n.backupSyncFolder);
    await waitIdle(tester);
    expect(syncFolder.picks, 1);
    expect(service.enabled, isFalse);
    expect(find.text(i18n.backupSyncFolderChange), findsNothing);

    syncFolder.next = 'Documents/Skylight Backup';
    await tapSwitch(tester, i18n.backupSyncFolder);
    await waitIdle(tester);
    expect(service.enabled, isTrue);
    expect(find.text('Documents/Skylight Backup'), findsOneWidget);
    expect(find.text(i18n.backupSyncFolderChange), findsOneWidget);
    expect(
      await tester.runAsync(MetadataBackupSetup.automaticBackupOn),
      isTrue,
      reason: 'it counts for the security checklist',
    );
    expect(syncFolder.files.folders[service.folderName], isNotEmpty, reason: 'written right away');

    await tester.runAsync(service.close);
  });

  testWidgets('Android: Android backup and the sync folder on together both get every file', (
    tester,
  ) async {
    MetadataBackupSetup.androidForTesting = true;
    await addContact(tester);
    await openScreen(tester);
    await tapSwitch(tester, i18n.backupAndroid);
    await waitIdle(tester);
    await tapSwitch(tester, i18n.backupSyncFolder);
    await waitIdle(tester);
    // A second location's first sync runs after its switch: wait for it.
    await serviceIdle(tester);
    await settle(tester);

    final folder = service.folderName!;
    final android = Directory('${tmp.path}/metadata_backup/$folder');
    final inAndroid = (await tester.runAsync(
      () async => [await for (final f in android.list()) f.uri.pathSegments.last],
    ))!;
    expect(inAndroid, isNotEmpty);
    expect(syncFolder.files.folders[folder]?.keys, unorderedEquals(inAndroid));
    expect(find.text(i18n.backupStatusUpToDate), findsNWidgets(2));

    await tester.runAsync(service.close);
  });

  testWidgets('while a place is on, the box says what the backup holds and when it was checked', (
    tester,
  ) async {
    await addContact(tester);
    await openScreen(tester);
    await tapSwitch(tester, i18n.backupSyncFolder);
    await waitIdle(tester);
    await serviceIdle(tester);
    await settle(tester);

    final box = find.byType(BackedUpCard);
    expect(box, findsOneWidget);
    expect(tester.widget<BackedUpCard>(box).contacts, 1);
    expect(tester.widget<BackedUpCard>(box).checkedAt, service.lastSync);
    expect(find.descendant(of: box, matching: find.text(i18n.backupBackedUp)), findsOneWidget);

    await tapSwitch(tester, i18n.backupSyncFolder);
    await waitIdle(tester);
    expect(box, findsNothing, reason: 'the last place off');

    await tester.runAsync(service.close);
  });

  testWidgets('sync folder: off forgets the folder and leaves its files', (tester) async {
    await addContact(tester);
    await openScreen(tester);
    await tapSwitch(tester, i18n.backupSyncFolder);
    await waitIdle(tester);
    final written = Map.of(syncFolder.files.folders[service.folderName]!);
    expect(written, isNotEmpty);

    await tapSwitch(tester, i18n.backupSyncFolder);
    await waitIdle(tester);
    expect(syncFolder.chosen, isNull);
    expect(service.enabled, isFalse, reason: 'the last location off');
    expect(syncFolder.files.folders[service.folderName], written);
    expect(await tester.runAsync(MetadataBackupSetup.automaticBackupOn), isFalse);

    await tester.runAsync(service.close);
  });

  testWidgets('sync folder: another folder chosen gets every file', (tester) async {
    await addContact(tester);
    await openScreen(tester);
    await tapSwitch(tester, i18n.backupSyncFolder);
    await waitIdle(tester);
    final folder = service.folderName!;
    final written = Map.of(syncFolder.files.folders[folder]!);

    // The new folder starts empty.
    syncFolder.files.folders.clear();
    syncFolder.next = 'Documents/Other';
    await tapText(tester, i18n.backupSyncFolderChange);
    await serviceIdle(tester);
    await waitIdle(tester);
    expect(find.text('Documents/Other'), findsOneWidget);
    expect(syncFolder.files.folders[folder]?.keys, unorderedEquals(written.keys));

    await tester.runAsync(service.close);
  });

  testWidgets('Android: a copy put back while it is off stays until deleted from its card', (
    tester,
  ) async {
    MetadataBackupSetup.androidForTesting = true;
    await openScreen(tester);
    expect(find.text(i18n.backupAndroid), findsOneWidget);
    expect(find.text(i18n.backupDeleteAndroid), findsNothing, reason: 'nothing there yet');

    // Android restored the app's files, this wallet's backup among them.
    final restored = File('${tmp.path}/metadata_backup/${service.folderName}/restored');
    await tester.runAsync(() async {
      await restored.create(recursive: true);
      await restored.writeAsBytes([1]);
    });
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: BackupLocalizations.localizationsDelegates,
        supportedLocales: BackupLocalizations.supportedLocales,
        home: const MetadataBackupScreen(),
      ),
    );
    await settle(tester);
    expect(service.enabled, isFalse, reason: 'nothing turned on, nothing read');
    expect(find.text(i18n.backupDeleteAndroid), findsOneWidget);

    await tapText(tester, i18n.backupDeleteAndroid);
    await tester.tap(find.widgetWithText(BrandButton, i18n.backupDeleteAndroid));
    await waitIdle(tester);
    expect(await tester.runAsync(restored.exists), isFalse);
    expect(find.text(i18n.backupDeleteAndroid), findsNothing);
    expect(service.enabled, isFalse);

    await tester.runAsync(service.close);
  });

  testWidgets('Android: saving a file, cancelled or not, leaves the copy it restored', (
    tester,
  ) async {
    MetadataBackupSetup.androidForTesting = true;
    var save = false;
    await openScreen(tester, exportFile: () async => save);
    final restored = File('${tmp.path}/metadata_backup/${service.folderName}/restored');
    await tester.runAsync(() async {
      await restored.create(recursive: true);
      await restored.writeAsBytes([1]);
    });

    await tapText(tester, i18n.backupExport);
    expect(service.enabled, isFalse, reason: 'the cancelled save stopped the copy it started');
    expect(await tester.runAsync(restored.exists), isTrue);

    save = true;
    await tapText(tester, i18n.backupExport);
    expect(service.enabled, isFalse, reason: 'no location on: the saved file is all that is left');
    expect(await tester.runAsync(restored.exists), isTrue, reason: 'Android backup was never on');

    await tester.runAsync(service.close);
  });

  testWidgets('Android: turning it off keeps its files and deletes only the copy here', (
    tester,
  ) async {
    MetadataBackupSetup.androidForTesting = true;
    await openScreen(tester);
    final kept = File('${tmp.path}/metadata_backup/${service.folderName}/kept');
    await tester.runAsync(() async {
      await kept.create(recursive: true);
      await kept.writeAsBytes([1]);
    });

    // On, then off.
    await tapSwitch(tester, i18n.backupAndroid);
    await waitIdle(tester);
    expect(
      await tester.runAsync(
        () => service.isLocationEnabled(MetadataBackupSetup.autoBackupLocationId),
      ),
      isTrue,
    );
    await tapSwitch(tester, i18n.backupAndroid);
    await waitIdle(tester);
    expect(
      await tester.runAsync(kept.exists),
      isTrue,
      reason: 'off stops adding, and deletes nothing of Android backup',
    );
    expect(service.enabled, isFalse, reason: 'the last location off: the copy here goes');
    expect(await tester.runAsync(() => isEmptyDir(localCopy())), isTrue);
    expect(find.text(i18n.backupDeleteAndroid), findsOneWidget);

    await tapText(tester, i18n.backupDeleteAndroid);
    await tester.tap(find.widgetWithText(BrandButton, i18n.backupDeleteAndroid));
    await waitIdle(tester);
    expect(await tester.runAsync(kept.exists), isFalse);

    await tester.runAsync(service.close);
  });

  test('saved files are named to the second, so a later save never suggests replacing one', () {
    MetadataBackupSetup.install(
      const MetadataBackupConfig(
        appName: 'Skylight',
        iCloudContainer: 'iCloud.org.magicgrants.test',
        exportFileStem: 'skylight-backup',
      ),
    );
    expect(
      MetadataBackupSetup.exportFileName(DateTime(2026, 10, 20, 9, 5, 7)),
      'skylight-backup-20261020-090507.bin',
    );
  });

  testWidgets('saving a file uses a copy for that step alone', (tester) async {
    var enabledWhileSaving = false;
    await openScreen(
      tester,
      exportFile: () async {
        enabledWhileSaving = service.enabled;
        return true;
      },
    );

    await tapText(tester, i18n.backupExport);
    expect(enabledWhileSaving, isTrue);
    expect(service.enabled, isFalse, reason: 'the saved file is all that is left');
    expect(await tester.runAsync(() => isEmptyDir(localCopy())), isTrue);
    expect(find.textContaining(i18n.backupSeedWarningBold, findRichText: true), findsOneWidget);
    expect(find.text(i18n.backupSecurityNote), findsOneWidget);

    await tester.runAsync(service.close);
  });

  testWidgets('a cancelled save leaves nothing behind', (tester) async {
    var enabledWhileSaving = false;
    await openScreen(
      tester,
      exportFile: () async {
        enabledWhileSaving = service.enabled;
        return false;
      },
    );
    expect(service.enabled, isFalse);

    await tapText(tester, i18n.backupExport);
    expect(enabledWhileSaving, isTrue);
    expect(service.enabled, isFalse);

    await tester.runAsync(service.close);
  });

  testWidgets('importing a file applies it to the address book and keeps no copy', (tester) async {
    // A file from an earlier install of the same wallet, with one contact.
    final bundle = (await tester.runAsync(() async {
      final earlier = MetadataBackupService(
        localRoot: () async => Directory('${tmp.path}/earlier'),
        observeLifecycle: false,
        readContacts: () async => [
          json.encode(const Contact(id: 'c1', name: 'Alice', addresses: {}).toJson()),
        ],
        applyContactChanges: (_) async {},
      );
      await earlier.open(const PolyseedSeed(raven), wallets: const []);
      await earlier.setEnabled(true);
      final bytes = await earlier.exportBundle();
      await earlier.close();
      SharedPreferencesService.store = MemoryPreferenceStore();
      return bytes;
    }))!;
    await openScreen(tester, pickFile: () async => bundle);
    expect(service.enabled, isFalse);

    await tapText(tester, i18n.backupImport);
    expect(service.enabled, isFalse);
    expect(await tester.runAsync(() => isEmptyDir(localCopy())), isTrue);
    final contacts = (await tester.runAsync(readEncodedContacts))!;
    expect(contacts.map((c) => (json.decode(c) as Map<String, dynamic>)['name']), ['Alice']);

    await tester.runAsync(service.close);
  });

  testWidgets(
    'a copy kept with no location on, as earlier versions did, goes on opening',
    timeout: const Timeout(Duration(seconds: 60)),
    (tester) async {
      await openScreen(tester, enabledBefore: true);
      expect(service.enabled, isFalse);
      expect(await tester.runAsync(() => isEmptyDir(localCopy())), isTrue);

      await tester.runAsync(service.close);
    },
  );

  group('Backed Up box', () {
    Future<void> show(
      WidgetTester tester,
      BackedUpCard card, {
      Locale locale = const Locale('en'),
      double textScale = 1,
    }) async {
      tester.view.physicalSize = const Size(1170, 2532);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          locale: locale,
          localizationsDelegates: BackupLocalizations.localizationsDelegates,
          supportedLocales: BackupLocalizations.supportedLocales,
          home: MediaQuery.withClampedTextScaling(
            minScaleFactor: textScale,
            maxScaleFactor: textScale,
            child: Scaffold(
              body: ListView(padding: const EdgeInsets.symmetric(horizontal: 20), children: [card]),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    BackedUpCard card({int unrecorded = 0, DateTime? now, bool saved = true}) => BackedUpCard(
      payments: 7,
      contacts: 5,
      labels: 3,
      saved: saved,
      checkedAt: DateTime(2026, 12, 7, 9, 38),
      now: now ?? DateTime(2026, 12, 7, 20),
      unrecorded: unrecorded,
    );

    testWidgets('three numbers, each read with its name, and the time on a 24-hour clock', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await show(tester, card());
      expect(find.text('Checked 09:38'), findsOneWidget);
      for (final (name, count) in [('Payments', 7), ('Contacts', 5), ('Address Labels', 3)]) {
        expect(find.bySemanticsLabel('$name\n$count'), findsOneWidget);
      }
      expect(find.textContaining('no backup record'), findsNothing);
      semantics.dispose();
    });

    testWidgets('it says backed up only once a place has it', (tester) async {
      await show(tester, card());
      expect(find.text('Backed Up'), findsOneWidget);
      expect(find.byIcon(Icons.check), findsOneWidget);
      await show(tester, card(saved: false));
      expect(find.text('Backed Up'), findsNothing);
      expect(find.byIcon(Icons.check), findsNothing);
      expect(find.text('Not Backed Up Yet'), findsOneWidget);
    });

    testWidgets('a check from another day says the day', (tester) async {
      await show(tester, card(now: DateTime(2026, 12, 9)));
      expect(find.text('Checked 7 Dec 2026'), findsOneWidget);
    });

    testWidgets('payments without a record are named in the same box', (tester) async {
      await show(tester, card(unrecorded: 2));
      expect(
        find.descendant(
          of: find.byType(BackedUpCard),
          matching: find.text(i18n.backupUnrecorded(2)),
        ),
        findsOneWidget,
      );
    });

    for (final locale in BackupLocalizations.supportedLocales) {
      for (final scale in [1.0, 1.3, 3.0]) {
        testWidgets('fits in $locale at text size $scale', (tester) async {
          await show(tester, card(unrecorded: 2), locale: locale, textScale: scale);
          expect(tester.takeException(), isNull);
          for (final count in ['7', '5', '3']) {
            expect(find.text(count), findsOneWidget);
          }
        });
      }
    }
  });
}
