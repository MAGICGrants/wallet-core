/// A mined transaction's receipt, reduced to the four fields the wallet reads.
class EthReceipt {
  EthReceipt({
    required this.blockNumber,
    required this.gasUsed,
    required this.effectiveGasPrice,
    required this.status,
  });

  final int blockNumber;
  final BigInt gasUsed;
  final BigInt effectiveGasPrice;

  /// 1 success, 0 failed, -1 unknown.
  final int status;
}

/// One ERC-20 `Transfer(from, to, value)` event, from `eth_getLogs`.
class EthTransferLog {
  EthTransferLog({
    required this.txHash,
    required this.logIndex,
    required this.blockNumber,
    required this.token,
    required this.from,
    required this.to,
    required this.value,
    this.timestamp,
  });

  final String txHash;

  /// Unix seconds of its block, when the node says (`blockTimestamp`).
  final int? timestamp;
  final int logIndex;
  final int blockNumber;

  /// The contract that emitted it, lower case.
  final String token;

  /// Lower case.
  final String from;
  final String to;
  final BigInt value;

  /// What identifies it in a wallet's records: one transaction can carry
  /// several transfers.
  String get key => '${txHash.toLowerCase()}:$logIndex';
}

/// A token's state at one block: its balance, and the transfers to or from the
/// address over a block range, or why they could not be read.
typedef EthTokenState = ({BigInt? balance, List<EthTransferLog>? logs, Object? logsError});

class EthereumRpcException implements Exception {
  EthereumRpcException(this.message, {this.fromNode = false, this.code});

  final String message;

  /// The JSON-RPC error code the node gave, when it gave one.
  final int? code;

  /// True when this carries a JSON-RPC `error` the node returned — the node saw
  /// the request and refused it. False for transport or parse failures, where no
  /// usable answer came back and a broadcast's fate is therefore unknown. See
  /// `EthereumChainWallet.commitTx`.
  final bool fromNode;

  @override
  String toString() => 'EthereumRpcException: $message';
}

/// A quantity as a node writes it: `0x` and hex digits, nothing else. A bare
/// `0x` is zero, as some nodes write it.
///
/// `BigInt.parse` alone also takes a sign, and no quantity here can be
/// negative: a price or a gas limit below zero would make the fee the user is
/// shown another one than the fee that is signed.
BigInt parseHexQuantity(Object? hex) {
  // The type or the shape, never the value: a malformed field here is
  // server-controlled and this message reaches a log.
  if (hex is! String) {
    throw EthereumRpcException('Expected a hex string, got ${hex.runtimeType}');
  }
  if (!_hexQuantity.hasMatch(hex)) throw EthereumRpcException('Malformed hex quantity');
  return hex.length == 2 ? BigInt.zero : BigInt.parse(hex.substring(2), radix: 16);
}

final _hexQuantity = RegExp(r'^0x[0-9a-fA-F]*$');

/// The JSON-RPC surface `EthereumChainWallet` actually uses.
///
/// Same discipline as `ElectrumApi`: the seam is shaped by what the caller
/// needs, not by everything `eth_*` can do, so a fake has a small surface to be
/// honest about. Notably absent is the untyped `call(method, params)`; the
/// wallet never reaches past these helpers, and exposing it would let a test
/// stub a method the wallet does not use.
abstract class EthereumRpcApi {
  /// Points the client at [url]. Called on every connect, so it must be
  /// idempotent and must replace any previous endpoint.
  void configure({required String url, int? socksPort});

  /// Forgets the endpoint and its route, and ends the reads under way there,
  /// which fail; not a broadcast. Until the next [configure] nothing is sent:
  /// every call fails with a `RequestNotSentException`.
  void disconnect();

  bool get isConfigured;

  /// The configured endpoint. Needed because `web3dart`'s `Web3Client` demands
  /// one even when it is only used to sign offline.
  String? get url;

  Future<int> chainId();

  Future<int> blockNumber();

  Future<BigInt> getBalance(String address);

  /// Nonce including pending transactions, so two sends in a row don't collide.
  /// Account nonce. [pending] true counts the mempool (the next nonce to sign at);
  /// false counts only mined txs (used to reconcile a lost-reply send).
  Future<int> getTransactionCount(String address, {bool pending = true});

  /// Base fee of the latest block (EIP-1559). Zero on a pre-1559 chain.
  Future<BigInt> baseFeePerGas();

  Future<BigInt> maxPriorityFeePerGas();

  Future<BigInt> estimateGas({
    required String from,
    required String to,
    required BigInt value,
    String? data,
  });

  /// Read-only contract call. Returns the raw hex result.
  Future<String> ethCall(String to, String data);

  Future<String> sendRawTransaction(String rawHex);

  /// Null while the transaction is still pending.
  Future<EthReceipt?> getTransactionReceipt(String hash);

  /// Whether the node has the transaction, in a block or waiting for one.
  Future<bool> hasTransaction(String hash);

  /// [address]'s balance and mined nonce at [block], read together (one round
  /// trip, both at the same block). Every wallet on this endpoint asking for
  /// the same block shares one answer.
  Future<({BigInt balance, int nonce})> accountAt(String address, int block);

  /// [token]'s `Transfer` events to or from [address] in `fromBlock..block`,
  /// and with [withBalance] its balance for [address] at [block], in one round
  /// trip. A node that refuses the range (too many blocks for its limits) or
  /// the logs call still answers the balance, with the reason in `logsError`.
  /// Ask for the balance only at the latest block: a node that keeps no old
  /// state refuses it at an older one.
  Future<EthTokenState> tokenAt({
    required String token,
    required String address,
    required int block,
    required int fromBlock,
    bool withBalance = true,
  });
}
