import 'dart:convert';

import 'package:wallet_infra/wallet_infra.dart';
import 'package:web3dart/crypto.dart' show bytesToHex, keccakUtf8;

/// One of the account's sends, as far as the next one has to know it.
class OwnSend {
  const OwnSend({
    required this.hash,
    required this.nonce,
    required this.tip,
    required this.maxFee,
    required this.server,
    required this.at,
    this.accepted = false,
    this.settled = false,
    this.refused = false,
    this.toTell = false,
  });

  /// Of the signed bytes, lower case.
  final String hash;
  final int nonce;

  /// What it offers per gas, in wei: the tip, and the most in all.
  final BigInt tip;
  final BigInt maxFee;

  /// The server it was handed to ([OwnSends.tagOf]).
  final String server;

  /// When, in epoch milliseconds.
  final int at;

  /// Whether a server said it took it, or has shown it since.
  final bool accepted;

  /// Whether its nonce was taken: by another send of ours that is in the
  /// network, or by something else that the chain has mined.
  final bool settled;

  /// Whether the server said it refused it, so that the user believes that it
  /// was not sent.
  final bool refused;

  /// Whether it was [refused] and is in the network all the same, or may be, and
  /// the user has not been told: no other payment before that.
  final bool toTell;

  /// Refused, or never answered: nobody knows whether it will be mined.
  bool get isOpen => !accepted && !settled;

  OwnSend _with({
    bool accepted = false,
    bool settled = false,
    bool refused = false,
    bool toTell = false,
  }) => OwnSend(
    hash: hash,
    nonce: nonce,
    tip: tip,
    maxFee: maxFee,
    server: server,
    at: at,
    accepted: accepted,
    settled: settled,
    refused: refused,
    toTell: toTell,
  );

  Map<String, dynamic> _toJson() => {
    'hash': hash,
    'nonce': nonce,
    'tip': '$tip',
    'max_fee': '$maxFee',
    'server': server,
    'at': at,
    if (accepted) 'accepted': true,
    if (settled) 'settled': true,
    if (refused) 'refused': true,
    if (toTell) 'to_tell': true,
  };

  static OwnSend? _fromJson(Object? j) {
    if (j is! Map<String, dynamic>) return null;
    final hash = j['hash'], nonce = j['nonce'];
    if (hash is! String || nonce is! int) return null;
    return OwnSend(
      hash: hash,
      nonce: nonce,
      tip: BigInt.tryParse('${j['tip']}') ?? BigInt.zero,
      maxFee: BigInt.tryParse('${j['max_fee']}') ?? BigInt.zero,
      server: '${j['server'] ?? ''}',
      at: j['at'] is int ? j['at'] as int : 0,
      accepted: j['accepted'] == true,
      settled: j['settled'] == true,
      refused: j['refused'] == true,
      toTell: j['to_tell'] == true,
    );
  }
}

/// The account's sends from the moment their bytes go to a server.
///
/// A server's refusal is its word, and no proof that a payment is not in the
/// network; a lost answer is not even that. Two transactions with one nonce can
/// never both be mined, so the next payment signs at the nonce of such a send
/// ([openSlot]) and not at the one the server counts.
///
/// One list for the account on its chain, because the coin and its tokens share
/// one row of nonces. It is in the keystore, where each of their wallets reads
/// it whether or not the others are open. Amounts and recipients are not in it:
/// those stay in the wallet's encrypted cache.
class OwnSends {
  OwnSends(this._key, String address) : _account = tagOf(address.toLowerCase());

  final String _key;

  /// Whose sends these are: another wallet's, left by a restore over it, say
  /// nothing about this one's.
  final String _account;

  /// How long a send whose nonce is behind the account is still listed, for the
  /// other wallets to see what took that nonce.
  static const _keepPassed = Duration(days: 1);

  /// Changes one at a time: each reads, changes and writes the whole list.
  static Future<void> _last = Future.value();

  /// What the keystore has not taken, or could not be read to be put with, by
  /// list. It holds while the app runs, and joins the stored list as soon as
  /// that can be read and written.
  static final Map<String, List<OwnSend>> _unsaved = {};

  String get _id => '$_key|$_account';

  /// Stands for a server or an account without naming it.
  static String tagOf(String name) => bytesToHex(keccakUtf8(name)).substring(0, 16);

  Future<List<OwnSend>> read() async {
    if (_unsaved.containsKey(_id)) await _change((_) => null);
    await _last;
    return (await _load()).sends;
  }

  /// The list, and whether it is whole: not when the keystore would not give
  /// what it has.
  Future<({List<OwnSend> sends, bool whole})> _load() async {
    final unsaved = _unsaved[_id] ?? const [];
    final String? raw;
    try {
      raw = await WalletSecrets.store.read(_key);
    } catch (e) {
      log(LogLevel.warn, 'own sends could not be read: ${e.runtimeType}');
      return (sends: unsaved, whole: false);
    }
    return (
      sends: [
        for (final s in _decode(raw))
          if (!unsaved.any((u) => u.hash == s.hash)) s,
        ...unsaved,
      ],
      whole: true,
    );
  }

  Iterable<OwnSend> _decode(String? raw) {
    if (raw == null || raw.isEmpty) return const [];
    try {
      final j = jsonDecode(raw);
      if (j is! Map<String, dynamic> || j['account'] != _account) return const [];
      final sends = j['sends'];
      return sends is List<dynamic> ? sends.map(OwnSend._fromJson).nonNulls : const [];
    } catch (_) {
      return const [];
    }
  }

  /// Null from [change] leaves the list as it is. One that could not be read is
  /// never written over.
  Future<void> _change(List<OwnSend>? Function(List<OwnSend> sends) change) {
    final done = _last.then((_) async {
      final (:sends, :whole) = await _load();
      final changed = change(sends) ?? (_unsaved.containsKey(_id) ? sends : null);
      if (changed == null) return;
      if (!whole) {
        _unsaved[_id] = changed;
        return;
      }
      try {
        await WalletSecrets.store.write(
          _key,
          jsonEncode({
            'account': _account,
            'sends': [for (final s in changed) s._toJson()],
          }),
        );
        _unsaved.remove(_id);
      } catch (e) {
        log(LogLevel.warn, 'own sends could not be written: ${e.runtimeType}');
        _unsaved[_id] = changed;
      }
    });
    _last = done;
    return done;
  }

  /// Adds [send] before its bytes go out. One that is listed, and goes out again,
  /// waits for its answer like a new one, unless it was accepted.
  Future<void> note(OwnSend send) => _change((sends) {
    final listed = sends.where((s) => s.hash == send.hash).firstOrNull;
    final passed = send.at - _keepPassed.inMilliseconds;
    return [
      for (final s in sends)
        if (s.hash != send.hash && (s.nonce >= send.nonce || s.at > passed)) s,
      listed == null
          ? send
          : listed._with(accepted: listed.accepted, refused: send.refused && !listed.accepted),
    ];
  });

  /// The server said it refused it.
  Future<void> markRefused(String hash) =>
      _mark(hash, (s) => s.isOpen, (s) => s._with(refused: true));

  /// The send is in the network: the next one goes after it, and need not
  /// exclude another one at its nonce, since this one does.
  Future<void> markAccepted(String hash) => _change((sends) {
    final own = sends.where((s) => s.hash == hash).firstOrNull;
    if (own == null) return null;
    bool isRival(OwnSend s) => s.nonce == own.nonce && s.isOpen && s.hash != hash;
    if (own.accepted && !sends.any(isRival)) return null;
    return [
      for (final s in sends)
        s.hash == hash
            ? s._with(accepted: true, toTell: s.toTell || (s.refused && !s.accepted))
            : isRival(s)
            ? s._with(settled: true)
            : s,
    ];
  });

  /// The chain has passed its nonce, with something that is no other send of ours
  /// that a server has: perhaps with this one.
  Future<void> markPassed(String hash) =>
      _mark(hash, (s) => s.isOpen, (s) => s._with(settled: true, toTell: s.refused));

  /// The user knows what became of the refused sends.
  Future<void> told() => _change((sends) {
    if (!sends.any((s) => s.toTell)) return null;
    return [
      for (final s in sends) s.toTell ? s._with(accepted: s.accepted, settled: s.settled) : s,
    ];
  });

  Future<void> _mark(
    String hash,
    bool Function(OwnSend s) applies,
    OwnSend Function(OwnSend s) as,
  ) => _change((sends) {
    if (!sends.any((s) => s.hash == hash && applies(s))) return null;
    return [for (final s in sends) s.hash == hash ? as(s) : s];
  });

  /// The send never left the device.
  Future<void> forget(String hash) => _change((sends) {
    if (!sends.any((s) => s.hash == hash)) return null;
    return [
      for (final s in sends)
        if (s.hash != hash) s,
    ];
  });

  static Future<void> delete(String key) async {
    _unsaved.removeWhere((k, _) => k.startsWith('$key|'));
    await WalletSecrets.store.delete(key);
  }

  /// The open send the next payment has to exclude: the one with the lowest
  /// nonce the chain has not passed, [mined] being the first it has not. Null
  /// when there is none.
  static OwnSend? openSlot(List<OwnSend> sends, int mined) {
    OwnSend? lowest;
    for (final s in sends) {
      if (s.nonce < mined || !s.isOpen) continue;
      if (lowest == null || s.nonce < lowest.nonce) lowest = s;
    }
    return lowest;
  }

  /// The least a replacement of [offer] must offer for nodes to take it in its
  /// place: 10% more, rounded up.
  static BigInt replacing(BigInt offer) =>
      (offer * BigInt.from(110) + BigInt.from(99)) ~/ BigInt.from(100);
}
