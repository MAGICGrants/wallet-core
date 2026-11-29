import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_ethereum/wallet_ethereum.dart';

/// [EthereumRpcClient] against a loopback JSON-RPC node: what goes over the
/// wire, on how many connections.
class _Node {
  _Node._(this._server);

  final HttpServer _server;
  final List<Object?> bodies = [];
  final Set<int> connections = {};
  bool batches = true;

  /// What a method answers, given its params.
  final Map<String, Object? Function(List<dynamic>)> methods = {
    'eth_blockNumber': (_) => '0x10',
    'eth_getBalance': (p) => '0xde0b6b3a7640000',
    'eth_getTransactionCount': (p) => '0x7',
  };

  String get url => 'http://127.0.0.1:${_server.port}';

  static Future<_Node> start() async {
    final node = _Node._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));
    node._server.listen((request) async {
      node.connections.add(request.connectionInfo!.remotePort);
      final body = jsonDecode(await utf8.decoder.bind(request).join());
      node.bodies.add(body);
      Object? answer(Map<dynamic, dynamic> call) {
        final method = node.methods[call['method']];
        return method == null
            ? {
                'jsonrpc': '2.0',
                'id': call['id'],
                'error': {'code': -32601, 'message': 'no'},
              }
            : {'jsonrpc': '2.0', 'id': call['id'], 'result': method(call['params'] as List)};
      }

      final Object? reply = body is List
          ? node.batches
                ? [for (final c in body.reversed) answer(c as Map)]
                : {
                    'jsonrpc': '2.0',
                    'id': null,
                    'error': {'code': -32600, 'message': 'no batch'},
                  }
          : answer(body as Map);
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(reply));
      await request.response.close();
    });
    return node;
  }

  Future<void> close() => _server.close(force: true);
}

void main() {
  late _Node node;

  setUp(() async => node = await _Node.start());
  tearDown(() async {
    EthereumRpcClient.resetSharedForTesting();
    await node.close();
  });

  EthereumRpcClient client() => EthereumRpcClient()..configure(url: node.url);

  test('balance and nonce at a block go in one batch, matched by id', () async {
    final account = await client().accountAt('0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266', 16);

    expect(account.balance, BigInt.parse('1000000000000000000'));
    expect(account.nonce, 7);
    final batch = node.bodies.single as List;
    expect(batch.map((c) => (c as Map)['method']), ['eth_getBalance', 'eth_getTransactionCount']);
    // Pinned to the block, not `latest` or `pending`.
    expect(batch.map((c) => ((c as Map)['params'] as List).last), ['0x10', '0x10']);
  });

  test('clients of one endpoint share its connection and its answers', () async {
    final eth = client();
    final token = client();
    for (var i = 0; i < 3; i++) {
      await eth.chainId().catchError((Object _) => 0);
    }
    final heads = await Future.wait([eth.blockNumber(), token.blockNumber()]);
    final accounts = await Future.wait([
      eth.accountAt('0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266', 16),
      token.accountAt('0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266', 16),
    ]);

    expect(heads, [16, 16]);
    expect(accounts.first.nonce, accounts.last.nonce);
    final methods = node.bodies.map((b) => b is List ? 'batch' : (b as Map)['method']).toList();
    expect(methods.where((m) => m == 'eth_blockNumber'), hasLength(1));
    expect(methods.where((m) => m == 'batch'), hasLength(1));
    expect(node.connections, hasLength(1), reason: 'kept alive');
  });

  test('a node that takes no batches is asked one call at a time', () async {
    node.batches = false;
    final account = await client().accountAt('0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266', 16);
    expect(account.nonce, 7);
    expect(node.bodies.skip(1).map((b) => (b as Map)['method']), [
      'eth_getBalance',
      'eth_getTransactionCount',
    ]);
  });

  test('token state: balance and both directions of transfer logs in one request', () async {
    const me = '0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266';
    const theirs = '0x70997970c51812dc3a010c7d01b50e0d17dc79c8';
    const token = '0x6b175474e89094c44da98b954eedeac495271d0f';
    String topic(String a) => '0x${a.substring(2).padLeft(64, '0')}';
    Map<String, Object?> log(
      String from,
      String to,
      String value,
      int index, {
      bool removed = false,
    }) => {
      'address': token,
      'topics': [erc20TransferTopic, topic(from), topic(to)],
      'data': value,
      'transactionHash': '0xab',
      'logIndex': '0x${index.toRadixString(16)}',
      'blockNumber': '0x10',
      'blockTimestamp': '0x6553f100',
      'removed': removed,
    };
    node.methods['eth_call'] = (_) => '0x05';
    node.methods['eth_getLogs'] = (p) {
      final topics = ((p.single as Map)['topics'] as List);
      return topics.length == 3
          ? [log(theirs, me, '0x2a', 1), log(theirs, me, '0x01', 2, removed: true)]
          : [log(me, theirs, '0x03', 4)];
    };

    final state = await client().tokenAt(token: token, address: me, block: 16, fromBlock: 10);

    expect(state.balance, BigInt.from(5));
    expect(state.logsError, isNull);
    final logs = {for (final l in state.logs!) l.key: l};
    expect(logs.keys.toSet(), {'0xab:1', '0xab:4'}, reason: 'a removed log is not a transfer');
    expect(logs['0xab:1']!.to, me);
    expect(logs['0xab:1']!.value, BigInt.from(42));
    expect(logs['0xab:4']!.from, me);
    expect(logs['0xab:1']!.timestamp, 0x6553f100);
    final calls = node.bodies.single as List;
    final filter = ((calls[1] as Map)['params'] as List).single as Map;
    expect(filter['fromBlock'], '0xa');
    expect(filter['toBlock'], '0x10');
    expect(filter['address'], token);
  });

  test('a refused log range still answers the balance, with the reason', () async {
    node.methods['eth_call'] = (_) => '0x05';
    node.methods.remove('eth_getLogs');
    final state = await client().tokenAt(
      token: '0x6b175474e89094c44da98b954eedeac495271d0f',
      address: '0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266',
      block: 16,
      fromBlock: 1,
    );
    expect(state.balance, BigInt.from(5));
    expect(state.logs, isNull);
    expect(
      state.logsError,
      isA<EthereumRpcException>().having((e) => e.fromNode, 'fromNode', true),
    );
  });
}
