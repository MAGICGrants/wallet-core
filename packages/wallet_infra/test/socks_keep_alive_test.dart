import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_infra/wallet_infra.dart';

/// A loopback SOCKS5 proxy whose far end is an HTTP/1.1 server that keeps the
/// connection open: it answers every request on a connection with
/// `{"n": <request number on this connection>}`, until [closeAfter] requests,
/// then says `Connection: close` and hangs up.
class _KeepAliveProxy {
  _KeepAliveProxy._(this._server);

  final ServerSocket _server;
  int connections = 0;
  int requests = 0;
  final List<String> connectionHeaders = [];

  ({InternetAddress host, int port}) get proxyInfo =>
      (host: InternetAddress.loopbackIPv4, port: _server.port);

  /// [closeAfter]: say `Connection: close` after that many requests.
  /// [dropAfter]: hang up silently after that many, as a server dropping an
  /// idle kept-alive connection does.
  static Future<_KeepAliveProxy> start({int? closeAfter, int? dropAfter}) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final proxy = _KeepAliveProxy._(server);
    server.listen((socket) async {
      proxy.connections++;
      final buffer = <int>[];
      var phase = 0;
      var served = 0;
      await for (final chunk in socket) {
        buffer.addAll(chunk);
        if (phase == 0) {
          if (buffer.length < 2 || buffer.length < 2 + buffer[1]) continue;
          buffer.clear();
          phase = 1;
          socket.add([0x05, 0x00]);
          continue;
        }
        if (phase == 1) {
          if (buffer.length < 5 || buffer.length < 7 + buffer[4]) continue;
          buffer.clear();
          phase = 2;
          socket.add([0x05, 0x00, 0x00, 0x01, 127, 0, 0, 1, 0, 80]);
          continue;
        }
        // Requests, possibly several; each with a Content-Length body.
        while (true) {
          final text = latin1.decode(buffer);
          final end = text.indexOf('\r\n\r\n');
          if (end < 0) break;
          final length = int.parse(
            RegExp(r'content-length: (\d+)', caseSensitive: false).firstMatch(text)?.group(1) ??
                '0',
          );
          if (buffer.length < end + 4 + length) break;
          final headers = text.substring(0, end).toLowerCase();
          proxy.connectionHeaders.add(
            RegExp(r'connection: ([^\r\n]+)').firstMatch(headers)?.group(1) ?? '',
          );
          buffer.removeRange(0, end + 4 + length);
          served++;
          proxy.requests++;
          final last = closeAfter != null && served >= closeAfter;
          final body = '{"n":$served}';
          socket.add(
            utf8.encode(
              'HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n'
              'Content-Length: ${body.length}\r\n'
              '${last ? 'Connection: close\r\n' : ''}\r\n$body',
            ),
          );
          if (last || (dropAfter != null && served >= dropAfter)) {
            await socket.flush();
            await socket.close();
            return;
          }
        }
      }
    });
    return proxy;
  }

  Future<void> close() => _server.close();
}

void main() {
  test('requests to one server share one tunnel, in order', () async {
    final proxy = await _KeepAliveProxy.start();
    addTearDown(proxy.close);
    final connection = SocksHttpConnection(proxy.proxyInfo);
    addTearDown(connection.close);

    final answers = await Future.wait([
      for (var i = 0; i < 4; i++)
        connection.request('POST', 'http://node.test:8545/', body: '{"i":$i}'),
    ]);

    expect(answers.map((r) => (r.jsonBody as Map)['n']), [1, 2, 3, 4]);
    expect(proxy.connections, 1);
    expect(connection.opened, 1);
    expect(proxy.connectionHeaders, everyElement('keep-alive'));
  });

  test('ended, the request under way fails, and nothing is sent any more', () async {
    // Opens the tunnel, and never answers what comes through it.
    final silent = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(silent.close);
    var connections = 0;
    var requested = 0;
    silent.listen((socket) {
      connections++;
      var step = 0;
      socket.listen((_) {
        switch (step++) {
          case 0:
            socket.add([0x05, 0x00]);
          case 1:
            socket.add([0x05, 0x00, 0x00, 0x01, 127, 0, 0, 1, 0, 80]);
          default:
            requested++;
        }
      }, onError: (Object _) {});
    });
    final connection = SocksHttpConnection((host: InternetAddress.loopbackIPv4, port: silent.port));
    final asked = connection.request('POST', 'http://node.test:8545/', body: '{}');
    final failed = expectLater(asked, throwsA(anything));
    while (requested == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }

    connection.end();
    await failed.timeout(const Duration(seconds: 1));
    await expectLater(
      connection.request('POST', 'http://node.test:8545/', body: '{}'),
      throwsA(isA<RequestNotSentException>()),
    );
    expect(connections, 1);
  });

  test('a server that closes the connection gets a new tunnel next time', () async {
    final proxy = await _KeepAliveProxy.start(closeAfter: 2);
    addTearDown(proxy.close);
    final connection = SocksHttpConnection(proxy.proxyInfo);
    addTearDown(connection.close);

    final numbers = <Object?>[];
    for (var i = 0; i < 3; i++) {
      final r = await connection.request('POST', 'http://node.test:8545/', body: '{}');
      numbers.add((r.jsonBody as Map)['n']);
    }

    expect(numbers, [1, 2, 1], reason: 'the third went on a new connection');
    expect(proxy.connections, 2);
  });

  test(
    'a connection the server dropped while idle is reopened, and the request answered',
    () async {
      final proxy = await _KeepAliveProxy.start(dropAfter: 1);
      addTearDown(proxy.close);
      final connection = SocksHttpConnection(proxy.proxyInfo);
      addTearDown(connection.close);

      await connection.request('POST', 'http://node.test:8545/', body: '{}');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final second = await connection.request('POST', 'http://node.test:8545/', body: '{}');

      expect((second.jsonBody as Map)['n'], 1, reason: 'answered on a new connection');
      expect(proxy.connections, 2);
    },
  );

  test('a tunnel left idle is closed', () async {
    final proxy = await _KeepAliveProxy.start();
    addTearDown(proxy.close);
    final connection = SocksHttpConnection(
      proxy.proxyInfo,
      idleTimeout: const Duration(milliseconds: 50),
    );
    addTearDown(connection.close);

    await connection.request('GET', 'http://a.test/');
    await Future<void>.delayed(const Duration(milliseconds: 150));
    await connection.request('GET', 'http://a.test/');

    expect(proxy.connections, 2);
  });

  test('another server gets its own tunnel', () async {
    final proxy = await _KeepAliveProxy.start();
    addTearDown(proxy.close);
    final connection = SocksHttpConnection(proxy.proxyInfo);
    addTearDown(connection.close);

    await connection.request('GET', 'http://a.test/');
    await connection.request('GET', 'http://b.test/');
    await connection.request('GET', 'http://b.test/x');

    expect(proxy.connections, 2);
  });

  test('no proxy at all is a request never sent', () async {
    final unused = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = unused.port;
    await unused.close();
    final connection = SocksHttpConnection((host: InternetAddress.loopbackIPv4, port: port));

    await expectLater(
      connection.request('GET', 'http://a.test/'),
      throwsA(isA<RequestNotSentException>()),
    );
  });
}
