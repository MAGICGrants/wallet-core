import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

// Not re-exported from the package root, so it is imported by path.
import 'package:blockchain_utils/bip/address/eth_addr.dart' show EthAddrUtils;
import 'package:flutter/foundation.dart' show protected, visibleForTesting;
import 'package:web3dart/crypto.dart';
import 'package:web3dart/web3dart.dart';

import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_infra/wallet_infra.dart';

import 'erc20_abi.dart';
import 'ethereum_explorer_client.dart';
import 'ethereum_keys.dart';
import 'ethereum_pending_tx.dart';
import 'ethereum_rpc_api.dart';
import 'ethereum_rpc_client.dart';
import 'offline_signing_client.dart';

part 'erc20_chain_wallet.dart';

/// Account-model EVM wallet backed by a user-supplied JSON-RPC endpoint.
///
/// Mainnet `EthereumWallet` and `EthereumSepoliaWallet` differ only by chain id
/// and metadata; the derived address is identical, because EVM networks differ
/// by chain id and not by derivation path.
///
/// Things to know when working on this class:
///
///  - the RPC and explorer clients are injected, so everything above them is
///    testable without a node;
///  - amounts are exact `BigInt` wei throughout;
///  - the wallet file is decrypted in an isolate, not on the UI thread;
///  - balances, send amounts and addresses must not be logged in the clear. See
///    `Redact`.
class EthereumChainWallet extends CryptoWallet {
  EthereumChainWallet({
    required this._chainId,
    required String coinSymbol,
    required this._blockchainName,
    required this._iconAsset,
    required this._connectionAddressExample,
    required this._isTestnet,
    EthereumRpcApi? rpc,
    EthereumExplorerApi? explorer,
  }) : _coinSymbol = coinSymbol,
       _rpc = rpc ?? EthereumRpcClient(coinSymbol: coinSymbol),
       _explorer = explorer ?? EthereumExplorerClient();

  static final RegExp _hexAddress = RegExp(r'^0x[0-9a-fA-F]{40}$');
  static const int _feeInputsTtlMs = 8000;

  /// Decimals of the native unit on every EVM chain.
  static const int weiDecimals = 18;

  final int _chainId;
  final String _coinSymbol;
  final String _blockchainName;
  final String _iconAsset;
  final String _connectionAddressExample;
  final bool _isTestnet;
  final EthereumRpcApi _rpc;
  final EthereumExplorerApi _explorer;

  // In-memory wallet state.
  String? _mnemonic;
  String? _address;
  String? _privateKeyHex; // cached after first derive; cleared on delete
  DateTime? _restoreDate;
  String? _lastPassword;

  // Cached chain state.
  BigInt _balanceWei = BigInt.zero;
  int _bestHeight = 0;
  bool _connected = false;

  /// Shared fee inputs (same across priorities), cached per destination with a
  /// short TTL so the 3-priority preview hits the RPC once, not 3×. Invalidated
  /// after a broadcast (nonce changes).
  ({BigInt baseFee, BigInt tipBase, int nonce, BigInt gasLimit, String to, int atMs})? _feeInputs;

  /// Locally-tracked transactions keyed by hash. Outgoing txs are recorded at
  /// broadcast (no indexer needed); an optional explorer adds incoming ones
  /// later. Confirmations come from polling receipts in [refresh].
  final Map<String, _EthTxRecord> _txRecords = {};

  int get chainId => _chainId;

  /// Token contract this wallet spends, or null for the native coin; ERC-20
  /// wallets override. Stamped onto pending txs and re-checked in [commitTx].
  @protected
  String? get ownTokenContract => null;

  // ----- Metadata -----

  @override
  String get coinSymbol => _coinSymbol;
  @override
  String get blockchainName => _blockchainName;
  @override
  String get iconAsset => _iconAsset;

  /// Display precision, not the base unit; see [baseUnitDecimals]. Showing 18
  /// decimals of a balance is unreadable.
  @override
  int get decimals => 10;
  @override
  int get smallerDigits => 6;
  @override
  int get baseUnitDecimals => weiDecimals;
  @override
  int get requiredConfirmations => _isTestnet ? 6 : 12;
  @override
  Duration get averageBlockTime => const Duration(seconds: 12);
  @override
  bool get isTestnet => _isTestnet;
  @override
  bool get canSpendPendingBalance => false;
  @override
  bool get canConnectBeforeOpen => true;

  /// Ethereum's RPC cannot serve an address's transaction history, so it needs a
  /// second endpoint with its own Tor and SSL settings.
  @override
  bool get supportsExplorerUrl => true;

  /// OpenAlias network and asset. They differ for a token: DAI is asset `dai` on
  /// network `eth`.
  @override
  String get aliasNetwork => 'eth';

  @override
  String get connectionTypeName => 'RPC endpoint';
  @override
  String get connectionAddressExample => _connectionAddressExample;
  @override
  String get explorerAddressExample => 'explorer.example.com';

  // ----- Persistence -----

  /// e.g. `${appDir}/mywallet_eth`. The namer is injected rather than hardcoded
  /// so an app never has to migrate on-disk state.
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
    final file = await _walletFile();
    final blob = (await file.readAsString()).trim();

    // Off the UI thread: decrypting on the main isolate is 600k
    // PBKDF2 rounds on desktop; a visible stall on open. Bitcoin's port already
    // did this; the two must not drift again.
    // The KDF is captured outside because static state does not cross an isolate
    // boundary, so an injected backend would revert to the default inside.
    final kdf = WalletFileCrypto.kdf;
    final json = await Isolate.run(
      () => WalletFileCrypto.decryptJsonFromBase64(blob, password, kdf: kdf),
    ) as Map<String, dynamic>;

    _mnemonic = json['mnemonic'] as String;
    _address = json['address'] as String?;
    final iso = json['restore_date_iso'] as String?;
    _restoreDate = iso != null ? DateTime.tryParse(iso) : null;
    // Re-derive the address if an older file didn't store it.
    if (_address == null) {
      final mnemonic = _mnemonic!;
      _address = (await Isolate.run(() => deriveEthereumKeys(mnemonic))).address;
      // The only thing after a restore that changes what `store()` would write.
      // Without this the file is never brought up to date, because the refresh
      // cycle's store is gated on there being something new to persist.
      markStoreDirty();
    }
    _lastPassword = password;
    _forgetWatchState();
    setIsLoaded(true);
  }

  /// Read the watch state from the keystore again at the next refresh: since
  /// this wallet last held it, an unattended run may have moved it on (the app
  /// and the Continuous Sync service take turns holding the wallets).
  void _forgetWatchState() {
    _nativeWatch = null;
    _nativeWatchRead = false;
  }

  @override
  Future<void> restoreFromSeed({
    required SeedSource seed,
    required RestorePoint from,
    required String password,
  }) async {
    if (password.isEmpty) throw Exception('Password should not be empty.');
    // Every EVM coin is BIP39-only. The app's seed policy is the other half of
    // this check.
    checkSeedSupported(seed);

    if (seed.passphrase.isNotEmpty) {
      // Same reasoning as Bitcoin: honouring it would move the derived address,
      // and the wallet file has nowhere to persist it, so the next open would
      // derive a different, empty, account.
      throw UnsupportedSeedFormatException(
        seed.format,
        'a seed passphrase is not supported for $_coinSymbol',
      );
    }

    _restoreDate = await _resolveRestoreDate(from);

    final mnemonic = seed.mnemonic;
    final keys = await Isolate.run(() => deriveEthereumKeys(mnemonic));
    _mnemonic = mnemonic;
    _address = keys.address;
    await _persistTo(password);
    setIsLoaded(true);
  }

  /// Maps a [RestorePoint] onto the only thing an account-model wallet can
  /// record.
  ///
  /// There is nothing to scan *from*: the balance is a single `eth_getBalance`
  /// and the history comes from an explorer that returns its most recent page
  /// regardless. The date is metadata; a height is kept where
  /// [getRestoreHeight] can read it rather than dropped.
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
    // Holds the mnemonic: encrypted from bytes, with no string of the whole
    // file ([WalletFileCrypto.encryptJsonToBase64]).
    final json = {
      'mnemonic': _mnemonic,
      'address': _address,
      'restore_date_iso': _restoreDate?.toIso8601String(),
    };
    await writeStringAtomic(file, await WalletFileCrypto.encryptJsonToBase64(json, password));
  }

  /// This wallet's file holds a mnemonic, an address and a restore date, and
  /// none of the three changes because a block arrived. Inheriting the base's
  /// chain-progress signal would re-encrypt and rewrite the file; a PBKDF2
  /// derivation and a truncate-then-rewrite; once per Ethereum block, forever,
  /// to persist bytes identical to the ones already there.
  @override
  bool get storeTracksChainProgress => false;

  /// The history is a local record map, so an empty read means there genuinely
  /// are no txs (e.g. reconciliation removed a never-sent one) — clear the cached
  /// list rather than keep a stale entry.
  @override
  bool get emptyTxHistoryIsAuthoritative => true;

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

  // ----- View-only (unattended runs behind a password guard) -----

  /// Where [prepareViewOnly] keeps the address: secure storage, per coin. The
  /// address is public; an unattended run needs nothing else to check balance
  /// and history.
  String get _viewOnlyAddressKey => prefKey('viewOnlyAddress');

  @override
  Future<void> prepareViewOnly() async {
    final address = _address;
    if (address == null || address.isEmpty) return;
    await WalletSecrets.store.write(_viewOnlyAddressKey, address);
    walletLog(LogLevel.info, 'Kept the address for unattended checks.');
  }

  @override
  Future<void> forgetViewOnly() => WalletSecrets.store.delete(_viewOnlyAddressKey);

  /// The spend wallet locked: keep watching with the address, in place. The
  /// mnemonic, the derived private key and the password the file re-seals with
  /// leave memory. [store] then writes nothing, and a send fails as "not
  /// loaded".
  @override
  Future<bool> enterViewOnlyMode() => runWithSyncSuspended(() async {
    if (_mnemonic == null || _address == null) return false;
    _mnemonic = null;
    _privateKeyHex = null;
    _lastPassword = null;
    return true;
  });

  /// Back with the password: the file opens as usual, keys and all.
  @override
  Future<bool> leaveViewOnlyMode(String password) => runWithSyncSuspended(() async {
    await openExisting(password: password);
    return _mnemonic != null;
  });

  /// Loads the address only: refresh and history work, and with no mnemonic
  /// [store] writes nothing and any send fails as "not loaded".
  @override
  Future<bool> openViewOnly() async {
    if (!unattended) return false;
    final address = await WalletSecrets.store.read(_viewOnlyAddressKey);
    if (address == null || address.isEmpty) return false;
    _address = address;
    _forgetWatchState();
    setIsLoaded(true);
    walletLog(LogLevel.info, 'Unattended run: checking with the address only.');
    return true;
  }

  @override
  Future<void> deleteFiles() async {
    final file = await _walletFile();
    if (await file.exists()) await file.delete();
    await WalletSecrets.store.delete(_viewOnlyAddressKey);
    _mnemonic = null;
    _address = null;
    _privateKeyHex = null;
    _lastPassword = null;
    _balanceWei = BigInt.zero;
    _bestHeight = 0;
    _connected = false;
    _feeInputs = null;
    _txRecords.clear();
    _unlisted.clear();
    _historyFetched = false;
    _historyCursor = null;
    _forgetWatchState();
    await WalletSecrets.store.delete(_nativeWatchKey);
  }

  // ----- Connection / refresh -----

  static int? _socksPortFrom(String? proxyPort) =>
      (proxyPort != null && proxyPort.isNotEmpty) ? int.tryParse(proxyPort) : null;

  @override
  Future<void> connectToDaemonImpl({required String address, String? proxyPort}) async {
    _rpc.configure(url: address, socksPort: _socksPortFrom(proxyPort));
    final cid = await _rpc.chainId();
    if (cid != _chainId) {
      // A chain id is public network configuration, and getting this wrong is
      // the single most common RPC misconfiguration, so it is named in full.
      throw Exception('RPC is chain id $cid, expected $_chainId ($blockchainName).');
    }
    _bestHeight = await _rpc.blockNumber();
    _connected = true;
  }

  @override
  Future<void> testConnection({
    required String address,
    String? proxyPort,
    required bool useTor,
    String connectionType = '',
  }) async {
    if (isLocalHostRoutedThroughTor(Uri.parse('http://$address').host, viaTor: useTor)) {
      throw Exception(localHostOverTorMessage);
    }
    final socksPort = _socksPortFrom(proxyPort);
    // Fail closed: Tor on but no proxy resolved must not fall through to a
    // clearnet probe the UI would then report as "reached over Tor".
    if (useTor && socksPort == null) {
      throw Exception('Could not resolve a Tor proxy.');
    }
    if (isUnroutedOnion(address, viaProxy: useTor || socksPort != null)) {
      throw Exception('An onion address needs Tor. Please go back and enable it.');
    }
    // A separate client, because a probe must not mutate live connection state;
    // configuring `_rpc` here would repoint the open wallet at whatever the user
    // happened to be typing.
    final probe = EthereumRpcClient(coinSymbol: coinSymbol)
      ..configure(url: address, socksPort: socksPort);
    final cid = await probe.chainId();
    if (cid != _chainId) {
      throw Exception('This RPC is chain id $cid, not $_chainId ($blockchainName).');
    }
  }

  @override
  Future<void> testExplorerConnection({
    required String address,
    String? proxyPort,
    required bool useTor,
  }) async {
    final socksPort = _socksPortFrom(proxyPort);
    if (useTor && socksPort == null) {
      throw Exception('Could not resolve a Tor proxy.');
    }
    if (isUnroutedOnion(address, viaProxy: useTor || socksPort != null)) {
      throw Exception('An onion address needs Tor. Please go back and enable it.');
    }
    await _explorer.probe(address, socksPort: socksPort);
  }

  /// Resolves the explorer's own SOCKS port (its Tor proxy, or a custom one).
  ///
  /// Returns null when [explorerUseTor] is set but no Tor proxy is available;
  /// callers must fail closed and skip the request rather than go clearnet. The
  /// explorer URL carries the user's own address in its path, so an unproxied
  /// request here would hand a third party the address *and* the IP behind it.
  Future<int?> _explorerSocksPort() async {
    if (explorerUseTor) {
      final proxy = await TorSettingsService.sharedInstance.getProxy();
      return proxy?.port;
    }
    return _socksPortFrom(explorerProxyPort);
  }

  @override
  Future<bool> getIsConnected() async => _rpc.isConfigured && _connected;

  @override
  Future<void> refresh() async {
    if (!_rpc.isConfigured || _address == null) return;
    final ({BigInt balance, int nonce}) account;
    try {
      _bestHeight = await _rpc.blockNumber();
      // Balance and mined nonce at that block, together: the watch below
      // compares both, and they must describe the same block.
      account = await _rpc.accountAt(_address!, _bestHeight);
      _balanceWei = account.balance;
      _connected = true;
    } catch (e) {
      _connected = false;
      // Type only. An EthereumRpcException carries the node's own message, and
      // a node quotes the parameters it was sent; here, the address whose
      // balance we asked for.
      walletLog(LogLevel.warn, 'refresh failed: ${e.runtimeType}');
      return;
    }

    // Resolve pending txs via their receipts (block + actual fee + status).
    for (final r in _txRecords.values.where((r) => r.blockNumber == 0)) {
      try {
        final receipt = await _rpc.getTransactionReceipt(r.hash);
        if (receipt != null && receipt.blockNumber > 0) {
          r.blockNumber = receipt.blockNumber;
          r.status = receipt.status;
          if (receipt.effectiveGasPrice > BigInt.zero) {
            r.feeWei = receipt.gasUsed * receipt.effectiveGasPrice;
          }
        }
      } catch (e) {
        walletLog(LogLevel.warn, 'receipt ${Redact.id(r.hash)} failed: ${e.runtimeType}');
      }
    }

    await _reconcileUnresolved(account.nonce);

    try {
      await _watchChain(_bestHeight, account);
    } catch (e) {
      walletLog(LogLevel.warn, 'chain watch failed: ${e.runtimeType}');
    }
  }

  /// Removes an unresolved (lost-reply) send once the account's mined nonce has
  /// passed its nonce without it being mined: a different transaction took the
  /// slot, so this one never landed. Dropped from history rather than kept, since
  /// nothing happened on chain. Only acts on an explicit "no receipt" so a
  /// transient receipt-fetch error can never discard a tx that is actually mined.
  Future<void> _reconcileUnresolved(int minedNonce) async {
    final candidates = _txRecords.values
        .where((r) => r.blockNumber == 0 && r.broadcastUnresolved && r.nonce != null)
        .toList();
    if (candidates.isEmpty || _address == null) return;

    for (final r in candidates) {
      if (minedNonce <= r.nonce!) continue; // slot not mined yet; still genuinely unknown
      try {
        final receipt = await _rpc.getTransactionReceipt(r.hash);
        if (receipt == null) {
          _txRecords.remove(r.key);
          walletLog(
            LogLevel.info,
            'removed unresolved tx superseded at its nonce (never sent): ${Redact.id(r.hash)}',
          );
        }
      } catch (e) {
        walletLog(LogLevel.warn, 'reconcile receipt check failed: ${e.runtimeType}');
      }
    }
  }

  // ----- Stats -----

  /// Gas limit used when estimation is unavailable or reverts. A native transfer
  /// is 21000; ERC-20 transfers override to a safe higher value.
  @protected
  BigInt get fallbackGasLimit => BigInt.from(21000);

  @override
  Future<void> loadIsSynced() async => setIsSynced(_connected && _bestHeight > 0);

  @override
  Future<void> loadSyncedHeight() async => setSyncedHeight(_bestHeight > 0 ? _bestHeight : null);

  @override
  Future<void> loadTotalBalance() async {
    if (!_connected) return;
    setTotalBalanceBaseUnits(_balanceWei);
  }

  @override
  Future<void> loadUnlockedBalance() async {
    if (!_connected) return;
    setUnlockedBalanceBaseUnits(_balanceWei);
  }

  @override
  Future<int> getCurrentHeight() async => _bestHeight;

  @override
  Future<int> getRestoreHeight() async =>
      await SharedPreferencesService.get<int>(prefKey('walletRestoreHeight')) ?? 0;

  // ----- Tx history -----

  @override
  List<TxDetails> readTxHistory() {
    final tip = _bestHeight;
    final entries = _txRecords.values.map((r) {
      final confirmations = r.blockNumber > 0 && tip >= r.blockNumber ? tip - r.blockNumber + 1 : 0;
      return TxDetails(
        index: null,
        direction: r.direction,
        hash: r.hash,
        amountBaseUnits: r.valueWei,
        feeBaseUnits: r.feeWei,
        // The recipient is the destination of the transfer: for outgoing it's
        // the address we sent to; for incoming it's us. (The record's `to` field
        // holds the sender for incoming, which is 0x0 for mints, so resolve
        // incoming to our own address at display time.)
        recipients: [
          TxRecipient(r.direction == txDirectionOutgoing ? r.to : (_address ?? r.to), r.valueWei),
        ],
        accountIndex: 0,
        subaddrIndexList: const [],
        timestamp: r.timestamp,
        height: r.blockNumber > 0 ? r.blockNumber : -1,
        confirmations: confirmations,
        key: '',
        broadcastAt: r.direction == txDirectionOutgoing ? r.timestamp : null,
        status: _txStatusOf(r),
      );
    }).toList();
    entries.sort((a, b) => b.timestamp.compareTo(a.timestamp));
    return entries;
  }

  /// Maps a receipt's `status` onto the display vocabulary.
  ///
  /// This is the reader the field never had. Four places wrote it; the receipt
  /// poll, the explorer, the JSON reload and the broadcast default, and nothing
  /// read it, so a reverted transaction (gas spent, funds not moved) was
  /// persisted and displayed as completed.
  static TxStatus _txStatusOf(_EthTxRecord r) {
    // The chain has the last word: once a receipt has resolved, how the
    // transaction reached the mempool stops mattering.
    if (r.status == 0) return TxStatus.failed;
    if (r.status == 1) return TxStatus.ok;
    // No receipt seen. Mined without one means we asked and did not get an
    // answer, which is not the same as success.
    if (r.blockNumber > 0) return TxStatus.unknown;
    // Not mined yet: ordinary for a pending send, but not for one whose
    // broadcast we never saw accepted.
    return r.broadcastUnresolved ? TxStatus.unknown : TxStatus.ok;
  }

  /// History from before this session comes from the explorer once, in a
  /// session the user is in. After that the explorer is asked only when the
  /// chain watch finds something it cannot explain ([_watchChain]), not on
  /// every refresh: it used to be asked every 20 seconds, with the address in
  /// the URL each time.
  @override
  Future<void> loadTxHistory({bool persistCount = true}) async {
    if (!_historyFetched && !unattended && _address != null && explorerAddress.isNotEmpty) {
      _historyFetched = await _fetchExplorer();
    }
    await super.loadTxHistory(persistCount: persistCount);
  }

  /// Whether this session has had its one history fetch from the explorer.
  bool _historyFetched = false;

  /// How far a token's transfer logs have been read into [_txRecords]; saved
  /// with them ([persistWalletSnapshot]). Null for the native coin.
  int? _historyCursor;

  /// Asks the explorer for this wallet's transactions ([fetchExplorerTransfers],
  /// or with [internal] the native transfers contracts made to it) and adds
  /// what it does not already hold. False when the explorer could not be
  /// asked or did not answer. Local records (our own sends) take precedence.
  Future<bool> _fetchExplorer({bool internal = false}) async {
    if (explorerAddress.isEmpty || _address == null) return false;
    try {
      final socks = await _explorerSocksPort();
      if (explorerUseTor && socks == null) {
        walletLog(LogLevel.warn, 'explorerUseTor set but no Tor proxy; skipping explorer history');
        return false;
      }
      final txs = internal
          ? await _explorer.fetchInternalTransfers(explorerAddress, _address!, socksPort: socks)
          : await fetchExplorerTransfers(socks);
      _mergeExplorer(txs, internal: internal);
      return true;
    } catch (e) {
      walletLog(LogLevel.warn, 'explorer history fetch failed: ${e.runtimeType}');
      return false;
    }
  }

  void _mergeExplorer(List<ExplorerTx> txs, {required bool internal}) {
    final me = _address!.toLowerCase();
    for (final t in txs) {
      final isOut = t.from.toLowerCase() == me;
      // A contract's transfer out of a plain account is not something it can
      // make; only what was paid to us counts.
      if (internal && (isOut || t.to.toLowerCase() != me)) continue;
      final index = t.index;
      final key = index == null
          ? t.hash.toLowerCase()
          : internal
          ? '${t.hash.toLowerCase()}#$index'
          : '${t.hash.toLowerCase()}:$index';
      // Our own token send, recorded at broadcast, already stands for its
      // transfer. Not a contract's payment to us inside our own transaction
      // (a refund, a withdrawal): that is money in, and its key differs.
      if (index != null && !internal && _txRecords.containsKey(t.hash.toLowerCase())) continue;
      _txRecords.putIfAbsent(
        key,
        () => _EthTxRecord(
          key: key,
          hash: t.hash,
          direction: isOut ? txDirectionOutgoing : txDirectionIncoming,
          to: isOut ? t.to : t.from,
          valueWei: t.valueWei,
          feeWei: isOut ? t.feeWei : BigInt.zero,
          blockNumber: t.blockNumber,
          status: t.status,
          timestamp: t.timestamp,
        ),
      );
    }
  }

  // ----- Watching the chain -----
  //
  // Each refresh reads the head and, at that block, the balance and the mined
  // nonce: one batched request, which this chain's token wallets share. The
  // native coin then compares them with the last state its history explains.
  // Nothing changed: nothing more is asked. The nonce moved (a send of ours,
  // from here or another device) or the balance rose with the nonce still (a
  // payment to a plain account, whatever made it): the explorer is asked,
  // and, if its transaction list does not show a payment in those blocks, its
  // internal transfers, for a payment a contract made. An explorer that is
  // still indexing gets a few tries; a balance that rose with nothing to show
  // for it is then announced from the balance alone ([unlistedReceipts]), as
  // it is at once when no explorer is configured.
  //
  // The state lives in the keystore, not the wallet's encrypted cache: an
  // unattended run (Continuous Sync, Background sync) holds no password to
  // open that, and it is exactly the run that has to compare.

  /// Receipts known only from the balance; see [unlistedReceipts].
  final List<TxDetails> _unlisted = [];

  @override
  List<TxDetails> get unlistedReceipts => List.unmodifiable(_unlisted);

  @override
  void forgetUnlistedReceipts(Iterable<String> hashes) {
    final gone = hashes.toSet();
    _unlisted.removeWhere((t) => gone.contains(t.hash));
  }

  _NativeWatch? _nativeWatch;
  bool _nativeWatchRead = false;

  String get _nativeWatchKey => prefKey('ethWatch');

  /// Explorer tries for an unexplained change, and how long they may take,
  /// before the balance alone speaks for it.
  static const _explainTries = 3;
  static const _explainWindow = Duration(minutes: 2);

  /// What a refresh does with the head and the account it read. The native
  /// coin watches its balance and nonce; a token reads its transfer logs.
  Future<void> _watchChain(int head, ({BigInt balance, int nonce}) account) async {
    if (!_nativeWatchRead) {
      _nativeWatch = await _NativeWatch.read(_nativeWatchKey);
      _nativeWatchRead = true;
    }
    final w = _nativeWatch;
    if (w == null) {
      // First sight: the starting point, not news.
      _nativeWatch = _NativeWatch.at(head, account);
      await _nativeWatch!.write(_nativeWatchKey);
      return;
    }
    // A node behind the last answer (a server switch) has nothing new.
    if (head < w.seenBlock) return;

    final before = w.persisted;
    w.see(head, account);
    if (!w.unexplained) {
      if (w.gain < BigInt.zero) {
        // Our fees move the nonce. A fall without that is delegated code
        // (EIP-7702) spending, never a payment.
        walletLog(LogLevel.info, 'balance fell with no transaction of ours');
      }
      w.settle();
    } else {
      if (w.sinceMs == 0) w.sinceMs = DateTime.now().millisecondsSinceEpoch;
      await _explain(w);
    }
    if (w.persisted != before) await w.write(_nativeWatchKey);
  }

  Future<void> _explain(_NativeWatch w) async {
    if (explorerAddress.isNotEmpty) {
      final explained = await _explorerExplains(w);
      // Our own transaction needs no announcement: once the explorer has
      // answered, whatever came with it is in the history.
      if (explained == true || (explained == false && w.ownTransaction)) {
        w.settle();
        return;
      }
      w.tries++;
      final age = DateTime.now().millisecondsSinceEpoch - w.sinceMs;
      if (w.tries < _explainTries && age < _explainWindow.inMilliseconds) return;
    }
    if (!w.ownTransaction && w.gain > BigInt.zero) _unlisted.add(_receiptFromBalance(w));
    w.settle();
  }

  /// True when the explorer shows a payment to us in the unexplained blocks,
  /// false when it answered and does not, null when it could not be asked.
  Future<bool?> _explorerExplains(_NativeWatch w) async {
    bool shown() => _txRecords.values.any(
      (r) =>
          r.direction == txDirectionIncoming &&
          r.blockNumber > w.block &&
          r.blockNumber <= w.seenBlock,
    );
    if (!await _fetchExplorer()) return null;
    if (shown()) return true;
    // Not in the transaction list: a contract's payment, perhaps inside a
    // transaction of ours (a withdrawal, a refund).
    if (!await _fetchExplorer(internal: true)) return null;
    return shown();
  }

  TxDetails _receiptFromBalance(_NativeWatch w) {
    final gain = w.gain;
    return TxDetails(
      index: null,
      direction: txDirectionIncoming,
      hash: 'balance:$_chainId:${w.seenBlock}',
      amountBaseUnits: gain,
      feeBaseUnits: BigInt.zero,
      recipients: [TxRecipient(_address ?? '', gain)],
      accountIndex: 0,
      subaddrIndexList: const [],
      timestamp: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      height: w.seenBlock,
      confirmations: _bestHeight >= w.seenBlock ? _bestHeight - w.seenBlock + 1 : 1,
      key: '',
    );
  }

  /// Address history from the explorer. Native transfers by default; ERC-20
  /// tokens override to fetch token transfers for their contract.
  @protected
  Future<List<ExplorerTx>> fetchExplorerTransfers(int? socksPort) =>
      _explorer.fetchTxList(explorerAddress, _address!, socksPort: socksPort);

  // ----- Send / receive -----

  @override
  String getPrimaryAddress() => _address ?? '';

  @override
  String? getReceiveAddress() => _address;

  @override
  bool isAddressValid(String address) {
    if (!_hexAddress.hasMatch(address)) return false;
    final body = address.substring(2);
    final mixedCase = body.contains(RegExp(r'[a-f]')) && body.contains(RegExp(r'[A-F]'));
    if (!mixedCase) return true; // all-lower or all-upper: no checksum to verify
    try {
      return EthAddrUtils.toChecksumAddress(address) == address;
    } catch (_) {
      return false;
    }
  }

  @override
  String? get uriScheme => 'ethereum';

  /// EIP-681 payment links. A native send is `ethereum:<addr>[@<chainId>]?value=`;
  /// an ERC-20 send is `ethereum:<token>[@<chainId>]/transfer?address=<to>&uint256=`.
  /// A `/transfer` link claims only the matching token wallet; a bare link claims
  /// only the native one. The optional `@<chainId>` must match this wallet.
  /// Amounts are integer base units (wei / token units), optionally in
  /// scientific notation, converted to exact decimal in the coin's own units.
  @override
  PaymentRequest? parsePaymentUri(Uri uri) {
    if (uri.scheme.toLowerCase() != 'ethereum') return null;

    var path = uri.path;
    final isTransfer = path.endsWith('/transfer');
    if (isTransfer) path = path.substring(0, path.length - '/transfer'.length);

    final at = path.indexOf('@');
    if (at >= 0) {
      final uriChainId = int.tryParse(path.substring(at + 1));
      if (uriChainId == null || uriChainId != _chainId) return null;
      path = path.substring(0, at);
    }

    final contract = ownTokenContract;
    // Token link ↔ token wallet; native link ↔ native wallet.
    if (isTransfer != (contract != null)) return null;

    if (contract != null) {
      if (path.toLowerCase() != contract.toLowerCase()) return null;
      final to = uri.queryParameters['address'];
      if (to == null || !isAddressValid(to)) return null;
      return PaymentRequest(
        coinSymbol: coinSymbol,
        address: to,
        amount: _eip681Amount(uri.queryParameters['uint256']),
      );
    }

    if (!isAddressValid(path)) return null;
    return PaymentRequest(
      coinSymbol: coinSymbol,
      address: path,
      amount: _eip681Amount(uri.queryParameters['value']),
    );
  }

  /// An EIP-681 integer base-unit amount as exact decimal in the coin's units,
  /// or null when absent or unparseable.
  String? _eip681Amount(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      return baseUnitsToDecimalString(decimalToBaseUnits(raw, 0), baseUnitDecimals);
    } on FormatException {
      return null;
    }
  }

  /// Gas for the send. A native transfer is 21000; estimate (to also cover
  /// contract recipients) with a 1-wei probe so it never reverts on
  /// insufficient funds, falling back to [fallbackGasLimit] if the node refuses.
  ///
  /// The node's answer is used as given; nothing caps it. See [_scaleTip].
  Future<BigInt> _resolveGasLimit(String from, String to, {String? data}) async {
    try {
      final est = await _rpc.estimateGas(
        from: from,
        to: to,
        value: data == null ? BigInt.one : BigInt.zero,
        data: data,
      );
      return est > BigInt.zero ? est : fallbackGasLimit;
    } catch (e) {
      // A revert reason is attacker-supplied text from a contract. The gas
      // number and the error type are the diagnostic part.
      walletLog(
        LogLevel.warn,
        'estimateGas failed (${e.runtimeType}); falling back to $fallbackGasLimit',
      );
      return fallbackGasLimit;
    }
  }

  /// Signing credentials, deriving (and caching) the private key once.
  ///
  /// The PBKDF2 runs in an isolate; capture a LOCAL mnemonic so the closure
  /// doesn't capture `this` (whose base-class Timers are unsendable).
  Future<EthPrivateKey> _credentials() async {
    if (_privateKeyHex == null) {
      final mnemonic = _mnemonic!;
      _privateKeyHex = (await Isolate.run(() => deriveEthereumKeys(mnemonic))).privateKeyHex;
    }
    return EthPrivateKey.fromHex(_privateKeyHex!);
  }

  /// Fetches the priority-independent fee inputs (base fee, tip suggestion,
  /// nonce, gas limit), reusing a cached set within [_feeInputsTtlMs] for the
  /// same destination so each priority doesn't re-hit the RPC.
  Future<({BigInt baseFee, BigInt tipBase, int nonce, BigInt gasLimit})> _resolveFeeInputs(
    String from,
    String to, {
    String? data,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final cached = _feeInputs;
    if (cached != null && cached.to == to && now - cached.atMs < _feeInputsTtlMs) {
      return (
        baseFee: cached.baseFee,
        tipBase: cached.tipBase,
        nonce: cached.nonce,
        gasLimit: cached.gasLimit,
      );
    }
    final baseFee = await _rpc.baseFeePerGas();
    final tipBase = await _rpc.maxPriorityFeePerGas();
    final nonce = await _rpc.getTransactionCount(from);
    final gasLimit = await _resolveGasLimit(from, to, data: data);
    _feeInputs = (
      baseFee: baseFee,
      tipBase: tipBase,
      nonce: nonce,
      gasLimit: gasLimit,
      to: to,
      atMs: now,
    );
    return (baseFee: baseFee, tipBase: tipBase, nonce: nonce, gasLimit: gasLimit);
  }

  /// Scales the node's suggested priority fee for the chosen priority.
  ///
  /// Deliberately unbounded. `suggested` comes from `eth_maxPriorityFeePerGas`,
  /// `baseFee` and `gasLimit` from the node; all three reach the signed
  /// transaction as given, and `feeBaseUnits` on the returned
  /// [EthereumPendingTx] is the exact total.
  ///
  /// This library never caps a fee. Judging whether the number is sane for
  /// current gas conditions belongs to the app's confirmation screen. Do not add
  /// a ceiling here.
  BigInt _scaleTip(BigInt suggested, int priority) {
    final tipFloor = suggested > BigInt.zero ? suggested : BigInt.from(1000000000); // 1 gwei floor
    final mult = switch (priority) {
      1 => 1, // low
      3 => 3, // high
      _ => 2, // normal / default
    };
    return tipFloor * BigInt.from(mult);
  }

  @override
  Future<PendingTransaction> createTx(
    String destinationAddress,
    BigInt amountBaseUnits,
    bool isSweepAll, {
    int priority = 0,
  }) async {
    await waitForSpendKeys();
    // Order of magnitude only. It still distinguishes dust from a sweep, which
    // is what send bugs turn on.
    walletLog(
      LogLevel.info,
      'createTx: ${Redact.amount(amountBaseUnits)} sweep=$isSweepAll prio=$priority '
      'loaded=${_address != null} configured=${_rpc.isConfigured} '
      'connected=$_connected balance=${Redact.amount(_balanceWei)}',
    );
    if (_mnemonic == null || _address == null) throw Exception('Wallet is not loaded.');
    if (!_rpc.isConfigured) throw Exception('Not connected to an RPC endpoint.');
    if (!isAddressValid(destinationAddress)) {
      walletLog(LogLevel.warn, 'createTx: invalid address ${Redact.id(destinationAddress)}');
      throw Exception('Invalid Ethereum address.');
    }
    if (amountBaseUnits < BigInt.zero) {
      throw ArgumentError('Amount must not be negative.');
    }

    final from = _address!;

    // EIP-1559 (type-2) fees. Base fee, tip suggestion, nonce, and gas limit
    // are the same across priorities → fetched once and cached; only the tip
    // is re-scaled here.
    final ({BigInt baseFee, BigInt tipBase, int nonce, BigInt gasLimit}) inputs;
    try {
      inputs = await _resolveFeeInputs(from, destinationAddress);
    } catch (e) {
      walletLog(LogLevel.warn, 'createTx fee RPC failed: ${e.runtimeType}');
      rethrow;
    }
    final tip = _scaleTip(inputs.tipBase, priority);
    final maxFeePerGas = inputs.baseFee * BigInt.two + tip;
    final gasLimit = inputs.gasLimit;
    final maxFeeTotal = gasLimit * maxFeePerGas;

    final BigInt valueWei;
    if (isSweepAll) {
      valueWei = _balanceWei - maxFeeTotal;
      if (valueWei <= BigInt.zero) {
        walletLog(
          LogLevel.info,
          'sweep too low: balance ${Redact.amount(_balanceWei)} '
          '< fee ${Redact.amount(maxFeeTotal)}',
        );
        throw Exception('Unlocked funds too low');
      }
    } else {
      // The caller hands over exact base units.
      valueWei = amountBaseUnits;
      if (valueWei + maxFeeTotal > _balanceWei) {
        walletLog(
          LogLevel.info,
          'insufficient: value ${Redact.amount(valueWei)} + '
          'fee ${Redact.amount(maxFeeTotal)} > balance ${Redact.amount(_balanceWei)}',
        );
        throw Exception('Unlocked funds too low');
      }
    }

    // Offline build + sign (no network: nonce/gas/fees/chainId all supplied).
    final Uint8List signed;
    try {
      final credentials = await _credentials();
      final tx = Transaction(
        from: credentials.address,
        to: EthereumAddress.fromHex(destinationAddress),
        value: EtherAmount.inWei(valueWei),
        maxGas: gasLimit.toInt(),
        maxPriorityFeePerGas: EtherAmount.inWei(tip),
        maxFeePerGas: EtherAmount.inWei(maxFeePerGas),
        nonce: inputs.nonce,
      );
      signed = await Web3Client(
        _rpc.url!,
        OfflineSigningClient(),
      ).signTransaction(credentials, tx, chainId: _chainId);
      // Length only, never the payload or the destination.
      walletLog(LogLevel.info, 'createTx signed ok (${signed.length} bytes)');
    } catch (e) {
      walletLog(LogLevel.warn, 'eth build/sign failed: ${e.runtimeType}');
      rethrow;
    }

    // One conversion, used for both: the hash must be of the exact bytes that
    // get broadcast.
    final raw = _asType2(signed);

    return EthereumPendingTx(
      amountBaseUnits: valueWei,
      feeBaseUnits: maxFeeTotal,
      rawHex: '0x${bytesToHex(raw)}',
      txHash: '0x${bytesToHex(keccak256(raw))}',
      to: destinationAddress,
      chainId: _chainId,
      tokenContractAddress: ownTokenContract,
      nonce: inputs.nonce,
    );
  }

  /// Prepends the EIP-2718 type byte when `web3dart` left it off.
  ///
  /// web3dart returns the EIP-1559 body as a bare RLP list; a valid type-2
  /// transaction is `0x02 || rlp(...)`. Without the byte the node decodes it as
  /// a legacy transaction, which is a different payload and a different hash.
  static Uint8List _asType2(Uint8List signed) =>
      (signed.isNotEmpty && signed[0] >= 0xc0) ? Uint8List.fromList([0x02, ...signed]) : signed;

  @override
  Future<void> commitTx(PendingTransaction tx, String destinationAddress) async {
    if (tx is! EthereumPendingTx) {
      throw ArgumentError('EthereumChainWallet.commitTx requires an EthereumPendingTx');
    }
    // Only the asset that signed these bytes may broadcast them: every EVM wallet
    // shares this commitTx and RPC, so without this a DAI wallet would relay a
    // signed ETH transfer.
    if (tx.chainId != _chainId || tx.tokenContractAddress != ownTokenContract) {
      throw ArgumentError(
        'pending tx was built for a different wallet '
        '(chain ${tx.chainId} token ${Redact.id(tx.tokenContractAddress ?? 'native')}, '
        'this wallet is chain $_chainId token ${Redact.id(ownTokenContract ?? 'native')})',
      );
    }
    if (tx.to.toLowerCase() != destinationAddress.toLowerCase()) {
      throw ArgumentError('pending tx destination does not match the confirmed address');
    }

    final String hash;
    try {
      hash = await _rpc.sendRawTransaction(tx.rawHex);
    } on EthereumRpcException catch (e) {
      if (e.fromNode && _isAlreadyKnown(e.message)) {
        // Our exact bytes are already in the node's pool (a retry after a lost
        // first reply lands here). The transaction *is* in the network, so this
        // is success, not a failure: record it and advance the nonce.
        walletLog(LogLevel.info, 'broadcast: node already had the transaction');
        _recordOutgoing(tx, unresolved: false);
        _feeInputs = null;
        await _safePostBroadcastRefresh();
        return;
      }
      if (e.fromNode) {
        // The node refused it: nothing moved, the inputs and nonce are untouched,
        // so the cached fee inputs (nonce) are deliberately kept. (A retry after
        // a lost reply can arrive here as "nonce too low", which actually means
        // the first attempt is in the network; the unresolved record and the
        // app's "check history" message are what cover that case.)
        walletLog(LogLevel.warn, 'broadcast rejected by node');
        throw const BroadcastFailure(
          BroadcastOutcome.rejected,
          detail: 'the node refused the transaction',
        );
      }
      // The node gave no usable answer (malformed / non-JSON): treat as unknown.
      walletLog(LogLevel.warn, 'broadcast: no usable reply from node');
      await _recordUnknownAndRefresh(tx);
      throw const BroadcastFailure(BroadcastOutcome.unknown, detail: _lostReplyDetail);
    } on RequestNotSentException {
      // Nothing was transmitted (no connection, no Tor circuit): the tx did not go
      // out, the nonce is untouched, and there is nothing to record. An ordinary
      // connectivity failure — rethrow so the app shows it and the sheet stays open
      // for a safe retry.
      walletLog(LogLevel.warn, 'broadcast not sent: could not reach the node');
      rethrow;
    } catch (e) {
      if (e is BroadcastFailure) rethrow;
      // A transport failure: a dropped socket, a timeout, a refused channel. The
      // bytes may or may not have gone out, so this must not be guessed. Record
      // it unresolved, keep the cached nonce so a retry reuses this slot rather
      // than queueing a second payment behind it, and report unknown.
      walletLog(LogLevel.warn, 'broadcast transport failure: ${e.runtimeType}');
      await _recordUnknownAndRefresh(tx);
      throw const BroadcastFailure(BroadcastOutcome.unknown, detail: _lostReplyDetail);
    }

    // A hash came back. `tx.txHash` is keccak256 over the exact bytes broadcast,
    // so the node has no say in what this transaction is called. A disagreement
    // means it did not relay what we handed it; the tx in the mempool is not the
    // one we recorded, so it is unresolved rather than trusted.
    final agreed = hash.toLowerCase() == tx.txHash.toLowerCase();
    if (!agreed) {
      walletLog(
        LogLevel.warn,
        'broadcast returned a different tx hash than the one we signed '
        '(ours ${Redact.id(tx.txHash)}, theirs ${Redact.id(hash)})',
      );
    } else {
      walletLog(LogLevel.info, 'broadcast ok: ${Redact.id(hash)}');
    }
    _feeInputs = null; // nonce advanced; force a fresh fetch next time

    _recordOutgoing(tx, unresolved: !agreed);
    await _safePostBroadcastRefresh();

    if (!agreed) {
      throw const BroadcastFailure(
        BroadcastOutcome.unknown,
        detail: 'the node reported a different transaction hash than the one signed',
      );
    }
  }

  /// Records an outgoing send keyed on our own hash. [unresolved] marks a
  /// broadcast we never saw accepted (lost reply or hash mismatch), which
  /// [readTxHistory] surfaces as [TxStatus.unknown].
  void _recordOutgoing(EthereumPendingTx tx, {required bool unresolved}) {
    _txRecords[tx.txHash.toLowerCase()] = _EthTxRecord(
      hash: tx.txHash,
      direction: txDirectionOutgoing,
      to: tx.to,
      valueWei: tx.amountBaseUnits,
      feeWei: tx.feeBaseUnits,
      blockNumber: 0,
      status: -1,
      timestamp: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      broadcastUnresolved: unresolved,
      nonce: tx.nonce,
    );
  }

  /// Records a lost-reply broadcast *without* clearing [_feeInputs] — the nonce is
  /// kept so a retry reuses this transaction's slot instead of queueing a second,
  /// separate payment after it — then refreshes the history so the unresolved tx
  /// is visible.
  Future<void> _recordUnknownAndRefresh(EthereumPendingTx tx) async {
    _recordOutgoing(tx, unresolved: true);
    await _safePostBroadcastRefresh();
  }

  /// Post-broadcast sync, isolated so it can never turn a committed send into a
  /// thrown failure: the bytes are out and the record is written whatever a later
  /// refresh does. refresh and the history load are guarded separately so a dead
  /// connection (the common case on an unresolved broadcast) still surfaces the
  /// recorded transaction.
  Future<void> _safePostBroadcastRefresh() async {
    try {
      await refresh();
    } catch (e) {
      walletLog(LogLevel.warn, 'post-broadcast refresh failed: ${e.runtimeType}');
    }
    try {
      await loadTxHistory();
    } catch (e) {
      walletLog(LogLevel.warn, 'post-broadcast history load failed: ${e.runtimeType}');
    }
  }

  static const String _lostReplyDetail =
      'the broadcast reply was lost; the transaction may or may not be in the network';

  static bool _isAlreadyKnown(String message) {
    final m = message.toLowerCase();
    return m.contains('already known') ||
        m.contains('already exists') ||
        m.contains('alreadyknown') ||
        m.contains('known transaction');
  }

  // ----- Snapshot persistence -----

  @override
  Future<void> persistWalletSnapshot() async {
    await super.persistWalletSnapshot();
    // An empty list is written too once logs have been read: a reorganization
    // can take the last record away, and the cursor moves on past it.
    if (_txRecords.isEmpty && _historyCursor == null) return;
    try {
      // The records and how far the logs behind them were read, in one entry
      // and one write: whatever saves the cache saves a matching pair.
      final json = jsonEncode({
        'txs': [for (final r in _txRecords.values) r.toJson()],
        'log_cursor': ?_historyCursor,
      });
      cachePut('cachedEthTxs', json);
    } catch (e) {
      // Type only: a jsonEncode failure quotes the offending value, and the
      // value here is a transaction record.
      walletLog(LogLevel.warn, 'persist eth txs failed: ${e.runtimeType}');
    }
  }

  @override
  Future<void> loadPersistedSnapshot() async {
    await super.loadPersistedSnapshot();
    try {
      final raw = cacheGetString('cachedEthTxs');
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is Map<dynamic, dynamic> && decoded['log_cursor'] is int) {
        _historyCursor = decoded['log_cursor'] as int;
      }
      final txs = decoded is Map<dynamic, dynamic> ? decoded['txs'] : null;
      if (txs is! List<dynamic>) return;
      for (final t in txs) {
        if (t is! Map<dynamic, dynamic>) continue;
        final r = _EthTxRecord.fromJson(t.cast<String, dynamic>());
        if (r == null) continue;
        // A failed tx is a receipt verdict, so it always has a block. A "failed"
        // record with no block is impossible state — drop it on load.
        if (r.status == 0 && r.blockNumber == 0) continue;
        _txRecords[r.key] = r;
      }
    } catch (e) {
      // A FormatException from jsonDecode carries a snippet of its source.
      walletLog(LogLevel.warn, 'load eth txs failed: ${e.runtimeType}');
    }
  }
}

/// Locally-tracked EVM transaction (outgoing recorded at broadcast; incoming
/// added by the optional explorer). Mutable fields are updated when the receipt
/// resolves.
class _EthTxRecord {
  _EthTxRecord({
    String? key,
    required this.hash,
    required this.direction,
    required this.to,
    required this.valueWei,
    required this.feeWei,
    required this.blockNumber,
    required this.status,
    required this.timestamp,
    this.broadcastUnresolved = false,
    this.nonce,
    this.fromLog = false,
  }) : key = key ?? hash.toLowerCase();

  /// Where it sits in the wallet's records: the transaction hash, or for one
  /// of several transfers in a transaction, `hash:logIndex` (a token
  /// transfer) or `hash#index` (a contract's native transfer).
  final String key;

  /// Read from the chain's transfer logs; such a record goes when a recheck of
  /// its block no longer finds it (a reorganization).
  final bool fromLog;

  final String hash;
  final int direction;
  final String to;

  /// Account nonce this tx was signed at (outgoing only); null for incoming or
  /// records written before this field existed. Used to reconcile a lost-reply
  /// send once its nonce is mined by a different tx.
  final int? nonce;

  /// Base units: wei for a native transfer, raw token units for an ERC-20 one.
  final BigInt valueWei;

  /// Always wei; gas is paid in the native coin.
  BigInt feeWei;

  int blockNumber; // 0 = pending
  int status; // 1 success, 0 failed, -1 no receipt seen

  /// True when this wallet broadcast the transaction and never saw it accepted.
  ///
  /// Distinct from `status == -1`, which is the ordinary state of a send that
  /// simply has not been mined yet. Conflating the two reports "we do not know
  /// whether this went out" as an unremarkable pending transaction, which is
  /// the same false receipt the broadcast checks exist to prevent.
  bool broadcastUnresolved;

  /// Unix seconds; broadcast time, or block time from the explorer.
  final int timestamp;

  Map<String, dynamic> toJson() => {
    'hash': hash,
    'direction': direction,
    'to': to,
    'value_wei': valueWei.toString(),
    'fee_wei': feeWei.toString(),
    'block': blockNumber,
    'status': status,
    'ts': timestamp,
    // Omitted in the common case, so an older reader sees the same bytes.
    if (broadcastUnresolved) 'unresolved': true,
    if (nonce != null) 'nonce': nonce,
    if (key != hash.toLowerCase()) 'key': key,
    if (fromLog) 'log': true,
  };

  static _EthTxRecord? fromJson(Map<String, dynamic> j) {
    final hash = j['hash'] as String?;
    if (hash == null) return null;
    return _EthTxRecord(
      key: j['key'] as String?,
      hash: hash,
      direction: (j['direction'] as num?)?.toInt() ?? txDirectionOutgoing,
      to: j['to'] as String? ?? '',
      valueWei: BigInt.tryParse(j['value_wei'] as String? ?? '0') ?? BigInt.zero,
      feeWei: BigInt.tryParse(j['fee_wei'] as String? ?? '0') ?? BigInt.zero,
      blockNumber: (j['block'] as num?)?.toInt() ?? 0,
      status: (j['status'] as num?)?.toInt() ?? -1,
      timestamp: (j['ts'] as num?)?.toInt() ?? 0,
      broadcastUnresolved: j['unresolved'] == true,
      nonce: (j['nonce'] as num?)?.toInt(),
      fromLog: j['log'] == true,
    );
  }
}

/// The native coin's watch state ([EthereumChainWallet._watchChain]), kept in
/// the keystore.
class _NativeWatch {
  _NativeWatch({
    required this.block,
    required this.balance,
    required this.nonce,
    required this.seenBlock,
    required this.seenBalance,
    required this.seenNonce,
    this.sinceMs = 0,
    this.tries = 0,
  });

  _NativeWatch.at(int head, ({BigInt balance, int nonce}) account)
    : this(
        block: head,
        balance: account.balance,
        nonce: account.nonce,
        seenBlock: head,
        seenBalance: account.balance,
        seenNonce: account.nonce,
      );

  /// The last state the history explains.
  int block;
  BigInt balance;
  int nonce;

  /// The latest read.
  int seenBlock;
  BigInt seenBalance;
  int seenNonce;

  /// When the change still to explain was first seen (epoch ms), and the
  /// explorer tries since.
  int sinceMs;
  int tries;

  /// A transaction of ours was mined (here or from another device).
  bool get ownTransaction => seenNonce != nonce;

  BigInt get gain => seenBalance - balance;

  /// Something the history has to explain: a transaction of ours, or a balance
  /// that rose. A plain account's balance rises with its nonce unchanged only
  /// when it was paid.
  bool get unexplained => ownTransaction || gain > BigInt.zero;

  void see(int head, ({BigInt balance, int nonce}) account) {
    seenBlock = head;
    seenBalance = account.balance;
    seenNonce = account.nonce;
  }

  /// The latest read is explained (or nothing more can explain it): it is the
  /// new starting point.
  void settle() {
    block = seenBlock;
    balance = seenBalance;
    nonce = seenNonce;
    sinceMs = 0;
    tries = 0;
  }

  /// What is written. The blocks are left out of the comparison: they move on
  /// every refresh, and one written only with a balance or nonce change is
  /// still a sound starting point, since nothing was paid in between.
  String get persisted => '$balance|$nonce|$seenBalance|$seenNonce|$sinceMs|$tries';

  Map<String, Object> toJson() => {
    'block': block,
    'balance': '$balance',
    'nonce': nonce,
    'seen_block': seenBlock,
    'seen_balance': '$seenBalance',
    'seen_nonce': seenNonce,
    'since': sinceMs,
    'tries': tries,
  };

  Future<void> write(String key) => WalletSecrets.store.write(key, jsonEncode(toJson()));

  /// Null when there is none yet. A keystore that cannot be read throws, so
  /// the caller skips rather than starting over (a payment still being
  /// explained would be lost); an entry that does not decode is treated as
  /// none, since nothing better can be made of it.
  static Future<_NativeWatch?> read(String key) async {
    final raw = await WalletSecrets.store.read(key);
    if (raw == null || raw.isEmpty) return null;
    try {
      final j = jsonDecode(raw) as Map<String, dynamic>;
      return _NativeWatch(
        block: j['block'] as int,
        balance: BigInt.parse(j['balance'] as String),
        nonce: j['nonce'] as int,
        seenBlock: j['seen_block'] as int,
        seenBalance: BigInt.parse(j['seen_balance'] as String),
        seenNonce: j['seen_nonce'] as int,
        sinceMs: j['since'] as int? ?? 0,
        tries: j['tries'] as int? ?? 0,
      );
    } catch (_) {
      // Does not decode: start again from the next read, as on first sight.
      return null;
    }
  }
}
