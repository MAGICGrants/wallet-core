import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_ethereum/wallet_ethereum.dart';
import 'package:wallet_infra/testing.dart';
import 'package:wallet_infra/wallet_infra.dart';
import 'package:web3dart/crypto.dart';

/// Sends whose end is not known: refused by the server, or never answered. Each
/// is kept, and the next payment takes its nonce, so that only one of the two
/// can ever be mined.
const _mnemonic = 'test test test test test test test test test test test junk';
const _password = 'wallet-password';
const _theirs = '0x70997970c51812dc3a010c7d01b50e0d17dc79c8';
final _oneEth = BigInt.parse('1000000000000000000');
final _gwei = BigInt.from(1000000000);

typedef _Sent = ({String hash, int nonce, BigInt tip, BigInt maxFee, String to});

/// A node with a pool and blocks, by the rules real ones keep: one transaction
/// per nonce, and another in its place only for 10% more. What it says of a
/// broadcast is [says], whatever it did with it.
class _Chain extends FakeEthereumRpc {
  final Map<int, _Sent> pool = {};
  final List<_Sent> mined = [];
  final List<_Sent> received = [];

  /// Thrown for a broadcast it nevertheless took. Null: the honest answer.
  Object? says;

  /// Does not say that it has a transaction before it is mined.
  bool hides = false;

  /// It answers with an error when asked for a transaction.
  bool lookupFails = false;

  /// Refuses broadcasts, and really does.
  Object? refuses;

  /// Broadcasts wait for this before they are answered.
  Completer<void>? hold;

  _Chain() {
    balanceValue = _oneEth * BigInt.from(10);
    ethCallValue = '0x${(_oneEth * BigInt.from(10)).toRadixString(16)}';
  }

  void _count() {
    minedNonceValue = mined.length;
    nonceValue = mined.length;
    while (pool.containsKey(nonceValue)) {
      nonceValue++;
    }
  }

  @override
  Future<String> sendRawTransaction(String rawHex) async {
    final tx = _read(rawHex);
    received.add(tx);
    final refusal = refuses ?? _add(tx);
    _count();
    await hold?.future;
    final answer = says ?? refusal;
    if (answer != null) throw answer;
    return tx.hash;
  }

  @override
  Future<bool> hasTransaction(String hash) async {
    if (lookupFails) throw EthereumRpcException('not available', fromNode: true);
    return hides ? receipts.containsKey(hash) : super.hasTransaction(hash);
  }

  Object? _add(_Sent tx) {
    EthereumRpcException no(String why) => EthereumRpcException(why, fromNode: true);
    if (pool[tx.nonce]?.hash == tx.hash) return no('already known');
    if (tx.nonce < mined.length) return no('nonce too low');
    final there = pool[tx.nonce];
    bool below(BigInt offer, BigInt old) => offer * BigInt.from(100) < old * BigInt.from(110);
    if (there != null && (below(tx.maxFee, there.maxFee) || below(tx.tip, there.tip))) {
      return no('replacement transaction underpriced');
    }
    pool[tx.nonce] = tx;
    known.add(tx.hash);
    return null;
  }

  void mine() {
    blockNumberValue++;
    while (pool.containsKey(mined.length)) {
      final tx = pool.remove(mined.length)!;
      mined.add(tx);
      receipts[tx.hash] = EthReceipt(
        blockNumber: blockNumberValue,
        gasUsed: BigInt.from(21000),
        effectiveGasPrice: tx.maxFee,
        status: 1,
      );
    }
    _count();
  }

  /// What it says of the account's count, where that is not [_count]'s.
  int? saysCounted;
  int? saysMined;

  @override
  Future<int> getTransactionCount(String address, {bool pending = true}) async =>
      (pending ? saysCounted : saysMined) ??
      await super.getTransactionCount(address, pending: pending);

  /// Something else of the account's, from another device.
  void mineOther() {
    pool.remove(mined.length);
    mined.add((
      hash: '0x${'ee' * 32}',
      nonce: mined.length,
      tip: BigInt.one,
      maxFee: BigInt.one,
      to: '',
    ));
    blockNumberValue++;
    _count();
  }

  static _Sent _read(String rawHex) {
    final b = hexToBytes(rawHex);
    var p = 1;
    if (b[p++] >= 0xf8) p += b[1] - 0xf7;
    final fields = <Uint8List>[];
    while (fields.length < 6) {
      final f = b[p++];
      fields.add(f < 0x80 ? Uint8List.fromList([f]) : b.sublist(p, p += f - 0x80));
    }
    BigInt n(int i) => fields[i].fold(BigInt.zero, (a, x) => (a << 8) | BigInt.from(x));
    return (
      hash: '0x${bytesToHex(keccak256(b))}',
      nonce: n(1).toInt(),
      tip: n(2),
      maxFee: n(3),
      to: '0x${bytesToHex(fields[5])}',
    );
  }
}

/// A keystore that fails, or takes its time, for the list of sends.
class _BusyStore extends MemorySecretStore {
  int failReads = 0;
  Duration writeTakes = Duration.zero;

  @override
  Future<String?> read(String key) async {
    if (key.contains('ownSends') && failReads > 0) {
      failReads--;
      throw StateError('keystore busy');
    }
    return super.read(key);
  }

  @override
  Future<void> write(String key, String value) async {
    if (key.contains('ownSends')) await Future<void>.delayed(writeTakes);
    return super.write(key, value);
  }
}

void main() {
  late Directory tmp;
  late _Chain chain;
  final opened = <CryptoWallet>{};

  setUpAll(() => WalletFileCrypto.kdf = const FastTestPbkdf2());
  tearDownAll(() => WalletFileCrypto.kdf = null);

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('open_sends');
    SharedPreferencesService.store = MemoryPreferenceStore();
    WalletSecrets.store = MemorySecretStore();
    WalletAppConfig.install(WalletAppConfig.spice, directories: FixedDirectories(tmp));
    WalletLog.sink = MemoryLogSink();
    chain = _Chain();
  });

  tearDown(() {
    WalletAppConfig.resetForTesting();
    SharedPreferencesService.resetForTesting();
    WalletSecrets.resetForTesting();
    WalletLog.resetForTesting();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  /// [w] as a start of the app opens it: its files, its cache, a connection.
  Future<T> open<T extends EthereumChainWallet>(
    T w, {
    String server = 'https://rpc.example.com',
    bool connect = true,
  }) async {
    if (opened.add(w)) addTearDown(w.dispose);
    w.setCachePassword(_password);
    await w.loadCache();
    w.setConnection(address: server, proxyPort: '', useTor: false);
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
    if (connect) {
      await w.connectToDaemon();
      await w.refresh();
      await w.loadAllStats();
    }
    return w;
  }

  Future<EthereumWallet> openEther({_Chain? on, String server = 'https://rpc.example.com'}) => open(
    EthereumWallet(rpc: on ?? chain, explorer: FakeEthereumExplorer()),
    server: server,
  );
  Future<DaiWallet> openDai() => open(DaiWallet(rpc: chain, explorer: FakeEthereumExplorer()));

  Future<void> sync(EthereumChainWallet w) async {
    await w.refresh();
    await w.loadAllStats();
  }

  Future<EthereumPendingTx> build(EthereumChainWallet w, {int priority = 0, BigInt? wei}) async =>
      await w.createTx(_theirs, wei ?? _oneEth, false, priority: priority) as EthereumPendingTx;

  Future<BroadcastOutcome> commit(EthereumChainWallet w, PendingTransaction tx) async {
    try {
      await w.commitTx(tx, _theirs);
      return BroadcastOutcome.accepted;
    } on BroadcastFailure catch (e) {
      return e.outcome;
    }
  }

  final refusal = EthereumRpcException('transaction rejected', fromNode: true);

  /// That building or sending stops, to say what became of a refused payment.
  /// Then the user knows.
  Future<void> expectStopped(
    Future<Object?> Function() run, {
    TxBuildProblem problem = _wentOut,
  }) async {
    try {
      await run();
    } on TxBuildFailure catch (e) {
      expect(e.problem, problem);
      return e.shown();
    }
    fail('it did not stop');
  }

  for (final (name, says, outcome) in [
    ('refused', refusal, BroadcastOutcome.rejected),
    ('never answered', const SocketException('reply lost'), BroadcastOutcome.unknown),
  ]) {
    test('a payment $name but passed on, paid again and again, is mined once', () async {
      final w = await openEther();
      chain
        ..says = says
        ..hides = true;
      final sent = <EthereumPendingTx>[];
      for (var i = 0; i < 3; i++) {
        final tx = await build(w);
        expect(await commit(w, tx), outcome);
        sent.add(tx);
        await sync(w);
      }
      expect({for (final tx in sent) tx.nonce}, {0});
      for (var i = 0; i < 3; i++) {
        chain.mine();
      }
      expect(chain.mined, hasLength(1));

      // And the one that was mined is a send like any other, under its own fee.
      await sync(w);
      final entry = w.txHistory.where((t) => t.height > 0).single;
      expect(entry.hash, sent.last.txHash);
      expect(entry.status, TxStatus.ok);
      expect(entry.recipients.single.address, _theirs);
      expect(entry.amountBaseUnits, _oneEth);
    });
  }

  test('a replacement offers the 10% more that nodes ask for, tip and maximum', () async {
    final w = await openEther();
    chain
      ..says = refusal
      ..hides = true;
    final first = await build(w);
    await commit(w, first);
    chain.says = null;

    final second = await build(w);
    expect(second.nonce, first.nonce);
    expect(second.tipPerGas, BigInt.from(2200000000)); // 2 gwei and 10%
    expect(second.maxFeePerGas, BigInt.from(46200000000)); // 42 gwei and 10%
    expect(second.feeBaseUnits, BigInt.from(21000) * second.maxFeePerGas, reason: 'as shown');
    // The node has the first one: it takes the second in its place.
    expect(await commit(w, second), BroadcastOutcome.accepted);
    expect(chain.pool[0]!.hash, second.txHash);
  });

  test('refused for its fee, sent again with a higher one: one entry, and on it goes', () async {
    final w = await openEther();
    chain.refuses = EthereumRpcException('transaction underpriced', fromNode: true);
    expect(await commit(w, await build(w, priority: 1)), BroadcastOutcome.rejected);
    expect(w.txHistory, isEmpty);
    expect(w.unlockedBalanceBaseUnits, _oneEth * BigInt.from(10));

    chain.refuses = null;
    final again = await build(w, priority: 3);
    expect(again.nonce, 0);
    expect(again.tipPerGas, _gwei * BigInt.from(3), reason: 'above the 10% already');
    expect(await commit(w, again), BroadcastOutcome.accepted);
    expect(w.txHistory.single.hash, again.txHash);

    // The nonce is taken: the next payment goes behind it, at the usual fee.
    final next = await build(w);
    expect(next.nonce, 1);
    expect(next.tipPerGas, _gwei * BigInt.two);

    chain.mine();
    for (var i = 0; i <= w.requiredConfirmations; i++) {
      await sync(w);
      expect(w.txHistory.single.hash, again.txHash, reason: 'the refused one never shows');
      chain.mine();
    }
  });

  test('Ether and Dai share the account: each excludes the other’s open send', () async {
    final ether = await openEther();
    final dai = await openDai();
    chain
      ..says = refusal
      ..hides = true;
    final first = await build(ether);
    await commit(ether, first);
    await sync(dai);
    final second = await build(dai);
    expect(second.nonce, first.nonce);
    expect(second.maxFeePerGas, greaterThan(first.maxFeePerGas));
    await commit(dai, second);

    final third = await build(ether);
    expect(third.nonce, first.nonce);
    expect(third.maxFeePerGas, _tenPercentOver(second.maxFeePerGas));
  });

  test('it holds after a restart, for the other wallet of the account too', () async {
    final before = await openEther();
    chain
      ..says = refusal
      ..hides = true;
    final first = await build(before);
    await commit(before, first);

    final ether = await openEther();
    expect(ether.txHistory, isEmpty);
    expect((await build(ether)).nonce, first.nonce);
    expect((await build(await openDai())).nonce, first.nonce);

    // Found in a block, it is there with its recipient and amount.
    chain.mine();
    await sync(ether);
    expect(ether.txHistory.single.recipients.single.address, _theirs);
    expect(ether.txHistory.single.amountBaseUnits, _oneEth);
    await expectStopped(() => build(ether));
    expect((await build(ether)).nonce, 1);
  });

  test('a node that has it says it refused it: it is sent', () async {
    final w = await openEther();
    chain.says = EthereumRpcException('request timed out', fromNode: true);
    final tx = await build(w);
    expect(await commit(w, tx), BroadcastOutcome.accepted);
    expect(w.txHistory.single.status, TxStatus.ok);

    // The same when it was mined before the same bytes go out again.
    chain.hides = true;
    final second = await build(w);
    expect(await commit(w, second), BroadcastOutcome.rejected);
    chain
      ..says = null
      ..mine();
    expect(await commit(w, second), BroadcastOutcome.accepted);
    expect(w.txHistory, hasLength(2));
  });

  group('a refused payment that went out after all', () {
    late EthereumWallet w;
    late EthereumPendingTx tx;

    setUp(() async {
      w = await openEther();
      chain
        ..says = refusal
        ..hides = true;
      tx = await build(w);
      expect(await commit(w, tx), BroadcastOutcome.rejected);
      expect(w.txHistory, isEmpty);
      chain.says = null;
    });

    void expectShown(EthereumWallet w) {
      expect(w.txHistory.single.hash, tx.txHash);
      expect(w.txHistory.single.recipients.single.address, _theirs);
      expect(w.txHistory.single.amountBaseUnits, _oneEth);
    }

    test('stops the next one before a refresh has seen it, until the user knows', () async {
      chain.mine();
      // A build to show a fee stops too, and does not count as telling them.
      for (final all in [false, true, false]) {
        await expectLater(
          w.createTx(_theirs, all ? BigInt.zero : _oneEth, all),
          throwsA(isA<TxBuildFailure>().having((e) => e.problem, 'problem', _wentOut)),
        );
      }
      expectShown(w);
      expect(w.txHistory.single.height, greaterThan(0));

      w = await openEther(); // it survives a restart
      await expectStopped(() => build(w));
      final next = await build(w);
      expect(next.nonce, 1);
      expect(await commit(w, next), BroadcastOutcome.accepted);
      chain.mine();
      expect(chain.mined, hasLength(2));
    });

    test('stops one that was built in the meantime', () async {
      final built = await build(w);
      chain
        ..mine()
        ..received.clear();
      await expectStopped(() => commit(w, built));
      expect(chain.received, isEmpty);
      expectShown(w);
      expect((await build(w)).nonce, 1);
    });

    test('stops the next one after a refresh has shown it, and one in Dai as well', () async {
      chain.hides = false;
      await sync(w);
      expectShown(w);
      await expectStopped(() async => build(await openDai()));
      expect((await build(w)).nonce, 1, reason: 'once is enough');
    });

    test('or may have, by the node’s count: the next one stops, and it is shown', () async {
      chain
        ..saysCounted = 1
        ..saysMined = 1;
      await expectStopped(() => build(w), problem: _uncertain);
      expectShown(w);
      expect(w.txHistory.single.status, TxStatus.unknown);
      expect((await build(w)).nonce, 1);
    });

    test('nor does a node that does not answer about it let the next one go unsaid', () async {
      chain
        ..lookupFails = true
        ..mine();
      await expectStopped(() => build(w));
      expectShown(w);
      expect((await build(w)).nonce, 1);
    });

    test('does not stop itself', () async {
      chain.mine();
      await sync(w);
      expect(await commit(w, tx), BroadcastOutcome.accepted);
      expectShown(w);
    });
  });

  test('a send that dies with the app is unresolved at the next start', () async {
    final w = await openEther();
    final tx = await build(w);
    chain.hold = Completer();
    unawaited(commit(w, tx));
    while (chain.received.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await w.loadTxHistory();
    expect(w.txHistory, isEmpty, reason: 'not while its answer is awaited');

    chain.known.clear();
    final next = await openEther();
    expect(next.txHistory.single.hash, tx.txHash);
    expect(next.txHistory.single.status, TxStatus.unknown);
    expect((await build(next)).nonce, tx.nonce);
    chain.hold!.complete();
  });

  test('refused on a second try, a send that was never answered stays in the history', () async {
    final w = await openEther();
    chain
      ..says = const SocketException('reply lost')
      ..refuses = refusal; // so that the node does not have it
    final tx = await build(w);
    expect(await commit(w, tx), BroadcastOutcome.unknown);
    chain.says = refusal;
    expect(await commit(w, tx), BroadcastOutcome.rejected);
    await sync(w);
    expect(w.txHistory.single.status, TxStatus.unknown);
  });

  test('not sent at all leaves nothing behind', () async {
    final w = await openEther();
    chain.refuses = const RequestNotSentException();
    final tx = await build(w);
    await expectLater(w.commitTx(tx, _theirs), throwsA(isA<RequestNotSentException>()));
    chain
      ..refuses = null
      ..nonceValue = 4
      ..minedNonceValue = 4;
    expect((await build(await openEther())).nonce, 4);
    expect((await openEther()).txHistory, isEmpty);
  });

  group('a nonce the chain has passed', () {
    test('by something else: a refused send is shown as unresolved, then goes', () async {
      final w = await openEther();
      chain.refuses = refusal;
      final tx = await build(w);
      await commit(w, tx);
      chain
        ..refuses = null
        ..mineOther();
      for (var i = 0; i < w.requiredConfirmations; i++) {
        await sync(w);
        expect(w.txHistory.single.hash, tx.txHash);
        expect(w.txHistory.single.status, TxStatus.unknown);
        chain.blockNumberValue++;
      }
      await sync(w);
      expect(w.txHistory, isEmpty);
      expect((await openEther()).txHistory, isEmpty, reason: 'on disk too');
      await expectStopped(() => build(w), problem: _uncertain);
      expect((await build(w)).nonce, 1, reason: 'nothing holds the account back');
    });

    test('a receipt that comes a block late still finds its send', () async {
      final w = await openEther();
      chain
        ..says = const SocketException('reply lost')
        ..refuses = refusal;
      final tx = await build(w);
      await commit(w, tx);
      chain
        ..says = null
        ..refuses = null;
      chain._add(_Chain._read(tx.rawHex));
      chain.mine();
      final receipt = chain.receipts.remove(tx.txHash)!; // another node answers, a block behind
      chain.known.clear();
      await sync(w);
      expect(w.txHistory.single.status, TxStatus.unknown);
      chain.receipts[tx.txHash] = receipt;
      await sync(w);
      expect(w.txHistory.single.status, TxStatus.ok);
      expect(w.txHistory.single.height, receipt.blockNumber);
    });

    test('of two of ours at one nonce, only the mined one is left', () async {
      final w = await openEther();
      chain
        ..says = refusal
        ..refuses = refusal;
      final first = await build(w);
      await commit(w, first);
      chain
        ..says = null
        ..refuses = null;
      final second = await build(w);
      expect(await commit(w, second), BroadcastOutcome.accepted);
      // The first is mined after all.
      chain.pool[0] = _Chain._read(first.rawHex);
      chain.known.remove(second.txHash);
      chain.mine();
      for (var i = 0; i <= w.requiredConfirmations; i++) {
        await sync(w);
        chain.mine();
      }
      expect(w.txHistory.single.hash, first.txHash);
      expect((await build(w)).nonce, 1, reason: 'one of the two was paid, as the user meant');
    });
  });

  test('another server that counts fewer sends is not made to wait for the first', () async {
    chain
      ..nonceValue = 50
      ..minedNonceValue = 50
      ..refuses = refusal;
    final w = await openEther();
    final tx = await build(w);
    expect(tx.nonce, 50);
    chain.refuses = refusal;
    await expectLater(w.commitTx(tx, _theirs), throwsA(isA<BroadcastFailure>()));
    chain
      ..nonceValue = 50
      ..minedNonceValue = 5;
    expect((await build(w)).nonce, 50, reason: 'on the server that said 50');

    final other = _Chain();
    final moved = await openEther(on: other, server: 'https://other.example.com');
    final next = await build(moved);
    expect(next.nonce, 0);
    expect(next.tipPerGas, _gwei * BigInt.two);
    expect(await commit(moved, next), BroadcastOutcome.accepted);
    other.mine();
    await sync(moved);
    expect(moved.txHistory.single.status, TxStatus.ok);
  });

  for (final knows in [false, true]) {
    test('another server that ${knows ? 'has' : 'does not know'} the first takes the next in its '
        'place', () async {
      final w = await openEther();
      chain
        ..says = refusal
        ..hides = true;
      final first = await build(w);
      await commit(w, first);
      final other = _Chain()..hides = true;
      if (knows) other._add(_Chain._read(first.rawHex));
      other._count();
      final moved = await openEther(on: other, server: 'https://other.example.com');
      final next = await build(moved);
      expect(next.nonce, first.nonce);
      expect(await commit(moved, next), BroadcastOutcome.accepted);
      expect(other.pool.values.single.hash, next.txHash);
    });
  }

  for (final there in [true, false]) {
    test('refused where the node had not counted an accepted send yet: the next goes '
        '${there ? 'behind that one' : 'in its place once it is gone'}', () async {
      final w = await openEther();
      final accepted = await build(w);
      expect(await commit(w, accepted), BroadcastOutcome.accepted);
      chain
        ..saysCounted =
            0 // another node answers, a moment behind
        ..hides = true;
      final second = await build(w, wei: _gwei);
      expect(second.nonce, 0);
      expect(await commit(w, second), BroadcastOutcome.rejected);
      // Still behind: the accepted one is not outbid.
      expect(await commit(w, await build(w, wei: _gwei)), BroadcastOutcome.rejected);
      expect(chain.pool[0]!.hash, accepted.txHash);
      chain
        ..saysCounted = null
        ..hides = false;
      if (!there) {
        chain.pool.clear();
        chain.known.clear();
        chain._count();
      }
      final third = await build(w);
      expect(third.nonce, there ? 1 : 0);
      expect(await commit(w, third), BroadcastOutcome.accepted);
      chain.mine();
      expect([for (final t in chain.mined) t.hash], [if (there) accepted.txHash, third.txHash]);
    });
  }

  test('after one that was not sent, the next build takes a fresh nonce at once', () async {
    final w = await openEther();
    final dai = await openDai();
    final held = await build(dai);
    expect(await commit(w, await build(w)), BroadcastOutcome.accepted);
    await expectLater(dai.commitTx(held, _theirs), throwsA(isA<TxBuildFailure>()));
    final next = await build(dai);
    expect(next.nonce, 1);
    expect(await commit(dai, next), BroadcastOutcome.accepted);
  });

  test('a transaction built before an open send, and not excluding it, is not sent', () async {
    final w = await openEther();
    final dai = await openDai();
    final early = await build(dai);
    chain.mineOther(); // the account moves on, so the next one is at nonce 1
    final tx = await build(w);
    expect(tx.nonce, 1);
    chain.refuses = refusal;
    await commit(w, tx);
    chain
      ..refuses = null
      ..received.clear();
    await sync(dai);
    await expectLater(dai.commitTx(early, _theirs), throwsA(isA<TxBuildFailure>()));
    expect(chain.received, isEmpty);
    expect((await build(dai)).nonce, 1);
  });

  test(
    'built in Ether and in Dai at one nonce, the second is not sent in place of the first',
    () async {
      final ether = await openEther();
      final dai = await openDai();
      final first = await build(ether);
      chain
        ..baseFeeValue = _gwei * BigInt.from(24)
        ..tipValue = _gwei * BigInt.two;
      final second = await build(dai);
      expect(second.nonce, first.nonce);
      expect(await commit(ether, first), BroadcastOutcome.accepted);
      await expectLater(dai.commitTx(second, _theirs), throwsA(isA<TxBuildFailure>()));
      await sync(dai);
      expect(chain.pool.values.single.hash, first.txHash);
    },
  );

  test('ordinary payments queue, in Ether and Dai in turn, and after a restart', () async {
    final ether = await openEther();
    final dai = await openDai();
    final nonces = <int>[];
    for (final w in [ether, dai, ether, dai, await openEther()]) {
      final tx = await build(w);
      nonces.add(tx.nonce);
      expect(await commit(w, tx), BroadcastOutcome.accepted);
    }
    expect(nonces, [0, 1, 2, 3, 4]);
    chain.mine();
    expect(chain.mined, hasLength(5));
  });

  test('the fee shown is the fee signed, in place of an open send too', () async {
    final ether = await openEther();
    final dai = await openDai();
    chain
      ..says = refusal
      ..hides = true;
    for (final (w, all) in <(EthereumChainWallet, bool)>[
      (ether, false),
      (dai, false),
      (ether, true),
      (dai, true),
    ]) {
      for (final priority in [0, 1, 2, 3]) {
        final tx = await w.createTx(_theirs, _oneEth, all, priority: priority) as EthereumPendingTx;
        await commit(w, tx);
        final signed = chain.received.last;
        expect(tx.feeBaseUnits, signed.maxFee * BigInt.from(21000));
        expect(signed.tip <= signed.maxFee, isTrue);
        if (all && w == ether) {
          expect(tx.amountBaseUnits + tx.feeBaseUnits, chain.balanceValue);
        }
      }
    }
  });

  group('an honest refusal costs the next payment nothing', () {
    test('Dai can still be sent with little Ether once gas is cheaper', () async {
      chain
        ..balanceValue = BigInt.parse('3000000000000000')
        ..estimateGasValue = BigInt.from(65000)
        ..refuses = EthereumRpcException('server busy', fromNode: true);
      final w = await openDai();
      expect(await commit(w, await build(w)), BroadcastOutcome.rejected);
      chain
        ..refuses = null
        ..baseFeeValue = _gwei * BigInt.two
        ..tipValue = BigInt.from(100000000);
      final again = await build(w);
      expect(again.maxFeePerGas, BigInt.from(4200000000));
      expect(await commit(w, again), BroadcastOutcome.accepted);
    });

    test('and ten of them no more', () async {
      final w = await openEther();
      chain.refuses = EthereumRpcException('server busy', fromNode: true);
      final fees = <BigInt>{};
      for (var i = 0; i < 10; i++) {
        final tx = await build(w);
        fees.add(tx.feeBaseUnits);
        await commit(w, tx);
      }
      expect(fees, hasLength(1));
    });
  });

  group('a keystore that cannot be read just now', () {
    late _BusyStore store;
    setUp(() {
      WalletSecrets.store = store = _BusyStore();
      chain
        ..says = refusal
        ..hides = true;
    });

    test('does not free the nonce of the wallet’s own refused send', () async {
      final w = await openEther();
      await commit(w, await build(w));
      store.failReads = 1;
      expect((await build(w)).nonce, 0);
      // Nor does a list that is gone, after a restart.
      store.values.removeWhere((k, _) => k.contains('ownSends'));
      expect((await build(await openEther())).nonce, 0);
    });

    test('keeps what it has, and gets the new send as soon as it can', () async {
      final ether = await openEther();
      final dai = await openDai();
      final first = await build(ether);
      await commit(ether, first);
      final second = await build(dai);
      store.failReads = 100;
      await commit(dai, second);
      String list() => store.values.entries.firstWhere((e) => e.key.contains('ownSends')).value;
      expect(list(), contains(first.txHash));
      expect(list(), isNot(contains(second.txHash)));
      store.failReads = 0;
      await build(ether);
      expect(list(), allOf(contains(first.txHash), contains(second.txHash)));
    });
  });

  test('refused sends are kept apart from the ones an earlier version reads', () async {
    final w = await openEther();
    expect(await commit(w, await build(w)), BroadcastOutcome.accepted);
    chain.refuses = refusal;
    final refused = await build(w);
    await commit(w, refused);
    final cache = await WalletCacheStore.load('ETH', _password);
    final known = jsonDecode(cache['cachedEthTxs'] as String) as Map<String, dynamic>;
    expect(
      [for (final t in known['txs'] as List<dynamic>) (t as Map<String, dynamic>)['nonce']],
      [0],
    );
    final kept = jsonDecode(cache['refusedEthTxs'] as String) as List<dynamic>;
    expect((kept.single as Map<String, dynamic>)['hash'], refused.txHash);
    expect((kept.single as Map<String, dynamic>)['raw'], refused.rawHex);
  });

  test('the shared list names no amount, recipient, address or server', () async {
    final w = await openEther();
    chain.refuses = refusal;
    await commit(w, await build(w));
    final key = WalletAppConfig.instance.prefKeyNamer('ETH', 'ownSends');
    final stored = (await WalletSecrets.store.read(key))!.toLowerCase();
    for (final secret in [_theirs, w.getPrimaryAddress(), '$_oneEth', 'example']) {
      expect(stored, isNot(contains(secret.toLowerCase().replaceFirst('0x', ''))));
    }
    await w.delete();
    expect(await WalletSecrets.store.read(key), isNull);
  });

  test('an unresolved send saved by an earlier version still holds its nonce', () async {
    final w = await openEther();
    chain
      ..says = const SocketException('reply lost')
      ..refuses = refusal;
    final tx = await build(w);
    await commit(w, tx);
    await sync(w);
    await WalletSecrets.store.delete(WalletAppConfig.instance.prefKeyNamer('ETH', 'ownSends'));
    chain
      ..says = null
      ..refuses = null
      ..nonceValue = 1;
    expect((await build(await openEther())).nonce, tx.nonce);
  });

  group('what cannot be a fee is not signed', () {
    for (final (name, change) in <(String, void Function(_Chain))>[
      ('a base fee below zero', (c) => c.baseFeeValue = -_gwei * BigInt.from(500)),
      ('a base fee a little below zero', (c) => c.baseFeeValue = -BigInt.one),
    ]) {
      test(name, () async {
        change(chain);
        for (final w in [await openEther(), await openDai()]) {
          await expectLater(build(w), throwsA(isA<Exception>()), reason: w.coinSymbol);
          await expectLater(
            w.createTx(_theirs, _oneEth, true),
            throwsA(isA<Exception>()),
            reason: '${w.coinSymbol}, all of it',
          );
        }
      });
    }

    test('nor a tip or a gas limit of nothing, or a tip above the maximum', () {
      void check(int tip, int max, int gas) => EthereumChainWallet.checkFees(
        tip: BigInt.from(tip),
        maxFeePerGas: BigInt.from(max),
        gasLimit: BigInt.from(gas),
      );
      check(1, 1, 21000);
      check(1, 1000000000, 1);
      for (final (tip, max, gas) in [(0, 1, 1), (-1, 1, 1), (2, 1, 1), (1, -5, 1), (1, 1, 0)]) {
        expect(() => check(tip, max, gas), throwsException, reason: '$tip $max $gas');
      }
    });
  });

  group('locking', () {
    test('a close drops the phrase, the keys, the password and what they opened', () async {
      final ether = await openEther();
      final dai = await openDai();
      final manager = WalletManager(coins: () => [ether, dai])..setWalletPassword(_password);
      expect(await commit(ether, await build(ether)), BroadcastOutcome.accepted);
      await build(dai);
      expect(dai.holdsPrivateKey, isTrue);

      await manager.fullyLock();
      for (final w in [ether, dai]) {
        expect(w.isLoaded, isFalse);
        expect(w.holdsPrivateKey, isFalse);
        expect(w.getPrimaryAddress(), isEmpty);
        expect(w.readTxHistory(), isEmpty);
        expect(await w.store(), isFalse, reason: 'nothing left to seal the file with');
        await expectLater(build(w), throwsA(isA<Exception>()));
      }

      // And the password opens them again, history and all.
      manager.setWalletPassword(_password);
      await open(ether);
      expect(ether.getPrimaryAddress(), isNotEmpty);
      expect(ether.txHistory, hasLength(1));
      expect((await build(ether)).nonce, 1);
      expect((await build(await open(dai))).nonce, 1);
    });

    for (final (name, lock) in <(String, Future<void> Function(CryptoWallet))>[
      ('a lock of the spend wallet', (w) => w.enterViewOnly()),
      ('a close', (w) => w.close()),
    ]) {
      test('$name stops a send that is being built, and its key does not come back', () async {
        // One after the other: they share this chain, and a close hangs up.
        for (final open in [openEther, openDai]) {
          final w = await open();
          chain.calls.clear();
          final building = build(w);
          final ended = expectLater(building, throwsA(isA<Exception>()), reason: w.coinSymbol);
          while (chain.countOf('estimateGas') == 0) {
            await Future<void>.delayed(Duration.zero);
          }
          await lock(w);
          await ended;
          expect(w.holdsPrivateKey, isFalse, reason: w.coinSymbol);
        }
      });
    }

    test('nor does an unlock right after let the old one be signed', () async {
      final w = await openEther();
      final building = build(w);
      final ended = expectLater(building, throwsA(isA<Exception>()));
      while (chain.countOf('estimateGas') == 0) {
        await Future<void>.delayed(Duration.zero);
      }
      await w.enterViewOnly();
      expect(await w.leaveViewOnly(_password), isTrue);
      await ended;
      expect((await build(w)).nonce, 0, reason: 'a new one is');
    });

    test('a close while the send is being noted: it does not go out unrecorded', () async {
      WalletSecrets.store = _BusyStore()..writeTakes = const Duration(milliseconds: 100);
      final w = await openEther();
      final tx = await build(w);
      final ended = expectLater(w.commitTx(tx, _theirs), throwsA(isA<Exception>()));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await w.close();
      await ended;
      expect(chain.received, isEmpty);
      final next = await openEther();
      expect(next.txHistory, isEmpty);
      expect((await build(next)).nonce, 0);
    });

    test('a save that fails does not keep the keys in memory', () async {
      for (final (open, lock)
          in <(Future<EthereumChainWallet> Function(), Future<void> Function(CryptoWallet))>[
            (openEther, (w) => w.close()),
            (openDai, (w) => w.enterViewOnly()),
          ]) {
        chain.ethCallValue = '0x${_oneEth.toRadixString(16)}';
        final w = await open();
        await build(w);
        chain.balanceValue += _oneEth;
        chain.ethCallValue = '0x1';
        await w.refresh();
        await w.loadTotalBalance();
        await w.loadUnlockedBalance();
        await w.persistWalletSnapshot();
        final away = tmp.renameSync('${tmp.path}_away');
        await lock(w);
        away.renameSync(tmp.path);
        expect(w.holdsPrivateKey, isFalse, reason: w.coinSymbol);
        expect(await w.store(), isFalse, reason: w.coinSymbol);
        await expectLater(build(w), throwsA(isA<Exception>()), reason: w.coinSymbol);
      }
    });

    test('a refusal that a close kept from being checked is no refusal', () async {
      final w = await openEther();
      final tx = await build(w);
      // It passes the payment on, and answers with an error of its own.
      chain
        ..says = EthereumRpcException('internal error', fromNode: true)
        ..hold = Completer();
      final sending = commit(w, tx);
      while (chain.received.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await w.close();
      chain.hold!.complete();
      expect(await sending, BroadcastOutcome.unknown);

      final next = await openEther();
      expect(next.txHistory.single.status, TxStatus.ok, reason: 'found in the network');
      expect((await build(next)).nonce, 1);
    });

    test('a broadcast answered after a close is known at the next open', () async {
      final w = await openEther();
      final tx = await build(w);
      chain.hold = Completer();
      final sending = commit(w, tx);
      while (chain.received.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await w.close();
      chain.hold!.complete();
      expect(await sending, BroadcastOutcome.accepted);
      expect(w.readTxHistory(), isEmpty, reason: 'nothing is put back into a closed wallet');

      chain.nonceValue = 1;
      final next = await openEther();
      expect(next.txHistory.single.status, TxStatus.ok);
      expect((await build(next)).nonce, 1);
    });
  });
}

const _wentOut = TxBuildProblem.refusedPaymentWentOut;
const _uncertain = TxBuildProblem.refusedPaymentCoinGone;

/// 10% over [offer], rounded up.
BigInt _tenPercentOver(BigInt offer) {
  final (more, hundred) = (offer * BigInt.from(110), BigInt.from(100));
  return more % hundred == BigInt.zero ? more ~/ hundred : more ~/ hundred + BigInt.one;
}
