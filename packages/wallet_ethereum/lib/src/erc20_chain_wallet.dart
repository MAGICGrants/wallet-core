part of 'ethereum_chain_wallet.dart';

/// An ERC-20 token on an EVM chain.
///
/// Shares the parent chain coin's address (same derivation) and connection (its
/// RPC + explorer), so it has no setup of its own. Balance comes from
/// `balanceOf`, sends are a `transfer(to,amount)` call to the token contract,
/// and the **fee is paid in the chain's native coin, not the token**, which is
/// why `feeCoinSymbol`, `feeDecimals`, `feeIconAsset` and `feeBaseUnitDecimals`
/// all diverge from the amount's here.
class Erc20ChainWallet extends EthereumChainWallet {
  Erc20ChainWallet({
    required super.chainId,
    required super.coinSymbol,
    required super.blockchainName,
    required this._assetName,
    required super.iconAsset,
    required super.isTestnet,
    required this.tokenContractAddress,
    required this.tokenDecimals,
    required this.parentCoinSymbol,
    this._displayDecimals = 6,
    this._displaySmallerDigits = 2,
    super.rpc,
    super.explorer,
  }) : super(connectionAddressExample: '');

  final String tokenContractAddress;
  final int tokenDecimals;
  final String parentCoinSymbol;

  @override
  String? get ownTokenContract => tokenContractAddress;
  final String _assetName;
  final int _displayDecimals;
  final int _displaySmallerDigits;

  BigInt _tokenBalanceRaw = BigInt.zero;

  // ----- Metadata / connection reuse -----

  /// A token's asset name always differs from its chain's: Dai on Ethereum.
  @override
  String get assetName => _assetName;

  @override
  int get decimals => _displayDecimals;
  @override
  int get smallerDigits => _displaySmallerDigits;

  @override
  String get feeCoinSymbol => parentCoinSymbol;
  @override
  int get feeDecimals => 10; // native ETH display precision
  @override
  String get feeIconAsset =>
      isTestnet ? 'assets/icons/ethereum_sepolia.svg' : 'assets/icons/ethereum.svg';

  /// The amount is in token units; the fee is in wei. This is the case the
  /// getter exists for; see `CryptoWallet.feeBaseUnitDecimals`.
  @override
  int get feeBaseUnitDecimals => EthereumChainWallet.weiDecimals;

  // The token has its own RPC/explorer setup screens (like any coin), but the
  // config is shared with the parent chain coin's namespace, so setting it from
  // either the token or the parent works and never needs entering twice.
  @override
  String get connectionPrefSymbol => parentCoinSymbol;

  @override
  BigInt get fallbackGasLimit => BigInt.from(100000);

  // ----- Balance -----

  // ----- Watching the chain -----
  //
  // Incoming and outgoing transfers come from the token's own `Transfer`
  // events, read with `eth_getLogs` from a cursor onward, together with the
  // balance at the latest block in the same batched request. That is exact
  // (every transfer, two in one transaction included) and needs no explorer;
  // the explorer only fills in history from before the wallet first read the
  // chain, once a session, or stands in when the node will not serve logs. A
  // few blocks before the cursor are read again each time, so a transfer a
  // reorganization moved or dropped is corrected.
  //
  // Two cursors, because two things depend on where reading stopped:
  //  - What the history holds ([EthereumChainWallet._historyCursor]): saved in
  //    the same entry of the encrypted cache as the records themselves, in one
  //    write, so whatever saves the cache saves a matching pair. Only a session
  //    with the password can save it.
  //  - Where the next run starts: in the keystore ([_TokenWatch]), which an
  //    unattended run can read and write. Such a run cannot save what it
  //    reads, so it never moves the history's cursor; the next session with
  //    the password reads those blocks again into its history (announcing
  //    nothing twice: announcements are kept by hash).

  /// Blocks before the cursor read again each time.
  static const _recheckBlocks = 3;

  /// Widest range asked for at once; providers commonly allow 10,000 blocks.
  /// Narrowed when a node refuses it as too wide, and widened again after
  /// [_rangeRetryAfter].
  static const _widestRange = 10000;
  static const _rangeRetryAfter = Duration(days: 1);

  /// Ranges one refresh reads at most while catching up; the rest waits for
  /// the next.
  static const _rangesPerRefresh = 20;

  /// How long a node that serves no logs is left before it is asked again, and
  /// how many refreshes in a row must find it refusing a single block first.
  static const _logsRetryAfter = Duration(days: 1);
  static const _refusalsBeforeGivingUp = 2;

  /// How often the keystore copy of the cursor is brought up to date when
  /// nothing else changed. A copy a few minutes behind only means a few
  /// minutes of blocks read again.
  static const _cursorWriteEvery = Duration(minutes: 5);

  String get _watchKey => prefKey('tokenWatch');

  /// The watch state, read from the keystore once per open ([_forgetWatchState]).
  _TokenWatch? _tokenWatch;
  int _tokenWatchWrittenAt = 0;

  @override
  void _forgetWatchState() {
    super._forgetWatchState();
    _tokenWatch = null;
  }

  @override
  Future<void> _watchChain(int head, ({BigInt balance, int nonce}) account) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    // An unreadable keystore throws here, and the refresh skips the watch: it
    // must not start again from the head and skip what lies between.
    final w = _tokenWatch ??= await _TokenWatch.read(_watchKey) ?? _TokenWatch(start: head);
    final before = w.persisted;
    final cursorBefore = w.cursor;
    var found = false;
    try {
      if (w.refusedAt != null && now - w.refusedAt! < _logsRetryAfter.inMilliseconds) {
        return await _watchWithoutLogs();
      }
      w.refusedAt = null;
      if (w.rangeAt != null && now - w.rangeAt! > _rangeRetryAfter.inMilliseconds) {
        w.range = _widestRange;
        w.rangeAt = null;
      }

      // A session that saves history reads on from what the history holds
      // (from the first block read, when it holds nothing from the logs yet);
      // a run that cannot save it, from where the last run stopped.
      final cursor = cacheWritable ? _historyCursor : w.cursor;
      var from = cursor == null ? w.start : cursor - _recheckBlocks + 1;
      if (from < w.start) from = w.start;

      var reachedHead = false;
      var narrowed = false;
      for (var read = 0; from <= head && read < _rangesPerRefresh; read++) {
        final to = from + w.range - 1 < head ? from + w.range - 1 : head;
        final state = await _rpc.tokenAt(
          token: tokenContractAddress,
          address: _address!,
          block: to,
          fromBlock: from,
          withBalance: to == head,
        );
        if (to == head && state.balance != null) {
          _tokenBalanceRaw = state.balance!;
          reachedHead = true;
        }
        final logs = state.logs;
        if (logs == null) {
          reachedHead = false;
          final error = state.logsError;
          if (!isRangeRefusal(error)) {
            // A rate limit, a timeout, anything else: the same range next time.
            walletLog(LogLevel.warn, 'token logs failed: ${error.runtimeType}');
            break;
          }
          final asked = to - from + 1;
          if (asked > 1 && !narrowed) {
            // Too wide for this node: a tenth of what was asked, once a
            // refresh, and remembered for a while.
            w.range = asked ~/ 10 < 1 ? 1 : asked ~/ 10;
            w.rangeAt = now;
            narrowed = true;
            read--;
            continue;
          }
          if (asked == 1 && ++w.refusals >= _refusalsBeforeGivingUp) {
            // Not even one block, on more than one refresh: the node serves
            // no logs. The cursor stays, so nothing is skipped when logs are
            // tried again.
            walletLog(LogLevel.warn, 'the node serves no token logs; using the explorer');
            w.refusedAt = now;
            w.refusals = 0;
            return await _watchWithoutLogs();
          }
          break;
        }
        w.refusals = 0;
        found = found || logs.isNotEmpty;
        _applyLogs(logs, from: from, to: to, head: head);
        if (w.cursor == null || to > w.cursor!) w.cursor = to;
        if (cacheWritable) _historyCursor = to;
        from = to + 1;
      }
      // Still catching up, or the logs failed: the balance anyway, at the
      // latest block.
      if (!reachedHead) await _readBalance();
    } finally {
      // The keystore is written when the state's shape changed, when transfers
      // arrived, and otherwise every few minutes as the cursor moves on.
      final shapeChanged = w.persisted != before;
      final cursorDue =
          w.cursor != cursorBefore &&
          (found || now - _tokenWatchWrittenAt >= _cursorWriteEvery.inMilliseconds);
      if (shapeChanged || cursorDue) {
        await w.write(_watchKey);
        _tokenWatchWrittenAt = now;
      }
    }
  }

  /// A node's answer that the block range (or the number of results in it) is
  /// more than it serves, as opposed to a rate limit or any other refusal,
  /// which must not narrow the range. Providers word it differently: "query
  /// returned more than 10000 results", "eth_getLogs is limited to a 10,000
  /// range", "block range is too wide", "exceed maximum block range: 1000",
  /// "Log response size exceeded".
  @visibleForTesting
  static bool isRangeRefusal(Object? error) {
    if (error is! EthereumRpcException || !error.fromNode) return false;
    final m = error.message.toLowerCase();
    if (RegExp(r'rate|too many requests|request count|per second|capacity|throttl|credits|daily')
        .hasMatch(m)) {
      return false;
    }
    return RegExp(
      r'range|more than [\d,]+ (results|blocks|logs)|too many (results|blocks|logs)|response size',
    ).hasMatch(m);
  }

  Future<void> _readBalance() async {
    try {
      final hex = await _rpc.ethCall(tokenContractAddress, erc20BalanceOfData(_address!));
      _tokenBalanceRaw = parseHexQuantity(hex);
    } catch (e) {
      walletLog(LogLevel.warn, 'token balanceOf failed: ${e.runtimeType}');
    }
  }

  /// A node that serves no logs: the balance alone from it, and the history
  /// from the explorer on every refresh, as before logs were read.
  Future<void> _watchWithoutLogs() async {
    await _readBalance();
    await _fetchExplorer();
  }

  /// Records [logs], all of `from..to`, and notes which of our sends they show
  /// as made. One recorded from these blocks before and missing now was dropped
  /// by a reorganization.
  void _applyLogs(
    List<EthTransferLog> logs, {
    required int from,
    required int to,
    required int head,
  }) {
    final me = _address!.toLowerCase();
    final present = {for (final l in logs) l.key};
    _txRecords.removeWhere(
      (key, r) =>
          r.fromLog && r.blockNumber >= from && r.blockNumber <= to && !present.contains(key),
    );
    final made = {
      for (final l in logs)
        if (l.from == me) l.txHash.toLowerCase(),
    };
    for (final r in _txRecords.values) {
      final at = r.loggedAt;
      if (at != null && at >= from && at <= to && !made.contains(r.key)) r.loggedAt = null;
    }
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    for (final l in logs) {
      // Address-poisoning spam; the wallet never sends 0.
      if (l.value == BigInt.zero) continue;
      // Our own send, recorded at broadcast, already stands for its transfer.
      if (_txRecords[l.txHash.toLowerCase()] case final own?) {
        if (l.from == me) own.loggedAt = l.blockNumber;
        _noteListed(l.txHash);
        continue;
      }
      final incoming = l.to == me && l.from != me;
      _txRecords[l.key] = _EthTxRecord(
        key: l.key,
        hash: l.txHash,
        direction: incoming ? txDirectionIncoming : txDirectionOutgoing,
        to: incoming ? l.from : l.to,
        valueWei: l.value,
        feeWei: BigInt.zero,
        blockNumber: l.blockNumber,
        status: 1,
        // A node that does not say when the block was made: about when, from
        // the block time.
        timestamp: l.timestamp ?? now - (head - l.blockNumber) * averageBlockTime.inSeconds,
        fromLog: true,
      );
    }
  }

  @override
  void _forgetWallet() {
    super._forgetWallet();
    _tokenBalanceRaw = BigInt.zero;
  }

  @override
  Future<void> deleteFiles() async {
    await super.deleteFiles();
    await WalletSecrets.store.delete(_watchKey);
  }

  @override
  Future<void> loadTotalBalance() async {
    if (!_connected) return;
    setTotalBalanceBaseUnits(_tokenBalanceRaw);
  }

  @override
  Future<void> loadUnlockedBalance() async {
    if (!_connected) return;
    setUnlockedBalanceBaseUnits(_tokenBalanceRaw);
  }

  @override
  int get baseUnitDecimals => tokenDecimals;

  // ----- History -----

  @override
  Future<List<ExplorerTx>> fetchExplorerTransfers(int? socksPort) => _explorer.fetchTokenTransfers(
    explorerAddress,
    _address!,
    tokenContractAddress,
    socksPort: socksPort,
  );

  // ----- Send -----

  @override
  Future<PendingTransaction> createTx(
    String destinationAddress,
    BigInt amountBaseUnits,
    bool isSweepAll, {
    int priority = 0,
  }) async {
    final since = locks;
    await waitForSpendKeys();
    if (_mnemonic == null || _address == null) throw Exception('Wallet is not loaded.');
    if (!_rpc.isConfigured) throw Exception('Not connected to an RPC endpoint.');
    if (!isAddressValid(destinationAddress)) throw Exception('Invalid Ethereum address.');
    final from = _address!;

    // Exact token units.
    final rawAmount = isSweepAll ? _tokenBalanceRaw : amountBaseUnits;
    if (rawAmount <= BigInt.zero || rawAmount > _tokenBalanceRaw) {
      throw Exception('Unlocked funds too low');
    }

    // EIP-1559 (type-2) call to the token contract: value 0, transfer in data.
    final dataHex = erc20TransferData(destinationAddress, rawAmount);
    final fees = await _resolveFees(from, tokenContractAddress, priority, data: dataHex);
    final maxFeeTotal = fees.gasLimit * fees.maxFeePerGas;
    // Gas is paid in the native coin, separate from the token balance; a wallet
    // full of tokens and empty of ETH cannot send.
    if (maxFeeTotal > _balanceWei) {
      walletLog(
        LogLevel.info,
        'insufficient gas: fee ${Redact.amount(maxFeeTotal)} > '
        'native ${Redact.amount(_balanceWei)}',
      );
      throw Exception('Insufficient gas funds');
    }

    final Uint8List signed;
    try {
      final credentials = await _credentials(since);
      final tx = Transaction(
        from: credentials.address,
        to: EthereumAddress.fromHex(tokenContractAddress),
        value: EtherAmount.zero(),
        maxGas: fees.gasLimit.toInt(),
        maxPriorityFeePerGas: EtherAmount.inWei(fees.tip),
        maxFeePerGas: EtherAmount.inWei(fees.maxFeePerGas),
        nonce: fees.nonce,
        data: hexToBytes(dataHex),
      );
      signed = await Web3Client(
        _rpc.url!,
        OfflineSigningClient(),
      ).signTransaction(credentials, tx, chainId: chainId);
      checkNotLocked(since);
    } catch (e) {
      walletLog(LogLevel.warn, 'erc20 build/sign failed: ${e.runtimeType}');
      rethrow;
    }

    final raw = EthereumChainWallet._asType2(signed);

    return EthereumPendingTx(
      // Token units; the fee stays in wei. readTxHistory carries both through
      // unscaled and the app renders each with its own decimals.
      amountBaseUnits: rawAmount,
      feeBaseUnits: maxFeeTotal,
      rawHex: '0x${bytesToHex(raw)}',
      txHash: '0x${bytesToHex(keccak256(raw))}',
      to: destinationAddress,
      chainId: chainId,
      tokenContractAddress: ownTokenContract,
      nonce: fees.nonce,
      tipPerGas: fees.tip,
      maxFeePerGas: fees.maxFeePerGas,
    );
  }
}

/// A token's watch state ([Erc20ChainWallet._watchChain]), kept in the keystore
/// so that every isolate reads the current one: shared preferences are cached
/// per isolate and never reloaded here.
class _TokenWatch {
  _TokenWatch({
    required this.start,
    this.cursor,
    this.range = Erc20ChainWallet._widestRange,
    this.rangeAt,
    this.refusedAt,
    this.refusals = 0,
  });

  /// The first block read; before it, history is the explorer's.
  final int start;

  /// The last block read, by anyone.
  int? cursor;

  /// The widest range the node takes, and since when (epoch ms) it has been
  /// narrower than the widest.
  int range;
  int? rangeAt;

  /// When the node last refused logs altogether (epoch ms), and the refreshes
  /// in a row on which it refused a single block.
  int? refusedAt;
  int refusals;

  /// What is compared to decide on a write; the cursor is left out, since it
  /// moves with every block ([Erc20ChainWallet._cursorWriteEvery]).
  String get persisted => '$start|$range|$rangeAt|$refusedAt|$refusals';

  Future<void> write(String key) => WalletSecrets.store.write(
    key,
    jsonEncode({
      'start': start,
      'cursor': ?cursor,
      'range': range,
      'range_at': ?rangeAt,
      'refused_at': ?refusedAt,
      if (refusals > 0) 'refusals': refusals,
    }),
  );

  /// Null when there is none yet. A keystore that cannot be read throws, so
  /// the caller skips rather than starting over; an entry that does not
  /// decode is treated as none, since nothing better can be made of it.
  static Future<_TokenWatch?> read(String key) async {
    final raw = await WalletSecrets.store.read(key);
    if (raw == null || raw.isEmpty) return null;
    try {
      final j = jsonDecode(raw) as Map<String, dynamic>;
      return _TokenWatch(
        start: j['start'] as int,
        cursor: j['cursor'] as int?,
        range: j['range'] as int? ?? Erc20ChainWallet._widestRange,
        rangeAt: j['range_at'] as int?,
        refusedAt: j['refused_at'] as int?,
        refusals: j['refusals'] as int? ?? 0,
      );
    } catch (_) {
      return null;
    }
  }
}
