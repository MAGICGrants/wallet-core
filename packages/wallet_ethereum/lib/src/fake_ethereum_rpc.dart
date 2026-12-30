import 'package:wallet_infra/wallet_infra.dart' show RequestNotSentException;
import 'package:web3dart/crypto.dart';

import 'ethereum_rpc_api.dart';

/// A scriptable [EthereumRpcApi] with no network behind it.
///
/// Exported rather than hidden in `test/`, for the same reason as
/// `FakeElectrumClient`: the paths worth testing misbehave
/// against real nodes; a chain-id mismatch, a reverting `estimateGas`, a
/// broadcast the mempool rejects, and the consuming apps should be able to test
/// them too.
///
/// Every value defaults to something a healthy mainnet node would return, so a
/// test only sets what it is about.
class FakeEthereumRpc implements EthereumRpcApi {
  FakeEthereumRpc({this.chainIdValue = 1});

  // ----- Script -----

  int chainIdValue;
  int blockNumberValue = 21000000;
  BigInt balanceValue = BigInt.zero;
  int nonceValue = 0;

  /// Mined nonce reported for `pending: false`; defaults to [nonceValue] when left
  /// null, so tests that don't care about reconciliation need not set it.
  int? minedNonceValue;
  BigInt baseFeeValue = BigInt.from(20000000000); // 20 gwei
  BigInt tipValue = BigInt.from(1000000000); // 1 gwei
  BigInt? estimateGasValue;
  String ethCallValue = '0x0';

  /// Overrides the transaction hash [sendRawTransaction] reports.
  ///
  /// Null, the default, makes the fake behave like a working node and hash the
  /// bytes it was actually given. It used to return a fixed `0xabab…`, which no
  /// node would ever say for a real transaction, so nothing could observe that
  /// `commitTx` never compared the node's answer with the hash it had signed.
  /// Set this to drive the disagreement case deliberately.
  String? broadcastHash;

  /// Receipts by transaction hash. An absent hash reads as "still pending",
  /// which is what a node returns before the transaction is mined.
  final Map<String, EthReceipt> receipts = {};

  /// Transactions the node has, by hash; see [hasTransaction]. One with a
  /// receipt counts too.
  final Set<String> known = {};

  /// Every token `Transfer` on chain; [tokenAt] serves those in its range that
  /// involve its address.
  final List<EthTransferLog> logs = [];

  /// Widest block range [tokenAt]'s logs accept, as a provider limits it;
  /// wider is refused with a node error. Null: no limit.
  int? maxLogRange;

  /// When set, [tokenAt]'s logs fail with it (the balance still answers).
  Object? logsError;

  /// The blocks [accountAt] was asked about, and the ranges [tokenAt] was,
  /// with whether it asked for the balance too.
  final List<int> accountBlocks = [];
  final List<({int from, int to})> logRanges = [];
  final List<bool> balanceAsked = [];

  /// Errors by member name (`chainId`, `estimateGas`, `sendRawTransaction`, …).
  /// Takes precedence over the scripted value.
  final Map<String, Object> failing = {};

  // ----- Recording -----

  final List<String> calls = [];
  final List<String> broadcasts = [];
  final List<({String url, int? socksPort})> configurations = [];

  int countOf(String member) => calls.where((c) => c == member).length;

  // ----- EthereumRpcApi -----

  String? _url;

  @override
  void configure({required String url, int? socksPort}) {
    configurations.add((url: url, socksPort: socksPort));
    _url = url.startsWith('http') ? url : 'https://$url';
    _disconnected = false;
  }

  bool _disconnected = false;

  @override
  void disconnect() {
    _url = null;
    _disconnected = true;
  }

  @override
  bool get isConfigured => _url != null && _url!.isNotEmpty;

  @override
  String? get url => _url;

  @override
  Future<int> chainId() async => _guard('chainId', chainIdValue);

  @override
  Future<int> blockNumber() async => _guard('blockNumber', blockNumberValue);

  @override
  Future<BigInt> getBalance(String address) async => _guard('getBalance', balanceValue);

  @override
  Future<int> getTransactionCount(String address, {bool pending = true}) async =>
      _guard('getTransactionCount', pending ? nonceValue : (minedNonceValue ?? nonceValue));

  @override
  Future<BigInt> baseFeePerGas() async => _guard('baseFeePerGas', baseFeeValue);

  @override
  Future<BigInt> maxPriorityFeePerGas() async => _guard('maxPriorityFeePerGas', tipValue);

  @override
  Future<BigInt> estimateGas({
    required String from,
    required String to,
    required BigInt value,
    String? data,
  }) async => _guard('estimateGas', estimateGasValue ?? BigInt.from(21000));

  @override
  Future<String> ethCall(String to, String data) async => _guard('ethCall', ethCallValue);

  @override
  Future<String> sendRawTransaction(String rawHex) async {
    if (!_disconnected) broadcasts.add(rawHex);
    final hash = broadcastHash ?? '0x${bytesToHex(keccak256(hexToBytes(rawHex)))}';
    return _guard('sendRawTransaction', hash);
  }

  @override
  Future<EthReceipt?> getTransactionReceipt(String hash) async =>
      _guard('getTransactionReceipt', receipts[hash]);

  @override
  Future<bool> hasTransaction(String hash) async =>
      _guard('hasTransaction', known.contains(hash) || receipts.containsKey(hash));

  @override
  Future<({BigInt balance, int nonce})> accountAt(String address, int block) async {
    accountBlocks.add(block);
    return _guard('accountAt', (balance: balanceValue, nonce: minedNonceValue ?? nonceValue));
  }

  @override
  Future<EthTokenState> tokenAt({
    required String token,
    required String address,
    required int block,
    required int fromBlock,
    bool withBalance = true,
  }) async {
    _guard('tokenAt', null);
    logRanges.add((from: fromBlock, to: block));
    balanceAsked.add(withBalance);
    final clean = ethCallValue.startsWith('0x') ? ethCallValue.substring(2) : ethCallValue;
    final balance = withBalance ? BigInt.parse(clean.isEmpty ? '0' : clean, radix: 16) : null;
    final failure = logsError;
    if (failure != null) return (balance: balance, logs: null, logsError: failure);
    final limit = maxLogRange;
    if (limit != null && block - fromBlock + 1 > limit) {
      return (
        balance: balance,
        logs: null,
        logsError: EthereumRpcException(
          'query exceeds max block range $limit',
          fromNode: true,
          code: -32602,
        ),
      );
    }
    final me = address.toLowerCase();
    return (
      balance: balance,
      logs: [
        for (final l in logs)
          if (l.token == token.toLowerCase() &&
              l.blockNumber >= fromBlock &&
              l.blockNumber <= block &&
              (l.from == me || l.to == me))
            l,
      ],
      logsError: null,
    );
  }

  T _guard<T>(String member, T value) {
    if (_disconnected) throw const RequestNotSentException('RPC URL not configured');
    calls.add(member);
    final error = failing[member];
    if (error != null) throw error;
    return value;
  }
}
