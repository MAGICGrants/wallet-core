import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_infra/testing.dart';
import 'package:wallet_infra/wallet_infra.dart';

import 'fake_wallet.dart';

const _bip39 =
    'abandon abandon abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon abandon abandon abandon address';

class _Guard extends WalletPasswordGuard {
  String? kept;

  @override
  Future<String> passwordForNewWallet(SeedSource seed) async => 'from-guard';
  @override
  Future<void> keepForNewWallet(String password) async => kept = password;
  @override
  Future<bool> isEngaged() async => false;
  @override
  Future<void> walletDeleted() async => kept = null;
  @override
  Future<bool> keptUnder(String password) async => kept == password;
  @override
  Future<void> forgetKept() async => kept = null;
}

/// A coin that keeps its files in a folder, as Monero does, and may still have
/// an earlier version's single file. The keys file just holds the password.
class _FolderWallet extends FakeWallet {
  _FolderWallet() : super('XMR');

  final events = <String>[];
  Completer<void>? holdMove;
  final moving = Completer<void>();

  /// Thrown by the next opens, before anything is read.
  WalletFileException? problem;

  static Future<File> keys() async => File('${(await getAppDir()).path}/w.mox/keys');
  static Future<File> old() async => File('${(await getAppDir()).path}/w');

  @override
  Future<bool> hasExistingWallet() async =>
      await (await keys()).exists() || await (await old()).exists();

  @override
  Future<bool> needsMigration() async =>
      !await (await keys()).exists() && await (await old()).exists();

  @override
  Future<List<String>> walletPasswordFilePaths() async => [
    ...await super.walletPasswordFilePaths(),
    (await keys()).path,
  ];

  ({SeedSource seed, RestorePoint from})? storedAtOpen;

  @override
  Future<void> openWithStoredSeed({
    required String password,
    ({SeedSource seed, RestorePoint from})? stored,
  }) async {
    storedAtOpen = stored;
    if (problem case final p?) throw p;
    if (await needsMigration()) {
      events.add('move');
      if (!moving.isCompleted) moving.complete();
      await holdMove?.future;
      if (await (await old()).readAsString() != password) {
        throw const WalletFileException(WalletFileProblem.legacyUnreadable);
      }
      await write(password);
    }
    await openExisting(password: password);
  }

  Future<void> write(String password) async {
    final file = await keys();
    await file.parent.create(recursive: true);
    await file.writeAsString(password);
  }

  @override
  Future<void> openExisting({required String password}) async {
    events.add('open');
    if (await (await keys()).readAsString() != password) {
      throw const WalletFileException(WalletFileProblem.wrongPassword);
    }
    await super.openExisting(password: password);
  }

  @override
  Future<void> changeWalletPassword({required String from, required String to}) async {
    events.add('re-key');
    await super.changeWalletPassword(from: from, to: to);
    await write(to);
  }

  @override
  Future<void> rebuildFromSeed({
    required SeedSource seed,
    required RestorePoint from,
    required String password,
  }) async {
    events.add('rebuild');
    await write(password);
    await super.restoreFromSeed(seed: seed, from: from, password: password);
  }
}

/// Unlocking a wallet that is still in an earlier version's files: the order of
/// what an unlock does, what a lock may do meanwhile, and what each problem
/// with the files leads to.
void main() {
  late Directory tmp;
  late _Guard guard;

  setUpAll(() => WalletFileCrypto.kdf = const FastTestPbkdf2());
  tearDownAll(() => WalletFileCrypto.kdf = null);

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('wallet_move');
    WalletAppConfig.install(WalletAppConfig.skylight, directories: FixedDirectories(tmp));
    SharedPreferencesService.store = MemoryPreferenceStore();
    WalletSecrets.store = MemorySecretStore();
    WalletSecrets.holdsWalletPassword = true;
    guard = _Guard();
    WalletManager.passwordGuard = guard;
    AddressLabelKey.resetForTesting();
    WalletLog.sink = MemoryLogSink();
  });

  tearDown(() {
    WalletManager.passwordGuard = null;
    WalletManager.claimWalletFiles = null;
    TypedPasswordStore.instance.resetForTesting();
    AddressLabelKey.resetForTesting();
    WalletAppConfig.resetForTesting();
    SharedPreferencesService.resetForTesting();
    WalletSecrets.resetForTesting();
    WalletLog.resetForTesting();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  (WalletManager, _FolderWallet) launch() {
    final w = _FolderWallet();
    final m = WalletManager(coins: () => [w]);
    addTearDown(m.dispose);
    return (m, w);
  }

  Future<void> storeSeed(String password) => SeedStore.save(
    seed: const Bip39Seed(_bip39),
    from: RestorePoint.date(DateTime.utc(2026)),
    password: password,
  );

  /// A phone with a wallet in an earlier version's file, never upgraded for
  /// security keys.
  Future<void> oldPhone({bool seed = true}) async {
    await (await _FolderWallet.old()).writeAsString('old');
    await storeKeystoreWalletPassword('old');
    if (seed) await storeSeed('old');
  }

  Iterable<String> copies() =>
      tmp.listSync(recursive: true).map((e) => e.path).where((p) => p.contains('upgrade'));

  test('an unlock that moves the wallet leaves the security-key upgrade to the next', () async {
    await oldPhone();
    final (m, w) = launch();
    await m.openAll();
    expect(w.events, ['move', 'open']);
    expect(w.storedAtOpen!.seed.mnemonic, _bip39, reason: 'the stored seed goes along');
    expect(await readKeystoreWalletPassword(), 'old');
    expect(guard.kept, isNull);
    expect(copies(), isEmpty);

    final (m2, w2) = launch();
    await m2.openAll();
    expect(w2.events, ['open', 're-key']);
    expect(await readKeystoreWalletPassword(), 'from-guard');
    expect(await (await _FolderWallet.keys()).readAsString(), 'from-guard');
    expect(copies(), isEmpty);
  });

  test('an upgrade cut short is put back before the wallet moves', () async {
    await oldPhone();
    // Killed after the old file and the seed were under the new password.
    final old = await _FolderWallet.old();
    await GuardUpgradeFiles.backUp([await SeedStore.path(), old.path]);
    await old.writeAsString('from-guard');
    await storeSeed('from-guard');
    guard.kept = 'from-guard';

    final (m, w) = launch();
    await m.openAll();
    expect(w.isLoaded, isTrue);
    expect(w.events, ['move', 'open']);
    expect(await old.readAsString(), 'old');
    expect(await (await _FolderWallet.keys()).readAsString(), 'old');
    expect(copies(), isEmpty);
  });

  test("an upgrade cut short puts back the keys in the wallet's own folder", () async {
    await oldPhone();
    final (m, _) = launch();
    await m.openAll();
    final keys = await _FolderWallet.keys();
    await GuardUpgradeFiles.backUp([await SeedStore.path(), keys.path]);
    await keys.writeAsString('from-guard');
    guard.kept = 'from-guard';

    final (m2, w2) = launch();
    await m2.openAll();
    expect(w2.isLoaded, isTrue, reason: 'opened under the old password, then upgraded');
    expect(await readKeystoreWalletPassword(), 'from-guard');
    expect(await keys.readAsString(), 'from-guard');
    expect(copies(), isEmpty);
  });

  for (final (name, lock) in <(String, Future<void> Function(WalletManager))>[
    ('a full lock', (m) => m.fullyLock()),
    ('the spend lock', (m) => m.lockSpend()),
  ]) {
    test('$name during the move waits for it', () async {
      await oldPhone();
      final (m, w) = launch();
      w.holdMove = Completer<void>();
      final open = m.openAll();
      await w.moving.future;

      var locked = false;
      final locking = lock(m).then((_) => locked = true);
      await pumpEventQueue();
      expect(locked, isFalse);
      expect(m.hasPassword, isTrue, reason: 'the move still needs it');

      w.holdMove!.complete();
      await open;
      await locking;
      expect(m.hasPassword, isFalse);
      expect(m.openProblem, isNull);
      expect(await (await _FolderWallet.keys()).readAsString(), 'old');
    });
  }

  test('a lock before the move begins stops it', () async {
    await oldPhone();
    final (m, w) = launch();
    WalletManager.claimWalletFiles = () => m.fullyLock();
    await m.openAll();
    expect(w.events, isEmpty);
    expect(await w.needsMigration(), isTrue);
    expect(m.openProblem, isNull, reason: 'locked is no problem with the files');
  });

  group('a problem with the files', () {
    Future<(WalletManager, _FolderWallet)> openWith(
      WalletFileProblem problem, {
      bool seed = true,
    }) async {
      await storeKeystoreWalletPassword('pw');
      guard.kept = 'pw';
      if (seed) await storeSeed('pw');
      final (m, w) = launch();
      await w.write('pw');
      w.problem = WalletFileException(problem);
      await m.openAll();
      return (m, w);
    }

    for (final problem in WalletFileProblem.values) {
      final rebuilds = {WalletFileProblem.damaged, WalletFileProblem.missing}.contains(problem);
      test(
        '$problem ${rebuilds ? 'is rebuilt from the stored seed' : 'changes nothing'}',
        () async {
          final (m, w) = await openWith(problem);
          expect(w.events, rebuilds ? ['rebuild'] : isEmpty);
          expect(w.deleteFileCount, 0);
          expect(m.openProblem?.problem, rebuilds ? isNull : problem);
          expect(m.openProblemFor('xmr')?.problem, rebuilds ? isNull : problem);
        },
      );
    }

    test('without a stored seed nothing is rebuilt either', () async {
      final (m, w) = await openWith(WalletFileProblem.damaged, seed: false);
      expect(w.events, isEmpty);
      expect(m.openProblem!.problem.offersRestore, isTrue);
    });

    test('a stored seed under another password rebuilds nothing', () async {
      await storeKeystoreWalletPassword('pw');
      await storeSeed('another');
      final (m, w) = launch();
      await m.openAll();
      expect(w.events, isEmpty);
      expect(m.openProblem?.problem, WalletFileProblem.missing);
    });

    test('it is gone once the wallet opens', () async {
      final (m, w) = await openWith(WalletFileProblem.io);
      w.problem = null;
      await m.unlockSpend();
      expect(w.isLoaded, isTrue);
      expect(m.openProblem, isNull);
    });
  });

  group('a typed password nothing stored can prove', () {
    setUp(() {
      WalletSecrets.holdsWalletPassword = false;
      WalletManager.passwordGuard = null;
    });

    test('is wrong when the old files do not open, and right when they do', () async {
      await (await _FolderWallet.old()).writeAsString('typed');
      await WalletCacheStore.save('XMR', {'cachedUnlockedBalanceUnits': '5'}, 'typed');
      final (m, w) = launch();

      expect(await m.unlockWithTypedPassword('typo'), isFalse);
      expect((m.hasPassword, w.isLoaded), (false, false));
      expect(TypedPasswordStore.instance.typedPassword, isNull);
      expect(await w.needsMigration(), isTrue);

      w.setConnection(address: 'a:1', proxyPort: '', useTor: false);
      expect(await m.unlockWithTypedPassword('typed'), isTrue);
      expect((m.hasPassword, w.isLoaded), (true, true));
      expect(
        w.totalBalanceBaseUnits,
        BigInt.from(5),
        reason: 'the wrong password did not leave an empty cache behind',
      );

      // App Lock asks again later, with the wallet open.
      expect(await m.checkTypedPassword('typo'), isFalse);
      expect(await m.checkTypedPassword('typed'), isTrue);
    });

    test('the same once the wallet has moved', () async {
      final (m, w) = launch();
      await w.write('typed');
      expect(await m.unlockWithTypedPassword('typo'), isFalse);
      expect(await m.unlockWithTypedPassword('typed'), isTrue);
    });

    test('files that will not say are not a wrong password', () async {
      final (m, w) = launch();
      await w.write('typed');
      w.problem = const WalletFileException(WalletFileProblem.newer);
      await expectLater(m.unlockWithTypedPassword('typed'), throwsA(isA<WalletFileException>()));
      expect(m.hasPassword, isFalse);
      expect(m.openProblem?.problem, WalletFileProblem.newer);
    });
  });
}
