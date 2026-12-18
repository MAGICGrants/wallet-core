import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:bip39/bip39.dart' as bip39;
import 'package:bitcoin_base/bitcoin_base.dart';
import 'package:blockchain_utils/blockchain_utils.dart';

import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_infra/wallet_infra.dart';

import 'bitcoin_keys.dart';
import 'bitcoin_pending_tx.dart';
import 'bitcoin_txid.dart';
import 'coin_selection.dart';
import 'electrum_api.dart';
import 'electrum_client.dart';
import 'fees.dart';

/// BIP84 (P2WPKH) Bitcoin-family wallet backed by a user-supplied Electrum server.
///
/// Implemented by mainnet `BitcoinWallet` and testnet `BitcoinTestnetWallet` via
/// different derivation paths (`m/84'/0'/0'` vs `m/84'/1'/0'`).
///
/// Things to know when working on this class:
///
///  - the Electrum client is injected ([ElectrumApi]), so everything above it is
///    testable without a socket;
///  - amounts cross the [CryptoWallet] boundary as `BigInt` base units;
///  - restores are driven by [SeedSource] and [RestorePoint];
///  - txids, scripthashes and raw server error strings must not be logged in the
///    clear. Use `Redact`.
class BitcoinChainWallet extends CryptoWallet {
  BitcoinChainWallet({
    required this._network,
    required this._bip84AccountPath,
    required String coinSymbol,
    required this._blockchainName,
    required this._iconAsset,
    required this._connectionAddressExample,
    required this._isTestnet,
    ElectrumApi? client,
  }) : _coinSymbol = coinSymbol,
       _client = client ?? ElectrumClient(coinSymbol: coinSymbol) {
    _client.onConnectionChanged = (connected) {
      if (!connected) {
        _liveConnection = null;
        // Server-side subscriptions die with the socket; force re-subscribe
        // on reconnect. _statusByScripthash kept so unchanged scripthashes
        // skip the refetch when subscribe returns the same status.
        _subscribedScripthashes.clear();
        // Retry fee methods against whatever server we reconnect to.
        _feeHistogramUnavailable = false;
        _estimateFeeUnavailable = false;
      }
    };
  }

  static const int _gapLimit = 10;
  static const int _satsPerBtc = 100000000;
  static const double _defaultFeeRateSatVb = 5;

  /// Lowest rate worth building at, in sat/vB.
  ///
  /// Not a policy ceiling's mirror image; this is protocol. Bitcoin Core's
  /// default `minrelaytxfee` is 1000 sat/kvB, i.e. 1 sat/vB, and below it a
  /// transaction is not relayed by anyone, so paying it is the same as not
  /// sending. Distinct from the *upper* bound this repo deliberately does not
  /// have.
  static const double _minRelayFeeRateSatVb = 1;

  static const int _externalChain = 0;
  static const int _internalChain = 1;

  // P2WPKH virtual sizes (vbytes) for fee/selection estimates.
  static const int _txOverheadVsize = 10;
  static const int _inputVsize = 68;
  static const int _outputVsize = 31;
  static const int _dustThresholdSats = 546;

  /// 21M BTC in satoshis, the ceiling [_satsFromBaseUnits] checks against.
  static final BigInt _maxSats = BigInt.from(21000000) * BigInt.from(_satsPerBtc);

  final BitcoinNetwork _network;
  final String _bip84AccountPath;
  final String _coinSymbol;
  final String _blockchainName;
  final String _iconAsset;
  final String _connectionAddressExample;
  final bool _isTestnet;

  /// The Electrum seam. `ElectrumClient` in production, `FakeElectrumClient` in
  /// tests; same reason `MoneroWallet` takes a `MoneroBackend`: the paths worth
  /// testing here misbehave against a real server, and a
  /// socket cannot be made to misbehave on demand.
  final ElectrumApi _client;

  // The endpoint the live socket uses, so a changed connection reconnects
  // instead of being skipped as "already connected".
  ({String host, int port, bool useSsl, int? socksPort})? _liveConnection;

  // ----- In-memory wallet state (set once on open/restore) -----

  String? _mnemonic;
  Bip32Slip10Secp256k1? _accountHd;
  // Pre-derived account xprv carried over from the open isolate. Lets
  // _requireAccountHd reconstruct via fromExtendedKey (cheap) instead of
  // re-running mnemonicToSeed + path derive (~750ms cold).
  String? _accountXprv;
  // Per-chain HD nodes cached so _generateAddress pays only one child
  // derive per address. Cleared with [_accountHd].
  Bip32Slip10Secp256k1? _externalHd;
  Bip32Slip10Secp256k1? _internalHd;
  DateTime? _restoreDate;

  /// The account's extended public key, for a view-only open ([openViewOnly]):
  /// set only when [_mnemonic] is not. Addresses then come from public
  /// derivation, and anything that signs fails as "not loaded".
  String? _accountXpub;
  Bip32Slip10Secp256k1? _watchAccountHd;

  /// Last password used for encryption. Required so `store()` (called from the
  /// periodic refresh task on the base class) can re-seal the file without
  /// re-prompting the user. Set in [openExisting] / [restoreFromSeed].
  String? _lastPassword;

  // ----- Cached chain state (rebuilt on refresh) -----

  /// All HD addresses we have ever generated, in deterministic order.
  /// Index in this list does NOT match the BIP32 key index; use
  /// [_BtcAddress.index] for that. Receive/change chains are tracked
  /// separately via [_BtcAddress.isChange].
  final List<_BtcAddress> _addresses = [];

  /// Latest server-reported scripthash state, keyed by scripthash.
  final Map<String, _ScripthashState> _scripthashState = {};

  /// Scripthashes we've called `blockchain.scripthash.subscribe` on against
  /// the current socket. Cleared on disconnect so reconnect re-subscribes.
  final Set<String> _subscribedScripthashes = {};

  /// Latest known status hash per scripthash. Diffed against
  /// [_ScripthashState.statusAtFetch] to decide whether cached state is
  /// stale. Preserved across reconnects so brief outages don't cause
  /// pointless refetches.
  final Map<String, String?> _statusByScripthash = {};

  /// Debounce + dedupe for push-driven refresh. A burst of scripthash
  /// notifications coalesces into a single refresh + stats run.
  Timer? _pushDebounce;
  bool _pushPending = false;
  bool _pushHandlerActive = false;

  /// Re-entry guard for [refresh] so the periodic timer and a push-driven
  /// run don't interleave their gap-limit walks.
  bool _refreshing = false;

  /// Set when a fee RPC times out or errors so we don't re-wait on it every
  /// send. Reset on reconnect.
  bool _feeHistogramUnavailable = false;
  bool _estimateFeeUnavailable = false;

  /// Off by default: most public Electrum servers reject verbose tx
  /// responses. The verbose path stays in the code for self-hosted Fulcrum
  /// users; flip this true if you know your server supports it.
  bool _serverSupportsVerboseTx = false;

  /// Cache of fully-decoded transactions keyed by txid; populated lazily
  /// by [loadTxHistory].
  final Map<String, _TxCacheEntry> _txCache = {};

  /// What each coin this wallet has tried to spend really is, by outpoint
  /// (`txid:vout`): the output as its own parent transaction states it. Only
  /// parents whose bytes hash to the txid are read, so an entry is a fact about
  /// that transaction rather than a server's claim, and never goes stale.
  final Map<String, ParsedBtcOutput> _checkedPrevouts = {};

  /// Block timestamps keyed by height, from header subscription or
  /// `blockchain.block.header`.
  final Map<int, int> _blockTimeByHeight = {};

  int _bestHeight = 0;
  int _nextReceiveIndex = 0;
  int _nextChangeIndex = 0;

  // ----- CryptoWallet metadata -----

  @override
  String get coinSymbol => _coinSymbol;

  @override
  String get blockchainName => _blockchainName;

  // BIP-21; the amount param is the default `amount`. Testnet shares the scheme
  // and self-selects by address validity.
  @override
  String? get uriScheme => 'bitcoin';

  @override
  String get iconAsset => _iconAsset;

  @override
  int get decimals => 8;

  @override
  int get smallerDigits => 3;

  @override
  int get requiredConfirmations => 1;

  @override
  Duration get averageBlockTime => const Duration(minutes: 10);

  @override
  bool get isTestnet => _isTestnet;

  @override
  String get connectionTypeName => 'Electrum server';

  @override
  String get connectionAddressExample => _connectionAddressExample;

  /// Electrum is raw TCP: there is no path to send requests under.
  @override
  bool connectionAllowsPath(String connectionType) => false;

  // ----- Persistence -----

  /// e.g. `${appDir}/mywallet_btc`.
  ///
  /// The base name comes from the app's [WalletFileNamer] rather than being
  /// hardcoded, so no app has to migrate on-disk state. Bitcoin has
  /// one file per coin; no LWS/node split to name around, which is why there
  /// is no `walletPathForType` equivalent here.
  Future<File> _walletFile() async {
    final dir = await getAppDir();
    return File('${dir.path}/${WalletAppConfig.instance.walletFileNamer(coinSymbol)}');
  }

  @override
  Future<bool> hasExistingWallet() async {
    final file = await _walletFile();
    if (!await file.exists()) return false;
    final blob = (await file.readAsString()).trim();
    return WalletFileCrypto.isValidEncryptedBlobBase64(blob);
  }

  @override
  Future<void> openExisting({required String password}) async {
    final total = Stopwatch()..start();

    final fileTimer = Stopwatch()..start();
    final file = await _walletFile();
    final blob = (await file.readAsString()).trim();
    fileTimer.stop();

    final bip84AccountPath = _bip84AccountPath;
    final coinSymbol = _coinSymbol;
    final externalChain = _externalChain;
    final internalChain = _internalChain;
    final isTestnet = _isTestnet;

    // Captured outside the isolate: static state does not cross the boundary,
    // so an injected KDF would revert to the default inside and the decrypt
    // would fail. Same reason SeedStore and WalletCacheStore do it.
    final kdf = WalletFileCrypto.kdf;

    final isolateTimer = Stopwatch()..start();
    final result = await Isolate.run(
      () => openBitcoinWalletFromEncryptedBlob(
        blob: blob,
        password: password,
        bip84AccountPath: bip84AccountPath,
        coinSymbol: coinSymbol,
        isTestnet: isTestnet,
        externalChain: externalChain,
        internalChain: internalChain,
        kdf: kdf,
      ),
    );
    isolateTimer.stop();

    final applyTimer = Stopwatch()..start();
    _applyOpenResult(result.open, password);
    applyTimer.stop();

    total.stop();
    walletLog(
      LogLevel.info,
      'openExisting in ${total.elapsedMilliseconds}ms '
      '(file ${fileTimer.elapsedMilliseconds}ms, '
      'isolate ${isolateTimer.elapsedMilliseconds}ms '
      '[decrypt ${result.decryptMs}ms, derive ${result.deriveMs}ms, '
      '${result.open.addresses.length} addrs], '
      'apply ${applyTimer.elapsedMilliseconds}ms)',
    );
  }

  void _applyOpenResult(BitcoinWalletOpenResult result, String password) {
    _mnemonic = result.mnemonic;
    _accountXpub = null;
    _restoreDate = result.restoreDateIso != null ? DateTime.tryParse(result.restoreDateIso!) : null;
    _nextReceiveIndex = result.nextReceiveIndex;
    _nextChangeIndex = result.nextChangeIndex;
    _addresses
      ..clear()
      ..addAll(
        result.addresses.map(
          (a) => _BtcAddress(
            index: a.index,
            isChange: a.isChange,
            address: a.address,
            scriptHash: a.scriptHash,
          ),
        ),
      );
    // Clear first so the carried xprv survives (used by _requireAccountHd).
    _clearHdCache();
    _accountXprv = result.accountXprv;
    _lastPassword = password;
    setIsLoaded(true);
  }

  /// Invalidates the account/chain HD nodes and the cached xprv string.
  void _clearHdCache() {
    _accountHd = null;
    _accountXprv = null;
    _externalHd = null;
    _internalHd = null;
    _watchAccountHd = null;
  }

  /// Whether addresses can be derived: a full wallet, or a view-only one.
  bool get _canDeriveAddresses => _mnemonic != null || _accountXpub != null;

  /// The account node addresses derive from: the private one when the wallet
  /// is open, the public one from [_accountXpub] in a view-only run. Never
  /// for signing; that is [_requireAccountHd].
  Bip32Slip10Secp256k1 _addressAccountHd() {
    if (_mnemonic != null) return _requireAccountHd();
    final xpub = _accountXpub;
    if (xpub == null) throw StateError('Wallet is not loaded.');
    return _watchAccountHd ??= Bip32Slip10Secp256k1.fromExtendedKey(xpub);
  }

  Bip32Slip10Secp256k1 _requireAccountHd() {
    if (_accountHd != null) return _accountHd!;
    if (_mnemonic == null) {
      throw StateError('Wallet is not loaded.');
    }
    final timer = Stopwatch()..start();
    final xprv = _accountXprv;
    final hd = xprv != null
        ? Bip32Slip10Secp256k1.fromExtendedKey(xprv)
        : _deriveAccountHd(_mnemonic!);
    timer.stop();
    walletLog(
      LogLevel.info,
      'accountHd ${xprv != null ? 'import-xprv' : 'derive'} '
      'in ${timer.elapsedMilliseconds}ms',
    );
    return _accountHd = hd;
  }

  @override
  Future<void> restoreFromSeed({
    required SeedSource seed,
    required RestorePoint from,
    required String password,
  }) async {
    if (password.isEmpty) {
      throw Exception('Password should not be empty.');
    }
    // Bitcoin is BIP39-only, so this is
    // what turns "restore this polyseed wallet" into a skip rather than a
    // silently wrong derivation.
    checkSeedSupported(seed);

    if (seed.passphrase.isNotEmpty) {
      // BIP39 defines a passphrase, and honouring it would change every
      // derived address, but the wallet file has no field to persist it, so
      // the next open would re-derive without it and come up permanently
      // empty. Refuse rather than silently build a wallet we cannot reopen.
      throw UnsupportedSeedFormatException(
        seed.format,
        'a seed passphrase is not supported for $_coinSymbol',
      );
    }
    if (!bip39.validateMnemonic(seed.mnemonic)) {
      throw Exception('Invalid mnemonic.');
    }

    final restoreDate = await _resolveRestoreDate(from);

    final mnemonic = seed.mnemonic;
    final bip84AccountPath = _bip84AccountPath;
    final coinSymbol = _coinSymbol;
    final gapLimit = _gapLimit;
    final externalChain = _externalChain;
    final internalChain = _internalChain;
    final isTestnet = _isTestnet;
    final restoreDateIso = restoreDate?.toIso8601String();

    final result = await Isolate.run(
      () => bootstrapBitcoinWalletFromMnemonic(
        mnemonic: mnemonic,
        bip84AccountPath: bip84AccountPath,
        coinSymbol: coinSymbol,
        isTestnet: isTestnet,
        gapLimit: gapLimit,
        externalChain: externalChain,
        internalChain: internalChain,
        restoreDateIso: restoreDateIso,
      ),
    );

    _applyOpenResult(result, password);
    await _persistTo(password);
  }

  /// Maps a [RestorePoint] onto the only thing a Bitcoin wallet can record.
  ///
  /// Electrum walks the gap limit from index 0 on every refresh regardless of
  /// when the wallet was created, so unlike Monero there is nothing here to
  /// scan *from*; the date is metadata, kept because the app displays it. A
  /// height is not convertible to a date on this side, so it goes to the
  /// `walletRestoreHeight` pref that [getRestoreHeight] already reads.
  Future<DateTime?> _resolveRestoreDate(RestorePoint from) async {
    switch (from) {
      case RestoreFromDate(:final date):
        return date;
      case RestoreNewWallet():
        return DateTime.now();
      case RestoreFromHeight(:final height):
        await SharedPreferencesService.set<int>(prefKey('walletRestoreHeight'), height);
        return null;
      case RestoreFromSeedBirthday():
        // BIP39 carries no birthday, and checkSeedSupported has already
        // rejected the one encoding that does.
        return null;
    }
  }

  Future<void> _persistTo(String password) async {
    _lastPassword = password;
    final file = await _walletFile();
    // Holds the mnemonic and the account xprv: encrypted from bytes, with no
    // string of the whole file ([WalletFileCrypto.encryptJsonToBase64]).
    final json = {
      'mnemonic': _mnemonic,
      'next_receive_index': _nextReceiveIndex,
      'next_change_index': _nextChangeIndex,
      'restore_date_iso': _restoreDate?.toIso8601String(),
      if (_accountXprv != null) 'account_xprv': _accountXprv,
      'addresses': [
        for (final a in _addresses)
          {
            'index': a.index,
            'is_change': a.isChange,
            'address': a.address,
            'script_hash': a.scriptHash,
          },
      ],
    };
    await writeStringAtomic(file, await WalletFileCrypto.encryptJsonToBase64(json, password));
  }

  /// This wallet's file holds the mnemonic, the account xprv, the two
  /// next-index counters and the derived address rows. A new block changes none
  /// of them, so the base's chain-progress signal would rewrite the whole
  /// encrypted file, PBKDF2 included, every time the tip moved. The two
  /// things that *do* change it call [markStoreDirty] where they happen:
  /// `_ensureAddressesUpTo` when it appends rows, and `refresh()` when a walk
  /// moves an index.
  @override
  bool get storeTracksChainProgress => false;

  // ----- Wallet password changes -----

  @override
  Future<List<String>> walletPasswordFilePaths() async => [
    ...await super.walletPasswordFilePaths(),
    (await _walletFile()).path,
  ];

  /// Open, this wallet writes its file again under [to] and keeps using it.
  /// Closed (a hidden testnet coin), its file is re-encrypted as it is; one
  /// that opens with neither password is left, and rebuilt from the seed
  /// when the coin next opens.
  @override
  Future<void> changeWalletPassword({required String from, required String to}) async {
    await super.changeWalletPassword(from: from, to: to);
    if (_mnemonic != null && _lastPassword != null) {
      await _persistTo(to);
    } else if (!await rekeyWalletFile(await _walletFile(), from: from, to: to)) {
      walletLog(LogLevel.warn, 'Wallet file opens with neither password; left as it is');
    }
  }

  @override
  Future<bool> store() async {
    if (_mnemonic == null || _lastPassword == null) return false;
    try {
      await _persistTo(_lastPassword!);
      return true;
    } catch (e) {
      walletLog(LogLevel.warn, 'store failed: ${e.runtimeType}');
      return false;
    }
  }

  @override
  Future<void> persistWalletSnapshot() async {
    await super.persistWalletSnapshot();
    await _persistTxCache();
    await _persistScripthashState();
  }

  @override
  Future<void> loadPersistedSnapshot() async {
    await super.loadPersistedSnapshot();
    await _loadTxCache();
    await _loadScripthashState();
  }

  Future<void> _persistTxCache() async {
    if (_txCache.isEmpty) return;
    try {
      // Revision-gated: this runs on the 20-second cycle and the encode is over
      // every decoded transaction the wallet holds; the second of Bitcoin's
      // two extra full encodes per tick, on top of the base's history.
      // `height` and `status` are what change; `verbose` is immutable once
      // fetched and `first_seen_at` / `broadcast_at` are set once.
      cachePutIfRevised(
        'cachedTxBlobs',
        [
          _txCache.length,
          for (final e in _txCache.entries) '${e.key}:${e.value.height}:${e.value.status.name}',
        ].join('|'),
        () => jsonEncode({
          'entries': [
            for (final e in _txCache.entries)
              {
                'txid': e.key,
                'verbose': e.value.verbose,
                'height': e.value.height,
                'first_seen_at': e.value.firstSeenAt,
                if (e.value.broadcastAt != null) 'broadcast_at': e.value.broadcastAt,
                // Omitted when ok: an unresolved broadcast must survive a
                // restart, and nothing else needs the key.
                if (e.value.status != TxStatus.ok) 'status': e.value.status.name,
              },
          ],
        }),
      );
    } catch (e) {
      // Type only. A jsonEncode failure quotes the offending value, and the
      // value here is a decoded transaction: addresses and amounts.
      walletLog(LogLevel.warn, 'persist tx cache failed: ${e.runtimeType}');
    }
  }

  Future<void> _loadTxCache() async {
    try {
      final raw = cacheGetString('cachedTxBlobs');
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return;
      final entries = decoded['entries'];
      if (entries is! List<dynamic>) return;
      var loaded = 0;
      for (final entry in entries) {
        if (entry is! Map<dynamic, dynamic>) continue;
        final txid = entry['txid'] as String?;
        final verbose = entry['verbose'];
        final height = (entry['height'] as num?)?.toInt();
        final firstSeenAt = (entry['first_seen_at'] as num?)?.toInt();
        final broadcastAt = (entry['broadcast_at'] as num?)?.toInt();
        if (txid == null ||
            verbose is! Map<dynamic, dynamic> ||
            height == null ||
            firstSeenAt == null) {
          continue;
        }
        _txCache[txid] = _TxCacheEntry(
          verbose: Map<String, dynamic>.from(verbose),
          height: height,
          firstSeenAt: firstSeenAt,
          broadcastAt: broadcastAt,
          status: TxStatus.fromName(entry['status'] as String?),
        );
        loaded++;
      }
      if (loaded > 0) {
        walletLog(LogLevel.info, 'tx cache loaded: $loaded entries');
      }
    } catch (e) {
      // A FormatException from jsonDecode carries a snippet of its source, and
      // the source is the tx cache. Type only.
      walletLog(LogLevel.warn, 'load tx cache failed: ${e.runtimeType}');
    }
  }

  Future<void> _persistScripthashState() async {
    if (_scripthashState.isEmpty) return;
    try {
      // `statusAtFetch` is Electrum's own status hash for the scripthash: it
      // changes if and only if anything about that scripthash changed, which
      // makes it exactly the right revision and cheaper than any digest we
      // could compute over the entry ourselves.
      cachePutIfRevised(
        'cachedScripthashState',
        [
          _scripthashState.length,
          for (final e in _scripthashState.entries) '${e.key}:${e.value.statusAtFetch ?? ''}',
        ].join('|'),
        () => jsonEncode({
          'entries': [
            for (final e in _scripthashState.entries)
              {
                'sh': e.key,
                'confirmed': e.value.confirmed,
                'unconfirmed': e.value.unconfirmed,
                'history': e.value.history,
                'unspent': e.value.unspent,
                if (e.value.statusAtFetch != null) 'status': e.value.statusAtFetch,
              },
          ],
        }),
      );
    } catch (e) {
      walletLog(LogLevel.warn, 'persist scripthash state failed: ${e.runtimeType}');
    }
  }

  Future<void> _loadScripthashState() async {
    try {
      final raw = cacheGetString('cachedScripthashState');
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return;
      final entries = decoded['entries'];
      if (entries is! List<dynamic>) return;
      var loaded = 0;
      for (final entry in entries) {
        if (entry is! Map<dynamic, dynamic>) continue;
        final sh = entry['sh'] as String?;
        if (sh == null) continue;
        final status = entry['status'] as String?;
        _scripthashState[sh] = _ScripthashState(
          confirmed: (entry['confirmed'] as num?)?.toInt() ?? 0,
          unconfirmed: (entry['unconfirmed'] as num?)?.toInt() ?? 0,
          history: _castList(entry['history']),
          unspent: _castList(entry['unspent']),
          statusAtFetch: status,
        );
        // Seed the diff baseline so a re-subscribe that returns the same
        // status hash skips the history/listunspent refetch in [refresh].
        _statusByScripthash[sh] = status;
        loaded++;
      }
      if (loaded > 0) {
        walletLog(LogLevel.info, 'scripthash state loaded: $loaded entries');
      }
    } catch (e) {
      walletLog(LogLevel.warn, 'load scripthash state failed: ${e.runtimeType}');
    }
  }

  // ----- View-only (unattended runs behind a password guard) -----

  /// Where [prepareViewOnly] keeps the account xpub and the two next-index
  /// counters: secure storage, per coin. The xpub spends nothing, but it does
  /// reveal every address of the account, and so its whole history.
  String get _viewOnlyKey => prefKey('viewOnlyAccountXpub');

  @override
  Future<void> prepareViewOnly() async {
    if (_mnemonic == null) return;
    final xpub = _requireAccountHd().publicKey.toExtended;
    await WalletSecrets.store.write(
      _viewOnlyKey,
      jsonEncode({
        'xpub': xpub,
        'next_receive_index': _nextReceiveIndex,
        'next_change_index': _nextChangeIndex,
      }),
    );
    walletLog(LogLevel.info, 'Kept the account xpub for unattended checks.');
  }

  @override
  Future<void> forgetViewOnly() => WalletSecrets.store.delete(_viewOnlyKey);

  /// The spend wallet locked: keep watching with the account xpub, in place.
  /// The mnemonic, every private node and the password the file re-seals with
  /// leave memory; the addresses already derived stay, and new ones come from
  /// the xpub. [store] then writes nothing, and a send fails as "not loaded".
  @override
  Future<bool> enterViewOnlyMode() => runWithSyncSuspended(() async {
    if (_mnemonic == null) return false;
    // While the private node can still give it.
    final xpub = _requireAccountHd().publicKey.toExtended;
    _mnemonic = null;
    _lastPassword = null;
    _clearHdCache();
    _accountXpub = xpub;
    return true;
  });

  /// Back with the password: the file opens as usual, keys and all.
  @override
  Future<bool> leaveViewOnlyMode(String password) => runWithSyncSuspended(() async {
    await openExisting(password: password);
    return _mnemonic != null;
  });

  /// Loads the account xpub only, and derives the addresses the walk starts
  /// from. Refresh, balance and history work; with no mnemonic [store] writes
  /// nothing, and any send fails as "not loaded".
  @override
  Future<bool> openViewOnly() async {
    if (!unattended) return false;
    final stored = await WalletSecrets.store.read(_viewOnlyKey);
    if (stored == null || stored.isEmpty) return false;
    final decoded = jsonDecode(stored) as Map<String, dynamic>;
    final xpub = decoded['xpub'] as String?;
    if (xpub == null || xpub.isEmpty) return false;

    _mnemonic = null;
    _lastPassword = null;
    _clearHdCache();
    _accountXpub = xpub;
    _nextReceiveIndex = (decoded['next_receive_index'] as num?)?.toInt() ?? 0;
    _nextChangeIndex = (decoded['next_change_index'] as num?)?.toInt() ?? 0;
    _addresses.clear();
    _ensureAddressesUpTo(_externalChain, _nextReceiveIndex + _gapLimit);
    _ensureAddressesUpTo(_internalChain, _nextChangeIndex + _gapLimit);
    setIsLoaded(true);
    walletLog(LogLevel.info, 'Unattended run: checking with the account xpub only.');
    return true;
  }

  @override
  Future<void> deleteFiles() async {
    try {
      await _client.close();
    } catch (_) {}
    final file = await _walletFile();
    if (await file.exists()) await file.delete();
    await WalletSecrets.store.delete(_viewOnlyKey);
    _mnemonic = null;
    _accountXpub = null;
    _clearHdCache();
    _lastPassword = null;
    _addresses.clear();
    _scripthashState.clear();
    _subscribedScripthashes.clear();
    _statusByScripthash.clear();
    _pushDebounce?.cancel();
    _pushDebounce = null;
    _pushPending = false;
    _txCache.clear();
    // Block times are public chain data, so keeping
    // them leaks nothing, but a deleted wallet followed by a restore should
    // not inherit timestamps for heights the new wallet has not seen.
    _blockTimeByHeight.clear();
    _bestHeight = 0;
  }

  /// Cancels the debounced push refresh before the base class checkpoints.
  ///
  /// Bitcoin has no native scan thread to stop, so there is nothing to pause in
  /// the Monero sense. What it does have is a pending push-driven refresh, and
  /// letting that fire *after* `pauseSyncAndStore()` has written the file would
  /// leave the newly-fetched state unpersisted when the background isolate ends.
  @override
  Future<void> pauseSync() async {
    _pushDebounce?.cancel();
    _pushDebounce = null;
  }

  @override
  void dispose() {
    // Without this the socket, its keepalive timer and the debounce outlive the
    // object.
    _pushDebounce?.cancel();
    _pushDebounce = null;
    unawaited(_client.close().catchError((Object _) {}));
    super.dispose();
  }

  @override
  void onGlobalTorDisabled() {
    final wasTor = connectionUseTor && !torRequirementBroken;
    super.onGlobalTorDisabled();
    // The base only flips the flag; the socket's ping would keep it on the now
    // stale Tor proxy. Drop it so nothing lingers on the old route.
    if (wasTor) {
      unawaited(_client.close().catchError((Object _) {}));
      _liveConnection = null;
    }
  }

  // ----- HD derivation -----

  Bip32Slip10Secp256k1 _deriveAccountHd(String mnemonic) {
    final seedBytes = Uint8List.fromList(bip39.mnemonicToSeed(mnemonic));
    return Bip32Slip10Secp256k1.fromSeed(seedBytes).derivePath(_bip84AccountPath)
        as Bip32Slip10Secp256k1;
  }

  /// Memoised per-chain HD node. The first call derives `account / chain`,
  /// every subsequent address on the same chain reuses it; turning the
  /// per-address cost from "chain + index" down to "index only".
  Bip32Slip10Secp256k1 _chainHd(int chain) {
    final cached = chain == _internalChain ? _internalHd : _externalHd;
    if (cached != null) return cached;
    final timer = Stopwatch()..start();
    final derived = _addressAccountHd().childKey(Bip32KeyIndex(chain));
    timer.stop();
    walletLog(
      LogLevel.info,
      'chainHd[${chain == _internalChain ? 'internal' : 'external'}] '
      'derive in ${timer.elapsedMilliseconds}ms',
    );
    if (chain == _internalChain) {
      return _internalHd = derived;
    }
    return _externalHd = derived;
  }

  /// Re-derives an HD address record at [index] on [chain]. Cheap; no I/O.
  _BtcAddress _generateAddress(int chain, int index) {
    final hd = _chainHd(chain).childKey(Bip32KeyIndex(index));
    final pub = ECPublic.fromBip32(hd.publicKey);
    final p2wpkh = pub.toP2wpkhAddress();
    final addressStr = p2wpkh.toAddress(_network);
    final scriptHash = BitcoinAddressUtils.scriptHash(addressStr, network: _network);
    return _BtcAddress(
      index: index,
      isChange: chain == _internalChain,
      address: addressStr,
      scriptHash: scriptHash,
    );
  }

  /// Ensures we have generated `count` addresses on the given [chain].
  /// Idempotent and cheap.
  void _ensureAddressesUpTo(int chain, int count) {
    if (!_canDeriveAddresses) return;
    final existing = _addresses
        .where((a) => a.isChange == (chain == _internalChain))
        .map((a) => a.index)
        .toSet();
    final missing = <int>[
      for (var i = 0; i < count; i++)
        if (!existing.contains(i)) i,
    ];
    if (missing.isEmpty) return;
    final timer = Stopwatch()..start();
    for (final i in missing) {
      _addresses.add(_generateAddress(chain, i));
    }
    // Here rather than at each caller: the send, receive, primary-address and
    // scan paths all reach this, and one mark inside covers all four where four
    // marks outside would drift. It is the derived address rows that are at
    // risk, not an index; those move in the scan walk and are marked there.
    markStoreDirty();
    timer.stop();
    walletLog(
      LogLevel.info,
      'ensureAddressesUpTo[${chain == _internalChain ? 'internal' : 'external'}] '
      'in ${timer.elapsedMilliseconds}ms (${missing.length} new addrs)',
    );
  }

  // ----- Connection / refresh -----

  @override
  bool get canConnectBeforeOpen => true;

  @override
  Future<void> connectToDaemonImpl({required String address, String? proxyPort}) async {
    final (host, port) = _splitHostPort(address);
    // Electrum is raw TCP with no scheme, so TLS is derived from the host:
    // required for a routable server, skipped for an onion (confidential over
    // the circuit) or a local one. A plaintext routable server no longer
    // connects; the user points at the TLS port, an onion, or a local node.
    final useSsl = requiresSecureTransport(host);
    final socksPort = (proxyPort != null && proxyPort.isNotEmpty) ? int.tryParse(proxyPort) : null;
    final requested = (host: host, port: port, useSsl: useSsl, socksPort: socksPort);

    // Skip only when the live socket is the same endpoint; a changed one
    // (server switch, Tor toggled) must drop the old socket, not keep using it.
    if (_client.isConnected && _liveConnection == requested) {
      walletLog(LogLevel.info, 'connectToDaemonImpl skipped (same endpoint)');
      return;
    }
    if (_client.isConnected) {
      walletLog(LogLevel.info, 'connection changed; closing the old socket');
      await _client.close();
      _liveConnection = null;
    }

    // The server address is the user's own configuration, not a secret, and is
    // usually the whole point of a connection bug.
    walletLog(LogLevel.info, 'Connecting to $host:$port (ssl=$useSsl, socks=$socksPort)');
    final total = Stopwatch()..start();

    final socketTimer = Stopwatch()..start();
    await _client.connect(host: host, port: port, useSsl: useSsl, socksPort: socksPort);
    _liveConnection = requested;
    socketTimer.stop();

    // Push routes get registered before any subscribe RPC so notifications
    // that race the initial response aren't dropped.
    _client.setScripthashStatusHandler(_onScripthashStatusPush);

    // server.version (result only logged) and headers.subscribe are
    // independent, so fire concurrently to save a round-trip.
    final versionTimer = Stopwatch()..start();
    final versionFuture = () async {
      try {
        await _client.serverVersion();
      } catch (e) {
        walletLog(LogLevel.warn, 'server.version failed: ${e.runtimeType}');
      }
    }().whenComplete(versionTimer.stop);

    final headerTimer = Stopwatch()..start();
    final headerFuture = () async {
      try {
        final initialHeader = await _client.subscribeHeaders((header) {
          _cacheBlockTimeFromHeader(header);
          final h = (header['height'] as num?)?.toInt();
          if (h != null && h >= _bestHeight) {
            _bestHeight = h;
          }
        });
        _cacheBlockTimeFromHeader(initialHeader);
        final h = (initialHeader['height'] as num?)?.toInt();
        if (h != null) _bestHeight = h;
      } catch (e) {
        walletLog(LogLevel.warn, 'header subscribe failed: ${e.runtimeType}');
      }
    }().whenComplete(headerTimer.stop);

    await Future.wait([versionFuture, headerFuture]);

    total.stop();
    walletLog(
      LogLevel.info,
      'connectToDaemonImpl in ${total.elapsedMilliseconds}ms '
      '(socket ${socketTimer.elapsedMilliseconds}ms, '
      'server.version ${versionTimer.elapsedMilliseconds}ms, '
      'headers.subscribe ${headerTimer.elapsedMilliseconds}ms)',
    );
  }

  @override
  Future<void> testConnection({
    required String address,
    String? proxyPort,
    required bool useTor,
    String connectionType = '',
  }) async {
    final (host, port) = _splitHostPort(address);
    if (isLocalHostRoutedThroughTor(host, viaTor: useTor)) {
      throw Exception(localHostOverTorMessage);
    }
    // Same derivation as the live connect.
    final useSsl = requiresSecureTransport(host);
    final socksPort = (proxyPort != null && proxyPort.isNotEmpty) ? int.tryParse(proxyPort) : null;

    // Fail closed: Tor on but no proxy resolved must not fall through to a
    // clearnet probe the UI would then report as "reached over Tor".
    if (useTor && socksPort == null) {
      throw Exception('Could not resolve a Tor proxy.');
    }
    if (isUnroutedOnion(address, viaProxy: useTor || socksPort != null)) {
      throw Exception('An onion address needs Tor. Please go back and enable it.');
    }

    walletLog(LogLevel.info, 'Probing $host:$port (ssl=$useSsl, socks=$socksPort)');
    await probeElectrumServer(host: host, port: port, useSsl: useSsl, socksPort: socksPort);
  }

  /// Splits `host:port`, which is how both apps store an Electrum endpoint.
  ///
  /// Extracted because [connectToDaemonImpl] and [testConnection] had identical
  /// copies and one of them drifting would mean the setup form validating
  /// something different from what the wallet then dials.
  static (String host, int port) _splitHostPort(String address) {
    if (address.contains('/')) {
      throw FormatException(
        'An Electrum server address is host:port, with no path (got "$address")',
      );
    }
    final parts = address.split(':');
    if (parts.length != 2) {
      throw FormatException('Electrum address must be host:port (got "$address")');
    }
    final port = int.tryParse(parts[1]);
    if (port == null) {
      throw FormatException('Electrum port must be numeric (got "${parts[1]}")');
    }
    return (parts[0], port);
  }

  @override
  Future<bool> getIsConnected() async => _client.isConnected;

  @override
  Future<void> refresh() async {
    if (!_canDeriveAddresses || !_client.isConnected) return;
    if (_refreshing) return;
    _refreshing = true;
    final totalTimer = Stopwatch()..start();
    var newSubs = 0;
    var walkMs = 0;
    try {
      // Chains hold disjoint scripthashes, so walk them concurrently.
      final walks = await Future.wait([_walkChain(_externalChain), _walkChain(_internalChain)]);
      if (_nextReceiveIndex != walks[0].nextUnused || _nextChangeIndex != walks[1].nextUnused) {
        markStoreDirty();
      }
      _nextReceiveIndex = walks[0].nextUnused;
      _nextChangeIndex = walks[1].nextUnused;
      newSubs = walks[0].newSubs + walks[1].newSubs;
      final toFetch = <String>{...walks[0].toFetch, ...walks[1].toFetch};

      walkMs = totalTimer.elapsedMilliseconds;

      var fetchMs = 0;
      if (toFetch.isNotEmpty) {
        final fetchTimer = Stopwatch()..start();
        await _fetchScripthashStates(toFetch);
        fetchTimer.stop();
        fetchMs = fetchTimer.elapsedMilliseconds;
      }

      totalTimer.stop();
      walletLog(
        LogLevel.info,
        'refresh in ${totalTimer.elapsedMilliseconds}ms '
        '(walk ${walkMs}ms, fetch ${fetchMs}ms, '
        '$newSubs new subs, ${toFetch.length} fetched)',
      );
    } catch (e) {
      if (isElectrumDisconnectError(e)) {
        walletLog(LogLevel.warn, 'refresh aborted: connection lost');
        return;
      }
      rethrow;
    } finally {
      _refreshing = false;
    }
  }

  /// Walks one chain in [_gapLimit] windows, batch-subscribing unsubscribed
  /// scripthashes per window. Returns the next unused index, the stale
  /// scripthashes to refetch, and the count of new subscriptions. Status
  /// hash == null means "no history" → contributes to the gap.
  Future<({int nextUnused, Set<String> toFetch, int newSubs})> _walkChain(int chain) async {
    final toFetch = <String>{};
    var newSubs = 0;
    var lastUsed = -1;
    var batchStart = 0;
    while (_client.isConnected) {
      final batchEnd = batchStart + _gapLimit;
      _ensureAddressesUpTo(chain, batchEnd);

      final reqs = <BatchRpc>[];
      final reqShs = <String>[];
      for (var i = batchStart; i < batchEnd; i++) {
        final sh = _addressFor(chain, i).scriptHash;
        if (!_subscribedScripthashes.contains(sh)) {
          reqs.add(BatchRpc('blockchain.scripthash.subscribe', [sh]));
          reqShs.add(sh);
        }
      }
      if (reqs.isNotEmpty) {
        final results = await _client.callBatch(reqs);
        for (var i = 0; i < results.length; i++) {
          final sh = reqShs[i];
          _subscribedScripthashes.add(sh);
          _statusByScripthash[sh] = results[i] is String ? results[i] as String : null;
          newSubs++;
        }
      }

      for (var i = batchStart; i < batchEnd; i++) {
        final sh = _addressFor(chain, i).scriptHash;
        final status = _statusByScripthash[sh];
        if (status != null) {
          if (i > lastUsed) lastUsed = i;
          final cached = _scripthashState[sh];
          if (cached == null || cached.statusAtFetch != status) {
            toFetch.add(sh);
          }
        } else {
          _scripthashState.remove(sh);
        }
      }

      if (batchEnd - 1 - lastUsed >= _gapLimit) break;
      batchStart = batchEnd;
    }
    return (nextUnused: lastUsed + 1, toFetch: toFetch, newSubs: newSubs);
  }

  /// Pulls history + unspent for every stale scripthash in one batched
  /// request frame. Two RPCs per scripthash interleaved as
  /// `[h(sh0), u(sh0), h(sh1), u(sh1), …]` so we can match results back by
  /// index. Balance is summed from the unspent list, saving a third
  /// per-address round-trip vs. `blockchain.scripthash.get_balance`.
  Future<void> _fetchScripthashStates(Iterable<String> scriptHashes) async {
    final list = scriptHashes.toList(growable: false);
    if (list.isEmpty) return;

    // Snapshot statuses *before* the call so concurrent push notifications
    // that update _statusByScripthash mid-fetch don't poison statusAtFetch.
    final statusAtFetch = {for (final sh in list) sh: _statusByScripthash[sh]};

    final reqs = <BatchRpc>[
      for (final sh in list) ...[
        BatchRpc('blockchain.scripthash.get_history', [sh]),
        BatchRpc('blockchain.scripthash.listunspent', [sh]),
      ],
    ];

    final List<BatchRpcResult> results;
    try {
      results = await _client.callBatchTolerant(reqs);
    } catch (e) {
      if (isElectrumDisconnectError(e)) rethrow;
      walletLog(LogLevel.warn, 'fetch scripthash batch failed: ${e.runtimeType}');
      return;
    }

    for (var i = 0; i < list.length; i++) {
      final sh = list[i];
      final hResult = results[i * 2];
      final uResult = results[i * 2 + 1];
      if (hResult.error != null || uResult.error != null) {
        final err = hResult.error ?? uResult.error!;
        if (isElectrumDisconnectError(err)) throw err;
        // A scripthash is an address by another encoding, and a server error
        // quotes the params it was sent. Fingerprint the one, type the other.
        walletLog(LogLevel.warn, 'fetch scripthash ${Redact.id(sh)} failed: ${err.runtimeType}');
        continue;
      }

      final history = _castList(hResult.result);
      final unspent = _castList(uResult.result);

      var confirmed = 0;
      var unconfirmed = 0;
      for (final u in unspent) {
        final value = (u['value'] as num?)?.toInt() ?? 0;
        final h = (u['height'] as num?)?.toInt() ?? 0;
        if (h > 0) {
          confirmed += value;
        } else {
          unconfirmed += value;
        }
      }

      _scripthashState[sh] = _ScripthashState(
        confirmed: confirmed,
        unconfirmed: unconfirmed,
        history: history,
        unspent: unspent,
        statusAtFetch: statusAtFetch[sh],
      );
    }
  }

  static List<Map<String, dynamic>> _castList(dynamic raw) {
    if (raw is! List<dynamic>) return const [];
    return raw.whereType<Map<dynamic, dynamic>>().map((m) => m.cast<String, dynamic>()).toList();
  }

  /// Handler for `blockchain.scripthash.subscribe` push notifications. Just
  /// records the new status and schedules a debounced refresh. The walk in
  /// [refresh] uses the cached status to decide what to refetch.
  void _onScripthashStatusPush(String sh, String? status) {
    final prev = _statusByScripthash[sh];
    if (prev == status) return;
    _statusByScripthash[sh] = status;
    if (status == null) {
      _scripthashState.remove(sh);
    }
    _pushPending = true;
    if (_pushHandlerActive) return; // current run will loop and pick it up
    _pushDebounce?.cancel();
    _pushDebounce = Timer(const Duration(milliseconds: 250), () {
      _pushDebounce = null;
      unawaited(_runPushRefresh());
    });
  }

  Future<void> _runPushRefresh() async {
    if (_pushHandlerActive) return;
    _pushHandlerActive = true;
    try {
      // Loop so notifications that arrive during a refresh still get picked
      // up. _pushPending is set by the push handler on every state change.
      while (_pushPending && _client.isConnected) {
        _pushPending = false;
        try {
          await refresh();
          await loadAllStats();
        } catch (e) {
          if (isElectrumDisconnectError(e)) {
            walletLog(LogLevel.warn, 'push refresh aborted: connection lost');
            return;
          }
          walletLog(LogLevel.warn, 'push refresh failed: ${e.runtimeType}');
        }
      }
    } finally {
      _pushHandlerActive = false;
    }
  }

  _BtcAddress _addressFor(int chain, int index) {
    return _addresses.firstWhere(
      (a) => a.index == index && a.isChange == (chain == _internalChain),
    );
  }

  // ----- Stats -----

  int _sumBalanceSats() {
    var sats = 0;
    for (final s in _scripthashState.values) {
      sats += s.confirmed + s.unconfirmed;
    }
    return sats;
  }

  @override
  bool get canSpendPendingBalance => true;

  @override
  Future<void> loadIsSynced() async {
    setIsSynced(_client.isConnected && _bestHeight > 0);
  }

  @override
  Future<void> loadSyncedHeight() async {
    setSyncedHeight(_bestHeight > 0 ? _bestHeight : null);
  }

  @override
  Future<void> loadTotalBalance() async {
    if (!_client.isConnected) return;
    setTotalBalanceBaseUnits(BigInt.from(_sumBalanceSats()));
  }

  @override
  Future<void> loadUnlockedBalance() async {
    if (!_client.isConnected) return;
    setUnlockedBalanceBaseUnits(BigInt.from(_sumBalanceSats()));
  }

  @override
  Future<int> getCurrentHeight() async => _bestHeight;

  @override
  Future<int> getRestoreHeight() async =>
      await SharedPreferencesService.get<int>(prefKey('walletRestoreHeight')) ?? 0;

  // ----- Tx history -----

  @override
  List<TxDetails> readTxHistory() {
    final ourAddresses = _addresses.map((a) => a.address).toSet();
    final ourChangeAddresses = _addresses.where((a) => a.isChange).map((a) => a.address).toSet();
    final entries = <TxDetails>[];

    for (final entry in _txCache.values) {
      final tx = entry.verbose;
      final hash = tx['hash'] as String? ?? tx['txid'] as String? ?? '';
      if (hash.isEmpty) continue;

      final vouts = (tx['vout'] as List<dynamic>?) ?? const [];
      final vins = (tx['vin'] as List<dynamic>?) ?? const [];

      var inputsFromUs = 0;
      var inputsFromUsValueSats = 0;
      var inputsTotalSats = 0;
      for (final vin in vins) {
        if (vin is! Map<dynamic, dynamic>) continue;
        final prev = vin['prevout'];
        if (prev is Map<dynamic, dynamic>) {
          final v = (prev['value'] as num?)?.toDouble();
          if (v != null) {
            inputsTotalSats += _btcToSats(v);
          }
          final prevAddr = _addressFromScriptPubKey(prev);
          if (prevAddr != null && ourAddresses.contains(prevAddr)) {
            inputsFromUs++;
            if (v != null) inputsFromUsValueSats += _btcToSats(v);
          }
        }
      }
      final isOutgoing = inputsFromUs > 0;

      var outputsToUsSats = 0;
      var outputsToOthersSats = 0;
      var outputsTotalSats = 0;
      final recipients = <TxRecipient>[];
      for (final vout in vouts) {
        if (vout is! Map<dynamic, dynamic>) continue;
        final scriptPubKey = vout['scriptPubKey'];
        final addr = scriptPubKey is Map<dynamic, dynamic>
            ? _addressFromScriptPubKey(scriptPubKey)
            : null;
        final valueSats = _btcToSats((vout['value'] as num?)?.toDouble() ?? 0);
        outputsTotalSats += valueSats;
        if (addr != null && ourAddresses.contains(addr)) {
          outputsToUsSats += valueSats;
          if (!isOutgoing) {
            recipients.add(TxRecipient(addr, BigInt.from(valueSats)));
          } else {
            recipients.add(
              TxRecipient(
                addr,
                BigInt.from(valueSats),
                isChange: ourChangeAddresses.contains(addr),
              ),
            );
          }
        } else {
          outputsToOthersSats += valueSats;
          if (isOutgoing && addr != null) {
            recipients.add(TxRecipient(addr, BigInt.from(valueSats)));
          }
        }
      }

      final amountSats = isOutgoing ? outputsToOthersSats : outputsToUsSats;
      var feeSats = 0;
      if (isOutgoing && inputsFromUs == vins.length) {
        final outSum = outputsToUsSats + outputsToOthersSats;
        if (inputsFromUsValueSats > outSum) {
          feeSats = inputsFromUsValueSats - outSum;
        }
      } else if (!isOutgoing && inputsTotalSats > outputsTotalSats) {
        final allInputsKnown =
            vins.isNotEmpty &&
            vins.every(
              (vin) =>
                  vin is Map<dynamic, dynamic> &&
                  (vin.isEmpty || vin['prevout'] is Map<dynamic, dynamic>),
            );
        if (allInputsKnown) {
          feeSats = inputsTotalSats - outputsTotalSats;
        }
      }

      final blockHeight = _txBlockHeight(tx, entry.height);
      final chainTip = _chainTipForConfirmations;
      final confirmations = blockHeight > 0 && chainTip >= blockHeight
          ? chainTip - blockHeight + 1
          : 0;
      final timestamp = _displayTxTimestamp(tx, entry);

      entries.add(
        TxDetails(
          index: null,
          direction: isOutgoing ? txDirectionOutgoing : txDirectionIncoming,
          hash: hash,
          amountBaseUnits: BigInt.from(amountSats),
          feeBaseUnits: BigInt.from(feeSats),
          recipients: recipients,
          accountIndex: 0,
          subaddrIndexList: const [],
          timestamp: timestamp,
          height: blockHeight,
          confirmations: confirmations,
          key: '',
          broadcastAt: entry.broadcastAt,
          // Confirmations settle it: once the chain has the transaction, how it
          // got there stops mattering.
          status: confirmations > 0 ? TxStatus.ok : entry.status,
        ),
      );
    }

    entries.sort((a, b) => b.timestamp.compareTo(a.timestamp));
    return entries;
  }

  @override
  Future<void> loadTxHistory({bool persistCount = true}) async {
    if (!_client.isConnected) return;

    final total = Stopwatch()..start();
    final priorCacheSize = _txCache.length;
    var fetchedCount = 0;
    var verboseMs = 0;
    var rawMs = 0;
    var hydrateMs = 0;
    var headersMs = 0;

    final priorBroadcastAt = {
      for (final tx in txHistory)
        if (tx.broadcastAt != null && tx.broadcastAt! > 0) tx.hash: tx.broadcastAt!,
    };

    // Step 1: discover + cache fast-path.
    final discoverTimer = Stopwatch()..start();
    final newHashes = <String, int>{}; // txHash -> height
    for (final state in _scripthashState.values) {
      for (final entry in state.history) {
        final txHash = entry['tx_hash'] as String?;
        if (txHash == null) continue;
        final height = (entry['height'] as num?)?.toInt() ?? 0;
        newHashes[txHash] = height;
      }
    }

    final toFetch = <String>[];
    for (final entry in newHashes.entries) {
      final txid = entry.key;
      final height = entry.value;
      final cached = _txCache[txid];
      if (cached == null) {
        toFetch.add(txid);
        continue;
      }
      // A cached entry without outputs is a placeholder (e.g. a just-broadcast
      // tx) and must be replaced with the real fetched tx data.
      final incomplete = (cached.verbose['vout'] as List<dynamic>?)?.isNotEmpty != true;
      // Monotonic height: don't downgrade a known confirmation back to mempool
      // (0) on a transient/stale history read.
      final effectiveHeight = height > 0 ? height : cached.height;
      if (cached.height != effectiveHeight || incomplete) {
        _txCache[txid] = _TxCacheEntry(
          verbose: cached.verbose,
          height: effectiveHeight,
          firstSeenAt: cached.firstSeenAt,
          broadcastAt: _resolveBroadcastAt(
            txHash: txid,
            historyHeight: effectiveHeight,
            cached: cached,
            priorBroadcastAt: priorBroadcastAt,
          ),
          // Carried, not reset. This branch runs on a height change or a
          // placeholder; neither is evidence that an unconfirmed broadcast we
          // never saw accepted has since been accepted. The site below, which
          // replaces the entry with verbose data the server actually returned,
          // *is* that evidence and lets it default back to ok.
          status: cached.status,
        );
        if (effectiveHeight <= 0 || incomplete) toFetch.add(txid);
      }
    }
    discoverTimer.stop();

    // Step 2: verbose + raw + hydrate.
    if (toFetch.isNotEmpty) {
      try {
        final verboseByTxid = <String, Map<String, dynamic>>{};
        final rawHexByTxid = <String, String>{};

        final verboseTimer = Stopwatch()..start();
        final needRaw = _serverSupportsVerboseTx
            ? await _batchVerboseGets(toFetch, verboseByTxid, rawHexByTxid)
            : List<String>.from(toFetch);
        verboseTimer.stop();
        verboseMs = verboseTimer.elapsedMilliseconds;

        if (needRaw.isNotEmpty) {
          final rawTimer = Stopwatch()..start();
          await _batchRawGets(needRaw, rawHexByTxid);
          rawTimer.stop();
          rawMs = rawTimer.elapsedMilliseconds;
        }

        // Pre-fetch every missing parent in one frame so the per-tx hydrate
        // step finds them locally instead of paying a round-trip each.
        await _prefetchAllParents(rawHexByTxid);

        // Snapshot key set: _ensureParentRaws may still grow the map.
        final rawsToHydrate = [
          for (final txid in rawHexByTxid.keys)
            if (!verboseByTxid.containsKey(txid)) txid,
        ];
        final hydrateTimer = Stopwatch()..start();
        for (final txid in rawsToHydrate) {
          try {
            final h = newHashes[txid] ?? 0;
            verboseByTxid[txid] = await _verboseMapFromRaw(
              rawHexByTxid[txid]!,
              txid,
              rawHexByTxid,
              blockHeight: h > 0 ? h : (_txCache[txid]?.height ?? 0),
            );
          } catch (e) {
            if (isElectrumDisconnectError(e)) rethrow;
            walletLog(
              LogLevel.warn,
              'verbose-from-raw ${Redact.id(txid)} failed: ${e.runtimeType}',
            );
          }
        }
        hydrateTimer.stop();
        hydrateMs = hydrateTimer.elapsedMilliseconds;

        fetchedCount = toFetch.length;
        final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        for (final txid in toFetch) {
          final verbose = verboseByTxid[txid];
          if (verbose == null) continue;
          final cached = _txCache[txid];
          final rawHeight = newHashes[txid] ?? 0;
          final height = rawHeight > 0 ? rawHeight : (cached?.height ?? 0);
          _txCache[txid] = _TxCacheEntry(
            verbose: verbose,
            height: height,
            firstSeenAt: cached?.firstSeenAt ?? now,
            broadcastAt: _resolveBroadcastAt(
              txHash: txid,
              historyHeight: height,
              cached: cached,
              priorBroadcastAt: priorBroadcastAt,
              now: now,
            ),
          );
        }
      } catch (e) {
        if (isElectrumDisconnectError(e)) {
          walletLog(LogLevel.warn, 'loadTxHistory aborted: connection lost');
        } else {
          walletLog(LogLevel.warn, 'loadTxHistory batch fetch failed: ${e.runtimeType}');
        }
      }
    }

    // Step 3: block headers for verbose-less timestamps.
    final headersTimer = Stopwatch()..start();
    try {
      final heightsNeedingTime = <int>{};
      for (final entry in _txCache.values) {
        final tx = entry.verbose;
        final fromVerbose = (tx['blocktime'] as num?)?.toInt() ?? (tx['time'] as num?)?.toInt();
        if (fromVerbose != null && fromVerbose > 0) continue;
        final h = _txBlockHeight(tx, entry.height);
        if (h > 0) heightsNeedingTime.add(h);
      }
      await _ensureBlockTimestamps(heightsNeedingTime);
    } catch (e) {
      if (isElectrumDisconnectError(e)) {
        walletLog(LogLevel.warn, 'loadTxHistory block times aborted: connection lost');
      } else {
        walletLog(LogLevel.warn, 'loadTxHistory block times failed: ${e.runtimeType}');
      }
    }
    headersTimer.stop();
    headersMs = headersTimer.elapsedMilliseconds;

    // Step 4; base class render (txHistory build + persist).
    final renderTimer = Stopwatch()..start();
    await super.loadTxHistory(persistCount: persistCount);
    renderTimer.stop();

    total.stop();
    walletLog(
      LogLevel.info,
      'loadTxHistory in ${total.elapsedMilliseconds}ms '
      '(discover ${discoverTimer.elapsedMilliseconds}ms, '
      'verbose ${verboseMs}ms, raw ${rawMs}ms, hydrate ${hydrateMs}ms, '
      'headers ${headersMs}ms, render ${renderTimer.elapsedMilliseconds}ms, '
      '$fetchedCount fetched, ${_txCache.length - priorCacheSize} new in cache)',
    );
  }

  /// Batched verbose=true fetch. Map results populate [verboseInto]; bare
  /// hex-string results populate [rawInto]; per-entry errors that look
  /// like "verbose unsupported" are accumulated and returned for the
  /// caller to retry with `verbose=false`.
  Future<List<String>> _batchVerboseGets(
    List<String> txids,
    Map<String, Map<String, dynamic>> verboseInto,
    Map<String, String> rawInto,
  ) async {
    final reqs = [
      for (final t in txids) BatchRpc('blockchain.transaction.get', [t, true]),
    ];
    final results = await _client.callBatchTolerant(reqs);
    final needRaw = <String>[];
    for (var i = 0; i < txids.length; i++) {
      final txid = txids[i];
      final r = results[i];
      if (r.error != null) {
        if (isElectrumDisconnectError(r.error!)) throw r.error!;
        if (_isVerboseUnsupportedError(r.error!)) {
          needRaw.add(txid);
        } else {
          walletLog(
            LogLevel.warn,
            'getTransaction ${Redact.id(txid)} failed: ${r.error.runtimeType}',
          );
        }
        continue;
      }
      final result = r.result;
      if (result is Map<dynamic, dynamic>) {
        verboseInto[txid] = Map<String, dynamic>.from(result);
      } else if (result is String) {
        _storeRawIfTxidMatches(txid, result, rawInto);
      }
    }
    // Demote to raw-only mode if no verbose result came back and at least
    // one entry failed with a verbose-unsupported error. From now on
    // [loadTxHistory] skips the verbose round-trip for this wallet.
    if (_serverSupportsVerboseTx && verboseInto.isEmpty && needRaw.length == txids.length) {
      _serverSupportsVerboseTx = false;
      walletLog(
        LogLevel.info,
        'server rejects verbose transactions; switching to raw-only fetch path',
      );
    }
    return needRaw;
  }

  /// Batched verbose=false fetch, used as a fallback when the server
  /// rejects verbose. Successful hex strings land in [rawInto].
  Future<void> _batchRawGets(List<String> txids, Map<String, String> rawInto) async {
    final reqs = [
      for (final t in txids) BatchRpc('blockchain.transaction.get', [t, false]),
    ];
    final results = await _client.callBatchTolerant(reqs);
    for (var i = 0; i < txids.length; i++) {
      final txid = txids[i];
      final r = results[i];
      if (r.error != null) {
        if (isElectrumDisconnectError(r.error!)) throw r.error!;
        walletLog(
          LogLevel.warn,
          'getTransaction raw ${Redact.id(txid)} failed: ${r.error.runtimeType}',
        );
        continue;
      }
      if (r.result is String) _storeRawIfTxidMatches(txid, r.result as String, rawInto);
    }
  }

  /// Stores [raw] under [txid] only when it actually hashes to it. A server
  /// returning some other transaction's bytes (or garbage) would otherwise feed
  /// wrong prevouts and amounts into the history display; drop and log instead.
  void _storeRawIfTxidMatches(String txid, String raw, Map<String, String> rawInto) {
    String computed;
    try {
      computed = computeTxid(raw);
    } catch (e) {
      walletLog(LogLevel.warn, 'raw for ${Redact.id(txid)} did not parse: ${e.runtimeType}');
      return;
    }
    if (computed != txid) {
      walletLog(LogLevel.warn, 'raw for ${Redact.id(txid)} hashes to a different txid; dropped');
      return;
    }
    rawInto[txid] = raw;
  }

  static bool _isVerboseUnsupportedError(Object error) {
    final msg = error.toString().toLowerCase();
    return msg.contains('verbose') || msg.contains('not supported') || msg.contains('unsupported');
  }

  // ----- Send / receive -----

  @override
  String getPrimaryAddress() {
    _ensureAddressesUpTo(_externalChain, 1);
    return _addressFor(_externalChain, 0).address;
  }

  @override
  String? getReceiveAddress() {
    _ensureAddressesUpTo(_externalChain, _nextReceiveIndex + 1);
    return _addressFor(_externalChain, _nextReceiveIndex).address;
  }

  @override
  RotatingAddressKind get rotatingAddressKind => RotatingAddressKind.address;

  /// Every address on the external (receive) chain that has received a
  /// transaction, by its index there. Change addresses are left out, even one
  /// paid directly: [getReceiveAddress] never hands one out. So are this
  /// wallet's own sends to itself, which are outgoing.
  @override
  Future<List<UsedReceiveAddress>> loadUsedReceiveAddresses() async {
    final receiveIndex = {
      for (final a in _addresses)
        if (!a.isChange) a.address: a.index,
    };
    return summarizeReceipts([
      for (final tx in txHistory)
        if (tx.direction == txDirectionIncoming)
          for (final r in tx.recipients)
            if (receiveIndex[r.address] case final index? when !r.isChange)
              (
                address: r.address,
                index: index,
                amountBaseUnits: r.amountBaseUnits,
                txHash: tx.hash,
                timestamp: tx.timestamp,
              ),
    ]);
  }

  @override
  bool isAddressValid(String address) => _tryDecodeAddress(address) != null;

  /// Every address form this wallet will pay to, or null.
  ///
  /// [isAddressValid] and the send path used to carry separate copies of this
  /// four-way cascade, which meant the validator and the encoder could disagree
  /// about what is payable.
  BitcoinBaseAddress? _tryDecodeAddress(String address) {
    try {
      return P2wpkhAddress.fromAddress(address: address, network: _network);
    } catch (_) {}
    try {
      return P2pkhAddress.fromAddress(address: address, network: _network);
    } catch (_) {}
    try {
      return P2shAddress.fromAddress(address: address, network: _network);
    } catch (_) {}
    try {
      return P2trAddress.fromAddress(address: address, network: _network);
    } catch (_) {}
    return null;
  }

  @override
  Future<PendingTransaction> createTx(
    String destinationAddress,
    BigInt amountBaseUnits,
    bool isSweepAll, {
    int priority = 0,
  }) async {
    await waitForSpendKeys();
    _requireAccountHd();

    final feeRateSatVb = await _resolveFeeRateSatVb(priority);
    final allUtxos = _collectSpendableUtxos();
    if (allUtxos.isEmpty) {
      throw Exception('No spendable outputs available.');
    }

    final amountSats = _satsFromBaseUnits(amountBaseUnits);
    final destAddress =
        _tryDecodeAddress(destinationAddress) ??
        // Deliberately does not quote the address: this message reaches a log
        // and a snackbar, and a destination address is pseudonymous-only.
        (throw const FormatException('Invalid Bitcoin address'));

    final List<_SpendableUtxo> selection;
    final bool useChange;
    if (isSweepAll) {
      selection = _selectAllUtxos(allUtxos);
      useChange = false;
    } else {
      final r = _selectCoins(allUtxos, amountSats, feeRateSatVb);
      selection = r.inputs;
      useChange = r.useChange;
    }

    // Every value below is signed. Check each against the coin's own parent
    // transaction first: see [_checkSelectedCoins] for why the server's word is
    // not enough.
    await _checkSelectedCoins(selection);

    final changeAddress = _nextChangeAddress();
    final outputs = <BitcoinOutput>[];
    int sendAmountSats;
    int feeSats;
    bool hasChange;

    final inputSum = selection.fold<int>(0, (s, u) => s + u.value);

    if (isSweepAll) {
      final estSizeNoChange = _estimateVsize(selection.length, 1);
      feeSats = (estSizeNoChange * feeRateSatVb).ceil();
      sendAmountSats = inputSum - feeSats;
      if (sendAmountSats <= 0) throw Exception('Insufficient funds for fee.');
      outputs.add(BitcoinOutput(address: destAddress, value: BigInt.from(sendAmountSats)));
      hasChange = false;
    } else {
      sendAmountSats = amountSats;
      outputs.add(BitcoinOutput(address: destAddress, value: BigInt.from(sendAmountSats)));

      // Pre-compute change against a 2-output tx. Branch-and-bound returns a
      // changeless set (useChange == false); for the fallback, drop change if
      // it'd be dust.
      final estSizeWithChange = _estimateVsize(selection.length, 2);
      final changeSats = inputSum - sendAmountSats - (estSizeWithChange * feeRateSatVb).ceil();
      hasChange = useChange && changeSats > _dustThresholdSats;

      if (hasChange) {
        feeSats = inputSum - sendAmountSats - changeSats;
        outputs.add(
          BitcoinOutput(
            address: P2wpkhAddress.fromAddress(address: changeAddress, network: _network),
            value: BigInt.from(changeSats),
          ),
        );
      } else {
        // No change: the remainder becomes fee. Guard it covers a 1-output tx.
        feeSats = inputSum - sendAmountSats;
        if (feeSats < 0 || feeSats < (_estimateVsize(selection.length, 1) * feeRateSatVb).ceil()) {
          throw Exception('Insufficient funds for fee.');
        }
      }
    }

    final builderUtxos = selection.map((u) => u.toUtxoWithAddress(_network)).toList();
    // RBF uses nSequence 0x00000001 (1-block relative locktime). That is
    // non-BIP68-final when spending unconfirmed parent outputs.
    final spendsUnconfirmed = selection.any((u) => !u.isConfirmed);
    final txb = BitcoinTransactionBuilder(
      utxos: builderUtxos,
      outputs: outputs,
      fee: BigInt.from(feeSats),
      network: _network,
      outputOrdering: BitcoinOrdering.none,
      enableRBF: !spendsUnconfirmed,
    );

    final transaction = txb.buildTransaction((txDigest, utxo, publicKey, sigHash) {
      final spend = selection.firstWhere(
        (u) => u.publicKeyHex == publicKey,
        orElse: () => throw StateError('No private key for input ${Redact.id(utxo.utxo.txHash)}'),
      );
      return spend.privateKey.signInput(txDigest, sigHash: sigHash);
    });

    return BitcoinPendingTx(
      amountBaseUnits: BigInt.from(sendAmountSats),
      feeBaseUnits: BigInt.from(feeSats),
      rawHex: transaction.toHex(),
      spentOutpoints: selection
          .map((u) => (txHash: u.txHash, vout: u.vout))
          .toList(growable: false),
    );
  }

  /// Satoshis as an `int`.
  ///
  /// The internal arithmetic (coin selection, vsize estimates, change) is
  /// `int` throughout and can stay that way: 21M BTC is 2.1e15 sat, comfortably
  /// inside 2^63. What cannot stay is an unchecked
  /// `BigInt.toInt()`, which **wraps silently** on the Dart VM; a wrapped
  /// amount would be signed and broadcast as a different number than the caller
  /// asked to send.
  static int _satsFromBaseUnits(BigInt baseUnits) {
    if (baseUnits < BigInt.zero) {
      throw ArgumentError('Amount must not be negative.');
    }
    if (baseUnits > _maxSats) {
      throw ArgumentError('Amount exceeds the total Bitcoin supply.');
    }
    return baseUnits.toInt();
  }

  @override
  Future<void> commitTx(PendingTransaction tx, String destinationAddress) async {
    if (tx is! BitcoinPendingTx) {
      throw ArgumentError('BitcoinChainWallet.commitTx requires a BitcoinPendingTx');
    }
    // Our own id for these exact bytes, derived before anything is sent. The
    // cache is keyed on this rather than on the server's answer: we know what we
    // signed, and a server does not get to rename it.
    final txid = computeTxid(tx.rawHex);

    var outcome = BroadcastOutcome.accepted;
    try {
      final reported = await _client.broadcastTransaction(tx.rawHex);
      if (reported != txid) {
        // Txid-shaped but not ours. Either the server is confused about which
        // transaction it accepted, or it relayed something else, and in both
        // cases we do not know that *our* transaction is in the network.
        walletLog(
          LogLevel.warn,
          'broadcast returned a different txid than the transaction we signed '
          '(ours ${Redact.id(txid)}, theirs ${Redact.id(reported)})',
        );
        outcome = BroadcastOutcome.unknown;
      }
    } on BroadcastFailure catch (failure) {
      outcome = failure.outcome;
      walletLog(LogLevel.warn, 'broadcast ${Redact.id(txid)}: ${outcome.name} — ${failure.detail}');
      // Rejected means the inputs are still ours and nothing moved. Record
      // nothing, and let the caller tell the user it did not go out.
      if (outcome == BroadcastOutcome.rejected) rethrow;
    }

    if (outcome == BroadcastOutcome.accepted) {
      walletLog(LogLevel.info, 'broadcast ok: ${Redact.id(txid)}');
    }

    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final cached = _txCache[txid];
    _txCache[txid] = _TxCacheEntry(
      verbose: cached?.verbose ?? {'hash': txid, 'txid': txid},
      height: cached?.height ?? 0,
      firstSeenAt: cached?.firstSeenAt ?? now,
      broadcastAt: now,
      // An unresolved broadcast is recorded; that is the point. Leaving no
      // record was the worse half of this bug: the transaction was invisible to
      // the user while being perfectly able to confirm.
      status: outcome.isInNetwork ? TxStatus.ok : TxStatus.unknown,
    );

    // Optimistically remove spent UTXOs from the cache so the next
    // refresh doesn't double-spend before the server has indexed the new tx.
    for (final state in _scripthashState.values) {
      state.unspent.removeWhere(
        (u) => tx.spentOutpoints.any(
          (o) =>
              o.txHash == (u['tx_hash'] as String? ?? '') &&
              o.vout == ((u['tx_pos'] as num?)?.toInt() ?? -1),
        ),
      );
    }

    try {
      await refresh();
      await loadTxHistory();
    } catch (e) {
      // The transaction is already recorded and classified; a post-broadcast sync
      // failure (a disconnect, a timeout, anything) must not turn an accepted
      // broadcast into a thrown failure that reads as "not sent" and invites a
      // double-send. Swallow it and let the next sync settle the record.
      walletLog(LogLevel.warn, 'post-broadcast sync failed: ${e.runtimeType}');
    }

    // Reported last, deliberately, so the record and the UTXO invalidation above
    // both happen first. The transaction may well be in the network; the inputs
    // must not look spendable again, and the history must show it, but the
    // caller has to be told we never saw it accepted. Silence here is what let
    // "sent" stand for "we have no idea".
    if (!outcome.isInNetwork) {
      throw const BroadcastFailure(
        BroadcastOutcome.unknown,
        detail: 'the transaction was recorded but its broadcast was never confirmed',
      );
    }
  }

  /// Throws [TxBuildFailure] unless every coin in [selection] is what the
  /// server's `listunspent` said: that value, paid to that address's P2WPKH
  /// script, as read from the parent transaction the coin's outpoint names.
  ///
  /// The value a coin is signed with is the one the server reported, and a
  /// SegWit v0 signature (BIP143) commits to its own input's value and no other.
  /// So a server could under-report one coin, reject that broadcast, and
  /// under-report a different coin when the user sends again. With the same
  /// claimed total the two attempts are the same transaction apart from the
  /// signatures, and the honest signature from each joins into one valid
  /// transaction whose real fee is the hidden difference; both confirm screens
  /// showed the small one. Checking against the parent stops that at the first
  /// lie. The parent is fetched by the txid the input commits to and used only
  /// if its bytes hash to it.
  ///
  /// The balance stays the server's figure; only the values that get signed
  /// are checked. A server that withholds a parent blocks the sends that need
  /// that coin, which it could already do by not listing the coin at all.
  Future<void> _checkSelectedCoins(List<_SpendableUtxo> selection) async {
    final missing = <String>{
      for (final u in selection)
        if (!_checkedPrevouts.containsKey(_outpointKey(u.txHash, u.vout))) u.txHash,
    };
    if (missing.isNotEmpty) {
      final raws = <String, String>{};
      try {
        await _fetchParentRawsByTxid(missing, raws);
      } catch (e) {
        if (isElectrumDisconnectError(e)) {
          throw const TxBuildFailure(
            TxBuildProblem.notConnected,
            detail: 'connection lost while checking inputs against their transactions',
          );
        }
        walletLog(LogLevel.warn, 'input check fetch failed: ${e.runtimeType}');
        throw TxBuildFailure(
          TxBuildProblem.coinsNotVerified,
          detail: 'could not fetch the inputs\' transactions (${e.runtimeType})',
        );
      }
      for (final MapEntry(key: txid, value: raw) in raws.entries) {
        final ParsedBtcTx parent;
        try {
          parent = parseBtcTx(raw);
        } catch (_) {
          continue; // Hashed to its txid, so not expected; reported below as missing.
        }
        for (final u in selection) {
          if (u.txHash == txid && u.vout >= 0 && u.vout < parent.outputs.length) {
            _checkedPrevouts[_outpointKey(txid, u.vout)] = parent.outputs[u.vout];
          }
        }
      }
    }

    for (final u in selection) {
      final prevout = _checkedPrevouts[_outpointKey(u.txHash, u.vout)];
      // The outpoint, like the rest of this wallet's logging, by fingerprint.
      final where = '${Redact.id(u.txHash)}:${u.vout}';
      if (prevout == null) {
        walletLog(LogLevel.warn, 'input $where has no verifiable parent; not signing');
        throw const TxBuildFailure(
          TxBuildProblem.coinsNotVerified,
          detail: 'an input\'s transaction was unavailable, or has no such output',
        );
      }
      final script = P2wpkhAddress.fromAddress(
        address: u.address,
        network: _network,
      ).toScriptPubKey().toHex();
      if (prevout.valueSats != u.value || prevout.scriptHex != script.toLowerCase()) {
        walletLog(LogLevel.warn, 'server misreported input $where; not signing');
        throw const TxBuildFailure(
          TxBuildProblem.coinsNotVerified,
          detail: 'the server misreported an input\'s value or script',
        );
      }
    }
  }

  static String _outpointKey(String txHash, int vout) => '$txHash:$vout';

  // ----- Coin selection -----

  List<_SpendableUtxo> _collectSpendableUtxos() {
    final out = <_SpendableUtxo>[];
    for (final addr in _addresses) {
      final state = _scripthashState[addr.scriptHash];
      if (state == null) continue;
      final hd = _requireAccountHd()
          .childKey(Bip32KeyIndex(addr.isChange ? _internalChain : _externalChain))
          .childKey(Bip32KeyIndex(addr.index));
      final priv = ECPrivate(hd.privateKey);
      final pub = ECPublic.fromBip32(hd.publicKey);
      for (final u in state.unspent) {
        final value = (u['value'] as num?)?.toInt() ?? 0;
        if (value <= 0) continue;
        out.add(
          _SpendableUtxo(
            txHash: u['tx_hash'] as String? ?? '',
            vout: (u['tx_pos'] as num?)?.toInt() ?? 0,
            value: value,
            height: (u['height'] as num?)?.toInt() ?? 0,
            address: addr.address,
            publicKeyHex: pub.toHex(),
            privateKey: priv,
          ),
        );
      }
    }
    return out;
  }

  /// Selects inputs for [amountSats]. Tries branch-and-bound for a changeless
  /// spend first; falls back to largest-first (which yields a change output).
  ({List<_SpendableUtxo> inputs, bool useChange}) _selectCoins(
    List<_SpendableUtxo> utxos,
    int amountSats,
    double feeRateSatVb,
  ) {
    final exact = _selectBranchAndBound(utxos, amountSats, feeRateSatVb);
    if (exact != null && exact.isNotEmpty) return (inputs: exact, useChange: false);
    return (inputs: _selectLargestFirst(utxos, amountSats, feeRateSatVb), useChange: true);
  }

  /// Branch-and-bound: a changeless input set, or null if none fits the window.
  List<_SpendableUtxo>? _selectBranchAndBound(
    List<_SpendableUtxo> utxos,
    int amountSats,
    double feeRateSatVb,
  ) {
    final inputFee = (feeRateSatVb * _inputVsize).round();
    // Effective value nets out each input's own spending fee. Drop UTXOs that
    // cost more to spend than they're worth.
    final keep = <_SpendableUtxo>[];
    final eff = <int>[];
    for (final u in utxos) {
      final ev = u.value - inputFee;
      if (ev > 0) {
        keep.add(u);
        eff.add(ev);
      }
    }
    // Input-independent fee (overhead + single recipient output).
    final fixedFee = (feeRateSatVb * (_txOverheadVsize + _outputVsize)).ceil();
    final costOfChange = (feeRateSatVb * (_outputVsize + _inputVsize)).ceil();

    final picked = branchAndBoundSelect(
      effectiveValues: eff,
      target: amountSats + fixedFee,
      costOfChange: costOfChange,
    );
    if (picked == null) return null;
    return [for (final i in picked) keep[i]];
  }

  /// Largest-first accumulation. Yields a change output; used when
  /// branch-and-bound finds no changeless match.
  List<_SpendableUtxo> _selectLargestFirst(
    List<_SpendableUtxo> utxos,
    int amountSats,
    double feeRateSatVb,
  ) {
    final sorted = [...utxos]..sort((a, b) => b.value.compareTo(a.value));
    final selected = <_SpendableUtxo>[];
    var sum = 0;
    for (final u in sorted) {
      selected.add(u);
      sum += u.value;
      final estFee = (_estimateVsize(selected.length, 2) * feeRateSatVb).ceil();
      if (sum >= amountSats + estFee) return selected;
    }
    throw Exception('Insufficient funds.');
  }

  List<_SpendableUtxo> _selectAllUtxos(List<_SpendableUtxo> utxos) =>
      List<_SpendableUtxo>.from(utxos);

  /// Conservative virtual-size estimate for a P2WPKH spend.
  int _estimateVsize(int inputs, int outputs) =>
      _txOverheadVsize + inputs * _inputVsize + outputs * _outputVsize;

  /// The fee rate this send will pay, in sat/vB.
  ///
  /// Deliberately unbounded above. This
  /// repository does not cap fees, because the only honest ceiling would be a
  /// guess about market conditions, and a guess baked into a library two apps
  /// consume is a guess that eventually refuses a legitimate send with no way
  /// out but a release. Judging whether a rate is reasonable is the
  /// application's job; this method's job is to report what the server said.
  ///
  /// There *is* a floor, and it is not a policy: a rate at or below zero builds
  /// a transaction that cannot relay at all. `feeRateForBlocks` applies its own
  /// `floorSatVb`; the estimator path needs one here because Electrum servers
  /// signal "no estimate" by returning a negative number.
  Future<double> _resolveFeeRateSatVb(int priority) async {
    final blocks = switch (priority) {
      1 => 25,
      2 => 6,
      3 => 2,
      _ => 6,
    };

    // Best-effort, short timeout: fee lookups must not stall the send screen.
    const feeTimeout = Duration(seconds: 6);

    // Prefer the live mempool histogram; it's current and usually available.
    if (!_feeHistogramUnavailable) {
      try {
        final histogram = await _client.getFeeHistogram(timeout: feeTimeout);
        if (histogram.isNotEmpty) {
          // No clamp: `feeRateForBlocks` never returns below its floor, and
          // there is no upper bound to apply.
          final rate = feeRateForBlocks(histogram, blocks);
          // A fee rate is public mempool state, not this user's amount.
          walletLog(
            LogLevel.info,
            'fee rate $rate sat/vB (histogram, priority $priority → $blocks blocks, '
            '${histogram.length} buckets)',
          );
          return rate;
        }
        walletLog(LogLevel.info, 'fee histogram empty; falling back to estimatefee');
      } catch (e) {
        _feeHistogramUnavailable = true;
        walletLog(LogLevel.warn, 'getFeeHistogram failed: ${e.runtimeType}');
      }
    }

    // Fall back to the node's estimator, then a static default.
    if (!_estimateFeeUnavailable) {
      try {
        final btcPerKb = await _client.estimateFee(blocks, timeout: feeTimeout);
        // Floored, not clamped. A server with no estimate signals it by
        // returning a negative number, and any rate at or below zero builds a
        // transaction that cannot relay; so this branch falls through to the
        // default rather than paying it. Nothing bounds the rate above.
        final rate = btcPerKb == null ? null : btcPerKb * _satsPerBtc / 1000;
        if (rate != null && rate >= _minRelayFeeRateSatVb) {
          walletLog(
            LogLevel.info,
            'fee rate $rate sat/vB (estimatefee, priority $priority → $blocks blocks, '
            '$btcPerKb BTC/kB)',
          );
          return rate;
        }
        walletLog(LogLevel.info, 'estimatefee unavailable or below relay floor; using default');
      } catch (e) {
        _estimateFeeUnavailable = true;
        walletLog(LogLevel.warn, 'estimateFee($blocks) failed: ${e.runtimeType}');
      }
    }
    walletLog(
      LogLevel.info,
      'fee rate $_defaultFeeRateSatVb sat/vB (default, priority $priority → $blocks blocks)',
    );
    return _defaultFeeRateSatVb;
  }

  String _nextChangeAddress() {
    _ensureAddressesUpTo(_internalChain, _nextChangeIndex + 1);
    return _addressFor(_internalChain, _nextChangeIndex).address;
  }

  // ----- Helpers -----

  /// Electrum's verbose transaction format quotes output values in **BTC as a
  /// JSON number**, so this conversion is forced on us by the protocol rather
  /// than chosen; exactness governs what we store and compute with, not what a
  /// server sends. It is exact for every value Bitcoin can express: a satoshi count
  /// below 2^53 survives `/1e8` and `*1e8` with well under half a satoshi of
  /// error, which `round()` absorbs.
  static int _btcToSats(double btc) => (btc * _satsPerBtc).round();

  /// Best-effort extraction of an address from a verbose tx's
  /// scriptPubKey/prevout map. Different Electrum implementations return
  /// either `addresses: [..]` or a singular `address`, sometimes nested under
  /// `scriptPubKey`.
  String? _addressFromScriptPubKey(Map<dynamic, dynamic> script) {
    final direct = script['address'];
    if (direct is String) return direct;
    final list = script['addresses'];
    if (list is List<dynamic> && list.isNotEmpty && list.first is String) {
      return list.first as String;
    }
    final nested = script['scriptPubKey'];
    if (nested is Map<dynamic, dynamic>) {
      return _addressFromScriptPubKey(Map<dynamic, dynamic>.from(nested));
    }
    return null;
  }

  /// Unix seconds for display, preferring mempool/broadcast time when known.
  int _displayTxTimestamp(Map<String, dynamic> tx, _TxCacheEntry entry) {
    if (entry.broadcastAt != null && entry.broadcastAt! > 0) {
      return entry.broadcastAt!;
    }
    return _txBlockTimestamp(tx, entry);
  }

  /// Unix seconds from block inclusion, verbose fields, or cached header time.
  int _txBlockTimestamp(Map<String, dynamic> tx, _TxCacheEntry entry) {
    final fromVerbose = (tx['blocktime'] as num?)?.toInt() ?? (tx['time'] as num?)?.toInt();
    if (fromVerbose != null && fromVerbose > 0) return fromVerbose;

    final blockHeight = _txBlockHeight(tx, entry.height);
    if (blockHeight > 0) {
      final blockTime = _blockTimeByHeight[blockHeight];
      if (blockTime != null && blockTime > 0) return blockTime;
    }

    return entry.firstSeenAt;
  }

  int? _resolveBroadcastAt({
    required String txHash,
    required int historyHeight,
    _TxCacheEntry? cached,
    required Map<String, int> priorBroadcastAt,
    int? now,
  }) {
    if (cached?.broadcastAt != null && cached!.broadcastAt! > 0) {
      return cached.broadcastAt;
    }
    final prior = priorBroadcastAt[txHash];
    if (prior != null && prior > 0) return prior;
    if (historyHeight == 0) return now;
    if (cached != null && cached.height == 0) return cached.firstSeenAt;
    return null;
  }

  void _cacheBlockTimeFromHeader(Map<String, dynamic> header) {
    final height = (header['height'] as num?)?.toInt();
    final hex = header['hex'] as String?;
    if (height == null || hex == null) return;
    final ts = _timestampFromBlockHeaderHex(hex);
    if (ts != null && ts > 0) _blockTimeByHeight[height] = ts;
  }

  static int? _timestampFromBlockHeaderHex(String headerHex) {
    if (headerHex.length < 144) return null;
    try {
      final bytes = Uint8List.fromList(
        List<int>.generate(headerHex.length ~/ 2, (i) {
          return int.parse(headerHex.substring(i * 2, i * 2 + 2), radix: 16);
        }),
      );
      if (bytes.length < 72) return null;
      return bytes[68] | (bytes[69] << 8) | (bytes[70] << 16) | (bytes[71] << 24);
    } catch (_) {
      return null;
    }
  }

  Future<void> _ensureBlockTimestamps(Iterable<int> heights) async {
    final missing = <int>[
      for (final h in heights)
        if (h > 0 && !_blockTimeByHeight.containsKey(h)) h,
    ];
    if (missing.isEmpty) return;

    final reqs = [
      for (final h in missing) BatchRpc('blockchain.block.header', [h]),
    ];
    final results = await _client.callBatchTolerant(reqs);
    for (var i = 0; i < missing.length; i++) {
      final h = missing[i];
      final r = results[i];
      if (r.error != null) {
        if (isElectrumDisconnectError(r.error!)) throw r.error!;
        // A height is public chain data, so it stays verbatim.
        walletLog(LogLevel.warn, 'block header $h failed: ${r.error.runtimeType}');
        continue;
      }
      if (r.result is String) {
        final ts = _timestampFromBlockHeaderHex(r.result as String);
        if (ts != null && ts > 0) _blockTimeByHeight[h] = ts;
      }
    }
  }

  /// Block height for [tx], falling back to [historyHeight] from Electrum
  /// scripthash history (`0` = unconfirmed → `-1`).
  int _txBlockHeight(Map<String, dynamic> tx, int historyHeight) {
    final fromVerbose = (tx['height'] as num?)?.toInt();
    if (fromVerbose != null && fromVerbose > 0) return fromVerbose;
    if (historyHeight > 0) return historyHeight;

    if (tx['confirmations'] is num) {
      final conf = (tx['confirmations'] as num).toInt();
      final tip = _chainTipForConfirmations;
      if (conf > 0 && tip > 0) return tip - conf + 1;
    }

    return -1;
  }

  /// Best known chain tip for confirmation math. Prefer the subscribed header
  /// height; if that is unavailable, use the highest confirmed height seen in
  /// scripthash history.
  int get _chainTipForConfirmations {
    if (_bestHeight > 0) return _bestHeight;
    var maxH = 0;
    for (final state in _scripthashState.values) {
      for (final item in state.history) {
        final h = (item['height'] as num?)?.toInt() ?? 0;
        if (h > maxH) maxH = h;
      }
    }
    return maxH;
  }

  /// Decodes a scriptPubKey to an address, or '' when it has none (OP_RETURN,
  /// anchors, non-standard scripts) or `bitcoin_base` cannot classify it.
  String _addressFromScript(String scriptHex) {
    try {
      return Script.fromRaw(hexData: scriptHex).toAddress(network: _network);
    } catch (_) {
      return '';
    }
  }

  static bool _isNullPreviousOutpoint(String txIdHex) {
    if (txIdHex.length != 64) return false;
    for (var k = 0; k < txIdHex.length; k++) {
      if (txIdHex.toLowerCase().codeUnitAt(k) != 0x30) return false;
    }
    return true;
  }

  /// Pulls every missing parent referenced by [tx]'s inputs in one frame.
  Future<void> _ensureParentRaws(ParsedBtcTx tx, Map<String, String> rawHexByTxid) async {
    final missing = <String>{};
    for (final i in tx.inputs) {
      if (_isNullPreviousOutpoint(i.prevTxid)) continue;
      if (!rawHexByTxid.containsKey(i.prevTxid)) missing.add(i.prevTxid);
    }
    await _fetchParentRawsByTxid(missing, rawHexByTxid);
  }

  /// Walks every raw already in [rawHexByTxid], collects all unique parent
  /// txids that aren't yet present, and fetches them in one batched frame.
  Future<void> _prefetchAllParents(Map<String, String> rawHexByTxid) async {
    final missing = <String>{};
    final knownTxids = rawHexByTxid.keys.toSet();
    for (final entry in rawHexByTxid.entries.toList(growable: false)) {
      final ParsedBtcTx tx;
      try {
        tx = parseBtcTx(entry.value);
      } catch (e) {
        // A genuinely malformed raw must not abandon the whole pass (and with it
        // all history); skip it and let the per-tx hydrate step drop it too.
        walletLog(
          LogLevel.warn,
          'parent prefetch parse failed ${Redact.id(entry.key)}: ${e.runtimeType}',
        );
        continue;
      }
      for (final i in tx.inputs) {
        if (_isNullPreviousOutpoint(i.prevTxid)) continue;
        if (!knownTxids.contains(i.prevTxid)) missing.add(i.prevTxid);
      }
    }
    await _fetchParentRawsByTxid(missing, rawHexByTxid);
  }

  Future<void> _fetchParentRawsByTxid(Set<String> missing, Map<String, String> rawHexByTxid) async {
    if (missing.isEmpty) return;
    final txids = missing.toList(growable: false);
    final reqs = [
      for (final t in txids) BatchRpc('blockchain.transaction.get', [t, false]),
    ];
    final results = await _client.callBatchTolerant(reqs);
    for (var i = 0; i < txids.length; i++) {
      final txid = txids[i];
      final r = results[i];
      if (r.error != null) {
        if (isElectrumDisconnectError(r.error!)) throw r.error!;
        walletLog(
          LogLevel.warn,
          'getTransaction raw parent ${Redact.id(txid)} failed: ${r.error.runtimeType}',
        );
        continue;
      }
      if (r.result is String) _storeRawIfTxidMatches(txid, r.result as String, rawHexByTxid);
    }
  }

  /// When Electrum returns only raw hex (no verbose JSON), build a
  /// structure compatible with [readTxHistory], including prevouts from
  /// parent raw transactions.
  Future<Map<String, dynamic>> _verboseMapFromRaw(
    String rawHex,
    String txHash,
    Map<String, String> rawHexByTxid, {
    int blockHeight = 0,
  }) async {
    final tx = parseBtcTx(rawHex);
    await _ensureParentRaws(tx, rawHexByTxid);

    final vout = <Map<String, dynamic>>[];
    for (final o in tx.outputs) {
      vout.add({
        // BTC, matching what a verbose server sends; see [_btcToSats] for why
        // the round-trip through a double is exact at Bitcoin's scale.
        'value': o.valueSats / _satsPerBtc,
        'scriptPubKey': {'address': _addressFromScript(o.scriptHex)},
      });
    }

    final vin = <Map<String, dynamic>>[];
    for (final i in tx.inputs) {
      if (_isNullPreviousOutpoint(i.prevTxid)) {
        vin.add({});
        continue;
      }
      final parentHex = rawHexByTxid[i.prevTxid];
      if (parentHex == null) {
        vin.add({});
        continue;
      }
      try {
        final parent = parseBtcTx(parentHex);
        if (i.prevIndex < 0 || i.prevIndex >= parent.outputs.length) {
          vin.add({});
          continue;
        }
        final po = parent.outputs[i.prevIndex];
        vin.add({
          'prevout': {
            'value': po.valueSats / _satsPerBtc,
            'scriptPubKey': {'address': _addressFromScript(po.scriptHex)},
          },
        });
      } catch (_) {
        vin.add({});
      }
    }

    return {
      'hash': txHash,
      'txid': txHash,
      if (blockHeight > 0) 'height': blockHeight,
      'vout': vout,
      'vin': vin,
    };
  }
}

// ----- Internal value types -----

class _BtcAddress {
  _BtcAddress({
    required this.index,
    required this.isChange,
    required this.address,
    required this.scriptHash,
  });

  final int index;
  final bool isChange;
  final String address;
  final String scriptHash;
}

class _ScripthashState {
  _ScripthashState({
    required this.confirmed,
    required this.unconfirmed,
    required this.history,
    required this.unspent,
    this.statusAtFetch,
  });

  final int confirmed;
  final int unconfirmed;
  final List<Map<String, dynamic>> history;
  final List<Map<String, dynamic>> unspent;

  /// Status hash reported by the Electrum server at the moment we fetched
  /// [history] / [unspent]. Used to detect stale cache after a push.
  final String? statusAtFetch;
}

class _TxCacheEntry {
  _TxCacheEntry({
    required this.verbose,
    required this.height,
    required this.firstSeenAt,
    this.broadcastAt,
    this.status = TxStatus.ok,
  });

  final Map<String, dynamic> verbose;
  final int height;
  final int firstSeenAt;
  final int? broadcastAt;

  /// [TxStatus.unknown] for a transaction this wallet broadcast without ever
  /// seeing it accepted. Bitcoin has no notion of a mined-but-failed
  /// transaction, so [TxStatus.failed] does not arise here.
  final TxStatus status;
}

class _SpendableUtxo {
  _SpendableUtxo({
    required this.txHash,
    required this.vout,
    required this.value,
    required this.height,
    required this.address,
    required this.publicKeyHex,
    required this.privateKey,
  });

  final String txHash;
  final int vout;
  final int value;
  final int height;
  final String address;
  final String publicKeyHex;
  final ECPrivate privateKey;

  bool get isConfirmed => height > 0;

  UtxoWithAddress toUtxoWithAddress(BitcoinNetwork network) {
    return UtxoWithAddress(
      utxo: BitcoinUtxo(
        txHash: txHash,
        value: BigInt.from(value),
        vout: vout,
        scriptType: SegwitAddresType.p2wpkh,
      ),
      ownerDetails: UtxoAddressDetails(
        publicKey: publicKeyHex,
        address: P2wpkhAddress.fromAddress(address: address, network: network),
      ),
    );
  }
}
