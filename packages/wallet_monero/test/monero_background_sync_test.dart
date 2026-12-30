import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_infra/testing.dart';
import 'package:wallet_infra/wallet_infra.dart';
import 'package:wallet_monero/wallet_monero.dart';

/// Native view-key background sync; the scan/check split, at the layer where
/// the decision is made.
///
/// The property under test is not "which password was passed", but that an
/// unattended run of a Monero node wallet **cannot spend**, because the file it
/// opened has no spend key in it: `setupBackgroundSync(CustomPassword)` writes a
/// view-only copy, and a wallet opened from it reports no spend key (the fake:
/// the null key). The copy's own key is the mechanism; this is the guarantee,
/// and the reason the feature exists.
///
/// The other half is the mode split. LWS mode has no background sync, and a
/// backend may answer `setupBackgroundSync` there with success while doing
/// nothing (lwsf reports `ReusePassword` from `getBackgroundSyncType` and
/// implements none of it), implying a protection that is not there. Several
/// tests here exist only to say that the call is never made in that mode.
///
/// The backend here is `FakeMoneroBackend`. What the oxide backend does with
/// these calls is tested in its own crate (`wallet_monero_oxide/rust`).

const _legacy25 =
    'sequence atlas unveil summon pebbles tuesday beer rudely snake rockets '
    'different fuselage woven tagged bested dented pastry unusual sober '
    'hidden ritual older okay dolphin okay';
const _password = 'the-wallet-password';

void main() {
  late Directory tmp;
  late FakeMoneroBackend backend;
  late MoneroWallet wallet;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('monero_background_sync');
    SharedPreferencesService.store = MemoryPreferenceStore();
    // An Android phone with Sync Frequency off: each test turns on what it needs.
    syncFrequencyPlatform = 'android';
    await saveSyncFrequency(SyncFrequency.off);
    WalletSecrets.store = MemorySecretStore();
    WalletAppConfig.install(WalletAppConfig.skylight, directories: FixedDirectories(tmp));
    // Stands in for the packaged CA bundle, which needs a Flutter binding to load.
    useTestCaBundle();
    WalletLog.sink = MemoryLogSink();
    backend = FakeMoneroBackend();
    wallet = MoneroWallet(backend: backend);
  });

  tearDown(() {
    wallet.dispose();
    syncFrequencyPlatform = Platform.operatingSystem;
    WalletAppConfig.resetForTesting();
    CaBundle.resetForTesting();
    SharedPreferencesService.resetForTesting();
    WalletSecrets.resetForTesting();
    WalletLog.resetForTesting();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  void connect(String type) => wallet.setConnection(
    address: type == 'node' ? 'node.example.com:18081' : 'lws.example.com:18090',
    proxyPort: '',
    useTor: false,
    connectionType: type,
  );

  Future<String> walletPath() => wallet.resolveWalletPath();

  Future<void> enableBackgroundSync({bool enabled = true}) =>
      saveSyncFrequency(enabled ? SyncFrequency.periodic : SyncFrequency.off);

  /// Opens the main wallet for [type], as the app does on unlock.
  Future<void> openMain(String type) async {
    connect(type);
    backend.existingWalletPaths.add(await walletPath());
    await wallet.openExisting(password: _password);
  }

  /// Fresh wallet object over the same backend and the same files; a second
  /// isolate, which is what a background run actually is.
  MoneroWallet nextRun() {
    final next = MoneroWallet(backend: backend);
    addTearDown(next.dispose);
    return next;
  }

  /// The whole sequence: configure on an ordinary open, then a second wallet
  /// object over the same files that takes the unattended path.
  Future<MoneroWallet> backgroundRun() async {
    await enableBackgroundSync();
    await openMain('node');

    final run = nextRun();
    run.markUnattended();
    connectOn(run, 'node');
    await run.openExisting(password: _password);
    expect(run.isBackgroundWallet, isTrue, reason: 'the run under test must be view-only');
    return run;
  }

  // A Periodic node scan and Continuous Sync both open only the view-only copy,
  // so either Sync Frequency has the main wallet keep it.
  group('any Sync Frequency but off sets the copy up', () {
    test('Continuous is enough', () async {
      await saveSyncFrequency(SyncFrequency.continuous);
      await openMain('node');
      expect(backend.backgroundSyncSetups.single.type, MoneroBackgroundSyncType.customPassword);
    });

    test('with Sync Frequency off it is never set up', () async {
      await openMain('node');
      expect(backend.backgroundSyncSetups, isEmpty);
    });
  });

  // The backend's in-process background mode, for when the spend wallet locks
  // while the app keeps running: no spend key in memory until the password
  // returns.
  group('background mode', () {
    test('drops the spend key; only the right password brings it back', () async {
      await enableBackgroundSync();
      await openMain('node');

      expect(await wallet.startBackgroundMode(), isTrue);
      expect(wallet.inBackgroundMode, isTrue);
      expect(backend.backgroundSyncing, hasLength(1));
      final handle = backend.backgroundSyncing.single;
      expect(await backend.secretSpendKey(NativeHandle(handle)), FakeMoneroBackend.nullSpendKey);

      expect(await wallet.stopBackgroundMode('wrong'), isFalse);
      expect(wallet.inBackgroundMode, isTrue, reason: 'still no spend key');

      expect(await wallet.stopBackgroundMode(_password), isTrue);
      expect(wallet.inBackgroundMode, isFalse);
      expect(backend.backgroundSyncing, isEmpty);
    });

    test('needs the copy set up: with both toggles off it is refused', () async {
      await openMain('node');
      expect(await wallet.startBackgroundMode(), isFalse);
      expect(wallet.inBackgroundMode, isFalse);
    });

    test('LWS has no background mode', () async {
      await enableBackgroundSync();
      await openMain('lws');
      expect(await wallet.startBackgroundMode(), isFalse);
      expect(backend.calls, isNot(contains('startBackgroundSync')));
    });

    test('a closed wallet leaves it', () async {
      await enableBackgroundSync();
      await openMain('node');
      await wallet.startBackgroundMode();
      await wallet.close();
      expect(wallet.inBackgroundMode, isFalse);
    });
  });

  // The spend wallet locked ([CryptoWallet.enterViewOnly]): with the copy set
  // up, the backend keeps scanning in background mode; without it, or on LWS,
  // the wallet closes.
  group('the spend wallet locked', () {
    test('a node wallet with the copy keeps scanning, then takes its keys back', () async {
      await enableBackgroundSync();
      await openMain('node');

      await wallet.enterViewOnly();
      expect((wallet.isViewOnly, wallet.isLoaded, wallet.inBackgroundMode), (true, true, true));

      expect(await wallet.leaveViewOnly('wrong'), isFalse);
      expect(wallet.isViewOnly, isTrue);
      expect(await wallet.leaveViewOnly(_password), isTrue);
      expect((wallet.isViewOnly, wallet.inBackgroundMode), (false, false));
    });

    test('without the copy it closes', () async {
      await openMain('node');
      await wallet.enterViewOnly();
      expect((wallet.isViewOnly, wallet.isLoaded), (false, false));
    });

    test('an LWS wallet closes; its server keeps scanning', () async {
      await enableBackgroundSync();
      await openMain('lws');
      await wallet.enterViewOnly();
      expect((wallet.isViewOnly, wallet.isLoaded), (false, false));
    });
  });

  group('the mode split — a scan is not a check', () {
    test('node mode is a scan, LWS mode is a check', () {
      connect('node');
      expect(wallet.backgroundSyncMode, BackgroundSyncMode.scan);

      connect('lws');
      expect(wallet.backgroundSyncMode, BackgroundSyncMode.check);
    });

    test('an unconfigured wallet has nothing to advance', () {
      expect(wallet.backgroundSyncMode, BackgroundSyncMode.none);
    });

    test('LWS mode never calls setupBackgroundSync, even with the setting on', () async {
      await enableBackgroundSync();
      await openMain('lws');

      // A backend may answer here without doing anything (lwsf reports
      // `ReusePassword` and implements nothing behind it). A call here would
      // report success, do nothing, and leave the UI free to claim a view-only
      // background sync.
      expect(backend.backgroundSyncSetups, isEmpty);
      expect(await WalletSecrets.store.read(wallet.backgroundCopyKeyName), isNull);
    });
  });

  group('setup, and what it costs', () {
    test('node mode with the setting on writes a view-only copy', () async {
      await enableBackgroundSync();
      await openMain('node');

      final setup = backend.backgroundSyncSetups.single;
      expect(setup.type, MoneroBackgroundSyncType.customPassword);
      expect(setup.walletPassword, _password);
    });

    test("the keystore holds the copy's key, not the wallet password", () async {
      await enableBackgroundSync();
      await openMain('node');

      final stored = await WalletSecrets.store.read(wallet.backgroundCopyKeyName);
      // Two secrets with two exposure profiles: one readable with nobody
      // present, one gated behind authentication.
      expect(stored, backend.backgroundKeys[await walletPath()]);
      expect(stored, isNot(_password));
    });

    test('nothing is set up while Sync Frequency is off', () async {
      await openMain('node');

      // Off by default, and not free: while the type is CustomPassword every
      // store() on the main wallet writes a second full cache as well.
      expect(backend.backgroundSyncSetups, isEmpty);
    });

    test('turning the setting off tears the configuration back down', () async {
      await enableBackgroundSync();
      await openMain('node');
      expect(await WalletSecrets.store.read(wallet.backgroundCopyKeyName), isNotNull);

      await enableBackgroundSync(enabled: false);
      final second = nextRun();
      connectOn(second, 'node');
      backend.existingWalletPaths.add(await walletPath());
      await second.openExisting(password: _password);

      expect(
        backend.backgroundSyncSetups.last.type,
        MoneroBackgroundSyncType.off,
        reason: 'off is what makes the backend delete the background copy',
      );
      // Two secrets, two lifetimes: a password kept for a cache that no longer
      // exists is a live key with nothing to protect.
      expect(await WalletSecrets.store.read(second.backgroundCopyKeyName), isNull);
    });

    test('a set-up that fails keeps nothing, and the wallet stays open', () async {
      await enableBackgroundSync();
      backend.backgroundSetupError = Exception('disk full');
      await openMain('node');
      expect(wallet.isLoaded, isTrue);
      expect(await WalletSecrets.store.read(wallet.backgroundCopyKeyName), isNull);
    });

    test(
      'a backend that ignores the off type keeps the cache secret instead of a false success',
      () async {
        await enableBackgroundSync();
        await openMain('node');
        expect(await WalletSecrets.store.read(wallet.backgroundCopyKeyName), isNotNull);

        // A backend that drops `off`: the copy stays configured.
        backend.ignoreOffType = true;
        await enableBackgroundSync(enabled: false);
        await wallet.applyBackgroundSyncSetting(password: _password);

        // The gate keeps the secret rather than dropping it under a false "removed".
        expect(
          await WalletSecrets.store.read(wallet.backgroundCopyKeyName),
          isNotNull,
          reason: 'the secret must outlive a teardown that did not actually happen',
        );
      },
    );

    test('flipping the setting on takes effect without a reopen', () async {
      // The gap this hook closes. The setting has two effects and only one is
      // scheduling; the other is written into the wallet file, so nothing would
      // reach an already-open wallet until the next launch, and a wake-up in
      // between would fall back to syncing the real wallet while the UI said
      // background sync was on.
      await openMain('node');
      expect(backend.backgroundSyncSetups, isEmpty);

      await enableBackgroundSync();
      await wallet.applyBackgroundSyncSetting(password: _password);

      expect(backend.backgroundSyncSetups.single.type, MoneroBackgroundSyncType.customPassword);
      expect(await WalletSecrets.store.read(wallet.backgroundCopyKeyName), isNotNull);
    });

    test('flipping it off takes effect without a reopen either', () async {
      await enableBackgroundSync();
      await openMain('node');
      backend.backgroundSyncSetups.clear();

      await enableBackgroundSync(enabled: false);
      await wallet.applyBackgroundSyncSetting(password: _password);

      expect(backend.backgroundSyncSetups.single.type, MoneroBackgroundSyncType.off);
      expect(await WalletSecrets.store.read(wallet.backgroundCopyKeyName), isNull);
    });

    test('applying an unchanged setting does nothing at all', () async {
      await enableBackgroundSync();
      await openMain('node');
      backend.backgroundSyncSetups.clear();

      await wallet.applyBackgroundSyncSetting(password: _password);
      await wallet.applyBackgroundSyncSetting(password: _password);

      // Not idempotent for CustomPassword: a repeat call replaces the copy,
      // discarding what it scanned.
      expect(backend.backgroundSyncSetups, isEmpty);
    });

    test('an unattended run never reconfigures anything', () async {
      final run = await backgroundRun();
      await enableBackgroundSync(enabled: false);
      backend.backgroundSyncSetups.clear();

      await run.applyBackgroundSyncSetting(password: _password);

      // It holds no wallet password worth the name, and `setupBackgroundSync`
      // refuses to run from a background copy.
      expect(backend.backgroundSyncSetups, isEmpty);
    });

    test('an LWS wallet is a no-op, not a teardown', () async {
      // A backend may answer `getBackgroundSyncType` with `ReusePassword` in
      // LWS mode, as lwsf does, which is neither `off` nor `customPassword`; so
      // a naive comparison would fire the teardown branch on every call.
      await openMain('lws');
      backend.backgroundSyncTypes[await walletPath()] = MoneroBackgroundSyncType.reusePassword;

      await wallet.applyBackgroundSyncSetting(password: _password);

      expect(backend.backgroundSyncSetups, isEmpty);
    });

    test('setup runs once, not on every open', () async {
      await enableBackgroundSync();
      await openMain('node');
      expect(backend.backgroundSyncSetups, hasLength(1));

      final second = nextRun();
      connectOn(second, 'node');
      backend.existingWalletPaths.add(await walletPath());
      await second.openExisting(password: _password);

      // `setupBackgroundSync` is not idempotent for CustomPassword: as with
      // wallet2, a second call replaces the copy, discarding whatever it had
      // scanned.
      expect(backend.backgroundSyncSetups, hasLength(1));
    });
  });

  // A copy the wallet reports set up but whose key the keystore has not: after
  // a move to another phone, say, whose keystore did not come along. Unless it
  // is kept again, unattended runs skip Monero for good.
  group('a copy whose key is not in the keystore', () {
    Future<void> openAgain() async {
      final again = nextRun();
      connectOn(again, 'node');
      await again.openExisting(password: _password);
    }

    test('has it kept again, and what it scanned with it', () async {
      await enableBackgroundSync();
      await openMain('node');
      final key = await WalletSecrets.store.read(wallet.backgroundCopyKeyName);
      await WalletSecrets.store.delete(wallet.backgroundCopyKeyName);

      await openAgain();

      expect(backend.backgroundSyncSetups, hasLength(1), reason: 'the copy is not replaced');
      expect(await WalletSecrets.store.read(wallet.backgroundCopyKeyName), key);
    });

    test('is set up again when the wallet has no key for it either', () async {
      await enableBackgroundSync();
      await openMain('node');
      backend.backgroundKeys.clear();

      await openAgain();

      expect(backend.backgroundSyncSetups, hasLength(2));
      expect(
        await WalletSecrets.store.read(wallet.backgroundCopyKeyName),
        backend.backgroundKeys[await walletPath()],
      );
    });

    test("the password of an earlier version's copy goes once there is a new one", () async {
      const old = 'backgroundCachePassword';
      await WalletSecrets.store.write(old, 'x');
      await openMain('node');
      expect(await WalletSecrets.store.read(old), 'x', reason: 'nothing took its place yet');
      await enableBackgroundSync();
      await wallet.applyBackgroundSyncSetting(password: _password);
      expect(await WalletSecrets.store.read(old), isNull);
    });

    test('in LWS mode a key left behind goes', () async {
      await WalletSecrets.store.write(wallet.backgroundCopyKeyName, 'left behind');
      await openMain('lws');
      expect(await WalletSecrets.store.read(wallet.backgroundCopyKeyName), isNull);
      expect(backend.backgroundSyncSetups, isEmpty);
    });
  });

  group('the unattended run', () {
    test('opens the view-only copy by its key, and nothing else', () async {
      await enableBackgroundSync();
      await openMain('node');
      final key = await WalletSecrets.store.read(wallet.backgroundCopyKeyName);
      backend.opens.clear();

      final run = nextRun();
      run.markUnattended();
      connectOn(run, 'node');
      expect(await run.openViewOnly(), isTrue);

      expect(backend.opens, isEmpty, reason: 'never the main wallet');
      expect(backend.backgroundOpens.single, (path: await walletPath(), key: key));
      expect(run.isBackgroundWallet, isTrue);
    });

    test('holds no spendable key', () async {
      final run = await backgroundRun();

      // Not an inference from which password was passed. A background copy
      // holds no spend key, so this reads back as no key: here the null key, as
      // wallet2 answers. It is how Cake detects a view-only wallet, and it is
      // the guarantee the whole mechanism exists to provide.
      expect(await run.readSecretSpendKey(), FakeMoneroBackend.nullSpendKey);
      expect(BigInt.parse(await run.readSecretSpendKey(), radix: 16), BigInt.zero);
    });

    test('never asks for a transaction key', () async {
      backend.transactions = [
        _tx('aaa', direction: txDirectionIncoming),
        _tx('bbb', direction: txDirectionOutgoing, confirmations: 12),
      ];
      final run = await backgroundRun();

      await run.refreshTxHistory();

      // A backend may refuse the lookup on a background wallet and write the
      // refusal onto the wallet's error string (wallet2's `getTxKey` does);
      // once per transaction, clobbering whatever else was there, on a string
      // that `openExisting` and the restore paths both throw on.
      expect(backend.txKeyRequests, isEmpty);
      expect(run.readTxHistory().map((t) => t.key).toSet(), {''});
    });

    test('does not write its approximate numbers to the display snapshot', () async {
      final run = await backgroundRun();
      run.setCachePassword('cache-password');
      await run.loadCache();
      backend.unlockedBalanceValue = BigInt.from(5);
      backend.balanceValue = BigInt.from(5);
      await run.loadUnlockedBalance();
      await run.loadTotalBalance();

      await run.persistWalletSnapshot();
      await run.persistCache();

      // An output received *during* a view-only scan has no computable key
      // image, so a spend of it is not seen until the main wallet merges the
      // cache; the balance is high, not wrong-by-a-bug. The snapshot is what
      // the next cold start puts on screen before any sync, so it may only ever
      // come from the real wallet.
      final fresh = nextRun();
      fresh.setCachePassword('cache-password');
      await fresh.loadCache();
      connectOn(fresh, 'node');
      await fresh.loadPersistedSnapshot();
      expect(fresh.unlockedBalanceBaseUnits, isNull);
    });

    setUp(() => WalletLog.isLoggingOn = () async => true);

    Future<String> logged() async {
      await pumpEventQueue();
      return (WalletLog.sink as MemoryLogSink).records.map((r) => r.line).join('\n');
    }

    test('with no copy yet it skips XMR, never opening the main wallet', () async {
      // The first run after a toggle is switched on, or after an update that
      // moves the wallet to new files, before the app has been unlocked. An
      // unattended run holds view-only material only, so it checks nothing
      // rather than taking the spend key.
      await enableBackgroundSync();
      // What an earlier version kept opens nothing now.
      await WalletSecrets.store.write('backgroundCachePassword', 'x');
      FakeMoneroBackend.writeLegacyWallet(
        await walletPath(),
        kind: MoneroManagerKind.node,
        password: _password,
        mnemonic: _legacy25,
      );
      final run = nextRun();
      run.markUnattended();
      connectOn(run, 'node');

      expect(await run.openViewOnly(), isFalse);
      await expectLater(run.openExisting(password: _password), throwsStateError);
      expect(backend.opens, isEmpty);
      expect(backend.backgroundOpens, isEmpty);
      expect(backend.migrations, isEmpty);
      expect(await logged(), contains('no view-only copy to scan with until the app is unlocked'));
    });

    test('a copy that does not open skips XMR, and says why', () async {
      await enableBackgroundSync();
      await openMain('node');
      for (final problem in [WalletFileProblem.missing, WalletFileProblem.damaged]) {
        backend.opens.clear();
        backend.openProblem = (_, _) => problem;
        final run = nextRun();
        run.markUnattended();
        connectOn(run, 'node');
        expect(await run.openViewOnly(), isFalse);
        expect(run.isLoaded, isFalse);
        expect(backend.opens, isEmpty);
        expect(await logged(), contains('did not open (${problem.word}'));
      }
    });

    test('an LWS run never opens a wallet file: its check asks the server', () async {
      await enableBackgroundSync();
      final run = nextRun();
      run.markUnattended();
      connectOn(run, 'lws');
      backend.existingWalletPaths.add(await walletPath());

      await expectLater(run.openExisting(password: _password), throwsStateError);
      expect(backend.opens, isEmpty);
      expect(backend.backgroundSyncSetups, isEmpty);
    });

    test('refuses to sync when the file it opened is not a background wallet', () async {
      // The failure that must not be silent. If this path ever opened a
      // fully-keyed wallet believing otherwise, the run would be scanning with a
      // spendable key and nobody present, the exact posture being removed.
      await enableBackgroundSync();
      await openMain('node');
      backend.backgroundCopyIsSpendable = true;

      final run = nextRun();
      run.markUnattended();
      connectOn(run, 'node');

      await expectLater(run.openExisting(password: _password), throwsA(isA<StateError>()));
      expect(run.isBackgroundWallet, isFalse);
    });

    test('marking a wallet unattended after it is open is refused', () async {
      await openMain('node');
      wallet.markUnattended();

      // The flag chooses what is opened, so setting it afterwards
      // would leave a fully-keyed wallet open while claiming otherwise.
      expect(wallet.unattended, isFalse);
    });
  });

  group('two secrets, two lifetimes', () {
    test("deleting the wallet removes the copy's key", () async {
      await enableBackgroundSync();
      await openMain('node');
      expect(await WalletSecrets.store.read(wallet.backgroundCopyKeyName), isNotNull);

      await wallet.delete();

      expect(await WalletSecrets.store.read(wallet.backgroundCopyKeyName), isNull);
    });

    test('switching away from node mode tears the configuration down', () async {
      await enableBackgroundSync();
      connect('node');
      await wallet.restoreFromSeed(
        seed: const MoneroLegacySeed(_legacy25),
        from: const RestorePoint.height(2800000),
        password: _password,
      );
      backend.backgroundSyncSetups.clear();

      connect('lws');
      await wallet.applyConnectionChange(password: _password);

      // LWS mode neither writes nor reads the copy, so left in place it is an
      // orphaned copy of this wallet's view key.
      expect(backend.backgroundSyncSetups.first.type, MoneroBackgroundSyncType.off);
      expect(await WalletSecrets.store.read(wallet.backgroundCopyKeyName), isNull);
    });
  });
}

void connectOn(MoneroWallet w, String type) => w.setConnection(
  address: type == 'node' ? 'node.example.com:18081' : 'lws.example.com:18090',
  proxyPort: '',
  useTor: false,
  connectionType: type,
);

NativeTxInfo _tx(
  String hash, {
  required int direction,
  int confirmations = 10,
  String txKey = '',
}) => NativeTxInfo(
  direction: direction,
  hash: hash,
  amount: BigInt.from(1000),
  fee: BigInt.from(10),
  timestamp: 1700000000,
  blockHeight: 2900000,
  confirmations: confirmations,
  subaddrAccount: 0,
  subaddrIndex: '0',
  isPending: false,
  isFailed: false,
  paymentId: '',
  txKey: txKey,
);
