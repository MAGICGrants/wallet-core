import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_infra/testing.dart';
import 'package:wallet_infra/wallet_infra.dart';

import 'fake_wallet.dart';

const _oldSeed =
    'abandon abandon abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon abandon abandon abandon address';
const _newSeed = 'zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo wrong';

/// A guard whose password for a wallet is made from its seed, as `wallet_fhse`'s
/// is, and whose record is just that password, in a file.
class _Guard extends WalletPasswordGuard {
  static Future<File> _record() async => File('${(await getAppDir()).path}/guard_record');

  static String passwordFor(SeedSource seed) => 'root of ${seed.mnemonic.split(' ').first}';

  @override
  Future<String> passwordForNewWallet(SeedSource seed) async => passwordFor(seed);
  @override
  Future<void> keepForNewWallet(String password) async =>
      writeStringAtomic(await _record(), password);
  @override
  Future<bool> isEngaged() async => false;
  @override
  Future<void> walletDeleted() => forgetKept();
  @override
  Future<bool> keptUnder(String password) async {
    final file = await _record();
    return await file.exists() && await file.readAsString() == password;
  }

  @override
  Future<void> forgetKept() async {
    final file = await _record();
    if (await file.exists()) await file.delete();
  }
}

/// A coin with one real file, which holds the phrase it was made from under the
/// wallet password and opens with nothing else. Says what is wrong with it as
/// Monero's library does.
class _DiskWallet extends FakeWallet {
  _DiskWallet(super.symbol);

  /// Thrown by the next restores, before anything is written.
  Object? restoreError;

  /// The phrase the open wallet holds.
  String? phrase;

  Future<File> file() async => File('${(await getAppDir()).path}/${symbol.toLowerCase()}_keys');

  @override
  Future<bool> hasExistingWallet() async => (await file()).exists();

  @override
  Future<List<String>> walletPasswordFilePaths() async => [
    ...await super.walletPasswordFilePaths(),
    (await file()).path,
  ];

  @override
  Future<void> openExisting({required String password}) async {
    final blob = await (await file()).readAsString();
    if (blob == 'damaged') throw const WalletFileException(WalletFileProblem.damaged);
    try {
      phrase = await WalletFileCrypto.decryptFromBase64(blob, password);
    } on FormatException {
      throw const WalletFileException(WalletFileProblem.wrongPassword);
    }
    await super.openExisting(password: password);
  }

  @override
  Future<void> restoreFromSeed({
    required SeedSource seed,
    required RestorePoint from,
    required String password,
  }) async {
    if (restoreError case final error?) throw error;
    if (await hasExistingWallet()) throw const WalletFileException(WalletFileProblem.exists);
    await writeStringAtomic(
      await file(),
      await WalletFileCrypto.encryptToBase64(seed.mnemonic, password),
    );
    phrase = seed.mnemonic;
    await super.restoreFromSeed(seed: seed, from: from, password: password);
  }

  @override
  Future<void> changeWalletPassword({required String from, required String to}) async {
    await super.changeWalletPassword(from: from, to: to);
    if (!await rekeyWalletFile(await file(), from: from, to: to)) throw StateError('neither');
  }

  @override
  Future<void> deleteCorruptFiles() async => throw StateError('nothing may be deleted here');

  @override
  Future<void> rebuildFromSeed({
    required SeedSource seed,
    required RestorePoint from,
    required String password,
  }) async {
    final f = await file();
    if (restoreError == null && await f.exists()) await f.delete();
    await restoreFromSeed(seed: seed, from: from, password: password);
  }

  @override
  Future<void> deleteFiles() async {
    final f = await file();
    if (await f.exists()) await f.delete();
  }
}

/// A restore, a new wallet and a delete, each killed at every step it goes
/// through. The next start finds the same files and keystore, and a new
/// manager.
void main() {
  late Directory tmp;

  setUpAll(() => WalletFileCrypto.kdf = const FastTestPbkdf2());
  tearDownAll(() => WalletFileCrypto.kdf = null);

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('interrupted_restore');
    WalletAppConfig.install(WalletAppConfig.spice, directories: FixedDirectories(tmp));
    SharedPreferencesService.store = MemoryPreferenceStore();
    WalletSecrets.store = MemorySecretStore();
    WalletSecrets.holdsWalletPassword = true;
    WalletManager.passwordGuard = _Guard();
    AddressLabelKey.resetForTesting();
    WalletLog.sink = MemoryLogSink();
  });

  tearDown(() {
    WalletManager.atStep = null;
    WalletManager.passwordGuard = null;
    TypedPasswordStore.instance.resetForTesting();
    AddressLabelKey.resetForTesting();
    WalletAppConfig.resetForTesting();
    SharedPreferencesService.resetForTesting();
    WalletSecrets.resetForTesting();
    WalletLog.resetForTesting();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  (WalletManager, _DiskWallet, _DiskWallet) launch() {
    final xmr = _DiskWallet('XMR');
    final btc = _DiskWallet('BTC');
    final m = WalletManager(coins: () => [xmr, btc]);
    addTearDown(m.dispose);
    return (m, xmr, btc);
  }

  Future<void> restore(WalletManager m, String phrase, {bool startOver = false}) => m.restoreAll(
    seed: Bip39Seed(phrase),
    from: RestorePoint.date(DateTime.utc(2026)),
    startOver: startOver,
  );

  /// Runs [action] until it reaches [step], and leaves it there for good: what
  /// the disk and the keystore hold then is what a kill leaves. False when it
  /// ended without reaching that step.
  Future<bool> killedAt(int step, Future<void> Function() action) async {
    final killed = Completer<bool>();
    var at = 0;
    WalletManager.atStep = (_) async {
      if (at++ != step) return;
      killed.complete(true);
      await Completer<void>().future;
    };
    unawaited(
      action().then(
        (_) => killed.isCompleted ? null : killed.complete(false),
        onError: (Object e, StackTrace s) => killed.isCompleted ? null : killed.completeError(e, s),
      ),
    );
    final result = await killed.future;
    WalletManager.atStep = null;
    AppSession.lock();
    TypedPasswordStore.instance.endSession();
    return result;
  }

  List<String> names() => [for (final e in tmp.listSync()) e.path.split('/').last]..sort();

  /// Nothing a restore keeps for its own time is left.
  void expectSettled() {
    expect(names().where((n) => RegExp(r'\.(new|undo|previous|tmp)$').hasMatch(n)), isEmpty);
    expect(names(), isNot(contains('wallet_deleting')));
  }

  /// The next start, up to open wallets: which phrase they hold, or null when
  /// there is no wallet.
  Future<String?> nextStart({String? typed}) async {
    final (m, xmr, btc) = launch();
    if (!await m.startUp()) {
      expectSettled();
      return null;
    }
    if (typed == null) {
      await m.openAll();
    } else {
      expect(await m.unlockWithTypedPassword(typed), isTrue);
      await m.openAll();
    }
    expect(m.openProblem, isNull);
    expect((xmr.isLoaded, btc.isLoaded), (true, true));
    expect(xmr.phrase, btc.phrase, reason: 'one phrase for every coin');
    expect((await SeedStore.load(m.passwordForGuard!))!.seed.mnemonic, xmr.phrase);
    expect(await WalletPasswordStore.current.hasPrevious(), isFalse);
    expectSettled();
    return xmr.phrase;
  }

  test('a new wallet killed at any step is there whole, or not at all', () async {
    final found = <String?>[];
    for (var step = 0; ; step++) {
      final (m, _, _) = launch();
      m.useGeneratedPassword();
      final killed = await killedAt(step, () => restore(m, _newSeed));
      found.add(await nextStart());
      if (!killed) break;
      final (cleaner, _, _) = launch();
      await cleaner.deleteAll();
    }
    expect(found.first, isNull, reason: 'killed before the seed was in place');
    expect(found.last, _newSeed);
    // Once there, there at every later step.
    expect(found.skipWhile((p) => p == null), everyElement(_newSeed));
    expect(found.where((p) => p != null).length, greaterThan(3));
  });

  group('starting over', () {
    /// A whole wallet from [_oldSeed], as an earlier session left it.
    Future<void> oldWallet({String? typed}) async {
      final (m, _, _) = launch();
      typed == null ? m.useGeneratedPassword() : m.setWalletPassword(typed);
      await restore(m, _oldSeed);
      m.clearPassword();
      TypedPasswordStore.instance.endSession();
      AppSession.lock();
    }

    Future<void> empty() async {
      final (m, _, _) = launch();
      await m.deleteAll();
      expect(names(), isEmpty);
    }

    test('killed at any step leaves the old wallet or the new one, whole', () async {
      final found = <String?>[];
      for (var step = 0; ; step++) {
        await oldWallet();
        final (m, _, _) = launch();
        m.useGeneratedPassword();
        final killed = await killedAt(step, () => restore(m, _newSeed, startOver: true));
        found.add(await nextStart());
        if (found.last == _newSeed) {
          // Nothing of the old wallet is deleted.
          final aside = names().where((n) => n.contains('.aside-')).join(' ');
          for (final file in ['master_seed', 'xmr_keys', 'btc_keys']) {
            expect(aside, contains('$file.aside-'), reason: 'step $step');
          }
        }
        await empty();
        if (!killed) break;
      }
      expect(found, isNot(contains(null)), reason: 'there is a wallet at every step');
      final firstNew = found.indexOf(_newSeed);
      expect(firstNew, greaterThan(0));
      expect(found.take(firstNew), everyElement(_oldSeed));
      expect(found.skip(firstNew), everyElement(_newSeed));
    });

    test('the same where the password is typed, with the password of the wallet found', () async {
      WalletSecrets.holdsWalletPassword = false;
      final found = <String?>[];
      for (var step = 0; ; step++) {
        await oldWallet(typed: 'old typed');
        final (m, _, _) = launch();
        m.setWalletPassword('new typed');
        final killed = await killedAt(step, () => restore(m, _newSeed, startOver: true));

        // Whichever wallet is there, its own password opens it and the other
        // is refused.
        final (probe, _, _) = launch();
        expect(await probe.startUp(), isTrue);
        final opensOld = await probe.checkTypedPassword('old typed');
        expect(await probe.checkTypedPassword('new typed'), !opensOld);
        found.add(await nextStart(typed: opensOld ? 'old typed' : 'new typed'));
        expect(found.last, opensOld ? _oldSeed : _newSeed);
        await empty();
        if (!killed) break;
      }
      expect(found.toSet(), {_oldSeed, _newSeed});
    });

    test('a coin that cannot be made leaves the new seed to finish from', () async {
      await oldWallet();
      final (m, xmr, _) = launch();
      m.useGeneratedPassword();
      xmr.restoreError = const WalletFileException(WalletFileProblem.io, 'no space left');
      await expectLater(restore(m, _newSeed, startOver: true), throwsA(isA<WalletFileException>()));
      // Its files are aside already: going back would leave no wallet at all.
      expect(await nextStart(), _newSeed);
    });

    test('a second try in the same session goes over what the first wrote', () async {
      await oldWallet();
      final (m, _, btc) = launch();
      m.useGeneratedPassword();
      btc.restoreError = const WalletFileException(WalletFileProblem.io);
      await expectLater(restore(m, _newSeed, startOver: true), throwsA(isA<WalletFileException>()));
      btc.restoreError = null;
      await restore(m, _newSeed, startOver: true);
      expect(await nextStart(), _newSeed);
    });
  });

  test('a restore never writes over a wallet that is there', () async {
    final (m, _, _) = launch();
    m.useGeneratedPassword();
    await restore(m, _oldSeed);
    final (again, _, _) = launch();
    again.useGeneratedPassword();
    await expectLater(restore(again, _newSeed), throwsStateError);
    expect(await nextStart(), _oldSeed);
  });

  group('a new wallet that fails', () {
    for (final (name, error) in <(String, Object)>[
      ('for want of storage', const WalletFileException(WalletFileProblem.io)),
      ('on a phrase the library refuses', const InvalidSeedException()),
    ]) {
      test('$name leaves no wallet, and can be tried again', () async {
        final (m, xmr, _) = launch();
        m.useGeneratedPassword();
        xmr.restoreError = error;
        await expectLater(restore(m, _newSeed), throwsA(same(error)));
        expect(names(), isEmpty);
        expect(await readKeystoreWalletPassword(), isNull);
        expect(await m.hasAnyExistingWallet(), isFalse);

        xmr.restoreError = null;
        await restore(m, _newSeed);
        expect(await nextStart(), _newSeed);
      });
    }

    test('puts back a copy that was kept, whatever step the putting back is killed at', () async {
      for (var step = 0; ; step++) {
        // Left in the keystore by an install that is gone, say.
        await storeKeystoreWalletPassword('an earlier copy');
        final (m, xmr, _) = launch();
        m.useGeneratedPassword();
        xmr.restoreError = const WalletFileException(WalletFileProblem.io);
        final killed = await killedAt(step, () async {
          try {
            await restore(m, _newSeed);
          } on WalletFileException catch (_) {}
        });
        final (next, _, _) = launch();
        final exists = await next.startUp();
        if (exists) {
          // Killed with the new seed in place and nothing gone wrong yet.
          expect(await nextStart(), _newSeed);
        } else {
          expect(await readKeystoreWalletPassword(), 'an earlier copy', reason: 'step $step');
          expectSettled();
        }
        final (cleaner, _, _) = launch();
        await cleaner.deleteAll();
        if (!killed) break;
      }
    });

    test('a keystore that refuses the password writes no wallet file', () async {
      WalletSecrets.store = _RefusingStore();
      final (m, xmr, _) = launch();
      m.useGeneratedPassword();
      await expectLater(restore(m, _newSeed), throwsStateError);
      expect(xmr.restores, isEmpty);
      expect(await m.hasAnyExistingWallet(), isFalse);
      expectSettled();
    });
  });

  group('delete', () {
    Future<void> wallet() async {
      final (m, _, _) = launch();
      m.useGeneratedPassword();
      await restore(m, _oldSeed);
      await SharedPreferencesService.set<String>('app_key', 'x');
    }

    test('killed at any step is finished at the next start, and never brings it back', () async {
      for (var step = 0; ; step++) {
        await wallet();
        final (m, _, _) = launch();
        await m.startUp();
        await m.openAll();
        final killed = await killedAt(step, () => m.deleteAll(extraPrefKeys: ['app_key']));

        // A background run meets it first: no wallet, and it finishes nothing.
        final before = names();
        final (background, xmr, btc) = launch();
        xmr.markUnattended();
        btc.markUnattended();
        expect(await background.hasAnyExistingWallet(), isFalse, reason: 'step $step');
        expect(names(), before);

        final (next, _, _) = launch();
        expect(await next.startUp(), isFalse, reason: 'step $step');
        expect(names(), isEmpty, reason: 'step $step');
        expect(await readKeystoreWalletPassword(), isNull);
        expect(await SharedPreferencesService.get<String>('app_key'), isNull);
        if (!killed) break;
      }
    });

    test('a file that will not go keeps the mark, and is tried again', () async {
      await wallet();
      final xmr = _HeldWallet('XMR')..held = true;
      final m = WalletManager(coins: () => [xmr, _DiskWallet('BTC')]);
      addTearDown(m.dispose);
      await m.openAll();
      await m.deleteAll();
      expect(names(), ['wallet_deleting', 'xmr_keys']);
      expect(
        await m.hasAnyExistingWallet(),
        isFalse,
        reason: 'it is deleted, as far as anyone asks',
      );

      // No new wallet while a file of the old one is in its place, or the next
      // start would delete both.
      m.useGeneratedPassword();
      await expectLater(restore(m, _newSeed), throwsStateError);
      expect(names(), ['wallet_deleting', 'xmr_keys']);

      xmr.held = false;
      await restore(m, _newSeed);
      expect(await nextStart(), _newSeed);
    });
  });

  test('a stored seed alone is a wallet, and every coin is made from it', () async {
    final (m, _, _) = launch();
    m.useGeneratedPassword();
    await restore(m, _oldSeed);
    for (final name in ['xmr_keys', 'btc_keys']) {
      File('${tmp.path}/$name').deleteSync();
    }
    expect(await nextStart(), _oldSeed);
  });

  test('files that will not be read are not taken for no wallet', () async {
    final m = WalletManager(coins: () => [_UnreadableWallet('XMR')]);
    addTearDown(m.dispose);
    await expectLater(m.startUp(), throwsA(isA<WalletFileException>()));
    AppSession.markUnlocked();
    expect(await m.armAppLockRelock(), isTrue, reason: 'a lock still lands');
    expect(AppSession.isUnlocked, isFalse);
  });
}

class _RefusingStore extends MemorySecretStore {
  @override
  Future<void> write(String key, String value) async => throw StateError('keystore refused');
}

/// A coin whose file cannot be deleted, as on Windows while something has it
/// open.
class _HeldWallet extends _DiskWallet {
  _HeldWallet(super.symbol);

  bool held = false;

  @override
  Future<void> deleteFiles() async {
    if (held) throw const FileSystemException('in use');
    await super.deleteFiles();
  }
}

class _UnreadableWallet extends _DiskWallet {
  _UnreadableWallet(super.symbol);

  @override
  Future<bool> hasExistingWallet() async => throw const WalletFileException(WalletFileProblem.io);
}
