import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../logging.dart';
import 'bounded_reader.dart';
import 'socks_socket.dart';

/// Thrown when a request could not be transmitted at all — the connection or Tor
/// circuit failed before any bytes were sent. Distinct from a lost reply: the
/// server never saw the request, so a broadcast built on it definitely did not go
/// out and is safe to retry. See `EthereumChainWallet.commitTx`.
class RequestNotSentException implements Exception {
  const RequestNotSentException([this.cause]);

  final Object? cause;

  @override
  String toString() => 'RequestNotSentException${cause == null ? '' : ': $cause'}';
}

class ParsedHttpResponse {
  final String httpVersion;
  final int statusCode;
  final String reasonPhrase;
  final Map<String, String> headers;
  final String body;

  /// Decoded JSON when the response declared `application/json`, else null.
  final dynamic jsonBody;

  ParsedHttpResponse({
    required this.httpVersion,
    required this.statusCode,
    required this.reasonPhrase,
    required this.headers,
    required this.body,
    this.jsonBody,
  });

  /// Safe to log.
  ///
  /// The inherited version printed the full body and the decoded JSON, which
  /// made `log(..., '$response')` a one-line disclosure of every address and
  /// amount in an LWS reply; exactly the "never interpolate a whole object"
  /// case for `Redact`. A response summary is diagnostic; its contents
  /// are not ours to record.
  @override
  String toString() =>
      'HTTP $statusCode $reasonPhrase ($httpVersion), '
      '${headers.length} headers, ${Redact.body(body.length)}';
}

/// [keepAlive] asks the server to leave the connection open for the next
/// request ([SocksHttpConnection]); otherwise each request closes it.
String getRawHttpRequestString(
  String method,
  String url, {
  Object? jsonBody,
  bool keepAlive = false,
}) {
  final uri = Uri.parse(url);
  final host = uri.host;

  final path = uri.path.isEmpty ? '/' : uri.path;
  final query = uri.hasQuery ? '?${uri.query}' : '';
  final fullPath = '$path$query';

  final request = StringBuffer();

  request.write('${method.toUpperCase()} $fullPath HTTP/1.1\r\n');
  request.write('Host: $host\r\n');
  request.write(keepAlive ? 'Connection: keep-alive\r\n' : 'Connection: close\r\n');
  request.write('Accept: */*\r\n');

  final jsonBodyStr = jsonBody?.toString();

  if (jsonBodyStr != null && jsonBodyStr.isNotEmpty) {
    final bodyBytes = utf8.encode(jsonBodyStr);
    request.write('Content-Type: application/json; charset=UTF-8\r\n');
    request.write('Content-Length: ${bodyBytes.length}\r\n');
  }

  request.write('\r\n');

  if (jsonBodyStr != null && jsonBodyStr.isNotEmpty) {
    request.write(jsonBodyStr);
  }

  return request.toString();
}

ParsedHttpResponse parseHttpResponse(String rawResponse) {
  const separator = '\r\n\r\n';
  final separatorIndex = rawResponse.indexOf(separator);

  if (separatorIndex == -1) {
    throw const FormatException('Invalid HTTP response: No header/body separator found.');
  }

  final headersPart = rawResponse.substring(0, separatorIndex);
  final body = rawResponse.substring(separatorIndex + separator.length);
  final headerLines = headersPart.split('\r\n');

  final statusLine = headerLines.first;
  final statusLineParts = statusLine.split(' ');
  if (statusLineParts.length < 2) {
    throw const FormatException('Invalid HTTP response: malformed status line.');
  }
  final httpVersion = statusLineParts[0];
  final statusCode = int.parse(statusLineParts[1]);
  final reasonPhrase = statusLineParts.sublist(2).join(' ');

  final headers = <String, String>{};
  for (var i = 1; i < headerLines.length; i++) {
    final line = headerLines[i];
    final colonIndex = line.indexOf(':');
    if (colonIndex != -1) {
      final key = line.substring(0, colonIndex).trim().toLowerCase();
      final value = line.substring(colonIndex + 1).trim();
      headers[key] = value;
    }
  }

  dynamic jsonBody;
  if (headers['content-type']?.contains('application/json') ?? false) {
    try {
      jsonBody = jsonDecode(body);
    } catch (_) {
      jsonBody = null;
    }
  }

  return ParsedHttpResponse(
    httpVersion: httpVersion,
    statusCode: statusCode,
    reasonPhrase: reasonPhrase,
    headers: headers,
    body: body,
    jsonBody: jsonBody,
  );
}

/// One proxied HTTP request/response.
///
/// [maxBytes] and [timeout] bound the read itself rather than wrapping it in a
/// `.timeout()` at the call site: that completed the caller's future while the
/// subscription stayed attached, so a hostile or merely slow server kept
/// arriving into a buffer nobody would look at. See [readHttpResponse].
///
/// [timeout] covers only that read. Setting up the tunnel before it is bounded
/// the same way, inside [SOCKSSocket]: [handshakeTimeout] for each of the
/// connect to the proxy, its replies to the greeting and the CONNECT, and the
/// TLS handshake. When one runs out the socket is torn down, or for the TLS
/// handshake, as soon as the handshake lets go of it. Without that, a port that
/// is not a SOCKS5 proxy (an HTTP proxy's, Tor's ControlPort) left the request
/// pending for as long as the caller waited.
///
/// [securityContext] is the trust store for an `https` [url]; null means
/// Dart's default, the OS roots.
Future<ParsedHttpResponse> makeSocksHttpRequest(
  String method,
  String url,
  ({InternetAddress host, int port}) proxyInfo, {
  Object? body,
  int maxBytes = kDefaultMaxResponseBytes,
  Duration? timeout,
  Duration handshakeTimeout = kSocksHandshakeTimeout,
  SecurityContext? securityContext,
}) async {
  final uri = Uri.parse(url);

  // Connect phase: a failure here (no proxy, no Tor circuit, no route) means
  // nothing was ever sent. Flagged distinctly so a caller can tell "never left"
  // from "sent, no reply" — the difference between a safe retry and a possible
  // double-send.
  final SOCKSSocket socket;
  try {
    socket = await SOCKSSocket.create(
      proxyHost: proxyInfo.host.address,
      proxyPort: proxyInfo.port,
      sslEnabled: uri.scheme == 'https',
      securityContext: securityContext,
      handshakeTimeout: handshakeTimeout,
    );
  } catch (e) {
    throw RequestNotSentException(e);
  }

  try {
    try {
      await socket.connect();
      await socket.connectTo(uri.host, uri.port);
    } catch (e) {
      throw RequestNotSentException(e);
    }

    final rawRequest = getRawHttpRequestString(method, url, jsonBody: body);
    // Full-body framing (Content-Length/chunked/EOF). `send` alone stops at the
    // header terminator, so it returns a body only when the server put it in the
    // same TCP segment as the headers; replies split across segments (Kraken's
    // rate JSON, an eth block's txid array) come back truncated.
    final rawResponse = await socket.sendHttpRequest(
      rawRequest,
      maxBytes: maxBytes,
      timeout: timeout,
    );

    return parseHttpResponse(rawResponse);
  } finally {
    // Each request opens its own SOCKS connection, and with it a Tor circuit;
    // left open they accumulate for the life of the process. The reply is
    // already read and the request asked for `Connection: close`, so tear the
    // socket down outright: a graceful close awaits a TLS/TCP shutdown that
    // routinely hangs for seconds over Tor, which is what spammed a 5s timeout
    // on every request.
    socket.destroy();
  }
}

/// One kept-alive HTTP connection through a SOCKS5 proxy, for a client that
/// talks to the same server every few seconds (an Ethereum RPC node).
///
/// [makeSocksHttpRequest] opens a tunnel per request: over Tor a new stream,
/// and over https a TLS handshake, every time. This keeps the tunnel and sends
/// the next request on it, one request at a time (HTTP/1.1 without
/// pipelining). It reconnects when the server closes the connection
/// (`Connection: close` or EOF), when a request fails, or when [request] names
/// another host.
///
/// A request that finds a reused connection gone (the server closed it while
/// idle: no answer at all, or a socket error) is tried once more on a fresh
/// one; it cannot have been read. A timeout or an oversized answer is not
/// retried: a slow node would cost twice the wait, and hold up every request
/// queued behind it. Only for requests that are safe to repeat; a broadcast
/// belongs on [makeSocksHttpRequest], which tells "never sent" from "sent, no
/// reply". The tunnel is closed after [idleTimeout] without a request.
class SocksHttpConnection {
  SocksHttpConnection(
    this.proxyInfo, {
    this.securityContext,
    this.handshakeTimeout = kSocksHandshakeTimeout,
    this.idleTimeout = const Duration(seconds: 60),
  });

  final ({InternetAddress host, int port}) proxyInfo;
  final SecurityContext? securityContext;
  final Duration handshakeTimeout;
  final Duration idleTimeout;

  SOCKSSocket? _socket;
  String? _origin;
  Future<void> _queue = Future.value();
  Timer? _idle;
  int _opened = 0;

  /// Tunnels opened so far.
  @visibleForTesting
  int get opened => _opened;

  /// Sends [method] [url] with [body] and returns the response, reusing the
  /// open tunnel when it goes to the same origin.
  Future<ParsedHttpResponse> request(
    String method,
    String url, {
    Object? body,
    int maxBytes = kDefaultMaxResponseBytes,
    Duration? timeout,
  }) {
    final run = _queue.catchError((Object _) {}).then((_) {
      _idle?.cancel();
      return _send(method, url, body: body, maxBytes: maxBytes, timeout: timeout);
    });
    _queue = run.then<void>((_) {}, onError: (Object _) {}).whenComplete(() {
      if (_socket != null) _idle = Timer(idleTimeout, close);
    });
    return run;
  }

  Future<ParsedHttpResponse> _send(
    String method,
    String url, {
    Object? body,
    required int maxBytes,
    Duration? timeout,
  }) async {
    final uri = Uri.parse(url);
    final origin = '${uri.scheme}://${uri.host}:${uri.port}';
    if (_origin != origin) close();
    final reused = _socket != null;
    try {
      return await _once(uri, origin, method, url, body, maxBytes, timeout);
    } catch (e) {
      close();
      final gone = e is _ConnectionGone || e is SocketException;
      if (reused && gone) return _once(uri, origin, method, url, body, maxBytes, timeout);
      if (e is _ConnectionGone) throw const SocketException('Connection closed with no reply');
      rethrow;
    }
  }

  Future<ParsedHttpResponse> _once(
    Uri uri,
    String origin,
    String method,
    String url,
    Object? body,
    int maxBytes,
    Duration? timeout,
  ) async {
    if (_ended) throw const RequestNotSentException('connection ended');
    var socket = _socket;
    if (socket == null) {
      // Anything up to the open tunnel failing means nothing was sent.
      SOCKSSocket? opening;
      try {
        opening = await SOCKSSocket.create(
          proxyHost: proxyInfo.host.address,
          proxyPort: proxyInfo.port,
          sslEnabled: uri.scheme == 'https',
          securityContext: securityContext,
          handshakeTimeout: handshakeTimeout,
        );
        await opening.connect();
        await opening.connectTo(uri.host, uri.port);
      } catch (e) {
        opening?.destroy();
        throw RequestNotSentException(e);
      }
      if (_ended) {
        opening.destroy();
        throw const RequestNotSentException('connection ended');
      }
      socket = opening;
      _opened++;
      _socket = socket;
      _origin = origin;
    }
    final raw = await socket.sendHttpRequest(
      getRawHttpRequestString(method, url, jsonBody: body, keepAlive: true),
      maxBytes: maxBytes,
      timeout: timeout,
    );
    // Nothing at all: the server had closed the connection.
    if (raw.isEmpty) throw const _ConnectionGone();
    final response = parseHttpResponse(raw);
    // The server is closing it (and the read went to EOF), or did not say it
    // would keep it: the next request opens a new one.
    final connection = response.headers['connection']?.toLowerCase() ?? '';
    final keptAlive = response.httpVersion == 'HTTP/1.1'
        ? !connection.contains('close')
        : connection.contains('keep-alive');
    if (!keptAlive) close();
    return response;
  }

  bool _ended = false;

  /// Tears the tunnel down for good: the request under way fails, and so does
  /// every one after it.
  void end() {
    _ended = true;
    close();
  }

  /// Tears the tunnel down; the next request opens a new one.
  void close() {
    _idle?.cancel();
    _idle = null;
    _socket?.destroy();
    _socket = null;
    _origin = null;
  }
}

/// A reused connection answered nothing: the server had closed it.
class _ConnectionGone implements Exception {
  const _ConnectionGone();
}
