import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_bitcoin/wallet_bitcoin.dart';
import 'package:wallet_infra/testing.dart';
import 'package:wallet_infra/wallet_infra.dart';

/// Line framing for [ElectrumClient], over a real loopback socket.
///
/// `_onData` is private and only reachable through `connect`, so this stands up
/// an actual server rather than poking at internals, which also means the test
/// exercises the socket path the app uses.
///
/// The buffer this covers was `_buffer += utf8.decode(chunk)` with a
/// `substring` per line: two full copies of everything pending, per chunk and
/// per line, which is quadratic in the size of a frame.
class _FakeElectrumServer {
  _FakeElectrumServer._(this._server, {required this.reads});

  /// Whether it reads what it is sent. One that does not leaves it with the
  /// sender, as a network that is gone does.
  final bool reads;

  final ServerSocket _server;
  final List<Socket> _clients = [];
  final _connected = Completer<Socket>();

  int get port => _server.port;

  /// The first client socket, once something connects.
  Future<Socket> get client => _connected.future;

  static Future<_FakeElectrumServer> start({bool reads = true}) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final fake = _FakeElectrumServer._(server, reads: reads);
    server.listen((socket) {
      fake._clients.add(socket);
      if (!reads) return;
      // Drain requests; this server answers on the test's schedule, not the
      // client's.
      socket.listen((_) {}, onError: (Object _) {}, cancelOnError: false);
      if (!fake._connected.isCompleted) fake._connected.complete(socket);
    });
    return fake;
  }

  Future<void> stop() async {
    for (final c in _clients) {
      try {
        await c.close();
      } catch (_) {}
    }
    await _server.close();
  }
}

void main() {
  late _FakeElectrumServer server;
  late ElectrumClient client;

  setUp(() async {
    SharedPreferencesService.store = MemoryPreferenceStore();
    WalletLog.sink = MemoryLogSink();
    WalletLog.isLoggingOn = () async => true;
    server = await _FakeElectrumServer.start();
    client = ElectrumClient(coinSymbol: 'BTC');
  });

  tearDown(() async {
    await client.close();
    await server.stop();
    SharedPreferencesService.resetForTesting();
    WalletLog.resetForTesting();
  });

  Future<void> connect() =>
      client.connect(host: InternetAddress.loopbackIPv4.address, port: server.port);

  test('a close ends the calls under way at once, and a connect under way', () async {
    await connect();
    final ended = expectLater(client.ping(), throwsA(isA<ElectrumDisconnectException>()));
    await server.client;
    unawaited(client.close());
    await ended.timeout(const Duration(seconds: 1));

    final connecting = expectLater(connect(), throwsA(isA<ElectrumDisconnectException>()));
    await pumpEventQueue(times: 1);
    await client.close();
    await connecting;
    expect(client.isConnected, isFalse);

    await connect();
    expect(client.isConnected, isTrue);
  });

  test('the close of a dead connection leaves the next one alone', () async {
    final dead = await _FakeElectrumServer.start(reads: false);
    addTearDown(dead.stop);
    await client.connect(host: InternetAddress.loopbackIPv4.address, port: dead.port);
    // More than fits on the way: the close waits for it in vain.
    final large = ['a' * (24 * 1024 * 1024)];
    unawaited(client.callBatchTolerant([BatchRpc('x', large)]).then((_) {}, onError: (_) {}));
    await Future<void>.delayed(const Duration(milliseconds: 50));

    var closed = false;
    final closing = client.close().then((_) => closed = true);
    await connect();
    expect(closed, isFalse);
    var ended = false;
    unawaited(client.ping().then((_) {}, onError: (_) => ended = true));
    await closing;
    await pumpEventQueue();
    expect(client.isConnected, isTrue);
    expect(ended, isFalse, reason: 'a call under way on the new one');
  });

  group('a server that takes the connection and never ends the TLS handshake', () {
    Future<void> secure() =>
        client.connect(host: InternetAddress.loopbackIPv4.address, port: server.port, useSsl: true);

    test('is given up on after a while', () async {
      ElectrumClient.connectLimit = const Duration(milliseconds: 200);
      addTearDown(() => ElectrumClient.connectLimit = const Duration(seconds: 10));
      await expectLater(
        secure().timeout(const Duration(seconds: 2), onTimeout: () => fail('still waiting')),
        throwsA(isA<TimeoutException>()),
      );
      await connect();
      expect(client.isConnected, isTrue, reason: 'and the next connect does not wait for it');
    });

    test('is given up on at once by a close', () async {
      final connecting = expectLater(secure(), throwsA(isA<ElectrumDisconnectException>()));
      await server.client;
      await client.close();
      await connecting.timeout(const Duration(seconds: 1));
      await connect();
      expect(client.isConnected, isTrue);
    });
  });

  group('framing', () {
    test('a reply split across TCP segments is assembled', () async {
      await connect();
      final pending = client.ping();

      final socket = await server.client;
      // The id is the client's first, so 0. Split mid-JSON, which is exactly
      // what a segment boundary does.
      socket.add(utf8.encode('{"jsonrpc":"2.0","id":0,'));
      await socket.flush();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      socket.add(utf8.encode('"result":null}\n'));
      await socket.flush();

      await expectLater(pending, completes);
    });

    test('two replies in one segment are both dispatched', () async {
      await connect();
      final first = client.serverVersion();
      final second = client.ping();

      final socket = await server.client;
      socket.add(
        utf8.encode(
          '{"jsonrpc":"2.0","id":0,"result":["ElectrumX 1.16","1.4"]}\n'
          '{"jsonrpc":"2.0","id":1,"result":null}\n',
        ),
      );
      await socket.flush();

      expect(await first, ['ElectrumX 1.16', '1.4']);
      await expectLater(second, completes);
    });

    test('blank lines between frames are ignored', () async {
      await connect();
      final pending = client.ping();

      final socket = await server.client;
      socket.add(utf8.encode('\n\n{"jsonrpc":"2.0","id":0,"result":null}\n\n'));
      await socket.flush();

      await expectLater(pending, completes);
    });

    test('a frame after a malformed one is still dispatched', () async {
      // A parse failure must drop that line and keep the connection usable.
      await connect();
      final pending = client.ping();

      final socket = await server.client;
      socket.add(utf8.encode('not json at all\n{"jsonrpc":"2.0","id":0,"result":null}\n'));
      await socket.flush();

      await expectLater(pending, completes);
    });
  });

  group('the buffer is bounded and linear', () {
    test('a large frame arriving in small segments is fast', () async {
      // 2 MiB in 1400-byte segments. Under the old quadratic buffer this is
      // ~1500 copies of an ever-growing string; the point is that it now costs
      // roughly what appending 2 MiB costs.
      await connect();
      final pending = client.serverVersion();

      final socket = await server.client;
      final filler = 'a' * 1400;
      final watch = Stopwatch()..start();

      socket.add(utf8.encode('{"jsonrpc":"2.0","id":0,"result":["'));
      for (var sent = 0; sent < 2 * 1024 * 1024; sent += filler.length) {
        socket.add(utf8.encode(filler));
      }
      socket.add(utf8.encode('","1.4"]}\n'));
      await socket.flush();

      final version = await pending;
      watch.stop();

      expect(version.first.length, greaterThan(2 * 1024 * 1024 - 4096));
      expect(
        watch.elapsedMilliseconds,
        lessThan(5000),
        reason: 'a quadratic line buffer does not finish this in seconds',
      );
    });

    test('a server that never sends a newline drops the connection', () async {
      // Otherwise this is an unbounded allocation driven by whoever the user
      // configured as their server.
      await connect();
      expect(client.isConnected, isTrue);

      final socket = await server.client;
      final filler = List<int>.filled(64 * 1024, 0x61); // 'a', no newline ever
      for (var sent = 0; sent <= maxElectrumFrameBytes; sent += filler.length) {
        socket.add(filler);
      }
      await socket.flush();

      // The client closes itself rather than growing; give it a moment to act.
      for (var i = 0; i < 100 && client.isConnected; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(client.isConnected, isFalse, reason: 'the flood must end the connection');
    });

    test('a pending call fails rather than hanging when the flood ends it', () async {
      await connect();
      final pending = client.ping();

      final socket = await server.client;
      final filler = List<int>.filled(64 * 1024, 0x61);
      for (var sent = 0; sent <= maxElectrumFrameBytes; sent += filler.length) {
        socket.add(filler);
      }
      await socket.flush();

      await expectLater(pending, throwsA(isA<ElectrumDisconnectException>()));
    });
  });
}
