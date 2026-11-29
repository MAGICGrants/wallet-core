import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_infra/testing.dart';
import 'package:wallet_infra/wallet_infra.dart';
import 'package:wallet_monero/wallet_monero.dart';

/// An unattended light-wallet run (Continuous Sync, Background sync) holds no
/// wallet password, so it follows the server with the address and view key
/// alone: a view-only session where the backend has one, otherwise a request
/// to the server on every refresh.
void main() {
  late Directory tmp;
  late FakeMoneroBackend backend;
  late MoneroWallet main;
  late MoneroWallet run;
  late List<String> asked;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('view_only_lws_session');
    SharedPreferencesService.store = MemoryPreferenceStore();
    WalletSecrets.store = MemorySecretStore();
    WalletAppConfig.install(WalletAppConfig.skylight, directories: FixedDirectories(tmp));
    useTestCaBundle();
    backend = FakeMoneroBackend();

    // The app, unlocked, keeps the view-only credential for unattended runs.
    main = MoneroWallet(backend: backend);
    main.setConnection(
      address: 'lws.example.com:18090',
      proxyPort: '',
      useTor: false,
      connectionType: 'lws',
    );
    backend.existingWalletPaths.add(await main.walletPathForType('lws'));
    await main.openExisting(password: 'pw');
    await main.prepareViewOnly();
    await main.closeFiles();

    // A second isolate over the same keystore, with no password.
    run = MoneroWallet(backend: backend)..markUnattended();
    run.setConnection(
      address: 'lws.example.com:18090',
      proxyPort: '',
      useTor: false,
      connectionType: 'lws',
    );
    asked = [];
    run.postJsonForBody = (url, body) async {
      asked.add(url.path);
      return (
        status: 200,
        body: '{"blockchain_height": 10, "scanned_height": 10, "transactions": []}',
      );
    };
  });

  tearDown(() {
    run.dispose();
    main.dispose();
    WalletAppConfig.resetForTesting();
    CaBundle.resetForTesting();
    SharedPreferencesService.resetForTesting();
    WalletSecrets.resetForTesting();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  Future<void> settle() async {
    for (var i = 0; i < 50; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  test('with a session in the backend: no file, no spend key, and a push reads at once', () async {
    backend.lwsViewOnlySessions = true;
    final opensBefore = backend.opens.length;

    expect(await run.openViewOnly(), isTrue);
    final open = backend.lwsViewOnlyOpens.single;
    expect(open.viewKey, backend.secretViewKeyValue);
    expect(open.address, isNotEmpty);
    expect(backend.opens.length, opensBefore, reason: 'no wallet file opened');
    expect(run.isBackgroundWallet, isTrue, reason: 'never asked for a tx key or a snapshot');
    expect(run.isViewOnlyCheck, isFalse, reason: 'the session, not the one-off request');

    // An ordinary light-wallet connect, to the server the app uses.
    await run.connectToDaemonImpl(address: 'lws.example.com:18090');
    expect(backend.initCalls.last.daemonAddress, 'https://lws.example.com:18090');
    expect(asked, isEmpty, reason: 'the session logs in itself');

    // The feed brought a payment: the native session posts a change notice.
    await run.loadAllStats();
    backend.balanceValue = BigInt.from(70000);
    backend.emitWalletChange(NativeHandle(backend.lwsViewOnlyWallets.single));
    await settle();
    expect(run.totalBalanceBaseUnits, BigInt.from(70000));

    await run.closeFiles();
    expect(backend.closedWallets, contains(backend.lwsViewOnlyWallets.single));
  });

  test('a backend without one: the run asks the server on every refresh', () async {
    expect(await run.openViewOnly(), isTrue);
    expect(run.isViewOnlyCheck, isTrue);

    // A cycle: connect (which asks), then the refresh after it (which does
    // not ask again); then two more cycles' refreshes, however soon.
    await run.connectToDaemonImpl(address: 'lws.example.com:18090');
    await run.refresh();
    await run.refresh();
    await run.refresh();
    // Once was all an unattended run used to get: the base class connects
    // only while disconnected, and refresh did nothing for the check.
    expect(asked, ['/get_address_txs', '/get_address_txs', '/get_address_txs']);
  });

  test('without a kept credential there is nothing to follow', () async {
    await main.forgetViewOnly();
    backend.lwsViewOnlySessions = true;
    expect(await run.openViewOnly(), isFalse);
    expect(backend.lwsViewOnlyOpens, isEmpty);
  });
}
