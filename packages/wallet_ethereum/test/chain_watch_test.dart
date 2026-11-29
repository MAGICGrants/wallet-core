import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_ethereum/wallet_ethereum.dart';
import 'package:wallet_infra/testing.dart';
import 'package:wallet_infra/wallet_infra.dart';

/// The chain watch: what a refresh reads, and when the explorer is asked.
///
/// A refresh reads the head and, at it, the balance and mined nonce. The
/// native coin asks the explorer only when those change in a way the history
/// does not explain; a token reads its transfer logs from a cursor.
const _mnemonic = 'test test test test test test test test test test test junk';
const _password = 'wallet-password';

/// Foundry's default accounts 0 and 1.
const _me = '0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266';
const _theirs = '0x70997970c51812dc3a010c7d01b50e0d17dc79c8';
const _dai = '0x6b175474e89094c44da98b954eedeac495271d0f';

final _oneEth = BigInt.parse('1000000000000000000');

String _hex(BigInt v) => '0x${v.toRadixString(16)}';

/// The keystore, counting writes per key, and unreadable on demand.
class _Secrets extends MemorySecretStore {
  final Map<String, int> writes = {};
  bool unreadable = false;

  @override
  Future<void> write(String key, String value) {
    writes[key] = (writes[key] ?? 0) + 1;
    return super.write(key, value);
  }

  @override
  Future<String?> read(String key) {
    if (unreadable) throw const FileSystemException('keystore locked');
    return super.read(key);
  }
}

void main() {
  late Directory tmp;
  late FakeEthereumRpc rpc;
  late FakeEthereumExplorer explorer;
  late List<TxDetails> announced;
  late _Secrets secrets;

  setUpAll(() => WalletFileCrypto.kdf = const FastTestPbkdf2());
  tearDownAll(() => WalletFileCrypto.kdf = const WebCryptoPbkdf2());

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('chain_watch');
    SharedPreferencesService.store = MemoryPreferenceStore();
    WalletSecrets.store = secrets = _Secrets();
    WalletAppConfig.install(WalletAppConfig.spice, directories: FixedDirectories(tmp));
    rpc = FakeEthereumRpc();
    explorer = FakeEthereumExplorer();
    announced = [];
    CryptoWallet.incomingTxNotifier = (tx, coin) => announced.add(tx);
  });

  tearDown(() {
    CryptoWallet.resetInjectablesForTesting();
    WalletAppConfig.resetForTesting();
    SharedPreferencesService.resetForTesting();
    WalletSecrets.resetForTesting();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  /// A restored, connected wallet; with an explorer when [withExplorer].
  Future<T> ready<T extends EthereumChainWallet>(T w, {bool withExplorer = true}) async {
    addTearDown(w.dispose);
    await w.restoreFromSeed(
      seed: const Bip39Seed(_mnemonic),
      from: RestorePoint.date(DateTime.utc(2026, 3, 14)),
      password: _password,
    );
    w.setConnection(address: 'https://rpc.example.com', proxyPort: '', useTor: false);
    if (withExplorer) {
      w.setExplorerConnection(address: 'eth.blockscout.example', proxyPort: '', useTor: false);
    }
    await w.connectToDaemon();
    return w;
  }

  /// Notifications on, from a minute ago: anything newer is news.
  Future<void> notificationsFromNow(CryptoWallet w) => TxNotificationStore.write(
    WalletAppConfig.instance.prefKeyNamer(w.coinSymbol, 'txNotificationState'),
    TxNotificationState(
      cutoff: DateTime.now().millisecondsSinceEpoch ~/ 1000 - 60,
      announcedHashes: const [],
    ),
  );

  /// One refresh cycle as the timer runs it, [blocks] later.
  Future<void> tick(EthereumChainWallet w, {int blocks = 1}) async {
    rpc.blockNumberValue += blocks;
    await w.refresh();
    await w.loadTxHistory(persistCount: false);
  }

  ExplorerTx paidToMe(int block, {String hash = '0xpaid', BigInt? value, int? index}) => ExplorerTx(
    hash: hash,
    from: _theirs,
    to: _me,
    valueWei: value ?? _oneEth,
    feeWei: BigInt.zero,
    blockNumber: block,
    status: 1,
    timestamp: DateTime.now().millisecondsSinceEpoch ~/ 1000,
    index: index,
  );

  group('the native coin', () {
    test('a quiet chain asks the explorer nothing after the session history read', () async {
      final w = await ready(EthereumWallet(rpc: rpc, explorer: explorer));
      await tick(w, blocks: 0);
      for (var i = 0; i < 5; i++) {
        await tick(w);
      }
      // Once for history from before this session; it used to be every tick.
      expect(explorer.endpoints, ['transactions']);
    });

    test('a payment raises the balance: the explorer is asked, and the history shows it', () async {
      final w = await ready(EthereumWallet(rpc: rpc, explorer: explorer));
      await tick(w, blocks: 0);
      await notificationsFromNow(w);

      rpc.balanceValue += _oneEth;
      explorer.transfers = [paidToMe(rpc.blockNumberValue + 1)];
      await tick(w);

      expect(explorer.endpoints, ['transactions', 'transactions']);
      expect(w.txHistory.single.direction, txDirectionIncoming);
      await w.notifyNewIncomingTxs();
      expect(announced.map((t) => t.hash), ['0xpaid']);

      await tick(w);
      expect(explorer.endpoints, hasLength(2), reason: 'explained; nothing more to ask');
    });

    test('a payment a contract made is found among its internal transfers', () async {
      final w = await ready(EthereumWallet(rpc: rpc, explorer: explorer));
      await tick(w, blocks: 0);

      rpc.balanceValue += _oneEth;
      explorer.internalTransfers = [paidToMe(rpc.blockNumberValue + 1, index: 2)];
      await tick(w);

      expect(explorer.endpoints, ['transactions', 'transactions', 'internal-transactions']);
      final paid = w.txHistory.single;
      expect(paid.direction, txDirectionIncoming);
      expect(paid.amountBaseUnits, _oneEth);
    });

    test('one the explorer never shows is announced from the balance after its tries', () async {
      final w = await ready(EthereumWallet(rpc: rpc, explorer: explorer));
      await tick(w, blocks: 0);
      await notificationsFromNow(w);

      rpc.balanceValue += _oneEth;
      await tick(w);
      await w.notifyNewIncomingTxs();
      expect(announced, isEmpty, reason: 'the explorer may still be indexing it');

      await tick(w);
      await tick(w);
      await w.notifyNewIncomingTxs();
      expect(announced.single.amountBaseUnits, _oneEth);
      expect(w.txHistory, isEmpty, reason: 'announced, not listed');

      await tick(w);
      await w.notifyNewIncomingTxs();
      expect(announced, hasLength(1), reason: 'once');
    });

    test('with no explorer, a rise is announced at once from the balance', () async {
      final w = await ready(EthereumWallet(rpc: rpc, explorer: explorer), withExplorer: false);
      await tick(w, blocks: 0);
      await notificationsFromNow(w);

      rpc.balanceValue += _oneEth;
      await tick(w);
      await w.notifyNewIncomingTxs();

      expect(announced.single.amountBaseUnits, _oneEth);
      expect(explorer.endpoints, isEmpty);
    });

    test('a send of ours moves the nonce: the explorer is asked, nothing is announced', () async {
      rpc.balanceValue = _oneEth * BigInt.two;
      final w = await ready(EthereumWallet(rpc: rpc, explorer: explorer), withExplorer: false);
      await tick(w, blocks: 0);
      await notificationsFromNow(w);

      // Sent from another device: the nonce moves, the balance falls.
      rpc.nonceValue += 1;
      rpc.balanceValue -= _oneEth;
      await tick(w);
      await w.notifyNewIncomingTxs();
      expect(announced, isEmpty);
    });

    test('a balance that falls with no send of ours is never a payment', () async {
      rpc.balanceValue = _oneEth * BigInt.two;
      final w = await ready(EthereumWallet(rpc: rpc, explorer: explorer));
      await tick(w, blocks: 0);
      await notificationsFromNow(w);

      rpc.balanceValue -= _oneEth;
      await tick(w);
      await w.notifyNewIncomingTxs();
      expect(announced, isEmpty);
      expect(explorer.endpoints, ['transactions'], reason: 'nothing to explain');
    });

    test('a refund to us inside our own transaction is kept', () async {
      rpc.balanceValue = _oneEth * BigInt.two;
      final w = await ready(EthereumWallet(rpc: rpc, explorer: explorer));
      await tick(w, blocks: 0);
      final send = await w.createTx(_theirs, _oneEth ~/ BigInt.two, false) as EthereumPendingTx;
      await w.commitTx(send, _theirs);

      // Mined; the contract it called paid something back in the same
      // transaction.
      rpc.nonceValue += 1;
      explorer.internalTransfers = [
        paidToMe(rpc.blockNumberValue + 1, hash: send.txHash, index: 0),
      ];
      await tick(w);

      expect(explorer.endpoints, contains('internal-transactions'));
      expect(
        w.txHistory.where((t) => t.direction == txDirectionIncoming && t.hash == send.txHash),
        hasLength(1),
      );
    });

    test('reopened after a background run, the app does not announce its payment again', () async {
      final app = await ready(EthereumWallet(rpc: rpc, explorer: explorer), withExplorer: false);
      await tick(app, blocks: 0);
      await app.prepareViewOnly();
      await notificationsFromNow(app);

      rpc.balanceValue += _oneEth;
      final run = EthereumWallet(rpc: rpc, explorer: explorer)..markUnattended();
      addTearDown(run.dispose);
      await run.openViewOnly();
      run.setConnection(address: 'https://rpc.example.com', proxyPort: '', useTor: false);
      await run.connectToDaemon();
      await tick(run);
      await run.notifyNewIncomingTxs();
      expect(announced, hasLength(1));

      // The app takes the wallets back: it opens them again.
      await app.openExisting(password: _password);
      await tick(app);
      await app.notifyNewIncomingTxs();
      expect(announced, hasLength(1));
    });

    test('an unattended run compares with what the app last saw', () async {
      final app = await ready(EthereumWallet(rpc: rpc, explorer: explorer));
      await tick(app, blocks: 0);
      await app.prepareViewOnly();
      await notificationsFromNow(app);

      // The app is gone; a payment arrives; a background run checks.
      rpc.balanceValue += _oneEth;
      explorer.transfers = [paidToMe(rpc.blockNumberValue + 3)];
      final run = EthereumWallet(rpc: rpc, explorer: explorer)..markUnattended();
      addTearDown(run.dispose);
      expect(await run.openViewOnly(), isTrue);
      run.setConnection(address: 'https://rpc.example.com', proxyPort: '', useTor: false);
      run.setExplorerConnection(address: 'eth.blockscout.example', proxyPort: '', useTor: false);
      await run.connectToDaemon();
      await tick(run, blocks: 3);
      await run.notifyNewIncomingTxs();

      expect(announced.map((t) => t.hash), ['0xpaid']);
    });
  });

  group('a token', () {
    late DaiWallet dai;

    EthTransferLog transfer({
      required int block,
      String hash = '0xt1',
      int logIndex = 0,
      String from = _theirs,
      String to = _me,
      BigInt? value,
    }) => EthTransferLog(
      txHash: hash,
      logIndex: logIndex,
      blockNumber: block,
      token: _dai,
      from: from,
      to: to,
      value: value ?? _oneEth,
    );

    setUp(() async {
      rpc.ethCallValue = _hex(_oneEth * BigInt.from(5));
      dai = await ready(DaiWallet(rpc: rpc, explorer: explorer));
      await tick(dai, blocks: 0);
    });

    test('transfers come from its logs, two in one transaction kept apart', () async {
      final head = rpc.blockNumberValue;
      rpc.logs.addAll([
        transfer(block: head + 1, hash: '0xab', logIndex: 3),
        transfer(block: head + 1, hash: '0xab', logIndex: 7, value: BigInt.two),
        transfer(block: head + 2, hash: '0xcd', from: _me, to: _theirs),
      ]);
      await tick(dai, blocks: 2);

      final byDirection = {
        for (final d in [txDirectionIncoming, txDirectionOutgoing])
          d: dai.txHistory.where((t) => t.direction == d).length,
      };
      expect(byDirection, {txDirectionIncoming: 2, txDirectionOutgoing: 1});
      await dai.loadTotalBalance();
      expect(dai.totalBalanceBaseUnits, _oneEth * BigInt.from(5));
      expect(explorer.endpoints, ['token-transfers'], reason: 'the session history read only');
    });

    test('each block is read once, plus a short recheck before the cursor', () async {
      final start = rpc.blockNumberValue;
      await tick(dai, blocks: 4);
      await tick(dai, blocks: 4);
      expect(rpc.logRanges.skip(1).toList(), [
        // Never before the first block the wallet read: earlier is the
        // explorer's.
        (from: start, to: start + 4),
        (from: start + 2, to: start + 8),
      ]);
    });

    test('a transfer a reorganization dropped leaves the history', () async {
      final head = rpc.blockNumberValue;
      rpc.logs.add(transfer(block: head + 1));
      await tick(dai);
      expect(dai.txHistory, hasLength(1));

      rpc.logs.clear();
      await tick(dai);
      expect(dai.txHistory, isEmpty);
    });

    test('our own send is listed once, not again from its log', () async {
      rpc.balanceValue = _oneEth;
      await tick(dai, blocks: 0);
      final tx = await dai.createTx(_theirs, _oneEth, false) as EthereumPendingTx;
      await dai.commitTx(tx, _theirs);

      rpc.logs.add(
        transfer(block: rpc.blockNumberValue + 1, hash: tx.txHash, from: _me, to: _theirs),
      );
      await tick(dai);
      expect(
        dai.txHistory.where((t) => t.hash.toLowerCase() == tx.txHash.toLowerCase()),
        hasLength(1),
      );
    });

    test('a node that refuses wide ranges is asked narrower, and that is remembered', () async {
      rpc.maxLogRange = 100;
      await tick(dai, blocks: 500);
      final ranges = rpc.logRanges.skip(1).map((r) => r.to - r.from + 1).toList();
      // Refused once, then a tenth of what was asked for, not of the widest.
      expect(ranges.take(3), [501, 50, 50]);
      expect(ranges.skip(1), everyElement(lessThanOrEqualTo(50)));
      expect(rpc.logRanges.last.to, rpc.blockNumberValue, reason: 'all read');

      rpc.logRanges.clear();
      await tick(dai, blocks: 80);
      expect(rpc.logRanges.first.to - rpc.logRanges.first.from + 1, 50, reason: 'remembered');
    });

    test('range refusals are told from rate limits, by the words providers use', () {
      bool refusal(String message, {int? code}) => Erc20ChainWallet.isRangeRefusal(
        EthereumRpcException(message, fromNode: true, code: code),
      );
      for (final range in [
        'query returned more than 10000 results',
        'eth_getLogs is limited to a 10,000 range',
        'eth_getLogs and eth_newFilter are limited to a 10,000 blocks range',
        'block range is too wide',
        'exceed maximum block range: 1000',
        'Block range limit exceeded',
        'Log response size exceeded. You can make eth_getLogs requests with up to a 2K block range',
        'ranges over 10000 blocks are not supported on freetier',
      ]) {
        expect(refusal(range), isTrue, reason: range);
      }
      for (final other in [
        'Too Many Requests',
        'limit exceeded',
        'daily request count exceeded, request rate limited',
        'rate limit exceeded',
        'exceeded the quota usage',
        'header not found',
      ]) {
        expect(refusal(other), isFalse, reason: other);
      }
      expect(
        Erc20ChainWallet.isRangeRefusal(EthereumRpcException('block range is too wide')),
        isFalse,
        reason: 'not from the node: nothing reached it',
      );
    });

    test('a rate limit is not a range refusal: nothing narrows, nothing is skipped', () async {
      final start = rpc.blockNumberValue;
      rpc.logsError = EthereumRpcException('rate limit exceeded', fromNode: true, code: -32005);
      await tick(dai, blocks: 5);
      rpc.logsError = null;
      rpc.logRanges.clear();
      await tick(dai, blocks: 5);
      expect(rpc.logRanges.single, (from: start, to: start + 10), reason: 'from where it was');
    });

    test('the balance is asked for at the latest block only', () async {
      rpc.maxLogRange = 100;
      rpc.logRanges.clear();
      rpc.balanceAsked.clear();
      // Far behind: one refresh does not reach the head.
      await tick(dai, blocks: 5000);
      final head = rpc.blockNumberValue;
      for (var i = 0; i < rpc.logRanges.length; i++) {
        expect(
          rpc.balanceAsked[i],
          rpc.logRanges[i].to == head,
          reason: 'no balance at an old block',
        );
      }
      expect(rpc.logRanges.last.to, lessThan(head), reason: 'still catching up');
      expect(rpc.countOf('ethCall'), 1, reason: 'so once at the latest block, apart');
    });

    test("an unattended run's reads reach the history at the next session", () async {
      dai.setCachePassword(_password);
      await tick(dai, blocks: 0);
      await dai.prepareViewOnly();
      await notificationsFromNow(dai);

      final paidAt = rpc.blockNumberValue + 3;
      rpc.logs.add(transfer(block: paidAt, hash: '0xwhileaway'));
      final run = DaiWallet(rpc: rpc, explorer: explorer)..markUnattended();
      addTearDown(run.dispose);
      await run.openViewOnly();
      run.setConnection(address: 'https://rpc.example.com', proxyPort: '', useTor: false);
      await run.connectToDaemon();
      await tick(run, blocks: 5);
      await run.notifyNewIncomingTxs();
      expect(announced.map((t) => t.hash), ['0xwhileaway']);

      // The run could not save its history; the app reads those blocks again.
      await tick(dai);
      expect(dai.txHistory.map((t) => t.hash), contains('0xwhileaway'));
      await dai.notifyNewIncomingTxs();
      expect(announced, hasLength(1), reason: 'announced once');
    });

    test('the cursor is saved in one entry with the records it covers', () async {
      dai.setCachePassword(_password);
      final head = rpc.blockNumberValue;
      rpc.logs.add(transfer(block: head + 1, hash: '0xsaved'));
      await tick(dai);
      await dai.persistWalletSnapshot();
      await dai.persistCache();

      // Read further, then the cache is saved by a path that saves no snapshot
      // (closing, locking, a backup): what it holds is still the pair above.
      // Far enough on that the recheck window alone would not find it again.
      rpc.logs.add(transfer(block: head + 5, hash: '0xunsaved'));
      await tick(dai, blocks: 10);
      await dai.persistCache();

      final again = DaiWallet(rpc: rpc, explorer: explorer);
      addTearDown(again.dispose);
      await again.openExisting(password: _password);
      again.setCachePassword(_password);
      await again.loadCache();
      await again.loadPersistedSnapshot();
      again.setConnection(address: 'https://rpc.example.com', proxyPort: '', useTor: false);
      await again.connectToDaemon();
      await tick(again, blocks: 0);

      expect(again.txHistory.map((t) => t.hash).toSet(), {'0xsaved', '0xunsaved'});
    });

    test('the keystore is not written on every refresh', () async {
      final key = WalletAppConfig.instance.prefKeyNamer(dai.coinSymbol, 'tokenWatch');
      final before = secrets.writes[key] ?? 0;
      for (var i = 0; i < 5; i++) {
        await tick(dai);
      }
      expect((secrets.writes[key] ?? 0) - before, 0, reason: 'nothing new, and not yet due');

      rpc.logs.add(transfer(block: rpc.blockNumberValue + 1));
      await tick(dai);
      expect((secrets.writes[key] ?? 0) - before, 1, reason: 'a transfer: written at once');
    });

    test('an unreadable keystore skips a refresh and loses nothing', () async {
      await dai.openExisting(password: _password);
      secrets.unreadable = true;
      final head = rpc.blockNumberValue;
      rpc.logs.add(transfer(block: head + 2, hash: '0xlater'));
      rpc.logRanges.clear();
      await tick(dai, blocks: 3);
      expect(rpc.logRanges, isEmpty, reason: 'skipped, not started over from the head');

      secrets.unreadable = false;
      await tick(dai);
      expect(dai.txHistory.map((t) => t.hash), contains('0xlater'));
    });

    test('a node that serves no logs: the explorer stands in', () async {
      rpc.maxLogRange = 0;
      await tick(dai);
      expect(explorer.endpoints, ['token-transfers'], reason: 'one refusal is not enough');
      await tick(dai);
      expect(explorer.endpoints, ['token-transfers', 'token-transfers']);
      rpc.logRanges.clear();
      await tick(dai);
      expect(rpc.logRanges, isEmpty, reason: 'not asked again for a day');
      expect(explorer.endpoints, hasLength(3));
    });

    test('an unattended run announces a transfer the logs show', () async {
      await dai.prepareViewOnly();
      await notificationsFromNow(dai);
      final run = DaiWallet(rpc: rpc, explorer: explorer)..markUnattended();
      addTearDown(run.dispose);
      expect(await run.openViewOnly(), isTrue);
      run.setConnection(address: 'https://rpc.example.com', proxyPort: '', useTor: false);
      await run.connectToDaemon();

      rpc.logs.add(transfer(block: rpc.blockNumberValue + 2, hash: '0xnew'));
      await tick(run, blocks: 2);
      await run.notifyNewIncomingTxs();
      expect(announced.map((t) => t.hash), ['0xnew']);
    });
  });
}
