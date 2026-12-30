import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show Random;

import 'package:bitcoin_base/bitcoin_base.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_bitcoin/src/open_send.dart';
import 'package:wallet_bitcoin/wallet_bitcoin.dart';
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_infra/testing.dart';
import 'package:wallet_infra/wallet_infra.dart';

/// Sends whose end is not known: refused by the server, or never answered. Each
/// is kept with its coins, and the next payment spends one of them, so that only
/// one of the two can ever be mined.
const _mnemonic =
    'abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon abandon abandon about';
const _password = 'wallet-password';
const _receive0 = 'bc1qcr8te4kr609gcawutmrza0j4xv80jy8z306fyu';
const _receive1 = 'bc1qnjg0jd8228aq7egyzacy8cys3knf9xvrerkf9g';
const _theirs = 'bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4';
// BIP350's P2TR example.
const _theirTaproot = 'bc1p0xlxvlhemja6c4dqv22uapctqupfhlxm9h8z3k2e72q4k9hcz7vqzk5jj0';

String _sh(String address) =>
    BitcoinAddressUtils.scriptHash(address, network: BitcoinNetwork.mainnet);

const _refused = BroadcastFailure(BroadcastOutcome.rejected);
const _unanswered = BroadcastFailure(BroadcastOutcome.unknown);

/// A server with a pool and blocks, by the rules real nodes keep for a
/// transaction that spends the coin of another: a higher rate, and the other's
/// fee and 1 sat/vB of its own size on top. What it says of a broadcast is
/// [says], whatever it did with it.
class _Server extends FakeElectrumClient {
  final Map<String, String> raws = {};
  final Map<String, int> heights = {};
  final List<String> received = [];

  /// Thrown for a broadcast it nevertheless took. Null: the honest answer.
  Object? says;

  /// Refuses broadcasts, and really does.
  bool refuses = false;

  /// Shows no transaction that spends a coin, only that the coin is gone.
  bool hidesSpends = false;

  /// Broadcasts wait for this before they are answered.
  Completer<void>? hold;

  _Server() {
    handlers['blockchain.scripthash.subscribe'] = (p) {
      final history = _history('${p[0]}');
      return history.isEmpty ? null : 'status ${jsonEncode(history)} $_spent';
    };
    handlers['blockchain.scripthash.get_history'] = (p) => _history('${p[0]}');
    handlers['blockchain.scripthash.listunspent'] = (p) => [
      for (final MapEntry(key: txid, value: raw) in raws.entries)
        for (final (i, o) in parseBtcTx(raw).outputs.indexed)
          if (_scriptHash(o) == p[0] && !_spent.contains('$txid:$i') && _shows(txid))
            ElectrumFixtures.utxo(
              txHash: txid,
              vout: i,
              valueSats: o.valueSats,
              height: heights[txid]!,
            ),
    ];
    handlers['blockchain.transaction.get'] = (p) => _shows('${p[0]}') ? raws[p[0]] : null;
    handlers['blockchain.block.header'] = (_) => '';
    tipAt(DateTime.now().subtract(const Duration(minutes: 5)));
  }

  /// Its newest block is from [time].
  void tipAt(DateTime time) {
    final seconds = time.millisecondsSinceEpoch ~/ 1000;
    final le = [for (var i = 0; i < 4; i++) (seconds >> (8 * i)) & 0xff];
    headerSubscription = {
      'height': 800000,
      'hex': '${'00' * 68}${le.map((b) => b.toRadixString(16).padLeft(2, '0')).join()}${'00' * 8}',
    };
  }

  static String _scriptHash(ParsedBtcOutput o) => _hashes[o.scriptHex] ??= () {
    try {
      final address = Script.fromRaw(hexData: o.scriptHex)
          .toAddress(network: BitcoinNetwork.mainnet);
      return _sh(address);
    } catch (_) {
      return '';
    }
  }();
  static final Map<String, String> _hashes = {};

  /// Every coin spent by a transaction it has.
  Set<String> get _spent => {
    for (final raw in raws.values)
      for (final i in parseBtcTx(raw).inputs) '${i.prevTxid}:${i.prevIndex}',
  };

  bool _spendsAnything(String txid) =>
      parseBtcTx(raws[txid]!).inputs.any((i) => raws.containsKey(i.prevTxid));
  bool _shows(String txid) =>
      raws.containsKey(txid) && !(hidesSpends && heights[txid] == 0 && _spendsAnything(txid));

  List<Map<String, dynamic>> _history(String sh) => [
    for (final MapEntry(key: txid, value: raw) in raws.entries)
      if (_shows(txid))
        if (parseBtcTx(raw).outputs.any((o) => _scriptHash(o) == sh) ||
            parseBtcTx(raw).inputs.any((i) {
              final parent = raws[i.prevTxid];
              return parent != null && _scriptHash(parseBtcTx(parent).outputs[i.prevIndex]) == sh;
            }))
          ElectrumFixtures.historyEntry(txHash: txid, height: heights[txid]!),
  ];

  String fund(String address, int sats, {int nonce = 0}) {
    final f = ElectrumFixtures.fundingTx(address: address, valueSats: sats, nonce: nonce);
    put(f.rawHex, height: 799990);
    return f.txid;
  }

  void put(String raw, {int height = 0}) {
    final txid = computeTxid(raw);
    raws[txid] = raw;
    heights[txid] = height;
  }

  int _feeOf(String raw) {
    final tx = parseBtcTx(raw);
    int value(ParsedBtcInput i) => parseBtcTx(raws[i.prevTxid]!).outputs[i.prevIndex].valueSats;
    return tx.inputs.fold(0, (a, i) => a + value(i)) -
        tx.outputs.fold(0, (a, o) => a + o.valueSats);
  }

  @override
  Future<String> broadcastTransaction(String rawHex) async {
    received.add(rawHex);
    final refusal = refuses ? _refused : _take(rawHex);
    await hold?.future;
    final answer = says ?? refusal;
    if (answer != null) throw answer;
    return computeTxid(rawHex);
  }

  Object? _take(String raw) {
    final txid = computeTxid(raw);
    if (raws.containsKey(txid)) return const BroadcastFailure(BroadcastOutcome.alreadyKnown);
    final spends = {for (final i in parseBtcTx(raw).inputs) '${i.prevTxid}:${i.prevIndex}'};
    if (parseBtcTx(raw).inputs.any((i) => !raws.containsKey(i.prevTxid))) return _refused;
    final rivals = [
      for (final other in raws.keys)
        if (parseBtcTx(raws[other]!).inputs
            .any((i) => spends.contains('${i.prevTxid}:${i.prevIndex}')))
          other,
    ];
    if (rivals.any((r) => heights[r]! > 0)) return _refused;
    final fee = _feeOf(raw), size = BtcTransaction.fromRaw(raw).getVSize();
    for (final r in rivals) {
      final other = _feeOf(raws[r]!), otherSize = BtcTransaction.fromRaw(raws[r]!).getVSize();
      if (fee / size <= other / otherSize || fee < other + size) return _refused;
    }
    rivals.forEach(raws.remove);
    put(raw);
    return null;
  }

  void mine() => heights.updateAll((_, h) => h > 0 ? h : 800000);

  Set<String> coinsOf(String raw) => {
    for (final i in parseBtcTx(raw).inputs) '${i.prevTxid}:${i.prevIndex}',
  };

  /// Payments to somebody else that it has in a block.
  int get paid => [
    for (final txid in raws.keys)
      if (heights[txid]! > 0 && _spendsAnything(txid)) txid,
  ].length;
}

void main() {
  late Directory tmp;
  late _Server server;
  final opened = <CryptoWallet>{};

  setUpAll(() => WalletFileCrypto.kdf = const FastTestPbkdf2());
  tearDownAll(() => WalletFileCrypto.kdf = null);

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('open_sends');
    SharedPreferencesService.store = MemoryPreferenceStore();
    WalletSecrets.store = MemorySecretStore();
    WalletAppConfig.install(WalletAppConfig.spice, directories: FixedDirectories(tmp));
    WalletLog.sink = MemoryLogSink();
    server = _Server();
  });

  tearDown(() {
    WalletAppConfig.resetForTesting();
    SharedPreferencesService.resetForTesting();
    WalletSecrets.resetForTesting();
    WalletLog.resetForTesting();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  /// Reads the server afresh, as after any change of its.
  Future<void> sync(BitcoinWallet w, [_Server? on]) async {
    (on ?? server).dropConnection();
    await w.connectToDaemon();
    await w.refresh();
    await w.loadAllStats();
  }

  /// [w], or a new one, as a start of the app opens it: its files, its cache, a
  /// connection.
  Future<BitcoinWallet> open({BitcoinWallet? wallet, _Server? on, String host = 'one'}) async {
    final w = wallet ?? BitcoinWallet(client: on ?? server);
    if (opened.add(w)) addTearDown(w.dispose);
    w.setCachePassword(_password);
    await w.loadCache();
    w.setConnection(address: '$host.example.com:50002', proxyPort: '', useTor: false);
    await w.loadPersistedSnapshot();
    if (await w.hasExistingWallet()) {
      await w.openExisting(password: _password);
    } else {
      await w.restoreFromSeed(
        seed: const Bip39Seed(_mnemonic),
        from: RestorePoint.date(DateTime.utc(2026, 3, 14)),
        password: _password,
      );
    }
    await sync(w, on);
    return w;
  }

  Future<BitcoinPendingTx> build(
    BitcoinWallet w, {
    int sats = 500000,
    String to = _theirs,
    bool all = false,
  }) async => await w.createTx(to, BigInt.from(sats), all) as BitcoinPendingTx;

  /// [to] is the address on the sheet, the one [tx] was built for.
  Future<BroadcastOutcome> commit(
    BitcoinWallet w,
    BitcoinPendingTx tx, {
    String to = _theirs,
  }) async {
    try {
      await w.commitTx(tx, to);
      return BroadcastOutcome.accepted;
    } on BroadcastFailure catch (e) {
      return e.outcome;
    }
  }

  Iterable<TxDetails> sentIn(BitcoinWallet w) =>
      w.txHistory.where((t) => t.direction == txDirectionOutgoing);

  Future<Object?> stored(String key) async => (await WalletCacheStore.load('BTC', _password))[key];

  /// That building or sending stops, to say [problem]. Then the user knows.
  Future<void> expectStopped(TxBuildProblem problem, Future<Object?> Function() run) async {
    try {
      await run();
    } on TxBuildFailure catch (e) {
      expect(e.problem, problem);
      return e.shown();
    }
    fail('it did not stop');
  }

  for (final (name, says) in [('refused', _refused), ('never answered', _unanswered)]) {
    test('a payment $name but passed on, paid again and again, is mined once', () async {
      server
        ..fund(_receive0, 1000000)
        ..fund(_receive1, 900000, nonce: 1);
      final w = await open();
      server
        ..says = says
        ..hidesSpends = true;
      final sent = <Set<String>>[];
      for (var i = 0; i < 3; i++) {
        final tx = await build(w);
        expect(await commit(w, tx), says.outcome);
        // The server shows that the coin is spent, and not by what.
        await sync(w);
        for (final earlier in sent) {
          expect(server.coinsOf(tx.rawHex).intersection(earlier), isNotEmpty);
        }
        sent.add(server.coinsOf(tx.rawHex));
      }
      server.mine();
      expect(server.paid, 1);

      // The one that was mined is a send like any other.
      await sync(w);
      final entry = sentIn(w).single;
      expect(entry.status, TxStatus.ok);
      expect(entry.amountBaseUnits, BigInt.from(500000));
      expect(entry.recipients.firstWhere((r) => !r.isChange).address, _theirs);
      expect(await stored('openSends'), isNull);
    });
  }

  for (final (name, to, all) in [
    ('a payment', _theirs, false),
    ('a payment to Taproot', _theirTaproot, false),
    ('a payment of everything', _theirs, true),
  ]) {
    test('$name in the place of an open one offers what nodes ask for', () async {
      server
        ..fund(_receive0, 1000000)
        ..fund(_receive1, 900000, nonce: 1);
      final w = await open();
      server
        ..says = _refused
        ..hidesSpends = true;
      final first = await build(w);
      await commit(w, first);
      await sync(w);
      server.says = null;
      final second = await build(w, to: to, all: all);
      expect(await commit(w, second, to: to), BroadcastOutcome.accepted);
      expect(server.raws, isNot(contains(computeTxid(first.rawHex))));
      expect(server.raws, contains(computeTxid(second.rawHex)));
    });
  }

  test('the size of what is paid to does not make a replacement too cheap', () async {
    for (final rate in [5, 30, 100, 300]) {
      server = _Server()
        ..fund(_receive0, 10000000)
        ..fund(_receive1, 9000000, nonce: 1)
        ..feeHistogramValue = [
          [rate, 6000000],
        ];
      await WalletCacheStore.delete('BTC');
      final w = await open();
      server
        ..says = _refused
        ..hidesSpends = true;
      await commit(w, await build(w));
      await sync(w);
      server.says = null;
      final tx = await build(w, to: _theirTaproot);
      expect(
        await commit(w, tx, to: _theirTaproot),
        BroadcastOutcome.accepted,
        reason: '$rate sat/vB',
      );
    }
  });

  test('a refusal costs the next payment nothing while the server lists the coin', () async {
    server
      ..fund(_receive0, 1000000)
      ..refuses = true
      ..feeHistogramValue = [
        [300, 6000000],
      ];
    final w = await open();
    await commit(w, await build(w));
    server.feeHistogramValue = [];
    final next = await build(w);
    expect(next.feeBaseUnits, BigInt.from(700));
  });

  test('a server that has it says it refused it: it is sent', () async {
    server.fund(_receive0, 1000000);
    final w = await open();
    server.says = _refused;
    final tx = await build(w);
    expect(await commit(w, tx), BroadcastOutcome.accepted);
    expect(sentIn(w).single.status, TxStatus.ok);
    expect(await stored('openSends'), isNull);
  });

  group('a refused payment that went out after all', () {
    late BitcoinWallet w;
    late BitcoinPendingTx tx;

    setUp(() async {
      server
        ..fund(_receive0, 1000000)
        ..fund(_receive1, 900000, nonce: 1);
      w = await open();
      server
        ..says = _refused
        ..hidesSpends = true;
      tx = await build(w);
      expect(await commit(w, tx), BroadcastOutcome.rejected);
      server
        ..says = null
        ..hidesSpends = false;
    });

    void expectShown(BitcoinWallet w) {
      final entry = sentIn(w).single;
      expect(entry.hash, computeTxid(tx.rawHex));
      expect(entry.amountBaseUnits, BigInt.from(500000));
      expect(entry.recipients.firstWhere((r) => !r.isChange).address, _theirs);
    }

    test('stops the next one before a refresh has seen it, until the user knows', () async {
      // A build to show a fee stops too, and does not count as telling them.
      for (final all in [false, true, false]) {
        await expectLater(
          build(w, all: all),
          throwsA(isA<TxBuildFailure>().having((e) => e.problem, 'problem', _wentOut)),
        );
      }
      expectShown(w);

      w = await open(); // it survives a restart
      await expectStopped(_wentOut, () => build(w));
      final next = await build(w, sats: 100000);
      expect(server.coinsOf(next.rawHex).intersection(server.coinsOf(tx.rawHex)), isEmpty);
      expect(await commit(w, next), BroadcastOutcome.accepted);
      expect(await stored('refusedWentOut'), isNull);
    });

    test('stops one that was built in the meantime', () async {
      server.hidesSpends = true;
      final built = await build(w, sats: 400000);
      server
        ..hidesSpends = false
        ..received.clear();
      await expectStopped(_wentOut, () => commit(w, built));
      expect(server.received, isEmpty);
      expectShown(w);
    });

    test('stops the next one after a refresh has shown it', () async {
      await sync(w);
      expectShown(w);
      await expectStopped(_wentOut, () => build(w));
      expect(await commit(w, await build(w, sats: 100000)), BroadcastOutcome.accepted);
    });

    test('does not stop itself', () async {
      server.mine();
      await sync(w);
      expect(await commit(w, tx), BroadcastOutcome.accepted);
      expectShown(w);
      expect(await build(w, sats: 100000), isNotNull);
    });
  });

  group('a coin whose payer replaced their payment before it was mined', () {
    /// The coin's parent is gone, and the send that spends it was refused.
    Future<(BitcoinWallet, BitcoinPendingTx)> refusedForIt({bool withMined = false}) async {
      final parent = ElectrumFixtures.fundingTx(address: _receive0, valueSats: 1000000);
      server.put(parent.rawHex);
      if (withMined) server.fund(_receive1, 900000, nonce: 1);
      final w = await open();
      final tx = await build(w, sats: withMined ? 1500000 : 500000);
      server.raws.remove(parent.txid);
      if (!withMined) server.fund(_receive1, 1000100, nonce: 7);
      expect(await commit(w, tx), BroadcastOutcome.rejected);
      return (w, tx);
    }

    test('stops the next payment once, and then no more', () async {
      final (w, _) = await refusedForIt();
      await expectLater(
        build(w, all: true),
        throwsA(isA<TxBuildFailure>().having((e) => e.problem, 'problem', _coinGone)),
      );
      await sync(w);
      await expectStopped(_coinGone, () => build(w));
      expect(await stored('openSends'), isNull);
      for (var i = 0; i < 2; i++) {
        expect(await commit(w, await build(w, sats: 100000)), BroadcastOutcome.accepted);
        await sync(w);
      }
    });

    test('is let go only with every other coin of the send', () async {
      final (w, tx) = await refusedForIt(withMined: true);
      await sync(w);
      final next = await build(w, sats: 100000);
      expect(server.coinsOf(next.rawHex).intersection(server.coinsOf(tx.rawHex)), isNotEmpty);
      expect(await commit(w, next), BroadcastOutcome.accepted);
    });

    test('is not let go when the server does not say', () async {
      final (w, tx) = await refusedForIt();
      server.failing['blockchain.scripthash.get_history'] = StateError('busy');
      expect((await build(w)).spentOutpoints, contains(tx.spentOutpoints.single));
    });
  });

  test('with no connection a payment is not sent, and nothing is kept', () async {
    server.fund(_receive0, 1000000);
    final w = await open();
    final tx = await build(w);
    server.dropConnection();
    await expectLater(w.commitTx(tx, _theirs), throwsA(isA<RequestNotSentException>()));
    await sync(w);
    expect(sentIn(w), isEmpty);
    expect(await stored('openSends'), isNull);
  });

  test('ordinary payments follow one another, and after a restart', () async {
    server
      ..fund(_receive0, 1000000)
      ..fund(_receive1, 900000, nonce: 1);
    var w = await open();
    for (final sats in [100000, 100000, 50000]) {
      expect(await commit(w, await build(w, sats: sats)), BroadcastOutcome.accepted);
      if (sats == 100000) w = await open();
    }
    server.mine();
    expect(server.paid, 3);
  });

  test('whatever the coins, every build excludes every open send at the fee it signs', () async {
    final random = Random(7);
    var builds = 0;
    for (var round = 0; round < 12; round++) {
      server = _Server();
      await WalletCacheStore.delete('BTC');
      final values = <String, int>{};
      for (var i = 0, n = 1 + random.nextInt(5); i < n; i++) {
        final value = [600, 2000, 30000, 400000, 5000000][random.nextInt(5)] + random.nextInt(500);
        final funding = ElectrumFixtures.fundingTx(
          address: random.nextBool() ? _receive0 : _receive1,
          valueSats: value,
          nonce: round * 10 + i,
        );
        server.put(funding.rawHex, height: random.nextBool() ? 0 : 799990);
        values['${funding.txid}:0'] = value;
      }
      server
        ..refuses = true
        ..feeHistogramValue = [
          [1 + random.nextInt(60), 6000000],
        ];
      final w = await open();
      final earlier = <BitcoinPendingTx>[];
      for (var k = 0; k < 6; k++) {
        final to = random.nextBool() ? _theirs : _theirTaproot;
        final BitcoinPendingTx tx;
        try {
          tx = await build(
            w,
            sats: 600 + random.nextInt(random.nextBool() ? 5000 : 2000000),
            to: to,
            all: random.nextInt(4) == 0,
          );
        } catch (e) {
          expect('$e', contains('nsufficient'));
          continue;
        }
        builds++;
        final parsed = parseBtcTx(tx.rawHex);
        final coins = server.coinsOf(tx.rawHex);
        expect(coins, hasLength(parsed.inputs.length), reason: 'no coin twice');
        final fee =
            coins.fold<int>(0, (sum, c) => sum + values[c]!) -
            parsed.outputs.fold<int>(0, (sum, o) => sum + o.valueSats);
        expect(BigInt.from(fee), tx.feeBaseUnits);
        expect(BigInt.from(parsed.outputs.first.valueSats), tx.amountBaseUnits);
        if (parsed.outputs.length == 2) expect(parsed.outputs[1].valueSats, greaterThan(546));
        for (final e in earlier) {
          expect(coins.intersection(server.coinsOf(e.rawHex)), isNotEmpty);
        }
        expect(await commit(w, tx, to: to), BroadcastOutcome.rejected);
        earlier.add(tx);
        if (random.nextInt(3) == 0) {
          server.handlers['blockchain.scripthash.listunspent'] = (_) => <Object>[];
          await sync(w);
        }
      }
    }
    expect(builds, greaterThan(30));
  });

  test('refused for its fee, sent again with a higher one: one entry, and on it goes', () async {
    server
      ..fund(_receive0, 1000000)
      ..fund(_receive1, 900000, nonce: 1)
      ..refuses = true;
    final w = await open();
    final first = await build(w);
    expect(first.feeBaseUnits, BigInt.from(700));
    expect(await commit(w, first), BroadcastOutcome.rejected);
    await sync(w);
    expect(sentIn(w), isEmpty);
    expect(w.unlockedBalanceBaseUnits, BigInt.from(1900000), reason: 'its coins are free');

    server
      ..refuses = false
      ..feeHistogramValue = [
        [20, 6000000],
      ];
    final again = await build(w);
    expect(again.feeBaseUnits, BigInt.from(140 * 20), reason: 'the rate asked for, no more');
    expect(await commit(w, again), BroadcastOutcome.accepted);
    expect(sentIn(w).single.hash, computeTxid(again.rawHex));

    // The next payment is free of the refused one, before a block and after.
    server.feeHistogramValue = [];
    await sync(w);
    final next = await build(w, sats: 100000);
    expect(next.feeBaseUnits, BigInt.from(700));
    server.mine();
    await sync(w);
    expect(await stored('openSends'), isNull);
    expect(sentIn(w), hasLength(1));
  });

  group('a coin that was spent elsewhere', () {
    /// Another device of the same wallet, which spends the first coin.
    Future<String> spentElsewhere() async {
      final other = _Server()..fund(_receive0, 1000000);
      final w = BitcoinWallet(client: other);
      addTearDown(w.dispose);
      await w.restoreFromSeed(
        seed: const Bip39Seed(_mnemonic),
        from: RestorePoint.date(DateTime.utc(2026, 3, 14)),
        password: _password,
      );
      w.setConnection(address: 'other.example.com:50002', proxyPort: '', useTor: false);
      await w.connectToDaemon();
      await w.refresh();
      return (await build(w, sats: 200000)).rawHex;
    }

    test('settles a send refused for that, once it is seen', () async {
      server.fund(_receive0, 1000000);
      final w = await open();
      final tx = await build(w);
      final elsewhere = await spentElsewhere();
      server
        ..put(elsewhere)
        ..fund(_receive1, 900000, nonce: 1)
        ..refuses = true;
      expect(await commit(w, tx), BroadcastOutcome.rejected);

      server.refuses = false;
      await sync(w);
      final next = await build(w, sats: 100000);
      expect(
        server.coinsOf(next.rawHex).intersection(server.coinsOf(tx.rawHex)),
        isEmpty,
        reason: 'it must not take the place of the payment from the other device',
      );
      expect(await stored('openSends'), isNotNull, reason: 'until that one is mined');
      server.mine();
      await sync(w);
      expect(await stored('openSends'), isNull);
      expect(await commit(w, await build(w, sats: 100000)), BroadcastOutcome.accepted);
    });

    test('is not settled by a transaction that only names the coin', () async {
      server
        ..fund(_receive0, 1000000)
        ..fund(_receive1, 900000, nonce: 1);
      final w = await open();
      server.refuses = true;
      final tx = await build(w);
      await commit(w, tx);
      // The same coin, another output, and the signature of the refused one.
      final forged = tx.rawHex.replaceFirst(_le64(500000), _le64(500001));
      expect(forged, isNot(tx.rawHex));
      server
        ..refuses = false
        ..put(forged, height: 799999);
      await sync(w);
      expect(await stored('openSends'), isNotNull);
      final next = await build(w);
      expect(server.coinsOf(next.rawHex).intersection(server.coinsOf(tx.rawHex)), isNotEmpty);
    });
  });

  test('the wallet’s own copy of the coin is enough, after a restart too', () async {
    final parent = server.fund(_receive0, 1000000);
    server.fund(_receive1, 900000, nonce: 1);
    var w = await open();
    server.refuses = true;
    final tx = await build(w);
    await commit(w, tx);

    // The server now lists neither the coin nor what paid it.
    server
      ..raws.remove(parent)
      ..heights.remove(parent);
    w = await open();
    expect(sentIn(w), isEmpty);
    final next = await build(w);
    expect(next.spentOutpoints, contains((txHash: parent, vout: 0)));
    final all = await build(w, all: true);
    expect(all.spentOutpoints, hasLength(2));
  });

  test('a send never answered is in the history for what it is', () async {
    server.fund(_receive0, 1000000);
    var w = await open();
    server
      ..says = _unanswered
      ..hidesSpends = true;
    final tx = await build(w);
    expect(await commit(w, tx), BroadcastOutcome.unknown);
    void check(TxStatus status) {
      final entry = sentIn(w).single;
      expect(entry.hash, computeTxid(tx.rawHex));
      expect(entry.amountBaseUnits, BigInt.from(500000));
      expect(entry.feeBaseUnits, tx.feeBaseUnits);
      expect(entry.recipients.where((r) => !r.isChange).single.address, _theirs);
      expect(entry.status, status);
    }

    check(TxStatus.unknown);
    w = await open();
    check(TxStatus.unknown);
    server.hidesSpends = false;
    await sync(w);
    check(TxStatus.ok);
    expect(await stored('openSends'), isNull);
  });

  test('a send that dies with the app is unresolved at the next start', () async {
    server.fund(_receive0, 1000000);
    final w = await open();
    final tx = await build(w);
    server
      ..hold = Completer()
      ..refuses = true;
    unawaited(commit(w, tx));
    while (server.received.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    final next = await open(on: _Server()..fund(_receive0, 1000000));
    expect(sentIn(next).single.status, TxStatus.unknown);
    expect((await build(next)).spentOutpoints, tx.spentOutpoints);
    server.hold!.complete();
  });

  test('refused on a second try, a send that was never answered stays in the history', () async {
    server
      ..fund(_receive0, 1000000)
      ..refuses = true
      ..says = _unanswered;
    final w = await open();
    final tx = await build(w);
    expect(await commit(w, tx), BroadcastOutcome.unknown);
    server.says = null;
    expect(await commit(w, tx), BroadcastOutcome.rejected);
    await sync(w);
    expect(sentIn(w).single.status, TxStatus.unknown);
  });

  group('on another server', () {
    late BitcoinPendingTx tx;

    /// The first server lists a coin; the send that spends it is refused.
    Future<void> refusedOnTheFirst() async {
      server
        ..fund(_receive0, 1000000)
        ..refuses = true;
      final w = await open();
      tx = await build(w);
      await commit(w, tx);
    }

    Future<bool> bound(BitcoinWallet w, _Server on) async =>
        on.coinsOf((await build(w)).rawHex).intersection(on.coinsOf(tx.rawHex)).isNotEmpty;

    test('that has never heard of its coin, the refused send binds no longer', () async {
      await refusedOnTheFirst();
      final honest = _Server()..fund(_receive1, 900000, nonce: 1);
      final w = await open(on: honest, host: 'two');
      expect(await bound(w, honest), isTrue, reason: 'it has no block from after the send yet');
      honest.tipAt(DateTime.now().add(const Duration(minutes: 1)));
      await sync(w, honest);
      expect(await bound(w, honest), isFalse);
      expect(await stored('openSends'), isNull);
      expect(await commit(w, await build(w)), BroadcastOutcome.accepted);
    });

    test('that knows its coin, it still does', () async {
      await refusedOnTheFirst();
      final honest = _Server()
        ..fund(_receive0, 1000000)
        ..fund(_receive1, 900000, nonce: 1)
        ..tipAt(DateTime.now().add(const Duration(minutes: 1)));
      final w = await open(on: honest, host: 'two');
      expect(await bound(w, honest), isTrue);
      expect(await commit(w, await build(w)), BroadcastOutcome.accepted);
    });

    test('that does not say, it still does', () async {
      await refusedOnTheFirst();
      final other = _Server()
        ..fund(_receive1, 900000, nonce: 1)
        ..failing['blockchain.scripthash.get_history'] = StateError('busy')
        ..tipAt(DateTime.now().add(const Duration(minutes: 1)));
      final w = await open(on: other, host: 'two');
      expect(await stored('openSends'), isNotNull);
      expect(await bound(w, other), isTrue);
      other.failing.clear();
      await sync(w, other);
      expect(await bound(w, other), isFalse, reason: 'now it has said');
    });
  });

  test('after the two weeks that nodes keep a transaction, it binds no longer', () async {
    server
      ..fund(_receive0, 1000000)
      ..refuses = true;
    final w = await open();
    final tx = await build(w);
    await commit(w, tx);
    final cache = await WalletCacheStore.load('BTC', _password);
    for (final (days, kept) in [(13, true), (15, false)]) {
      final sends = jsonDecode(cache['openSends'] as String) as List<dynamic>;
      (sends.single as Map<String, dynamic>)['sent_at'] =
          DateTime.now().subtract(Duration(days: days)).millisecondsSinceEpoch ~/ 1000;
      await WalletCacheStore.save('BTC', {...cache, 'openSends': jsonEncode(sends)}, _password);
      await open();
      expect(await stored('openSends') != null, kept, reason: '$days days');
    }
  });

  test('a transaction built before an open send, and not excluding it, is not sent', () async {
    server
      ..fund(_receive0, 1000000)
      ..fund(_receive1, 900000, nonce: 1);
    final w = await open();
    // The larger coin, and then the coin that fits exactly.
    final early = await build(w);
    final tx = await build(w, sats: 900000 - 545);
    expect(server.coinsOf(tx.rawHex).intersection(server.coinsOf(early.rawHex)), isEmpty);
    server.refuses = true;
    await commit(w, tx);
    server
      ..refuses = false
      ..received.clear();
    await expectLater(w.commitTx(early, _theirs), throwsA(isA<TxBuildFailure>()));
    expect(server.received, isEmpty);
    final again = await build(w);
    expect(server.coinsOf(again.rawHex), containsAll(server.coinsOf(tx.rawHex)));
    expect(await commit(w, again), BroadcastOutcome.accepted);
  });

  test('a refused send is not among the transactions an earlier version reads', () async {
    server
      ..fund(_receive0, 1000000)
      ..refuses = true;
    final w = await open();
    final tx = await build(w);
    await commit(w, tx);
    await sync(w);
    expect('${await stored('cachedTxBlobs')}', isNot(contains(computeTxid(tx.rawHex))));
    expect('${await stored('openSends')}', contains(tx.rawHex));
  });

  test('a damaged file made again does not lose it, and another wallet does not get it', () async {
    server
      ..fund(_receive0, 1000000)
      ..refuses = true;
    final w = await open();
    final tx = await build(w);
    await commit(w, tx);
    await w.rebuildFromSeed(
      seed: const Bip39Seed(_mnemonic),
      from: RestorePoint.date(DateTime.utc(2026, 3, 14)),
      password: _password,
    );
    await sync(w);
    expect((await build(w)).spentOutpoints, tx.spentOutpoints);

    final other = BitcoinWallet(client: _Server()..fund(_receive0, 1000000));
    addTearDown(other.dispose);
    other.setCachePassword(_password);
    await other.loadCache();
    await other.loadPersistedSnapshot();
    await other.rebuildFromSeed(
      seed: const Bip39Seed('test test test test test test test test test test test junk'),
      from: RestorePoint.date(DateTime.utc(2026, 3, 14)),
      password: _password,
    );
    other.setConnection(address: 'one.example.com:50002', proxyPort: '', useTor: false);
    await other.connectToDaemon();
    await expectLater(build(other), throwsA(isA<Exception>()), reason: 'it has no coins');
  });

  group('locking', () {
    test('a close drops the phrase, the keys, the password and what they opened', () async {
      server.fund(_receive0, 1000000);
      final w = await open();
      final manager = WalletManager(coins: () => [w])..setWalletPassword(_password);
      await commit(w, await build(w));
      server.calls.clear();

      await manager.fullyLock();
      expect(w.isLoaded, isFalse);
      expect(server.calls, contains('close'));
      expect(server.isConnected, isFalse);
      expect(await w.store(), isFalse, reason: 'nothing left to seal the file with');
      expect(w.getPrimaryAddress(), isEmpty);
      expect(w.getReceiveAddress(), isNull);
      expect(w.readTxHistory(), isEmpty);
      await expectLater(build(w), throwsA(anything));

      // And the password opens it again, history and all.
      manager.setWalletPassword(_password);
      await open(wallet: w);
      expect(w.getPrimaryAddress(), _receive0);
      expect(sentIn(w), hasLength(1));
      expect(await build(w, sats: 1000), isA<BitcoinPendingTx>());
    });

    for (final (name, lock) in <(String, Future<void> Function(CryptoWallet))>[
      ('a lock of the spend wallet', (w) => w.enterViewOnly()),
      ('a close', (w) => w.close()),
      (
        'a lock and an unlock',
        (w) async {
          await w.enterViewOnly();
          await w.leaveViewOnly(_password);
        },
      ),
    ]) {
      test('$name stops a send that is being built', () async {
        final slow = _SlowParents()..fund(_receive0, 1000000);
        final w = await open(on: slow);
        slow.parents = Completer();
        final building = build(w);
        final ended = expectLater(building, throwsA(isA<Exception>()));
        while (!slow.asked) {
          await Future<void>.delayed(Duration.zero);
        }
        await lock(w);
        slow.parents!.complete();
        await ended;
      });
    }

    test('a payment confirmed before a lock does not go out after it unrecorded', () async {
      for (final lock in <Future<void> Function(CryptoWallet)>[
        (w) => w.enterViewOnly(),
        (w) => w.close(),
      ]) {
        server.fund(_receive0, 1000000, nonce: server.raws.length);
        final w = await open();
        final tx = await build(w);
        await lock(w);
        await expectLater(w.commitTx(tx, _theirs), throwsA(isA<Exception>()));
        expect(server.received, isEmpty);

        final next = await open();
        expect(sentIn(next), isEmpty);
        expect(await build(next), isA<BitcoinPendingTx>());
      }
    });

    test('nor does it turn up in the history later', () async {
      server.fund(_receive0, 1000000);
      var w = await open();
      final tx = await build(w);
      await w.enterViewOnly();
      await expectLater(w.commitTx(tx, _theirs), throwsA(isNot(isA<BroadcastFailure>())));
      expect(server.received, isEmpty);

      expect(await w.leaveViewOnly(_password), isTrue);
      await sync(w);
      await w.persistCache();
      await w.close();
      w = await open();
      expect(sentIn(w), isEmpty);
    });

    test('a refusal that a close kept from being checked is no refusal', () async {
      server.fund(_receive0, 1000000);
      final w = await open();
      final tx = await build(w);
      // It passes the payment on, and answers with an error of its own.
      server
        ..says = const BroadcastFailure(BroadcastOutcome.rejected, detail: 'internal error')
        ..hold = Completer();
      final sending = commit(w, tx);
      while (server.received.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await w.close();
      server.hold!.complete();
      expect(await sending, BroadcastOutcome.unknown);
    });

    test('a save that fails does not keep the keys in memory', () async {
      for (final lock in <Future<void> Function(CryptoWallet)>[
        (w) => w.close(),
        (w) => w.enterViewOnly(),
      ]) {
        server.fund(_receive0, 1000000, nonce: server.raws.length);
        final w = await open();
        server.fund(_receive0, 5555, nonce: server.raws.length);
        server.dropConnection();
        await w.connectToDaemon();
        await w.refresh();
        await w.loadTxHistory();
        await w.persistWalletSnapshot();
        final away = tmp.renameSync('${tmp.path}_away');
        await lock(w);
        away.renameSync(tmp.path);
        expect(await w.store(), isFalse);
        await expectLater(build(w), throwsA(anything));
      }
    });

    test('a push being read as the wallet closes puts nothing back', () async {
      server.fund(_receive0, 1000000);
      final w = await open();
      server
        ..fund(_receive0, 7777, nonce: 5)
        ..pushScripthashStatus(_sh(_receive0), 'new');
      await Future<void>.delayed(const Duration(milliseconds: 251));
      await w.close();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(w.txHistory, isEmpty);
      expect(w.readTxHistory(), isEmpty);
      expect(await w.store(), isFalse);
      await open(wallet: w);
      expect(w.unlockedBalanceBaseUnits, BigInt.from(1007777));
    });

    test('a broadcast answered after a close puts nothing back', () async {
      server.fund(_receive0, 1000000);
      final w = await open();
      final tx = await build(w);
      server
        ..hold = Completer()
        ..hidesSpends = true;
      final sending = commit(w, tx);
      while (server.received.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await w.close();
      server.hold!.complete();
      expect(await sending, BroadcastOutcome.accepted);
      expect(w.readTxHistory(), isEmpty);
      expect(sentIn(await open()).single.status, TxStatus.unknown);
      server.hidesSpends = false;
      expect(sentIn(await open()).single.status, TxStatus.ok);
    });
  });

  test('only a signature by the coin’s own key makes a spend the wallet’s own', () async {
    server.fund(_receive0, 1000000);
    final w = await open();
    final tx = await build(w);
    final coin = tx.coins.single;
    const network = BitcoinNetwork.mainnet;
    expect(isSignedSpendOf(tx.rawHex, coin, network), isTrue);
    final json = coin.toJson();
    for (final change in <Map<String, dynamic>>[
      {'value': 999999},
      {'address': _receive1},
      {'vout': 1},
    ]) {
      final other = SpentCoin.fromJson({...json, ...change});
      expect(isSignedSpendOf(tx.rawHex, other, network), isFalse, reason: '$change');
    }
    for (final raw in ['', 'zz', tx.rawHex.substring(0, 200), server.raws.values.first]) {
      expect(isSignedSpendOf(raw, coin, network), isFalse);
    }
  });
}

/// A server that keeps a request for a coin's parent waiting.
class _SlowParents extends _Server {
  Completer<void>? parents;
  bool asked = false;

  @override
  Future<List<BatchRpcResult>> callBatchTolerant(
    List<BatchRpc> requests, {
    Duration? timeout,
  }) async {
    if (parents != null && requests.any((r) => r.method == 'blockchain.transaction.get')) {
      asked = true;
      await parents!.future;
    }
    return super.callBatchTolerant(requests, timeout: timeout);
  }
}

const _wentOut = TxBuildProblem.refusedPaymentWentOut;
const _coinGone = TxBuildProblem.refusedPaymentCoinGone;

/// [value] as an output of a transaction has it.
String _le64(int value) =>
    [for (var i = 0; i < 8; i++) ((value >> (8 * i)) & 0xff).toRadixString(16).padLeft(2, '0')]
        .join();
