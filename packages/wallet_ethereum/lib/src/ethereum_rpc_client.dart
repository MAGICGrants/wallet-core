import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:wallet_infra/wallet_infra.dart';

import 'erc20_abi.dart';
import 'ethereum_rpc_api.dart';

export 'ethereum_rpc_api.dart' show EthReceipt, EthereumRpcException, EthTokenState, EthTransferLog;

/// Minimal Ethereum JSON-RPC client over the shared Tor/clearnet HTTP path.
///
/// Every call is an HTTP POST on a connection kept open per endpoint and
/// shared by every client of it (the coin and its tokens): through Tor when a
/// SOCKS port is configured ([SocksHttpConnection]), otherwise a direct
/// [HttpClient]. A broadcast alone opens its own connection, so that "never
/// sent" stays distinguishable from "sent, no reply": on a kept one the server
/// may have closed it already, and that shows only after the request is written.
/// Reads go in batches
/// ([accountAt], [tokenAt]), and the head and an account at a block are shared
/// between the clients of an endpoint. Responses are **not** all small; `eth_getBlockByNumber`
/// returns the block's whole txid array, tens of kilobytes on a full block, and
/// `createTx` calls it; so [makeSocksHttpRequest] frames the body properly
/// rather than stopping at the headers.
/// Ceiling on a JSON-RPC reply.
///
/// Generous for what these calls actually return; a balance, a nonce, a gas
/// estimate, a receipt, and small enough that a node answering with megabytes
/// is refused immediately rather than read. See `kDefaultMaxResponseBytes` for
/// why the number is a policy choice and the existence of one is not.
const int maxRpcResponseBytes = 2 * 1024 * 1024;

/// `keccak256("Transfer(address,address,uint256)")`, the topic of an ERC-20
/// transfer event.
const erc20TransferTopic = '0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef';

/// What every client of one endpoint shares: its kept-alive connection, and the
/// answers to reads that cannot change (pinned to a block) or change slowly
/// (the head), so the coin and its tokens refreshing together ask once.
class _Endpoint {
  _Endpoint(this.socksPort);

  final int? socksPort;
  HttpClient? _http;
  SocksHttpConnection? _socks;
  final Map<String, _Memo> _memo = {};

  HttpClient get http => _http ??= HttpClient()
    ..idleTimeout = const Duration(seconds: 60)
    ..connectionTimeout = const Duration(seconds: 30);

  SocksHttpConnection get socks =>
      _socks ??= SocksHttpConnection((host: InternetAddress.loopbackIPv4, port: socksPort!));

  /// [read]'s answer under [key] for [ttl] after it arrives, and to every
  /// caller while it is on its way. [Duration.zero] shares only the read in
  /// flight. A failed read is forgotten at once.
  Future<T> remember<T>(String key, Duration ttl, Future<T> Function() read) {
    final now = DateTime.now();
    _memo.removeWhere((_, e) => e.done != null && now.difference(e.done!) > e.ttl);
    final held = _memo[key];
    if (held != null) return held.value.then((v) => v as T);
    final value = read();
    final entry = _Memo(value, ttl);
    _memo[key] = entry;
    value.then<void>(
      (_) {
        if (ttl == Duration.zero) {
          if (identical(_memo[key], entry)) _memo.remove(key);
        } else {
          entry.done = DateTime.now();
        }
      },
      onError: (Object _) {
        if (identical(_memo[key], entry)) _memo.remove(key);
      },
    );
    return value;
  }

  void close() {
    _http?.close(force: true);
    _socks?.end();
    _memo.clear();
  }
}

class _Memo {
  _Memo(this.value, this.ttl);

  final Future<Object?> value;
  final Duration ttl;

  /// When the answer arrived; null while it is on its way.
  DateTime? done;
}

class EthereumRpcClient implements EthereumRpcApi {
  EthereumRpcClient({this.coinSymbol});

  static final Map<String, _Endpoint> _endpoints = {};

  /// Closes every shared connection and forgets every shared answer.
  static void resetSharedForTesting() {
    for (final e in _endpoints.values) {
      e.close();
    }
    _endpoints.clear();
  }

  _Endpoint _endpointFor(String url) =>
      _endpoints.putIfAbsent('$url|${_socksPort ?? ''}', () => _Endpoint(_socksPort));

  /// Coin tag for log lines (e.g. `ETH`).
  final String? coinSymbol;

  String? _url;
  int? _socksPort;
  int _nextId = 0;

  static const Duration _timeout = Duration(seconds: 30);

  @override
  void configure({required String url, int? socksPort}) {
    // The connection form strips the scheme (it's built for host:port); RPC URLs
    // need one. Default to https for a routable host, but http for a local or
    // onion host, where plaintext is fine (and TLS usually absent) — otherwise a
    // local node on http is unreachable. An explicit scheme is always honoured.
    final u = url.trim();
    if (u.startsWith('http://') || u.startsWith('https://')) {
      _url = u;
    } else {
      final host = Uri.parse('http://$u').host;
      _url = '${requiresSecureTransport(host) ? 'https' : 'http'}://$u';
    }
    _socksPort = socksPort;
  }

  @override
  void disconnect() {
    // The connection is shared with the coin's tokens, or its chain's coin. One
    // that still uses it opens another at its next read.
    if (_url != null) _endpoints.remove('$_url|${_socksPort ?? ''}')?.close();
    _url = null;
    _socksPort = null;
  }

  @override
  bool get isConfigured => _url != null && _url!.isNotEmpty;

  @override
  String? get url => _url;

  String _configuredUrl() {
    final url = _url;
    if (url == null || url.isEmpty) {
      // Nothing leaves without an endpoint, which a broadcast has to know.
      throw const RequestNotSentException('RPC URL not configured');
    }
    return url;
  }

  /// [fresh] sends it on a connection of its own; see the class comment.
  Future<dynamic> call(
    String method,
    List<dynamic> params, {
    Duration? timeout,
    bool fresh = false,
  }) async {
    final url = _configuredUrl();
    final body = jsonEncode({
      'jsonrpc': '2.0',
      'id': _nextId++,
      'method': method,
      'params': params,
    });
    final decoded = await _post(url, body, timeout ?? _timeout, fresh: fresh);
    return _resultOf(decoded);
  }

  /// Several calls in one POST. Each answer is its result, or the
  /// [EthereumRpcException] the node gave for it. A node that does not take
  /// batches is asked one call at a time instead.
  Future<List<Object?>> batch(List<(String, List<dynamic>)> calls) async {
    final url = _configuredUrl();
    final ids = [for (var i = 0; i < calls.length; i++) _nextId++];
    final body = jsonEncode([
      for (var i = 0; i < calls.length; i++)
        {'jsonrpc': '2.0', 'id': ids[i], 'method': calls[i].$1, 'params': calls[i].$2},
    ]);
    final decoded = await _post(url, body, _timeout);
    if (decoded is! List<dynamic>) {
      return [
        for (final (method, params) in calls)
          await call(method, params).then<Object?>((r) => r, onError: (Object e) => e),
      ];
    }
    final byId = <Object?, Object?>{};
    for (final answer in decoded) {
      if (answer is Map<dynamic, dynamic>) byId[answer['id']] = answer;
    }
    return [
      for (final id in ids)
        switch (byId[id]) {
          final Map<dynamic, dynamic> answer => _resultOrError(answer),
          _ => EthereumRpcException('No answer in the batch'),
        },
    ];
  }

  static Object? _resultOrError(Map<dynamic, dynamic> answer) {
    try {
      return _resultOf(answer);
    } on EthereumRpcException catch (e) {
      return e;
    }
  }

  static dynamic _resultOf(dynamic decoded) {
    if (decoded is! Map<dynamic, dynamic>) throw EthereumRpcException('Malformed RPC response');
    final error = decoded['error'];
    if (error != null) {
      // The message is the node's, and a node quotes the parameters it was sent
      //, which include an address. It is carried on the exception so a caller
      // can act on it, but see the `walletLog` calls in EthereumChainWallet:
      // none of them interpolate it.
      final msg = error is Map<dynamic, dynamic>
          ? (error['message']?.toString() ?? '$error')
          : '$error';
      // The node answered with an error: it saw the request. commitTx relies on
      // this to tell a refusal from a lost reply.
      throw EthereumRpcException(
        msg,
        fromNode: true,
        code: error is Map<dynamic, dynamic> ? (error['code'] as num?)?.toInt() : null,
      );
    }
    return decoded['result'];
  }

  Future<dynamic> _post(String url, String body, Duration timeout, {bool fresh = false}) async {
    // Most RPC calls carry the user's address in their params (balance, nonce,
    // gas), so refuse to send them over a plaintext channel to a routable host;
    // over Tor that is an arbitrary exit node. Checked before any socket is
    // opened; local and onion endpoints pass, plaintext-clearnet is refused. The
    // scheme is normally https already (configure defaults to it), so this
    // catches an explicit `http://` the user typed.
    //
    // `CryptoWallet` hands this layer Tor's own port whenever the connection
    // uses Tor, so a configured proxy is the only way an onion RPC has ever
    // reached anything here. A user-supplied non-Tor proxy cannot resolve
    // `.onion` at all, so it fails to connect rather than leaking: the hostname
    // reaches the user's own proxy and no further.
    final socksPort = _socksPort;
    requireConfidentialChannel(
      Uri.parse(url),
      carrying: 'your wallet address',
      viaTor: socksPort != null && socksPort > 0,
    );
    if (socksPort != null && socksPort > 0) {
      // Bounded inside the read rather than by a `.timeout()` around it: the
      // wrapper completed this future while the socket kept filling a buffer
      // nobody would read. A JSON-RPC reply is small: a receipt, a balance, a
      // block number; so the cap is far below the shared default.
      final resp = fresh
          ? await makeSocksHttpRequest(
              'POST',
              url,
              (host: InternetAddress.loopbackIPv4, port: socksPort),
              body: body,
              maxBytes: maxRpcResponseBytes,
              timeout: timeout,
            )
          : await _endpointFor(url).socks
                .request('POST', url, body: body, maxBytes: maxRpcResponseBytes, timeout: timeout);
      final json = resp.jsonBody;
      if (json == null) {
        throw EthereumRpcException('Non-JSON response (status ${resp.statusCode})');
      }
      return json;
    }
    return _postDirect(url, body, timeout, fresh ? null : _endpointFor(url).http);
  }

  /// On [shared], the endpoint's kept-alive client, or on a client of its own
  /// that is closed afterwards.
  Future<dynamic> _postDirect(String url, String body, Duration timeout, HttpClient? shared) async {
    final client = shared ?? HttpClient();
    HttpClientRequest? req;
    try {
      try {
        final pending = client.postUrl(Uri.parse(url));
        req = await pending.timeout(
          timeout,
          onTimeout: () {
            // One that connects after all would hold its connection out of the
            // shared pool for good: aborted as it arrives.
            pending.then((late) => late.abort(), onError: (Object _) {});
            throw TimeoutException('connect', timeout);
          },
        );
      } catch (e) {
        // No connection, so nothing was sent. See RequestNotSentException.
        throw RequestNotSentException(e);
      }
      req.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
      req.write(body);
      // From here on the server may have the request: `close` completes with the
      // answer's headers, not when the bytes have gone. A failure is passed on
      // as it is, and a broadcast then counts as "sent, no answer".
      final resp = await req.close().timeout(timeout);
      // `transform(utf8.decoder).join()` was unbounded: it reads whatever the
      // node sends, for as long as it sends it.
      final text = await readBoundedBody(resp, maxBytes: maxRpcResponseBytes, timeout: timeout);
      return jsonDecode(text);
    } catch (e) {
      // On the shared client, a request given up on (a timeout, an oversized
      // answer) would otherwise leave its connection to be reused mid-answer:
      // drop it.
      if (shared != null) req?.abort(e);
      rethrow;
    } finally {
      if (shared == null) client.close(force: true);
    }
  }

  // ----- Typed helpers -----

  @override
  Future<int> chainId() async => _hexToInt(await call('eth_chainId', []));

  /// Shared by the clients of the endpoint while it is on its way, so a coin
  /// and its tokens refreshing together ask once; a later call asks again, and
  /// sees a new block as soon as there is one.
  @override
  Future<int> blockNumber() => _endpointFor(_configuredUrl())
      .remember('head', Duration.zero, () async => _hexToInt(await call('eth_blockNumber', [])));

  @override
  Future<BigInt> getBalance(String address) async =>
      _hexToBigInt(await call('eth_getBalance', [address, 'latest']));

  @override
  Future<int> getTransactionCount(String address, {bool pending = true}) async =>
      _hexToInt(await call('eth_getTransactionCount', [address, pending ? 'pending' : 'latest']));

  @override
  Future<BigInt> baseFeePerGas() async {
    final block = await call('eth_getBlockByNumber', ['latest', false]);
    if (block is Map<dynamic, dynamic> && block['baseFeePerGas'] != null) {
      return _hexToBigInt(block['baseFeePerGas']);
    }
    return BigInt.zero;
  }

  @override
  Future<BigInt> maxPriorityFeePerGas() async {
    try {
      return _hexToBigInt(await call('eth_maxPriorityFeePerGas', []));
    } catch (_) {
      return BigInt.from(1000000000);
    }
  }

  @override
  Future<BigInt> estimateGas({
    required String from,
    required String to,
    required BigInt value,
    String? data,
  }) async {
    final tx = {'from': from, 'to': to, 'value': '0x${value.toRadixString(16)}'};
    if (data != null && data.isNotEmpty) tx['data'] = data;
    return _hexToBigInt(await call('eth_estimateGas', [tx]));
  }

  @override
  Future<String> ethCall(String to, String data) async {
    final r = await call('eth_call', [
      {'to': to, 'data': data},
      'latest',
    ]);
    if (r is String) return r;
    throw EthereumRpcException('Unexpected eth_call response type: ${r.runtimeType}');
  }

  @override
  Future<String> sendRawTransaction(String rawHex) async {
    final r = await call('eth_sendRawTransaction', [rawHex], fresh: true);
    if (r is String) return r;
    throw EthereumRpcException('Unexpected broadcast response type: ${r.runtimeType}');
  }

  @override
  Future<EthReceipt?> getTransactionReceipt(String hash) async {
    final r = await call('eth_getTransactionReceipt', [hash]);
    if (r is! Map<dynamic, dynamic>) return null;
    return EthReceipt(
      blockNumber: _hexToInt(r['blockNumber']),
      gasUsed: _hexToBigInt(r['gasUsed']),
      effectiveGasPrice: r['effectiveGasPrice'] != null
          ? _hexToBigInt(r['effectiveGasPrice'])
          : BigInt.zero,
      status: r['status'] != null ? _hexToInt(r['status']) : -1,
    );
  }

  @override
  Future<bool> hasTransaction(String hash) async {
    final r = await call('eth_getTransactionByHash', [hash]);
    return r is Map<dynamic, dynamic> && '${r['hash']}'.toLowerCase() == hash.toLowerCase();
  }

  @override
  Future<({BigInt balance, int nonce})> accountAt(String address, int block) {
    final tag = _blockTag(block);
    return _endpointFor(_configuredUrl())
        .remember('account|${address.toLowerCase()}|$block', const Duration(minutes: 1), () async {
          final answers = await batch([
            ('eth_getBalance', [address, tag]),
            ('eth_getTransactionCount', [address, tag]),
          ]);
          for (final a in answers) {
            if (a is Exception) throw a;
          }
          return (balance: _hexToBigInt(answers[0]), nonce: _hexToInt(answers[1]));
        });
  }

  @override
  Future<EthTokenState> tokenAt({
    required String token,
    required String address,
    required int block,
    required int fromBlock,
    bool withBalance = true,
  }) async {
    final tag = _blockTag(block);
    final me = _topicFor(address);
    Map<String, Object?> filter(List<String?> topics) => {
      'fromBlock': _blockTag(fromBlock),
      'toBlock': tag,
      'address': token,
      'topics': topics,
    };
    final answers = await batch([
      if (withBalance)
        (
          'eth_call',
          [
            {'to': token, 'data': erc20BalanceOfData(address)},
            tag,
          ],
        ),
      (
        'eth_getLogs',
        [
          filter([erc20TransferTopic, null, me]),
        ],
      ),
      (
        'eth_getLogs',
        [
          filter([erc20TransferTopic, me]),
        ],
      ),
    ]);
    final logAnswers = withBalance ? answers.skip(1) : answers;
    final balanceAnswer = withBalance ? answers[0] : null;
    final BigInt? balance = balanceAnswer is String ? _hexToBigInt(balanceAnswer) : null;
    final logsError = logAnswers.whereType<Exception>().firstOrNull;
    if (logsError != null) return (balance: balance, logs: null, logsError: logsError);
    try {
      final logs = <String, EthTransferLog>{};
      for (final answer in logAnswers) {
        if (answer is! List<dynamic>) throw EthereumRpcException('Malformed logs');
        for (final raw in answer) {
          final log = _transferLog(raw);
          if (log != null) logs[log.key] = log;
        }
      }
      return (balance: balance, logs: logs.values.toList(), logsError: null);
    } catch (e) {
      return (balance: balance, logs: null, logsError: e);
    }
  }

  /// A `Transfer` log, or null for one that is not a well-formed one (a log
  /// a reorganization removed, a non-standard event under the same topic).
  static EthTransferLog? _transferLog(Object? raw) {
    if (raw is! Map<dynamic, dynamic> || raw['removed'] == true) return null;
    final topics = raw['topics'];
    if (topics is! List<dynamic> || topics.length != 3) return null;
    if ('${topics[0]}'.toLowerCase() != erc20TransferTopic) return null;
    final hash = raw['transactionHash'];
    final data = raw['data'];
    if (hash is! String || data is! String) return null;
    return EthTransferLog(
      txHash: hash,
      logIndex: _hexToInt(raw['logIndex']),
      blockNumber: _hexToInt(raw['blockNumber']),
      token: '${raw['address']}'.toLowerCase(),
      from: _addressOfTopic('${topics[1]}'),
      to: _addressOfTopic('${topics[2]}'),
      value: _hexToBigInt(data == '0x' ? '0x0' : data),
      timestamp: raw['blockTimestamp'] is String ? _hexToInt(raw['blockTimestamp']) : null,
    );
  }

  static String _blockTag(int block) => '0x${block.toRadixString(16)}';

  /// A 32-byte topic holding [address].
  static String _topicFor(String address) =>
      '0x${address.toLowerCase().replaceFirst('0x', '').padLeft(64, '0')}';

  static String _addressOfTopic(String topic) {
    final clean = topic.toLowerCase().replaceFirst('0x', '');
    return '0x${clean.substring(clean.length - 40)}';
  }

  static int _hexToInt(dynamic hex) => _hexToBigInt(hex).toInt();

  static BigInt _hexToBigInt(dynamic hex) => parseHexQuantity(hex);
}
