import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_infra/testing.dart';
import 'package:wallet_infra/wallet_infra.dart';
import 'package:wallet_monero/wallet_monero.dart';

/// The backend's change notices: a push from the light-wallet feed (or the end
/// of a sync) reaches the screen at once, not on the next 20-second refresh.
void main() {
  late Directory tmp;
  late FakeMoneroBackend backend;
  late MoneroWallet wallet;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('monero_change_notice');
    SharedPreferencesService.store = MemoryPreferenceStore();
    WalletSecrets.store = MemorySecretStore();
    WalletAppConfig.install(WalletAppConfig.skylight, directories: FixedDirectories(tmp));
    useTestCaBundle();
    backend = FakeMoneroBackend();
    wallet = MoneroWallet(backend: backend);
    // Every history read also provisions the next receive subaddress with the
    // light-wallet server (`upsert_subaddrs`). Answer it here: left to the
    // network it fails, so each read retries it, which reaches out from a unit
    // test and makes a read outlast [settle].
    wallet.postJson = (url, body) async => 200;
  });

  tearDown(() {
    wallet.dispose();
    WalletAppConfig.resetForTesting();
    CaBundle.resetForTesting();
    SharedPreferencesService.resetForTesting();
    WalletSecrets.resetForTesting();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  /// An open, connected light-wallet wallet, read once; its handle.
  Future<NativeHandle> openRead() async {
    wallet.setConnection(
      address: 'lws.example.com:18090',
      proxyPort: '',
      useTor: false,
      connectionType: 'lws',
    );
    backend.existingWalletPaths.add(await wallet.walletPathForType('lws'));
    await wallet.openExisting(password: 'pw');
    await wallet.connectToDaemonImpl(address: 'l:18090');
    await wallet.loadAllStats();
    return NativeHandle(backend.walletPasswords.keys.last);
  }

  /// Let the notice's read run to its end.
  Future<void> settle() async {
    for (var i = 0; i < 50; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  test('a notice for this wallet reads it at once, with no timer', () async {
    final handle = await openRead();
    expect(wallet.totalBalanceBaseUnits, BigInt.zero);

    // The feed delivered a payment: the native wallet has it, the app does not.
    backend.balanceValue = BigInt.from(70000);
    backend.emitWalletChange(handle);
    await settle();

    expect(wallet.totalBalanceBaseUnits, BigInt.from(70000));
  });

  test('notices during a read become one more read, not one each', () async {
    final handle = await openRead();
    final before = backend.countOf('historyRefresh');

    for (var i = 0; i < 5; i++) {
      backend.emitWalletChange(handle);
    }
    await settle();

    // The first notice starts a read; the four that arrive while it runs are
    // folded into a single read after it.
    expect(backend.countOf('historyRefresh') - before, 2);
  });

  test('a notice during a history read gets a read of its own, not that one', () async {
    await openRead();
    final before = backend.countOf('historyRefresh');
    final gate = backend.pauseNextHistoryRefresh = Completer<void>();
    final started = backend.historyRefreshStarted = Completer<void>();

    // The timer's read is under way when the feed pushes a payment.
    final timerRead = wallet.refreshTxHistory();
    await started.future;
    final noticeRead = wallet.refreshTxHistory();
    gate.complete();
    await Future.wait([timerRead, noticeRead]);

    expect(backend.countOf('historyRefresh') - before, 2, reason: 'one more after it');
  });

  test("another wallet's notice, or one after dispose, reads nothing", () async {
    final handle = await openRead();
    final before = backend.countOf('historyRefresh');

    backend.emitWalletChange(NativeHandle(handle.id + 1000));
    await settle();
    expect(backend.countOf('historyRefresh'), before, reason: 'not this wallet');

    wallet.dispose();
    backend.emitWalletChange(handle);
    await settle();
    expect(backend.countOf('historyRefresh'), before, reason: 'disposed');
    // tearDown disposes again; a second dispose must be harmless.
    wallet = MoneroWallet(backend: backend);
  });
}
