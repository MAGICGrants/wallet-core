import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_domain/testing.dart';
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_infra/testing.dart';
import 'package:wallet_infra/wallet_infra.dart';
import 'package:wallet_monero/wallet_monero.dart';

/// The subaddress family. Both apps implement this, but only the persistence
/// half had landed here, so the probes that talk to the light-wallet server
/// were missing entirely.
///
/// Two things make this sensitive. The request carries the **private view key**,
/// so where it may and may not go is a privacy property. And handing out a
/// subaddress the server never provisioned means the payment arrives and is
/// never reported.

/// An incoming transaction that consumed subaddress [index] on account 0.
NativeTxInfo _received({
  required String hash,
  required int index,
  int account = 0,
  int height = 3000000,
  int timestamp = 1700000000,
  int direction = txDirectionIncoming,
}) => NativeTxInfo(
  direction: direction,
  hash: hash,
  amount: BigInt.from(1500000000000),
  fee: BigInt.zero,
  timestamp: timestamp,
  blockHeight: height,
  confirmations: 10,
  subaddrAccount: account,
  subaddrIndex: '$index',
  isPending: false,
  isFailed: false,
  paymentId: '',
  // Incoming: the backend has no key for a transaction it did not sign.
  txKey: '',
);

/// A backend whose address depends on the index, so the primary and subaddress
/// N are distinguishable outcomes.
class _IndexedAddressBackend extends FakeMoneroBackend {
  @override
  Future<String> address(NativeHandle wallet, {int accountIndex = 0, int addressIndex = 0}) async {
    await super.address(wallet, accountIndex: accountIndex, addressIndex: addressIndex);
    // Index 0 of account 0 is the primary address; anything else is a subaddress.
    return addressIndex == 0 ? '4${'0' * 94}' : '8${'$addressIndex' * 94}';
  }
}

/// One that has no address to be paid to past the last subaddress, nor for
/// [broken], and scans for those it gave out, as the oxide backend.
class _LimitedBackend extends _IndexedAddressBackend {
  int? broken;
  bool namesPayments = true;
  int _highest = 0;

  /// The last subaddress it scans for.
  int get scansTo =>
      min(_highest + MoneroConsts.subaddressLookahead, MoneroConsts.maxSubaddressIndex);

  @override
  Future<String> address(NativeHandle wallet, {int accountIndex = 0, int addressIndex = 0}) {
    if (addressIndex > MoneroConsts.maxSubaddressIndex || addressIndex == broken) {
      throw StateError('no address at $addressIndex');
    }
    _highest = max(_highest, addressIndex);
    return super.address(wallet, accountIndex: accountIndex, addressIndex: addressIndex);
  }

  @override
  Future<String> paidAddress(
    NativeHandle wallet, {
    int accountIndex = 0,
    int addressIndex = 0,
  }) async {
    if (!namesPayments) return '';
    if (addressIndex <= scansTo) {
      return address(wallet, accountIndex: accountIndex, addressIndex: addressIndex);
    }
    return super.address(wallet, accountIndex: accountIndex, addressIndex: addressIndex);
  }
}

void main() {
  setUpAll(() => MoneroSeedCodec.current = const RecordedSeedCodec());
  tearDownAll(() => MoneroSeedCodec.current = null);

  late Directory tmp;
  late FakeMoneroBackend backend;
  late MoneroWallet wallet;
  late MemoryLogSink logs;

  /// URLs and bodies the unproxied POST path was handed.
  late List<({Uri url, String body})> posts;
  late int postStatus;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('monero_subaddress');
    SharedPreferencesService.store = MemoryPreferenceStore();
    WalletSecrets.store = MemorySecretStore();
    WalletAppConfig.install(WalletAppConfig.spice, directories: FixedDirectories(tmp));
    // Stands in for the packaged CA bundle, which needs a Flutter binding to load.
    useTestCaBundle();
    logs = MemoryLogSink();
    WalletLog.sink = logs;
    WalletLog.isLoggingOn = () async => true;

    backend = FakeMoneroBackend();
    wallet = MoneroWallet(backend: backend);

    posts = [];
    postStatus = 200;
    wallet.postJson = (url, body) async {
      posts.add((url: url, body: body));
      return postStatus;
    };
  });

  tearDown(() {
    wallet.dispose();
    WalletAppConfig.resetForTesting();
    CaBundle.resetForTesting();
    SharedPreferencesService.resetForTesting();
    WalletSecrets.resetForTesting();
    TorSettingsService.sharedInstance.resetForTesting();
    WalletLog.resetForTesting();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  /// Defaults to a **loopback** LWS server; a self-hosted `monero-lws`, which
  /// is a real configuration and one where plaintext HTTP is genuinely fine
  /// (loopback is confidential, so the derived scheme stays http).
  ///
  /// It used to default to `lws.example.com:18090`, a routable host, which the
  /// wallet now forces to https. Leaving it there would have made most of this
  /// file assert against an https request, and, before the scheme was derived,
  /// turned the three "wrong route" tests below vacuous by tripping the
  /// confidentiality throw before ever reaching the Tor and proxy logic they
  /// exist to pin.
  void connect({
    String type = 'lws',
    String proxyPort = '',
    bool useTor = false,
    String address = '127.0.0.1:18090',
  }) => wallet.setConnection(
    address: address,
    proxyPort: proxyPort,
    useTor: useTor,
    connectionType: type,
  );

  Future<void> openWallet({String type = 'lws'}) async {
    connect(type: type);
    backend.existingWalletPaths.add(await wallet.resolveWalletPath());
    await wallet.openExisting(password: 'pw');
  }

  Future<String> logged() async {
    await Future<void>.delayed(Duration.zero);
    return logs.records.map((r) => r.line).join('\n');
  }

  group('loadSubaddressSupport', () {
    test('a node needs no probe — it scans locally', () async {
      await openWallet(type: 'node');
      await wallet.loadSubaddressSupport();

      expect(wallet.serverSupportsSubaddresses, isTrue);
      expect(posts, isEmpty, reason: 'no view key leaves the device for a node');
    });

    test('an LWS server is asked, and a 200 means yes', () async {
      await openWallet();
      await wallet.loadSubaddressSupport();

      expect(wallet.serverSupportsSubaddresses, isTrue);
      expect(posts.single.url.toString(), 'http://127.0.0.1:18090/upsert_subaddrs');
      expect(posts.single.body, contains('"get_all":false'));
    });

    test('a server that refuses is recorded as unsupported', () async {
      await openWallet();
      postStatus = 500;
      await wallet.loadSubaddressSupport();

      expect(wallet.serverSupportsSubaddresses, isFalse);
    });

    test('the answer is persisted, so a reopen does not re-probe', () async {
      await openWallet();
      await wallet.loadSubaddressSupport();

      final reopened = MoneroWallet(backend: backend);
      addTearDown(reopened.dispose);
      await reopened.loadPersistedSubaddressState();
      expect(reopened.serverSupportsSubaddresses, isTrue);
    });

    test('a routable host derives https', () async {
      // No SSL toggle: a routable host forces https on its own.
      wallet.setConnection(address: 'lws.example.com:18090', proxyPort: '', useTor: false);
      backend.existingWalletPaths.add(await wallet.resolveWalletPath());
      await wallet.openExisting(password: 'pw');
      await wallet.loadSubaddressSupport();

      expect(posts.single.url.scheme, 'https');
    });

    test('a probe failure leaves the flag alone rather than throwing', () async {
      await openWallet();
      wallet.postJson = (url, body) async => throw const SocketException('refused');

      await expectLater(wallet.loadSubaddressSupport(), completes);
      expect(wallet.serverSupportsSubaddresses, isNull);
    });
  });

  group('loadUnusedSubaddressIndex', () {
    test('starts at 1 — index 0 is the primary address', () async {
      await openWallet();
      await wallet.loadUnusedSubaddressIndex();
      expect(wallet.unusedSubaddressIndex, 1);
    });

    test('goes one past the highest index received on, never into a gap', () async {
      backend.transactions = [
        _received(hash: 'a', index: 1),
        _received(hash: 'b', index: 2),
        _received(hash: 'c', index: 4),
      ];
      await openWallet();
      await wallet.refreshTxHistory();
      await wallet.loadUnusedSubaddressIndex();

      // 3 was never paid, but that does not make it unused: it may have been
      // handed out. Only the index after the highest used is known to be new.
      expect(wallet.unusedSubaddressIndex, 5);
    });

    test('a restored wallet with gaps starts after the highest used, not at 1', () async {
      // Nothing saved yet, as on a fresh restore: the history alone decides.
      backend.transactions = [_received(hash: 'a', index: 3)];
      await openWallet(type: 'node');
      await wallet.refreshTxHistory();
      await wallet.loadUnusedSubaddressIndex();

      expect(wallet.unusedSubaddressIndex, 4);
    });

    for (final type in ['node', 'lws']) {
      test('a payment on the index shown moves it on, with unused ones below ($type)', () async {
        // A wallet left on index 3 with 1 and 2 never used: the state a wallet
        // created after deleting another was left in, before the deleted
        // wallet's history stopped carrying over. 3 is then paid.
        await openWallet(type: type);
        await wallet.setServerSupportsSubaddresses(true);
        await wallet.setUnusedSubaddressIndex(3, isSupported: true);
        expect(wallet.unusedSubaddress?.index, 3);

        backend.transactions = [_received(hash: 'paid-3', index: 3)];
        await wallet.refreshTxHistory();
        await wallet.loadUnusedSubaddressIndex();

        expect(wallet.unusedSubaddressIndex, 4);
        expect(wallet.unusedSubaddress?.index, 4);
      });
    }

    test('a history read that did not grow still moves a stale index on', () async {
      // An upgraded wallet: the history saved last run already lists two
      // payments on 3, and the saved index is still 3. Reading the same two
      // again is no growth, but the index must still move past them.
      await openWallet();
      await wallet.setServerSupportsSubaddresses(true);
      backend.transactions = [
        _received(hash: 'paid-3a', index: 3),
        _received(hash: 'paid-3b', index: 3, timestamp: 1700000100),
      ];
      await wallet.loadTxHistory();
      await wallet.setUnusedSubaddressIndex(3, isSupported: true);
      expect(wallet.txHistory, hasLength(2));

      await wallet.loadTxHistory();

      expect(wallet.unusedSubaddressIndex, 4);
      expect(wallet.unusedSubaddress?.index, 4);
    });

    test('the saved history counts while the server has not answered', () async {
      // At startup the light-wallet server may not have answered yet, so the
      // wallet's own read is empty; the history saved last run still says 3
      // was paid.
      await openWallet();
      await wallet.setServerSupportsSubaddresses(true);
      backend.transactions = [_received(hash: 'paid-3', index: 3)];
      await wallet.loadTxHistory();
      await wallet.setUnusedSubaddressIndex(3, isSupported: true);

      backend.transactions = [];
      await wallet.load();

      expect(wallet.txHistory, hasLength(1), reason: 'an empty read keeps the saved list');
      expect(wallet.unusedSubaddressIndex, 4);
    });

    test('a failed probe is tried again on the next history read', () async {
      await openWallet();
      await wallet.setServerSupportsSubaddresses(true);
      await wallet.setUnusedSubaddressIndex(3, isSupported: true);
      backend.transactions = [_received(hash: 'paid-3', index: 3)];

      // Tor not up yet, say: the probe for 4 cannot be sent.
      wallet.postJson = (url, body) async => throw const SocketException('not yet');
      await wallet.loadTxHistory();
      expect(wallet.unusedSubaddressIndex, 3);

      wallet.postJson = (url, body) async {
        posts.add((url: url, body: body));
        return 200;
      };
      await wallet.loadTxHistory();

      expect(wallet.unusedSubaddressIndex, 4);
      expect(posts, hasLength(1));
    });

    test('an outgoing spend from a subaddress counts it as used', () async {
      backend.transactions = [_received(hash: 'spend', index: 2, direction: txDirectionOutgoing)];
      await openWallet(type: 'node');
      await wallet.refreshTxHistory();
      await wallet.loadUnusedSubaddressIndex();

      expect(wallet.unusedSubaddressIndex, 3);
    });

    test('a coinbase payout to the primary address consumes no subaddress', () async {
      // p2pool pays index 0, because a coinbase output has to pay a standard
      // address; it cannot pay a subaddress at all. So a mining wallet's history
      // fills with index-0 receipts, and none of them may push the fresh-address
      // walk along: a miner who received a hundred payouts would otherwise be
      // handed subaddress 101 and have ninety-nine provisioned for nothing.
      backend.transactions = [
        _received(hash: 'p2pool-1', index: 0),
        _received(hash: 'p2pool-2', index: 0),
      ];
      await openWallet();
      await wallet.refreshTxHistory();
      await wallet.loadUnusedSubaddressIndex();

      expect(wallet.unusedSubaddressIndex, 1);
    });

    test('only account 0 counts', () async {
      backend.transactions = [_received(hash: 'a', index: 1, account: 7)];
      await openWallet();
      await wallet.refreshTxHistory();
      await wallet.loadUnusedSubaddressIndex();

      expect(wallet.unusedSubaddressIndex, 1);
    });

    test('switching to a node clears a stale not-supported flag', () async {
      // An LWS that has run out of subaddresses persists isSupported: false. The
      // index is shared across both modes, so after the switch it often has not
      // moved -- and the unchanged-index early return must not be allowed to
      // carry that false into node mode, or the receive screen warns about a
      // subaddress limit that only a light-wallet server can have.
      await openWallet();
      wallet.postJson = (url, body) async => throw const SocketException('out of subaddresses');
      await wallet.loadUnusedSubaddressIndex();
      await wallet.setUnusedSubaddressIndex(1, isSupported: false);
      expect(wallet.unusedSubaddressIndexIsSupported, isFalse);

      await openWallet(type: 'node');
      await wallet.loadUnusedSubaddressIndex();

      expect(
        wallet.unusedSubaddressIndexIsSupported,
        isTrue,
        reason: 'a node has no subaddress limit',
      );
      expect(wallet.unusedSubaddressIndex, 1, reason: 'the index itself is unchanged');
    });

    test('an unchanged index does not re-probe the server', () async {
      await openWallet();
      await wallet.loadUnusedSubaddressIndex();
      expect(posts, hasLength(1));

      await wallet.loadUnusedSubaddressIndex();
      expect(posts, hasLength(1), reason: 'the probe carries the view key; do not repeat it');
    });

    test('a node provisions nothing, so no probe and always supported', () async {
      await openWallet(type: 'node');
      await wallet.loadUnusedSubaddressIndex();

      expect(wallet.unusedSubaddressIndex, 1);
      expect(wallet.unusedSubaddressIndexIsSupported, isTrue);
      expect(posts, isEmpty);
    });

    test('a new transaction re-derives the index', () async {
      await openWallet();
      await wallet.loadUnusedSubaddressIndex();
      expect(wallet.unusedSubaddressIndex, 1);

      // Someone pays into index 1; the wallet must stop handing it out.
      backend.transactions = [_received(hash: 'a', index: 1)];
      await wallet.loadTxHistory();

      expect(wallet.unusedSubaddressIndex, 2);
    });

    test('does not regress the index on an incomplete history (LWS→node switch)', () async {
      // The index pref is shared across modes. LWS had walked it to 6; the node
      // it just switched to has not synced its history yet, so it reads empty.
      await openWallet(type: 'node');
      await wallet.setUnusedSubaddressIndex(6, isSupported: true);
      expect(wallet.unusedSubaddressIndex, 6);

      backend.transactions = [];
      await wallet.refreshTxHistory();
      await wallet.loadUnusedSubaddressIndex();

      // Regressing to 1 would hand out an already-used address until restart.
      expect(wallet.unusedSubaddressIndex, 6);
    });

    test('a deleted wallet\'s history does not carry into the next wallet', () async {
      // The app keeps one MoneroWallet for its whole run, so creating or
      // restoring after a delete reuses it. In node mode load() derives the
      // index before the new wallet has synced, so before its history is first
      // read. The deleted wallet's transactions were still cached, the new
      // wallet took that wallet's next index, and the never-regress rule above
      // then kept it through any rescan.
      await openWallet(type: 'node');
      backend.transactions = [for (var i = 1; i <= 5; i++) _received(hash: 'old$i', index: i)];
      await wallet.refreshTxHistory();
      await wallet.loadUnusedSubaddressIndex();
      expect(wallet.unusedSubaddressIndex, 6);

      await wallet.delete();

      // A different wallet, restored in node mode and not yet synced.
      backend.transactions = [];
      backend.synchronizedValue = false;
      connect(type: 'node');
      await wallet.restoreFromSeed(
        seed: const Bip39Seed(
          'abandon abandon abandon abandon abandon abandon '
          'abandon abandon abandon abandon abandon about',
        ),
        from: const RestorePoint.height(2800000),
        password: 'pw',
      );
      await wallet.load();

      expect(wallet.unusedSubaddressIndex, 1);
    });
  });

  group('an index there is no address for', () {
    const last = MoneroConsts.maxSubaddressIndex;
    const key = 'xmr_unusedSubaddressIndex';
    final primary = '4${'0' * 94}';
    late _LimitedBackend limited;

    setUp(() {
      wallet.dispose();
      backend = limited = _LimitedBackend();
      wallet = MoneroWallet(backend: backend)..postJson = (_, _) async => 200;
    });

    Future<int?> saved() => SharedPreferencesService.get<int>(key);

    for (final type in ['node', 'lws']) {
      test('does not keep the wallet from opening, and is picked again ($type)', () async {
        for (final index in [last + 1, last + 2, 1 << 40, -3]) {
          await SharedPreferencesService.set<int>(key, index);
          await SharedPreferencesService.set<bool>('xmr_serverSupportsSubaddresses', true);
          await SharedPreferencesService.set<bool>('xmr_unusedSubaddressIndexIsSupported', true);

          await openWallet(type: type);
          expect(wallet.isLoaded, isTrue, reason: '$index');
          expect(wallet.getReceiveAddress(), primary, reason: '$index');

          backend.transactions = [_received(hash: 'a', index: 7)];
          await wallet.loadTxHistory();
          expect(wallet.unusedSubaddress?.index, 8, reason: '$index');
          expect(await saved(), 8, reason: '$index');

          await wallet.setUnusedSubaddressIndex(null);
          await wallet.close();
        }
      });

      test('a payment far ahead is no reason to hand out the one after it ($type)', () async {
        // Whoever has the view key can pay to any subaddress. A wallet restored
        // from the phrase would not look for payments that far ahead.
        backend.transactions = [
          _received(hash: 'ours', index: 4),
          _received(hash: 'far', index: last),
          _received(hash: 'farther', index: 5 + MoneroConsts.subaddressLookahead + 1),
        ];
        await openWallet(type: type);
        await wallet.loadTxHistory();
        expect(wallet.unusedSubaddressIndex, 5);
      });

      test('a restored wallet catches up with a dense history ($type)', () async {
        // Newest first, and each within what a restore looks ahead.
        backend.transactions = [
          for (final index in [720, 530, 340, 150]) _received(hash: '$index', index: index),
        ];
        await openWallet(type: type);
        await wallet.loadTxHistory();
        expect(wallet.unusedSubaddressIndex, 721);
      });

      test('after the last subaddress, that one is shown as a used one ($type)', () async {
        await openWallet(type: type);
        await wallet.setServerSupportsSubaddresses(true);
        await wallet.setUnusedSubaddressIndex(last, isSupported: true);
        expect(wallet.unusedSubaddress?.index, last);

        backend.transactions = [
          _received(hash: 'last', index: last),
          // An earlier version could find one there.
          _received(hash: 'beyond', index: last + 150),
        ];
        await wallet.loadTxHistory();
        expect(wallet.unusedSubaddress?.index, last);
        expect(wallet.unusedSubaddressIndexIsSupported, isFalse);

        // And at the next start.
        await wallet.close();
        await openWallet(type: type);
        expect(wallet.unusedSubaddress?.index, last);
        await wallet.loadTxHistory();
        expect(wallet.unusedSubaddress?.index, last);
        expect(wallet.unusedSubaddressIndexIsSupported, isFalse);
      });
    }

    /// The history read once the wallet is synced: all there is.
    Future<void> sync(List<NativeTxInfo> history) async {
      backend.transactions = history;
      backend.synchronizedValue = true;
      await wallet.load();
      // Node mode reads how far its scan is in a poll.
      await wallet.pollSyncStatus();
      expect((wallet.isSynced, wallet.isConnected), (true, true));
    }

    Future<void> changeServer({String type = 'lws'}) async {
      await wallet.close();
      backend.synchronizedValue = false;
      await openWallet(type: type);
      await wallet.setServerSupportsSubaddresses(true);
    }

    final farPayments = [for (var i = 200; i <= last; i += 200) _received(hash: 'far$i', index: i)];

    for (final type in ['node', 'lws']) {
      test('an index that one list moved far on comes back with the next ($type)', () async {
        // Each within the lookahead of the one before, as no wallet was ever paid.
        await openWallet();
        await sync([_received(hash: 'ours', index: 4), ...farPayments]);
        expect(wallet.unusedSubaddress?.index, last);

        await changeServer(type: type);
        await sync([_received(hash: 'ours', index: 4)]);
        expect(wallet.unusedSubaddress?.index, 5);
      });

      test('nor is one address shown for every payment from then on ($type)', () async {
        await openWallet();
        await sync(farPayments);
        await changeServer(type: type);
        final shown = <int>[];
        for (var i = 0; i < 3; i++) {
          final index = wallet.unusedSubaddress!.index;
          shown.add(index);
          await sync([_received(hash: 'p$i', index: index)]);
        }
        expect(shown, [last, 1, 2]);
      });

      test('an address that was shown is scanned for at the next server ($type)', () async {
        await openWallet();
        await wallet.setServerSupportsSubaddresses(true);
        // As the backend lists them: in no order of index.
        final listed = [_received(hash: 'ours', index: 4), ...farPayments]..shuffle(Random(7));
        final shown = <int>{};
        for (var read = 0; read < 3; read++) {
          await sync(listed);
          shown.add(wallet.unusedSubaddress!.index);
        }
        expect(shown, contains(last), reason: 'a used one, as there is none after it');
        await changeServer(type: type);
        await sync([_received(hash: 'ours', index: 4)]);
        expect(shown.where((index) => index > limited.scansTo), isEmpty);
      });

      test('an address the history names does not widen the scan ($type)', () async {
        await openWallet(type: type);
        await wallet.setServerSupportsSubaddresses(true);
        final listed = [_received(hash: 'ours', index: 4), _received(hash: 'far', index: 90000)];
        // The list of used addresses names those that the history has no name for.
        for (final named in [false, true]) {
          limited.namesPayments = named;
          await sync(listed);
          expect(wallet.txHistory.every((tx) => tx.recipients.isNotEmpty), named);
          limited.namesPayments = true;
          expect(await wallet.loadUsedReceiveAddresses(), hasLength(2));
          expect(limited.scansTo, 5 + MoneroConsts.subaddressLookahead);
        }
      });
    }

    test('an index a little further than the history knows of stays', () async {
      await openWallet(type: 'node');
      await wallet.setServerSupportsSubaddresses(true);
      await wallet.setUnusedSubaddressIndex(4 + MoneroConsts.subaddressLookahead);
      await sync([_received(hash: 'a', index: 4)]);
      expect(wallet.unusedSubaddress?.index, 4 + MoneroConsts.subaddressLookahead);
    });

    test('addresses that were each shown and paid are not shown again', () async {
      // The next server knows of no payment to a subaddress, as monero-lws does
      // not unless it is asked to scan them, and says that it is synced.
      await openWallet(type: 'node');
      await sync([for (var i = 1; i <= 300; i++) _received(hash: '$i', index: i)]);
      expect(wallet.unusedSubaddressIndex, 301);
      await changeServer();
      await sync([_received(hash: 'primary', index: 0)]);
      expect(wallet.unusedSubaddress?.index, 301);

      // Another wallet in its place starts from its own.
      await wallet.setAsideFiles('stamp');
      await changeServer(type: 'node');
      await sync([_received(hash: 'primary', index: 0)]);
      expect(wallet.unusedSubaddress?.index, 1);
    });

    test('is not saved', () async {
      await openWallet(type: 'node');
      await wallet.setServerSupportsSubaddresses(true);
      await wallet.setUnusedSubaddressIndex(3, isSupported: true);
      await expectLater(wallet.setUnusedSubaddressIndex(last + 1), throwsStateError);
      expect((await saved(), wallet.unusedSubaddress?.index), (3, 3));

      // A read of the history goes on without it.
      limited.broken = 4;
      backend.transactions = [_received(hash: 'a', index: 3)];
      await wallet.loadTxHistory();
      expect(wallet.txHistory, hasLength(1));
      expect((await saved(), wallet.unusedSubaddress?.index), (3, 3));
    });

    test('whatever the backend has against it, the primary address is shown', () async {
      await openWallet(type: 'node');
      await wallet.setServerSupportsSubaddresses(true);
      await wallet.setUnusedSubaddressIndex(3, isSupported: true);
      await wallet.close();
      limited.broken = 3;
      await openWallet(type: 'node');
      expect(wallet.isLoaded, isTrue);
      expect(wallet.getReceiveAddress(), primary);
    });
  });

  group('the receive address', () {
    test('is the subaddress the server provisioned', () async {
      backend.defaultAddress = '8${'s' * 94}';
      await openWallet();
      await wallet.loadSubaddressSupport();
      await wallet.loadUnusedSubaddressIndex();

      expect(wallet.getReceiveAddress(), backend.defaultAddress);
    });

    test('falls back one index when the server would not provision the next', () async {
      // The regression this file exists for. The wallet asks for index 3, the
      // server refuses, so the newest index it will actually scan is 2;
      // handing out 3 means the payment arrives and is never reported.
      backend.transactions = [_received(hash: 'a', index: 1), _received(hash: 'b', index: 2)];
      await openWallet();
      await wallet.refreshTxHistory();

      postStatus = 500;
      await wallet.loadSubaddressSupport();
      await wallet.loadUnusedSubaddressIndex();

      expect(wallet.unusedSubaddressIndex, 3);
      expect(wallet.unusedSubaddressIndexIsSupported, isFalse);
      expect(backend.addressIndexRequests.last, 2, reason: 'the highest index the server accepted');
    });

    test('falls back to the primary address when the server has no subaddresses', () async {
      await openWallet();
      postStatus = 500;
      await wallet.loadSubaddressSupport();
      await wallet.loadPrimaryAddress();

      expect(wallet.serverSupportsSubaddresses, isFalse);
      expect(wallet.getReceiveAddress(), wallet.getPrimaryAddress());
    });

    test('survives a reload with an unchanged index (cache is runtime-only)', () async {
      // The subaddress cache is not persisted; it was only filled inside
      // setUnusedSubaddressIndex, which loadUnusedSubaddressIndex skips when the
      // index is unchanged. So a fresh wallet object (an app restart) that loads
      // the same persisted index left getUnusedSubaddress null, a permanent
      // spinner on the receive screen. load() now refreshes the cache every time.
      backend.defaultAddress = '8${'s' * 94}';
      await openWallet();
      await wallet.load();
      expect(wallet.getUnusedSubaddress(), isNotNull);

      // A second wallet on the same prefs + backend: index reads back from prefs
      // (cache starts null) and loadUnusedSubaddressIndex early-returns.
      final reopened = MoneroWallet(backend: backend);
      reopened.postJson = (url, body) async => 200;
      addTearDown(reopened.dispose);
      reopened.setConnection(
        address: 'lws.example.com:18090',
        proxyPort: '',
        useTor: false,
        connectionType: 'lws',
      );
      await reopened.openExisting(password: 'pw');
      await reopened.load();

      expect(reopened.getUnusedSubaddress(), isNotNull);
    });
  });

  group('the view key does not leave by the wrong route', () {
    test('a Tor connection with no Tor available sends nothing', () async {
      await openWallet();
      await TorSettingsService.sharedInstance.save(torMode: TorMode.disabled);
      connect(useTor: true);

      // Fail closed. Falling back to clearnet here would hand the view key
      // (and with it every incoming transaction, forever) to a passive observer.
      await expectLater(wallet.isSubaddressSupported(1), throwsA(isA<Exception>()));
      expect(posts, isEmpty);
    });

    test('a custom SOCKS port is used instead of a direct request', () async {
      await openWallet();
      // A custom proxy port must be honoured, not bypassed.
      connect(proxyPort: '9050');

      // Nothing is listening on 9050, so the SOCKS attempt fails, which is the
      // point: it went to the proxy rather than around it.
      await expectLater(wallet.isSubaddressSupported(1), throwsA(anything));
      expect(posts, isEmpty);
    });

    test('a proxy port that is not a number is an error, not a direct request', () async {
      await openWallet();
      connect(proxyPort: 'not-a-port');

      await expectLater(wallet.isSubaddressSupported(1), throwsA(isA<Exception>()));
      expect(posts, isEmpty);
    });

    test('node mode refuses to send the view key at all', () async {
      await openWallet(type: 'node');
      // Handed an LWS-looking address while in node mode, which is the shape an
      // interrupted switch used to leave behind. A node-mode wallet has no
      // light-wallet server to log in to, so the mode is checked rather than
      // the address being trusted to match it.
      connect(type: 'node', address: 'lws.example.com:18090');

      await expectLater(wallet.isSubaddressSupported(1), throwsA(isA<StateError>()));
      expect(posts, isEmpty);
    });

    test('a wallet that is not open cannot probe', () async {
      connect();
      expect(wallet.isSubaddressSupported(1), throwsA(isA<StateError>()));
    });
  });

  group('the view key leaves only over a protected channel', () {
    // The fail-closed Tor logic above answers "is the IP hidden". These answer
    // "are the bytes protected". There is no `useSsl` toggle: the
    // scheme is derived from the host, so a routable host is forced to https and
    // the view key is never sent in the clear, while an onion or LAN host
    // (each already confidential) stays plaintext. These pin the derived scheme
    // on the direct path, which is the one the `postJson` seam records.
    //
    // For every host the derivation can judge, `requireConfidentialChannel` is
    // defence in depth against a future derivation bug. The exception is the one
    // thing a hostname cannot carry: the route. An onion is confidential only
    // inside Tor, so the gate is load-bearing for onion-without-Tor and nothing
    // else, which is why the route is threaded in rather than derived.

    test('a routable host is forced to https, never sent in the clear', () async {
      await openWallet();
      connect(address: 'lws.example.com:18090');

      expect(await wallet.isSubaddressSupported(1), isTrue);
      expect(posts.single.url.scheme, 'https');
    });

    test('an onion reached over Tor is used in the clear — the address is the key', () async {
      await openWallet();
      const v3 = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa234567';
      await TorSettingsService.sharedInstance.save(torMode: TorMode.disabled);
      connect(address: '$v3.onion:18090', useTor: true);

      // No Tor proxy is listening here, so this cannot reach the point of
      // sending. What it does prove is *which* refusal fires: the confidential
      // channel gate passed (an onion carried by Tor needs no TLS) and the
      // request stopped later, on the missing proxy. An InsecureChannelException
      // would mean the gate had rejected a legitimately protected route.
      await expectLater(
        wallet.isSubaddressSupported(1),
        throwsA(isNot(isA<InsecureChannelException>())),
      );
      expect(posts, isEmpty);
    });

    test('an onion with Tor off is refused before the key is read', () async {
      await openWallet();
      const v3 = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa234567';
      // The reachable bad state: global Tor disabled, so the connection form
      // forces useTor false, and an onion address saves anyway. The scheme
      // derivation leaves this on plaintext http, and before the route was
      // threaded into the gate the view key went out on an unproxied socket.
      connect(address: '$v3.onion:18090', useTor: false);

      await expectLater(wallet.isSubaddressSupported(1), throwsA(isA<InsecureChannelException>()));
      expect(posts, isEmpty, reason: 'the key must not reach a socket at all');
    });

    test('a LAN server is used in the clear', () async {
      await openWallet();
      connect(address: '192.168.1.50:18090');

      expect(await wallet.isSubaddressSupported(1), isTrue);
      expect(posts.single.url.scheme, 'http');
    });

    test('an LWS behind a path gets its requests under that path', () async {
      await openWallet();
      connect(address: '192.168.1.50:18090/wallet');

      expect(await wallet.isSubaddressSupported(1), isTrue);
      expect(posts.single.url.path, '/wallet/upsert_subaddrs');
    });

    test('a Tailscale user\'s LWS is sent the view key in the clear', () async {
      // Their tailnet is a network they control, reached over WireGuard.
      await openWallet();
      connect(address: '100.101.102.103:18090');

      expect(await wallet.isSubaddressSupported(1), isTrue);
      expect(posts.single.url.scheme, 'http');
      expect(posts.single.url.host, '100.101.102.103');
    });

    test('a routable host still loads without throwing out of the load path', () async {
      // Both callers catch, and the request now succeeds over https rather than
      // being refused, either way the load path completes.
      await openWallet();
      connect(address: 'lws.example.com:18090');

      await expectLater(wallet.loadSubaddressSupport(), completes);
      await expectLater(wallet.loadUnusedSubaddressIndex(), completes);
    });
  });

  group('the connect that logs in is gated too', () {
    // `upsert_subaddrs` is not the only request carrying the view key. The LWS
    // login after `init` carries it too, and it is the request that
    // establishes the session, so it is the *first* thing to reach a hostile
    // endpoint. An extra guard.
    //
    // `initCalls` is the seam these assert on: an `init` the backend never
    // recorded is a login that never happened, so the key never left. They
    // drive `connectToDaemonImpl` directly to reach the gate in isolation,
    // because the Tor cases would otherwise stop earlier on the missing proxy
    // in `_connectImpl` and prove nothing about the gate.
    const onion = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa234567.onion:18090';

    test('an onion LWS address with Tor off is refused before init', () async {
      await openWallet();
      // The reachable bad state, the same one the upsert gate faces: global
      // Tor is disabled, so the connection form forces useTor false and an
      // onion address saves anyway.
      connect(address: onion, useTor: false);

      await expectLater(
        wallet.connectToDaemonImpl(address: onion, proxyPort: ''),
        throwsA(isA<InsecureChannelException>()),
      );
      expect(backend.initCalls, isEmpty, reason: 'no login may be attempted at all');
    });

    test('the real entry point refuses earlier, at the shared route gate', () async {
      await openWallet();
      connect(address: onion, useTor: false);

      // `CryptoWallet` fails this closed before the coin is consulted, so the
      // app's path never reaches the gate above; it marks the connection broken
      // instead of throwing, which also stops the reconnect timer. Asserted
      // here so the two layers cannot silently swap roles: whichever fires, no
      // `init` may happen.
      await wallet.connectToDaemon();

      expect(backend.initCalls, isEmpty);
      expect(wallet.torRequirementBroken, isTrue);
      expect(wallet.isConnected, isFalse);
    });

    test('an onion LWS address carried by Tor is used in the clear', () async {
      await openWallet();
      connect(address: onion, useTor: true);

      await wallet.connectToDaemonImpl(address: onion, proxyPort: '9050');

      // Plaintext http to an onion is correct *inside* Tor; forcing TLS here
      // would only fail against the port onion services actually run.
      expect(backend.initCalls.single.daemonAddress, 'http://$onion');
      expect(backend.initCalls.single.useSsl, isFalse);
    });

    test('a routable LWS host is forced to https and passes the gate', () async {
      await openWallet();
      connect(address: 'lws.example.com:18090');

      await wallet.connectToDaemonImpl(address: 'lws.example.com:18090', proxyPort: '');

      expect(backend.initCalls.single.daemonAddress, 'https://lws.example.com:18090');
      expect(backend.initCalls.single.useSsl, isTrue);
    });

    test('a node is not refused by *this* gate — it carries no key', () async {
      await openWallet(type: 'node');
      connect(type: 'node', address: onion, useTor: false);

      // `lightWallet: false`, so there is no view key for this gate to protect,
      // and it stays out of the way. The node is not thereby allowed onto an
      // unrouted onion: the shared gate in `CryptoWallet` refuses that, which is
      // the test below.
      await wallet.connectToDaemonImpl(address: onion, proxyPort: '');

      expect(backend.initCalls.single.daemonAddress, 'http://$onion');
    });

    test('a node on an unrouted onion is still refused, by the shared gate', () async {
      await openWallet(type: 'node');
      connect(type: 'node', address: onion, useTor: false);

      await wallet.connectToDaemon();

      expect(backend.initCalls, isEmpty, reason: 'a node leaks the onion name too');
      expect(wallet.torRequirementBroken, isTrue);
    });

    test('an unrouted onion is refused at setup, before it can be saved', () async {
      await openWallet();

      await expectLater(
        wallet.testConnection(address: onion, proxyPort: '', useTor: false),
        throwsA(isA<Exception>()),
      );
    });

    test('the setup probe accepts an onion once Tor carries it', () async {
      await openWallet();
      await TorSettingsService.sharedInstance.save(torMode: TorMode.disabled);

      // Tor is off at the settings layer, so this cannot reach the point of
      // sending. What it pins is *which* refusal fires: the route gate passed
      // and the probe stopped later, on Tor being unavailable.
      await expectLater(
        wallet.testConnection(address: onion, proxyPort: '', useTor: true),
        throwsA(
          isA<Exception>().having((e) => e.toString(), 'message', contains('Tor is disabled')),
        ),
      );
    });
  });

  group('logging', () {
    test('names neither the view key nor the primary address', () async {
      backend.secretViewKeyValue = 'a-real-view-key-would-be-64-hex-chars';
      backend.defaultAddress = '4${'p' * 94}';
      await openWallet();
      await wallet.loadPrimaryAddress();
      await wallet.loadSubaddressSupport();

      final written = await logged();
      expect(written, isNotEmpty, reason: 'the assertions below would be vacuous');
      expect(written, isNot(contains(backend.secretViewKeyValue)));
      expect(written, isNot(contains(backend.defaultAddress)));
      // Still diagnosable: the endpoint is the user's own configuration, and the
      // index and status code are what a support thread actually needs.
      expect(written, contains('127.0.0.1:18090'));
      expect(written, contains('index 1'));
    });

    test('a reopen resolves the persisted subaddress before any connection', () async {
      // The index and the support flag are persisted; the resolved subaddress
      // is runtime-only. It used to be resolved only in the last step of
      // `load()`, which waits on the server: offline, the receive screen
      // spun forever. Deriving it needs only the open wallet, so the open does.
      final indexed = _IndexedAddressBackend();
      final first = MoneroWallet(backend: indexed);
      addTearDown(first.dispose);
      first.setConnection(address: '127.0.0.1:18090', proxyPort: '', useTor: false);
      indexed.existingWalletPaths.add(await first.resolveWalletPath());
      await first.openExisting(password: 'pw');
      await first.setServerSupportsSubaddresses(true);
      await first.setUnusedSubaddressIndex(3, isSupported: true);
      expect(first.getReceiveAddress(), startsWith('8'), reason: 'a real subaddress, once loaded');

      // A fresh session, with a server that never answers: `openExisting`
      // restores the persisted index and flag and resolves the address itself.
      final second = MoneroWallet(backend: indexed);
      addTearDown(second.dispose);
      second.postJson = (url, body) async => fail('the open must not contact the server');
      second.setConnection(address: '127.0.0.1:18090', proxyPort: '', useTor: false);
      await second.openExisting(password: 'pw');

      expect(second.serverSupportsSubaddresses, isTrue);
      expect(second.unusedSubaddress?.index, 3);
      expect(second.unusedSubaddress?.address, '8${'3' * 94}');
    });

    test('a server that will not provision index 1 offers no subaddress at all', () async {
      // The receive screen labels the QR with the raw `unusedSubaddressIndex`,
      // but the address it shows comes from `_effectiveSubaddressIndex`, which
      // subtracts one when the server refused to provision. At index 1 that is
      // index 0 -- and index 0 of account 0 is the primary address, by this
      // class's own definition: `loadPrimaryAddress` calls `address()` with
      // exactly those coordinates. So the screen says "Subaddress #1" over the
      // user's main address.
      await openWallet();
      await wallet.loadPrimaryAddress();
      await wallet.setServerSupportsSubaddresses(true);
      final primary = wallet.getPrimaryAddress();

      backend.addressIndexRequests.clear();
      await wallet.setUnusedSubaddressIndex(1, isSupported: false);

      expect(
        backend.addressIndexRequests,
        isNot(contains(0)),
        reason: 'index 0 of account 0 is the primary address; never cache it as a subaddress',
      );
      expect(wallet.unusedSubaddress, isNull, reason: 'there is no subaddress to hand out');
      expect(wallet.getUnusedSubaddress(), isNull);
      // The primary is still reachable, but only through the getter that says so.
      expect(wallet.getReceiveAddress(), primary);
    });

    test('the resolved index is reported, not the one the wallet was aiming for', () async {
      await openWallet();
      await wallet.setServerSupportsSubaddresses(true);
      backend.addressIndexRequests.clear();
      await wallet.setUnusedSubaddressIndex(3, isSupported: false);

      // Stepping back is deliberate -- the highest index the server did accept is
      // the newest one it will actually scan. What must not happen is the
      // heading reading #3 over it, so the pair reports the index it resolved.
      expect(backend.addressIndexRequests, contains(2));
      expect(wallet.unusedSubaddressIndex, 3, reason: 'still aiming for #3');
      expect(wallet.unusedSubaddress?.index, 2, reason: 'but the label must match the address');
    });

    test('the body sent to the server does carry the view key — only the log does not', () async {
      backend.secretViewKeyValue = 'the-view-key';
      await openWallet();
      await wallet.loadSubaddressSupport();

      // Worth pinning: a "redaction" that removed it from the request too would
      // silently break provisioning while looking like a privacy improvement.
      expect(posts.single.body, contains('the-view-key'));
    });
  });

  group('loadUsedReceiveAddresses', () {
    setUp(() {
      wallet.dispose();
      backend = _IndexedAddressBackend();
      wallet = MoneroWallet(backend: backend);
    });

    test(
      'each subaddress that received, newest first; spends and the primary do not count',
      () async {
        backend.transactions = [
          _received(hash: 'a', index: 1, timestamp: 1700000000),
          _received(hash: 'b', index: 3, timestamp: 1700000300),
          _received(hash: 'c', index: 1, timestamp: 1700000600),
          // Spent from subaddress 2: an outgoing entry carries the index it spent
          // from, which is not a receipt.
          _received(hash: 'd', index: 2, direction: txDirectionOutgoing),
          // A payout to the primary address.
          _received(hash: 'e', index: 0),
        ];
        await openWallet();
        await wallet.loadTxHistory();

        final used = await wallet.loadUsedReceiveAddresses();
        expect(used.map((u) => u.index), [1, 3]);
        expect(used.first.address, '8${'1' * 94}');
        expect(used.first.txCount, 2);
        expect(used.first.receivedBaseUnits, BigInt.from(3000000000000));
        expect(used.first.lastUsed, 1700000600);
        expect(wallet.rotatingAddressKind, RotatingAddressKind.subaddress);
      },
    );
  });
}
