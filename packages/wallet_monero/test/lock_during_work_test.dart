import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_domain/testing.dart';
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_infra/testing.dart';
import 'package:wallet_infra/wallet_infra.dart';
import 'package:wallet_monero/wallet_monero.dart';

/// A lock takes the spend key out of memory whatever the wallet is doing: it
/// waits for an open, and takes the key back; it does not wait for a server.

/// The fake backend with calls that can be held, as a slow device or a server
/// that does not answer holds them. [pauseRefresh] ends the ones that wait for
/// a server, as the backend does, unless [deaf].
class _HeldBackend extends FakeMoneroBackend {
  final Map<String, Completer<void>> _held = {};
  final Map<String, Completer<void>> _entered = {};
  bool deaf = false;

  /// Holds the next [call]; completes once it is waiting.
  Future<void> hold(String call) {
    _held[call] = Completer<void>();
    return (_entered[call] = Completer<void>()).future;
  }

  void release(String call) => _held.remove(call)?.complete();

  Future<void> _wait(String call) async {
    final gate = _held[call];
    if (gate == null) return;
    if (!_entered[call]!.isCompleted) _entered[call]!.complete();
    await gate.future;
  }

  @override
  Future<NativeHandle> openWallet(
    NativeHandle manager, {
    required String path,
    required String password,
    int networkType = 0,
  }) async {
    final handle = await super.openWallet(
      manager,
      path: path,
      password: password,
      networkType: networkType,
    );
    await _wait('open');
    return handle;
  }

  @override
  Future<bool> stopBackgroundSync(NativeHandle wallet, {required String walletPassword}) async {
    await _wait('unlock');
    final ok = await super.stopBackgroundSync(wallet, walletPassword: walletPassword);
    return ok && !unlockHalfway;
  }

  @override
  Future<bool> connectToDaemon(NativeHandle wallet) async {
    await _wait('connect');
    return super.connectToDaemon(wallet);
  }

  @override
  Future<bool> refresh(NativeHandle wallet) async {
    await _wait('refresh');
    return super.refresh(wallet);
  }

  @override
  Future<bool> startBackgroundSync(NativeHandle wallet) async {
    final ok = await super.startBackgroundSync(wallet);
    await _wait('lock');
    return ok;
  }

  @override
  Future<int> connected(NativeHandle wallet) async {
    await _wait('connected');
    if (closedWallets.contains(wallet.id)) throw StateError('wallet is not open');
    return super.connected(wallet);
  }

  /// Holds the next look for the wallet's files, and no other; null once that
  /// one waits.
  Completer<void>? nextProbe;

  @override
  Future<MoneroWalletPresence> probeWallet(String path) async {
    final gate = nextProbe;
    nextProbe = null;
    await gate?.future;
    return super.probeWallet(path);
  }

  /// An unlock gets as far as the keys, and then fails.
  bool unlockHalfway = false;

  @override
  Future<void> pauseRefresh(NativeHandle wallet) async {
    await super.pauseRefresh(wallet);
    if (deaf) return;
    release('connect');
    release('refresh');
  }

  /// Handles opened with the password, not closed, and not in background mode.
  Iterable<int> get holdingSpendKey => walletPasswords.keys.where(
    (id) => !closedWallets.contains(id) && !backgroundSyncing.contains(id),
  );
}

class _Wallet extends MoneroWallet {
  _Wallet(MoneroBackend backend) : super(backend: backend);
  bool get hasCachePassword => cacheWritable;
}

const _phrase =
    'raven tail swear infant grief assist regular lamp duck valid someone little harsh puppy '
    'airport language';

void main() {
  late Directory tmp;
  late _HeldBackend backend;
  late _Wallet wallet;
  late WalletManager m;

  setUpAll(() {
    WalletFileCrypto.kdf = const FastTestPbkdf2();
    MoneroSeedCodec.current = const RecordedSeedCodec();
  });
  tearDownAll(() {
    WalletFileCrypto.kdf = null;
    MoneroSeedCodec.current = null;
  });

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('lock_during_work');
    SharedPreferencesService.store = MemoryPreferenceStore();
    syncFrequencyPlatform = 'android';
    await saveSyncFrequency(SyncFrequency.off);
    WalletSecrets.store = MemorySecretStore();
    WalletSecrets.holdsWalletPassword = true;
    WalletAppConfig.install(WalletAppConfig.skylight, directories: FixedDirectories(tmp));
    useTestCaBundle();
    WalletLog.sink = MemoryLogSink();
    AppSession.resetForTesting();
    backend = _HeldBackend();
    wallet = _Wallet(backend);
    m = WalletManager(coins: () => [wallet]);
  });

  tearDown(() {
    m.dispose();
    AppSession.resetForTesting();
    syncFrequencyPlatform = Platform.operatingSystem;
    WalletAppConfig.resetForTesting();
    CaBundle.resetForTesting();
    SharedPreferencesService.resetForTesting();
    WalletSecrets.resetForTesting();
    WalletLog.resetForTesting();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  Future<void> setServer(String type) async {
    wallet.setConnection(
      address: '$type.example.com:18081',
      proxyPort: '',
      useTor: false,
      connectionType: type,
    );
    await wallet.persistCurrentConnection();
  }

  Future<void> made(String type) async {
    await setServer(type);
    backend.existingWalletPaths.add(await wallet.resolveWalletPath());
    await storeKeystoreWalletPassword('pw');
  }

  /// As [reopenAfterAppLock] does it.
  Future<void> unlock() async {
    expect(await m.loadStoredPassword(), isTrue);
    AppSession.markUnlocked();
    await m.unlockSpend();
  }

  void expectLocked() {
    expect(AppSession.isUnlocked, isFalse);
    expect(m.hasPassword, isFalse);
    expect(backend.holdingSpendKey, isEmpty);
    expect(m.isSpendLocked, isTrue);
  }

  for (final (name, lock) in [
    ('App Lock', (WalletManager m) => m.armAppLockRelock()),
    ('the full lock', (WalletManager m) => m.fullyLock()),
  ]) {
    test('$name while the wallet opens closes it once it is open', () async {
      await made('lws');
      final opening = backend.hold('open');
      final open = m.openAll();
      AppSession.markUnlocked();
      await opening;
      final locked = lock(m);
      await pumpEventQueue();
      expect(m.hasPassword, isFalse, reason: 'the password does not wait');
      backend.release('open');
      await locked;
      expectLocked();
      await open;
      await pumpEventQueue();
      expectLocked();
      expect(m.openProblem, isNull, reason: 'locked, not missing');

      await unlock();
      expect(wallet.isLoaded && !wallet.isViewOnly, isTrue);
    });

    test('$name, and an unlock before the open is done: open in the end', () async {
      await made('lws');
      final opening = backend.hold('open');
      final open = m.openAll();
      AppSession.markUnlocked();
      await opening;
      final problems = <Object>{};
      m.addListener(() => problems.addAll([?m.openProblem]));
      final locked = lock(m);
      await pumpEventQueue();
      final unlocked = unlock();
      await pumpEventQueue();
      backend.release('open');
      await Future.wait([open, locked, unlocked]);
      await pumpEventQueue();
      expect(problems, isEmpty, reason: 'never said to be missing, not even in passing');
      expect(m.hasPassword, isTrue);
      expect(wallet.isLoaded && !wallet.isViewOnly, isTrue);
      expect(backend.holdingSpendKey, hasLength(1), reason: 'one wallet, not two');
      expect(m.openProblem, isNull);
    });

    test('$name while the last unlock takes the keys back', () async {
      await saveSyncFrequency(SyncFrequency.periodic);
      await made('node');
      await m.openAll();
      AppSession.markUnlocked();
      await m.armAppLockRelock();
      expect(wallet.isViewOnly, isTrue);

      final taking = backend.hold('unlock');
      final unlocked = unlock();
      await taking;
      final locked = lock(m);
      await pumpEventQueue();
      backend.release('unlock');
      await Future.wait([unlocked, locked]);
      await pumpEventQueue();
      expectLocked();

      await unlock();
      expect(wallet.isLoaded && !wallet.isViewOnly, isTrue);
    });

    test('$name while a change of server kind reopens the wallet', () async {
      await made('node');
      await m.openAll();
      AppSession.markUnlocked();
      await setServer('lws');
      final opening = backend.hold('open');
      final change = m.applyConnectionChange('XMR');
      await opening;
      final locked = lock(m);
      await pumpEventQueue();
      backend.release('open');
      await Future.wait([change, locked]);
      await pumpEventQueue();
      expectLocked();

      await unlock();
      expect(wallet.isLoaded && !wallet.isViewOnly, isTrue);
      expect(backend.holdingSpendKey, hasLength(1));
    });

    test('$name after an unlock that failed halfway', () async {
      await saveSyncFrequency(SyncFrequency.periodic);
      await made('node');
      await m.openAll();
      AppSession.markUnlocked();
      await m.armAppLockRelock();

      backend.unlockHalfway = true;
      final taking = backend.hold('unlock');
      final unlocked = unlock();
      await taking;
      final locked = lock(m);
      await pumpEventQueue();
      backend.release('unlock');
      await locked;
      expectLocked();
      await unlocked;
      expectLocked();

      backend.unlockHalfway = false;
      await unlock();
      expect(wallet.isLoaded && !wallet.isViewOnly, isTrue);
    });

    test('$name while a change of server kind still waits for the old server', () async {
      await made('lws');
      await m.openAll();
      AppSession.markUnlocked();
      backend.deaf = true;
      final asking = backend.hold('refresh');
      final asked = wallet.refreshTask();
      await asking;
      await setServer('node');
      final change = m.applyConnectionChange('XMR');
      await pumpEventQueue();
      await lock(m);
      expectLocked();
      backend.release('refresh');
      await Future.wait([asked, change]);
      await pumpEventQueue();
      expectLocked();
    });

    // The backend ends these calls when it is told to. One that would not
    // still does not keep the key in memory.
    for (final (call, deaf) in [('refresh', false), ('connect', false), ('refresh', true)]) {
      test('$name does not wait for a server ($call${deaf ? ', not ended' : ''})', () async {
        final node = call == 'connect';
        if (node) await saveSyncFrequency(SyncFrequency.periodic);
        await made(node ? 'node' : 'lws');
        await m.openAll();
        AppSession.markUnlocked();
        backend.deaf = deaf;
        final asking = backend.hold(call);
        final asked = node ? wallet.connectToDaemon() : wallet.refreshTask();
        await asking;

        backend.calls.clear();
        final watch = Stopwatch()..start();
        await lock(m);
        expect(watch.elapsed, lessThan(Duration(seconds: deaf ? 4 : 1)));
        expectLocked();
        expect(
          backend.calls.where((c) => c == 'walletStats' || c == 'history'),
          isEmpty,
          reason: 'the cycle that was under way does not go on to its next step',
        );

        backend.release(call);
        await asked;
        await pumpEventQueue();
        expectLocked();
      });
    }
  }

  test('a lock before the open has begun, and an unlock right after', () async {
    await made('lws');
    // Android: another part of the app has the files, and is asked for them.
    final asked = Completer<void>();
    final given = Completer<void>();
    WalletManager.claimWalletFiles = () {
      if (!asked.isCompleted) asked.complete();
      return given.future;
    };
    addTearDown(() => WalletManager.claimWalletFiles = null);

    final open = m.openAll();
    AppSession.markUnlocked();
    await asked.future;
    await m.armAppLockRelock();
    final unlocked = unlock();
    await pumpEventQueue();
    given.complete();
    await Future.wait([open, unlocked]);
    expect(wallet.isLoaded && !wallet.isViewOnly, isTrue, reason: 'the unlock opened it');
    expect(backend.holdingSpendKey, hasLength(1));

    // And with no unlock, nothing opens.
    await m.fullyLock();
    await m.loadStoredPassword();
    final again = Completer<void>();
    WalletManager.claimWalletFiles = () => again.future;
    final late = m.unlockSpend();
    await pumpEventQueue();
    await m.fullyLock();
    again.complete();
    await late;
    expect(wallet.isLoaded, isFalse);
    expect(backend.holdingSpendKey, isEmpty);
  });

  test('a lock and an unlock before anything is open: never said to be missing', () async {
    await made('lws');
    final problems = <Object>{};
    m.addListener(() => problems.addAll([?m.openProblem]));
    final gate = backend.nextProbe = Completer<void>();
    final open = m.openAll();
    AppSession.markUnlocked();
    while (backend.nextProbe != null) {
      await Future<void>.delayed(Duration.zero);
    }
    await m.armAppLockRelock();
    final unlocked = unlock();
    await pumpEventQueue();
    gate.complete();
    await Future.wait([open, unlocked]);
    expect(problems, isEmpty);
    expect(wallet.isLoaded && !wallet.isViewOnly, isTrue);
  });

  test('scanning goes on with the view key after App Lock, and after an unlock', () async {
    await saveSyncFrequency(SyncFrequency.periodic);
    await made('node');
    await m.openAll();
    AppSession.markUnlocked();
    await wallet.connectToDaemon();
    List<String> scan() => [
      for (final c in backend.calls)
        if (c == 'pauseRefresh' || c == 'startRefresh' || c.contains('BackgroundSync')) c,
    ];

    backend.calls.clear();
    await m.armAppLockRelock();
    expect(wallet.isViewOnly, isTrue);
    expect(scan(), ['pauseRefresh', 'startBackgroundSync', 'startRefresh']);

    backend.calls.clear();
    await unlock();
    expect(scan().take(3), ['pauseRefresh', 'stopBackgroundSync', 'startRefresh']);
  });

  test('both locks at once leave nothing of the first for the next wallet', () async {
    await saveSyncFrequency(SyncFrequency.periodic);
    await made('node');
    await m.openAll();
    AppSession.markUnlocked();
    final locking = backend.hold('lock');
    final first = m.armAppLockRelock();
    await locking;
    final second = m.fullyLock();
    await pumpEventQueue();
    backend.release('lock');
    await Future.wait([first, second]);
    expectLocked();

    await unlock();
    await m.armAppLockRelock();
    expectLocked();
  });

  test('a check that outlives the lock is not the last one', () async {
    await made('lws');
    await m.openAll();
    AppSession.markUnlocked();
    await wallet.connectToDaemon();
    final checking = backend.hold('connected');
    await checking.timeout(const Duration(seconds: 10));
    await m.fullyLock();
    backend.release('connected');
    await pumpEventQueue();
    await unlock();

    backend.calls.clear();
    final again = backend.hold('connected');
    await again.timeout(const Duration(seconds: 5));
    backend.release('connected');
  });

  test('a delete while the wallets open: nothing opens, and none is made again', () async {
    await made('lws');
    await SeedStore.save(
      seed: const PolyseedSeed(_phrase),
      from: const RestorePoint.height(2900000),
      password: 'pw',
    );
    final asked = Completer<void>();
    final given = Completer<void>();
    WalletManager.claimWalletFiles = () {
      asked.complete();
      return given.future;
    };
    addTearDown(() => WalletManager.claimWalletFiles = null);
    final problems = <Object>{};
    m.addListener(() => problems.addAll([?m.openProblem]));
    final open = m.openAll();
    AppSession.markUnlocked();
    await asked.future;
    await m.deleteAll();
    // The next wallet is on its way.
    m.setWalletPassword('next');
    given.complete();
    await open;
    await pumpEventQueue();
    expect(m.loadedWallets, isEmpty);
    expect(backend.holdingSpendKey, isEmpty);
    expect(await SeedStore.exists(), isFalse);
    expect(problems, isEmpty, reason: 'nor is the deleted one said to be missing');
  });

  test('a wallet made after a delete behind App Lock locks like any other', () async {
    await saveSyncFrequency(SyncFrequency.periodic);
    await made('node');
    await m.openAll();
    AppSession.markUnlocked();
    await m.armAppLockRelock();
    expect(wallet.isViewOnly, isTrue);
    await m.deleteAll();
    expect(wallet.isViewOnly, isFalse);

    await made('node');
    await unlock();
    expect(backend.holdingSpendKey, hasLength(1));
    await m.armAppLockRelock();
    expectLocked();
  });

  test('work that goes on by itself does not fetch the password behind a lock', () async {
    await made('node');
    await m.openAll();
    AppSession.markUnlocked();
    await setServer('lws');
    await m.armAppLockRelock();

    await m.applyConnectionChange('XMR');
    await m.reopenWallet('XMR');
    await m.applyBackgroundSyncSettingAll();
    expectLocked();
  });

  test('a password on its way from the keystore does not land behind a lock', () async {
    await made('lws');
    await m.openAll();
    AppSession.markUnlocked();
    await m.armAppLockRelock();

    final loading = m.loadStoredPassword();
    final locked = m.fullyLock();
    expect(await loading, isFalse);
    await locked;
    expectLocked();
  });

  test('nor does an unlock that sets up the background copy', () async {
    await made('node');
    await m.openAll();
    AppSession.markUnlocked();
    backend.deaf = true;
    final asking = backend.hold('connect');
    final asked = wallet.connectToDaemon();
    await asking;
    // Turned on since the open.
    await saveSyncFrequency(SyncFrequency.periodic);
    await m.fullyLock();
    await unlock().timeout(const Duration(seconds: 4));
    expect(wallet.isLoaded && !wallet.isViewOnly, isTrue);
    await m.fullyLock();
    expectLocked();
    backend.release('connect');
    await asked;
  });

  test('a lock just as the app starts: the password is not fetched after it', () async {
    await made('lws');
    final open = m.openAll();
    await m.fullyLock();
    await open;
    expectLocked();
    m.openWalletFilesAndSync();
    await m.bootstrap();
    await pumpEventQueue();
    expectLocked();
    expect(wallet.isLoaded, isFalse);
  });

  test('a lock before the last unlock got to the keys takes the cache password too', () async {
    await saveSyncFrequency(SyncFrequency.periodic);
    await made('node');
    await m.openAll();
    AppSession.markUnlocked();
    await m.armAppLockRelock();
    expect(wallet.isViewOnly, isTrue);

    final asked = Completer<void>();
    final given = Completer<void>();
    WalletManager.claimWalletFiles = () {
      if (!asked.isCompleted) asked.complete();
      return given.future;
    };
    addTearDown(() => WalletManager.claimWalletFiles = null);
    await m.loadStoredPassword();
    AppSession.markUnlocked();
    final open = m.openAll();
    await asked.future;
    expect(wallet.hasCachePassword, isTrue, reason: 'read for the balances');
    await m.armAppLockRelock();
    expect(wallet.hasCachePassword, isFalse);
    given.complete();
    await open;
    expectLocked();
  });

  test('a delete does not wait for a server either', () async {
    await made('lws');
    await m.openAll();
    final asking = backend.hold('refresh');
    final asked = wallet.refreshTask();
    await asking;
    final watch = Stopwatch()..start();
    await m.deleteAll();
    expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
    expect(wallet.isLoaded, isFalse);
    await asked;
  });
}
