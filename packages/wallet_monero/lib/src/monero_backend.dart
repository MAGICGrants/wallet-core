/// The FFI seam.
///
/// `MoneroWallet` reaches the native wallet library only through this
/// interface. That is the single change that makes the Monero layer testable:
/// with a real implementation every method needs the native library, a wallet
/// file on disk and often a network, so the paths that have actually caused
/// bugs (a mode/file mismatch, a restore onto an existing file, a double open)
/// could only be exercised by hand.
///
/// Two implementations: `OxideMoneroBackend` in wallet_monero_oxide (the real
/// calls, on monero-oxide) and `FakeMoneroBackend` (scriptable, records calls,
/// can be told to fail with a specific `errorString`).
///
/// Much of the contract is wallet2's, and the oxide backend keeps it where
/// `MoneroWallet` relies on it: the error wording it matches on ("file already
/// exists", "Failed polyseed decode", "double spend", ...), the shape of
/// background sync, and the `<wallet>.background` name.
library;

/// Opaque handle to a native object.
///
/// Carries the id the native side hands out for the real backend and a
/// synthetic one for the fake, so nothing above this layer holds native state.
class NativeHandle {
  const NativeHandle(this.id);

  final int id;

  @override
  bool operator ==(Object other) => other is NativeHandle && other.id == id;

  @override
  int get hashCode => id.hashCode;

  @override
  String toString() => 'NativeHandle($id)';
}

/// One transaction as the backend reports it, before it becomes a `TxDetails`.
class NativeTxInfo {
  const NativeTxInfo({
    required this.direction,
    required this.hash,
    required this.amount,
    required this.fee,
    required this.timestamp,
    required this.blockHeight,
    required this.confirmations,
    required this.subaddrAccount,
    required this.subaddrIndex,
    required this.isPending,
    required this.isFailed,
    required this.paymentId,
    required this.txKey,
    this.destinations = const [],
  });

  final int direction;
  final String hash;

  /// Piconero. Never a double.
  final BigInt amount;
  final BigInt fee;

  final int timestamp;
  final int blockHeight;
  final int confirmations;
  final int subaddrAccount;
  final String subaddrIndex;

  /// Where an outgoing transaction paid, as `(address, piconero)` pairs.
  ///
  /// Recorded only for transactions this wallet sent itself: the backend writes
  /// the destinations down when it builds the transaction, and cannot recover
  /// them from the chain afterwards. So this is empty for an incoming
  /// transaction, and for an outgoing one that was sent from another device on
  /// the same seed.
  final List<({String address, BigInt amount})> destinations;
  final bool isPending;
  final bool isFailed;
  final String paymentId;

  /// Monero transaction secret key, for the sender to prove the payment to a
  /// third party. Empty for incoming transactions and for any this wallet did
  /// not create; the backend keeps the key only for transactions it signed.
  ///
  /// **Not the payment ID.** Both apps put this in `TxDetails.key` and Skylight
  /// shows it on the transaction screen for the user to copy; the relocation
  /// filled that field with `paymentId` instead, which proves nothing and is a
  /// linking identifier rather than a proof.
  final String txKey;
}

/// The four sync and balance figures, read together in one isolate hop.
class NativeWalletStats {
  const NativeWalletStats({
    required this.synchronized,
    required this.blockChainHeight,
    required this.balance,
    required this.unlockedBalance,
  });

  final bool synchronized;
  final int blockChainHeight;
  final BigInt balance;
  final BigInt unlockedBalance;
}

/// Which mode a manager opens and makes wallets for: a light-wallet server or
/// a full node.
///
/// A wallet object is bound to the mode of the manager that made it (its scan
/// state is that mode's, and [MoneroBackend.init] with the other mode's flag
/// fails), which is why switching modes needs a re-open rather than just a new
/// address.
enum MoneroManagerKind { lws, node }

/// wallet2's `BackgroundSyncType`, values included, which the backend keeps.
enum MoneroBackgroundSyncType {
  off(0),

  /// The background cache is encrypted with the wallet password. **Never set
  /// up here**: sharing the password is the whole thing this feature exists to
  /// avoid. A backend may still report it for a wallet whose mode has no
  /// background sync (lwsf reports it for every LWS wallet, whether or not
  /// anything was set up).
  reusePassword(1),

  /// The background copy gets its own password, and holds no spend key at all.
  /// This is the one we use.
  customPassword(2);

  const MoneroBackgroundSyncType(this.value);

  final int value;

  static MoneroBackgroundSyncType fromValue(int value) =>
      values.firstWhere((t) => t.value == value, orElse: () => off);
}

abstract class MoneroBackend {
  const MoneroBackend();

  /// Wallets whose balance, history, heights or connection state changed, as
  /// the native side notices it: a push from a light-wallet server, the end of
  /// a sync. [MoneroWallet] reads itself when its handle appears here, so what
  /// arrives shows at once rather than on its next timer. A backend that
  /// cannot tell returns an empty stream, and the timers still apply.
  Stream<NativeHandle> walletChanges() => const Stream.empty();

  // ----- Manager -----

  Future<NativeHandle> getWalletManager(MoneroManagerKind kind);

  /// Whether [path] holds a wallet, by the backend's own rule: a file there in
  /// its format, not merely a file of that name.
  Future<bool> walletExists(NativeHandle manager, String path);

  /// Every file the backend may keep for the wallet at [path], background copy
  /// ([setupBackgroundSync]) included, as paths whether or not they exist:
  /// what has to go for nothing of the wallet to be left behind.
  ///
  /// Synchronous and pure: it names files and reads none.
  List<String> walletFiles(String path);

  bool addressValid(String address, int networkType);

  Future<String> managerErrorString(NativeHandle manager);

  Future<int> blockchainHeight(NativeHandle manager);

  Future<NativeHandle> openWallet(
    NativeHandle manager, {
    required String path,
    required String password,
    int networkType = 0,
  });

  /// A light-wallet session from the primary [address] and its private
  /// [viewKey] alone: no spend key, no file, nothing stored. An unattended run
  /// uses it to follow the server (and its feed, where it has one) and read
  /// incoming payments without the wallet password. Without the spend key a
  /// key image cannot be checked, so a transaction that may spend one of this
  /// wallet's outputs reads as outgoing.
  ///
  /// Null when the backend has no such session; the caller then asks the
  /// server itself. Errors read through [walletErrorString], as for
  /// [openWallet].
  Future<NativeHandle?> openLwsViewOnly({
    required String address,
    required String viewKey,
    int networkType = 0,
  }) async => null;

  /// The word-list factory: 25-word legacy, or a BIP39 phrase already converted
  /// to one.
  ///
  /// [networkType] defaults to mainnet, which is what the apps ship. It is
  /// parameterised so a test wallet can be built on stagenet from a seed
  /// committed in the clear, matching the polyseed factory below.
  Future<NativeHandle> recoveryWallet(
    NativeHandle manager, {
    required String mnemonic,
    required String seedOffset,
    required int restoreHeight,
    required String password,
    required String path,
    int networkType = 0,
  });

  /// The polyseed factory; the path that makes a polyseed restore possible.
  ///
  /// [newWallet] is the most dangerous flag in this layer: it tells the backend
  /// the seed has no history, so the backend skips the rescan and ignores
  /// [restoreHeight]. Set it for a seed that *does* have history and the
  /// wallet comes up permanently empty, with no error.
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
  });

  Future<bool> closeWallet(NativeHandle manager, NativeHandle wallet, {required bool store});

  // ----- Wallet -----

  Future<String> walletErrorString(NativeHandle wallet);
  Future<int> walletStatus(NativeHandle wallet);

  Future<void> init(
    NativeHandle wallet, {
    required String daemonAddress,
    required String proxyAddress,
    required bool useSsl,
    required bool lightWallet,
  });

  /// Whether the wallet reached the server (for LWS: logged in). When false,
  /// [walletErrorString] gives the reason, if the backend recorded one.
  Future<bool> connectToDaemon(NativeHandle wallet);
  Future<int> connected(NativeHandle wallet);
  Future<bool> synchronized(NativeHandle wallet);

  Future<int> blockChainHeight(NativeHandle wallet);
  Future<int> daemonBlockChainHeight(NativeHandle wallet);

  /// Sync flag, scanned height and both balances in one isolate hop.
  ///
  /// These four are read together on every refresh cycle and two of them on
  /// every fast poll. Individually they are four `Isolate.run` spawns for four
  /// local reads; the reads are the cheap part.
  ///
  /// Deliberately excludes the daemon height, which is the one figure here that
  /// can cost a network round trip; see [daemonBlockChainHeight].
  Future<NativeWalletStats> walletStats(NativeHandle wallet, {int accountIndex = 0});

  // ----- Background sync (node mode only) -----

  /// Writes the view-only background copy beside the main wallet.
  ///
  /// With [MoneroBackgroundSyncType.customPassword] this writes
  /// `<path>.background` (wallet2's name for it, which the backend keeps),
  /// encrypted under [backgroundCachePassword] and holding the view key, the
  /// public spend key and **no spend key at all**, not an encrypted one. The
  /// main wallet records the copy's key, so every [store] keeps the copy up to
  /// date. [MoneroBackgroundSyncType.off] deletes the copy and that record.
  ///
  /// Three things about it are traps:
  ///
  /// - It fails (false, the reason in [walletErrorString]) if [walletPassword]
  ///   equals [backgroundCachePassword].
  /// - It is **not idempotent** for `customPassword`. As with wallet2, which
  ///   short-circuits a no-change call for the other two types and never for
  ///   this one, calling it again replaces the copy, discarding whatever it
  ///   had scanned. Check [getBackgroundSyncType] first.
  /// - It must never be called in LWS mode, which has no background sync: a
  ///   backend may answer there without doing anything (lwsf does), implying a
  ///   protection that is not there.
  Future<bool> setupBackgroundSync(
    NativeHandle wallet, {
    required MoneroBackgroundSyncType type,
    required String walletPassword,
    required String backgroundCachePassword,
  });

  /// What [setupBackgroundSync] last configured, as the wallet file records it.
  Future<MoneroBackgroundSyncType> getBackgroundSyncType(NativeHandle wallet);

  /// True when the open wallet *is* the background copy, i.e. it was opened
  /// from `<path>.background` and holds no spend key.
  ///
  /// Used as a post-open assertion rather than a branch: a background run that
  /// believes it opened the view-only file and did not has silently taken the
  /// spend key into a process with no user present.
  Future<bool> isBackgroundWallet(NativeHandle wallet);

  /// Puts the open main wallet into background mode, in this process, as
  /// wallet2's does: it stores the wallet, wipes the spend key and the main
  /// file's key from memory, and keeps scanning with the view key, saving what
  /// it finds to the background copy. True when it succeeded.
  ///
  /// Needs [setupBackgroundSync] with [MoneroBackgroundSyncType.customPassword]
  /// first. Never on a background wallet ([isBackgroundWallet]), which is
  /// always in this mode, and never in LWS mode, which has no background sync.
  Future<bool> startBackgroundSync(NativeHandle wallet);

  /// Leaves background mode: checks [walletPassword], reloads the wallet from
  /// disk and merges in what the view key found meanwhile (no rescan). True
  /// when it succeeded; on false the wallet is still in background mode,
  /// holding no spend key.
  Future<bool> stopBackgroundSync(NativeHandle wallet, {required String walletPassword});

  /// One sync, waiting for one already under way; true when it succeeded. It
  /// sets [walletErrorString] from the outcome, empty when it succeeded. For
  /// LWS a success means the server answered, which the wallet uses as its
  /// connection state.
  Future<bool> refresh(NativeHandle wallet);
  Future<void> startRefresh(NativeHandle wallet);
  Future<void> pauseRefresh(NativeHandle wallet);
  Future<void> setAutoRefreshInterval(NativeHandle wallet, int millis);

  Future<bool> store(NativeHandle wallet);

  /// Re-encrypts the wallet under [password]; false, with the reason in
  /// [walletErrorString], when it could not. A backend may write the file
  /// under the new password at once (the oxide backend does) or only at the
  /// next [store], so a caller stores after it.
  Future<bool> setPassword(NativeHandle wallet, String password);

  /// A string the app keeps inside the wallet file, or empty when there is
  /// none. Saved with the file by [store].
  Future<String> cacheAttribute(NativeHandle wallet, String key);
  Future<bool> setCacheAttribute(NativeHandle wallet, String key, String value);

  Future<BigInt> balance(NativeHandle wallet, {int accountIndex = 0});
  Future<BigInt> unlockedBalance(NativeHandle wallet, {int accountIndex = 0});

  Future<String> address(NativeHandle wallet, {int accountIndex = 0, int addressIndex = 0});

  Future<String> seed(NativeHandle wallet, {String seedOffset = ''});
  Future<String> getPolyseed(NativeHandle wallet, {String passphrase = ''});

  /// Private view key.
  ///
  /// Needed by the LWS subaddress probe, which is the only thing in this layer
  /// that sends it anywhere: `upsert_subaddrs` asks the light-wallet server to
  /// provision a subaddress, and the server needs the view key to scan for it.
  /// Never log this, not truncated, not hashed.
  Future<String> secretViewKey(NativeHandle wallet);

  /// Key export for the "secret keys" screen. Highly sensitive; never log.
  ///
  /// A wallet that holds no spend key (a background wallet, or one in
  /// background mode) answers with no key: empty, or the all-zero key, which
  /// is wallet2's answer.
  Future<String> secretSpendKey(NativeHandle wallet);
  Future<String> publicViewKey(NativeHandle wallet);
  Future<String> publicSpendKey(NativeHandle wallet);

  Future<int> getRefreshFromBlockHeight(NativeHandle wallet);
  Future<void> setRefreshFromBlockHeight(NativeHandle wallet, int height);

  /// Makes the PEM file at [path] the only trust store for the wallet's TLS
  /// connection to its server (LWS or node), from the next [init]. False when
  /// the backend cannot take it.
  Future<bool> setCaFilePath(NativeHandle wallet, String path);

  /// The fee a transaction paying [amounts] to [destinations] would carry at
  /// [priority], chosen as [createTransaction] would choose it.
  ///
  /// Throws when there is no estimate, with the reason in the error (no
  /// connection, no fee rate from the server, too little unlocked balance).
  /// Null is no estimate and no reason given for it.
  Future<BigInt?> estimateTransactionFee(
    NativeHandle wallet, {
    required List<String> destinations,
    required List<BigInt> amounts,
    int priority = 0,
  });

  // ----- Transactions -----

  Future<NativeHandle> history(NativeHandle wallet);
  Future<void> historyRefresh(NativeHandle history);

  /// Reads the whole transaction list in **one** isolate hop.
  ///
  /// Not a count followed by one call per index: that shape costs N isolate
  /// spawns and N transaction-key lookups per read, on the 20-second refresh
  /// cycle, forever, and it is the ×N multiplier rather than the per-hop cost
  /// that matters.
  ///
  /// [wallet] is needed alongside [history] because the transaction key comes
  /// off the wallet, not off the history entry.
  ///
  /// [knownTxKeys] maps transaction hash to an already-known key, so a key is
  /// fetched once per transaction over the wallet's life instead of once per
  /// read. [withTxKeys] false skips the lookup altogether, which is **required**
  /// for a wallet with no spend key (a background wallet, or one in background
  /// mode): a backend may refuse the lookup there and leave the refusal on the
  /// wallet's error string for every transaction it is asked about, as
  /// wallet2's `getTxKey` does.
  Future<List<NativeTxInfo>> historyTransactions(
    NativeHandle wallet,
    NativeHandle history, {
    Map<String, String> knownTxKeys = const {},
    bool withTxKeys = true,
  });

  Future<NativeHandle> createTransaction(
    NativeHandle wallet, {
    required List<String> destinations,
    required List<BigInt> amounts,
    required bool isSweepAll,
    required int mixinCount,
    int priority = 0,
    int subaddrAccount = 0,
  });

  Future<BigInt> pendingTxAmount(NativeHandle tx);
  Future<BigInt> pendingTxFee(NativeHandle tx);
  Future<int> pendingTxStatus(NativeHandle tx);
  Future<String> pendingTxErrorString(NativeHandle tx);

  /// The pending transaction's ids, available before it is committed. More
  /// than one when the backend split the payment into several transactions.
  Future<List<String>> pendingTxIds(NativeHandle tx);

  Future<bool> commitPendingTx(NativeHandle tx);

  /// The secret key of a transaction this wallet built (`r` then any additional
  /// keys, hex), or empty. Ask only about a committed outgoing transaction: a
  /// backend may write a miss onto the wallet's error string, as wallet2's
  /// `getTxKey` does.
  Future<String> txKey(NativeHandle wallet, String txid);
}
