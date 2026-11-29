@Tags(['devnet'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_ethereum/wallet_ethereum.dart';
import 'package:wallet_infra/testing.dart';
import 'package:wallet_infra/wallet_infra.dart';
import 'package:web3dart/crypto.dart' show keccak256;

/// The chain watch against a real node: a local anvil, never a public one.
///
/// Opt-in. Start anvil (its default accounts and mnemonic), deploy a minimal
/// ERC-20 from account 1 that has `transfer` and
/// `transferTwice(address,uint256,uint256)`, then:
///
///     ETH_DEVNET_URL=http://127.0.0.1:8545 ETH_DEVNET_TOKEN=0x… \
///       flutter test --tags devnet test/devnet_test.dart
///
/// The wallets reach anvil through a counting proxy in this process, so the
/// test also says how many requests and connections a refresh costs.
const _mnemonic = 'test test test test test test test test test test test junk';

/// Anvil's accounts 0 (the wallet) and 1 (everyone else).
const _me = '0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266';
const _theirs = '0x70997970c51812dc3a010c7d01b50e0d17dc79c8';

final _node = Platform.environment['ETH_DEVNET_URL'];
final _token = Platform.environment['ETH_DEVNET_TOKEN']?.toLowerCase();

/// Forwards to the node, counting requests (a batch counts once) and the
/// connections they came on.
class _CountingProxy {
  _CountingProxy._(this._server);

  final HttpServer _server;
  final _client = HttpClient();
  int requests = 0;
  int batches = 0;
  final Set<int> connections = {};
  final List<String> methods = [];

  String get url => 'http://127.0.0.1:${_server.port}';

  static Future<_CountingProxy> start(String target) async {
    final proxy = _CountingProxy._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));
    proxy._server.listen((request) async {
      proxy.requests++;
      proxy.connections.add(request.connectionInfo!.remotePort);
      final body = await utf8.decoder.bind(request).join();
      final decoded = jsonDecode(body);
      if (decoded is List) {
        proxy.batches++;
        proxy.methods.add('[${decoded.map((c) => c['method']).join(',')}]');
      } else {
        proxy.methods.add('${decoded['method']}');
      }
      final upstream = await proxy._client.postUrl(Uri.parse(target));
      upstream.headers.contentType = ContentType.json;
      upstream.write(body);
      final answer = await upstream.close();
      request.response.headers.contentType = ContentType.json;
      request.response.write(await utf8.decoder.bind(answer).join());
      await request.response.close();
    });
    return proxy;
  }

  void reset() {
    requests = 0;
    batches = 0;
    connections.clear();
    methods.clear();
  }

  Future<void> close() async {
    _client.close(force: true);
    await _server.close(force: true);
  }
}

/// A JSON-RPC call straight to the node (not counted).
Future<Object?> _rpc(String method, List<Object?> params) async {
  final client = HttpClient();
  try {
    final request = await client.postUrl(Uri.parse(_node!));
    request.headers.contentType = ContentType.json;
    request.write(jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': method, 'params': params}));
    final reply = jsonDecode(await utf8.decoder.bind(await request.close()).join()) as Map;
    if (reply['error'] != null) throw StateError('$method: ${reply['error']}');
    return reply['result'];
  } finally {
    client.close();
  }
}

/// A transaction from anvil's unlocked account 1, mined at once.
Future<void> _fromTheirs({String? to, BigInt? value, String? data}) => _rpc('eth_sendTransaction', [
  {
    'from': _theirs,
    'to': to,
    if (value != null) 'value': '0x${value.toRadixString(16)}',
    'data': ?data,
  },
]);

Future<void> _mine(int blocks) => _rpc('anvil_mine', ['0x${blocks.toRadixString(16)}']);

String _selector(String signature) {
  final hash = keccak256(utf8.encode(signature));
  return hash.sublist(0, 4).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}

String _word(Object v) => switch (v) {
  final String a => a.substring(2).toLowerCase().padLeft(64, '0'),
  final BigInt n => n.toRadixString(16).padLeft(64, '0'),
  _ => throw ArgumentError(v),
};

void main() {
  late Directory tmp;
  late _CountingProxy proxy;
  late List<TxDetails> announced;
  final eth = BigInt.parse('1000000000000000000');

  setUpAll(() => WalletFileCrypto.kdf = const FastTestPbkdf2());
  tearDownAll(() => WalletFileCrypto.kdf = const WebCryptoPbkdf2());

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('eth_devnet');
    SharedPreferencesService.store = MemoryPreferenceStore();
    WalletSecrets.store = MemorySecretStore();
    WalletAppConfig.install(WalletAppConfig.spice, directories: FixedDirectories(tmp));
    proxy = await _CountingProxy.start(_node!);
    announced = [];
    CryptoWallet.incomingTxNotifier = (tx, coin) => announced.add(tx);
  });

  tearDown(() async {
    EthereumRpcClient.resetSharedForTesting();
    CryptoWallet.resetInjectablesForTesting();
    WalletAppConfig.resetForTesting();
    SharedPreferencesService.resetForTesting();
    WalletSecrets.resetForTesting();
    await proxy.close();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  Future<T> ready<T extends EthereumChainWallet>(T w) async {
    addTearDown(w.dispose);
    await w.restoreFromSeed(
      seed: const Bip39Seed(_mnemonic),
      from: RestorePoint.date(DateTime.utc(2026, 1, 1)),
      password: 'pw',
    );
    w.setConnection(address: proxy.url, proxyPort: '', useTor: false);
    await w.connectToDaemon();
    await w.refresh();
    await TxNotificationStore.write(
      WalletAppConfig.instance.prefKeyNamer(w.coinSymbol, 'txNotificationState'),
      TxNotificationState(
        cutoff: DateTime.now().millisecondsSinceEpoch ~/ 1000 - 60,
        announcedHashes: const [],
      ),
    );
    return w;
  }

  EthereumChainWallet native() => EthereumChainWallet(
    chainId: 31337,
    coinSymbol: 'ETH',
    blockchainName: 'Anvil',
    iconAsset: '',
    connectionAddressExample: '',
    isTestnet: true,
  );

  Erc20ChainWallet token() => Erc20ChainWallet(
    chainId: 31337,
    coinSymbol: 'TT',
    blockchainName: 'Anvil',
    assetName: 'Test Token',
    iconAsset: '',
    isTestnet: true,
    tokenContractAddress: _token!,
    tokenDecimals: 18,
    parentCoinSymbol: 'ETH',
  );

  Future<void> cycle(CryptoWallet w) async {
    await w.refresh();
    await w.loadAllStats();
  }

  test(
    'native: a payment is announced from the balance, our own send is not',
    skip: _node == null ? 'set ETH_DEVNET_URL to a local anvil' : false,
    () async {
      final w = await ready(native());

      await _fromTheirs(to: _me, value: eth * BigInt.from(3) ~/ BigInt.two);
      await cycle(w);
      await w.notifyNewIncomingTxs();
      expect(announced.single.amountBaseUnits, eth * BigInt.from(3) ~/ BigInt.two);

      final send = await w.createTx(_theirs, eth ~/ BigInt.from(10), false);
      await w.commitTx(send, _theirs);
      await cycle(w);
      await w.notifyNewIncomingTxs();
      expect(announced, hasLength(1), reason: 'a send of ours is not news');
      final sent = w.txHistory.single;
      expect(sent.direction, txDirectionOutgoing);
      expect(sent.status, TxStatus.ok);
      expect(sent.height, greaterThan(0), reason: 'its receipt was read');
    },
  );

  test(
    'token: transfers from the logs, a reorganization undone',
    skip: _node == null || _token == null ? 'set ETH_DEVNET_URL and ETH_DEVNET_TOKEN' : false,
    () async {
      final w = await ready(token());
      await w.loadAllStats();
      // The node keeps its state between runs; amounts are relative to this.
      final start = w.totalBalanceBaseUnits!;

      // Two transfers to us in one transaction.
      await _fromTheirs(
        to: _token,
        data:
            '0x${_selector('transferTwice(address,uint256,uint256)')}'
            '${_word(_me)}${_word(eth * BigInt.from(3))}${_word(eth * BigInt.from(4))}',
      );
      await cycle(w);
      final incoming = w.txHistory.where((t) => t.direction == txDirectionIncoming).toList();
      expect(incoming, hasLength(2));
      expect(incoming.first.hash, incoming.last.hash, reason: 'one transaction');
      expect(w.totalBalanceBaseUnits! - start, eth * BigInt.from(7));
      await w.notifyNewIncomingTxs();
      expect(announced, isNotEmpty);

      // Our own send: listed once, not again from its log.
      final send = await w.createTx(_theirs, eth, false);
      await w.commitTx(send, _theirs);
      await cycle(w);
      expect(w.txHistory.where((t) => t.direction == txDirectionOutgoing), hasLength(1));
      expect(w.totalBalanceBaseUnits! - start, eth * BigInt.from(6));

      // A transfer, then a reorganization without it.
      final snapshot = await _rpc('evm_snapshot', []);
      await _fromTheirs(to: _token, data: erc20TransferData(_me, eth * BigInt.from(5)));
      await cycle(w);
      expect(w.txHistory.where((t) => t.direction == txDirectionIncoming), hasLength(3));
      await _rpc('evm_revert', [snapshot]);
      await _mine(2);
      await cycle(w);
      expect(w.txHistory.where((t) => t.direction == txDirectionIncoming), hasLength(2));
      expect(w.totalBalanceBaseUnits! - start, eth * BigInt.from(6));
    },
  );

  test(
    'a quiet refresh of the coin and a token: a few requests, one connection',
    skip: _node == null || _token == null ? 'set ETH_DEVNET_URL and ETH_DEVNET_TOKEN' : false,
    () async {
      final coin = await ready(native());
      final tt = await ready(token());
      proxy.reset();

      const ticks = 5;
      for (var i = 0; i < ticks; i++) {
        await _mine(1);
        await Future.wait([cycle(coin), cycle(tt)]);
      }

      // ignore: avoid_print
      print(
        '$ticks ticks: ${proxy.requests} requests (${proxy.batches} batches), '
        '${proxy.connections.length} connection(s): ${proxy.methods.take(6).join(' ')}',
      );
      // Head (shared), the account (shared), the token's batch.
      expect(proxy.requests, lessThanOrEqualTo(3 * ticks));
      expect(proxy.connections, hasLength(1));
      expect(proxy.methods, isNot(contains('eth_getBalance')), reason: 'only inside batches');
    },
  );
}
