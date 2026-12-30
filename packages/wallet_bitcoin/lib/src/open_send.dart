import 'package:bitcoin_base/bitcoin_base.dart';
import 'package:blockchain_utils/blockchain_utils.dart' show BytesUtils;

import 'bitcoin_pending_tx.dart';
import 'bitcoin_txid.dart';

/// A send of ours that no server has confirmed: refused, or never answered.
///
/// A server's refusal is its word, and no proof that a payment is not in the
/// network; a lost answer is not even that. Two transactions that share a coin
/// can never both be mined, so until the chain settles this one, the next
/// payment spends at least one of its [coins]: by the copy kept here, whatever
/// the server has since said of them.
class OpenSend {
  OpenSend({
    required this.txid,
    required this.rawHex,
    required this.coins,
    required this.server,
    required this.sentAt,
    this.refused = false,
    this.replacedBy,
  });

  final String txid;
  final String rawHex;
  final List<SpentCoin> coins;

  /// The server it was handed to, by a hash of its address.
  final String server;

  /// Unix seconds.
  final int sentAt;

  /// The server said it refused it: not in the history, unlike one that was
  /// never answered.
  bool refused;

  /// Another transaction of ours that spends one of [coins] and is in the
  /// network. The two exclude each other, so the next payment need not. Kept
  /// until that one is mined.
  String? replacedBy;

  late final ParsedBtcTx _tx = parseBtcTx(rawHex);

  /// Its real size, in vbytes.
  late final int vsize = BtcTransaction.fromRaw(rawHex).getVSize();

  int get feeSats =>
      coins.fold(0, (sum, c) => sum + c.valueSats) -
      _tx.outputs.fold(0, (sum, o) => sum + o.valueSats);

  bool spends(String txHash, int vout) => coins.any((c) => c.txHash == txHash && c.vout == vout);

  bool sharesCoinWith(Iterable<SpentCoin> others) => others.any((c) => spends(c.txHash, c.vout));

  Map<String, dynamic> toJson() => {
    'txid': txid,
    'raw': rawHex,
    'coins': [for (final c in coins) c.toJson()],
    'server': server,
    'sent_at': sentAt,
    if (refused) 'refused': true,
    'replaced_by': ?replacedBy,
  };

  /// Null for anything that is not one: its bytes must hash to its id, and
  /// spend its coins.
  static OpenSend? fromJson(Object? j) {
    if (j is! Map<String, dynamic>) return null;
    try {
      final send = OpenSend(
        txid: j['txid'] as String,
        rawHex: j['raw'] as String,
        coins: [for (final c in j['coins'] as List<dynamic>) SpentCoin.fromJson(c)],
        server: j['server'] as String,
        sentAt: j['sent_at'] as int,
        refused: j['refused'] == true,
        replacedBy: j['replaced_by'] as String?,
      );
      final whole =
          computeTxid(send.rawHex) == send.txid &&
          send._tx.inputs.every((i) => send.spends(i.prevTxid, i.prevIndex));
      return whole ? send : null;
    } catch (_) {
      return null;
    }
  }
}

/// Whether [rawHex] spends [coin] with a signature by the key it was paid to.
///
/// Only this wallet has that key, on this device or another one. So a
/// transaction that passes is the wallet's own, whoever shows it; one that only
/// names the coin proves nothing.
bool isSignedSpendOf(String rawHex, SpentCoin coin, BitcoinNetwork network) {
  try {
    final tx = BtcTransaction.fromRaw(rawHex);
    final i = tx.inputs.indexWhere((t) => t.txId == coin.txHash && t.txIndex == coin.vout);
    if (i < 0) return false;
    final [signature, publicKey] = tx.witnesses[i].stack;
    final key = ECPublic.fromHex(publicKey);
    if (key.toP2wpkhAddress().toAddress(network) != coin.address) return false;
    final bytes = BytesUtils.fromHexString(signature);
    if (bytes.last != BitcoinOpCodeConst.SIGHASH_ALL) return false;
    final digest = tx.getTransactionSegwitDigit(
      txInIndex: i,
      script: key.toP2pkhAddress().toScriptPubKey(),
      amount: BigInt.from(coin.valueSats),
    );
    return key.verifyTransaactionSignature(digest, bytes);
  } catch (_) {
    return false;
  }
}
