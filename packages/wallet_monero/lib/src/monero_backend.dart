/// The FFI seam.
///
/// `MoneroWallet` reaches the native wallet library only through this
/// interface. That is the single change that makes the Monero layer testable:
/// with a real implementation every method needs the native library, a wallet
/// on disk and often a network, so the paths that have actually caused bugs (a
/// restore onto an existing wallet, a double open, a switch of mode) could only
/// be exercised by hand.
///
/// Two implementations: `OxideMoneroBackend` in wallet_monero_oxide (the real
/// calls, on monero-oxide) and `FakeMoneroBackend` (scriptable, records calls,
/// can be told to fail with a specific [WalletFileProblem] or `errorString`).
///
/// **The backend owns the files.** `MoneroWallet` passes one path, the same in
/// both modes, and the backend decides what it keeps there: a folder and what
/// is beside it, and the files of earlier versions, which it reads and never
/// writes to. What an open, a restore or a move of those files ends in is a
/// [WalletFileProblem], and the wallet decides on that alone, never on an
/// error's text. A call that has no wallet to ask ([walletErrorKind]) throws it
/// as a [WalletFileException].
///
/// The rest of the contract is much as wallet2's, and the oxide backend keeps
/// it where `MoneroWallet` relies on it: the wording of an error in sending or
/// in a recovery phrase ("Failed polyseed decode", "double spend", ...), and
/// the shape of background sync.
library;

import 'package:wallet_domain/wallet_domain.dart' show WalletFileException, WalletFileProblem;

import 'monero_migration.dart';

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

/// How handing a transaction to the server ended.
enum CommitOutcome {
  /// The server has it, by its word.
  taken,

  /// The server refused it, by its word. The backend has the next payment spend
  /// one of the same outputs, so that one of the two rules the other out; and if
  /// this one turns up after all, it says so before it builds another
  /// ([MoneroBackend.stoppedByRefusedSend]).
  refused,

  /// Nothing went out: there was no connection, or the wallet was locked.
  notSent,

  /// It went out and no answer came back: it may be in the network or not.
  unknown,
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
    this.isUnanswered = false,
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

  /// A send of this wallet's that no server is known to have: the answer was
  /// lost, or the app was closed before there was one.
  final bool isUnanswered;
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

/// The sync and balance figures, read together in one isolate hop.
class NativeWalletStats {
  const NativeWalletStats({
    required this.synchronized,
    required this.blockChainHeight,
    required this.balance,
    required this.unlockedBalance,
    required this.notSent,
  });

  final bool synchronized;
  final int blockChainHeight;
  final BigInt balance;
  final BigInt unlockedBalance;

  /// Coins that are the wallet's and that this backend cannot send: very old
  /// ones, and ones their sender locked. They are in neither balance.
  final BigInt notSent;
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

  /// The background copy gets a key of its own, and holds no spend key at all.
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

  /// What is at [path]: a wallet of this version, an earlier version's files,
  /// or nothing. Goes by the files' names, reads none of them and changes
  /// nothing, so it says nothing about whether the wallet opens. Throws
  /// [WalletFileProblem.io] when the system would not say.
  Future<MoneroWalletPresence> probeWallet(String path);

  /// Deletes everything the backend keeps, or an earlier version kept, for the
  /// wallet at [path], what was set aside included. The old files go first:
  /// the other way round, one cut short would find them at the next start and
  /// bring the wallet back. Closes the wallet if this process has it open.
  /// Throws when something could not be deleted.
  Future<void> deleteWallet(String path);

  /// Puts the wallet at [path] out of the way, where only [deleteWallet] finds
  /// it. Files of an earlier version stay where they are, and mean nothing once
  /// there is a wallet of this one.
  Future<void> setAsideWallet(String path);

  /// Moves the wallet at [path] over from an earlier version's files, which it
  /// only reads: they stay as they are, and cut short at any point the next
  /// call starts over. [manager]'s mode says whose file is asked first.
  /// [password] is the one the old files are under, and the new ones will be.
  /// Leaves nothing open.
  ///
  /// Throws [WalletFileException]: [WalletFileProblem.legacyUnreadable] when
  /// no old file opens and there is no [seed] to build the wallet from,
  /// [WalletFileProblem.mismatch] when [seed] is another wallet's.
  Future<MoneroMigrationReport> migrateWallet(
    NativeHandle manager, {
    required String path,
    required String password,
    required MoneroMigrationSeed? seed,
    required MoneroKnownState known,
    int networkType = 0,
  });

  /// The files under the wallet password, which a change of it re-encrypts:
  /// what the security-key upgrade copies first. Names them and reads none.
  List<String> passwordFiles(String path);

  bool addressValid(String address, int networkType);

  Future<String> managerErrorString(NativeHandle manager);

  Future<int> blockchainHeight(NativeHandle manager);

  /// Opens the wallet at [path] in [manager]'s mode: both modes open the same
  /// one, each with its own scan. Always returns a handle; [walletErrorKind]
  /// says whether it opened, and [openNotes] what an open that worked has to
  /// say.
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
  ///
  /// Without [replace] a wallet already there is left alone, and the answer is
  /// [WalletFileProblem.exists]. With it, that wallet is kept until the new one
  /// is whole and in its place.
  ///
  /// [bip39Root] is for a BIP39 phrase: the root of the wallet's files
  /// (`SeedPurpose.walletFiles`), as hex, which the 25 words cannot give. A
  /// wallet of 25 words has none to pass: the backend gives it a random one.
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
  });

  /// The polyseed factory; the path that makes a polyseed restore possible.
  ///
  /// [newWallet] is the most dangerous flag in this layer: it tells the backend
  /// the seed has no history, so the backend skips the rescan and ignores
  /// [restoreHeight]. Set it for a seed that *does* have history and the
  /// wallet comes up permanently empty, with no error.
  ///
  /// [replace] as in [recoveryWallet].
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
  });

  /// Drops the wallet and wipes its keys, whatever else is under way on it: those
  /// calls fail. A lock relies on it, since it cannot wait for a server.
  Future<bool> closeWallet(NativeHandle manager, NativeHandle wallet, {required bool store});

  // ----- Wallet -----

  /// Why this wallet did not open, or was not made; null when it was. A handle
  /// with a problem is good for asking about it and closing, and nothing else.
  Future<WalletFileProblem?> walletErrorKind(NativeHandle wallet);

  /// The last error's text, for the log and the user.
  Future<String> walletErrorString(NativeHandle wallet);

  /// What the open has to say though it worked.
  Future<Set<MoneroOpenNote>> openNotes(NativeHandle wallet);

  /// The move from an earlier version's files that made this wallet, as its
  /// own files record it; null for a wallet made by this version.
  Future<MoneroMigrationState?> migrationState(NativeHandle wallet);

  /// Records that the move is right: the totals agreed, or the user says so.
  Future<void> acceptMigration(NativeHandle wallet);

  /// Deletes the earlier version's files the wallet was made from, and has the
  /// wallet forget the move ([migrationState]): true when this call did. Does
  /// nothing, and answers false, when there is no move on record, or unless it is
  /// accepted, 30 days have passed, [appVersion] is not the version that made
  /// it, and the files are as they were when read. Files that were not used
  /// stay. With [now], neither the time nor the version is asked for: the
  /// typed password alone may open the old files, and security keys are about
  /// to take over from it.
  Future<bool> tidyLegacyFiles(NativeHandle wallet, {required String appVersion, bool now = false});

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

  /// Sync flag, scanned height, both balances and [NativeWalletStats.notSent]
  /// in one isolate hop.
  ///
  /// These are read together on every refresh cycle and two of them on
  /// every fast poll. Individually they are four `Isolate.run` spawns for four
  /// local reads; the reads are the cheap part.
  ///
  /// Deliberately excludes the daemon height, which is the one figure here that
  /// can cost a network round trip; see [daemonBlockChainHeight].
  Future<NativeWalletStats> walletStats(NativeHandle wallet, {int accountIndex = 0});

  // ----- Background sync (node mode only) -----

  /// Writes the view-only copy of the wallet that an unattended run scans
  /// with, and answers its key, or null for [MoneroBackgroundSyncType.off],
  /// which deletes the copy.
  ///
  /// With [MoneroBackgroundSyncType.customPassword] the copy holds the view
  /// key, the public spend key and **no spend key at all**, not an encrypted
  /// one. Its key opens that one file and says nothing about the wallet's
  /// password or any other file; the app keeps it in the keystore, and the main
  /// wallet can give it again ([backgroundKey]). Every [store] keeps the copy
  /// up to date.
  ///
  /// Throws when it failed. Two things about it are traps:
  ///
  /// - It is **not idempotent** for `customPassword`: calling it again replaces
  ///   the copy, discarding whatever it had scanned, and its key. Check
  ///   [getBackgroundSyncType] first.
  /// - It must never be called in LWS mode, which has no background sync: a
  ///   backend may answer there without doing anything, implying a protection
  ///   that is not there.
  Future<String?> setupBackgroundSync(
    NativeHandle wallet, {
    required MoneroBackgroundSyncType type,
    required String walletPassword,
  });

  /// The key [setupBackgroundSync] answered, from the open main wallet; null
  /// when there is no copy.
  Future<String?> backgroundKey(NativeHandle wallet);

  /// Opens the view-only copy of the wallet at [path] by its [key]: all an
  /// unattended run ever opens. [walletErrorKind] as for [openWallet];
  /// [WalletFileProblem.missing] when there is no copy.
  Future<NativeHandle> openBackgroundWallet({
    required String path,
    required String key,
    int networkType = 0,
  });

  /// What [setupBackgroundSync] last configured, as the wallet file records it.
  Future<MoneroBackgroundSyncType> getBackgroundSyncType(NativeHandle wallet);

  /// True when the open wallet *is* the background copy, i.e. it came from
  /// [openBackgroundWallet] and holds no spend key.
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

  /// Stops the scan [startRefresh] keeps going, and ends at once every other
  /// call of this wallet that waits for a server, a payment being built too,
  /// which then fail. Not a broadcast.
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

  /// An address to be paid to: the scan covers it from here on.
  Future<String> address(NativeHandle wallet, {int accountIndex = 0, int addressIndex = 0});

  /// The address that a payment in the history came to. Unlike [address], naming
  /// it need not make the wallet scan any further.
  Future<String> paidAddress(NativeHandle wallet, {int accountIndex = 0, int addressIndex = 0}) =>
      address(wallet, accountIndex: accountIndex, addressIndex: addressIndex);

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

  /// Why a build or a commit failed: a refused one's holds the server's reason.
  /// For people and the log. How a commit ended is its [CommitOutcome], and is
  /// not to be read out of this.
  Future<String> pendingTxErrorString(NativeHandle tx);

  /// Whether [tx] was not built because a send that was refused went out after
  /// all, and the user has not been told ([toldOfRefusedSends]).
  Future<bool> stoppedByRefusedSend(NativeHandle tx);

  /// The user has been told of the refused sends that went out after all: others
  /// are built again. Until then every build stops, after a restart too.
  Future<void> toldOfRefusedSends(NativeHandle wallet);

  /// The pending transaction's ids, available before it is committed. More
  /// than one when the backend split the payment into several transactions.
  Future<List<String>> pendingTxIds(NativeHandle tx);

  /// Hands the transaction to the server, and once more, the same one, if that
  /// did not work.
  Future<CommitOutcome> commitPendingTx(NativeHandle tx);

  /// Whether the server says it does not have the send [txid], neither waiting
  /// nor mined, and the wallet has the signed transaction to hand it over again.
  /// False when it cannot tell.
  Future<bool> serverLacksTx(NativeHandle wallet, String txid);

  /// Hands over the send [txid] again: the transaction signed then, and no
  /// other, so it cannot be paid twice. [CommitOutcome.taken], or
  /// [CommitOutcome.unknown] whatever the server says: the first attempt may
  /// have arrived.
  Future<CommitOutcome> resendTx(NativeHandle wallet, String txid);

  /// The secret key of a transaction this wallet built (`r` then any additional
  /// keys, hex), or empty. Ask only about a committed outgoing transaction: a
  /// backend may write a miss onto the wallet's error string, as wallet2's
  /// `getTxKey` does.
  Future<String> txKey(NativeHandle wallet, String txid);
}
