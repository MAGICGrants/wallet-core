import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_infra/wallet_infra.dart';

/// A coin a transaction of this wallet spends, with all it takes to spend it
/// again: where it is, what it is worth, and which key it was paid to. The value
/// and the script are those of its parent transaction, not a server's word.
class SpentCoin {
  const SpentCoin({
    required this.txHash,
    required this.vout,
    required this.valueSats,
    required this.height,
    required this.address,
    required this.isChange,
    required this.index,
  });

  /// The parent transaction, and which of its outputs.
  final String txHash;
  final int vout;
  final int valueSats;

  /// The block of the parent as the server had it, or 0.
  final int height;

  /// The wallet's P2WPKH address it was paid to, which is its script.
  final String address;

  /// That address's key: its chain, and the index there.
  final bool isChange;
  final int index;

  Map<String, dynamic> toJson() => {
    'tx_hash': txHash,
    'vout': vout,
    'value': valueSats,
    'height': height,
    'address': address,
    'is_change': isChange,
    'index': index,
  };

  /// Throws on anything that is not one.
  factory SpentCoin.fromJson(Object? json) {
    final j = json as Map<String, dynamic>;
    return SpentCoin(
      txHash: j['tx_hash'] as String,
      vout: j['vout'] as int,
      valueSats: j['value'] as int,
      height: j['height'] as int,
      address: j['address'] as String,
      isChange: j['is_change'] as bool,
      index: j['index'] as int,
    );
  }
}

/// A signed-but-not-yet-broadcast Bitcoin transaction.
class BitcoinPendingTx implements PendingTransaction {
  BitcoinPendingTx({
    required this.amountBaseUnits,
    required this.feeBaseUnits,
    required this.rawHex,
    required this.coins,
  });

  /// Satoshis, always exact.
  @override
  final BigInt amountBaseUnits;

  @override
  final BigInt feeBaseUnits;

  /// Hex-encoded raw transaction, ready for
  /// `blockchain.transaction.broadcast`.
  final String rawHex;

  /// The coins it spends. The wallet takes them out
  /// of its UTXO cache once the broadcast succeeds, and keeps them with a send
  /// whose end is not known.
  final List<SpentCoin> coins;

  List<({String txHash, int vout})> get spentOutpoints => [
    for (final c in coins) (txHash: c.txHash, vout: c.vout),
  ];

  @override
  String toString() =>
      'BitcoinPendingTx(${Redact.amount(amountBaseUnits)}, '
      'fee ${Redact.amount(feeBaseUnits)}, ${coins.length} inputs)';
}
