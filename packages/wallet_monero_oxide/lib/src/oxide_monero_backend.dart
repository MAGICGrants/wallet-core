import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:wallet_domain/wallet_domain.dart' show WalletFileException, WalletFileProblem;
import 'package:wallet_monero/wallet_monero.dart';

import 'oxide_ffi.dart';

/// [MoneroBackend] on the Rust library in `rust/`, built on monero-oxide.
///
/// Each method is one native call in a background isolate. Handles are plain
/// integers the native side hands out.
///
/// Not implemented by this proof of concept: seed passphrases. wallet2 and LWSF
/// files are read once, to move a wallet over ([migrateWallet]), and never
/// opened.
class OxideMoneroBackend extends MoneroBackend {
  const OxideMoneroBackend();

  /// The native library's one entry point; replaced in tests, which have no
  /// library to call.
  @visibleForTesting
  static Future<Object?> Function(String method, Map<String, Object?> params) native =
      OxideFfi.call;

  static Future<T> _call<T>(String method, Map<String, Object?> params) async =>
      (await native(method, params)) as T;

  /// A call about a wallet's files that has no wallet to ask afterwards: its
  /// failure is the answer, and says what kind it is.
  static Future<T> _files<T>(String method, Map<String, Object?> params) async {
    try {
      return await _call<T>(method, params);
    } on OxideException catch (e) {
      throw WalletFileException(
        WalletFileProblem.fromWord(e.kind) ?? WalletFileProblem.other,
        e.message,
      );
    }
  }

  static BigInt? _bigOrNull(Object? value) => value == null ? null : _big(value);

  static List<String> _strings(Object? value) => (value as List<Object?>).cast<String>();

  static int _id(NativeHandle h) => h.id;

  static BigInt _big(Object? value) => BigInt.parse(value as String);

  Future<NativeHandle> _handle(String method, Map<String, Object?> params) async =>
      NativeHandle(await _call<int>(method, params));

  // ----- Manager -----

  @override
  Stream<NativeHandle> walletChanges() => OxideFfi.walletChanges.map(NativeHandle.new);

  @override
  Future<NativeHandle> getWalletManager(MoneroManagerKind kind) =>
      _handle('manager.get', {'kind': kind == MoneroManagerKind.node ? 'node' : 'lws'});

  @override
  Future<MoneroWalletPresence> probeWallet(String path) async {
    final word = await _files<String>('manager.wallet_probe', {'path': path});
    return MoneroWalletPresence.values.firstWhere(
      (p) => p.word == word,
      // Not "none": that would have the app offer to make a new wallet.
      orElse: () => throw WalletFileException(WalletFileProblem.other, 'wallet_probe: $word'),
    );
  }

  @override
  Future<void> deleteWallet(String path) =>
      _files<Object?>('manager.delete_wallet', {'path': path});

  @override
  Future<void> setAsideWallet(String path) => _files<Object?>('manager.set_aside', {'path': path});

  @override
  Future<MoneroMigrationReport> migrateWallet(
    NativeHandle manager, {
    required String path,
    required String password,
    required MoneroMigrationSeed? seed,
    required MoneroKnownState known,
    int networkType = 0,
  }) async {
    final report = await _files<Map<String, Object?>>('wallet.migrate', {
      'manager': _id(manager),
      'path': path,
      'password': password,
      'network': networkType,
      'seed': seed == null
          ? null
          : {
              'kind': seed.kind,
              'phrase': seed.phrase,
              'bip39_root': seed.bip39Root,
              'restore_height': seed.restoreHeight,
            },
      'known': {
        'restore_height': known.restoreHeight,
        'highest_subaddress': known.highestSubaddress,
        'old_total': known.oldTotal?.toString(),
        'old_txs': [
          for (final tx in known.oldTxs) [tx.hash, tx.height],
        ],
        'sends': [
          for (final send in known.sends)
            {
              'hash': send.hash,
              'tx_key': send.txKey,
              'destinations': [
                for (final d in send.destinations) [d.address, d.amount.toString()],
              ],
              'fee': send.fee.toString(),
              'timestamp': send.timestamp,
            },
        ],
        'app_version': known.appVersion,
      },
    });
    // Anything but a plain yes is a wallet that has not moved.
    if (report['done'] != true) {
      throw WalletFileException(
        WalletFileProblem.fromWord(report['kind'] as String? ?? '') ?? WalletFileProblem.other,
        report['error'] as String? ?? 'the wallet was not moved over',
      );
    }
    return MoneroMigrationReport(
      oldTotal: _bigOrNull(report['old_total']),
      newTotal: _bigOrNull(report['new_total']),
      matched: report['matched'] as bool?,
      scanUsed: report['scan_used'] as bool,
      notSent: _big(report['not_sent']),
      otherAccounts: _big(report['other_accounts']),
      unusedFiles: _strings(report['unused_files']),
    );
  }

  /// The keys file; everything else in the wallet's folder is under a key made
  /// from what is in it.
  @override
  List<String> passwordFiles(String path) => ['$path.mox/keys'];

  @override
  bool addressValid(String address, int networkType) =>
      OxideFfi.callSync('address.valid', {'address': address, 'network': networkType}) as bool;

  @override
  Future<String> managerErrorString(NativeHandle manager) => _call('manager.error', {});

  @override
  Future<int> blockchainHeight(NativeHandle manager) => _call('manager.height', {});

  @override
  Future<NativeHandle> openWallet(
    NativeHandle manager, {
    required String path,
    required String password,
    int networkType = 0,
  }) => _handle('wallet.open', {
    'manager': _id(manager),
    'path': path,
    'password': password,
    'network': networkType,
  });

  @override
  Future<NativeHandle?> openLwsViewOnly({
    required String address,
    required String viewKey,
    int networkType = 0,
  }) => _handle('wallet.open_lws_view_only', {
    'address': address,
    'view_key': viewKey,
    'network': networkType,
  });

  @override
  Future<NativeHandle> recoveryWallet(
    NativeHandle manager, {
    required String mnemonic,
    required String seedOffset,
    required int restoreHeight,
    required String password,
    required String path,
    int networkType = 0,
    bool replace = false,
    String? bip39Root,
  }) => _handle('wallet.restore_legacy', {
    'manager': _id(manager),
    'mnemonic': mnemonic,
    'offset': seedOffset,
    'restore_height': restoreHeight,
    'password': password,
    'path': path,
    'network': networkType,
    'replace': replace,
    'bip39_root': bip39Root,
  });

  @override
  Future<NativeHandle> createWalletFromPolyseed(
    NativeHandle manager, {
    required String mnemonic,
    required String seedOffset,
    required int restoreHeight,
    required String path,
    required String password,
    required bool newWallet,
    required int kdfRounds,
    int networkType = 0,
    bool replace = false,
  }) => _handle('wallet.restore_polyseed', {
    'manager': _id(manager),
    'mnemonic': mnemonic,
    'offset': seedOffset,
    'restore_height': restoreHeight,
    'path': path,
    'password': password,
    'new_wallet': newWallet,
    'network': networkType,
    'replace': replace,
  });

  @override
  Future<bool> closeWallet(NativeHandle manager, NativeHandle wallet, {required bool store}) =>
      _call('wallet.close', {'manager': _id(manager), 'wallet': _id(wallet), 'store': store});

  // ----- Wallet -----

  Map<String, Object?> _w(NativeHandle wallet, [Map<String, Object?> more = const {}]) => {
    'wallet': _id(wallet),
    ...more,
  };

  @override
  Future<WalletFileProblem?> walletErrorKind(NativeHandle wallet) async =>
      WalletFileProblem.fromWord(await _call<String>('wallet.error_kind', _w(wallet)));

  @override
  Future<Set<MoneroOpenNote>> openNotes(NativeHandle wallet) async {
    final words = _strings(await _call<Object?>('wallet.open_notes', _w(wallet)));
    return {
      for (final note in MoneroOpenNote.values)
        if (words.contains(note.word)) note,
    };
  }

  @override
  Future<MoneroMigrationState?> migrationState(NativeHandle wallet) async {
    final state = await _call<Map<String, Object?>?>('wallet.migration', _w(wallet));
    if (state == null) return null;
    return MoneroMigrationState(
      oldTotal: _bigOrNull(state['old_total']),
      matched: state['matched'] as bool?,
      accepted: state['accepted'] as bool,
      time: state['time'] as int,
      unusedFiles: _strings(state['unused_files']),
      notSent: _big(state['not_sent']),
      otherAccounts: _big(state['other_accounts']),
    );
  }

  @override
  Future<void> acceptMigration(NativeHandle wallet) =>
      _call<Object?>('wallet.accept_migration', _w(wallet));

  @override
  Future<bool> tidyLegacyFiles(
    NativeHandle wallet, {
    required String appVersion,
    bool now = false,
  }) => _call('wallet.tidy_legacy', _w(wallet, {'app_version': appVersion, 'now': now}));

  @override
  Future<String> walletErrorString(NativeHandle wallet) => _call('wallet.error', _w(wallet));

  @override
  Future<int> walletStatus(NativeHandle wallet) => _call('wallet.status', _w(wallet));

  @override
  Future<void> init(
    NativeHandle wallet, {
    required String daemonAddress,
    required String proxyAddress,
    required bool useSsl,
    required bool lightWallet,
  }) => _call<Object?>(
    'wallet.init',
    _w(wallet, {
      'daemon_address': daemonAddress,
      'proxy_address': proxyAddress,
      'light_wallet': lightWallet,
    }),
  );

  @override
  Future<bool> connectToDaemon(NativeHandle wallet) => _call('wallet.connect', _w(wallet));

  @override
  Future<int> connected(NativeHandle wallet) => _call('wallet.connected', _w(wallet));

  @override
  Future<bool> synchronized(NativeHandle wallet) => _call('wallet.synchronized', _w(wallet));

  @override
  Future<int> blockChainHeight(NativeHandle wallet) => _call('wallet.height', _w(wallet));

  @override
  Future<int> daemonBlockChainHeight(NativeHandle wallet) =>
      _call('wallet.daemon_height', _w(wallet));

  @override
  Future<NativeWalletStats> walletStats(NativeHandle wallet, {int accountIndex = 0}) async {
    final s = await _call<Map<String, Object?>>('wallet.stats', _w(wallet));
    return NativeWalletStats(
      synchronized: s['synchronized'] as bool,
      blockChainHeight: s['height'] as int,
      balance: _big(s['balance']),
      unlockedBalance: _big(s['unlocked']),
      notSent: _big(s['not_sent']),
    );
  }

  // ----- Background sync (node mode): the view-only copy -----

  @override
  Future<String?> setupBackgroundSync(
    NativeHandle wallet, {
    required MoneroBackgroundSyncType type,
    required String walletPassword,
  }) => _call(
    'wallet.setup_background_sync',
    _w(wallet, {'type': type.value, 'wallet_password': walletPassword}),
  );

  @override
  Future<String?> backgroundKey(NativeHandle wallet) => _call('wallet.background_key', _w(wallet));

  @override
  Future<NativeHandle> openBackgroundWallet({
    required String path,
    required String key,
    int networkType = 0,
  }) => _handle('wallet.open_background', {'path': path, 'key': key, 'network': networkType});

  @override
  Future<MoneroBackgroundSyncType> getBackgroundSyncType(NativeHandle wallet) async =>
      MoneroBackgroundSyncType.fromValue(
        await _call<int>('wallet.background_sync_type', _w(wallet)),
      );

  @override
  Future<bool> isBackgroundWallet(NativeHandle wallet) =>
      _call('wallet.is_background_wallet', _w(wallet));

  @override
  Future<bool> startBackgroundSync(NativeHandle wallet) =>
      _call('wallet.start_background_sync', _w(wallet));

  @override
  Future<bool> stopBackgroundSync(NativeHandle wallet, {required String walletPassword}) =>
      _call('wallet.stop_background_sync', _w(wallet, {'password': walletPassword}));

  // ----- Refresh and storage -----

  @override
  Future<bool> refresh(NativeHandle wallet) => _call('wallet.refresh', _w(wallet));

  @override
  Future<void> startRefresh(NativeHandle wallet) =>
      _call<Object?>('wallet.start_refresh', _w(wallet));

  @override
  Future<void> pauseRefresh(NativeHandle wallet) =>
      _call<Object?>('wallet.pause_refresh', _w(wallet));

  @override
  Future<void> setAutoRefreshInterval(NativeHandle wallet, int millis) =>
      _call<Object?>('wallet.set_refresh_interval', _w(wallet, {'millis': millis}));

  @override
  Future<bool> store(NativeHandle wallet) => _call('wallet.store', _w(wallet));

  @override
  Future<bool> setPassword(NativeHandle wallet, String password) =>
      _call('wallet.set_password', _w(wallet, {'password': password}));

  @override
  Future<String> cacheAttribute(NativeHandle wallet, String key) =>
      _call('wallet.cache_attribute', _w(wallet, {'key': key}));

  @override
  Future<bool> setCacheAttribute(NativeHandle wallet, String key, String value) =>
      _call('wallet.set_cache_attribute', _w(wallet, {'key': key, 'value': value}));

  @override
  Future<BigInt> balance(NativeHandle wallet, {int accountIndex = 0}) async =>
      _big(await _call<Object?>('wallet.balance', _w(wallet)));

  @override
  Future<BigInt> unlockedBalance(NativeHandle wallet, {int accountIndex = 0}) async =>
      _big(await _call<Object?>('wallet.unlocked_balance', _w(wallet)));

  @override
  Future<String> address(NativeHandle wallet, {int accountIndex = 0, int addressIndex = 0}) =>
      _call('wallet.address', _w(wallet, {'account': accountIndex, 'index': addressIndex}));

  @override
  Future<String> paidAddress(NativeHandle wallet, {int accountIndex = 0, int addressIndex = 0}) =>
      _call('wallet.paid_address', _w(wallet, {'account': accountIndex, 'index': addressIndex}));

  @override
  Future<String> seed(NativeHandle wallet, {String seedOffset = ''}) =>
      _call('wallet.seed', _w(wallet, {'offset': seedOffset}));

  @override
  Future<String> getPolyseed(NativeHandle wallet, {String passphrase = ''}) =>
      _call('wallet.polyseed', _w(wallet, {'passphrase': passphrase}));

  @override
  Future<String> secretViewKey(NativeHandle wallet) => _call('wallet.secret_view_key', _w(wallet));

  @override
  Future<String> secretSpendKey(NativeHandle wallet) =>
      _call('wallet.secret_spend_key', _w(wallet));

  @override
  Future<String> publicViewKey(NativeHandle wallet) => _call('wallet.public_view_key', _w(wallet));

  @override
  Future<String> publicSpendKey(NativeHandle wallet) =>
      _call('wallet.public_spend_key', _w(wallet));

  @override
  Future<int> getRefreshFromBlockHeight(NativeHandle wallet) =>
      _call('wallet.restore_height', _w(wallet));

  @override
  Future<void> setRefreshFromBlockHeight(NativeHandle wallet, int height) =>
      _call<Object?>('wallet.set_restore_height', _w(wallet, {'height': height}));

  @override
  Future<bool> setCaFilePath(NativeHandle wallet, String path) =>
      _call('wallet.set_ca_file', _w(wallet, {'path': path}));

  /// Never null: with no estimate, the native side reports why, and that
  /// reason is the [OxideException] this throws.
  @override
  Future<BigInt?> estimateTransactionFee(
    NativeHandle wallet, {
    required List<String> destinations,
    required List<BigInt> amounts,
    int priority = 0,
  }) async => _big(
    await _call<Object?>(
      'wallet.estimate_fee',
      _w(wallet, {
        'destinations': destinations,
        'amounts': [for (final a in amounts) a.toString()],
        'priority': priority,
      }),
    ),
  );

  // ----- Transactions -----

  /// There is no separate history object; the wallet handle stands in.
  @override
  Future<NativeHandle> history(NativeHandle wallet) async => wallet;

  @override
  Future<void> historyRefresh(NativeHandle history) async {}

  @override
  Future<List<NativeTxInfo>> historyTransactions(
    NativeHandle wallet,
    NativeHandle history, {
    Map<String, String> knownTxKeys = const {},
    bool withTxKeys = true,
  }) async {
    final list = await _call<List<Object?>>(
      'wallet.history',
      _w(wallet, {'with_tx_keys': withTxKeys}),
    );
    return [
      for (final raw in list.cast<Map<String, Object?>>())
        NativeTxInfo(
          direction: raw['direction'] as int,
          hash: raw['hash'] as String,
          amount: _big(raw['amount']),
          fee: _big(raw['fee']),
          timestamp: raw['timestamp'] as int,
          blockHeight: raw['blockHeight'] as int,
          confirmations: raw['confirmations'] as int,
          subaddrAccount: raw['subaddrAccount'] as int,
          subaddrIndex: raw['subaddrIndex'] as String,
          isPending: raw['isPending'] as bool,
          isFailed: raw['isFailed'] as bool,
          isUnanswered: raw['isUnanswered'] as bool? ?? false,
          paymentId: raw['paymentId'] as String,
          txKey: raw['txKey'] as String,
          destinations: [
            for (final d in (raw['destinations'] as List<Object?>).cast<Map<String, Object?>>())
              (address: d['address'] as String, amount: _big(d['amount'])),
          ],
        ),
    ];
  }

  @override
  Future<NativeHandle> createTransaction(
    NativeHandle wallet, {
    required List<String> destinations,
    required List<BigInt> amounts,
    required bool isSweepAll,
    required int mixinCount,
    int priority = 0,
    int subaddrAccount = 0,
  }) => _handle(
    'wallet.create_tx',
    _w(wallet, {
      'destinations': destinations,
      'amounts': [for (final a in amounts) a.toString()],
      'sweep_all': isSweepAll,
      'priority': priority,
    }),
  );

  Map<String, Object?> _t(NativeHandle tx) => {'tx': _id(tx)};

  @override
  Future<BigInt> pendingTxAmount(NativeHandle tx) async =>
      _big(await _call<Object?>('tx.amount', _t(tx)));

  @override
  Future<BigInt> pendingTxFee(NativeHandle tx) async =>
      _big(await _call<Object?>('tx.fee', _t(tx)));

  @override
  Future<String> pendingTxErrorString(NativeHandle tx) => _call('tx.error', _t(tx));

  @override
  Future<bool> stoppedByRefusedSend(NativeHandle tx) async =>
      await _call<String>('tx.error_kind', _t(tx)) == 'refused_went_out';

  @override
  Future<void> toldOfRefusedSends(NativeHandle wallet) =>
      _call<Object?>('wallet.told_of_refused', _w(wallet));

  @override
  Future<List<String>> pendingTxIds(NativeHandle tx) async =>
      (await _call<List<Object?>>('tx.ids', _t(tx))).cast<String>();

  @override
  Future<CommitOutcome> commitPendingTx(NativeHandle tx) async =>
      _outcome(await _call('tx.commit', _t(tx)));

  @override
  Future<bool> serverLacksTx(NativeHandle wallet, String txid) =>
      _call('wallet.lacks', _w(wallet, {'txid': txid}));

  @override
  Future<CommitOutcome> resendTx(NativeHandle wallet, String txid) async =>
      _outcome(await _call('wallet.resend', _w(wallet, {'txid': txid})));

  /// By its word (`Outcome::word`). One this version does not know is not a
  /// reason to pay again.
  static CommitOutcome _outcome(String word) => switch (word) {
    'taken' => CommitOutcome.taken,
    'refused' => CommitOutcome.refused,
    'not_sent' => CommitOutcome.notSent,
    _ => CommitOutcome.unknown,
  };

  @override
  Future<String> txKey(NativeHandle wallet, String txid) =>
      _call('wallet.tx_key', _w(wallet, {'txid': txid}));
}
