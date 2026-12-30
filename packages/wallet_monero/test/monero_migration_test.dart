import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_domain/testing.dart';
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_infra/testing.dart';
import 'package:wallet_infra/wallet_infra.dart';
import 'package:wallet_monero/wallet_monero.dart';

const _polyseed =
    'raven tail swear infant grief assist regular lamp duck valid someone little harsh '
    'puppy airport language';
const _bip39 =
    'abandon abandon abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon about';

/// The root [SeedPurpose.walletFiles] gives [_bip39] in Spice, pinned in
/// wallet_domain.
const _bip39Root = '0554bb6687971e7a8de64c688a8f4d7429e595d20adabd5e6b01c5fef877f2f7';

final _payee = '8${'A' * 94}';

/// Moving a wallet over from an earlier version's files, through the wallet
/// manager as the app does it: what the backend is handed, what the user is
/// told afterwards, and what is on disk if the app is killed on the way.
///
/// The files are real, in [FakeMoneroBackend]'s stand-ins. Reading the true old
/// formats is the native library's, and tested there.
void main() {
  late Directory tmp;
  late FakeMoneroBackend backend;

  setUpAll(() {
    WalletFileCrypto.kdf = const FastTestPbkdf2();
    MoneroSeedCodec.current = const RecordedSeedCodec();
  });
  tearDownAll(() {
    WalletFileCrypto.kdf = null;
    MoneroSeedCodec.current = null;
  });

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('monero_migration');
    SharedPreferencesService.store = MemoryPreferenceStore();
    syncFrequencyPlatform = 'android';
    await saveSyncFrequency(SyncFrequency.off);
    WalletSecrets.store = MemorySecretStore();
    WalletSecrets.holdsWalletPassword = true;
    WalletAppConfig.install(WalletAppConfig.skylight, directories: FixedDirectories(tmp));
    useTestCaBundle();
    AddressLabelKey.resetForTesting();
    WalletLog.sink = MemoryLogSink();
    backend = FakeMoneroBackend(onDisk: true);
  });

  tearDown(() {
    syncFrequencyPlatform = Platform.operatingSystem;
    WalletManager.passwordGuard = null;
    WalletManager.atStep = null;
    TypedPasswordStore.instance.resetForTesting();
    AddressLabelKey.resetForTesting();
    WalletAppConfig.resetForTesting();
    CaBundle.resetForTesting();
    SharedPreferencesService.resetForTesting();
    WalletSecrets.resetForTesting();
    WalletLog.resetForTesting();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  String path() => '${tmp.path}/mywallet';

  List<String> names() => [for (final e in tmp.listSync()) e.path.split('/').last]..sort();

  (WalletManager, MoneroWallet) launch({String appVersion = '3.0.0'}) {
    final w = MoneroWallet(backend: backend, appVersion: appVersion);
    final m = WalletManager(coins: () => [w]);
    addTearDown(m.dispose);
    return (m, w);
  }

  Future<void> saveConnection(String type) async {
    final w = MoneroWallet(backend: backend);
    w.setConnection(
      address: type == 'node' ? 'node.example.com:18081' : 'lws.example.com:18090',
      proxyPort: '',
      useTor: false,
      connectionType: type,
    );
    await w.persistCurrentConnection();
    w.dispose();
  }

  void oldFile(
    MoneroManagerKind kind, {
    String password = 'pw',
    String mnemonic = _polyseed,
    int? total,
    int notSent = 0,
    int otherAccounts = 0,
  }) => FakeMoneroBackend.writeLegacyWallet(
    path(),
    kind: kind,
    password: password,
    mnemonic: mnemonic,
    total: total == null ? null : BigInt.from(total),
    notSent: BigInt.from(notSent),
    otherAccounts: BigInt.from(otherAccounts),
  );

  TxDetails old(
    String hash, {
    int direction = 0,
    int amount = 100,
    int height = 3000000,
    String key = '',
  }) => TxDetails(
    index: null,
    direction: direction,
    hash: hash,
    amountBaseUnits: BigInt.from(amount),
    feeBaseUnits: BigInt.from(direction == txDirectionOutgoing ? 3 : 0),
    recipients: direction == txDirectionOutgoing
        ? [TxRecipient(_payee, BigInt.from(amount))]
        : const [],
    accountIndex: 0,
    subaddrIndexList: const [0],
    timestamp: 1700000000,
    height: height,
    confirmations: height > 0 ? 100 : 0,
    key: key,
  );

  Future<void> oldCache(List<TxDetails> history, {required int total}) =>
      WalletCacheStore.save('XMR', {
        'cachedUnlockedBalanceUnits': '$total',
        'cachedTotalBalanceUnits': '$total',
        'cachedTxHistory': jsonEncode([for (final tx in history) tx.toJson()]),
      }, 'pw');

  NativeTxInfo now(String hash, {int direction = 0, int amount = 100}) => NativeTxInfo(
    direction: direction,
    hash: hash,
    amount: BigInt.from(amount),
    fee: BigInt.from(direction == txDirectionOutgoing ? 3 : 0),
    timestamp: 1700000000,
    blockHeight: 3000000,
    confirmations: 100,
    subaddrAccount: 0,
    subaddrIndex: '0',
    isPending: false,
    isFailed: false,
    paymentId: '',
    txKey: '',
  );

  /// The wallet as the first full sync finds it.
  void synced(List<NativeTxInfo> history, {required int total}) {
    backend.synchronizedValue = true;
    backend.transactions = history;
    backend.balanceValue = BigInt.from(total);
    backend.unlockedBalanceValue = BigInt.from(total);
  }

  Future<void> phone({bool seed = true}) async {
    await storeKeystoreWalletPassword('pw');
    if (seed) {
      await SeedStore.save(
        seed: const PolyseedSeed(_polyseed),
        from: const RestorePoint.height(2900000),
        password: 'pw',
      );
    }
  }

  group('what the backend is handed', () {
    test('the stored seed, the settings, and what the cache knows', () async {
      await phone();
      await saveConnection('node');
      oldFile(MoneroManagerKind.node, total: 397);
      await SharedPreferencesService.set<int>('walletRestoreHeight', 2800000);
      await SharedPreferencesService.set<int>('unusedSubaddressIndex', 9);
      await oldCache([
        old('in', amount: 500),
        old('out', direction: txDirectionOutgoing, key: 'the-key'),
        old('pooled', height: -1),
      ], total: 397);

      final (m, w) = launch();
      expect(await m.startUp(), isTrue);
      expect(await m.migrationDue(), isTrue);
      await m.openAll();
      expect(w.isLoaded, isTrue);

      final move = backend.migrations.single;
      expect((move.path, move.password, move.kind), (path(), 'pw', MoneroManagerKind.node));
      expect(move.seed!.kind, 'polyseed');
      expect(move.seed!.phrase, _polyseed);
      expect(move.seed!.bip39Root, isNull);
      expect(move.seed!.restoreHeight, 2900000);
      final known = move.known;
      expect((known.restoreHeight, known.highestSubaddress), (2800000, 9));
      expect((known.appVersion, known.oldTotal), ('3.0.0', BigInt.from(397)));
      expect(known.oldTxs, [
        (hash: 'in', height: 3000000),
        (hash: 'out', height: 3000000),
        (hash: 'pooled', height: null),
      ]);
      final send = known.sends.single;
      expect((send.hash, send.txKey, send.fee), ('out', 'the-key', BigInt.from(3)));
      expect(send.destinations, [(address: _payee, amount: BigInt.from(100))]);

      expect(await m.migrationDue(), isFalse);
      expect(File('${path()}_node.keys').existsSync(), isTrue, reason: 'the old files stay');
    });

    test('a BIP39 phrase as its 25 words, with the root of the files', () async {
      WalletAppConfig.install(WalletAppConfig.spice, directories: FixedDirectories(tmp));
      await storeKeystoreWalletPassword('pw');
      await SeedStore.save(
        seed: const Bip39Seed(_bip39),
        from: RestorePoint.date(DateTime.utc(2026)),
        password: 'pw',
      );
      final words = getLegacySeedFromBip39(_bip39);
      FakeMoneroBackend.writeLegacyWallet(
        '${path()}_xmr',
        kind: MoneroManagerKind.lws,
        password: 'pw',
        mnemonic: words,
      );
      final (m, w) = launch();
      await m.openAll();
      expect(w.isLoaded, isTrue);
      final seed = backend.migrations.single.seed!;
      expect((seed.kind, seed.phrase, seed.bip39Root), ('bip39', words, _bip39Root));
      expect(seed.restoreHeight, greaterThan(3000000));
    });

    test('a height nobody recorded is not a 0, unless the phrase says so', () async {
      await storeKeystoreWalletPassword('pw');
      const words =
          'sequence atlas unveil summon pebbles tuesday beer rudely snake rockets '
          'different fuselage woven tagged bested dented pastry unusual sober '
          'hidden ritual older okay dolphin okay';
      oldFile(MoneroManagerKind.lws, mnemonic: words);
      await SharedPreferencesService.set<int>('walletRestoreHeight', 0);
      for (final (from, height) in [
        (const RestorePoint.seedBirthday(), null),
        (const RestorePoint.height(0), 0),
      ]) {
        await SeedStore.save(seed: const MoneroLegacySeed(words), from: from, password: 'pw');
        final (m, _) = launch();
        await m.openAll();
        expect(backend.migrations.last.seed!.restoreHeight, height);
        expect(backend.migrations.last.known.restoreHeight, isNull);
        Directory('${path()}.mox').deleteSync(recursive: true);
      }
    });
  });

  group('which old files', () {
    test('no stored seed: the wallet comes from its file alone', () async {
      await phone(seed: false);
      oldFile(MoneroManagerKind.lws);
      final (m, w) = launch();
      await m.openAll();
      expect(backend.migrations.single.seed, isNull);
      expect(w.isLoaded, isTrue);
      expect(await w.readPolyseed(), _polyseed);
    });

    test('none that opens, and no stored seed: nothing changes', () async {
      await phone(seed: false);
      oldFile(MoneroManagerKind.lws, password: 'another');
      final (m, _) = launch();
      await m.openAll();
      expect(m.openProblem?.problem, WalletFileProblem.legacyUnreadable);
      expect(names(), ['mywallet']);
    });

    test('none that opens, with a stored seed: made from the seed', () async {
      await phone();
      oldFile(MoneroManagerKind.lws, password: 'another');
      final (m, w) = launch();
      await m.openAll();
      expect(w.isLoaded, isTrue);
      expect(await w.readPolyseed(), _polyseed);
      expect(File(path()).existsSync(), isTrue);
    });

    test('another wallet than the stored seed: stopped, and nothing changes', () async {
      await phone();
      oldFile(MoneroManagerKind.lws, mnemonic: 'someone else');
      final before = names();
      final (m, w) = launch();
      await m.openAll();
      expect(w.isLoaded, isFalse);
      expect(m.openProblem?.problem, WalletFileProblem.mismatch);
      expect(names(), before);
      expect(backend.polyseedRestores, isEmpty, reason: 'not rebuilt from the seed either');
    });
  });

  test('until a light-wallet server answers, the last figures there were stand', () async {
    await phone();
    await saveConnection('lws');
    oldFile(MoneroManagerKind.lws, total: 5);
    await oldCache([old('in', amount: 5)], total: 5);
    backend.openNotesValue = {MoneroOpenNote.neverSynced};
    // Nothing answers, and a wallet nothing has answered knows of no coins.
    backend.connectToDaemonResult = false;
    final (m, w) = launch();
    await m.openAll();
    await w.load();
    expect(w.totalBalanceBaseUnits, BigInt.from(5));
    expect(w.txHistory.single.hash, 'in');

    backend.connectToDaemonResult = true;
    backend.synchronizedValue = true;
    await w.load();
    expect(w.openNotes, isEmpty);
    expect(w.totalBalanceBaseUnits, isNot(BigInt.from(5)), reason: "the wallet's own now");
  });

  test('killed at any step, the next unlock has the wallet whole', () async {
    for (var step = 0; ; step++) {
      await phone();
      oldFile(MoneroManagerKind.lws, total: 5);
      await oldCache([old('in', amount: 5)], total: 5);
      final oldBytes = File(path()).readAsStringSync();

      final killed = Completer<bool>();
      var at = 0;
      backend.atStep = (_) async {
        if (at++ != step) return;
        killed.complete(true);
        await Completer<void>().future;
      };
      final (m, _) = launch();
      unawaited(m.openAll().then((_) => killed.isCompleted ? null : killed.complete(false)));
      final wasKilled = await killed.future;
      backend.atStep = null;

      final (next, w) = launch();
      expect(await next.startUp(), isTrue);
      await next.openAll();
      expect(w.isLoaded, isTrue, reason: 'step $step');
      expect(await w.readPolyseed(), _polyseed);
      expect(File(path()).readAsStringSync(), oldBytes, reason: 'an old file is never written to');
      expect(backend.migrations.last.known.oldTotal, BigInt.from(5));

      await next.deleteAll();
      expect(names(), isEmpty);
      if (!wasKilled) {
        expect(step, greaterThan(2));
        break;
      }
    }
  });

  group('after the first full sync', () {
    Future<(WalletManager, MoneroWallet)> moved({
      int notSent = 0,
      int otherAccounts = 0,
      bool otherModeUnusable = false,
    }) async {
      await phone();
      await saveConnection('lws');
      oldFile(MoneroManagerKind.lws, total: 500, notSent: notSent, otherAccounts: otherAccounts);
      if (otherModeUnusable) oldFile(MoneroManagerKind.node, password: 'stale');
      await oldCache([old('in', amount: 500)], total: 500);
      final (m, w) = launch();
      await m.openAll();
      expect(w.pendingMigration, isNull, reason: 'nothing to compare before a sync');
      expect(w.oldFilesSettled, isFalse);
      return (m, w);
    }

    /// The first full sync, after which the backend finds the totals [matched].
    Future<void> sync(MoneroWallet w, {bool? matched = true, int total = 500}) async {
      synced([now('in', amount: 500)], total: total);
      backend.compareTotals(path(), matched);
      await w.load();
    }

    for (final matched in [true, null]) {
      test('a total ${matched == true ? 'that is the same' : 'with nothing to compare'} '
          'is accepted by itself', () async {
        final (_, w) = await moved();
        await sync(w, matched: matched);
        expect(w.pendingMigration, isNull);
        expect(w.oldFilesSettled, isTrue);
        expect(backend.countOf('acceptMigration'), 1);
      });
    }

    test('another total is for the user, until they accept it', () async {
      final (_, w) = await moved();
      await sync(w, matched: false, total: 499);
      final notice = w.pendingMigration!;
      expect((notice.oldTotal, w.totalBalanceBaseUnits), (BigInt.from(500), BigInt.from(499)));
      expect(notice.matched, isFalse);
      expect(backend.called('acceptMigration'), isFalse);
      expect(await w.dropOldFiles(), isFalse);

      // Still there at the next launch.
      final (m2, w2) = launch();
      await m2.openAll();
      expect(w2.pendingMigration, isNull);
      await w2.load();
      expect(w2.pendingMigration, isNotNull);

      await w2.acceptMigration();
      expect((w2.pendingMigration, w2.oldFilesSettled), (null, true));
      final (m3, w3) = launch();
      await m3.openAll();
      await w3.load();
      expect(w3.pendingMigration, isNull);
    });

    test('a total that is right after all, once more has synced, is accepted then', () async {
      final (_, w) = await moved();
      await sync(w, matched: false);
      expect(w.pendingMigration, isNotNull);
      await sync(w);
      expect((w.pendingMigration, w.oldFilesSettled), (null, true));
    });

    for (final (name, move, check)
        in <
          (String, Future<(WalletManager, MoneroWallet)> Function(), bool Function(WalletMigration))
        >[
          ('coins it cannot send', () => moved(notSent: 7), (n) => n.notSent == BigInt.from(7)),
          (
            'coins in other accounts',
            () => moved(otherAccounts: 8),
            (n) => n.otherAccounts == BigInt.from(8),
          ),
          (
            'a file it did not use',
            () => moved(otherModeUnusable: true),
            (n) => n.unusedFiles.single == 'mywallet_node.keys',
          ),
        ]) {
      test('the right total, or none, with $name is for the user too', () async {
        final (_, w) = await move();
        for (final matched in [true, null]) {
          await sync(w, matched: matched);
          expect(check(w.pendingMigration!), isTrue);
          expect(w.oldFilesSettled, isFalse);
        }
      });
    }

    test('nothing is compared while the server is not reached or still scanning', () async {
      final (_, w) = await moved();
      backend.synchronizedValue = false;
      await w.load();
      expect((w.pendingMigration, w.oldFilesSettled), (null, false));
    });

    test('the old files are asked to be tidied once a launch, once accepted', () async {
      final (_, w) = await moved(otherModeUnusable: true);
      synced([now('in', amount: 500)], total: 500);
      await w.load();
      expect(backend.tidies, isEmpty);
      await w.acceptMigration();
      await w.load();
      await w.load();
      expect(backend.tidies, [(appVersion: '3.0.0', now: false)]);
      expect(File(path()).existsSync(), isTrue, reason: 'not their time yet');

      backend.tidyDue = true;
      final (m2, w2) = launch(appVersion: '3.1.0');
      await m2.openAll();
      await w2.load();
      expect(backend.tidies.last, (appVersion: '3.1.0', now: false));
      expect(File(path()).existsSync(), isFalse);
      expect(File('${path()}_node.keys').existsSync(), isTrue, reason: 'one not used stays');
    });
  });

  group('a typed password nothing else can prove', () {
    setUp(() => WalletSecrets.holdsWalletPassword = false);

    test('is the one the old files open with', () async {
      oldFile(MoneroManagerKind.lws);
      final (m, w) = launch();
      expect(await m.unlockWithTypedPassword('typo'), isFalse);
      expect(names(), ['mywallet']);
      expect(await m.unlockWithTypedPassword('pw'), isTrue);
      expect(w.isLoaded, isTrue);
    });

    test('security keys wait for the move to be settled, then take the old files away', () async {
      await saveConnection('lws');
      oldFile(MoneroManagerKind.lws, total: 500);
      final (m, w) = launch();
      expect(await m.unlockWithTypedPassword('pw'), isTrue);
      expect(m.oldFilesAllowSecurityKeys, isFalse);
      expect(await m.dropOldFilesForSecurityKeys(), isFalse);
      expect(File(path()).existsSync(), isTrue);

      synced([], total: 500);
      await w.load();
      await w.acceptMigration();
      expect(m.oldFilesAllowSecurityKeys, isTrue);
      expect(await m.dropOldFilesForSecurityKeys(), isTrue);
      expect(File(path()).existsSync(), isFalse, reason: 'the typed password opens it by itself');
      // A set-up that failed after this is run again.
      expect(m.oldFilesAllowSecurityKeys, isTrue);
      expect(await m.dropOldFilesForSecurityKeys(), isTrue);
    });
  });

  test('old files count as needed until the open wallet says otherwise', () async {
    await phone();
    final (m, w) = launch();
    expect(w.oldFilesSettled, isFalse, reason: 'not open');
    expect(await w.dropOldFiles(), isFalse);
    await m.openAll();
    expect(w.oldFilesSettled, isTrue, reason: 'made here, from the stored seed');
    expect(await w.dropOldFiles(), isTrue);
    final (m2, w2) = launch();
    await m2.openAll();
    expect(w2.oldFilesSettled, isTrue, reason: 'opened, and moved over from nothing');
  });

  test('coins that cannot be sent are known from the open on', () async {
    await phone();
    oldFile(MoneroManagerKind.lws);
    backend.notSentValue = BigInt.from(42);
    final (m, w) = launch();
    await m.openAll();
    expect(w.unsendableBaseUnits, BigInt.from(42));
    await m.fullyLock();
    expect(w.unsendableBaseUnits, BigInt.zero);
  });

  test('starting over an old file that does not open leaves it, and never moves it', () async {
    await phone(seed: false);
    oldFile(MoneroManagerKind.lws, password: 'another');
    final (m, w) = launch();
    await m.openAll();
    expect(m.openProblem, isNotNull);

    await m.restoreAll(
      seed: const PolyseedSeed(_polyseed),
      from: const RestorePoint.height(2900000),
      startOver: true,
    );
    expect(w.isLoaded, isTrue);
    expect(m.openProblem, isNull);
    expect(File(path()).existsSync(), isTrue);

    backend.migrations.clear();
    final (m2, w2) = launch();
    expect(await m2.startUp(), isTrue);
    await m2.openAll();
    expect(w2.isLoaded, isTrue);
    expect(backend.migrations, isEmpty, reason: 'a wallet of this version is what there is');
  });

  test('a security-key upgrade cut short puts the keys back, and the wallet opens', () async {
    await phone();
    oldFile(MoneroManagerKind.lws);
    final (m, w) = launch();
    await m.openAll();
    final files = [await SeedStore.path(), ...await w.walletPasswordFilePaths()];
    await m.fullyLock();

    await GuardUpgradeFiles.backUp(files);
    expect(File('${path()}.mox/keys.upgrade-bak').existsSync(), isTrue);
    final keys = File('${path()}.mox/keys');
    keys.writeAsStringSync(keys.readAsStringSync().replaceFirst('"pw"', '"new"'));

    final (next, w2) = launch();
    await next.openAll();
    expect(w2.isLoaded, isTrue);
    expect(File('${path()}.mox/keys.upgrade-bak').existsSync(), isFalse);
  });

  test('delete takes the old files, the new ones, and those set aside', () async {
    await phone();
    oldFile(MoneroManagerKind.lws);
    oldFile(MoneroManagerKind.node);
    final (m, _) = launch();
    await m.openAll();
    await m.restoreAll(
      seed: const PolyseedSeed(_polyseed),
      from: const RestorePoint.height(1),
      startOver: true,
    );
    expect(names().where((n) => n.startsWith('mywallet.mox.aside-')), hasLength(1));
    await m.deleteAll();
    expect(names(), isEmpty);
    expect(await launch().$1.startUp(), isFalse);
  });

  test('damaged keys are rebuilt from the stored seed, and only then', () async {
    await phone();
    final (m, _) = launch();
    await m.openAll();
    final keys = File('${path()}.mox/keys')..writeAsStringSync('damaged');

    final (m2, w2) = launch();
    await m2.openAll();
    expect(w2.isLoaded, isTrue);
    expect(backend.polyseedRestores.last.replace, isTrue);

    keys.writeAsStringSync('damaged');
    await SeedStore.delete();
    backend.polyseedRestores.clear();
    final (m3, w3) = launch();
    await m3.openAll();
    expect(w3.isLoaded, isFalse);
    expect(m3.openProblem?.problem, WalletFileProblem.damaged);
    expect(backend.polyseedRestores, isEmpty);
    expect(keys.readAsStringSync(), 'damaged');
  });
}
