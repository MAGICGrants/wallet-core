import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_domain/testing.dart';
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_infra/testing.dart';
import 'package:wallet_infra/wallet_infra.dart';
import 'package:wallet_monero/wallet_monero.dart';

/// A light-wallet server's refusal of a subaddress is saved, and describes that
/// server as it was. Its operator can raise the limit, and the user can pick
/// another server, so it must not outlast the next load: with index 1 refused
/// there is no subaddress to show, and with a later one refused a used address
/// stays up.
///
/// Subaddress N is '8NNN…', so that each is told from the others.
class _IndexedAddressBackend extends FakeMoneroBackend {
  @override
  Future<String> address(NativeHandle wallet, {int accountIndex = 0, int addressIndex = 0}) async {
    await super.address(wallet, accountIndex: accountIndex, addressIndex: addressIndex);
    return addressIndex == 0 ? '4${'0' * 94}' : '8${'$addressIndex' * 94}';
  }
}

NativeTxInfo _receivedAt(int index) => NativeTxInfo(
  direction: txDirectionIncoming,
  hash: 'tx$index',
  amount: BigInt.from(1500000000000),
  fee: BigInt.zero,
  timestamp: 1700000000,
  blockHeight: 3000000,
  confirmations: 10,
  subaddrAccount: 0,
  subaddrIndex: '$index',
  isPending: false,
  isFailed: false,
  paymentId: '',
  txKey: '',
);

void main() {
  setUpAll(() => MoneroSeedCodec.current = const RecordedSeedCodec());
  tearDownAll(() => MoneroSeedCodec.current = null);

  late Directory tmp;
  late _IndexedAddressBackend backend;
  late MoneroWallet wallet;

  /// The indexes the server was asked for. Each request carries the view key.
  late List<int> asked;

  /// The last index the server accepts, as `--max-subaddresses` sets it.
  late int limit;

  /// Answered instead, whatever the index: an outage, or an account that waits
  /// for the operator's approval.
  int? status;

  Future<int> server(Uri url, String body) async {
    final index = int.parse(RegExp(r'\[0,(\d+)\]').firstMatch(body)![1]!);
    asked.add(index);
    return status ?? (index <= limit ? 200 : 409);
  }

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('subaddress_refusal');
    SharedPreferencesService.store = MemoryPreferenceStore();
    WalletSecrets.store = MemorySecretStore();
    WalletAppConfig.install(WalletAppConfig.spice, directories: FixedDirectories(tmp));
    useTestCaBundle();
    backend = _IndexedAddressBackend();
    wallet = MoneroWallet(backend: backend);
    asked = [];
    limit = 20000;
    status = null;
  });

  tearDown(() {
    wallet.dispose();
    WalletAppConfig.resetForTesting();
    CaBundle.resetForTesting();
    SharedPreferencesService.resetForTesting();
    WalletSecrets.resetForTesting();
    TorSettingsService.sharedInstance.resetForTesting();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  void connect(String address) =>
      wallet.setConnection(address: address, proxyPort: '', useTor: false, connectionType: 'lws');

  /// The app started (again): a new wallet object, and what was saved.
  Future<void> start() async {
    wallet.dispose();
    wallet = MoneroWallet(backend: backend)..postJson = server;
    connect('127.0.0.1:18090');
    backend.existingWalletPaths.add(await wallet.resolveWalletPath());
    await wallet.openExisting(password: 'pw');
    await wallet.load();
    asked.clear();
  }

  group('a refused subaddress is asked for again', () {
    test('once the server allows subaddresses', () async {
      limit = 0;
      await start();
      expect(wallet.serverSupportsSubaddresses, isFalse);
      expect(wallet.unusedSubaddress, isNull);

      limit = 20000;
      await start();
      expect(wallet.serverSupportsSubaddresses, isTrue);
      expect(wallet.unusedSubaddressIndexIsSupported, isTrue);
      expect(wallet.unusedSubaddress?.index, 1);
    });

    test('once the server allows more of them', () async {
      backend.transactions = [_receivedAt(1), _receivedAt(2)];
      limit = 2;
      await start();
      expect(wallet.unusedSubaddress?.index, 2, reason: 'a used one, for want of the next');

      limit = 20000;
      await start();
      expect(wallet.unusedSubaddress?.index, 3);
    });

    test('of another server', () async {
      limit = 0;
      await start();

      limit = 20000;
      connect('127.0.0.1:18099');
      await wallet.load();
      expect(wallet.unusedSubaddress?.index, 1);
    });

    test('once the account is approved', () async {
      status = 403;
      await start();
      expect(wallet.unusedSubaddress, isNull);

      status = null;
      await wallet.load();
      expect(wallet.unusedSubaddress?.index, 1);
    });
  });

  group('an outage is not a refusal', () {
    for (final code in [502, 503, 504]) {
      test('$code on the first ask', () async {
        status = code;
        await start();
        expect(wallet.serverSupportsSubaddresses, isNull);
        expect(wallet.unusedSubaddressIndexIsSupported, isNull);

        status = null;
        await wallet.load();
        expect(wallet.unusedSubaddress?.index, 1);
      });
    }

    test('with a subaddress up, it stays', () async {
      await start();
      status = 503;
      await wallet.load();
      expect(wallet.serverSupportsSubaddresses, isTrue);
      expect(wallet.unusedSubaddress?.index, 1);
    });

    test('as a payment moves the index on, the next read asks again', () async {
      await start();
      status = 503;
      backend.transactions = [_receivedAt(1)];
      await wallet.loadTxHistory();

      status = null;
      await wallet.loadTxHistory();
      expect(wallet.unusedSubaddress?.index, 2);
    });
  });

  group('the view key is sent no more than it has to be', () {
    test('a server without subaddresses is asked once a load', () async {
      limit = 0;
      await start();
      await wallet.load();
      expect(asked, [1]);
    });

    test('a refused index is asked for once a load, and not at a read of the history', () async {
      backend.transactions = [_receivedAt(1), _receivedAt(2)];
      limit = 2;
      await start();
      await wallet.load();
      expect(asked, [1, 3]);

      asked.clear();
      await wallet.loadTxHistory();
      expect(asked, isEmpty);
    });

    test('an accepted index is not asked for again', () async {
      backend.transactions = [_receivedAt(1), _receivedAt(2)];
      await start();
      await wallet.load();
      expect(asked, [1], reason: 'whether there are subaddresses at all, and not index 3');
    });
  });
}
