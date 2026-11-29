import 'package:wallet_monero/wallet_monero.dart';

import 'oxide_ffi.dart';

/// [MoneroBackend] on the Rust library in `rust/`, built on monero-oxide.
///
/// Each method is one native call in a background isolate. Handles are plain
/// integers the native side hands out.
///
/// Not implemented by this proof of concept: seed passphrases, and opening
/// wallet2 or LWSF wallet files.
class OxideMoneroBackend extends MoneroBackend {
  const OxideMoneroBackend();

  static Future<T> _call<T>(String method, Map<String, Object?> params) async =>
      (await OxideFfi.call(method, params)) as T;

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
  Future<bool> walletExists(NativeHandle manager, String path) =>
      _call('manager.wallet_exists', {'path': path});

  /// The wallet file and its background copy, each with the files a save
  /// writes before renaming one into place (`<file>.oxide-tmp`, and
  /// `<file>.oxide-tmp-main` for the main wallet's saves of its background
  /// copy) and the empty file an open wallet holds a lock on (`<file>.lock`),
  /// so that a second copy of the app is refused the wallet.
  ///
  /// Also the files wallet2 keeps under the same names, for the wallet and for
  /// its background copy: the keys file, the address file and the unfinished
  /// save (`.keys`, `.address.txt`, `.new`). This backend neither reads nor
  /// writes them, but an install that ran a wallet2 build may still have them,
  /// and they hold keys.
  @override
  List<String> walletFiles(String path) {
    final background = '$path.background';
    return [
      for (final file in [path, background]) ...[
        file,
        '$file.oxide-tmp',
        '$file.oxide-tmp-main',
        '$file.lock',
        '$file.keys',
        '$file.address.txt',
        '$file.new',
      ],
    ];
  }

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
  }) => _handle('wallet.restore_legacy', {
    'manager': _id(manager),
    'mnemonic': mnemonic,
    'offset': seedOffset,
    'restore_height': restoreHeight,
    'password': password,
    'path': path,
    'network': networkType,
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
  }) => _handle('wallet.restore_polyseed', {
    'manager': _id(manager),
    'mnemonic': mnemonic,
    'offset': seedOffset,
    'restore_height': restoreHeight,
    'path': path,
    'password': password,
    'new_wallet': newWallet,
    'network': networkType,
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
    );
  }

  // ----- Background sync (node mode): the view-only `<path>.background` copy -----

  @override
  Future<bool> setupBackgroundSync(
    NativeHandle wallet, {
    required MoneroBackgroundSyncType type,
    required String walletPassword,
    required String backgroundCachePassword,
  }) => _call(
    'wallet.setup_background_sync',
    _w(wallet, {
      'type': type.value,
      'wallet_password': walletPassword,
      'cache_password': backgroundCachePassword,
    }),
  );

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
  Future<int> pendingTxStatus(NativeHandle tx) => _call('tx.status', _t(tx));

  @override
  Future<String> pendingTxErrorString(NativeHandle tx) => _call('tx.error', _t(tx));

  @override
  Future<List<String>> pendingTxIds(NativeHandle tx) async =>
      (await _call<List<Object?>>('tx.ids', _t(tx))).cast<String>();

  @override
  Future<bool> commitPendingTx(NativeHandle tx) => _call('tx.commit', _t(tx));

  @override
  Future<String> txKey(NativeHandle wallet, String txid) =>
      _call('wallet.tx_key', _w(wallet, {'txid': txid}));
}
