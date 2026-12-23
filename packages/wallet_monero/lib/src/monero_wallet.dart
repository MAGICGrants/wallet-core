import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_infra/wallet_infra.dart';

import 'consts.dart';
import 'height_by_date.dart';
import 'monero_backend.dart';
import 'native_wallet_registry.dart';
import 'seed/bip39_legacy.dart';

/// Ceiling on a connection-probe reply.
///
/// `get_info` from a monerod is a small JSON object, and the `upsert_subaddrs`
/// acknowledgement is smaller. Sized for those rather than for a wallet's
/// working data, because this runs against an address the user has only just
/// entered.
const int maxProbeResponseBytes = 256 * 1024;

/// A pending Monero transaction.
class MoneroPendingTransaction implements PendingTransaction {
  MoneroPendingTransaction({
    required this.handle,
    required this.amountBaseUnits,
    required this.feeBaseUnits,
  });

  final NativeHandle handle;

  @override
  final BigInt amountBaseUnits;

  @override
  final BigInt feeBaseUnits;
}

/// What a light-wallet server is waiting for its operator to approve before it
/// will serve this wallet ([MoneroWallet.lwsPendingApproval]).
enum LwsPendingApproval {
  /// The account itself: a server that approves new accounts by hand has not
  /// approved this one yet, so it reports nothing for it.
  account,

  /// A rescan from the wallet's restore height. The account works, but history
  /// before the server's own start height stays missing until approved.
  restoreHeight,
}

/// Monero, over either a light-wallet server or a full node, through the
/// [MoneroBackend] the app injects.
///
/// Several routines here look defensive or redundant. Each one exists because
/// something went wrong in production, and the comment at the site says what.
/// Removing one reintroduces the bug it was written for.
class MoneroWallet extends CryptoWallet {
  /// [backend] is the native layer (wallet_monero_oxide's, on monero-oxide);
  /// [networkTypeOverride] selects testnet (1) or stagenet (2) instead of
  /// mainnet.
  MoneroWallet({required this._backend, this._networkTypeOverride}) {
    _changes = _backend.walletChanges().listen(_onWalletChange);
  }

  final MoneroBackend _backend;

  /// The backend's change notices ([MoneroBackend.walletChanges]).
  late final StreamSubscription<NativeHandle> _changes;

  /// Read the wallet when the backend says it changed: a push from the
  /// light-wallet feed, the end of a sync, a scan batch that found a payment.
  /// The read itself, and its rules, are the base class's
  /// ([readAfterChange]).
  void _onWalletChange(NativeHandle wallet) {
    if (wallet == _wallet) readAfterChange();
  }

  // Both apps ship mainnet only; a test opening a stagenet fixture overrides
  // it, and so does a testnet build of the monero-oxide proof of concept.
  final int? _networkTypeOverride;

  NativeHandle? _manager;
  NativeHandle? _wallet;
  NativeHandle? _history;

  /// Which factory built the currently-open wallet, or null when none is open.
  MoneroManagerKind? _loadedKind;

  /// Which factory built the cached [_manager].
  MoneroManagerKind? _managerKind;

  bool _daemonInitialised = false;

  /// LWS only: whether the last login or refresh reached the server.
  ///
  /// A backend's [MoneroBackend.connected] can say no after a login that
  /// worked: lwsf's is false until a refresh has set up its `/feed` (or given
  /// up on it), and false in poll mode whenever the keep-alive socket happens
  /// to be closed. Read alone straight after a successful login, such an answer
  /// makes every connect look failed, and the reconnect that follows re-runs
  /// `init`, which logs out again.
  bool _lwsSessionUp = false;

  LwsPendingApproval? _lwsPendingApproval;

  /// What the light-wallet server is waiting to approve, or null when nothing
  /// is pending (or this wallet is not on a light-wallet server).
  ///
  /// Read from the wallet's error string after every login and refresh. The
  /// backend clears that string on the next request that succeeds, so this
  /// goes back to null by itself once the operator approves.
  LwsPendingApproval? get lwsPendingApproval => _lwsPendingApproval;

  /// lwsf's wording (its `src/error.cpp`, `error::approval` and
  /// `error::import_pending`), which the backend keeps; it reports these only
  /// as text.
  static LwsPendingApproval? _pendingApprovalFrom(String error) {
    if (error.contains('Account needs approval')) return LwsPendingApproval.account;
    if (error.contains('awaiting approval')) return LwsPendingApproval.restoreHeight;
    return null;
  }

  void _setLwsPendingApproval(LwsPendingApproval? value) {
    if (_lwsPendingApproval == value) return;
    _lwsPendingApproval = value;
    notifyListeners();
  }

  int? _daemonTargetHeight;

  /// Last [MoneroBackend.synchronized] reading, before [_syncedGivenHeights]
  /// narrows it. Kept so a daemon height that arrives later can re-decide
  /// without waiting for the next poll -- which, if the flag wrongly said
  /// synced, is the 20s backed-off tick rather than the 3s syncing one.
  bool _reportedSynchronized = false;
  DateTime? _lastDaemonHeightFetch;

  bool? _serverSupportsSubaddresses;
  int? _unusedSubaddressIndex;
  bool? _unusedSubaddressIndexIsSupported;

  bool? get serverSupportsSubaddresses => _serverSupportsSubaddresses;
  int? get unusedSubaddressIndex => _unusedSubaddressIndex;
  bool? get unusedSubaddressIndexIsSupported => _unusedSubaddressIndexIsSupported;

  // ----- Coin metadata -----

  @override
  String get coinSymbol => 'XMR';
  @override
  String get blockchainName => 'Monero';
  @override
  String? get uriScheme => 'monero';
  @override
  String get uriAmountParam => 'tx_amount';
  @override
  String get iconAsset => 'assets/icons/monero.svg';
  @override
  int get decimals => MoneroConsts.decimals;
  @override
  int get smallerDigits => MoneroConsts.smallerDigits;
  @override
  int get requiredConfirmations => MoneroConsts.requiredConfirmations;
  @override
  Duration get averageBlockTime => const Duration(minutes: 2);

  /// Monero restores from all three encodings. The app's `SeedPolicy` is the
  /// other half of the check.
  @override
  Set<SeedFormat> get supportedSeedFormats => const {
    SeedFormat.polyseed,
    SeedFormat.bip39,
    SeedFormat.moneroLegacy,
  };

  @override
  String get aliasNetwork => 'xmr';

  @override
  List<String> get connectionTypeOptions => const ['lws', 'node'];

  bool get _isNodeMode => connectionType == 'node';

  MoneroManagerKind get _desiredKind =>
      _isNodeMode ? MoneroManagerKind.node : MoneroManagerKind.lws;

  @override
  String get connectionTypeName => _isNodeMode ? 'Monero node' : 'Monero LWS server';

  @override
  String get connectionAddressExample => 'lws.example.com:18090';

  @override
  String connectionAddressExampleForType(String connectionType) =>
      connectionType == 'node' ? 'node.example.com:18081' : 'lws.example.com:18090';

  /// The LWS client prefixes a path onto every request (`/wallet/login`, ...).
  /// A node backend need not: wallet2 keeps only the host and port and sends
  /// `/json_rpc` and the rest from the root, so a node behind a path would be
  /// missed silently, while the connection test (built here, with the path)
  /// passed.
  @override
  bool connectionAllowsPath(String connectionType) => connectionType != 'node';

  static bool _hasPath(String address) {
    final uri = Uri.parse('http://$address');
    return (uri.path.isNotEmpty && uri.path != '/') || uri.hasQuery;
  }

  static const _nodePathMessage =
      "A Monero node is reached at the server's root, so its address can't "
      'include a path. Remove the path.';

  /// A full node scans on-device, so the heavy stat reads must wait for it.
  /// LWS has the server do the scanning and needs no such deferral.
  @override
  bool get deferStatsUntilSynced => _isNodeMode;

  /// The one coin whose background work can be either a scan or a check.
  ///
  /// In node mode the backend scans every output on this device: a
  /// [BackgroundSyncMode.scan], the only one in the repository, and the only
  /// place where which key the process holds is a question. In LWS mode the
  /// light-wallet server already holds the view key and did the scanning, so a
  /// background run is a [BackgroundSyncMode.check]; structurally view-only
  /// already, with no local scan to protect.
  @override
  BackgroundSyncMode get backgroundSyncMode {
    if (connectionAddress.isEmpty) return BackgroundSyncMode.none;
    return _isNodeMode ? BackgroundSyncMode.scan : BackgroundSyncMode.check;
  }

  /// [MoneroBackend.store] writes the scan state, so it has to keep up with the
  /// chain; the base's default, spelled out here because it is the one coin
  /// where it is true.
  @override
  bool get storeTracksChainProgress => true;

  /// The gap between the wallet's scanned height and the daemon's. Null unless
  /// in node mode and still syncing.
  @override
  int? get syncBlocksRemaining {
    if (!_isNodeMode || isSynced) return null;
    final target = _daemonTargetHeight;
    final scanned = syncedHeight;
    if (target == null || scanned == null || target <= scanned) return null;
    return target - scanned;
  }

  /// Polling a full node's status is cheap locally but contends with the native
  /// scan thread, so back off from the base's 1s.
  @override
  Duration get syncingPollInterval =>
      _isNodeMode ? const Duration(seconds: 3) : const Duration(seconds: 1);

  /// 15 s in node mode, 1 s in LWS mode.
  ///
  /// [MoneroBackend.connected] looks like a local read, but a backend may
  /// answer it only once its scan lets go of the wallet: wallet2 holds the
  /// same mutex across an entire `/getblocks.bin` download. In node mode that
  /// wait would block the sync poll, so progress would appear in bursts at
  /// batch boundaries. LWS has no scan competing for the wallet, and there the
  /// base throttle would make a login look like a 15 s stall.
  @override
  Duration get connectivityCheckInterval =>
      _isNodeMode ? const Duration(seconds: 15) : const Duration(seconds: 1);

  // ----- Paths -----

  /// LWS and node keep separate cache files sharing the same keys, so toggling
  /// between them doesn't force a rescan. The base name comes from the app's
  /// [WalletFileNamer] so Skylight keeps `mywallet` and Spice `mywallet_xmr`
  /// and neither has to migrate.
  Future<String> resolveWalletPath() => walletPathForType(connectionType);

  /// Names the file a given mode would use. [_adoptModeWithExistingWallet] needs
  /// to ask about the mode that is not current.
  Future<String> walletPathForType(String type) async {
    final dir = await getAppDir();
    final base = WalletAppConfig.instance.walletFileNamer(coinSymbol);
    return type == 'node' ? '${dir.path}/${base}_node' : '${dir.path}/$base';
  }

  /// The view-only companion wallet `setupBackgroundSync` writes.
  ///
  /// The name is wallet2's (`wallet2::make_background_wallet_file_name`), not
  /// ours, and the backend keeps it; an unattended run opens this path by it.
  static String backgroundPathFor(String walletPath) => '$walletPath.background';

  Future<NativeHandle> _walletManager() async {
    if (_manager != null && _managerKind == _desiredKind) return _manager!;
    _manager = await _backend.getWalletManager(_desiredKind);
    _managerKind = _desiredKind;
    return _manager!;
  }

  // ----- Lifecycle -----

  @override
  Future<bool> hasExistingWallet() async {
    // Which file exists depends on the connection type, so the connection must
    // be known first. Checking the default LWS path
    // makes a node wallet look like a fresh install and drops the user into
    // onboarding on top of an existing wallet.
    await ensureConnectionLoaded();

    final manager = await _walletManager();
    final path = await resolveWalletPath();

    if (await _backend.walletExists(manager, path)) return true;

    final error = await _backend.managerErrorString(manager);
    if (error.isNotEmpty) walletLog(LogLevel.warn, 'walletExists error: $error');

    return _adoptModeWithExistingWallet();
  }

  /// Recovers from a connection/file mismatch.
  ///
  /// When the persisted mode has no wallet file but the other mode does; an
  /// LWS↔node switch interrupted before the new file was written; switch to the
  /// mode that has one. Reporting "no wallet" instead sends the user through
  /// onboarding on top of an existing wallet.
  Future<bool> _adoptModeWithExistingWallet() async {
    final otherType = _isNodeMode ? 'lws' : 'node';
    final otherKind = _isNodeMode ? MoneroManagerKind.lws : MoneroManagerKind.node;
    final otherPath = await walletPathForType(otherType);

    // The same test [hasExistingWallet] puts to this mode's file, through the
    // other mode's manager: the backend knows which files are its wallets, and
    // a file it cannot open (another backend's, say) is worth no switch.
    final otherManager = await _backend.getWalletManager(otherKind);
    if (!await _backend.walletExists(otherManager, otherPath)) return false;

    walletLog(
      LogLevel.warn,
      'No "$connectionType" wallet file but a "$otherType" one exists; '
      'switching the connection type to match.',
    );

    // The adopted mode's *own* server, never the current one. Carrying the
    // address across the mode change is what pointed a light-wallet session at
    // the user's node and POSTed the view key to it; the node address stays
    // parked under `node` until a node wallet file exists to go with it.
    final adopted = await getPersistedConnectionForType(otherType);
    setConnection(
      address: adopted.address,
      proxyPort: adopted.proxyPort,
      useTor: adopted.useTor,
      connectionType: otherType,
    );
    // Persisted, not just in memory: callers reload the connection right after.
    await SharedPreferencesService.set<String>(connPrefKey('connectionType'), otherType);
    return true;
  }

  @override
  Future<void> openExisting({required String password}) async {
    // Opening the same file twice leaves two wallets, and two sync loops,
    // running against it. The first is never closed and both write the cache.
    if (_wallet != null && _loadedKind == _desiredKind) {
      walletLog(LogLevel.warn, 'Wallet already open for "$_loadedKind"; skipping re-open.');
      return;
    }

    final manager = await _walletManager();

    // An unattended node-mode run opens the view-only companion instead, with
    // its own password. Resolved before anything is opened, because it decides
    // both the path and the password; see [_backgroundOpenTarget].
    final target = await _backgroundOpenTarget();
    // And only that: an unattended run never opens the main wallet, which
    // would put the spend key in a process with no user present. Without the
    // companion a node run checks nothing ([openViewOnly] skips it), and an LWS
    // run asks the server with the view key instead.
    if (unattended && target == null) {
      throw StateError('An unattended run opens only the view-only background copy');
    }
    final path = target?.path ?? await resolveWalletPath();
    final openPassword = target?.password ?? password;

    var wallet = await _backend.openWallet(
      manager,
      path: path,
      password: openPassword,
      networkType: networkType,
    );
    var error = await _backend.walletErrorString(wallet);
    final lws = target == null && !_isNodeMode;
    if (error.isNotEmpty && lws && _isUnreadableLwsFile(error)) {
      final reopened = await _openPassingOverUnfinishedSave(manager, wallet, path, openPassword);
      if (reopened != null) {
        wallet = reopened;
        error = '';
      }
    }
    if (error.isNotEmpty) {
      walletLog(LogLevel.error, 'openWallet error: $error');
      if (lws && _isUnreadableLwsFile(error)) {
        // Typed so the wallet manager rebuilds it from the stored seed, as it
        // does other coins' damaged files. It does that only when the seed
        // store opened with this same password, which is what tells a damaged
        // file from a wrong password: the backend reports both as a failed
        // decrypt.
        throw FormatException('LWS wallet file is corrupt or unreadable: $error');
      }
      throw Exception('openWallet error: $error');
    }

    if (target != null) {
      // Assert rather than assume. If this file turned out not to be a
      // background wallet, the run is holding a spendable key with no user
      // present, the exact posture the whole mechanism exists to prevent, so
      // it fails rather than carrying on.
      if (!await _backend.isBackgroundWallet(wallet)) {
        await _backend.closeWallet(manager, wallet, store: false);
        throw StateError(
          'Opened "${path.split('/').last}" for an unattended run and it is not a '
          'background wallet; refusing to sync with a spendable key.',
        );
      }
      _isBackgroundWallet = true;
      walletLog(LogLevel.info, 'Unattended run: opened the view-only background cache.');
    }

    _wallet = wallet;
    await _listOpen(manager, wallet);
    _history = await _backend.history(wallet);
    _loadedKind = _desiredKind;

    await loadPersistedSubaddressState();
    await loadPrimaryAddress();
    // Deriving the persisted subaddress is local, so do it now rather than at
    // the end of `load()`: that waits on the connection, and with no server
    // reachable it never gets there, leaving the receive screen nothing to show.
    await _refreshSubaddressCache();
    setIsLoaded(true);

    // With the main wallet open and its password in hand, bring the background
    // configuration into line with the user's setting. Never from an unattended
    // run: it holds no wallet password, and `setupBackgroundSync` refuses to run
    // from a background cache anyway.
    if (target == null) await applyBackgroundSyncSetting(password: password);
  }

  /// Whether [error], from opening an LWS wallet, means the file could not be
  /// read: it did not decrypt, or what decrypted did not parse. A wrong
  /// password reads the same as a damaged file here.
  static bool _isUnreadableLwsFile(String error) {
    final e = error.toLowerCase();
    return e.contains('decrypt') ||
        e.contains('msgpack') ||
        e.contains('schema') ||
        e.contains('unable to open wallet file');
  }

  /// Opens the LWS wallet at [path] again without its unfinished save, after
  /// [failed] could not be read; null if that fails too.
  ///
  /// A backend may save to `<path>.new` and rename it over the wallet file, as
  /// lwsf does. A save cut short (a full disk, a kill mid-write) then leaves a
  /// `.new` that lwsf builds before its fix load first, fail to decrypt, and
  /// stop at, though the wallet file beside it is intact. So the `.new` is set
  /// aside and the open tried once more. If that works, the `.new` did not
  /// decrypt with the password that opens the wallet, and is deleted. If it
  /// fails as well, the trouble is elsewhere (a wrong password, say), and the
  /// `.new`, which may be the newest save there is, goes back where it was.
  Future<NativeHandle?> _openPassingOverUnfinishedSave(
    NativeHandle manager,
    NativeHandle failed,
    String path,
    String password,
  ) async {
    final pending = File('$path.new');
    if (!await pending.exists()) return null;

    await _backend.closeWallet(manager, failed, store: false);
    final aside = await pending.rename('$path.new.unopened');
    final wallet = await _backend.openWallet(
      manager,
      path: path,
      password: password,
      networkType: networkType,
    );
    if ((await _backend.walletErrorString(wallet)).isEmpty) {
      walletLog(LogLevel.warn, 'Opened the LWS wallet past an unfinished save that would not open');
      await aside.delete();
      return wallet;
    }
    await _backend.closeWallet(manager, wallet, store: false);
    await aside.rename(pending.path);
    return null;
  }

  /// True when the open wallet is the view-only background cache rather than the
  /// real one. Governs the two things that must not happen against it: a tx-key
  /// lookup, and writing its approximate numbers to the display snapshot.
  bool _isBackgroundWallet = false;

  /// The app's own wallets go on the process's open-wallet list, so that one
  /// left open when Android destroys this isolate can be closed by whoever
  /// takes over ([NativeWalletRegistry]). An unattended run closes its own.
  Future<void> _listOpen(NativeHandle manager, NativeHandle wallet) async {
    if (unattended) return;
    await NativeWalletRegistry.add(manager, wallet);
  }

  bool get isBackgroundWallet => _isBackgroundWallet;

  // ----- View-only check behind a password guard -----
  //
  // With the wallet password behind security keys (`wallet_fhse`), an
  // unattended run has nothing to open the wallet file with. It can still do
  // what a background run is for, noticing incoming payments:
  //
  //  - **Node mode** opens the view-only background cache, which has its own
  //    password in the keystore; the same file as without a guard.
  //  - **LWS mode** opens no file. The light-wallet server already holds the
  //    view key and did the scanning, so the run follows it with the address
  //    and view key [prepareViewOnly] kept in the keystore for exactly this:
  //    a view-only session in the backend ([MoneroBackend.openLwsViewOnly]),
  //    which logs in, keeps the server's feed open where it has one, and says
  //    when something arrives, so a payment is announced as it lands. A
  //    backend without such a session falls back to asking the server for the
  //    wallet's transactions on every refresh. Either way no spend key, no
  //    wallet file, nothing written; the next foreground open syncs the real
  //    wallet.

  /// Keystore entry for the LWS check: `{"address", "viewKey"}`. The view key
  /// is what this wallet already hands its LWS server; storing it lets a run
  /// read incoming payments without the password, and nothing else.
  String get _viewOnlyCredentialKey => prefKey('viewOnlyLwsCredential');

  ({String address, String viewKey})? _viewOnlyLws;
  ({String address, String? proxyPort})? _viewOnlyServer;

  /// When a connect's own check of the server finished. The [refresh] that
  /// follows it within moments ([CryptoWallet.refreshTask] connects, then
  /// refreshes) does not ask again; one that comes later (the connect was the
  /// connection tick's, with no refresh behind it) does.
  DateTime? _viewOnlyConnectChecked;
  static const _connectCheckCovers = Duration(seconds: 5);
  bool _viewOnlyConnected = false;

  /// True while an unattended run is checking the LWS with the view key only.
  bool get isViewOnlyCheck => _viewOnlyLws != null;

  @override
  Future<void> prepareViewOnly() async {
    final wallet = _wallet;
    if (wallet == null || _isBackgroundWallet) return;
    final address = await _backend.address(wallet);
    final viewKey = await _backend.secretViewKey(wallet);
    if (address.isEmpty || viewKey.isEmpty) return;
    await WalletSecrets.store.write(
      _viewOnlyCredentialKey,
      jsonEncode({'address': address, 'viewKey': viewKey}),
    );
    walletLog(LogLevel.info, 'Kept the view-only credential for unattended checks.');
  }

  @override
  Future<void> forgetViewOnly() => WalletSecrets.store.delete(_viewOnlyCredentialKey);

  @override
  Future<bool> openViewOnly() async {
    if (!unattended) return false;
    await ensureConnectionLoaded();

    if (_isNodeMode) {
      // The background cache opens with its own password, never this one.
      if (await _backgroundOpenTarget() == null) return false;
      await openExisting(password: '');
      return true;
    }

    final stored = await WalletSecrets.store.read(_viewOnlyCredentialKey);
    if (stored == null || stored.isEmpty) return false;
    final decoded = jsonDecode(stored) as Map<String, dynamic>;
    final address = decoded['address'] as String?;
    final viewKey = decoded['viewKey'] as String?;
    if (address == null || address.isEmpty || viewKey == null || viewKey.isEmpty) return false;

    if (await _openLwsSession(address: address, viewKey: viewKey)) return true;

    _viewOnlyLws = (address: address, viewKey: viewKey);
    _primaryAddress = address;
    setIsLoaded(true);
    walletLog(LogLevel.info, 'Unattended run: checking the LWS server with the view key only.');
    return true;
  }

  /// Opens the backend's view-only light-wallet session as this wallet; false
  /// when the backend has none, or it did not open. From then on it is an
  /// ordinary LWS wallet to the rest of this class (connect, refresh, history,
  /// change notices), marked as a background wallet so that nothing asks it
  /// for a transaction key, writes the display snapshot or touches the
  /// background-sync setup. Its store writes nothing.
  Future<bool> _openLwsSession({required String address, required String viewKey}) async {
    final wallet = await _backend.openLwsViewOnly(
      address: address,
      viewKey: viewKey,
      networkType: networkType,
    );
    if (wallet == null) return false;
    final manager = await _walletManager();
    final error = await _backend.walletErrorString(wallet);
    if (error.isNotEmpty) {
      await _backend.closeWallet(manager, wallet, store: false);
      walletLog(LogLevel.warn, 'View-only LWS session did not open ($error); asking the server.');
      return false;
    }

    _isBackgroundWallet = true;
    _wallet = wallet;
    _history = await _backend.history(wallet);
    _loadedKind = _desiredKind;
    await loadPersistedSubaddressState();
    await loadPrimaryAddress();
    await _refreshSubaddressCache();
    setIsLoaded(true);
    walletLog(LogLevel.info, 'Unattended run: following the LWS server with the view key only.');
    return true;
  }

  /// Asks the LWS server for this wallet's transactions with the view key, and
  /// turns them into history the incoming-payment notifier can read.
  ///
  /// The same rules as every other request that carries the view key: https
  /// for a routable host, Tor or the configured proxy when the connection says
  /// so, and refused outright over an unconfidential channel.
  Future<void> _checkLwsViewOnly({required String address, String? proxyPort}) async {
    final credential = _viewOnlyLws!;
    // Kept for [refresh], which asks again on every cycle: the base class
    // connects only while disconnected, so this would otherwise run once.
    _viewOnlyServer = (address: address, proxyPort: proxyPort);
    final useSsl = _addressRequiresSsl(address);
    final url = Uri.parse('${useSsl ? 'https' : 'http'}://$address/get_address_txs');
    final viaProxy = proxyPort != null && proxyPort.isNotEmpty;
    requireConfidentialChannel(url, carrying: 'the private view key', viaTor: viaProxy);

    final body = jsonEncode({'address': credential.address, 'view_key': credential.viewKey});
    walletLog(
      LogLevel.info,
      'View-only check: get_address_txs (address ${Redact.id(credential.address)}, '
      'view key ${Redact.secret})',
    );

    final ({int status, String body}) response;
    if (viaProxy) {
      final parsed = await makeSocksHttpRequest(
        'POST',
        url.toString(),
        (host: InternetAddress.loopbackIPv4, port: int.parse(proxyPort)),
        body: body,
        timeout: const Duration(seconds: 30),
        securityContext: useSsl ? await CaBundle.securityContext() : null,
      );
      response = (status: parsed.statusCode, body: parsed.body);
    } else {
      response = await postJsonForBody(url, body).timeout(const Duration(seconds: 20));
    }

    if (response.status != HttpStatus.ok) {
      _viewOnlyConnected = false;
      walletLog(LogLevel.warn, 'View-only check: status ${response.status}');
      return;
    }

    final parsed = parseLwsAddressTxs(response.body);
    _cachedHistory = parsed.history;
    setSyncedHeight(parsed.scannedHeight);
    setIsSynced(true);
    _viewOnlyConnected = true;
    notifyListeners();
  }

  /// `get_address_txs` as transaction history.
  ///
  /// Without the spend key a key image cannot be checked, so a transaction
  /// listing `spent_outputs` may be this wallet's own send (its change comes
  /// back as `total_received`) or someone else's ring that used one of our
  /// outputs as a decoy. Both are reported as outgoing, which never notifies;
  /// the cost is a missed alert for the rare incoming payment whose ring also
  /// picked one of our outputs. A transaction with nothing spent and something
  /// received is incoming.
  @visibleForTesting
  static ({List<TxDetails> history, int? scannedHeight}) parseLwsAddressTxs(String body) {
    final json = jsonDecode(body) as Map<String, dynamic>;
    int? asInt(Object? v) => v is int ? v : (v is String ? int.tryParse(v) : null);
    BigInt asBig(Object? v) => v is int ? BigInt.from(v) : BigInt.tryParse('$v') ?? BigInt.zero;

    final chainHeight = asInt(json['blockchain_height']) ?? 0;
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final history = <TxDetails>[];
    for (final raw in (json['transactions'] as List<dynamic>? ?? const [])) {
      final tx = raw as Map<String, dynamic>;
      final hash = tx['hash'] as String?;
      if (hash == null || hash.isEmpty) continue;

      final received = asBig(tx['total_received']);
      final sent = asBig(tx['total_sent']);
      final spends = (tx['spent_outputs'] as List<dynamic>? ?? const []).isNotEmpty;
      final mempool = tx['mempool'] == true;
      final height = mempool ? -1 : (asInt(tx['height']) ?? -1);
      final timestamp = switch (tx['timestamp']) {
        final String iso => (DateTime.tryParse(iso)?.millisecondsSinceEpoch ?? now * 1000) ~/ 1000,
        final int seconds => seconds,
        _ => now,
      };
      final incoming = !spends && received > BigInt.zero;

      history.add(
        TxDetails(
          index: null,
          direction: incoming ? txDirectionIncoming : txDirectionOutgoing,
          hash: hash,
          amountBaseUnits: incoming ? received : (sent - received).abs(),
          feeBaseUnits: BigInt.zero,
          recipients: const [],
          accountIndex: null,
          subaddrIndexList: const [],
          timestamp: timestamp,
          height: height,
          confirmations: height > 0 && chainHeight >= height ? chainHeight - height + 1 : 0,
          key: '',
        ),
      );
    }
    history.sort((a, b) => b.timestamp.compareTo(a.timestamp));
    return (
      history: history,
      scannedHeight: asInt(json['scanned_block_height'] ?? json['scanned_height']),
    );
  }

  /// Unproxied POST that returns the body, injected so the view-only check is
  /// testable.
  @visibleForTesting
  Future<({int status, String body})> Function(Uri url, String body) postJsonForBody =
      _postJsonForBody;

  static Future<({int status, String body})> _postJsonForBody(Uri url, String body) async {
    final client = HttpClient(
      context: url.scheme == 'https' ? await CaBundle.securityContext() : null,
    );
    try {
      final request = await client.postUrl(url);
      request.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
      // Explicit length: monero-lws rejects a chunked body (see [_postJson]).
      final bytes = utf8.encode(body);
      request.contentLength = bytes.length;
      request.add(bytes);
      final response = await request.close();
      final text = await readBoundedBody(
        response,
        maxBytes: kDefaultMaxResponseBytes,
        timeout: const Duration(seconds: 20),
      );
      return (status: response.statusCode, body: text);
    } finally {
      client.close(force: true);
    }
  }

  // ----- Native view-key background sync (node mode only) -----
  //
  // `setupBackgroundSync` writes a second wallet beside the main one:
  // `<path>_node.background`, a view-only copy encrypted with the cache
  // password alone. It holds no spend key.
  //
  // An unattended run opens that file instead of the main wallet, then does what
  // the ordinary path does: init, connectToDaemon, startRefresh, store. Do not
  // call `startBackgroundSync` or `stopBackgroundSync`; both refuse a wallet
  // that is already a background wallet.
  //
  // The merge back is automatic: the backend merges the copy into the main
  // wallet on the next open with the real password, as `wallet2::load`
  // replays its background cache.
  //
  // Two costs:
  //
  //  - every `store()` on the main wallet also rewrites the background copy, so
  //    two serialisations per store. The store gate in `CryptoWallet` is a
  //    prerequisite for enabling this.
  //  - a background wallet does not scan the mempool, so a receipt is noticed
  //    when mined rather than when broadcast. Delayed, not lost.

  /// Secure-storage key for this coin's background-cache password.
  String get backgroundCachePasswordKey => prefKey('backgroundCachePassword');

  /// Where an unattended run should open, or null when it should use the normal
  /// path.
  ///
  /// Null unless *all* of: this is an unattended run, the mode is node (LWS
  /// mode has no background copy), a cache password has been stored, and the
  /// file exists. In an unattended run any of those missing means XMR is
  /// skipped, never opened as the main wallet: the copy appears when the app
  /// next opens the wallet with a sync toggle on ([applyBackgroundSyncSetting]).
  Future<({String path, String password})?> _backgroundOpenTarget() async {
    if (!unattended || !_isNodeMode) return null;

    final password = await WalletSecrets.store.read(backgroundCachePasswordKey);
    if (password == null || password.isEmpty) {
      walletLog(LogLevel.info, 'Unattended run: no background cache password yet; skipping.');
      return null;
    }

    final path = backgroundPathFor(await resolveWalletPath());
    // Asked of the backend rather than looked up on disk: what makes a wallet
    // openable is the backend's own layout and format. Without it the open
    // fails, and the run skips XMR rather than open anything else.
    if (!await _backend.walletExists(await _walletManager(), path)) {
      walletLog(LogLevel.warn, 'Unattended run: no background copy; skipping.');
      return null;
    }

    return (path: path, password: password);
  }

  /// Brings the background-sync configuration into line with the user's setting.
  ///
  /// Called from the open and restore paths, and by the app through
  /// [WalletManager.applyBackgroundSyncSettingAll] when the user changes the
  /// setting on an already-running app; without that second caller the
  /// configuration would not exist until the next launch, and a wake-up in
  /// between would quietly fall back to the main wallet while the UI said
  /// background sync was on.
  ///
  /// Both transitions are one-time: setting up writes the background copy and
  /// rewrites the main wallet file; tearing down deletes the copy and stops
  /// every subsequent `store()` paying for a second write.
  ///
  /// Gated on [unattendedRunsEnabled]: a Periodic node scan and Continuous
  /// Sync both open this copy, and nothing else does. With Sync Frequency off it
  /// costs nothing. Everything here is best-effort; a wallet that cannot
  /// configure background sync still syncs in the foreground rather than failing
  /// to open.
  @override
  Future<void> applyBackgroundSyncSetting({required String password}) async {
    // LWS mode has no background sync, and the contract leaves the calls below
    // unanswered there ([MoneroBackend.setupBackgroundSync]): a backend may
    // report success while doing nothing, and an answer like lwsf's
    // `reusePassword` would make the teardown branch below fire on every open.
    if (!_isNodeMode) return _deleteNodeBackgroundCopy();

    final wallet = _wallet;
    if (wallet == null) return;

    // A background wallet cannot configure anything: `setupBackgroundSync`
    // refuses to run from a background copy, and an unattended run holds no
    // wallet password to do it with anyway. Nor can a main wallet in
    // background mode.
    if (_isBackgroundWallet || _inBackgroundMode) return;

    try {
      final enabled = await unattendedRunsEnabled();
      final configured = await _backend.getBackgroundSyncType(wallet);

      if (enabled == (configured == MoneroBackgroundSyncType.customPassword)) {
        // Set up, but not with anything we hold: the copy's password is no
        // longer stored, or the backend cannot find the copy. A backend that
        // ignores "off" and keeps the copy, for one, leaves it "set up" after
        // its password is dropped. Nothing would set it up again, so
        // unattended runs would skip Monero for good. Setting it up again
        // replaces the copy.
        if (!enabled || await _backgroundCopyUsable()) return;
        walletLog(LogLevel.warn, 'Background copy cannot be opened; setting it up again.');
      }

      // Hold the timers off across the whole transition. `setupBackgroundSync`
      // replaces the background copy *and* rewrites the main wallet file, and
      // the contract does not promise that a backend serialises it with
      // `store` (wallet2's store takes no lock at all), so a timer-driven
      // `store()` landing in the middle could be two writers on the same
      // files. Re-entrant, so the connection-change rebuild can still call the
      // open path inside its own suspension.
      await runWithSyncSuspended(() async {
        if (enabled) {
          await _setUpBackgroundSync(wallet, password);
        } else {
          await _tearDownBackgroundSync(wallet, password);
        }
      });
    } catch (e) {
      walletLog(LogLevel.warn, 'background sync setup skipped: ${e.runtimeType}');
    }
  }

  /// Whether an unattended run can open the background copy: its password is
  /// stored and the backend finds the copy.
  Future<bool> _backgroundCopyUsable() async {
    final password = await WalletSecrets.store.read(backgroundCachePasswordKey);
    if (password == null || password.isEmpty) return false;
    return _backend.walletExists(
      await _walletManager(),
      backgroundPathFor(await resolveWalletPath()),
    );
  }

  /// LWS mode: removes the node wallet's background copy, every file of it the
  /// backend names, which nothing reads in this mode. Left behind it is a copy
  /// of this wallet's view key and history, and one written by a backend that
  /// ignored "off" may be under an empty password, readable to anyone with the
  /// files. Node mode sets a new one up when a sync toggle needs it
  /// ([_backgroundCopyUsable]).
  Future<void> _deleteNodeBackgroundCopy() async {
    for (final path in _backgroundFilesFor(await walletPathForType('node'))) {
      final file = File(path);
      try {
        if (await file.exists()) await file.delete();
      } catch (e) {
        walletLog(LogLevel.warn, 'Could not delete a stale background file: ${e.runtimeType}');
      }
    }
  }

  Future<void> _setUpBackgroundSync(NativeHandle wallet, String walletPassword) async {
    // A fresh secret rather than Cake's empty string. The background cache
    // carries the private view key, so anyone who can read the file can see
    // every transaction this wallet has ever received; an empty password means a
    // key derived from nothing. The point of the separate password is that it
    // can be readable while the wallet password is not, not that it be absent.
    var cachePassword = await WalletSecrets.store.read(backgroundCachePasswordKey);
    if (cachePassword == null || cachePassword.isEmpty || cachePassword == walletPassword) {
      cachePassword = genWalletPassword();
      // Stored first. A cache written under a password we then failed to save is
      // a file nothing can ever open, and the recovery is a re-setup that
      // discards whatever it scanned.
      await WalletSecrets.store.write(backgroundCachePasswordKey, cachePassword);
    }

    // The backend refuses the setup when the two match, and `genWalletPassword`
    // is 128 random bits, so this is a guard against a caller rather than
    // against luck.
    if (cachePassword == walletPassword) {
      walletLog(LogLevel.error, 'background cache password matches the wallet password; skipping.');
      return;
    }

    final ok = await _backend.setupBackgroundSync(
      wallet,
      type: MoneroBackgroundSyncType.customPassword,
      walletPassword: walletPassword,
      backgroundCachePassword: cachePassword,
    );
    if (!ok) {
      final error = await _backend.walletErrorString(wallet);
      walletLog(LogLevel.warn, 'setupBackgroundSync failed: $error');
      return;
    }
    walletLog(LogLevel.info, 'View-only background cache configured.');
  }

  Future<void> _tearDownBackgroundSync(NativeHandle wallet, String walletPassword) async {
    // `off` deletes the background copy and rewrites the main wallet file
    // without the copy's key.
    final ok = await _backend.setupBackgroundSync(
      wallet,
      type: MoneroBackgroundSyncType.off,
      walletPassword: walletPassword,
      // Unused by `off`, but never empty: a backend that wrote a copy anyway
      // must key it off a random secret we don't store, not nothing.
      backgroundCachePassword: genWalletPassword(),
    );
    if (!ok) {
      walletLog(LogLevel.warn, 'disabling background sync failed: ${await _walletError()}');
      return;
    }

    // Only drop the secret and claim success once the wallet actually reports off.
    if (await _backend.getBackgroundSyncType(wallet) != MoneroBackgroundSyncType.off) {
      walletLog(
        LogLevel.error,
        'background sync still configured after teardown; keeping the cache secret',
      );
      return;
    }

    await WalletSecrets.store.delete(backgroundCachePasswordKey);
    walletLog(LogLevel.info, 'View-only background cache removed.');
  }

  Future<String> _walletError() async {
    final wallet = _wallet;
    if (wallet == null) return '';
    return _backend.walletErrorString(wallet);
  }

  @override
  Future<void> restoreFromSeed({
    required SeedSource seed,
    required RestorePoint from,
    required String password,
  }) async {
    checkSeedSupported(seed);
    await _restoreFromSeed(seed: seed, from: from, password: password);
  }

  /// Restore without the app-restore [SeedPolicy] gate. The LWS↔node rebuild
  /// recovers the other mode's file from the seed the wallet already holds,
  /// not a user importing an arbitrary seed, so `acceptedForRestore` must not
  /// apply. A BIP39-derived Monero wallet reads its own seed back as a 25-word
  /// legacy seed, which a BIP39-only policy would otherwise reject on a
  /// mode switch; the format is always one this coin supports.
  Future<void> _restoreFromSeed({
    required SeedSource seed,
    required RestorePoint from,
    required String password,
  }) async {
    if (password.isEmpty) throw Exception('Password should not be empty.');

    final restoreHeight = await _resolveRestoreHeight(seed, from);
    final isNewWallet = from is RestoreNewWallet;

    var wallet = await _buildFromSeed(
      seed: seed,
      restoreHeight: restoreHeight,
      password: password,
      isNewWallet: isNewWallet,
    );

    // The backend refuses to restore onto an existing wallet file, in
    // wallet2's words ("file already exists"), which surfaces as an
    // unexplained failure the user cannot get out of. Reaching here means the
    // seed itself was accepted (it is decoded before the file is touched), so
    // the mode's files can be cleared and the restore retried. Not done when
    // creating: there would be no seed in hand to recover a clobbered file
    // from.
    if (!isNewWallet &&
        (await _backend.walletErrorString(wallet)).contains('file already exists')) {
      walletLog(LogLevel.warn, 'Restore hit an existing wallet file; clearing and retrying.');
      await _deleteWalletFilesForCurrentMode();
      wallet = await _buildFromSeed(
        seed: seed,
        restoreHeight: restoreHeight,
        password: password,
        isNewWallet: isNewWallet,
      );
    }

    await _throwIfRestoreFailed(wallet);

    _wallet = wallet;
    await _listOpen(await _walletManager(), wallet);
    _history = await _backend.history(wallet);
    _loadedKind = _desiredKind;

    if (!isNewWallet && restoreHeight > 0) {
      // A backend's polyseed factory may derive the scan start from the seed's
      // birthday and *drop the height it was handed*, as wallet2's node-mode
      // one does, so in node mode the height is applied again afterwards.
      // Without it such a restore comes up silently empty. In LWS mode the
      // factory's height is what the server is asked to scan from (lwsf's
      // factory honours it once newWallet is false), and recoveryWallet
      // applies the height in both modes.
      if (seed.format == SeedFormat.polyseed && _isNodeMode) {
        walletLog(
          LogLevel.info,
          'Applying refresh-from height $restoreHeight after polyseed restore',
        );
        await _backend.setRefreshFromBlockHeight(wallet, restoreHeight);
      }

      // Fallback for getRestoreHeight(), which needs a height to rebuild the
      // other mode's file from the seed on an LWS↔node switch.
      await SharedPreferencesService.set<int>(prefKey('walletRestoreHeight'), restoreHeight);
    }

    // Same reason as in `openExisting`: a freshly created wallet lands on the
    // LWS-details screen before anything has connected.
    await loadPrimaryAddress();
    setIsLoaded(true);
    await store();

    // The new file has no background configuration; give it one if the user
    // wants it, rather than waiting for the next launch to notice.
    await applyBackgroundSyncSetting(password: password);
  }

  /// Where the scan should start.
  ///
  /// A 0 scans from the genesis block, April 2014.
  ///
  /// - [RestoreNewWallet] has no history, so today's height is right.
  /// - [RestoreFromSeedBirthday] on a non-polyseed seed keeps its 0: BIP39 and
  ///   25-word phrases carry no birthday, and guessing too high skips the blocks
  ///   holding the user's funds and reports an empty wallet with no error. A
  ///   slow scan is the better failure; the caller must pass a date or height.
  Future<int> _resolveRestoreHeight(SeedSource seed, RestorePoint from) async => switch (from) {
    RestoreFromHeight(:final height) => height,
    RestoreFromDate(:final date) => getHeightByDate(date: date, networkType: networkType),
    RestoreNewWallet() => getHeightByDate(date: DateTime.now(), networkType: networkType),
    RestoreFromSeedBirthday() =>
      seed is PolyseedSeed
          ? getHeightByDate(date: seed.birthday, networkType: networkType)
          : _scanFromGenesisFor(seed),
  };

  int _scanFromGenesisFor(SeedSource seed) {
    walletLog(
      LogLevel.warn,
      'A ${seed.format.name} seed carries no birthday, so this restore scans from '
      'genesis. Pass a date or a height to avoid it.',
    );
    return 0;
  }

  /// Dispatches to the factory the seed's encoding needs.
  Future<NativeHandle> _buildFromSeed({
    required SeedSource seed,
    required int restoreHeight,
    required String password,
    required bool isNewWallet,
  }) async {
    final manager = await _walletManager();
    final path = await resolveWalletPath();

    switch (seed.format) {
      case SeedFormat.polyseed:
        // `newWallet` tells the backend the seed
        // has no history; with it set, both backends ignore the restore height.
        return _backend.createWalletFromPolyseed(
          manager,
          mnemonic: seed.mnemonic,
          seedOffset: seed.passphrase,
          restoreHeight: restoreHeight,
          path: path,
          password: password,
          newWallet: isNewWallet,
          kdfRounds: 1,
          networkType: networkType,
        );

      case SeedFormat.bip39:
        // Monero has no BIP39 entry point; convert to the equivalent legacy
        // word list first. Done off the UI isolate; mnemonicToSeed is PBKDF2.
        final mnemonic = seed.mnemonic;
        final passphrase = seed.passphrase;
        // Read out here: static state does not cross into the spawned isolate.
        final codec = MoneroSeedCodec.current;
        final legacy = await Isolate.run(
          () => getLegacySeedFromBip39(mnemonic, passphrase: passphrase, codec: codec),
        );
        return _backend.recoveryWallet(
          manager,
          mnemonic: legacy,
          seedOffset: '',
          restoreHeight: restoreHeight,
          password: password,
          path: path,
        );

      case SeedFormat.moneroLegacy:
        return _backend.recoveryWallet(
          manager,
          mnemonic: seed.mnemonic,
          seedOffset: seed.passphrase,
          restoreHeight: restoreHeight,
          password: password,
          path: path,
        );
    }
  }

  Future<void> _throwIfRestoreFailed(NativeHandle wallet) async {
    final error = await _backend.walletErrorString(wallet);

    // A backend may ask the light-wallet server for a rescan as part of the
    // restore, before anything has connected (lwsf does), so a pre-connect
    // networking error is not a restore failure; the wallet file is written
    // and the seed was already accepted (decoded before the file is touched).
    // "No response from HTTP server" and "Invalid argument" are both this
    // benign case, as is a bare non-zero status with no message, which load()
    // recovers. Genuine failures always carry a message ("word list failed
    // verification", "file already exists"), handled below. Empty message ⇒
    // not fatal, regardless of status.
    const connectionErrors = ['No response from HTTP server', 'Invalid argument'];
    if (error.isEmpty || connectionErrors.any(error.contains)) return;

    if (error.contains('word list failed verification') ||
        error.contains('Failed polyseed decode')) {
      throw Exception('Invalid mnemonic.');
    }

    walletLog(LogLevel.error, 'Error restoring from seed: $error');
    throw Exception('Error restoring from seed: $error');
  }

  Future<void> _deleteWalletFilesForCurrentMode() async {
    final path = await resolveWalletPath();
    for (final p in _walletFilesFor(path)) {
      final file = File(p);
      if (await file.exists()) {
        // Deleting a wallet file is the most destructive thing here, so leave a
        // trace. Basename only: the full path carries the user's home directory.
        walletLog(LogLevel.warn, 'Removing wallet file before restore: ${p.split('/').last}');
        await file.delete();
      }
    }
  }

  /// Every file the backend may keep for one wallet path
  /// ([MoneroBackend.walletFiles]), background copy included.
  ///
  /// The background copy is not optional to sweep. The main wallet file
  /// carries the key the copy is encrypted with, so a main file replaced
  /// without it leaves an orphaned copy holding this wallet's view key and the
  /// transactions it saw; with nothing that will ever open it again to notice.
  List<String> _walletFilesFor(String path) => _backend.walletFiles(path);

  /// The background copy's share of [_walletFilesFor].
  List<String> _backgroundFilesFor(String path) {
    final background = backgroundPathFor(path);
    return [
      for (final file in _walletFilesFor(path))
        if (file.startsWith(background)) file,
    ];
  }

  // ----- Wallet password changes -----

  static String _typeOf(MoneroManagerKind kind) => kind == MoneroManagerKind.node ? 'node' : 'lws';

  /// Both modes' files: each mode keeps its own under the wallet password, and
  /// a switch back opens the other. Every file the backend may keep for each,
  /// less the background copy's, which has a password of its own, and less a
  /// lock file (`.lock`): that one is empty, under no password, and while the
  /// wallet is open Windows lets no one else read it, so copying it for a
  /// security-key upgrade would fail the upgrade.
  @override
  Future<List<String>> walletPasswordFilePaths() async {
    final paths = await super.walletPasswordFilePaths();
    for (final kind in MoneroManagerKind.values) {
      final path = await walletPathForType(_typeOf(kind));
      final background = _backgroundFilesFor(path).toSet();
      paths.addAll(
        _walletFilesFor(path)
            .where((file) => !background.contains(file) && !file.endsWith('.lock')),
      );
    }
    return paths;
  }

  /// The open wallet re-encrypts itself ([MoneroBackend.setPassword]); the
  /// other mode's file, if this wallet ever used one, is opened just to do the
  /// same.
  /// The open one failing throws; the other is logged and left, since a file
  /// that does not open with the old password would not have opened anyway.
  @override
  Future<void> changeWalletPassword({required String from, required String to}) async {
    await super.changeWalletPassword(from: from, to: to);
    final wallet = _wallet;
    final open = wallet != null && !_isBackgroundWallet ? _loadedKind : null;
    if (wallet != null && open != null) {
      // Held off from the timers' own stores, as the background-sync setup is:
      // both write the same files.
      await runWithSyncSuspended(() async {
        if (!await _backend.setPassword(wallet, to)) {
          throw Exception('setPassword failed: ${await _backend.walletErrorString(wallet)}');
        }
        // A backend may write the file under the new password only when it
        // stores ([MoneroBackend.setPassword]).
        if (!await _backend.store(wallet)) throw Exception('store after setPassword failed');
      });
    }
    for (final kind in MoneroManagerKind.values) {
      if (kind == open) continue;
      try {
        await _changeFilePassword(kind, from: from, to: to);
      } catch (e) {
        walletLog(LogLevel.warn, 'Left the ${_typeOf(kind)} wallet file as it was: $e');
      }
    }
  }

  /// Re-encrypts a wallet file this session has not opened, through its own
  /// mode's manager, closing it again without another store.
  Future<void> _changeFilePassword(
    MoneroManagerKind kind, {
    required String from,
    required String to,
  }) async {
    final manager = await _backend.getWalletManager(kind);
    final path = await walletPathForType(_typeOf(kind));
    if (!await _backend.walletExists(manager, path)) return;
    final wallet = await _backend.openWallet(
      manager,
      path: path,
      password: from,
      networkType: networkType,
    );
    try {
      final error = await _backend.walletErrorString(wallet);
      if (error.isNotEmpty) throw Exception('openWallet error: $error');
      if (!await _backend.setPassword(wallet, to)) {
        throw Exception('setPassword failed: ${await _backend.walletErrorString(wallet)}');
      }
      if (!await _backend.store(wallet)) throw Exception('store after setPassword failed');
    } finally {
      await _backend.closeWallet(manager, wallet, store: false);
    }
  }

  /// The polyseed when the wallet was made from one, otherwise the 25-word
  /// seed every wallet can give, from its own restore height.
  @override
  Future<({SeedSource seed, RestorePoint from})?> seedFromWallet() async {
    final polyseed = await readPolyseed();
    final fromPolyseed = polyseed.isEmpty ? null : SeedSource.detect(polyseed);
    if (fromPolyseed != null) return (seed: fromPolyseed, from: const RestorePoint.seedBirthday());
    final legacy = await readLegacySeed();
    final fromLegacy = legacy.isEmpty ? null : SeedSource.detect(legacy);
    final wallet = _wallet;
    if (fromLegacy == null || wallet == null) return null;
    final height = await _backend.getRefreshFromBlockHeight(wallet);
    return (seed: fromLegacy, from: RestorePoint.height(height));
  }

  @override
  Future<bool> needsRebuildForCurrentConnection() async => _awaitingRebuild;

  /// The open wallet belongs to the other mode: the user saved an LWS↔node
  /// change and [applyConnectionChange] has not swapped the wallet yet.
  bool get _awaitingRebuild => _wallet != null && _loadedKind != _desiredKind;

  /// Not active while [_awaitingRebuild]. In that gap the connection type
  /// already names the new mode while the open wallet is still the old one, so
  /// every mode-dependent call goes wrong: the LWS one-shot
  /// [MoneroBackend.refresh] on a node wallet mid-scan blocks until the scan
  /// finishes, and the old
  /// wallet's connection state is read as the new one's. The timers, [load] and
  /// the manager's sync all skip an inactive wallet; the rebuild ends the gap.
  @override
  bool get isActive => super.isActive && !_awaitingRebuild;

  /// Applies a connection change from the settings form. The predicate above
  /// detects that a rebuild is needed; this performs it.
  @override
  Future<void> applyConnectionChange({required String password}) async {
    if (await needsRebuildForCurrentConnection()) {
      // Hold the refresh/connection timers off while the native wallet is closed
      // and reopened: a timer-driven store() racing the close is a use-after-free.
      await runWithSyncSuspended(() => _rebuildForConnectionType(password));
    }
    await load();
  }

  /// Re-opens the wallet for the newly-selected mode.
  ///
  /// The two modes keep separate cache files sharing the same keys. If the
  /// target file doesn't exist yet it is recovered from the open wallet's seed;
  /// which must be read out *before* the old wallet is closed.
  Future<void> _rebuildForConnectionType(String password) async {
    final open = _wallet;
    if (open == null) return;

    // Extract the seed while the old-mode wallet is still open.
    final polyseed = await _backend.getPolyseed(open);
    final legacy = await _backend.seed(open);
    final mnemonic = polyseed.isNotEmpty ? polyseed : legacy;
    final restoreHeight = await getRestoreHeight();

    final seed = polyseed.isNotEmpty ? PolyseedSeed(mnemonic) : MoneroLegacySeed(mnemonic);

    // Leaving node mode: dismantle the background configuration while the wallet
    // that owns it is still open and its password is in hand. The copy belongs
    // to the node-mode wallet file, and LWS mode neither writes nor reads it,
    // so left in place it is an orphaned copy of this wallet's view key and the
    // transactions it saw. `applyBackgroundSyncSetting` mints a fresh copy if
    // and when node mode comes back.
    if (_loadedKind == MoneroManagerKind.node && _desiredKind == MoneroManagerKind.lws) {
      if (await _backend.getBackgroundSyncType(open) == MoneroBackgroundSyncType.customPassword) {
        await _tearDownBackgroundSync(open, password);
      }
    }

    _daemonTargetHeight = null;
    _lastDaemonHeightFetch = null;

    final targetPath = await resolveWalletPath();
    if (await File(targetPath).exists()) {
      // Close the old wallet first; _walletManager() swaps factory on demand.
      await _closeOpenWallet();
      await openExisting(password: password);
      return;
    }

    // Recover the target-mode file from the shared seed. The *existing*
    // password must be reused; minting a new one would desync the two mode
    // files permanently, since each is encrypted with its own. Skips the
    // app-restore policy: the seed came from this wallet, not the user, so a
    // BIP39-derived wallet reading back as legacy must not be rejected here.
    await _closeOpenWallet();
    await _restoreFromSeed(
      seed: seed,
      from: RestorePoint.height(restoreHeight),
      password: password,
    );
  }

  @override
  Future<void> closeFiles() async {
    await _closeOpenWallet();
    _viewOnlyLws = null;
    _viewOnlyServer = null;
    _viewOnlyConnectChecked = null;
    _viewOnlyConnected = false;
    _cachedHistory = const [];
  }

  Future<void> _closeOpenWallet() async {
    final wallet = _wallet;
    final manager = _manager;
    if (wallet == null || manager == null) return;
    // Nothing else waits for the daemon-height fetch, and freeing the handle
    // while it is inside its native call is a use-after-free.
    final fetch = _daemonHeightFetch;
    if (fetch != null) await fetch;
    // Off the list first: an isolate destroyed before the close leaks it,
    // never leaves it to be closed twice.
    NativeWalletRegistry.remove(wallet);
    await _backend.closeWallet(manager, wallet, store: false);
    _wallet = null;
    _history = null;
    _loadedKind = null;
    _daemonInitialised = false;
    _lwsSessionUp = false;
    _lwsPendingApproval = null;
    _reportedSynchronized = false;
    _isBackgroundWallet = false;
    _inBackgroundMode = false;
    // It belongs to the handle, and a backend may give a freed handle's id to
    // the next wallet (an FFI address is reused by the next allocation). Cake
    // keys its equivalent cache on the FFI address alone and never clears it,
    // which is one allocator reuse away from serving a closed wallet's
    // transaction keys.
    _txKeyCache.clear();
    _keptPayments = null;
  }

  @override
  Future<bool> store() async {
    final wallet = _wallet;
    if (wallet == null) return false;
    final timer = Stopwatch()..start();
    final ok = await _backend.store(wallet);
    // With background sync set up, every store writes the background cache
    // too, and the time logged here includes it.
    walletLog(LogLevel.info, 'Stored in ${timer.elapsedMilliseconds}ms.');
    return ok;
  }

  // ----- In-process background mode -----
  //
  // The backend's way to keep syncing without the spend key, in this process,
  // for when the spend wallet locks while the app keeps running; wallet2's
  // background mode, which the backend's follows. `startBackgroundSync` stores
  // the wallet, wipes the spend key and the main file's key from memory, and
  // scanning carries on with the view key into the background copy.
  // `stopBackgroundSync` checks the password, reloads the wallet and merges
  // what the copy found meanwhile; no rescan. Node mode only, and only with
  // the background copy set up ([applyBackgroundSyncSetting]).

  bool _inBackgroundMode = false;

  /// True while the main wallet is in background mode: no spend key in
  /// memory, scanning with the view key.
  bool get inBackgroundMode => _inBackgroundMode;

  /// Puts the open main wallet into background mode. False when it cannot: LWS
  /// mode, an unattended run's background wallet (always in that mode), or no
  /// background cache set up. Timed in the log.
  Future<bool> startBackgroundMode() async {
    final wallet = _wallet;
    if (wallet == null || !_isNodeMode || _isBackgroundWallet) return false;
    if (_inBackgroundMode) return true;
    final timer = Stopwatch()..start();
    final ok = await runWithSyncSuspended(() => _backend.startBackgroundSync(wallet));
    if (!ok) {
      walletLog(LogLevel.warn, 'startBackgroundSync failed: ${await _walletError()}');
      return false;
    }
    _inBackgroundMode = true;
    _backgroundModeFrom = syncedHeight;
    walletLog(LogLevel.info, 'Background mode on in ${timer.elapsedMilliseconds}ms.');
    return true;
  }

  int? _backgroundModeFrom;

  /// The spend wallet locked: on a node with the view-only copy set up, the
  /// backend keeps scanning in background mode with no spend key in memory. In
  /// LWS mode, or without the copy, false: the wallet closes, and the LWS
  /// server keeps scanning on its own.
  @override
  Future<bool> enterViewOnlyMode() => startBackgroundMode();

  /// Back with the password: the backend reloads the wallet and merges what
  /// it saw.
  @override
  Future<bool> leaveViewOnlyMode(String password) => stopBackgroundMode(password);

  /// Takes the wallet out of background mode with its [password]: the backend
  /// reloads it and merges what the view key found. False, and still in
  /// background mode, when that fails (a wrong password, say). Timed in the
  /// log: the native call, then the history read that follows.
  Future<bool> stopBackgroundMode(String password) async {
    final wallet = _wallet;
    if (wallet == null) return false;
    if (!_inBackgroundMode) return true;
    final timer = Stopwatch()..start();
    final ok = await runWithSyncSuspended(
      () => _backend.stopBackgroundSync(wallet, walletPassword: password),
    );
    if (!ok) {
      walletLog(LogLevel.warn, 'stopBackgroundSync failed: ${await _walletError()}');
      return false;
    }
    final replayed = timer.elapsedMilliseconds;
    _inBackgroundMode = false;
    await refreshTxHistory();
    final from = _backgroundModeFrom;
    final blocks = from == null ? '?' : '${(syncedHeight ?? from) - from}';
    walletLog(
      LogLevel.info,
      'Background mode off: reload and replay ${replayed}ms, history read '
      '${timer.elapsedMilliseconds - replayed}ms, $blocks blocks scanned meanwhile.',
    );
    _backgroundModeFrom = null;
    return true;
  }

  /// Stops the native scan thread so [pauseSyncAndStore] can checkpoint.
  @override
  Future<void> pauseSync() async {
    final wallet = _wallet;
    if (wallet == null || !_daemonInitialised) return;
    await _backend.pauseRefresh(wallet);
  }

  /// Only the current mode's files: the one that failed to open. The other
  /// mode's file, if this wallet ever had one, opened fine the last time and
  /// holds that mode's own transaction keys and notes.
  @override
  Future<void> deleteCorruptFiles() async {
    await _closeOpenWallet();
    await _deleteWalletFilesForCurrentMode();
  }

  @override
  Future<void> deleteFiles() async {
    await _closeOpenWallet();

    // Remove both modes' files, every one the backend may keep for them.
    final current = await resolveWalletPath();
    final lwsBase = current.endsWith('_node')
        ? current.substring(0, current.length - '_node'.length)
        : current;

    for (final base in {lwsBase, '${lwsBase}_node'}) {
      for (final p in _walletFilesFor(base)) {
        final file = File(p);
        if (await file.exists()) await file.delete();
      }
    }
  }

  @override
  Future<void> clearPersistedState() async {
    await super.clearPersistedState();
    for (final key in [
      'serverSupportsSubaddresses',
      'unusedSubaddressIndex',
      'unusedSubaddressIndexIsSupported',
    ]) {
      await SharedPreferencesService.remove(prefKey(key));
    }
    // Two secrets, two lifetimes. A deleted wallet that
    // leaves this behind leaves a live key in the keystore, and the next wallet
    // on this device inherits it; `_setUpBackgroundSync` reuses a stored
    // password, so a stranger's cache password would end up encrypting a cache
    // holding this wallet's view key.
    await WalletSecrets.store.delete(backgroundCachePasswordKey);
    await WalletSecrets.store.delete(_viewOnlyCredentialKey);
    // The connection settings (address + type + tor/ssl/port) are intentionally
    // kept: deleting the wallet should not wipe them, so the connection-setup
    // screen recalls the previous mode and server. Wiping only `connectionType`
    // here used to leave a node address stranded under the LWS default.
    _serverSupportsSubaddresses = null;
    _unusedSubaddressIndex = null;
    _unusedSubaddressIndexIsSupported = null;
    _primaryAddress = '';
    _subaddressCache = null;
    _usedSubaddresses.clear();
    _cachedHistory = const [];
  }

  @override
  void dispose() {
    unawaited(_changes.cancel());
    // Close the native wallet so its decrypted keys and background threads
    // aren't left behind. Skylight never does this.
    final wallet = _wallet;
    final manager = _manager;
    if (wallet != null && manager != null) {
      // After the daemon-height fetch, for the reason in [_closeOpenWallet].
      final fetch = _daemonHeightFetch;
      NativeWalletRegistry.remove(wallet);
      unawaited(
        fetch == null
            ? _backend.closeWallet(manager, wallet, store: false)
            : fetch.then((_) => _backend.closeWallet(manager, wallet, store: false)),
      );
      _wallet = null;
      _history = null;
      // Cleared with the wallet, not left dangling. Skylight's
      // `needsRebuildForCurrentConnection` carries an extra `_loadedType != null`
      // guard; it is redundant *only* while every path that
      // nulls the wallet also nulls this, and this one did not.
      _loadedKind = null;
      _daemonInitialised = false;
      _lwsSessionUp = false;
      _lwsPendingApproval = null;
      // Same reasoning as above, applied to the two fields added since: both are
      // properties of the handle that was just freed.
      _isBackgroundWallet = false;
      _inBackgroundMode = false;
      _txKeyCache.clear();
      _keptPayments = null;
    }
    super.dispose();
  }

  // ----- Daemon -----

  /// Whether a bare `host:port` daemon address must use https.
  ///
  /// The address carries no scheme, so it is prefixed to parse the host out;
  /// `Uri.host` strips the port and any IPv6 brackets. A routable host is forced
  /// secure; an onion or local one is left plaintext, since it is already
  /// confidential without TLS.
  static bool _addressRequiresSsl(String address) =>
      requiresSecureTransport(Uri.parse('http://$address').host);

  @override
  Future<void> connectToDaemonImpl({required String address, String? proxyPort}) async {
    if (_viewOnlyLws != null) {
      await _checkLwsViewOnly(address: address, proxyPort: proxyPort);
      // Measured from the answer, so a slow check (over Tor) still covers the
      // refresh right after it.
      _viewOnlyConnectChecked = DateTime.now();
      return;
    }

    final wallet = _wallet;
    if (wallet == null) throw Exception('No open Monero wallet.');

    // The open wallet is bound to the mode it was opened in. Connecting before
    // the manager is rebuilt would call [MoneroBackend.init] with the other
    // mode's lightWallet flag, which fails (wallet2 aborts on it).
    if (_loadedKind != _desiredKind) {
      walletLog(
        LogLevel.warn,
        'Skipping connect: loaded as "$_loadedKind" but connection needs "$_desiredKind"',
      );
      return;
    }

    // Read once: the type can change while this awaits below, and an init whose
    // lightWallet flag disagrees with the open wallet's mode fails.
    final nodeMode = _isNodeMode;
    if (nodeMode && _hasPath(address)) throw Exception(_nodePathMessage);

    // There is no user SSL toggle: a routable clearnet host is forced to https; a
    // local or onion host, already confidential without TLS, stays http.
    final useSsl = _addressRequiresSsl(address);

    // TLS is verified against the bundled CA set, in both modes and on every
    // platform, so every platform trusts the same roots. Without the file a
    // backend's TLS stack could trust a different store on each (the Windows
    // store, a distro's /etc/ssl, nothing at all on Android and iOS). A backend
    // that cannot take the file is refused rather than trusted.
    if (useSsl) {
      final caFile = await CaBundle.path();
      if (!await _backend.setCaFilePath(wallet, caFile)) {
        throw StateError(
          'The Monero library did not accept the CA bundle at $caFile; '
          'refusing a TLS connection it cannot verify.',
        );
      }
    }
    final daemonAddress = '${useSsl ? 'https://' : 'http://'}$address';
    final proxyAddress = (proxyPort != null && proxyPort.isNotEmpty) ? '127.0.0.1:$proxyPort' : '';

    // Extra check to require Tor or a SOCKS proxy for LWS connections since they
    // carry the view key
    if (!nodeMode) {
      requireConfidentialChannel(
        Uri.parse(daemonAddress),
        carrying: 'the private view key',
        viaTor: proxyPort != null && proxyPort.isNotEmpty,
      );
    }

    walletLog(LogLevel.info, 'Connecting: ssl=$useSsl lightWallet=${!nodeMode}');

    await _backend.init(
      wallet,
      daemonAddress: daemonAddress,
      proxyAddress: proxyAddress,
      useSsl: useSsl,
      lightWallet: !nodeMode,
    );
    final connected = await _backend.connectToDaemon(wallet);
    _lwsSessionUp = !nodeMode && connected;

    // A full node also needs its background refresh thread started; LWS lets
    // the server scan.
    if (nodeMode) {
      await _backend.setAutoRefreshInterval(wallet, 10000);
      await _backend.startRefresh(wallet);
    }

    _daemonInitialised = true;

    // The library reports why a connect failed (a rejected certificate, a
    // refused login) only through its error string, so a failed connect is
    // always logged, with that reason when there is one.
    final error = await _backend.walletErrorString(wallet);
    _setLwsPendingApproval(nodeMode ? null : _pendingApprovalFrom(error));
    if (!connected) {
      walletLog(
        LogLevel.warn,
        'connectToDaemon failed: ${error.isEmpty ? 'no reason given by the library' : error}',
      );
    } else if (error.isNotEmpty) {
      walletLog(LogLevel.warn, 'connectToDaemon error: $error');
    }
  }

  @override
  Future<void> testConnection({
    required String address,
    String? proxyPort,
    required bool useTor,
    String connectionType = '',
  }) async {
    final isNode = connectionType == 'node';
    if (isLocalHostRoutedThroughTor(Uri.parse('http://$address').host, viaTor: useTor)) {
      throw Exception(localHostOverTorMessage);
    }
    if (isNode && _hasPath(address)) throw Exception(_nodePathMessage);
    final path = isNode ? '/get_height' : '/get_address_info';
    // Same derivation as the live connect: https for a routable host, plaintext
    // only for an onion or local one.
    final useSsl = _addressRequiresSsl(address);
    final url = '${useSsl ? 'https' : 'http'}://$address$path';

    // Require Tor or a SOCKS proxy for .onion connection setup
    final viaProxy = useTor || (proxyPort != null && proxyPort.isNotEmpty);
    if (isUnroutedOnion(address, viaProxy: viaProxy)) {
      throw Exception('An onion address needs Tor. Please go back and enable it.');
    }

    walletLog(LogLevel.info, 'Probing ${isNode ? 'node' : 'LWS'} (tor=$useTor)');

    // The probe trusts the same CA set as the wallet's own connection, so it
    // passes only for a server the wallet can then verify.
    final securityContext = useSsl ? await CaBundle.securityContext() : null;

    // Tor's proxy and a custom one both go through the SOCKS5 client, which
    // hands the hostname to the proxy instead of resolving it here. HttpClient
    // cannot use a SOCKS proxy at all: `findProxy` accepts only `PROXY host:port`
    // and `DIRECT`, and any other value throws before a connection is made. A
    // custom proxy is dialled on 127.0.0.1, as the wallet's own connection does,
    // so the probe checks the proxy the wallet will actually use.
    ({InternetAddress host, int port})? proxyInfo;
    if (useTor) {
      final torSettings = TorSettingsService.sharedInstance;
      if (torSettings.torMode == TorMode.disabled) {
        throw Exception('Tor is disabled. Please go back and enable it.');
      }
      proxyInfo = await torSettings.getProxy();
      if (proxyInfo == null) throw Exception('Could not resolve a Tor proxy.');
    } else if (proxyPort != null && proxyPort.isNotEmpty) {
      // Refused rather than ignored: probing directly would show the server the
      // IP address the user configured a proxy to hide.
      final port = int.tryParse(proxyPort);
      if (port == null) throw Exception('The proxy port "$proxyPort" is not a number.');
      proxyInfo = (host: InternetAddress.loopbackIPv4, port: port);
    }

    late int statusCode;
    String body = '';

    if (proxyInfo != null) {
      final response = await makeSocksHttpRequest(
        isNode ? 'GET' : 'POST',
        url,
        proxyInfo,
        maxBytes: maxProbeResponseBytes,
        timeout: const Duration(seconds: 20),
        securityContext: securityContext,
      );
      statusCode = response.statusCode;
      body = response.body;
    } else {
      final client = HttpClient(context: securityContext);
      try {
        final request = isNode
            ? await client.getUrl(Uri.parse(url))
            : await client.postUrl(Uri.parse(url));
        final response = await request.close().timeout(const Duration(seconds: 10));
        statusCode = response.statusCode;
        // Bounded and given a deadline of its own; this read used to have
        // neither. It is a connection *probe* against an address the user has
        // just typed and has no reason to trust yet; the one read most likely
        // to be pointed at something hostile, and the one that had no limit.
        if (isNode) {
          body = await readBoundedBody(
            response,
            maxBytes: maxProbeResponseBytes,
            timeout: const Duration(seconds: 10),
          );
        }
      } finally {
        client.close(force: true);
      }
    }

    if (isNode) {
      // A real monerod replies 200 with a JSON body carrying a height.
      if (statusCode != HttpStatus.ok) {
        throw Exception('Unexpected status $statusCode from the node');
      }
      if (!looksLikeMoneroNodeBody(body)) {
        throw Exception('That address did not respond like a Monero node.');
      }
      return;
    }

    // LWS answers an unauthenticated POST to /get_address_info with 500.
    // Anything else means it isn't a real LWS endpoint.
    if (statusCode != HttpStatus.internalServerError) {
      throw Exception('Unexpected status $statusCode from the LWS server');
    }
  }

  /// True when [body] is a `/get_height` response from a monerod.
  ///
  /// Pulled out of [testConnection] so it is testable without an HTTP seam,
  /// which is where the bug was: the port decoded with a bare `jsonDecode`, so a
  /// 200 that isn't JSON; a captive portal, a reverse proxy, a web server
  /// sitting on 18081; surfaced a raw `FormatException` instead of the sentence
  /// telling the user their address is not a node. Both apps guard the decode.
  ///
  /// The `is! int` check is stricter than either app, which accepted any non-null
  /// `height`: a string there means it is not a monerod.
  @visibleForTesting
  static bool looksLikeMoneroNodeBody(String body) {
    final Object? decoded;
    try {
      decoded = jsonDecode(body);
    } catch (_) {
      return false;
    }
    return decoded is Map<String, dynamic> && decoded['height'] is int;
  }

  @override
  Future<bool> getIsConnected() async {
    if (_viewOnlyLws != null) return _viewOnlyConnected;
    final wallet = _wallet;
    if (wallet == null || !_daemonInitialised) return false;
    if (await _backend.connected(wallet) != 0) return true;
    // LWS reached the server on its last login or refresh; see [_lwsSessionUp].
    return _lwsSessionUp;
  }

  @override
  Future<void> refresh() async {
    if (_viewOnlyLws != null) {
      // Asked again each cycle, but not straight after the connect that just
      // asked.
      final server = _viewOnlyServer;
      final checked = _viewOnlyConnectChecked;
      _viewOnlyConnectChecked = null;
      final covered = checked != null && DateTime.now().difference(checked) < _connectCheckCovers;
      if (!covered && server != null) {
        await _checkLwsViewOnly(address: server.address, proxyPort: server.proxyPort);
      }
      return;
    }
    final wallet = _wallet;
    // Not on a wallet awaiting its rebuild: with the type flipped to LWS, a
    // node wallet would get the blocking one-shot below; see [isActive].
    if (wallet == null || !_daemonInitialised || _awaitingRebuild) return;

    if (_isNodeMode) {
      // Nudge the background scan thread rather than scanning here. Both apps do
      // this and the distinction is not cosmetic: [MoneroBackend.refresh] is a
      // blocking one-shot that waits for the scan under way, so calling it on
      // the 20s cycle reintroduces exactly the contention
      // `deferStatsUntilSynced` exists to avoid. It also has to be *here* and
      // not only at connect;
      // `pauseSync()` stops the thread for a background checkpoint, and nothing
      // else would ever start it again.
      await _backend.startRefresh(wallet);
      return;
    }

    // LWS: the server does the scanning; this fetches what it found.
    _lwsSessionUp = await _backend.refresh(wallet);
    _setLwsPendingApproval(_pendingApprovalFrom(await _backend.walletErrorString(wallet)));
  }

  @override
  Future<void> loadIsSynced() async {
    final wallet = _wallet;
    if (wallet == null || !_daemonInitialised) return;
    _applySyncedFlag(await _backend.synchronized(wallet));
  }

  @override
  Future<void> loadSyncedHeight() async {
    final wallet = _wallet;
    if (wallet == null || !_daemonInitialised) return;
    setSyncedHeight(await _backend.blockChainHeight(wallet));
    _refreshDaemonHeightIfBehind();
  }

  /// Keeps the daemon's height fresh enough for "blocks remaining", without ever
  /// making the caller wait for it.
  ///
  /// Two changes from awaiting it on a 30-second clock. It is **not awaited**;
  /// this runs inside `loadSyncedHeight`, on the poll the user is watching, and
  /// [MoneroBackend.daemonBlockChainHeight] can be a network round trip over
  /// whatever the connection is, Tor included ([MoneroBackend.walletStats]
  /// leaves it out for that reason). And it refetches when the *scan catches
  /// up* to the cached value rather than on a timer, so a fresh figure arrives
  /// exactly when the old one has stopped being an upper bound, and no request
  /// is made while the scan is still hours behind. Cake's
  /// `getNodeHeightOrUpdate` has the same shape and the same fire-and-forget.
  ///
  /// The interval survives as a backstop, so a chain that overtakes the wallet
  /// while it sits synced still updates.
  void _refreshDaemonHeightIfBehind() {
    if (!_isNodeMode || _daemonHeightFetchInFlight) return;

    final now = DateTime.now();
    final scanned = syncedHeight ?? 0;
    final cached = _daemonTargetHeight;
    final caughtUp = cached == null || scanned >= cached;
    final stale =
        _lastDaemonHeightFetch == null ||
        now.difference(_lastDaemonHeightFetch!) > _daemonHeightBackstop;
    if (!caughtUp && !stale) return;

    _lastDaemonHeightFetch = now;
    final future = _fetchDaemonHeight();
    _daemonHeightFetch = future;
    unawaited(future.whenComplete(() => _daemonHeightFetch = null));
  }

  Future<void> _fetchDaemonHeight() async {
    try {
      final wallet = _wallet;
      if (wallet == null || !_daemonInitialised) return;
      final height = await _backend.daemonBlockChainHeight(wallet);
      if (height > 0) {
        _daemonTargetHeight = height;
        // Re-decide now that there is something to compare against, rather than
        // leaving a wrong "synced" up until the next poll.
        _applySyncedFlag(_reportedSynchronized);
        notifyListeners();
      }
    } catch (e) {
      walletLog(LogLevel.warn, 'daemon height fetch failed: ${e.runtimeType}');
    }
  }

  Future<void>? _daemonHeightFetch;

  /// The in-flight daemon-height fetch, or null.
  ///
  /// Exposed because the fetch is deliberately *not* awaited by its caller: a
  /// test reading [syncBlocksRemaining] straight after `loadSyncedHeight()`
  /// would otherwise be racing it, and pumping the event loop for an unbounded
  /// number of turns is not an assertion. Awaiting this is.
  @visibleForTesting
  Future<void>? get daemonHeightFetch => _daemonHeightFetch;

  bool get _daemonHeightFetchInFlight => _daemonHeightFetch != null;

  static const _daemonHeightBackstop = Duration(minutes: 2);

  @override
  Future<void> loadUnlockedBalance() async {
    final wallet = _wallet;
    if (wallet == null || !_daemonInitialised) return;
    setUnlockedBalanceBaseUnits(await _backend.unlockedBalance(wallet));
  }

  @override
  Future<void> loadTotalBalance() async {
    final wallet = _wallet;
    if (wallet == null || !_daemonInitialised) return;
    setTotalBalanceBaseUnits(await _backend.balance(wallet));
  }

  @override
  Future<int> getCurrentHeight() async => _backend.blockchainHeight(await _walletManager());

  @override
  Future<int> getRestoreHeight() async {
    final wallet = _wallet;
    if (wallet != null) {
      final height = await _backend.getRefreshFromBlockHeight(wallet);
      if (height > 0) return height;
    }
    // Fallback for rebuilding the other mode's file from the seed on an
    // LWS↔node switch, where the backend reports 0.
    return await SharedPreferencesService.get<int>(prefKey('walletRestoreHeight')) ?? 0;
  }

  /// [MoneroBackend.synchronized], narrowed by what the heights say.
  ///
  /// A backend may raise the flag once its refresh thread has completed a pass
  /// (wallet2 does), which in node mode is not the same as the scan having
  /// reached the chain -- and a wallet rebuilt for an LWS->node switch sits at
  /// its restore height when it first goes up. Reporting "Synced" there is
  /// untrue, and it also hides the evidence: [syncBlocksRemaining] returns null
  /// once synced, so the block countdown that would have contradicted it
  /// disappears too.
  ///
  /// Only ever demotes, and only on positive evidence. An unknown daemon height
  /// leaves the flag as reported, so a node whose height read fails still
  /// reaches "synced" on the flag alone.
  bool _syncedGivenHeights(bool reported) {
    if (!reported || !_isNodeMode) return reported;
    final target = _daemonTargetHeight;
    final scanned = syncedHeight;
    if (target == null || scanned == null) return true;
    return scanned >= target;
  }

  void _applySyncedFlag(bool reported) {
    _reportedSynchronized = reported;
    setIsSynced(_syncedGivenHeights(reported));
  }

  /// Node-only: sync state flips on a native background thread,
  /// so it is polled here rather than waiting for the 20s refresh cycle. When it
  /// has just caught up, pull fresh stats immediately.
  ///
  /// One hop for both figures rather than two, and it tells nobody when nothing
  /// moved. Every `notifyListeners()` here reaches `WalletManager`, which
  /// debounces into a rebuild of every screen watching it; on a 3-second tick
  /// during a multi-hour scan that is a rebuild every 3 seconds to redraw
  /// identical numbers. Cake's tick opens with the same check.
  @override
  Future<void> pollSyncStatus() async {
    final wallet = _wallet;
    if (!_isNodeMode || wallet == null || !_daemonInitialised) return;

    final wasSynced = isSynced;
    final previousHeight = syncedHeight;

    final stats = await _backend.walletStats(wallet);
    // Height first: the narrowing in [_applySyncedFlag] reads it.
    setSyncedHeight(stats.blockChainHeight);
    _applySyncedFlag(stats.synchronized);
    _refreshDaemonHeightIfBehind();

    if (isSynced != wasSynced || stats.blockChainHeight != previousHeight) {
      notifyListeners();
    }

    if (!wasSynced && isSynced) await loadAllStats();
  }

  // ----- Transactions -----

  @override
  List<TxDetails> readTxHistory() {
    // The base calls this synchronously; the history is read asynchronously
    // into _cachedHistory by [refreshTxHistory].
    return _cachedHistory;
  }

  List<TxDetails> _cachedHistory = const [];

  /// The wallet file's attribute holding payments kept from an imported backup
  /// file ([keepPaymentDetails]): JSON, txid -> key and destinations.
  @visibleForTesting
  static const keptPaymentsAttribute = 'magic.keptPayments';

  /// [keptPaymentsAttribute] as read from the open wallet: null until read,
  /// and reset with the handle like [_txKeyCache].
  Map<String, BackedUpPayment>? _keptPayments;

  /// Set when [keptPaymentsAttribute] could not be parsed: nothing is kept
  /// then, rather than overwriting what is there.
  bool _keptPaymentsUnreadable = false;

  /// Transaction secret keys already fetched, by hash.
  ///
  /// Cleared with the wallet ([_closeOpenWallet]) and on commit, and never
  /// keyed on the native address; see the notes at both sites.
  final Map<String, String> _txKeyCache = {};

  /// Serialises [refreshTxHistory].
  ///
  /// It is reachable concurrently from three paths guarded by *different*
  /// in-flight flags; `refreshTask`→`loadAllStats` under `_refreshInFlight`,
  /// `pollSyncStatus`→`loadAllStats` on the sync transition under
  /// `_connectionCheckInFlight`, and `_retryConnectIfDue()`→`loadAllStats`
  /// **unawaited** under nothing at all; so no single one of those flags covers
  /// it. Two overlapping reads interleave index reads on one native history
  /// object and assign [_cachedHistory] twice. Cake guards the same thing with a
  /// mutex plus a re-entry flag.
  Future<void>? _historyRefreshInFlight;

  /// Reads the transaction list out of the wallet's own cache.
  Future<void> refreshTxHistory() async {
    // Never two reads at once (they would fight for the native object), but a
    // caller arriving during one is not handed its answer either: that read
    // may have started before what the caller is asking about (a payment the
    // feed just pushed). The read under way is followed by one more, and
    // every caller waits for that.
    final existing = _historyRefreshInFlight;
    if (existing != null) {
      _historyReadAgain = true;
      return existing;
    }

    final future = () async {
      do {
        _historyReadAgain = false;
        await _refreshTxHistoryOnce();
      } while (_historyReadAgain);
    }();
    _historyRefreshInFlight = future;
    try {
      await future;
    } finally {
      _historyRefreshInFlight = null;
    }
  }

  /// A caller asked during the history read under way; see [refreshTxHistory].
  bool _historyReadAgain = false;

  Future<void> _refreshTxHistoryOnce() async {
    final history = _history;
    final wallet = _wallet;
    if (history == null || wallet == null) return;

    await _backend.historyRefresh(history);

    // One isolate hop for the whole list, with the keys we already hold passed
    // in. A wallet with no spend key is asked for no keys at all: a backend may
    // refuse the lookup there and write the refusal onto the wallet's error
    // string ([MoneroBackend.historyTransactions]), which `openExisting` and
    // the restore paths read.
    final infos = await _backend.historyTransactions(
      wallet,
      history,
      knownTxKeys: _txKeyCache,
      withTxKeys: !_isBackgroundWallet && !_inBackgroundMode,
    );

    // The time each transaction was shown at before: the last read, or the
    // history saved with the wallet when nothing has been read since it opened.
    final shownBefore = <String, int>{
      for (final tx in txHistory) tx.hash: tx.timestamp,
      for (final tx in _cachedHistory) tx.hash: tx.timestamp,
    };
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;

    final out = <TxDetails>[];
    for (var i = 0; i < infos.length; i++) {
      final info = infos[i];
      _rememberTxKey(info);
      out.add(
        TxDetails(
          index: i,
          direction: info.direction,
          hash: info.hash,
          amountBaseUnits: info.amount,
          feeBaseUnits: info.fee,
          recipients: await _recipientsFor(wallet, info),
          accountIndex: info.subaddrAccount,
          subaddrIndexList: info.subaddrIndex
              .split(',')
              .map((s) => int.tryParse(s.trim()))
              .whereType<int>()
              .toList(),
          timestamp: shownTimestamp(info.timestamp, before: shownBefore[info.hash], now: now),
          height: info.blockHeight,
          confirmations: info.confirmations,
          // The transaction secret key, which is what both apps put here and
          // what Skylight's transaction screen offers the user to copy. It was
          // `paymentId`, a different value that proves nothing.
          key: info.txKey,
          // A send the backend gave up on: never mined, its inputs free again.
          status: info.isFailed ? TxStatus.failed : TxStatus.ok,
        ),
      );
    }

    // Newest first, matching what the UI expects.
    out.sort((a, b) => b.timestamp.compareTo(a.timestamp));
    _cachedHistory = out;
  }

  /// How far ahead of this device's clock a reported time may be and still be
  /// taken as real. A block's time may run up to two hours ahead of the
  /// network's; nothing real is a day ahead.
  static const _maxReportedAhead = Duration.secondsPerDay;

  /// The Unix seconds a transaction is shown and sorted at.
  ///
  /// A transaction not yet in a block has no block time. A backend may give it
  /// the time it was sent or seen, or a placeholder: lwsf gives the largest
  /// time it can hold (the smallest for a failed one) once the light-wallet
  /// server has synced it. Multiplied into milliseconds either one wraps
  /// around to the edge of 1970, which would put the send under "31 December"
  /// in the history until it was mined. 0 is no time either. In its place goes
  /// the time this wallet showed the transaction at [before] (the send time
  /// the backend reported before the server's sync replaced it, or when it was
  /// first seen), or [now] the first time.
  @visibleForTesting
  static int shownTimestamp(int reported, {int? before, required int now}) {
    bool real(int t) => t > 0 && t <= now + _maxReportedAhead;
    if (real(reported)) return reported;
    if (before != null && real(before)) return before;
    return now;
  }

  /// Caches [info]'s transaction key, including the *absence* of one, but not
  /// unconditionally.
  ///
  /// Caching a miss is what makes this worth having: an incoming transaction
  /// never has a key, so without it every incoming transaction is re-asked
  /// every cycle forever, and a backend may write each miss onto the wallet's
  /// error string, as wallet2 writes "no tx keys found for this txid". Cake had
  /// to whitelist that exact string at an unrelated call site because of it.
  ///
  /// But "written at construction time, never appears later" describes a
  /// restored wallet, not the API. A transient miss; the wallet busy, a status
  /// error left by an unrelated call, a transaction whose key has not reached
  /// the store yet; cached as permanent loses the transaction secret key,
  /// which is exactly what a user needs to prove a payment. So an outgoing
  /// transaction with no confirmations is never negative-cached: it is the one
  /// case where the key is expected to arrive shortly, and it is the case a
  /// user is most likely to ask about. (Cake caches it anyway; this is a
  /// deliberate divergence.) [commitTx] clears the cache for the same reason.
  void _rememberTxKey(NativeTxInfo info) {
    if (_isBackgroundWallet || _inBackgroundMode) return;
    if (info.txKey.isEmpty && info.direction == txDirectionOutgoing && info.confirmations == 0) {
      return;
    }
    _txKeyCache[info.hash] = info.txKey;
  }

  /// Who a transaction paid, or which of our addresses received it.
  ///
  /// Monero does not put this on the chain in a form a wallet can read back, so
  /// the two directions come from different places:
  ///
  ///  - **Outgoing**: the destinations the wallet recorded when it built the
  ///    transaction. Empty for one sent from another device on the same seed,
  ///    because there is nothing to recover them from.
  ///  - **Incoming**: derived from the subaddress the funds landed on, which is
  ///    the receiving address the sender was given.
  Future<List<TxRecipient>> _recipientsFor(NativeHandle wallet, NativeTxInfo info) async {
    if (info.direction == txDirectionOutgoing) {
      return [for (final d in info.destinations) TxRecipient(d.address, d.amount)];
    }

    // An incoming transaction can credit more than one subaddress; the amount
    // per subaddress is not broken out, so the whole amount is reported against
    // the first one rather than invented per address.
    final indices = info.subaddrIndex
        .split(',')
        .map((s) => int.tryParse(s.trim()))
        .whereType<int>()
        .toList();
    if (indices.isEmpty) return const [];

    final address = await _backend.address(
      wallet,
      accountIndex: info.subaddrAccount,
      addressIndex: indices.first,
    );
    if (address.isEmpty) return const [];
    return [TxRecipient(address, info.amount)];
  }

  @override
  Future<void> loadTxHistory({bool persistCount = true}) async {
    await refreshTxHistory();
    await _loadKeptPayments();
    await super.loadTxHistory(persistCount: persistCount);
    if (_wallet != null && _viewOnlyLws == null) await loadUnusedSubaddressIndex();
  }

  // ----- Payment details kept from an imported backup file -----
  //
  // The backend keeps a transaction's key and destinations only for one it
  // built itself. For a payment sent from another device, or before a
  // restore, they come from a backup file; the wallet file's cache attributes
  // keep them (as the backend keeps its own transaction keys, user data that a
  // rescan does not clear), in node and LWS mode alike.

  @override
  BackedUpPayment? keptPaymentDetails(String txid) => _keptPayments?[txid];

  @override
  Future<bool> keepPaymentDetails(Map<String, BackedUpPayment> payments) async {
    final wallet = _wallet;
    // The spend wallet only: a background wallet's file has its user data
    // cleared by design.
    if (wallet == null || _isBackgroundWallet || _inBackgroundMode) return false;
    await _loadKeptPayments();
    final kept = _keptPayments;
    if (kept == null || _keptPaymentsUnreadable) return false;

    final merged = Map.of(kept);
    var changed = false;
    payments.forEach((txid, p) {
      final had = merged[txid];
      final recipients = had != null && had.recipients.isNotEmpty ? had.recipients : p.recipients;
      final key = had != null && had.txKey.isNotEmpty ? had.txKey : p.txKey;
      if (recipients.isEmpty && key.isEmpty) return;
      if (had != null && identical(recipients, had.recipients) && key == had.txKey) return;
      merged[txid] = BackedUpPayment(recipients: recipients, txKey: key);
      changed = true;
    });
    if (!changed) return true;

    final encoded = jsonEncode({
      'v': 1,
      'payments': {
        for (final e in merged.entries)
          e.key: {
            if (e.value.txKey.isNotEmpty) 'key': e.value.txKey,
            'to': [for (final r in e.value.recipients) r.toJson()],
          },
      },
    });
    if (!await _backend.setCacheAttribute(wallet, keptPaymentsAttribute, encoded)) return false;
    _keptPayments = merged;
    return store();
  }

  /// Reads [keptPaymentsAttribute] once per open wallet.
  Future<void> _loadKeptPayments() async {
    final wallet = _wallet;
    if (_keptPayments != null || wallet == null || _isBackgroundWallet || _inBackgroundMode) {
      return;
    }
    final raw = await _backend.cacheAttribute(wallet, keptPaymentsAttribute);
    if (!identical(wallet, _wallet)) return;
    _keptPaymentsUnreadable = false;
    if (raw.isEmpty) {
      _keptPayments = {};
      return;
    }
    try {
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      _keptPayments = {
        for (final e in (decoded['payments'] as Map<String, dynamic>).entries)
          e.key: BackedUpPayment(
            recipients: [
              for (final r in (e.value as Map<String, dynamic>)['to'] as List<dynamic>)
                TxRecipient.fromJson(r as Map<String, dynamic>),
            ],
            txKey: (e.value as Map<String, dynamic>)['key'] as String? ?? '',
          ),
      };
    } catch (e) {
      walletLog(LogLevel.warn, 'Kept payment details are unreadable: $e');
      _keptPayments = {};
      _keptPaymentsUnreadable = true;
    }
  }

  @override
  String getPrimaryAddress() => _primaryAddress;
  String _primaryAddress = '';

  /// Caches the primary address; the base's [getPrimaryAddress] is synchronous.
  Future<void> loadPrimaryAddress() async {
    final wallet = _wallet;
    if (wallet == null) return;
    _primaryAddress = await _backend.address(wallet);
  }

  /// The wallet's private view key, or empty when no wallet is open.
  ///
  /// Surfaced for one screen: a light-wallet server has to be given this key to
  /// scan for the wallet, so an LWS user must be able to read it out of the app
  /// and hand it over. That is the only legitimate reason to expose it, and the
  /// [MoneroBackend] seam otherwise keeps it out of reach.
  ///
  /// **Never log the return value**, not truncated, not fingerprinted. It is
  /// not a spend key, but anyone holding it sees every transaction this wallet
  /// has ever received.
  ///
  /// Deliberately not cached. The primary address is public and gets a field;
  /// this is read on demand so it is not sitting in the object between the two
  /// moments a user asks for it.
  Future<String> readSecretViewKey() async {
    final wallet = _wallet;
    if (wallet == null) return '';
    return _backend.secretViewKey(wallet);
  }

  /// Empty while the spend key is out of memory (background mode): a backend
  /// may answer a key of zeros there ([MoneroBackend.secretSpendKey]), which
  /// must never be shown or written down. Waits first for a return from it
  /// that is under way.
  Future<String> readSecretSpendKey() async {
    await waitForSpendKeys();
    final wallet = _wallet;
    if (wallet == null || _inBackgroundMode) return '';
    return _backend.secretSpendKey(wallet);
  }

  Future<String> readPublicViewKey() async {
    final wallet = _wallet;
    if (wallet == null) return '';
    return _backend.publicViewKey(wallet);
  }

  Future<String> readPublicSpendKey() async {
    final wallet = _wallet;
    if (wallet == null) return '';
    return _backend.publicSpendKey(wallet);
  }

  /// The 25-word legacy (electrum) seed. Present for any wallet; a bip39/
  /// polyseed origin is not recoverable from it (see readPolyseed / SeedStore).
  /// Empty while the spend key is out of memory, as [readSecretSpendKey].
  Future<String> readLegacySeed() async {
    await waitForSpendKeys();
    final wallet = _wallet;
    if (wallet == null || _inBackgroundMode) return '';
    return _backend.seed(wallet);
  }

  Future<String> readPolyseed() async {
    await waitForSpendKeys();
    final wallet = _wallet;
    if (wallet == null || _inBackgroundMode) return '';
    return _backend.getPolyseed(wallet);
  }

  @override
  String? getReceiveAddress() {
    // A fresh subaddress per payment is the whole point of subaddresses; fall
    // back to the primary only when the server can't serve them.
    return unusedSubaddress?.address ?? (_primaryAddress.isEmpty ? null : _primaryAddress);
  }

  String? _subaddressCache;

  /// The subaddress to hand out, together with the index it actually is.
  ///
  /// One value rather than two getters: a caller that reads the index and the
  /// address separately can label an address with an index it does not belong
  /// to. [unusedSubaddressIndex] is the index the wallet is aiming for; this is
  /// the one it resolved, and the two differ whenever the server would not
  /// provision the next index.
  ///
  /// Null when there is nothing to hand out: the server can't serve
  /// subaddresses, nothing is resolved yet, or the only index the server
  /// accepted is 0 -- which is the primary address, not a subaddress.
  ({int index, String address})? get unusedSubaddress {
    if (_serverSupportsSubaddresses != true) return null;
    final index = _effectiveSubaddressIndex;
    final address = _subaddressCache;
    if (index == null || index < 1 || address == null) return null;
    return (index: index, address: address);
  }

  /// The next unused subaddress, or null when the server can't serve them.
  /// Unlike [getReceiveAddress] there is no primary-address fallback; the
  /// receive screen toggles between this and the primary itself.
  String? getUnusedSubaddress() => unusedSubaddress?.address;

  @override
  RotatingAddressKind get rotatingAddressKind => RotatingAddressKind.subaddress;

  /// Subaddresses of account 0 derived for [loadUsedReceiveAddresses], by
  /// index: each is a native call, and an index's address never changes.
  final Map<int, String> _usedSubaddresses = {};

  /// Every subaddress of account 0 that has received a transaction. Spends from
  /// a subaddress also carry its index ([TxDetails.subaddrIndexList] on an
  /// outgoing entry names the subaddresses spent from), so only incoming
  /// entries count, and index 0, the primary address, is left out.
  ///
  /// **Known limitation:** a backend may list a transaction that paid two
  /// subaddresses once, with every index and only the total, as the oxide
  /// backend does in both modes (wallet2's node mode lists two entries, each
  /// with its own index and amount). The whole amount, and the transaction,
  /// are then credited to the first index, as [_recipientsFor] attributes it
  /// in the transaction's details, rather than split by a guess; the other
  /// subaddresses it paid show no receipt from it, and one that only ever
  /// received that way is missing from the list.
  @override
  Future<List<UsedReceiveAddress>> loadUsedReceiveAddresses() async {
    final receipts = <AddressReceipt>[];
    for (final tx in txHistory) {
      if (tx.direction != txDirectionIncoming || tx.accountIndex != 0) continue;
      final index = tx.subaddrIndexList.isEmpty ? null : tx.subaddrIndexList.first;
      if (index == null || index < 1) continue;
      final address =
          tx.recipients.where((r) => !r.isChange).firstOrNull?.address ??
          await _subaddressAt(index);
      if (address == null || address.isEmpty) continue;
      receipts.add((
        address: address,
        index: index,
        amountBaseUnits: tx.amountBaseUnits,
        txHash: tx.hash,
        timestamp: tx.timestamp,
      ));
    }
    return summarizeReceipts(receipts);
  }

  Future<String?> _subaddressAt(int index) async {
    final known = _usedSubaddresses[index];
    if (known != null) return known;
    final wallet = _wallet;
    if (wallet == null) return null;
    final address = await _backend.address(wallet, accountIndex: 0, addressIndex: index);
    if (address.isNotEmpty) _usedSubaddresses[index] = address;
    return address;
  }

  /// The network this wallet's addresses belong to.
  ///
  /// Both apps ship Monero mainnet only. Named so the wallet factory and the
  /// address validator cannot disagree about it.
  int get networkType => _networkTypeOverride ?? MoneroConsts.mainnetNetworkType;

  /// Payable by this wallet: [_hasAddressForm] checks its characters and
  /// length, then the backend decodes it and checks its checksum and network.
  @override
  bool isAddressValid(String address) {
    if (!_hasAddressForm(address)) return false;
    return _backend.addressValid(address, networkType);
  }

  /// Whether [address] has the form of a Monero address: only characters of
  /// Monero's base58 alphabet, and 95 of them (a standard address or a
  /// subaddress) or 106 (an integrated address). Checked before any address
  /// goes to the backend, so that what it judges is what the screens show: a
  /// backend that reads a NUL-terminated copy would take an address followed
  /// by U+0000 and anything at all as the address alone. The alphabet also
  /// refuses spaces, line breaks and invisible characters. Prefix, checksum
  /// and network stay the backend's to judge.
  static bool _hasAddressForm(String address) =>
      (address.length == _addressLength || address.length == _integratedAddressLength) &&
      _base58.hasMatch(address);

  static const _addressLength = 95;
  static const _integratedAddressLength = 106;
  static final _base58 = RegExp(r'^[1-9A-HJ-NP-Za-km-z]+$');

  /// The fee a payment of [amountBaseUnits] to [destinationAddress] would
  /// carry at [priority] ([MoneroBackend.estimateTransactionFee]), or null when
  /// there is none to give: no open wallet, a destination that is not an
  /// address, or a backend that could not estimate. Each of those is logged,
  /// with the backend's reason when it gave one; the send screen shows no fee.
  @override
  Future<BigInt?> estimateFee(
    String destinationAddress,
    BigInt amountBaseUnits, {
    int priority = 0,
  }) async {
    final wallet = _wallet;
    if (wallet == null) {
      walletLog(LogLevel.warn, 'estimateFee: no open wallet');
      return null;
    }
    if (!_hasAddressForm(destinationAddress)) {
      walletLog(LogLevel.warn, 'estimateFee: the destination is not a Monero address');
      return null;
    }
    try {
      final fee = await _backend.estimateTransactionFee(
        wallet,
        destinations: [destinationAddress],
        amounts: [amountBaseUnits],
        priority: priority,
      );
      // Null is no estimate with no reason given for it; a backend that has a
      // reason throws it instead (below). Logged because the caller cannot
      // tell this apart from a fee of zero, and the send screen renders it as
      // a bare dash with no error of any kind.
      if (fee == null) walletLog(LogLevel.warn, 'estimateFee: none ${_feeContext(priority)}');
      return fee;
    } catch (e) {
      // The backend could not estimate, and [e] says why (no connection, no
      // fee rate, too little unlocked balance). The reason goes to the log;
      // the caller gets no estimate, exactly as for a null.
      walletLog(LogLevel.warn, 'estimateFee threw ${_feeContext(priority)}: $e');
      return null;
    }
  }

  /// The state that decides whether an estimate can succeed at all. Carries no
  /// destination or amount; neither is needed to tell these failures apart.
  String _feeContext(int priority) =>
      'for priority $priority (node=$_isNodeMode, daemon=$_daemonInitialised, '
      'connected=$isConnected, synced=$isSynced)';

  @override
  Future<PendingTransaction> createTx(
    String destinationAddress,
    BigInt amountBaseUnits,
    bool isSweepAll, {
    int priority = 0,
  }) async {
    await waitForSpendKeys();
    final wallet = _wallet;
    if (wallet == null) throw Exception('No open Monero wallet.');
    // The Send forms check the address first; this holds for any caller that
    // does not, so the build never pays a different address than the confirm
    // sheet shows ([_hasAddressForm]).
    if (!_hasAddressForm(destinationAddress)) {
      throw const TxBuildFailure(
        TxBuildProblem.other,
        detail: 'the destination is not a Monero address',
      );
    }

    // Amount and destination are never logged.
    walletLog(
      LogLevel.info,
      'Creating tx to ${Redact.id(destinationAddress)} '
      '${Redact.amount(amountBaseUnits)} sweep=$isSweepAll',
    );

    // Read before the build too: the build can wait on the server long enough
    // for a connect to finish meanwhile.
    final wasConnected = isConnected;

    // The fee is the backend's, chosen from `priority` and the server's fee
    // rate. Nothing in Dart picks it and nothing here bounds it. It comes back
    // on the pending-tx handle and is reported as `feeBaseUnits` for the
    // application to show and judge.
    final handle = await _backend.createTransaction(
      wallet,
      destinations: [destinationAddress],
      amounts: [amountBaseUnits],
      isSweepAll: isSweepAll,
      mixinCount: MoneroConsts.mixinCount,
      priority: priority,
    );

    final error = await _backend.pendingTxErrorString(handle);
    if (error.isNotEmpty) {
      walletLog(LogLevel.error, 'Failed to create transaction: $error');
      // Without a connection a build fails for want of fees, a login or
      // decoys, in the transport's words (lwsf's "Tx construction: ...", a
      // bare socket error), which tell the user nothing. An account awaiting
      // the server's approval has its own state and screen, so it is not
      // reported as a lost connection.
      final notConnected = (!wasConnected || !isConnected) && lwsPendingApproval == null;
      throw TxBuildFailure(
        notConnected ? TxBuildProblem.notConnected : TxBuildProblem.other,
        detail: error,
      );
    }

    return MoneroPendingTransaction(
      handle: handle,
      amountBaseUnits: await _backend.pendingTxAmount(handle),
      feeBaseUnits: await _backend.pendingTxFee(handle),
    );
  }

  @override
  Future<void> commitTx(PendingTransaction tx, String destinationAddress) async {
    final pending = tx as MoneroPendingTransaction;

    // Read before the broadcast: the handle's ids are what the backup record
    // is keyed on.
    final txids = await _txIdsForBackup(pending);

    final committed = await _backend.commitPendingTx(pending.handle);
    // From here the transaction may be in the network. A backend that cannot
    // say how the commit ended (its handle gone with the wallet, say) has
    // left the outcome unknown, which is what the user must be told: a bare
    // unknown error, with the send sheet still open, invites paying twice.
    final int status;
    final String error;
    try {
      status = await _backend.pendingTxStatus(pending.handle);
      error = await _backend.pendingTxErrorString(pending.handle);
    } catch (e) {
      walletLog(LogLevel.error, 'commit outcome unreadable: result=$committed: $e');
      throw const BroadcastFailure(
        BroadcastOutcome.unknown,
        detail: 'the broadcast was not confirmed; the transaction may or may not be in the network',
      );
    }
    final cleanError = error == 'Schema expected string' ? '' : error;

    // Gated on commit result and status too: a broadcast can fail with an empty
    // errorString, and reporting that as sent is the worst outcome.
    final failed = !committed || status != 0 || cleanError.isNotEmpty;
    if (failed) {
      walletLog(LogLevel.error, 'commit failed: result=$committed status=$status');
      if (_isDefiniteDaemonRejection(cleanError)) {
        throw FormatException(cleanError); // nothing moved; keep the reason
      }
      if (_isConnectionNeverEstablished(cleanError)) {
        throw const RequestNotSentException(); // nothing sent; safe to retry
      }
      throw const BroadcastFailure(
        BroadcastOutcome.unknown,
        detail: 'the broadcast was not confirmed; the transaction may or may not be in the network',
      );
    }

    // The new transaction key must survive, and any stale negative cache entry
    // for this hash would now be wrong, so drop the cache.
    _txKeyCache.clear();

    await _recordSentPayment(pending, txids, destinationAddress);

    // Best-effort: the tx is already out, so a sync/store failure here must not
    // turn a successful send into a thrown failure.
    try {
      await refresh();
      await store();
      await Future.wait([loadTotalBalance(), loadUnlockedBalance()]);
      await loadTxHistory();
      await persistWalletSnapshot();
      await persistCache();
    } catch (e) {
      walletLog(LogLevel.warn, 'post-broadcast bookkeeping failed: ${e.runtimeType}');
    }
    notifyListeners();
  }

  /// A *definite* daemon rejection (nothing moved). An allowlist, not a denylist:
  /// anything unrecognised falls through to unknown, the safe default.
  static bool _isDefiniteDaemonRejection(String error) {
    if (error.isEmpty) return false;
    final e = error.toLowerCase();
    return e.contains('double spend') ||
        e.contains('double-spend') ||
        e.contains('not possible') ||
        e.contains('too big') ||
        e.contains('too large') ||
        e.contains('ring size') ||
        e.contains('mixin') ||
        e.contains('overspend') ||
        e.contains('fee too low') ||
        e.contains('rejected');
  }

  /// The connection never opened, so nothing was transmitted (safe to retry).
  /// Narrow on purpose: a timeout or dropped connection could be mid-send, so
  /// those stay unknown rather than risk a double-send.
  static bool _isConnectionNeverEstablished(String error) {
    if (error.isEmpty) return false;
    final e = error.toLowerCase();
    return e.contains('host not found') ||
        e.contains('could not resolve') ||
        e.contains('name not resolved') ||
        e.contains('name or service not known') ||
        e.contains('nodename nor servname') ||
        e.contains('no address associated') ||
        e.contains('connection refused') ||
        e.contains('could not connect') ||
        e.contains("couldn't connect") ||
        e.contains('failed to connect') ||
        e.contains('no route to host') ||
        e.contains('network is unreachable');
  }

  Future<List<String>> _txIdsForBackup(MoneroPendingTransaction pending) async {
    if (MetadataBackup.instance == null) return const [];
    try {
      return await _backend.pendingTxIds(pending.handle);
    } catch (e) {
      walletLog(LogLevel.warn, 'Could not read the pending transaction id: $e');
      return const [];
    }
  }

  /// Hands a payment just broadcast to the metadata backup, with its
  /// destination and transaction key.
  ///
  /// Ideally this record is written before the broadcast; [MoneroBackend] has
  /// no way to read a pending transaction's keys, so it is written straight
  /// after, before the refresh and store below. A payment the backend split
  /// into several transactions ([MoneroBackend.pendingTxIds]) is left to the
  /// history scan, which knows each one's amounts.
  Future<void> _recordSentPayment(
    MoneroPendingTransaction pending,
    List<String> txids,
    String destinationAddress,
  ) async {
    final backup = MetadataBackup.instance;
    final wallet = _wallet;
    if (backup == null || wallet == null || txids.length != 1) return;
    try {
      final txid = txids.single;
      backup.outgoingPaymentSent(
        this,
        txid: txid,
        accountIndex: 0,
        fee: pending.feeBaseUnits,
        recipients: [TxRecipient(destinationAddress, pending.amountBaseUnits)],
        txKey: await _backend.txKey(wallet, txid),
      );
    } catch (e) {
      walletLog(LogLevel.warn, 'Could not hand the payment to the backup: $e');
    }
  }

  // ----- Subaddresses -----

  Future<void> loadPersistedSubaddressState() async {
    _serverSupportsSubaddresses = await SharedPreferencesService.get<bool>(
      prefKey('serverSupportsSubaddresses'),
    );
    _unusedSubaddressIndex = await SharedPreferencesService.get<int>(
      prefKey('unusedSubaddressIndex'),
    );
    _unusedSubaddressIndexIsSupported = await SharedPreferencesService.get<bool>(
      prefKey('unusedSubaddressIndexIsSupported'),
    );
  }

  Future<void> setUnusedSubaddressIndex(int? index, {bool? isSupported}) async {
    _unusedSubaddressIndex = index;
    if (index == null) {
      await SharedPreferencesService.remove(prefKey('unusedSubaddressIndex'));
    } else {
      await SharedPreferencesService.set<int>(prefKey('unusedSubaddressIndex'), index);
    }

    if (isSupported != null) {
      _unusedSubaddressIndexIsSupported = isSupported;
      await SharedPreferencesService.set<bool>(
        prefKey('unusedSubaddressIndexIsSupported'),
        isSupported,
      );
    }

    // After both fields are settled, because the address depends on each.
    await _refreshSubaddressCache();
    notifyListeners();
  }

  Future<void> setServerSupportsSubaddresses(bool value) async {
    _serverSupportsSubaddresses = value;
    await SharedPreferencesService.set<bool>(prefKey('serverSupportsSubaddresses'), value);
    notifyListeners();
  }

  /// The address index [getReceiveAddress] should hand out, or null.
  ///
  /// When the server could not provision the next index, fall back one:
  /// normally the highest index known to have received, which the server
  /// already scans, and which the receive screen then says is a used address. Handing out an
  /// unprovisioned subaddress means the payment arrives and the light-wallet
  /// server never reports it.
  int? get _effectiveSubaddressIndex {
    final index = _unusedSubaddressIndex;
    if (index == null) return null;
    return _unusedSubaddressIndexIsSupported == false ? index - 1 : index;
  }

  /// Resolves the current subaddress once, so the synchronous
  /// [getReceiveAddress] has something to return.
  Future<void> _refreshSubaddressCache() async {
    final wallet = _wallet;
    final index = _effectiveSubaddressIndex;
    // `< 1`, not `< 0`: index 0 of account 0 is the primary address, which
    // `_effectiveSubaddressIndex` reaches by stepping back from index 1. It is
    // not a subaddress and must never be cached as one.
    if (wallet == null || index == null || index < 1) {
      _subaddressCache = null;
      return;
    }
    _subaddressCache = await _backend.address(wallet, accountIndex: 0, addressIndex: index);
  }

  /// Whether this server can serve subaddresses at all.
  ///
  /// A full node scans locally and always can. An LWS server has to be asked,
  /// and the answer is cached in prefs because the probe costs a round trip that
  /// carries the view key.
  Future<void> loadSubaddressSupport() async {
    if (_isNodeMode) {
      await setServerSupportsSubaddresses(true);
      return;
    }

    try {
      await setServerSupportsSubaddresses(await isSubaddressSupported(1));
    } catch (e) {
      // Best-effort: a server that cannot answer leaves the flag as it was, and
      // getReceiveAddress falls back to the primary address.
      walletLog(LogLevel.warn, 'subaddress support probe failed: ${e.runtimeType}');
    }
  }

  /// Picks the subaddress the receive screen shows, and asks the server to
  /// provision it: the one after the highest index of account 0 known to have
  /// received, or 1 when none has (index 0 is the primary address).
  ///
  /// Handing out a fresh index per payment is the whole point of subaddresses;
  /// reusing one links the two payments to each other for the sender. So the
  /// index goes one past the highest used, never back into a gap below it: a
  /// gap is not known to be unused, only not yet paid (it may have been handed
  /// out, by this copy of the wallet or another), and stopping in one let a
  /// wallet whose index pointed past its gaps keep showing an address after it
  /// was paid. "Known to have received" is the transaction history; a spend
  /// from a subaddress names its index too, and it received first.
  ///
  /// Both histories count: the one last read from the wallet, and [txHistory],
  /// the one shown. At startup the second is the list saved last run, and the
  /// first is empty until a light-wallet server answers.
  Future<void> loadUnusedSubaddressIndex() async {
    var highestUsed = 0;
    for (final tx in [...txHistory, ...readTxHistory()]) {
      if (tx.accountIndex != 0) continue;
      for (final index in tx.subaddrIndexList) {
        if (index > highestUsed) highestUsed = index;
      }
    }
    var nextSubaddrIndex = highestUsed + 1;

    // The index only ever moves forward: the history can be incomplete, and a
    // subaddress already shown may have been handed out. Never regress it. The
    // index pref is shared across LWS and node, so right after an LWS→node
    // switch the node's not-yet-synced (empty) history would otherwise reset
    // it to 1 and hand out an already-used address until the next restart.
    final current = _unusedSubaddressIndex;
    if (current != null && current > nextSubaddrIndex) {
      nextSubaddrIndex = current;
    }

    // A node provisions nothing; every index is already scannable. Asserted
    // *before* the unchanged-index early return below, because the index and
    // the supported flag have different lifetimes: the index is deliberately
    // shared across LWS and node, while the flag describes one server. An LWS
    // that ran out of subaddresses leaves `isSupported: false` persisted, and
    // if the index happens not to move across the switch, an early return here
    // would carry that `false` into node mode -- where the receive screen shows
    // "you have reached the maximum number of subaddresses supported by this
    // server" about a node that has no such limit.
    if (_isNodeMode) {
      if (_unusedSubaddressIndex != nextSubaddrIndex || _unusedSubaddressIndexIsSupported != true) {
        await setUnusedSubaddressIndex(nextSubaddrIndex, isSupported: true);
      }
      return;
    }

    if (_unusedSubaddressIndex == nextSubaddrIndex) return;

    try {
      final isSupported = await isSubaddressSupported(nextSubaddrIndex);
      await setUnusedSubaddressIndex(nextSubaddrIndex, isSupported: isSupported);
    } catch (e) {
      walletLog(LogLevel.warn, 'unused subaddress probe failed: ${e.runtimeType}');
    }
  }

  /// Asks the LWS server to provision `(0, [subaddrIndex])` via
  /// `upsert_subaddrs`, and reports whether it accepted.
  ///
  /// **This request carries the private view key**, which is why it fails closed
  /// rather than falling back to clearnet: a connection configured for Tor with
  /// no Tor available must not send it, and neither must one configured for a
  /// custom SOCKS proxy. Skylight only proxied the Tor case and went direct when
  /// a custom proxy port was set. Both are honoured here.
  Future<bool> isSubaddressSupported(int subaddrIndex) async {
    final wallet = _wallet;
    if (wallet == null) throw StateError('Wallet is not open.');

    // Scheme derived like the daemon connection: https for a routable host,
    // plaintext only for an onion or local one.
    final proto = _addressRequiresSsl(connectionAddress) ? 'https' : 'http';
    final url = Uri.parse('$proto://$connectionAddress/upsert_subaddrs');

    // Node mode has no light-wallet server to talk to and no reason to send the
    // key anywhere, so refuse rather than trusting the address to be an LWS one.
    // The mode and the address are bound together now, but this is the request
    // that pays for a mismatch, so it asserts the mode rather than assuming it.
    if (_isNodeMode) {
      throw StateError('Refusing to send the view key: this wallet is in node mode.');
    }

    // Carries the private view key, so check before `secretViewKey` reads it.
    // `viaTor` must be the route actually taken — Tor's port or the custom SOCKS
    // proxy resolved below — not just `connectionUseTor`. Both callers read a
    // throw as "no subaddress support" and fall back to the primary address.
    requireConfidentialChannel(
      url,
      carrying: 'the private view key',
      viaTor: connectionUseTor || connectionProxyPort.isNotEmpty,
    );

    final body = jsonEncode({
      'address': getPrimaryAddress(),
      'view_key': await _backend.secretViewKey(wallet),
      'subaddrs': [
        {
          'key': 0,
          'value': [
            [0, subaddrIndex],
          ],
        },
      ],
      'get_all': false,
    });

    // The endpoint is the user's own configuration and worth logging. The
    // primary address is not, and the view key must never be logged.
    walletLog(
      LogLevel.info,
      'upsert_subaddrs $url for index $subaddrIndex '
      '(address ${Redact.id(getPrimaryAddress())}, view key ${Redact.secret})',
    );

    ({InternetAddress host, int port})? proxyInfo;
    if (connectionUseTor) {
      proxyInfo = await TorSettingsService.sharedInstance.getProxy();
      if (proxyInfo == null) {
        throw Exception('Connection requires Tor but no Tor proxy is available.');
      }
    } else if (connectionProxyPort.isNotEmpty) {
      final port = int.tryParse(connectionProxyPort);
      if (port == null) {
        throw Exception('Connection has a proxy port that is not a number.');
      }
      proxyInfo = (host: InternetAddress.loopbackIPv4, port: port);
    }

    var httpStatus = 0;
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        if (proxyInfo != null) {
          final response = await makeSocksHttpRequest(
            'POST',
            url.toString(),
            proxyInfo,
            body: body,
            maxBytes: maxProbeResponseBytes,
            timeout: const Duration(seconds: 20),
            securityContext: url.scheme == 'https' ? await CaBundle.securityContext() : null,
          );
          httpStatus = response.statusCode;
        } else {
          httpStatus = await postJson(url, body).timeout(const Duration(seconds: 5));
        }
        break;
      } catch (e) {
        if (attempt == 2) {
          walletLog(LogLevel.warn, 'upsert_subaddrs failed after 3 attempts: ${e.runtimeType}');
          rethrow;
        }
      }
    }

    final result = httpStatus == 200;
    walletLog(LogLevel.info, 'upsert_subaddrs index $subaddrIndex: $result (status $httpStatus)');
    return result;
  }

  /// Unproxied POST, injected so the probe is testable.
  ///
  /// The proxied path already goes through `makeSocksHttpRequest`, which a test
  /// cannot intercept either; this is the seam for both. Returns the status code.
  @visibleForTesting
  Future<int> Function(Uri url, String body) postJson = _postJson;

  static Future<int> _postJson(Uri url, String body) async {
    // The request carries the view key, so it trusts the same CA set as the
    // wallet's own connection to this server.
    final client = HttpClient(
      context: url.scheme == 'https' ? await CaBundle.securityContext() : null,
    );
    try {
      final request = await client.postUrl(url);
      request.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
      // Set Content-Length explicitly. Left to `write()`, HttpClient streams the
      // body as Transfer-Encoding: chunked, which the monero-lws server rejects
      // with a 500; package:http (Skylight's old path) always sent a length.
      final bytes = utf8.encode(body);
      request.contentLength = bytes.length;
      request.add(bytes);
      final response = await request.close();
      await response.drain<void>();
      return response.statusCode;
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<void> load() async {
    // A view-only check has no wallet for the subaddress probes to read.
    if (_viewOnlyLws != null) return super.load();
    await loadPersistedSubaddressState();
    await loadPrimaryAddress();
    await super.load();
    // After the sync, because the unused index is derived from the transaction
    // history and both probes need an open connection.
    await loadSubaddressSupport();
    await loadUnusedSubaddressIndex();
    // The cache is runtime-only; repopulate it every load so a reload with an
    // unchanged index (loadUnusedSubaddressIndex early-returns) still resolves
    // a subaddress rather than leaving getUnusedSubaddress null.
    await _refreshSubaddressCache();
    notifyListeners();
  }
}
