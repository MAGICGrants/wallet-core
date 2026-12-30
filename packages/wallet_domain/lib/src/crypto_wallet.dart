import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:wallet_infra/wallet_infra.dart';

import 'alias.dart';
import 'amounts.dart';
import 'app_config.dart';
import 'background_sync_mode.dart';
import 'metadata_backup.dart';
import 'payment_uri.dart';
import 'receive/used_receive_address.dart';
import 'seed/seed.dart';
import 'stores/tx_notification_store.dart';
import 'stores/wallet_cache_store.dart';
import 'tx/tx_details.dart';
import 'tx/tx_notifications.dart';
import 'wallet_files.dart';

/// Transaction direction, matching monero_c's convention.
const int txDirectionIncoming = 0;
const int txDirectionOutgoing = 1;

/// Called when a wallet first sees an incoming transaction it has not
/// announced. The app supplies this; the core does not depend on a
/// notification plugin.
typedef IncomingTxNotifier = void Function(TxDetails tx, String coinSymbol);

/// [message] with every domain name in it replaced by [alias]'s fingerprint
/// ([Redact.id]), for logging why an alias lookup failed. The resolver's errors
/// can quote the alias in any form it queried (as typed, with `@` as a dot,
/// prefixed `oa2pay.`, in punycode, with a trailing dot), so every name is
/// redacted rather than the spellings this side knows.
@visibleForTesting
String withoutDomainNames(String message, String alias) => message.replaceAll(
  RegExp(r'(?:[a-z0-9_-]+[.@])+[a-z][a-z0-9-]+\.?', caseSensitive: false),
  Redact.id(alias),
);

/// Coin-agnostic base for a single-currency wallet.
///
/// Subclasses implement the abstract hooks to talk to a specific chain;
/// everything concrete here is the shared lifecycle: connection state,
/// persistence, the refresh cadence and change notification.
///
/// Subclass this to add a coin. Override the metadata getters, the open/restore
/// path and the send path; the lifecycle below is shared. Non-obvious rules are
/// commented at the member they apply to.
abstract class CryptoWallet with ChangeNotifier {
  CryptoWallet() {
    _startTimers();
  }

  // ----- Injected app services -----

  /// Set by the app. Left null, incoming transactions are simply not announced.
  static IncomingTxNotifier? incomingTxNotifier;

  /// Set by the app when alias resolution is wired up. See `alias.dart`; it
  /// must resolve outside monero_c, over Tor, with OA2 support.
  static AliasResolver? aliasResolver;

  @visibleForTesting
  static void resetInjectablesForTesting() {
    incomingTxNotifier = null;
    aliasResolver = null;
  }

  // ----- Coin metadata (subclass) -----

  String get coinSymbol;

  /// The blockchain this wallet settles on. Identical for a chain's native coin
  /// and its tokens, both Ether and Dai report "Ethereum", so this is the
  /// name to use wherever the network is what matters: addresses, connections,
  /// explorers, address validity.
  String get blockchainName;

  /// The asset the holder owns, for anything that names a holding: asset lists,
  /// activity rows, the send asset picker. Defaults to [blockchainName], which
  /// is right wherever a chain and its native asset share a name (Bitcoin,
  /// Monero); Ether and every token override it.
  String get assetName => blockchainName;

  String get iconAsset;
  int get decimals;
  int get smallerDigits;

  /// Decimals in this coin's smallest indivisible unit (piconero 12, sat 8,
  /// wei 18). Defaults to [decimals]; coins whose display precision differs
  /// from their base unit override it.
  int get baseUnitDecimals => decimals;

  /// Symbol and decimals the network fee is denominated in. ERC-20 tokens
  /// override to the chain's native coin, since gas is paid in ETH.
  String get feeCoinSymbol => coinSymbol;
  int get feeDecimals => decimals;
  String get feeIconAsset => iconAsset;

  /// Base-unit scale of `TxDetails.feeBaseUnits` and
  /// `PendingTransaction.feeBaseUnits`.
  ///
  /// Distinct from [feeDecimals], which is a *display* precision. It exists
  /// because an ERC-20 token's amount and its fee are denominated in different
  /// units, a 6-decimal token paying gas in 18-decimal wei, so one scale
  /// cannot render both. Without this an app has to hardcode 18 for every token,
  /// which is the kind of assumption exact base units exist to remove.
  int get feeBaseUnitDecimals => baseUnitDecimals;

  bool get feeIsForeign => feeCoinSymbol != coinSymbol;

  /// Seed encodings this coin can be derived from.
  ///
  /// Half of a two-sided check: the app's [SeedPolicy] says what it will accept,
  /// this says what the coin can do, and a restore needs both. Monero returns all
  /// three; everything else is BIP39-only.
  Set<SeedFormat> get supportedSeedFormats => const {SeedFormat.bip39};

  /// OA2 network this coin pays on, e.g. `xmr`. Empty ⇒ no alias support.
  String get aliasNetwork => '';

  /// Asset this coin pays in. Usually the same as [aliasNetwork]; a token on a
  /// chain differs (network `eth`, asset `dai`). Also selects the v1 prefix to
  /// look for (`oa1:<asset>`).
  String get aliasAsset => aliasNetwork;

  /// The network's native asset per the OA2 network list; what a v2 record
  /// that omits `asset` denotes.
  String? get aliasNativeAsset => aliasNetwork.isEmpty ? null : aliasNetwork;

  String get connectionTypeName;
  String get connectionAddressExample;

  /// Selectable server kinds (Monero: `['lws', 'node']`). Empty ⇒ no toggle.
  List<String> get connectionTypeOptions => const [];

  String connectionAddressExampleForType(String connectionType) => connectionAddressExample;

  /// Whether a connection address of [connectionType] may carry a path after
  /// `host:port`: a server behind a reverse proxy at `/wallet`, an RPC
  /// endpoint's `/v3/...`. True only where the client sends requests under
  /// that path. A coin whose client would drop it says no, so the form refuses
  /// the address rather than quietly connecting to the server's root.
  bool connectionAllowsPath(String connectionType) => true;

  String get connectionType => _connectionType;

  int get requiredConfirmations;

  bool get isTestnet => false;

  /// Blocks left to scan, or null when unknown or not applicable.
  int? get syncBlocksRemaining => null;

  /// Symbol whose fiat rate represents this coin. Testnet coins override to
  /// their mainnet equivalent.
  String get fiatBaseSymbol => coinSymbol;

  bool get canSpendPendingBalance => false;

  /// The chain's usual time between blocks, for "unlocks in about…" estimates.
  /// Null where no estimate is worth showing.
  Duration? get averageBlockTime => null;

  bool isTxConfirmed(TxDetails tx) => tx.height != -1 && tx.confirmations >= requiredConfirmations;

  // ----- Unattended runs -----

  /// What an unattended run of *this* wallet, as currently configured, would
  /// be; a local scan or a check against a server that already scanned.
  ///
  /// This is the property a scheduler routes on, and it replaced a
  /// `connectionType != 'node'` string comparison living in a coin-agnostic
  /// file. Every coin answers for itself; the default is [BackgroundSyncMode
  /// .check], because a coin whose wallet is an xpub or an address watch has
  /// nothing else it could be. Monero overrides it, since it is the one coin
  /// that can be either.
  ///
  /// Depends on the *live* connection, so `loadPersistedConnection()` must have
  /// run first; before that a configured wallet reads as [BackgroundSyncMode
  /// .none].
  BackgroundSyncMode get backgroundSyncMode =>
      _connectionAddress.isEmpty ? BackgroundSyncMode.none : BackgroundSyncMode.check;

  bool _unattended = false;

  /// True when this object exists only to advance the chain with nobody
  /// watching: a WorkManager task, an iOS background window, the Android
  /// foreground service.
  ///
  /// Two things read it. A coin with a view-only unattended path opens *that*
  /// instead of its full wallet ([BackgroundSyncMode.scan]; Monero on a node,
  /// which opens its view-key background cache). And nothing in such a run may
  /// overwrite the display snapshot, because a view-only scan's balance is
  /// approximate by construction: an output received during the scan has no
  /// computable key image, so a spend of it is not seen until the main wallet
  /// merges the cache. Writing those numbers to the cache is what the *next*
  /// cold start would show.
  bool get unattended => _unattended;

  /// Marks this wallet as belonging to an unattended run. **Call before
  /// opening**: it selects which file and which password [openExisting] uses,
  /// so setting it afterwards would leave a fully-keyed wallet open and claim
  /// otherwise.
  void markUnattended() {
    if (_isLoaded) {
      walletLog(LogLevel.warn, 'markUnattended() after the wallet was opened; ignoring.');
      return;
    }
    _unattended = true;
  }

  // ----- View-only while the spend wallet is locked -----

  bool _viewOnly = false;
  Future<bool>? _leavingViewOnly;

  int _locks = 0;

  /// How many times this wallet was told to lock, close or go. Counted as it
  /// is asked, before anything is waited for. Work that takes the spending keys
  /// reads it first, and checks it after each await ([checkNotLocked]).
  @protected
  int get locks => _locks;

  /// Throws, as for a wallet that is not open, once a lock or a close has come
  /// since [locks] was [since]: what began before it must not keep a key it
  /// has just derived, nor sign with one.
  @protected
  void checkNotLocked(int since) {
    if (_locks != since) throw Exception('Wallet is not loaded.');
  }

  /// True while the spend wallet is locked and this wallet holds no spending
  /// key and not the wallet password, only what it needs to keep watching
  /// ([enterViewOnly]). Sends fail, and a scan's approximate balance is not
  /// written to the display snapshot.
  bool get isViewOnly => _viewOnly;

  /// The spend wallet locked ([WalletManager.lockSpend]): every spending key
  /// and the wallet password leave memory. A coin that can keep watching
  /// without them ([enterViewOnlyMode]) stays loaded and syncing; any other
  /// closes. The cache is sealed with the wallet password, so it is written out
  /// first and its password dropped. Nothing to do for a wallet that is not
  /// loaded, already view-only, or part of an unattended run (view-only from
  /// the start).
  ///
  /// Waits for an open under way ([takingKeys]): until that is done there is
  /// nothing here to take the keys from.
  Future<void> enterViewOnly() async {
    _locks++;
    if (_unattended) return;
    await _suspended(() async {
      if (_takingKeys case final opening?) await opening;
      if (!_isLoaded) {
        // Not open, but its cache was read with the password.
        _cachePassword = null;
        return;
      }
      if (_viewOnly) {
        // The next unlock may have read the cache already.
        _cachePassword = null;
        // One that failed halfway may have left a key behind.
        return _keysHalfBack ? close() : null;
      }
      // What cannot be saved now stays in memory, and is saved after an unlock.
      await _saveOrLog('the cache', persistCache);
      _cachePassword = null;
      var kept = false;
      try {
        kept = await enterViewOnlyMode();
      } catch (e) {
        walletLog(LogLevel.warn, 'Could not stay open view-only; closing: $e');
      }
      if (!kept) return close();
      _viewOnly = true;
      notifyListeners();
    });
  }

  /// Work under way that ends with this wallet's keys in memory.
  Future<void>? _takingKeys;

  /// Runs [work], which ends with this wallet's keys in memory: an open, the
  /// keys taken back, a rebuild for another kind of server. A lock or a close
  /// that comes meanwhile waits for it, and then takes them away again. So
  /// [work] waits for a server no longer than [lockPatience], and closes this
  /// wallet by no other way than [closeFiles]. One at a time: two would open
  /// the wallet twice, and [work] never calls this itself.
  Future<T> takingKeys<T>(Future<T> Function() work) async {
    final done = Completer<void>();
    final before = _takingKeys;
    final under = before == null ? done.future : before.then((_) => done.future);
    _takingKeys = under;
    try {
      if (before != null) await before;
      return await work();
    } finally {
      done.complete();
      if (identical(_takingKeys, under)) _takingKeys = null;
    }
  }

  /// Back from [enterViewOnly] with [password]: true once this wallet holds
  /// its keys again. False leaves it view-only; the caller closes it and opens
  /// it again. Callers at once share one attempt.
  Future<bool> leaveViewOnly(String password) {
    if (!_viewOnly) return Future.value(true);
    return _leavingViewOnly ??= takingKeys(() => _leaveViewOnly(password))
        .whenComplete(() => _leavingViewOnly = null);
  }

  /// A [leaveViewOnly] failed. It may have got as far as the keys, so the next
  /// lock closes this wallet rather than take it for view-only.
  bool _keysHalfBack = false;

  Future<bool> _leaveViewOnly(String password) async {
    var ok = false;
    try {
      ok = await leaveViewOnlyMode(password);
    } catch (e) {
      walletLog(LogLevel.warn, 'Could not take the keys back: $e');
    }
    _keysHalfBack = !ok;
    if (!ok) return false;
    _cachePassword = password;
    _viewOnly = false;
    notifyListeners();
    return true;
  }

  /// Waits for a [leaveViewOnly] under way. A coin's [createTx] starts with
  /// it, so a send made just after an unlock signs with the keys rather than
  /// failing for want of them.
  @protected
  Future<void> waitForSpendKeys() async {
    try {
      await _leavingViewOnly;
    } catch (_) {}
  }

  /// A coin's half of [enterViewOnly]: drop every spending key and keep
  /// watching, returning true, or return false to be closed instead (the
  /// default).
  @protected
  Future<bool> enterViewOnlyMode() async => false;

  /// A coin's half of [leaveViewOnly]: take the keys back with [password].
  @protected
  Future<bool> leaveViewOnlyMode(String password) async => false;

  @protected
  void walletLog(LogLevel level, String message, {Map<String, dynamic>? meta}) {
    log(level, message, meta: meta, coin: coinSymbol);
  }

  /// Resolves [alias] to a payable record for this coin, DNSSEC-validated and
  /// routed over Tor, or directly if the user chose clearnet lookups
  /// ([OpenAliasMode]).
  ///
  /// Returns null when this coin has no alias support, no resolver is
  /// installed, or the alias publishes nothing this wallet can pay. Throws
  /// [AliasLookupDisabledException] when the user turned lookups off (checked
  /// first), [NotAnAliasException] when the input is a raw address, and
  /// throws when Tor-only lookups find Tor unavailable; a lookup that names
  /// who the user is about to pay never falls back to an unproxied query the
  /// user did not choose.
  Future<ResolvedAlias?> resolveAlias(String alias) async {
    final resolver = aliasResolver;
    if (aliasNetwork.isEmpty || resolver == null) return null;

    // The alias identifies a counterparty: fingerprint, never plaintext.
    walletLog(LogLevel.info, 'alias: resolving ${Redact.id(alias)}');

    final int? socksPort;
    switch (await OpenAliasMode.load()) {
      case OpenAliasMode.disabled:
        walletLog(LogLevel.info, 'alias: lookups are turned off');
        throw const AliasLookupDisabledException();
      case OpenAliasMode.clearnet:
        walletLog(LogLevel.info, 'alias: resolving without Tor (clearnet chosen)');
        socksPort = null;
      case OpenAliasMode.torOnly:
        final proxy = await TorSettingsService.sharedInstance.getProxy();
        if (proxy == null) {
          walletLog(LogLevel.warn, 'alias: Tor proxy unavailable');
          throw Exception('Tor is required to resolve an alias.');
        }
        socksPort = proxy.port;
    }

    final ResolvedAlias? resolved;
    try {
      resolved = await resolver(
        alias: alias,
        network: aliasNetwork,
        asset: aliasAsset,
        nativeAsset: aliasNativeAsset,
        socksPort: socksPort,
      );
    } catch (e) {
      // The resolver decides *why* a lookup failed -- an unsigned or broken
      // DNSSEC chain, no record, a network error -- and is the only layer that
      // knows. It does no logging of its own, and every caller above collapses
      // this into "could not resolve", so this is the last point the reason
      // exists. Rethrown, because a failed lookup must never read as "no
      // record": that is the difference between a payment not being sent and a
      // payment being sent to nobody.
      walletLog(
        LogLevel.warn,
        'alias: resolve failed for ${Redact.id(alias)}: ${withoutDomainNames('$e', alias)}',
      );
      rethrow;
    }
    if (resolved == null) {
      walletLog(LogLevel.info, 'alias: no payable record');
      return null;
    }

    // From here down, every value came out of the counterparty's DNS. The
    // resolver proved the answer was DNSSEC-secure; it does not judge the
    // contents, apply a size limit, or know what a valid address looks like.
    // That judgement happens here.
    final payable = _payableOrNull(resolved);
    if (payable == null) {
      walletLog(LogLevel.warn, 'alias: resolved address rejected');
      return null;
    }

    // Every address the user can act on, not only the first. `alternatives`
    // exists so the app can offer the other records the alias published, which
    // puts each of them one tap from the send screen. A bad one is dropped
    // rather than failing the whole resolution; the record the alias actually
    // prioritised is still payable, and the list is capped, because it feeds a
    // picker rather than a batch job.
    final alternatives = <ResolvedAlias>[];
    for (final alt in resolved.alternatives) {
      if (alternatives.length == AliasLimits.maxAlternatives) break;
      final safe = _payableOrNull(alt);
      if (safe != null) alternatives.add(safe);
    }
    final dropped = resolved.alternatives.length - alternatives.length;
    if (dropped > 0) {
      // A count. The things being counted are addresses.
      walletLog(LogLevel.warn, 'alias: dropped $dropped unusable alternative(s)');
    }

    walletLog(LogLevel.info, 'alias: resolved ok');
    return payable.withAlternatives(alternatives);
  }

  /// [record] with its untrusted display fields dropped if they are unfit, or
  /// null when its address is not payable by this coin.
  ///
  /// The bounds check runs *before* [isAddressValid]: that validator is a
  /// subclass's regex over a string of unbounded length from a hostile source,
  /// and it should not be the first thing a 60 KB "address" meets.
  ResolvedAlias? _payableOrNull(ResolvedAlias record) {
    if (!aliasAddressWithinBounds(record.address)) return null;
    if (!isAddressValid(record.address)) return null;
    return ResolvedAlias(
      address: record.address,
      recipientName: safeAliasText(record.recipientName),
      description: safeAliasText(record.description),
      memo: safeAliasText(record.memo),
      requestedAmount: safeAliasText(
        record.requestedAmount,
        maxLength: AliasLimits.maxAmountLength,
      ),
      alternatives: const [],
    );
  }

  // ----- Internal state -----

  // No session-start timestamp: "newer than this session" announced nothing
  // after a restart with a payment still in the mempool. The cutoff in
  // `tx_notifications.dart` replaces it.

  String _connectionAddress = '';
  String _connectionProxyPort = '';
  bool _connectionUseTor = false;
  String _connectionType = '';
  bool _connectionLoaded = false;

  // An optional second server, parallel to the node and configured separately.
  // Ethereum uses it to fetch transaction history, which its RPC cannot serve.
  String _explorerAddress = '';
  String _explorerProxyPort = '';
  bool _explorerUseTor = false;

  bool _hasAttemptedConnection = false;
  bool _isConnected = false;
  bool _torRequirementBroken = false;
  bool _isSynced = false;
  int? _syncedHeight;

  /// Balances are integer base units. The double getters are display-only.
  BigInt? _unlockedBalanceBaseUnits;
  BigInt? _totalBalanceBaseUnits;

  List<TxDetails> _txHistory = [];

  /// Bumped every time [_txHistory] is replaced; see [txHistoryRevision].
  int _txHistoryRevision = 0;
  bool _isLoaded = false;

  Timer? _connectionTimer;
  Timer? _refreshTimer;
  bool _disposed = false;
  bool _connectionCheckInFlight = false;
  bool _refreshInFlight = false;

  /// Completes when the [refreshTask] under way ends; see [checkNow].
  Completer<void>? _refreshDone;

  /// The [refreshTask] under way has not yet started its read of balances and
  /// history, so a change the backend reports now is covered by that read
  /// ([readAfterChange]).
  bool _refreshReadAhead = false;
  // Held during a connection-change rebuild that closes and reopens the native
  // wallet: the refresh/connection timers must not touch a handle being freed.
  bool _syncSuspended = false;

  /// [runWithSyncSuspended]'s nesting depth, so an inner call cannot
  /// un-suspend an outer one.
  ///
  /// A plain flag made this primitive unsafe to nest, and nesting is reachable:
  /// the connection-change rebuild wraps `_rebuildForConnectionType`, which
  /// re-opens the wallet, and an open now configures background sync inside its
  /// own suspension. With a flag the inner `finally` cleared the outer's
  /// protection and the timers resumed against a half-rebuilt wallet.
  int _syncSuspendDepth = 0;

  DateTime? _lastSyncCheckpoint;
  DateTime? _lastConnectivityCheck;

  Future<void>? _connectInFlight;
  int _connectFailures = 0;
  DateTime? _lastConnectAttempt;

  /// Bumped by every [setConnection], so a connect knows which settings it
  /// was started for; see [_doConnect].
  int _connectGeneration = 0;
  int _connectInFlightGeneration = 0;

  /// The reconnect the connection tick fires without awaiting; tracked so
  /// [runWithSyncSuspended] can wait for it like any other tick.
  Future<void>? _retryInFlight;

  Map<String, dynamic> _cache = {};
  String? _cachePassword;
  bool _cacheLoaded = false;
  bool _cacheDirty = false;

  bool _enabledInApp = true;

  bool get enabledInApp => _enabledInApp;

  void setEnabledInApp(bool value) {
    if (_enabledInApp == value) return;
    _enabledInApp = value;
    notifyListeners();
  }

  // ----- Public getters -----

  String get connectionAddress => _connectionAddress;
  String get connectionProxyPort => _connectionProxyPort;
  bool get connectionUseTor => _connectionUseTor;
  bool get usingTor => _connectionUseTor;

  String get explorerAddress => _explorerAddress;
  String get explorerProxyPort => _explorerProxyPort;
  bool get explorerUseTor => _explorerUseTor;

  /// True when this coin has an optional explorer with its own setup screen.
  ///
  /// False for Monero and Bitcoin; an LWS server and an Electrum server both
  /// serve transaction history themselves. Ethereum's RPC cannot, so it needs a
  /// second endpoint and overrides this.
  bool get supportsExplorerUrl => false;

  /// Whether a server is set up and reached without Tor. Not one on the local
  /// network, which Tor cannot reach, nor an onion service, which only Tor can.
  bool get serverSkipsTor => _skipsTor(_connectionAddress, _connectionUseTor);

  /// The same for the optional explorer.
  bool get explorerSkipsTor => supportsExplorerUrl && _skipsTor(_explorerAddress, _explorerUseTor);

  static bool _skipsTor(String address, bool useTor) {
    if (address.isEmpty || useTor) return false;
    final host = Uri.tryParse('http://$address')?.host ?? '';
    return !isOnionHost(host) && !isLocalHost(host);
  }

  /// Placeholder shown in the explorer address field.
  String get explorerAddressExample => '';
  bool get torRequirementBroken => _torRequirementBroken;
  bool get hasAttemptedConnection => _hasAttemptedConnection;
  bool get isConnected => _isConnected;
  bool get isSynced => _isSynced;
  int? get syncedHeight => _syncedHeight;

  BigInt? get unlockedBalanceBaseUnits => _unlockedBalanceBaseUnits;
  BigInt? get totalBalanceBaseUnits => _totalBalanceBaseUnits;

  /// Coins that are this wallet's and that the app cannot send, in base units.
  /// They are in neither balance and not in the history, so a screen that shows
  /// a balance says so beside it (wallet_ui's `UnsendableCoinsNote`): without a
  /// word they look lost. Zero for a coin that has no such thing.
  BigInt get unsendableBaseUnits => BigInt.zero;

  /// Display-only. Lossy above 2^53 base units; use the base-unit getters for
  /// anything that is arithmetic on money.
  double? get unlockedBalance => _baseUnitsToDisplay(_unlockedBalanceBaseUnits);
  double? get totalBalance => _baseUnitsToDisplay(_totalBalanceBaseUnits);

  /// Exact decimal rendering. Prefer this to [unlockedBalance] for anything the
  /// user reads.
  String? get unlockedBalanceString => _unlockedBalanceBaseUnits == null
      ? null
      : baseUnitsToDecimalString(_unlockedBalanceBaseUnits!, baseUnitDecimals);

  String? get totalBalanceString => _totalBalanceBaseUnits == null
      ? null
      : baseUnitsToDecimalString(_totalBalanceBaseUnits!, baseUnitDecimals);

  double? _baseUnitsToDisplay(BigInt? units) =>
      units == null ? null : units.toDouble() / BigInt.from(10).pow(baseUnitDecimals).toDouble();

  List<TxDetails> get txHistory => List.unmodifiable(_txHistory);

  /// Changes whenever [txHistory] does. [txHistory] copies the list on every
  /// read, so a screen that derives something from it (a chart, a summary)
  /// keys a cache on this and reads the history only when it moved.
  int get txHistoryRevision => _txHistoryRevision;

  /// The newest transaction, without copying the history. Every coin keeps its
  /// history newest first.
  TxDetails? get newestTx => _txHistory.isEmpty ? null : _txHistory.first;
  bool get isLoaded => _isLoaded;

  /// Opened or restored, enabled, and with a server configured.
  bool get isActive => _enabledInApp && _isLoaded && _connectionAddress.isNotEmpty;

  // ----- Namespaced preferences -----

  /// Namespaced through the app's [PrefKeyNamer], so Skylight keeps its bare
  /// keys and Spice its `xmr_` prefixes and neither app's users lose settings.
  ///
  /// This is **this coin's** namespace. Connection settings are the exception
  /// and go through [connPrefKey]; see there for why the two are separate.
  @protected
  String prefKey(String name) => WalletAppConfig.instance.prefKeyNamer(coinSymbol, name);

  /// Coin whose namespace holds the node/explorer connection prefs. Coins that
  /// ride on a parent's connection override it to the parent.
  @protected
  String get connectionPrefSymbol => coinSymbol;

  /// Namespaced under [connectionPrefSymbol] rather than [coinSymbol].
  ///
  /// Only the node and explorer settings belong here. An ERC-20 token has no
  /// RPC of its own, so sharing the parent chain's means the user configures a
  /// server once instead of once per token, but everything else about the
  /// token is the token's: its transactions, its restore height, and which
  /// receipts the user has already been told about.
  ///
  /// Routing *all* keys through this namespace is the bug this split exists to
  /// prevent, and it fails silently rather than loudly: the token reads the
  /// parent's notification cutoff, decides every transfer older than it has
  /// already been announced, and simply stops telling the user that money
  /// arrived. `app_config_test.dart` pins each half.
  @protected
  String connPrefKey(String name) =>
      WalletAppConfig.instance.prefKeyNamer(connectionPrefSymbol, name);

  /// Whether this wallet and [other] use the same saved server and explorer: a
  /// token and its chain's coin, or a wallet and itself. Each holds its own
  /// copy in memory, so a change is given to all of them
  /// (`WalletManager.saveConnection`, `WalletManager.saveExplorerConnection`).
  bool sharesConnectionWith(CryptoWallet other) =>
      connectionPrefSymbol == other.connectionPrefSymbol;

  // ----- Lifecycle hooks (subclass) -----

  /// Whether there are files of this wallet, an earlier version's included.
  /// Asks and changes nothing. Throws when the system would not say, which is
  /// not a no: a caller that took it for one would offer to make a new wallet
  /// over this one.
  Future<bool> hasExistingWallet();

  Future<void> openExisting({required String password});

  /// Whether opening this wallet first moves it over from files an earlier
  /// version of the app kept ([openWithStoredSeed]). False for a coin whose
  /// files have not changed.
  Future<bool> needsMigration() async => false;

  /// [openExisting], with the stored recovery phrase when there is one and it
  /// opened with the same password. A coin that has to move its files over
  /// first checks them against it, and builds the wallet from it when none of
  /// them opens; no other coin needs it.
  Future<void> openWithStoredSeed({
    required String password,
    ({SeedSource seed, RestorePoint from})? stored,
  }) => openExisting(password: password);

  /// The move from an earlier version's files that the user has still to look
  /// at: not everything came along, or the total is another one. Null when
  /// there was none, when it is settled, and until the wallet has synced once,
  /// since only then is there a total to compare.
  WalletMigration? get pendingMigration => null;

  /// The user has seen [pendingMigration] and says the wallet is right.
  Future<void> acceptMigration() async {}

  /// Whether the files an earlier version left may go: there are none, or the
  /// move from them is settled ([pendingMigration]). False while the wallet is
  /// not open and cannot say.
  bool get oldFilesSettled => true;

  /// Deletes the files an earlier version left, now rather than in its own
  /// time, because security keys are taking over and the typed password alone
  /// may open them. True when none that was used is left.
  Future<bool> dropOldFiles() async => true;

  /// Opens whatever this coin can open without the wallet password, for an
  /// unattended run behind an engaged `WalletPasswordGuard`; false when there
  /// is nothing. The default has nothing: the whole wallet is behind the
  /// password.
  ///
  /// Only for an unattended run ([markUnattended] first), never in place of
  /// [openExisting] in the foreground. What it opens holds no spend key.
  Future<bool> openViewOnly() async => false;

  /// Persists, while the wallet is open, what [openViewOnly] needs later: the
  /// moment a `WalletPasswordGuard` engages and the keystore stops holding the
  /// password. The default keeps nothing.
  Future<void> prepareViewOnly() async {}

  /// Removes what [prepareViewOnly] kept, when the guard is released.
  Future<void> forgetViewOnly() async {}

  /// Throws an [InvalidSeedException] when [seed] is not one [restoreFromSeed]
  /// takes. Asked before anything on the disk is changed for it.
  Future<void> checkSeed(SeedSource seed) async {}

  /// Restores from [seed], starting the scan at [from].
  ///
  /// Takes a [SeedSource] rather than a bare mnemonic, so the encoding travels
  /// with the value; Monero restores from polyseed, BIP39 and 25-word legacy.
  /// The base validates against [supportedSeedFormats]; subclasses do the work.
  Future<void> restoreFromSeed({
    required SeedSource seed,
    required RestorePoint from,
    required String password,
  });

  /// [restoreFromSeed] over files of this coin that do not open. By default
  /// they are deleted first ([deleteCorruptFiles]), being nothing the phrase
  /// does not give back; a coin whose files hold more keeps them until the new
  /// ones are whole.
  Future<void> rebuildFromSeed({
    required SeedSource seed,
    required RestorePoint from,
    required String password,
  }) async {
    await deleteCorruptFiles();
    await restoreFromSeed(seed: seed, from: from, password: password);
  }

  /// Puts every file of this coin out of the way, deleting none, because the
  /// user is restoring over a wallet that does not open ([AsideFiles]). The
  /// wallet is closed first.
  Future<void> setAsideFiles(String stamp) async =>
      AsideFiles.setAside(await walletPasswordFilePaths(), stamp);

  Future<bool> store();

  /// True when the open wallet was built for a different connection than the
  /// one now configured. Monero overrides for LWS↔node switches.
  Future<bool> needsRebuildForCurrentConnection() async => false;

  Future<void> deleteFiles();

  /// Removes the wallet file that failed to open as corrupt, before
  /// [rebuildFromSeed] makes it again from the stored seed. [deleteFiles] by
  /// default.
  Future<void> deleteCorruptFiles() => deleteFiles();

  // ----- Daemon hooks (subclass) -----

  Future<void> connectToDaemonImpl({required String address, String? proxyPort});

  /// Standalone connectivity probe for the setup form. MUST NOT mutate live
  /// connection state.
  Future<void> testConnection({
    required String address,
    String? proxyPort,
    required bool useTor,
    String connectionType = '',
  });

  Future<bool> getIsConnected();
  Future<void> refresh();
  Future<void> loadIsSynced();
  Future<void> loadSyncedHeight();
  Future<void> loadUnlockedBalance();
  Future<void> loadTotalBalance();
  Future<int> getCurrentHeight();
  Future<int> getRestoreHeight();
  List<TxDetails> readTxHistory();

  // ----- Send/receive hooks (subclass) -----

  String getPrimaryAddress();

  String? getReceiveAddress() => getPrimaryAddress();

  /// What this wallet calls the receive addresses it hands out one after
  /// another, or null when it keeps a single address (Ethereum and its
  /// tokens). Only a wallet with a kind lists its used addresses on Receive.
  RotatingAddressKind? get rotatingAddressKind => null;

  /// Every receive address handed out by [getReceiveAddress] that has received
  /// a transaction, most recently used first ([summarizeReceipts]). Change
  /// addresses, and Monero's primary address, are not among them. Empty for a
  /// wallet with no [rotatingAddressKind].
  Future<List<UsedReceiveAddress>> loadUsedReceiveAddresses() async => const [];

  bool isAddressValid(String address);

  /// URI scheme this coin answers to (`monero`, `bitcoin`, `ethereum`). Null ⇒
  /// the coin takes no payment links.
  String? get uriScheme => null;

  /// Query parameter carrying the amount in a BIP-21-style link. Monero uses
  /// `tx_amount`; Bitcoin uses `amount`.
  String get uriAmountParam => 'amount';

  /// Parses [uri] into a payment request if this coin claims it, else null.
  ///
  /// The default handles BIP-21-style links — address in the path, amount in
  /// [uriAmountParam], both in the coin's own units. Chains with their own URI
  /// grammar (EIP-681) override this.
  PaymentRequest? parsePaymentUri(Uri uri) {
    final scheme = uriScheme;
    if (scheme == null || uri.scheme.toLowerCase() != scheme) return null;
    final address = uri.path;
    if (!isAddressValid(address)) return null;
    final amount = uri.queryParameters[uriAmountParam];
    return PaymentRequest(
      coinSymbol: coinSymbol,
      address: address,
      amount: (amount != null && amount.isNotEmpty) ? amount : null,
    );
  }

  /// Builds and signs a transaction, without broadcasting it.
  ///
  /// [amountBaseUnits] is exact; there is no `double` on the send path.
  ///
  /// **The fee is not capped.** Checking it is reasonable is the app's job. Any
  /// ceiling here would be a guess about a fast-moving market, and a wrong guess
  /// silently blocks a correctly-priced urgent send.
  ///
  /// Server-supplied fee inputs reach the signed transaction as given. Show
  /// [PendingTransaction.feeBaseUnits] and warn on its ratio to the amount
  /// before calling [commitTx]. The values of the coins being spent are not a
  /// fee input: [PendingTransaction.feeBaseUnits] is only true if they are, so a
  /// wallet whose signatures commit to them checks them before signing
  /// (Bitcoin does, against each coin's parent transaction).
  ///
  /// A wallet that can tell why a build failed throws [TxBuildFailure] (Monero
  /// does, and Bitcoin when that input check fails); other wallets throw
  /// whatever their backend raised.
  Future<PendingTransaction> createTx(
    String destinationAddress,
    BigInt amountBaseUnits,
    bool isSweepAll, {
    int priority = 0,
  });

  /// The fee [createTx] would charge, without building the transaction, or null
  /// when this coin cannot say without building one.
  ///
  /// Building a transaction to learn its fee is expensive: Monero picks decoys
  /// and signs, which costs seconds per priority on a phone. A fee picker that
  /// shows three priorities would pay that three times over. A coin that can
  /// price a transaction locally overrides this; the caller falls back to
  /// [createTx] when it returns null.
  ///
  /// The result is an estimate. The fee that gets paid is the one on the
  /// [PendingTransaction] that [createTx] returns.
  Future<BigInt?> estimateFee(
    String destinationAddress,
    BigInt amountBaseUnits, {
    int priority = 0,
  }) async => null;

  /// Broadcasts a transaction [createTx] already signed. The point of no return.
  ///
  /// Call only after the user has seen [PendingTransaction.feeBaseUnits] and
  /// confirmed. Nothing below this line re-checks the fee.
  ///
  /// [destinationAddress] is the address the user confirmed. A [tx] built for
  /// another is refused with an [ArgumentError], and nothing goes out.
  Future<void> commitTx(PendingTransaction tx, String destinationAddress);

  /// Whether [tx] is a send that the server says it does not have, and that can
  /// be handed to it again with [resendTx]. False for a coin that cannot.
  Future<bool> canResend(TxDetails tx) async => false;

  /// Hands [tx] to the server again: the very transaction that was signed when
  /// it was sent, never one built anew, so it cannot be paid twice.
  ///
  /// Throws a [BroadcastFailure] when no server is known to have it still.
  Future<void> resendTx(TxDetails tx) =>
      throw UnsupportedError('$coinSymbol cannot send a transaction again');

  @protected
  Future<void> onTxHistoryGrew() async {}

  // ----- Seed policy enforcement -----

  /// Throws unless [seed] is permitted by both the app policy and this coin.
  @protected
  void checkSeedSupported(SeedSource seed) {
    WalletAppConfig.instance.seedPolicy.check(
      seed,
      coinSupported: supportedSeedFormats,
      coinSymbol: coinSymbol,
    );
  }

  // ----- Connection details -----

  void setConnection({
    required String address,
    required String proxyPort,
    required bool useTor,
    String connectionType = '',
  }) {
    _connectionAddress = address;
    _connectionProxyPort = proxyPort;
    _connectionUseTor = useTor;
    // Canonicalised on the way in, so the in-memory type and the type the pref
    // keys are named after cannot differ.
    _connectionType = canonicalConnectionType(connectionType);
    _torRequirementBroken = false;
    _isConnected = false;
    // The new server hasn't been synced to yet; clear stale sync state so the
    // status shows "syncing" and the connectivity poll runs on the fast cadence
    // (it backs off to 20s only while _isSynced) rather than lagging ~20s.
    _isSynced = false;
    _syncedHeight = null;
    // A connect already running is left to finish rather than forgotten: it is
    // still inside the native wallet, and forgetting it let the next connect
    // run beside it and a rebuild close the wallet under it. The generation
    // marks it stale, so it reports nothing for the new settings.
    _connectGeneration++;
    _connectFailures = 0;
    _lastConnectAttempt = null;
    _connectionLoaded = true;
    notifyListeners();
  }

  /// Global Tor was turned off. A connection that requires it is marked broken
  /// and blocked from reconnecting until reconfigured; it must never silently
  /// continue in the clear.
  void onGlobalTorDisabled() {
    if (!_connectionUseTor || _torRequirementBroken) return;
    _torRequirementBroken = true;
    _isConnected = false;
    notifyListeners();
  }

  /// The type a bare or unrecognised persisted value means.
  ///
  /// `''` and anything not in [connectionTypeOptions] resolve to the first
  /// option, so Monero's `''` and `'lws'` are one server rather than two. This
  /// has to be total: the per-type key names are built from it, and two
  /// spellings of one mode would be two stored servers.
  ///
  /// A coin that declares no options has nothing to canonicalise against and
  /// gets its type back untouched. It has exactly one slot either way, so the
  /// value is informational there and [_connKey] keeps the flat keys.
  @protected
  String canonicalConnectionType(String type) {
    final options = connectionTypeOptions;
    if (options.isEmpty) return type;
    return options.contains(type) ? type : options.first;
  }

  /// The active connection type, never `''` for a coin that has a toggle.
  String get activeConnectionType => canonicalConnectionType(_connectionType);

  /// Pref key for [name] under [type]'s own slot.
  ///
  /// The server is stored **per type**, which is what makes an LWS connection to
  /// a node unrepresentable rather than merely guarded against. Two consequences
  /// worth knowing:
  ///
  ///  - selecting a mode selects that mode's server; neither can inherit the
  ///    other's, however the type came to change;
  ///  - a torn write is harmless. A stale type reads its own address, so the
  ///    pair is always self-consistent even if it is out of date, and
  ///    [persistCurrentConnection] needs no atomicity across keys.
  String _connKey(String name, String type) {
    // One slot, so the flat keys the coin shipped with are kept and there is
    // nothing to migrate. Only a coin with a toggle gains suffixed keys.
    if (connectionTypeOptions.isEmpty) return connPrefKey(name);
    return connPrefKey('${name}_${canonicalConnectionType(type)}');
  }

  Future<void> persistCurrentConnection() async {
    final type = activeConnectionType;
    await SharedPreferencesService.set(_connKey('connectionAddress', type), _connectionAddress);
    await SharedPreferencesService.set(_connKey('connectionProxyPort', type), _connectionProxyPort);
    await SharedPreferencesService.set(_connKey('connectionUseTor', type), _connectionUseTor);
    // Last: everything it selects is already on disk, so a crash before this
    // leaves the previous type pointing at its own unchanged server.
    await SharedPreferencesService.set(connPrefKey('connectionType'), type);
  }

  /// The stored server for [type], regardless of which type is active.
  ///
  /// A mode with nothing stored reads back empty rather than borrowing another
  /// mode's server; `isActive` then treats the wallet as unconfigured, which is
  /// the honest answer and sends the user to the setup form.
  Future<WalletConnectionDetails> getPersistedConnectionForType(String type) async {
    // Idempotent, so this is correct however early a caller asks — and it is
    // the only reader of the flat record, which is what keeps the active type
    // from being able to move it.
    await _migrateLegacyConnection();

    final t = canonicalConnectionType(type);
    return WalletConnectionDetails(
      address: await SharedPreferencesService.get<String>(_connKey('connectionAddress', t)) ?? '',
      proxyPort:
          await SharedPreferencesService.get<String>(_connKey('connectionProxyPort', t)) ?? '',
      useTor: await SharedPreferencesService.get<bool>(_connKey('connectionUseTor', t)) ?? false,
      connectionType: t,
    );
  }

  Future<WalletConnectionDetails> getPersistedConnection() async => getPersistedConnectionForType(
    await SharedPreferencesService.get<String>(connPrefKey('connectionType')) ?? '',
  );

  /// Marks that the pre-split flat record has been dealt with.
  ///
  /// A separate key because the migration must not key off anything another
  /// code path can rewrite. It used to decide which slot the flat record
  /// belonged to by reading `connectionType` — the *active* type, which mode
  /// adoption rewrites. Adopting LWS after a failed node switch therefore
  /// relabelled the leftover node record as an LWS one, and the next launch
  /// migrated a node address into the LWS slot, where the light-wallet login
  /// sends the view key. Durable, unlike the transient version of that bug.
  String get _migratedKey => connPrefKey('connectionSplitMigrated');

  /// Copies a pre-split flat record into its own type's slot, once.
  ///
  /// Reads find it without this, but only while the active type still matches
  /// the type it was saved under. The first mode switch moves `connectionType`,
  /// and the record becomes unreachable: an upgrading user would lose the server
  /// they had been using the moment they tried the other mode. Copying it on
  /// first load is what makes "each mode remembers its own server" true for an
  /// existing install and not just a fresh one.
  ///
  /// Runs at most once per install, guarded by [_migratedKey] rather than by
  /// the state of any slot: "the slot is populated" is not the same as "the
  /// flat record has been handled", and reading the active type to decide where
  /// the record goes is what made adoption able to move it.
  ///
  /// The flat keys are left in place but are never read again after this — the
  /// marker retires them. Deleting a user's only copy of their server to
  /// reclaim three preferences is a bad trade, and an unread key is harmless.
  Future<void> _migrateLegacyConnection() async {
    // No toggle means one slot, which is the flat keys themselves.
    if (connectionTypeOptions.isEmpty) return;

    if (await SharedPreferencesService.get<bool>(_migratedKey) ?? false) return;

    final legacyType = canonicalConnectionType(
      await SharedPreferencesService.get<String>(connPrefKey('connectionType')) ?? '',
    );
    final address = await SharedPreferencesService.get<String>(connPrefKey('connectionAddress'));

    // Two guards, not one. The marker stops the flat record being re-read after
    // the active type moves; this stops it landing on top of a real record that
    // was saved before the marker existed.
    final occupied =
        await SharedPreferencesService.get<String>(_connKey('connectionAddress', legacyType)) !=
        null;

    if (address != null && address.isNotEmpty && !occupied) {
      await SharedPreferencesService.set(_connKey('connectionAddress', legacyType), address);
      await SharedPreferencesService.set(
        _connKey('connectionProxyPort', legacyType),
        await SharedPreferencesService.get<String>(connPrefKey('connectionProxyPort')) ?? '',
      );
      await SharedPreferencesService.set(
        _connKey('connectionUseTor', legacyType),
        await SharedPreferencesService.get<bool>(connPrefKey('connectionUseTor')) ?? false,
      );
    }

    // Set even when there was nothing to move, so a fresh install never
    // consults the flat keys later either.
    await SharedPreferencesService.set<bool>(_migratedKey, true);
  }

  Future<void> loadPersistedConnection() async {
    await _migrateLegacyConnection();
    final c = await getPersistedConnection();
    setConnection(
      address: c.address,
      proxyPort: c.proxyPort,
      useTor: c.useTor,
      connectionType: c.connectionType,
    );

    final e = await getPersistedExplorerConnection();
    setExplorerConnection(address: e.address, proxyPort: e.proxyPort, useTor: e.useTor);
  }

  // ----- Explorer connection -----
  //
  // A separate server from the node, with its own settings and its own setup
  // form. Only coins whose node cannot serve transaction history need it.

  void setExplorerConnection({
    required String address,
    required String proxyPort,
    required bool useTor,
  }) {
    _explorerAddress = address;
    _explorerProxyPort = proxyPort;
    _explorerUseTor = useTor;
    notifyListeners();
  }

  Future<void> persistExplorerConnection() async {
    await SharedPreferencesService.set(connPrefKey('explorerAddress'), _explorerAddress);
    await SharedPreferencesService.set(connPrefKey('explorerProxyPort'), _explorerProxyPort);
    await SharedPreferencesService.set(connPrefKey('explorerUseTor'), _explorerUseTor);
  }

  Future<WalletConnectionDetails> getPersistedExplorerConnection() async => WalletConnectionDetails(
    address: await SharedPreferencesService.get<String>(connPrefKey('explorerAddress')) ?? '',
    proxyPort: await SharedPreferencesService.get<String>(connPrefKey('explorerProxyPort')) ?? '',
    useTor: await SharedPreferencesService.get<bool>(connPrefKey('explorerUseTor')) ?? false,
  );

  /// Probes an explorer endpoint. Coins with [supportsExplorerUrl] override this.
  ///
  /// Like [testConnection], it must not mutate live state.
  Future<void> testExplorerConnection({
    required String address,
    String? proxyPort,
    required bool useTor,
  }) async {
    throw UnimplementedError('$coinSymbol has no explorer.');
  }

  /// Loads the persisted connection once, if it has not been loaded yet.
  ///
  /// Load-bearing for Monero: the connection type (LWS vs node) decides how its
  /// wallet is opened, so the connection must be known before it is.
  @protected
  Future<void> ensureConnectionLoaded() async {
    if (_connectionLoaded) return;
    await loadPersistedConnection();
  }

  // ----- Wallet password changes -----

  /// Every file this coin keeps under the wallet password, as paths whether or
  /// not they exist: the encrypted cache, and a subclass's own files. The
  /// security-key upgrade (`WalletManager`) copies them before it re-keys
  /// anything, and puts the copies back if it is cut short.
  @mustCallSuper
  Future<List<String>> walletPasswordFilePaths() async => [
    await WalletCacheStore.pathFor(coinSymbol),
  ];

  /// Moves this coin's files from the wallet password [from] to [to], for the
  /// security-key upgrade. An open wallet writes what it holds under [to] and
  /// goes on using it; a closed one (a hidden testnet coin) has its files
  /// re-encrypted as they are. The base moves the cache; a coin with files of
  /// its own moves them too. Throws when an open wallet's files cannot move.
  @mustCallSuper
  Future<void> changeWalletPassword({required String from, required String to}) async {
    if (_cacheLoaded && _cachePassword == from) {
      _cachePassword = to;
      _cacheDirty = true;
      await persistCache();
      return;
    }
    await WalletCacheStore.rekey(coinSymbol, from: from, to: to);
    if (_cachePassword == from) _cachePassword = to;
  }

  /// The recovery phrase and restore point read back from the open wallet, for
  /// a wallet older than the app's own copy of its seed ([SeedStore]): the
  /// security-key upgrade derives the new password from it and keeps it. Null
  /// when this coin cannot say.
  Future<({SeedSource seed, RestorePoint from})?> seedFromWallet() async => null;

  // ----- Encrypted cache -----

  void setCachePassword(String? password) => _cachePassword = password;

  Future<void> loadCache() async {
    if (_cacheLoaded || _cachePassword == null) return;
    _cache = await WalletCacheStore.load(coinSymbol, _cachePassword!);
    _cacheLoaded = true;
  }

  /// Writes the cache, if it changed. One write at a time, so an earlier one
  /// cannot finish last and put back what a later one had moved on from.
  Future<void> persistCache() {
    final write = _cacheWrite.then((_) => _writeCache());
    _cacheWrite = write.catchError((Object _) {});
    return write;
  }

  Future<void> _cacheWrite = Future.value();

  Future<void> _writeCache() async {
    if (_cachePassword == null || !_cacheDirty) return;
    // Cleared first: what changes during the write is still to be written.
    _cacheDirty = false;
    try {
      await WalletCacheStore.save(coinSymbol, _cache, _cachePassword!);
    } catch (_) {
      _cacheDirty = true;
      rethrow;
    }
  }

  /// True when [persistCache] has something to write. For subclasses that
  /// override the persist paths, and for tests; comparing two decrypted blobs
  /// cannot tell "wrote the same bytes again" from "did not write".
  @protected
  bool get cacheDirty => _cacheDirty;

  /// Whether this session can save the encrypted cache: it holds the password.
  /// An unattended run does not, so what it learns lives only as long as it
  /// does.
  @protected
  bool get cacheWritable => _cachePassword != null;

  @protected
  String? cacheGetString(String key) => _cache[key] as String?;

  /// Stores [value] under [key], marking the cache dirty **only if it changed**.
  ///
  /// The comparison is the point. [persistCache] gates on [_cacheDirty], and
  /// without it every caller defeated that gate: [persistWalletSnapshot] writes
  /// the same three values on every 20-second refresh cycle, so a full AES-GCM
  /// encrypt of the whole cache and a file rewrite happened per cycle, per
  /// wallet, whether or not anything had moved. [cacheRemove] below always
  /// compared; the asymmetry was unintentional.
  ///
  /// This stops the encrypt and the write. It cannot stop the *encode*; a
  /// caller that passes `jsonEncode(...)` has already paid for it by the time
  /// this runs. Use [cachePutIfRevised] for those.
  @protected
  void cachePut(String key, Object? value) {
    if (value == null) return cacheRemove(key);
    if (_cache[key] == value) return;
    _cache[key] = value;
    _cacheDirty = true;
  }

  @protected
  void cacheRemove(String key) {
    if (_cache.remove(key) != null) _cacheDirty = true;
    _cacheRevisions.remove(key);
  }

  /// Cheap fingerprint of what was last handed to [cachePutIfRevised], per key.
  ///
  /// Runtime-only and deliberately not persisted: on a fresh open nothing is
  /// known about what is already in the cache, so the first call must encode.
  final Map<String, String> _cacheRevisions = {};

  /// Like [cachePut], but skips [encode] as well when nothing has changed.
  ///
  /// For values whose serialisation is itself expensive; the transaction
  /// history is a `jsonEncode` over every transaction the wallet has ever seen,
  /// and Bitcoin adds two more of its own. [revision] must be cheap to compute
  /// and must change whenever the encoded form would differ in a way worth
  /// persisting; [encode] then runs only when it has.
  ///
  /// Clearing the cache clears these too ([clearPersistedState]), so a wipe is
  /// never mistaken for "already up to date".
  @protected
  void cachePutIfRevised(String key, String revision, String Function() encode) {
    if (_cacheRevisions[key] == revision) return;
    // Recorded *after* the encode, not before: a throwing encode (Bitcoin's two
    // callers both catch one) would otherwise leave a revision claiming a value
    // that was never written, and nothing would ever try again.
    cachePut(key, encode());
    _cacheRevisions[key] = revision;
  }

  /// Restores the last known balance and tx list for immediate display while a
  /// fresh sync runs. Call [loadCache] first.
  Future<void> loadPersistedSnapshot() async {
    if (_connectionAddress.isEmpty) return;

    final unlocked = BigInt.tryParse(cacheGetString('cachedUnlockedBalanceUnits') ?? '');
    final total = BigInt.tryParse(cacheGetString('cachedTotalBalanceUnits') ?? '');
    if (unlocked != null) {
      setUnlockedBalanceBaseUnits(unlocked);
      setTotalBalanceBaseUnits(total ?? unlocked);
    }

    final txJson = cacheGetString('cachedTxHistory');
    if (txJson != null && txJson.isNotEmpty) {
      // parseCachedTxHistory never throws; the guard is for compute() itself.
      try {
        _setTxHistory(await compute(parseCachedTxHistory, txJson));
      } catch (e) {
        walletLog(LogLevel.warn, 'Failed to load cached tx history: $e');
      }
    }

    notifyListeners();
  }

  Future<void> persistWalletSnapshot() async {
    if (!isActive || _unlockedBalanceBaseUnits == null) return;

    // An unattended run may be holding a view-only wallet whose balance is
    // approximate; see [unattended]. So may a locked spend wallet
    // ([isViewOnly]). The snapshot is what the next cold start shows before any
    // sync, so it must only ever come from the real wallet.
    if ((_unattended || _viewOnly) && backgroundSyncMode == BackgroundSyncMode.scan) return;

    cachePut('cachedUnlockedBalanceUnits', _unlockedBalanceBaseUnits.toString());
    cachePut(
      'cachedTotalBalanceUnits',
      (_totalBalanceBaseUnits ?? _unlockedBalanceBaseUnits).toString(),
    );
    cachePutIfRevised(
      'cachedTxHistory',
      cachedTxHistoryRevision,
      () => jsonEncode(_txHistory.map((t) => t.toJson()).toList()),
    );
  }

  /// Fingerprint of [txHistory] for [cachePutIfRevised].
  ///
  /// Hash and height per transaction, plus the count. Those cover every
  /// structural change: a new transaction, a mempool transaction confirming
  /// (`height` -1 → real), a reorg moving one, and, via the count, a
  /// transaction dropping out. The status too, where it is not the ordinary
  /// one: a payment that was called failed can turn out to have been made, in
  /// the same block, and the next start must not show it as failed again.
  ///
  /// Confirmation counts are deliberately **excluded**, and they are the reason
  /// a plain value comparison is not enough on its own: they tick up with every
  /// block, so including them would re-encode the entire history every two
  /// minutes to persist a number that is derivable from the height and the tip.
  /// The cost is that a cold start can show a confirmation count up to one
  /// refresh cycle stale, which the first sync corrects.
  ///
  /// Whether a transaction has its recipients and key is included too: those
  /// can arrive later ([_withCarriedFields], e.g. from an imported backup
  /// file), and the cache is what keeps them.
  @protected
  String get cachedTxHistoryRevision {
    final parts = StringBuffer()..write(_txHistory.length);
    for (final tx in _txHistory) {
      parts
        ..write('|')
        ..write(tx.hash)
        ..write(':')
        ..write(tx.height);
      if (tx.recipients.isNotEmpty) parts.write('r');
      if (tx.key.isNotEmpty) parts.write('k');
      if (tx.status != TxStatus.ok) parts.write(tx.status.name);
    }
    return parts.toString();
  }

  // ----- Tx history -----

  void _setTxHistory(List<TxDetails> history) {
    _txHistory = history;
    _txHistoryRevision++;
  }

  /// Re-reads the transaction list.
  ///
  /// Note what this deliberately does *not* do: touch notification state. Every
  /// isolate (UI, foreground service, background task) refreshes history on
  /// its own timer, so anything recorded here would be consumed by whichever one
  /// refreshed first, whether or not it announced anything. That belongs to
  /// [notifyNewIncomingTxs], which the app calls from wherever it wants
  /// notifications to come from.
  /// [fresh], with the two fields a rescan cannot reproduce taken from what
  /// this wallet already held.
  ///
  /// Who an outgoing transaction paid, and its secret key, are recorded by the
  /// wallet that *built* it; Monero puts neither on chain in a form a wallet
  /// can read back. So the wallet rebuilt for an LWS<->node switch rescans, and
  /// reports the same transactions with no destinations and no keys. The plain
  /// assignment below would take that at face value -- and [loadAllStats]
  /// persists what it produces, so the copy this app had would go with it,
  /// on disk as well as on screen.
  ///
  /// Keyed on the transaction hash, and it only ever fills a gap. A hash names
  /// one transaction, so who it paid and what its key is are facts about it,
  /// not values that can legitimately become empty. A wallet that has the
  /// fields always wins; nothing here can overwrite a fresh reading.
  ///
  /// What this install saw while in the other mode is the first source. The
  /// second is what the wallet itself keeps from an imported backup file
  /// ([keptPaymentDetails]), and the third is the metadata backup
  /// ([MetadataBackup]): those are what give a wallet restored from its seed
  /// the destinations and keys of payments it sent before.
  List<TxDetails> _withCarriedFields(List<TxDetails> fresh) {
    final backup = MetadataBackup.instance;
    if (fresh.isEmpty) return fresh;

    Map<String, TxDetails>? previous;
    var out = fresh;

    for (var i = 0; i < fresh.length; i++) {
      final tx = fresh[i];
      final wantsRecipients = tx.recipients.isEmpty;
      final wantsKey = tx.key.isEmpty;
      if (!wantsRecipients && !wantsKey) continue;

      previous ??= {for (final old in _txHistory) old.hash: old};
      final old = previous[tx.hash];

      var recipients = wantsRecipients && old != null && old.recipients.isNotEmpty
          ? old.recipients
          : null;
      var key = wantsKey && old != null && old.key.isNotEmpty ? old.key : null;

      if (tx.direction == txDirectionOutgoing &&
          ((wantsRecipients && recipients == null) || (wantsKey && key == null))) {
        for (final saved in [keptPaymentDetails(tx.hash), backup?.outgoingPayment(this, tx.hash)]) {
          if (saved == null) continue;
          if (wantsRecipients && recipients == null && saved.recipients.isNotEmpty) {
            recipients = saved.recipients;
          }
          if (wantsKey && key == null && saved.txKey.isNotEmpty) key = saved.txKey;
        }
      }
      if (recipients == null && key == null) continue;

      // Copied only once something is actually carried, so the common refresh
      // (every transaction complete) allocates nothing.
      if (identical(out, fresh)) out = List.of(fresh);
      out[i] = tx.copyWith(recipients: recipients, key: key);
    }

    return out;
  }

  /// Keeps the destinations and keys of outgoing payments this wallet did not
  /// build ([payments], by txid; from an imported backup file) in the wallet's
  /// own storage, so they outlive the import, and [loadTxHistory] gives them to
  /// each transaction once it is synced. Fills gaps only: what is kept already
  /// stays. False where this coin keeps none, which is the default.
  //
  // TODO(backup): for Monero, also hand imported keys to wallet2 itself with a
  // `set_tx_key` binding in monero_c (one that does not ask the daemon), so
  // they are ordinary transaction keys every Monero tool sees.
  Future<bool> keepPaymentDetails(Map<String, BackedUpPayment> payments) async => false;

  /// What [keepPaymentDetails] kept for [txid], or null.
  @protected
  BackedUpPayment? keptPaymentDetails(String txid) => null;

  /// Whether an empty [readTxHistory] should replace the cached list rather than
  /// be ignored. False for network-derived histories (an empty sync is usually a
  /// disconnect, not an emptied wallet); a coin whose history is a local record
  /// set overrides this so a removed transaction actually disappears.
  @protected
  bool get emptyTxHistoryIsAuthoritative => false;

  Future<void> loadTxHistory({bool persistCount = true}) async {
    final previousLength = _txHistory.length;
    final newHistory = _withCarriedFields(readTxHistory());

    final hasPendingTx =
        newHistory.isNotEmpty && newHistory.first.confirmations < requiredConfirmations;

    final hadGrowth = newHistory.length > previousLength;

    // Keep the cached list when a sync returns nothing, e.g. not connected yet —
    // unless this coin's history is a local record set, where an empty read is
    // authoritative (a tx was removed) rather than a failed fetch.
    if (newHistory.isNotEmpty || previousLength == 0 || emptyTxHistoryIsAuthoritative) {
      _setTxHistory(newHistory);
      if (newHistory.isNotEmpty) MetadataBackup.instance?.historyChanged(this);
    }

    if ((hadGrowth || hasPendingTx) && persistCount) {
      await persistTxHistoryCount();
    }

    if (hadGrowth) {
      // A transaction can appear without the synced height moving; a mempool
      // receipt does exactly that, and for a coin with a local cache it is
      // already in wallet2's, so a store() would write something the last one
      // did not.
      _markChainProgress();
      await onTxHistoryGrew();
    }
  }

  // ----- Incoming transaction notifications -----
  //
  // Hash-based, not count-based. Comparing transaction counts between refreshes
  // double-announces across isolates, loses a burst, and re-announces a mempool
  // payment when it confirms. See `tx_notifications.dart`.

  @protected
  String get txNotificationStateKey => prefKey('txNotificationState');

  /// Treats everything currently on chain as already seen.
  ///
  /// Called when a wallet is created or restored, [WalletManager] does it, and
  /// by the app when notifications are switched on, so the user is told about
  /// what arrives from here on rather than their whole history. Without it a
  /// restore announces every historical receipt as if it had just landed.
  Future<void> markExistingTxsAsNotified() async {
    await TxNotificationStore.write(
      txNotificationStateKey,
      TxNotificationState(
        cutoff: DateTime.now().millisecondsSinceEpoch ~/ 1000,
        announcedHashes: const [],
      ),
    );
  }

  /// Announces incoming transactions the user hasn't been told about yet.
  ///
  /// Safe to call from any isolate and as often as you like: what has been
  /// announced is persisted, so a background task, a foreground service and the
  /// UI can't double-announce or cancel each other out.
  ///
  /// State is recorded whether or not anything was announced. With no
  /// [incomingTxNotifier] installed, the core's equivalent of "notifications
  /// off"; these transactions still count as seen, so switching notifications
  /// on later does not replay them.
  ///
  /// [announce] false records the current history as seen without firing the
  /// notifier: the foreground calls it so a transaction the user watched arrive
  /// on screen is not re-announced by a background isolate afterwards. It marks
  /// only the transactions actually in history (hash + confirmed-only cutoff),
  /// so a receipt that has not synced yet is still announced later.
  Future<void> notifyNewIncomingTxs({bool announce = true}) {
    // One at a time. Several callers can ask at once (a run's own call, a
    // history-growth watch, a timer), and two that both read the state before
    // either wrote it would both announce the same payment.
    final next = _notifying.catchError((Object _) {}).then((_) => _notifyNow(announce: announce));
    _notifying = next;
    return next;
  }

  Future<void> _notifying = Future.value();

  Future<void> _notifyNow({required bool announce}) async {
    final unlisted = unlistedReceipts;
    try {
      await _notifyFrom([..._txHistory, ...unlisted], announce: announce);
    } finally {
      // Decided either way (announced, or seen while the user watched), so
      // none is offered twice.
      if (unlisted.isNotEmpty) forgetUnlistedReceipts(unlisted.map((tx) => tx.hash));
    }
  }

  /// Receipts this wallet knows of with no transaction to show for them: an
  /// Ethereum balance that rose while nothing in the history explains it (no
  /// explorer configured, or one that does not list the transfer). Announced
  /// like a history entry, never shown in the history; [forgetUnlistedReceipts]
  /// is told once they have been through a notification pass.
  @protected
  List<TxDetails> get unlistedReceipts => const [];

  @protected
  void forgetUnlistedReceipts(Iterable<String> hashes) {}

  Future<void> _notifyFrom(List<TxDetails> history, {required bool announce}) async {
    final state = await TxNotificationStore.read(txNotificationStateKey);

    // Never seeded (fresh install, or an upgrade from a counter-based scheme): take the
    // current chain as the starting point instead of announcing a backlog.
    if (state.cutoff == null) {
      await markExistingTxsAsNotified();
      return;
    }

    final decision = decideTxNotifications(
      txHistory: history,
      cutoff: state.cutoff!,
      announcedHashes: state.announcedHashes,
    );

    final notifier = incomingTxNotifier;
    if (announce && notifier != null) {
      for (final tx in decision.toAnnounce) {
        notifier(tx, coinSymbol);
      }
    }

    // Nothing moved, so nothing to write. Worth the check: this runs on a timer
    // and every write is a keystore round trip.
    //
    // `toAnnounce` empty is what makes this exact; the hash list is only ever
    // rewritten from `toAnnounce`, so an empty one leaves it byte-identical. A
    // length comparison would not do: at the cap the list changes contents
    // without changing length.
    if (decision.toAnnounce.isEmpty && decision.cutoff == state.cutoff) return;

    await TxNotificationStore.write(
      txNotificationStateKey,
      TxNotificationState(cutoff: decision.cutoff, announcedHashes: decision.announcedHashes),
    );
  }

  Future<void> persistTxHistoryCount() async {
    if (_txHistory.isEmpty) return;
    await SharedPreferencesService.set<int>(prefKey('txHistoryCount'), _txHistory.length);
  }

  Future<int> getPersistedTxHistoryCount() async =>
      await SharedPreferencesService.get<int>(prefKey('txHistoryCount')) ?? 0;

  // ----- Orchestration -----

  Future<void> load() async {
    if (!isActive) return;
    await connectToDaemon();
    await refresh();
    // The same gate [refreshTask] applies, and for a sharper reason here. This
    // is the path an LWS->node switch lands on, and the wallet it lands on was
    // rebuilt from the seed moments ago: it has scanned nothing. Reading stats
    // from it yields a zero balance and an empty history, and [loadAllStats]
    // does not merely display those -- it persists them over the cached
    // snapshot, so the balance and the transactions stay gone. While the scan
    // runs, the last known figures are the honest ones; [pollSyncStatus] pulls
    // real ones the moment the wallet has actually caught up.
    if (deferStatsUntilSynced && !_isSynced) return;
    await loadAllStats();
  }

  /// Applies a connection change after the app has set + persisted it. The base
  /// just reconnects; a coin whose server *kind* can change (Monero LWS↔node)
  /// overrides this to rebuild the wallet for the new kind first.
  Future<void> applyConnectionChange({required String password}) => load();

  /// Brings any unattended-sync configuration into line with the app's settings.
  ///
  /// A no-op for every coin whose unattended run is a
  /// [BackgroundSyncMode.check]; a server already did the scanning, so there is
  /// nothing to configure and no key exposure to reduce.
  ///
  /// It exists because Monero writes its configuration into the wallet file:
  /// `setupBackgroundSync` rewrites the keys file and the background cache, so it
  /// needs an open wallet and the wallet password. The open path calls this on
  /// launch; this hook covers the other moment it must happen; the user
  /// changing the setting on a running app, where otherwise nothing would reach
  /// the wallet until the next launch and the feature would sit inert.
  ///
  /// Call it from [WalletManager.applyBackgroundSyncSettingAll] after persisting
  /// the setting, alongside the background-task re-registration.
  Future<void> applyBackgroundSyncSetting({required String password}) async {}

  Future<void> loadAllStats() async {
    if (!isActive) return;

    // Balance and sync state first; the tx history read is the slow one and
    // must not hold up the number the user is looking at.
    await Future.wait([
      loadIsSynced(),
      loadSyncedHeight(),
      loadUnlockedBalance(),
      loadTotalBalance(),
    ]);
    notifyListeners();

    await loadTxHistory();
    notifyListeners();

    if (await getIsConnected()) {
      await persistWalletSnapshot();
      await persistCache();
    }
  }

  /// Connects, or does nothing when this wallet is not in a state to connect.
  ///
  /// A wallet that is disabled, unopened or has no server configured is a
  /// no-op; the refresh cycle calls this on every coin the app holds, and most
  /// of them are usually one of those three.
  ///
  /// There is deliberately no throw for the unopened case: [isActive] already
  /// requires `_isLoaded`, so the early return above always wins and a guard
  /// that cannot fire would only mislead.
  Future<void> connectToDaemon() async {
    if (!isActive) return;
    await _doConnect();
  }

  /// True when [connectToDaemonImpl] needs only the persisted settings, so the
  /// manager can run it in parallel with [openExisting]. Coins whose connect
  /// touches the open wallet object (Monero) must leave this false.
  bool get canConnectBeforeOpen => false;

  Future<void> connectBeforeOpen() async {
    if (!canConnectBeforeOpen) return;
    if (!_enabledInApp || _connectionAddress.isEmpty) return;
    await _doConnect();
  }

  /// One connect at a time.
  ///
  /// A connect for the current settings is joined. One still running for
  /// settings [setConnection] has since replaced is waited out rather than
  /// joined or run beside: two connects at once put two native inits on one
  /// wallet, and whichever lands last picks the server, which could be the
  /// one the user just moved away from.
  Future<void> _doConnect() async {
    while (true) {
      final existing = _connectInFlight;
      if (existing == null) break;
      if (_connectInFlightGeneration == _connectGeneration) return existing;
      try {
        await existing;
      } catch (_) {}
    }

    final generation = _connectGeneration;
    final future = _connectImpl(generation);
    _connectInFlight = future;
    _connectInFlightGeneration = generation;
    try {
      await future;
    } finally {
      // Only our own: a connect for newer settings may have replaced it.
      if (identical(_connectInFlight, future)) _connectInFlight = null;
    }
  }

  Future<void> _connectImpl(int generation) async {
    _lastConnectAttempt = DateTime.now();

    // Settings replaced mid-connect: whatever this attempt learns is about the
    // old server, so it reports nothing. The next connect reports for the new.
    bool stale() => generation != _connectGeneration;

    // Tor can't reach a LAN; it would hand the name to an exit. Refuse before any
    // proxy work. Keyed on Tor, not on having a proxy — a user's own proxy is fine.
    if (isLocalHostRoutedThroughTor(
      Uri.parse('http://$_connectionAddress').host,
      viaTor: _connectionUseTor,
    )) {
      walletLog(LogLevel.warn, 'refusing to reach a local address over Tor');
      _torRequirementBroken = true;
      _isConnected = false;
      _connectFailures++;
      notifyListeners();
      return;
    }

    String? torProxyPort;
    if (_connectionUseTor) {
      final proxyInfo = await TorSettingsService.sharedInstance.getProxy();
      if (stale()) return;
      if (proxyInfo == null) {
        // Fail closed. A connection configured for Tor must never fall back to
        // clearnet; that would deanonymise the user silently.
        walletLog(LogLevel.warn, 'useTor set but no Tor proxy; skipping connect');
        _torRequirementBroken = true;
        _isConnected = false;
        _connectFailures++;
        notifyListeners();
        return;
      }
      torProxyPort = proxyInfo.port.toString();
    }

    final proxyPort = torProxyPort ?? _connectionProxyPort;

    // Require onion addresses to go through Tor or a SOCKS proxy
    if (isUnroutedOnion(_connectionAddress, viaProxy: proxyPort.isNotEmpty)) {
      walletLog(LogLevel.warn, 'onion address with no Tor route; skipping connect');
      _torRequirementBroken = true;
      _isConnected = false;
      _connectFailures++;
      notifyListeners();
      return;
    }

    try {
      await connectToDaemonImpl(address: _connectionAddress, proxyPort: proxyPort);
    } catch (e) {
      if (!stale()) _connectFailures++;
      rethrow;
    }
    if (stale()) return;

    _hasAttemptedConnection = true;
    final connected = await getIsConnected();
    if (stale()) return;
    _isConnected = connected;
    _connectFailures = _isConnected ? 0 : _connectFailures + 1;
    notifyListeners();
  }

  /// Backoff schedule for reconnect attempts, in seconds.
  static const _reconnectBackoffSeconds = [1, 2, 5, 10, 20];

  /// Retries a connection that isn't up, on a short backoff.
  ///
  /// Without this the only reconnect is the 20s refresh cycle, so
  /// a connect that fails at launch (Tor not ready, node briefly unreachable)
  /// leaves the wallet doing nothing behind a spinner for up to 20 seconds.
  /// Whether [_retryConnectIfDue] would attempt a reconnect at [now].
  ///
  /// Extracted for the same reason `looksLikeMoneroNodeBody` is a function: the
  /// only caller runs on a timer, so the schedule is otherwise testable only by
  /// waiting out real seconds. The decision is the part worth pinning; a
  /// backoff that never expires and one that ignores its own delay both look
  /// like "reconnects eventually" from outside.
  @visibleForTesting
  bool isReconnectDue(DateTime now) {
    if (!isActive || _isConnected || _connectInFlight != null) return false;
    if (_torRequirementBroken) return false;

    final lastAttempt = _lastConnectAttempt;
    if (lastAttempt == null) return true;

    final index = min(_connectFailures, _reconnectBackoffSeconds.length - 1);
    return now.difference(lastAttempt) >= Duration(seconds: _reconnectBackoffSeconds[index]);
  }

  Future<void> _retryConnectIfDue() async {
    if (!isReconnectDue(DateTime.now())) return;

    try {
      await connectToDaemon();
      if (!_isConnected || _syncSuspended) return;
      await refresh();
      if ((deferStatsUntilSynced && !_isSynced) || _syncSuspended) return;
      await loadAllStats();
    } catch (e) {
      walletLog(LogLevel.warn, 'Reconnect attempt failed: $e');
    }
  }

  /// Wipes the wallet: its files, its native handle, and everything persisted
  /// under its namespace.
  ///
  /// The timers are held off, for the same reason as in the LWS<->node rebuild
  /// ([runWithSyncSuspended]): [deleteFiles] closes the native wallet, and a refresh or
  /// connection tick inside its native section when the handle is freed is a
  /// use-after-free -- a SIGSEGV, not a catchable Dart error. The window is
  /// wide open here, because nothing has told the timers to stand down yet:
  /// `_isLoaded` is still true throughout the close, so `isActive` is true, and
  /// a tick that finds `_isConnected` false will happily `init` the wallet and
  /// restart its scan thread while the object underneath is being destroyed.
  Future<void> delete() async {
    _locks++;
    await _suspended(() async {
      if (_takingKeys case final opening?) await opening;
      // A server that does not answer must not hold up the delete. With the
      // keys and the password gone nothing begins a save any more, and one under
      // way is waited for: it would put a file back.
      await _stopNetworkOrLog();
      _cachePassword = null;
      forgetSpendKeys();
      await _settle(patience: lockPatience);
      await _cacheWrite;
      await _storing;
      await deleteFiles();
      await clearPersistedState();
    });
    _viewOnly = false;
    _keysHalfBack = false;
    setIsLoaded(false);
  }

  /// Checkpoints and closes the open wallet, then forgets the cache password
  /// and everything decrypted with it. Files and settings stay; the next
  /// [openExisting] needs the password again. [WalletManager.fullyLock] calls
  /// this on every wallet.
  ///
  /// The keys do not wait for a server: what is under way on the network is
  /// ended ([stopNetworkWork]), the wallet is saved, and then what holds a key
  /// goes. Only [closeFiles] waits for the timers' work to come out, and no
  /// longer than [lockPatience]. An open under way is waited for, as in
  /// [enterViewOnly]. Two callers at once share one close.
  Future<void> close() {
    _locks++;
    return _closing ??= _close().whenComplete(() => _closing = null);
  }

  Future<void>? _closing;

  Future<void> _close() async {
    await _suspended(() async {
      if (_takingKeys case final opening?) await opening;
      // A connect under way reports nothing any more, and the next open does
      // not join it.
      _connectGeneration++;
      await _stopNetworkOrLog();
      if (_isLoaded) {
        // A full disk must not leave the keys in memory. What is lost is what
        // changed since the last save that worked: scan progress, balance and
        // history, all of which the next sync reads again. A payment's own record
        // was saved before it went out, if that could be done.
        await _saveOrLog('the wallet', pauseSyncAndStore);
        await _saveOrLog('the cache', persistCache);
      }
      _cachePassword = null;
      forgetSpendKeys();
      await _settle(patience: lockPatience);
      await closeFiles();
    });
    _cachePassword = null;
    _cache = {};
    _cacheLoaded = false;
    _cacheDirty = false;
    _cacheRevisions.clear();
    _viewOnly = false;
    _keysHalfBack = false;
    setIsLoaded(false);
  }

  /// [save], for a lock, which goes on whether or not it works.
  Future<void> _saveOrLog(String what, Future<void> Function() save) async {
    try {
      await save();
    } catch (e) {
      walletLog(LogLevel.error, 'Locking without having saved $what: ${e.runtimeType}');
    }
  }

  /// Ends what this wallet has under way on the network, for a close or a
  /// delete: it fails now, not when the server's time is up. A broadcast this
  /// cuts short counts as one that was not answered.
  @protected
  Future<void> stopNetworkWork() async {}

  Future<void> _stopNetworkOrLog() async {
    try {
      await stopNetworkWork();
    } catch (e) {
      walletLog(LogLevel.warn, 'Could not end the network work: ${e.runtimeType}');
    }
  }

  /// Drops the recovery phrase, the private keys and the wallet password that
  /// a coin holds itself, before [closeFiles] can. Nothing to do for a coin
  /// whose native wallet holds them: it drops them as it closes.
  @protected
  void forgetSpendKeys() {}

  /// Closes the native wallet, deleting nothing. A coin with no native wallet
  /// drops what it holds itself: the recovery phrase, its keys, the wallet
  /// password, and the addresses and history that came with them.
  @protected
  Future<void> closeFiles() async {}

  Future<void> clearPersistedState() async {
    for (final k in ['walletRestoreHeight', 'txHistoryCount']) {
      await SharedPreferencesService.remove(prefKey(k));
    }
    _cache = {};
    _cacheDirty = false;
    // Or the next persist skips the encode on a revision that describes a cache
    // that no longer exists, and the wiped values are never rewritten.
    _cacheRevisions.clear();
    await WalletCacheStore.delete(coinSymbol);
    // Two secrets, two lifetimes: a deleted wallet must not leave a marker
    // behind. Left in place, the next wallet on this device inherits a cutoff
    // from someone else's history and stays silent about its own first receipts.
    await TxNotificationStore.delete(txNotificationStateKey);
  }

  /// Stops any native scan thread and checkpoints what it managed to scan.
  ///
  /// Required for background sync: nothing else closes the wallet
  /// when a background task ends, so a refresh left running keeps pulling
  /// blocks past the end of the task and everything scanned since the last
  /// checkpoint is lost with the isolate.
  ///
  /// **Unconditional, and it must stay that way.** This is the teardown
  /// checkpoint, and it is the one write whose absence is not a wasted write
  /// but a lost window: the native scan thread advances state Dart cannot
  /// observe, so a dirty flag that happens to be clear here turns "bounded
  /// rescan after a kill" into "lost everything since the last store". The
  /// Only the timer-driven stores are gated; see [_storeIfDirty].
  Future<void> pauseSyncAndStore() async {
    if (!_isLoaded) return;
    await pauseSync();
    await _recordStore();
  }

  /// Stops a running native scan. No-op for coins that have none.
  @protected
  Future<void> pauseSync() async {}

  /// Records a zero balance for a wallet just created from a freshly generated
  /// seed, which cannot have received anything yet.
  ///
  /// Without it the balance stays unknown until the first sync loads stats,
  /// and a coin that defers stats until synced (Monero in node mode) leaves
  /// the home screen on a skeleton, fiat included, for the whole initial scan.
  /// The first [loadAllStats] replaces it with real figures. Only for a seed
  /// generated this session; on a restored one zero would be a lie.
  void markFreshlyGenerated() {
    if (!_isLoaded) return;
    _unlockedBalanceBaseUnits ??= BigInt.zero;
    _totalBalanceBaseUnits ??= BigInt.zero;
    notifyListeners();
  }

  // ----- Protected state mutators -----

  @protected
  void setIsLoaded(bool value) {
    _isLoaded = value;
    if (!value) {
      _hasAttemptedConnection = false;
      _isConnected = false;
      _isSynced = false;
      _syncedHeight = null;
      _unlockedBalanceBaseUnits = null;
      _totalBalanceBaseUnits = null;
      _setTxHistory([]);
    }
    notifyListeners();
  }

  @protected
  void setIsConnected(bool value) => _isConnected = value;

  // The four below mark the wallet's persisted state dirty **only when the
  // value actually differs**, and only for a coin whose `store()` tracks the
  // chain at all; see [storeTracksChainProgress]. That pair of conditions is
  // what makes the gate on [_storeIfDirty] mean anything. `setIsConnected` is
  // not among them: connectivity is not wallet state and nothing writes it.

  @protected
  void setIsSynced(bool value) {
    if (_isSynced != value) _markChainProgress();
    _isSynced = value;
  }

  @protected
  void setSyncedHeight(int? value) {
    // The signal that a native scan advanced. Dart cannot see wallet2's cache
    // change, so a moving height is the only observable proof that a store()
    // would write something new, which makes this the load-bearing one for
    // Monero in node mode.
    if (_syncedHeight != value) _markChainProgress();
    _syncedHeight = value;
  }

  @protected
  void setUnlockedBalanceBaseUnits(BigInt? value) {
    if (_unlockedBalanceBaseUnits != value) _markChainProgress();
    _unlockedBalanceBaseUnits = value;
  }

  @protected
  void setTotalBalanceBaseUnits(BigInt? value) {
    if (_totalBalanceBaseUnits != value) _markChainProgress();
    _totalBalanceBaseUnits = value;
  }

  // ----- Store gating -----

  /// Whether [store] persists anything that moves with the chain.
  ///
  /// **Default true**, and deliberately the safe answer: a coin whose `store()`
  /// writes a scan cache, Monero's `wallet2::store()`, has to checkpoint as
  /// the chain advances, and a coin added later that never thinks about this
  /// should err towards writing rather than towards silently stopping.
  ///
  /// Bitcoin and Ethereum override it to false. Their wallet files hold a
  /// mnemonic, derived addresses, next-index counters and a restore date, and
  /// none of that changes because a block arrived; so inheriting the height
  /// signal would rewrite an Ethereum wallet file, PBKDF2 and all, once per
  /// Ethereum block forever. Those coins call [markStoreDirty] at the mutations
  /// that do change their file.
  @protected
  bool get storeTracksChainProgress => true;

  void _markChainProgress() {
    if (storeTracksChainProgress) markStoreDirty();
  }

  bool _storeDirty = false;

  /// Bumped by every [markStoreDirty]. Read around the `await` in
  /// [_recordStore] so a mutation that lands *during* a store is not thrown
  /// away by the flag being cleared afterwards.
  int _storeGeneration = 0;

  /// Records that a `store()` would now write something new.
  ///
  /// For subclasses whose persisted state changes somewhere the base cannot
  /// see. Call it at the mutation, not at each call site that leads to one:
  /// Bitcoin's derived address rows are appended by `_ensureAddressesUpTo`,
  /// reached from the send, receive, primary-address and scan paths, and one
  /// call inside it covers all four where four call sites would drift.
  ///
  /// Deliberately not a state *fingerprint*. Height, balance and transaction
  /// count miss exactly this kind of state, and a fingerprint that misses
  /// something fails silently; the wallet stops persisting and nothing says so.
  @protected
  void markStoreDirty() {
    _storeDirty = true;
    _storeGeneration++;
  }

  /// True when [store] has something new to write. For subclass overrides of
  /// the persist paths, and for tests.
  @protected
  bool get storeDirty => _storeDirty;

  /// The last [store], under way or done ([delete]).
  Future<void> _storing = Future.value();

  /// [store], plus the bookkeeping every store shares.
  ///
  /// One helper for both call sites so a checkpoint at T is not followed by a
  /// redundant full store seconds later, and so the flag is cleared in exactly
  /// one place.
  Future<void> _recordStore() async {
    final generation = _storeGeneration;
    _lastSyncCheckpoint = DateTime.now();
    final storing = store();
    _storing = storing.then((_) {}, onError: (Object _) {});
    await storing;
    // Cleared only if nothing was marked dirty inside the await above.
    // `pollSyncStatus` runs on its own timer and can move the synced height
    // mid-store; clearing unconditionally would drop a mutation nothing wrote.
    if (_storeGeneration == generation) _storeDirty = false;
  }

  Future<void> _storeIfDirty() async {
    if (!_storeDirty) return;
    await _recordStore();
  }

  // ----- Timers -----

  void _startTimers() {
    _scheduleConnectionCheck();
    _refreshTimer = Timer.periodic(const Duration(seconds: 20), (_) => refreshTask());
  }

  /// Poll interval while syncing. Fast by default so the UI flips to "synced"
  /// promptly; coins whose status poll contends with an on-device scan back off.
  @protected
  Duration get syncingPollInterval => const Duration(seconds: 1);

  /// Minimum spacing between (potentially networked) connectivity checks.
  @protected
  Duration get connectivityCheckInterval => const Duration(seconds: 15);

  /// Runs on the fast cadence. Coins whose sync state can flip between refresh
  /// cycles, a Monero full node sets "synchronized" from a background thread,
  /// override this to pick it up promptly.
  @protected
  Future<void> pollSyncStatus() async {}

  /// When true, [refreshTask] skips [loadAllStats] until synced, so heavy
  /// reads don't contend with an on-device scan. Only safe when sync status is
  /// updated independently; see [pollSyncStatus].
  @protected
  bool get deferStatsUntilSynced => false;

  void _scheduleConnectionCheck() {
    if (_disposed) return;
    final interval = _isSynced ? const Duration(seconds: 20) : syncingPollInterval;
    _connectionTimer = Timer(interval, () async {
      // One that fails, on a wallet a lock closed under it, is not the last:
      // the next one is what notices that the wallet has synced.
      try {
        await checkConnectionTask();
      } catch (e) {
        walletLog(LogLevel.warn, 'connection check failed: ${e.runtimeType}');
      }
      _scheduleConnectionCheck();
    });
  }

  /// One tick of the connection timer.
  ///
  /// Visible for testing along with [refreshTask]: between them these two are
  /// the whole periodic behaviour of this class; the reconnect, the throttled
  /// connectivity probe, the sync poll and the deferred-stats branch, and a
  /// `Timer` on a 1-to-20 second period is not something a unit test can wait
  /// out. Nothing outside the schedulers calls either.
  @visibleForTesting
  Future<void> checkConnectionTask() async {
    if (!isActive || _connectionCheckInFlight || _syncSuspended) return;

    if (_torRequirementBroken) {
      if (_isConnected) {
        _isConnected = false;
        notifyListeners();
      }
      return;
    }

    _connectionCheckInFlight = true;
    try {
      // The connectivity probe can be networked, so throttle it; local sync
      // polling still runs every tick so the UI stays responsive.
      final now = DateTime.now();
      if (_lastConnectivityCheck == null ||
          now.difference(_lastConnectivityCheck!) >= connectivityCheckInterval) {
        _lastConnectivityCheck = now;
        final connected = await getIsConnected();
        if (connected != _isConnected) {
          walletLog(LogLevel.info, 'Connection status changed to: $connected');
          _isConnected = connected;
          notifyListeners();
        }
      }

      if (_syncSuspended) return;

      // Not awaited: a connect can take seconds over Tor and must not hold up
      // the sync poll below. Re-entry is guarded by _connectInFlight. Tracked,
      // though: after connecting it refreshes and reads stats, and a rebuild
      // must not close the wallet under those.
      if (_retryInFlight == null) {
        final retry = _retryConnectIfDue().whenComplete(() => _retryInFlight = null);
        _retryInFlight = retry;
        unawaited(retry);
      }

      await pollSyncStatus();
    } finally {
      _connectionCheckInFlight = false;
    }
  }

  /// How long a stretch of scanning a kill is allowed to cost.
  @protected
  Duration get syncCheckpointInterval => const Duration(minutes: 3);

  /// Persists scan progress at most every few minutes during a long sync, so
  /// checkpointing doesn't stall the native scan the way a per-cycle store would.
  ///
  /// Gated on [_storeDirty] as well as the clock. Without that, a stalled scan
  /// (dead node, a `refresh()` that threw, a paused thread) rewrites a
  /// byte-identical cache every three minutes for as long as the app is open,
  /// and each of those writes is a truncate-then-rewrite with a corruption
  /// window.
  ///
  /// The clock stays the trigger rather than blocks scanned: it already bounds
  /// the loss window from both ends, since three minutes of scanning is three
  /// minutes of rescanning however fast the node is.
  Future<void> _checkpointStoreIfDue() async {
    if (!_storeDirty) return;
    final now = DateTime.now();
    if (_lastSyncCheckpoint != null &&
        now.difference(_lastSyncCheckpoint!) < syncCheckpointInterval) {
      return;
    }
    await _recordStore();
  }

  /// One tick of the refresh timer. See [checkConnectionTask] on visibility.
  @visibleForTesting
  Future<void> refreshTask() async {
    if (!isActive || _refreshInFlight || _torRequirementBroken || _syncSuspended) return;

    _refreshInFlight = true;
    _refreshReadAhead = true;
    final done = _refreshDone = Completer<void>();
    try {
      try {
        if (!_isConnected) await connectToDaemon();
      } catch (e) {
        // Connect threw: the wallet may be unusable, so end the cycle rather
        // than refresh a dead wallet.
        walletLog(LogLevel.warn, 'connect failed: $e');
        return;
      }
      // Asked after each step: what ends one for a lock must not let the next
      // begin.
      if (_syncSuspended) return;
      // Note: NOT gated on _isConnected. A connect that returns without throwing
      // is enough to proceed; a light wallet syncs server-side, and it is
      // refresh() (the login/scan round-trip) that advances the sync and makes
      // the daemon finally report connected. Gating on _isConnected here would
      // deadlock LWS: never refresh, so never connected, so never refresh.
      // refresh()/loadAllStats() self-guard on _daemonInitialised; a
      // disconnected node falls through to the deferred-stats branch below.

      // While an on-device scan runs, leave the wallet alone: refresh(), the
      // history read and store() each take the wallet lock and stall the native
      // scan thread. Just checkpoint occasionally so an interrupted sync can
      // resume; pollSyncStatus loads stats once it catches up.
      if (deferStatsUntilSynced && !_isSynced) {
        await _checkpointStoreIfDue();
        return;
      }

      try {
        await refresh();
      } catch (e) {
        walletLog(LogLevel.warn, 'refresh failed: $e');
      }
      if (_syncSuspended) return;
      _refreshReadAhead = false;
      try {
        await loadAllStats().timeout(_statsTimeout);
      } catch (e) {
        walletLog(LogLevel.error, 'Error loading all stats: $e');
      }
      // Gated here rather than inside store(): store() is also the teardown
      // checkpoint (pauseSyncAndStore), the post-send flush (commitTx) and the
      // end of a restore, and every one of those must write unconditionally.
      // This is the only call that fires three times a minute forever.
      if (_syncSuspended) return;
      await _storeIfDirty();
    } finally {
      _refreshInFlight = false;
      _refreshReadAhead = false;
      done.complete();
    }
  }

  static const _statsTimeout = Duration(seconds: 20);

  /// One refresh cycle now ([refreshTask]: connect if needed, the coin's own
  /// refresh, then balances and history), returning once it is done.
  ///
  /// For an unattended run, which acts on what the check found as soon as it
  /// has it, instead of waiting for the 20-second timer to run the check and a
  /// poll to notice. A cycle the timer already started is waited out first, and
  /// then one more runs, since the one under way may have read the server
  /// before the connection this run made.
  Future<void> checkNow() async {
    final running = _refreshDone;
    if (running != null && !running.isCompleted) await running.future;
    await refreshTask();
  }

  // ----- Reads the backend asks for -----

  /// The read [readAfterChange] started, while it runs.
  Future<void>? _changeRead;

  /// Another change arrived during [_changeRead]: read once more after it.
  bool _changeAgain = false;

  /// Reads balances and history now, because the backend says they changed (a
  /// push from a light-wallet server, the end of a sync, a scan batch that
  /// found a payment), rather than on the next 20-second [refreshTask].
  /// Changes that arrive during a read fold into one more read after it.
  ///
  /// Under the timer read's own rules. Not while the timers are held off
  /// ([runWithSyncSuspended], which also waits for a read under way). Not
  /// during an on-device catch-up ([deferStatsUntilSynced]) in a session the
  /// user is in: that read would stall the scan and save a partial balance
  /// over the snapshot, and [pollSyncStatus] reads once it catches up. An
  /// unattended run reads anyway: what the scan found is what it is there to
  /// announce, and it saves no snapshot.
  @protected
  void readAfterChange() {
    if (!isActive || _syncSuspended || _torRequirementBroken) return;
    final deferring = deferStatsUntilSynced && !_isSynced;
    if (deferring && !unattended) return;
    // A refresh cycle that has yet to read reads it anyway: a sync the app
    // asked for reports its own change at its end, just before that read.
    if (_refreshInFlight && _refreshReadAhead && !deferring) return;
    if (_changeRead != null) {
      _changeAgain = true;
      return;
    }
    walletLog(LogLevel.info, 'Wallet changed; reading it now.');
    _changeRead = _readChanges();
  }

  Future<void> _readChanges() async {
    try {
      do {
        _changeAgain = false;
        // Bounded as the timer's read is: [runWithSyncSuspended] waits for
        // this one, and a stuck read must not hold up a rebuild or a close.
        await loadAllStats().timeout(_statsTimeout);
      } while (_changeAgain && isActive && !_syncSuspended);
    } catch (e) {
      walletLog(LogLevel.warn, 'Reading the wallet after a change failed: $e');
    } finally {
      _changeRead = null;
    }
  }

  /// Runs [action] with the refresh/connection timers held off, after draining
  /// any tick already inside its native section.
  ///
  /// A connection-change rebuild (LWS↔node) closes and reopens the native
  /// wallet. A timer-driven `store()` / `refresh()` / `getIsConnected()` racing
  /// that close would find the wallet gone halfway, or the next one in its
  /// place. With [patience] it waits no longer than that: for a lock, and for
  /// what a lock waits for ([takingKeys]), which a server must not hold up, and
  /// which every backend takes in the middle of a call ([lockPatience]).
  @protected
  Future<T> runWithSyncSuspended<T>(Future<T> Function() action, {Duration? patience}) =>
      _suspended(() async {
        await _settle(patience: patience);
        return action();
      });

  /// How long a lock waits for what the timers have under way, once told to
  /// stop, before it takes the keys all the same. What is left then fails: it
  /// finds the wallet closed.
  static const lockPatience = Duration(seconds: 2);

  Future<T> _suspended<T>(Future<T> Function() action) async {
    _syncSuspendDepth++;
    _syncSuspended = true;
    try {
      return await action();
    } finally {
      _syncSuspendDepth--;
      if (_syncSuspendDepth == 0) _syncSuspended = false;
    }
  }

  /// Waits for the work under way to come out, for as long as [patience] if
  /// one is given.
  Future<void> _settle({Duration? patience}) {
    final settled = _workUnderWay();
    if (patience == null) return settled;
    return settled.timeout(
      patience,
      onTimeout: () => walletLog(LogLevel.warn, 'Going on with network work still under way'),
    );
  }

  Future<void> _workUnderWay() async {
    while (_refreshInFlight || _connectionCheckInFlight) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    // A connect fired unawaited by the connection tick can still hold the
    // handle; let it finish too, and the refresh that follows it.
    try {
      await _connectInFlight;
    } catch (_) {}
    try {
      await _retryInFlight;
    } catch (_) {}
    // And a read the backend asked for ([readAfterChange]); no new one
    // starts while suspended.
    await _changeRead;
  }

  /// Dropped rather than thrown once [dispose] has run.
  ///
  /// Cancelling the timers does not cancel what they already started. A connect
  /// over Tor takes seconds and `loadAllStats` runs with a twenty-second
  /// timeout, so a wallet can be disposed inside either window; the app
  /// switches coins, a background isolate ends, and every one of those paths
  /// finishes with a `notifyListeners()`. `ChangeNotifier` reads that as
  /// use-after-dispose and throws, which in debug takes down whatever was
  /// awaiting the call.
  ///
  /// After dispose there are no listeners left, so the notification has nowhere
  /// to go and dropping it is the whole correct behaviour. Guarding here rather
  /// than at each call site because the call sites are a list, and the next one
  /// added gets left off it.
  @override
  void notifyListeners() {
    if (_disposed) return;
    super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _connectionTimer?.cancel();
    _refreshTimer?.cancel();
    super.dispose();
  }
}
