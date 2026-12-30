import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_ethereum/wallet_ethereum.dart';
import 'package:wallet_infra/wallet_infra.dart' show RequestNotSentException;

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

  test('after a disconnect nothing is sent, until it is configured again', () async {
    final c = client();
    await c.blockNumber();
    final asked = node.bodies.length;

    c.disconnect();
    expect(c.isConfigured, isFalse);
    for (final request in [
      c.chainId,
      c.blockNumber,
      () => c.accountAt('0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266', 16),
      () => c.sendRawTransaction('0x02'),
    ]) {
      await expectLater(() async => request(), throwsA(isA<RequestNotSentException>()));
    }
    expect(node.bodies, hasLength(asked));

    c.configure(url: node.url);
    await c.blockNumber();
    expect(node.bodies, hasLength(asked + 1));
  });

  test('a disconnect ends the reads under way, and not a broadcast', () async {
    final asked = <String>[];
    final answer = Completer<void>();
    final silent = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => silent.close(force: true));
    silent.listen((request) async {
      final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
      asked.add(body['method'] as String);
      await answer.future;
      request.response.write(jsonEncode({'jsonrpc': '2.0', 'id': body['id'], 'result': '0xaa'}));
      await request.response.close();
    });
    final c = EthereumRpcClient()..configure(url: 'http://127.0.0.1:${silent.port}');
    final read = expectLater(c.blockNumber(), throwsA(anything));
    final broadcast = c.sendRawTransaction('0x02');
    while (asked.length < 2) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }

    c.disconnect();
    await read.timeout(const Duration(seconds: 1));
    answer.complete();
    expect(await broadcast, '0xaa');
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

  group('a quantity', () {
    test('is 0x and hex digits', () {
      expect(parseHexQuantity('0xFf'), BigInt.from(255));
      expect(parseHexQuantity('0x0'), BigInt.zero);
      expect(parseHexQuantity('0x'), BigInt.zero);
    });

    for (final bad in [
      '0x-1',
      '-0x1',
      '-1',
      '+1',
      '0x+1',
      '0x 1',
      ' 0x1',
      '0x1\n',
      '1e3',
      'ff',
      '',
    ]) {
      test('is not ${jsonEncode(bad)}', () {
        expect(() => parseHexQuantity(bad), throwsA(isA<EthereumRpcException>()));
      });
    }

    test(
      'that is none stops a base fee and a balance, and tip and gas have their own way',
      () async {
        node.methods.addAll({
          'eth_getBlockByNumber': (_) => {'baseFeePerGas': '0x-746a528800'},
          'eth_getBalance': (_) => '0x-1',
          'eth_maxPriorityFeePerGas': (_) => '0x-3b9aca00',
          'eth_estimateGas': (_) => '0x-5208',
        });
        final c = client();
        const address = '0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266';
        await expectLater(c.baseFeePerGas(), throwsA(isA<EthereumRpcException>()));
        await expectLater(c.getBalance(address), throwsA(isA<EthereumRpcException>()));
        expect(await c.maxPriorityFeePerGas(), BigInt.from(1000000000), reason: 'the usual 1 gwei');
        await expectLater(
          c.estimateGas(from: address, to: address, value: BigInt.one),
          throwsA(isA<EthereumRpcException>()),
          reason: 'the wallet falls back to its own limit',
        );
      },
    );
  });

  group('a broadcast', () {
    /// What a broadcast on [server]'s port ends in, or through a proxy.
    Future<Object?> broadcastTo(int port, {Duration? timeout, int? proxy}) async {
      final c = EthereumRpcClient()..configure(url: 'http://127.0.0.1:$port', socksPort: proxy);
      try {
        await c.call('eth_sendRawTransaction', ['0x02'], fresh: true, timeout: timeout);
        return null;
      } catch (e) {
        return e;
      }
    }

    /// A server that reads a whole request and then does [then], and no more.
    Future<(int, List<String>)> server(void Function(Socket) then) async {
      final requests = <String>[];
      final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(s.close);
      s.listen((socket) {
        var text = '';
        socket.listen((bytes) {
          text += latin1.decode(bytes);
          if (!text.endsWith('0\r\n\r\n')) return; // the last chunk
          requests.add(text);
          text = '';
          then(socket);
        }, onError: (Object _) {});
        socket.done.catchError((Object _) {});
      });
      return (s.port, requests);
    }

    test('that no server took the connection for was not sent', () async {
      final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = s.port;
      await s.close();
      expect(await broadcastTo(port), isA<RequestNotSentException>());
    });

    /// A proxy that answers the greeting, and the wish to connect with [reply]:
    /// 0 opens the tunnel, and what comes through it ends the connection.
    Future<int> proxy(int reply) async {
      final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(s.close);
      s.listen((socket) {
        var step = 0;
        socket.listen((_) {
          step++;
          if (step == 1) socket.add([5, 0]);
          if (step == 2) socket.add([5, reply, 0, 1, 0, 0, 0, 0, 0, 0]);
          if (step == 3) socket.destroy();
        }, onError: (Object _) {});
        socket.done.catchError((Object _) {});
      });
      return s.port;
    }

    test('through a proxy that is not there, or that opens no way, was not sent', () async {
      final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final nobody = s.port;
      await s.close();
      expect(await broadcastTo(9, proxy: nobody), isA<RequestNotSentException>());
      expect(await broadcastTo(9, proxy: await proxy(4)), isA<RequestNotSentException>());
    });

    test('through a proxy that dies after the way was open may have been sent', () async {
      final error = await broadcastTo(9, proxy: await proxy(0));
      expect(error, isNotNull);
      expect(error, isNot(isA<RequestNotSentException>()));
    });

    for (final (name, then) in <(String, void Function(Socket))>[
      ('closed', (s) => s.close()),
      ('cut', (s) => s.destroy()),
      ('left without an answer', (_) {}),
    ]) {
      test('$name after the server read it may have been sent', () async {
        final (port, requests) = await server(then);
        final error = await broadcastTo(port, timeout: const Duration(milliseconds: 300));
        expect(requests.single, contains('eth_sendRawTransaction'));
        expect(error, isNotNull);
        expect(error, isNot(isA<RequestNotSentException>()));
      });
    }

    test('goes out once, on a connection of its own, though the kept one is dead', () async {
      // A server that closes each connection after its answer without saying so,
      // as one does that has restarted or grown tired of an idle client.
      final (port, requests) = await server((s) {
        const body = '{"jsonrpc":"2.0","id":0,"result":"0x10"}';
        s.write(
          'HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n'
          'Content-Length: ${body.length}\r\n\r\n$body',
        );
        unawaited(s.close());
      });
      final c = EthereumRpcClient()..configure(url: 'http://127.0.0.1:$port');
      expect(await c.blockNumber(), 16);
      expect(await c.sendRawTransaction('0x02'), '0x10');
      expect([for (final r in requests) r.contains('eth_sendRawTransaction')], [false, true]);
    });
  });

  test('whether the node has a transaction', () async {
    final hash = '0x${'ab' * 32}';
    Object? answer;
    node.methods['eth_getTransactionByHash'] = (_) => answer;
    expect(await client().hasTransaction(hash), isFalse);
    answer = {'hash': hash.toUpperCase().replaceFirst('0X', '0x'), 'blockNumber': null};
    expect(await client().hasTransaction(hash), isTrue);
    answer = {'hash': '0x${'cd' * 32}'};
    expect(await client().hasTransaction(hash), isFalse, reason: 'another one');
  });
}
