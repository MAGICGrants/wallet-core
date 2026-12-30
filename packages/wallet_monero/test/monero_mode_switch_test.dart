import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_domain/testing.dart';
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_infra/testing.dart';
import 'package:wallet_infra/wallet_infra.dart';
import 'package:wallet_monero/wallet_monero.dart';

/// The LWS↔node switch: `applyConnectionChange` and
/// `_rebuildForConnectionType`.
///
/// This runs when the user changes server type in the settings form. Both
/// modes open the same wallet: it is closed and opened again in the other mode,
/// under the password it has. Nothing is restored from the seed and nothing is
/// deleted, whichever way the switch goes and wherever it fails.

const _polyseed = 'aa bb cc dd ee ff gg hh ii jj kk ll mm nn oo pp'; // 16 words
const _legacy25 =
    'sequence atlas unveil summon pebbles tuesday beer rudely snake rockets '
    'different fuselage woven tagged bested dented pastry unusual sober '
    'hidden ritual older okay dolphin okay';
const _password = 'the-existing-password';

void main() {
  setUpAll(() => MoneroSeedCodec.current = const RecordedSeedCodec());
  tearDownAll(() => MoneroSeedCodec.current = null);

  late Directory tmp;
  late FakeMoneroBackend backend;
  late MoneroWallet wallet;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('mode_switch');
    SharedPreferencesService.store = MemoryPreferenceStore();
    WalletSecrets.store = MemorySecretStore();
    WalletAppConfig.install(WalletAppConfig.skylight, directories: FixedDirectories(tmp));
    // Stands in for the packaged CA bundle, which needs a Flutter binding to load.
    useTestCaBundle();
    backend = FakeMoneroBackend();
    wallet = MoneroWallet(backend: backend);
  });

  tearDown(() {
    wallet.dispose();
    WalletAppConfig.resetForTesting();
    CaBundle.resetForTesting();
    SharedPreferencesService.resetForTesting();
    WalletSecrets.resetForTesting();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  void connect(String type) => wallet.setConnection(
    address: type == 'node' ? 'node.example.com:18081' : 'lws.example.com:18090',
    proxyPort: '',
    useTor: false,
    connectionType: type,
  );

  Future<String> walletPath() => wallet.resolveWalletPath();

  /// Opens a wallet in [mode] whose seed is [seed], then clears the recording so
  /// each test asserts only what the switch itself did.
  Future<void> openIn(String mode, {String seed = _legacy25}) async {
    connect(mode);
    await wallet.restoreFromSeed(
      seed: seed.split(' ').length == 16 ? PolyseedSeed(seed) : MoneroLegacySeed(seed),
      from: RestorePoint.height(2_800_000),
      password: _password,
    );
    backend.reset();
    backend.existingWalletPaths.add(await walletPath());
  }

  void expectNothingMadeOrDeleted() {
    expect(backend.legacyRestores, isEmpty);
    expect(backend.polyseedRestores, isEmpty);
    expect(backend.migrations, isEmpty);
    expect(backend.deletedWallets, isEmpty);
    expect(backend.asideWallets, isEmpty);
  }

  group('a switch opens the same wallet in the other mode', () {
    for (final (from, to, kind) in [
      ('lws', 'node', MoneroManagerKind.node),
      ('node', 'lws', MoneroManagerKind.lws),
    ]) {
      for (final seed in [_legacy25, _polyseed]) {
        test('$from to $to, ${seed.split(' ').length} words', () async {
          await openIn(from, seed: seed);

          connect(to);
          await wallet.applyConnectionChange(password: _password);

          final open = backend.opens.single;
          expect((open.path, open.password, open.kind), (await walletPath(), _password, kind));
          expect(wallet.isLoaded, isTrue);
          expectNothingMadeOrDeleted();
        });
      }
    }

    test('what was scanned is stored, then the wallet closed, then opened', () async {
      await openIn('lws');

      connect('node');
      await wallet.applyConnectionChange(password: _password);

      // Two wallets open on one seed means two sync loops writing one file.
      final order = [
        for (final c in backend.calls)
          if (const {'store', 'closeWallet', 'openWallet'}.contains(c)) c,
      ];
      expect(order.take(3), ['store', 'closeWallet', 'openWallet']);
    });

    test('a switch killed at any point leaves a wallet the next launch opens', () async {
      // The form persists the new type *before* the switch. Whatever happens
      // after that, the one wallet is there, and opens in the mode chosen.
      await openIn('lws');
      connect('node');
      await wallet.persistCurrentConnection();

      final fresh = MoneroWallet(backend: backend);
      addTearDown(fresh.dispose);
      expect(await fresh.hasExistingWallet(), isTrue);
      await fresh.openExisting(password: _password);
      expect(backend.opens.last.kind, MoneroManagerKind.node);
      expect(fresh.connectionAddress, 'node.example.com:18081');
      expectNothingMadeOrDeleted();
    });

    test('an open that fails leaves the wallet closed, and says why', () async {
      await openIn('lws');
      backend.openProblem = (_, _) => WalletFileProblem.io;

      connect('node');
      await expectLater(
        wallet.applyConnectionChange(password: _password),
        throwsA(isA<WalletFileException>()),
      );
      expect(wallet.isLoaded, isFalse);
      expectNothingMadeOrDeleted();

      backend.openProblem = null;
      await wallet.openExisting(password: _password);
      expect(wallet.isLoaded, isTrue);
    });
  });

  group('when no rebuild is needed', () {
    test('the same mode re-applied opens and recovers nothing', () async {
      await openIn('lws');

      connect('lws');
      await wallet.applyConnectionChange(password: _password);

      // Changing the server *address* within a mode must not reopen the wallet.
      expect(backend.opens, isEmpty);
      expect(backend.legacyRestores, isEmpty);
      expect(backend.called('closeWallet'), isFalse);
    });

    test('a different address in the same mode is not a rebuild', () async {
      await openIn('lws');

      wallet.setConnection(
        address: 'other-lws.example.com:18090',
        proxyPort: '',
        useTor: false,
        connectionType: 'lws',
      );
      await wallet.applyConnectionChange(password: _password);

      expect(backend.legacyRestores, isEmpty);
      expect(backend.called('closeWallet'), isFalse);
    });

    test('an unopened wallet rebuilds nothing', () async {
      connect('lws');

      await wallet.applyConnectionChange(password: _password);

      // `needsRebuildForCurrentConnection` is false with no wallet open, so
      // this is the settings form applied before onboarding finished.
      expect(backend.legacyRestores, isEmpty);
      expect(backend.opens, isEmpty);
    });
  });

  group('state that must not survive the switch', () {
    test('the cached daemon height is cleared', () async {
      await openIn('node');
      backend.chainHeight = 3_000_000;
      backend.walletHeight = 2_900_000;
      backend.synchronizedValue = false;
      await wallet.connectToDaemonImpl(address: 'n:18081');
      await wallet.loadSyncedHeight();
      await wallet.daemonHeightFetch;
      expect(wallet.syncBlocksRemaining, isNotNull);

      connect('lws');
      await wallet.applyConnectionChange(password: _password);

      // The old mode's daemon height describes a chain view this wallet no
      // longer has; left cached it drives a sync-progress bar for the wrong
      // wallet. LWS reports null regardless, which is the check here.
      expect(wallet.syncBlocksRemaining, isNull);
    });

    test('the loaded mode is updated, so a second switch back also rebuilds', () async {
      await openIn('lws');

      connect('node');
      await wallet.applyConnectionChange(password: _password);
      expect(backend.opens, hasLength(1));

      // Switching back must be seen as a change again. If `_loadedKind` were
      // left stale the predicate would report "no rebuild needed" and the
      // wallet would keep using the node while the UI said LWS.
      connect('lws');
      await wallet.applyConnectionChange(password: _password);
      expect(backend.opens.map((o) => o.kind), [
        MoneroManagerKind.node,
        MoneroManagerKind.lws,
      ], reason: 'the switch back is a rebuild too');
    });
  });

  group('the refresh/connection timers do not race the rebuild', () {
    // Regression: the 20s refresh timer calls store() on the native wallet. If
    // it fires while applyConnectionChange is closing that wallet to rebuild it,
    // store() runs on a freed handle; a SIGSEGV in the native lib, not a Dart
    // exception. The rebuild must hold the timers off until the close is done.
    test('a timer tick during the close is a no-op', () async {
      await openIn('lws'); // legacy-seed wallet in LWS mode
      connect('node');
      backend.calls.clear();

      final closeGate = Completer<void>();
      backend.pauseNextClose = closeGate;
      backend.closeStarted = Completer<void>();

      // Start the switch; it suspends sync, then blocks in closeWallet with the
      // handle mid-free.
      final rebuild = wallet.applyConnectionChange(password: _password);
      await backend.closeStarted!.future;

      final callsAtClose = List.of(backend.calls);

      // Drive the timers by hand, the way the periodic ones would fire here.
      await wallet.refreshTask();
      await wallet.checkConnectionTask();

      // Neither touched the wallet: no store(), no connectivity probe
      // while the handle is being freed.
      expect(
        backend.calls,
        callsAtClose,
        reason: 'refresh/connection ticks must not touch the wallet during a rebuild',
      );

      closeGate.complete();
      await rebuild;
    });
  });
}
