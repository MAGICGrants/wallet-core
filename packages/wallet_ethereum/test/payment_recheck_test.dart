import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_ethereum/wallet_ethereum.dart';
import 'package:wallet_infra/testing.dart';
import 'package:wallet_infra/wallet_infra.dart';

/// What a payment's first receipt said is not the last word: its block can be
/// replaced, and an answer can be wrong. A payment shown as failed is one that
/// someone may make again.
const _mnemonic = 'test test test test test test test test test test test junk';
const _password = 'wallet-password';

/// Foundry's default accounts 0 and 1.
const _me = '0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266';
const _theirs = '0x70997970c51812dc3a010c7d01b50e0d17dc79c8';
const _dai = '0x6b175474e89094c44da98b954eedeac495271d0f';

final _one = BigInt.parse('1000000000000000000');

void main() {
  late Directory tmp;
  late _Rpc rpc;
  late FakeEthereumExplorer explorer;

  setUpAll(() => WalletFileCrypto.kdf = const FastTestPbkdf2());
  tearDownAll(() => WalletFileCrypto.kdf = null);

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('payment_recheck');
    SharedPreferencesService.store = MemoryPreferenceStore();
    WalletSecrets.store = MemorySecretStore();
    WalletAppConfig.install(WalletAppConfig.spice, directories: FixedDirectories(tmp));
    rpc = _Rpc()
      ..balanceValue = _one * BigInt.from(5)
      ..ethCallValue = '0x${(_one * BigInt.from(5)).toRadixString(16)}';
    explorer = FakeEthereumExplorer();
  });

  tearDown(() {
    WalletAppConfig.resetForTesting();
    SharedPreferencesService.resetForTesting();
    WalletSecrets.resetForTesting();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  void connection(CryptoWallet w, {String server = 'https://rpc.example.com'}) =>
      w.setConnection(address: server, proxyPort: '', useTor: false);

  Future<void> refresh(CryptoWallet w, {int blocks = 0}) async {
    rpc.blockNumberValue += blocks;
    await w.refresh();
    await w.loadTxHistory(persistCount: false);
  }

  Future<T> ready<T extends EthereumChainWallet>(T w) async {
    addTearDown(w.dispose);
    await w.restoreFromSeed(
      seed: const Bip39Seed(_mnemonic),
      from: RestorePoint.date(DateTime.utc(2026, 3, 14)),
      password: _password,
    );
    connection(w);
    await w.connectToDaemon();
    await refresh(w);
    return w;
  }

  Future<EthereumPendingTx> pay(EthereumChainWallet w) async {
    final tx = await w.createTx(_theirs, _one, false) as EthereumPendingTx;
    await w.commitTx(tx, _theirs);
    return tx;
  }

  /// The chain takes [tx] at [block] (the next one), and the account is past it.
  void mine(EthereumPendingTx tx, {int status = 1, int? block, int gasUsed = 21000}) {
    rpc.nonceValue = tx.nonce + 1;
    rpc.receipts[tx.txHash] = EthReceipt(
      blockNumber: block ?? rpc.blockNumberValue + 1,
      gasUsed: BigInt.from(gasUsed),
      effectiveGasPrice: BigInt.from(1000000000),
      status: status,
    );
  }

  int asked() => rpc.countOf('getTransactionReceipt');

  /// How often [run] asks for a receipt.
  Future<int> askedDuring(Future<void> Function() run) async {
    final before = asked();
    await run();
    return asked() - before;
  }

  /// The wallet closed and opened again, as the app does.
  Future<void> reopen(EthereumChainWallet w) async {
    await w.persistWalletSnapshot();
    await w.closeFiles();
    await w.openExisting(password: _password);
    await w.loadPersistedSnapshot();
    await w.connectToDaemon();
  }

  group('asking the node again', () {
    test('a payment is asked about until it has its confirmations, then no more', () async {
      final w = await ready(EthereumWallet(rpc: rpc));
      final tx = await pay(w);
      mine(tx);
      expect(await askedDuring(() => refresh(w, blocks: 1)), 1);
      expect(w.txHistory.single.confirmations, 1);

      for (var n = 2; n <= w.requiredConfirmations; n++) {
        expect(await askedDuring(() => refresh(w, blocks: 1)), 1, reason: 'with $n');
      }
      expect(w.isTxConfirmed(w.txHistory.single), isTrue);
      expect(await askedDuring(() => refresh(w, blocks: 1)), 0);
      await reopen(w);
      expect(await askedDuring(() => refresh(w, blocks: 1)), 0);
    });

    test('one false "failed" is put right by the next answer', () async {
      final w = await ready(EthereumWallet(rpc: rpc));
      final tx = await pay(w);
      mine(tx, status: 0);
      await refresh(w, blocks: 1);
      expect(w.txHistory.single.status, TxStatus.failed);

      mine(tx, block: rpc.blockNumberValue, gasUsed: 22000);
      await refresh(w);
      expect(w.txHistory.single.status, TxStatus.ok);
      expect(w.txHistory.single.feeBaseUnits, BigInt.from(22000) * BigInt.from(1000000000));
    });

    // The phone asleep, or the app closed, just after the first receipt.
    for (final closed in [false, true]) {
      final gap = closed ? 'closed' : 'asleep';

      test('$gap until long after it, a false "failed" is still put right', () async {
        final w = await ready(EthereumWallet(rpc: rpc));
        final tx = await pay(w);
        mine(tx, status: 0);
        await refresh(w, blocks: 1);
        expect(w.txHistory.single.status, TxStatus.failed);
        if (closed) await reopen(w);

        mine(tx, block: rpc.blockNumberValue);
        await refresh(w, blocks: 50);
        expect(w.txHistory.single.status, TxStatus.ok);
        expect(await askedDuring(() => refresh(w, blocks: 1)), 0);
      });

      test('$gap until long after it, one that failed in another block shows it', () async {
        final w = await ready(EthereumWallet(rpc: rpc));
        final tx = await pay(w);
        mine(tx);
        await refresh(w, blocks: 1);
        expect(w.txHistory.single.status, TxStatus.ok);
        if (closed) await reopen(w);

        mine(tx, status: 0);
        await refresh(w, blocks: 50);
        expect(w.txHistory.single.status, TxStatus.failed);
      });

      test('$gap until long after it, one that is in no block any more is pending', () async {
        final w = await ready(EthereumWallet(rpc: rpc));
        final tx = await pay(w);
        mine(tx);
        await refresh(w, blocks: 1);
        if (closed) await reopen(w);

        rpc.receipts.clear();
        rpc.nonceValue = tx.nonce;
        await refresh(w, blocks: 50);
        expect(w.txHistory.single.height, -1);

        // Waiting at its nonce, as the node says: the next one goes after it.
        rpc
          ..nonceValue = tx.nonce + 1
          ..minedNonceValue = tx.nonce;
        expect((await pay(w)).nonce, tx.nonce + 1);
      });
    }

    test('one put right is not shown as failed by the next start', () async {
      final w = await ready(EthereumWallet(rpc: rpc));
      await w.loadAllStats();
      final tx = await pay(w);
      mine(tx, status: 0);
      await refresh(w, blocks: 1);
      await w.persistWalletSnapshot();
      mine(tx, block: rpc.blockNumberValue);
      await refresh(w);
      expect(w.txHistory.single.status, TxStatus.ok);

      await w.persistWalletSnapshot();
      await w.closeFiles();
      await w.openExisting(password: _password);
      await w.loadPersistedSnapshot();
      expect(w.txHistory.single.status, TxStatus.ok, reason: 'before any refresh');
    });

    test('an empty answer to an older refresh takes nothing back', () async {
      final w = await ready(EthereumWallet(rpc: rpc));
      final tx = await pay(w);
      final block = rpc.blockNumberValue + 1;

      // Read before the block, and still waiting for its receipt...
      final answer = rpc.hold = Completer<void>();
      final older = w.refresh();
      await pumpEventQueue();
      // ...while the next refresh finds it.
      rpc.hold = null;
      mine(tx);
      await refresh(w, blocks: 3);
      expect(w.txHistory.single.height, block);

      final known = Map.of(rpc.receipts);
      rpc.receipts.clear();
      answer.complete();
      await older;
      rpc.receipts.addAll(known);
      await w.loadTxHistory(persistCount: false);
      expect(w.txHistory.single.height, block);
    });

    test('an older refresh that ends last does not announce a payment twice', () async {
      final w = await ready(EthereumWallet(rpc: rpc));
      await pay(w);
      final answer = rpc.hold = Completer<void>();
      final older = w.refresh();
      await pumpEventQueue();
      rpc
        ..hold = null
        ..balanceValue += _one;
      await refresh(w, blocks: 1);
      expect(w.unlistedReceipts, hasLength(1));

      answer.complete();
      await older;
      await refresh(w, blocks: 1);
      expect(w.unlistedReceipts, hasLength(1));
    });

    test('a new server that is behind for a moment is asked again, but not for ever', () async {
      final w = await ready(EthereumWallet(rpc: rpc));
      final tx = await pay(w);
      mine(tx, status: 0);
      final block = rpc.blockNumberValue + 1;
      await refresh(w, blocks: 1);
      await refresh(w, blocks: 100);

      connection(w, server: 'https://other.example.com');
      await w.connectToDaemon();
      rpc.receipts.clear();
      await refresh(w);
      expect(w.txHistory.single.status, TxStatus.failed);
      mine(tx, block: block);
      await refresh(w);
      expect(w.txHistory.single.status, TxStatus.ok);

      mine(tx, status: 0, block: block);
      connection(w, server: 'https://third.example.com');
      await w.connectToDaemon();
      expect(await askedDuring(() => refresh(w)), 0, reason: 'it went through');
    });

    test('a server without old receipts is left alone after a few tries', () async {
      final w = await ready(EthereumWallet(rpc: rpc));
      final tx = await pay(w);
      mine(tx, status: 0);
      await refresh(w, blocks: 1);
      rpc.receipts.clear();
      final tries = await askedDuring(() async {
        for (var i = 0; i < 10; i++) {
          await refresh(w, blocks: 20);
        }
      });
      expect(tries, 3);
      expect(w.txHistory.single.status, TxStatus.failed);
    });

    test('a server that is behind the payment is not asked about it', () async {
      final w = await ready(EthereumWallet(rpc: rpc));
      mine(await pay(w));
      await refresh(w, blocks: 1);
      expect(await askedDuring(() => refresh(w, blocks: -5)), 0);
      expect(await askedDuring(() => refresh(w, blocks: 6)), 1);
    });

    test('records of earlier versions: only a failed payment is asked about', () async {
      final w = await ready(_SeededWallet(rpc: rpc));
      Map<String, Object?> old(String hash, int status, {required int direction, int? nonce}) => {
        'hash': hash,
        'direction': direction,
        'to': _theirs,
        'value_wei': '$_one',
        'fee_wei': '0',
        'block': rpc.blockNumberValue - 5,
        'status': status,
        'ts': 1700000000,
        'nonce': ?nonce,
      };
      w.seed({
        'txs': [
          old('0xok', 1, direction: txDirectionOutgoing, nonce: 3),
          old('0xin', 0, direction: txDirectionIncoming),
          old('0xfailed', 0, direction: txDirectionOutgoing),
        ],
      });
      await w.loadPersistedSnapshot();
      rpc.receipts['0xfailed'] = EthReceipt(
        blockNumber: rpc.blockNumberValue - 5,
        gasUsed: BigInt.from(21000),
        effectiveGasPrice: BigInt.one,
        status: 1,
      );
      expect(await askedDuring(() => refresh(w)), 1);
      expect(w.txHistory.singleWhere((t) => t.hash == '0xfailed').status, TxStatus.ok);
      expect(await askedDuring(() => refresh(w, blocks: 20)), 1, reason: 'confirmed now');
      expect(await askedDuring(() => refresh(w, blocks: 1)), 0);
    });

    test('a failed one that is long past is asked about once for each server', () async {
      final w = await ready(EthereumWallet(rpc: rpc));
      final tx = await pay(w);
      mine(tx, status: 0);
      final block = rpc.blockNumberValue + 1;
      await refresh(w, blocks: 1);
      await refresh(w, blocks: 100);
      expect(await askedDuring(() => refresh(w, blocks: 1)), 0);

      // Saved again as it was: the same server has nothing new to say.
      connection(w);
      await w.connectToDaemon();
      expect(await askedDuring(() => refresh(w, blocks: 1)), 0);

      connection(w, server: 'https://other.example.com');
      await w.connectToDaemon();
      mine(tx, block: block);
      expect(await askedDuring(() => refresh(w, blocks: 1)), 1);
      expect(w.txHistory.single.status, TxStatus.ok);
      expect(await askedDuring(() => refresh(w, blocks: 1)), 0);
    });

    test('and once each time the wallet is opened', () async {
      final w = await ready(EthereumWallet(rpc: rpc));
      final tx = await pay(w);
      mine(tx, status: 0);
      await refresh(w, blocks: 1);
      await refresh(w, blocks: 100);

      await reopen(w);
      expect(await askedDuring(() => refresh(w, blocks: 1)), 1);
      expect(w.txHistory.single.status, TxStatus.failed);
      expect(await askedDuring(() => refresh(w, blocks: 1)), 0);
    });

    test('a server that did not answer is asked again', () async {
      final w = await ready(EthereumWallet(rpc: rpc));
      final tx = await pay(w);
      mine(tx, status: 0);
      await refresh(w, blocks: 1);
      await reopen(w);

      rpc.failing['getTransactionReceipt'] = const SocketException('no answer');
      expect(await askedDuring(() => refresh(w, blocks: 100)), 1);
      expect(await askedDuring(() => refresh(w, blocks: 1)), 1);
      expect(w.txHistory.single.status, TxStatus.failed);
      rpc.failing.clear();
      expect(await askedDuring(() => refresh(w, blocks: 1)), 1);
      expect(await askedDuring(() => refresh(w, blocks: 1)), 0);
    });

    test('one whose block was replaced is pending again, then in its new block', () async {
      final w = await ready(EthereumWallet(rpc: rpc));
      final tx = await pay(w);
      mine(tx, status: 0);
      await refresh(w, blocks: 1);

      rpc.receipts.clear();
      rpc.nonceValue = tx.nonce;
      await refresh(w, blocks: 1);
      expect(w.txHistory.single.height, -1);
      expect(w.txHistory.single.status, TxStatus.ok);

      mine(tx);
      await refresh(w, blocks: 1);
      expect(w.txHistory.single.height, rpc.blockNumberValue);
      expect(w.txHistory.single.status, TxStatus.ok);
    });

    test('no receipt alone takes nothing back', () async {
      final w = await ready(EthereumWallet(rpc: rpc));
      final tx = await pay(w);
      mine(tx);
      await refresh(w, blocks: 1);
      final height = w.txHistory.single.height;

      // The account is past its nonce, so it is mined: a server without its
      // receipt.
      rpc.receipts.clear();
      await refresh(w, blocks: 1);
      expect(w.txHistory.single.height, height);

      // A server that is behind, and has not seen the block.
      rpc.nonceValue = tx.nonce;
      await refresh(w, blocks: -5);
      expect(w.txHistory.single.height, height);
      expect(w.txHistory.single.status, TxStatus.ok);
    });

    test('a receipt without a status takes back nothing known of that block', () async {
      final w = await ready(EthereumWallet(rpc: rpc));
      final tx = await pay(w);
      mine(tx);
      await refresh(w, blocks: 1);
      mine(tx, status: -1, block: rpc.blockNumberValue);
      await refresh(w, blocks: 1);
      expect(w.txHistory.single.status, TxStatus.ok);
    });
  });

  ExplorerTx listed(EthereumPendingTx tx, {int status = 1, int? index}) => ExplorerTx(
    hash: tx.txHash,
    from: _me,
    to: _theirs,
    valueWei: _one,
    feeWei: BigInt.zero,
    blockNumber: rpc.blockNumberValue,
    status: status,
    timestamp: DateTime.now().millisecondsSinceEpoch ~/ 1000,
    index: index,
  );

  void withExplorer(CryptoWallet w) =>
      w.setExplorerConnection(address: 'eth.blockscout.example', proxyPort: '', useTor: false);

  group('the explorer', () {
    test('a payment it shows as made is not called failed, whatever the node says', () async {
      final w = await ready(EthereumWallet(rpc: rpc, explorer: explorer));
      final tx = await pay(w);
      mine(tx, status: 0);
      await refresh(w, blocks: 1);
      expect(w.txHistory.single.status, TxStatus.failed);

      explorer.transfers = [listed(tx)];
      withExplorer(w);
      await refresh(w);
      expect(w.txHistory.single.status, TxStatus.unknown);
      // The node saying it again changes nothing, nor does opening it again.
      await refresh(w, blocks: 1);
      expect(w.txHistory.single.status, TxStatus.unknown);
      explorer.error = const SocketException('no answer');
      await reopen(w);
      await refresh(w, blocks: 100);
      expect(w.txHistory.single.status, TxStatus.unknown);
    });

    test('one that both call failed is failed', () async {
      final w = await ready(EthereumWallet(rpc: rpc, explorer: explorer));
      withExplorer(w);
      final tx = await pay(w);
      explorer.transfers = [listed(tx, status: 0)];
      mine(tx, status: 0);
      await refresh(w, blocks: 1);
      expect(explorer.endpoints, isNotEmpty);
      expect(w.txHistory.single.status, TxStatus.failed);
    });

    test('what it said of a block that was replaced no longer counts', () async {
      final w = await ready(EthereumWallet(rpc: rpc, explorer: explorer));
      final tx = await pay(w);
      mine(tx);
      explorer.transfers = [listed(tx)];
      withExplorer(w);
      await refresh(w, blocks: 1);
      expect(w.txHistory.single.status, TxStatus.ok);

      mine(tx, status: 0);
      await refresh(w, blocks: 1);
      expect(w.txHistory.single.status, TxStatus.failed);
    });

    test('a token transfer it lists counts for our payment too', () async {
      final w = await ready(DaiWallet(rpc: rpc, explorer: explorer));
      final tx = await pay(w);
      mine(tx, status: 0);
      await refresh(w, blocks: 1);
      expect(w.txHistory.single.status, TxStatus.failed);

      explorer.tokenTransfers = {
        _dai: [listed(tx, index: 4)],
      };
      withExplorer(w);
      await refresh(w);
      expect(w.txHistory.single.status, TxStatus.unknown);
    });
  });

  group("a token's transfer logs", () {
    void log(EthereumPendingTx tx, int block) => rpc.logs.add(
      EthTransferLog(
        txHash: tx.txHash,
        logIndex: 2,
        blockNumber: block,
        token: _dai,
        from: _me,
        to: _theirs,
        value: _one,
      ),
    );

    test('a payment in them was made, whatever its receipt says', () async {
      final w = await ready(DaiWallet(rpc: rpc));
      final tx = await pay(w);
      log(tx, rpc.blockNumberValue + 1);
      mine(tx, status: 0);
      await refresh(w, blocks: 1);
      expect(w.txHistory.single.status, TxStatus.ok);

      // Also once its block is no longer read again, and after a reopen.
      await refresh(w, blocks: 20);
      await refresh(w, blocks: 20);
      expect(w.txHistory.single.status, TxStatus.ok);
      await reopen(w);
      await refresh(w, blocks: 20);
      expect(w.txHistory.single.status, TxStatus.ok);
    });

    test('also when its receipt has no status', () async {
      final w = await ready(DaiWallet(rpc: rpc));
      final tx = await pay(w);
      log(tx, rpc.blockNumberValue + 1);
      mine(tx, status: -1);
      await refresh(w, blocks: 1);
      expect(w.txHistory.single.status, TxStatus.ok);
    });

    test('one that is not in them failed', () async {
      final w = await ready(DaiWallet(rpc: rpc));
      final tx = await pay(w);
      mine(tx, status: 0);
      await refresh(w, blocks: 1);
      expect(w.txHistory.single.status, TxStatus.failed);
    });

    test('one gone from them, its block replaced, is not taken for made', () async {
      final w = await ready(DaiWallet(rpc: rpc));
      final tx = await pay(w);
      final block = rpc.blockNumberValue + 1;
      log(tx, block);
      mine(tx, status: 0);
      await refresh(w, blocks: 1);
      expect(w.txHistory.single.status, TxStatus.ok);

      rpc.logs.clear();
      await refresh(w, blocks: 1);
      expect(w.txHistory.single.status, TxStatus.failed, reason: 'the same block, without it');

      log(tx, block);
      await refresh(w);
      expect(w.txHistory.single.status, TxStatus.ok);
      mine(tx, status: 0);
      await refresh(w, blocks: 1);
      expect(w.txHistory.single.status, TxStatus.failed, reason: 'another block, where it failed');
    });
  });
}

/// A node whose receipts wait for [hold], when set.
class _Rpc extends FakeEthereumRpc {
  Completer<void>? hold;

  @override
  Future<EthReceipt?> getTransactionReceipt(String hash) async {
    await hold?.future;
    return super.getTransactionReceipt(hash);
  }
}

/// A wallet whose saved records can be set.
class _SeededWallet extends EthereumWallet {
  _SeededWallet({super.rpc});

  void seed(Map<String, Object?> records) => cachePut('cachedEthTxs', jsonEncode(records));
}
