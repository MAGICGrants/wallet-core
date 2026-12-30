/// What passes between the wallet and the backend when a wallet moves over from
/// the files an earlier version of the app kept ([MoneroBackend.migrateWallet]).
/// Amounts are in piconero.
library;

/// What is at a wallet's path ([MoneroBackend.probeWallet]).
enum MoneroWalletPresence {
  none('none'),

  /// A wallet in this version's files.
  current('current'),

  /// Files of an earlier version, and none of this one's.
  legacy('legacy');

  const MoneroWalletPresence(this.word);

  final String word;
}

/// Something an open that worked has to say ([MoneroBackend.openNotes]).
enum MoneroOpenNote {
  /// The newest record of sends and notes was damaged; the one before it was
  /// used, so what the last save changed is lost.
  recordsPrevious('records_previous'),

  /// No record of sends and notes could be read: it starts empty, and the
  /// damaged files are kept.
  recordsLost('records_lost'),

  /// The scan was damaged or missing, and is done again.
  scanLost('scan_lost'),

  /// A light wallet no server has answered yet, as after the move from an
  /// earlier version's files: what it says of its balance means nothing.
  neverSynced('never_synced');

  const MoneroOpenNote(this.word);

  final String word;
}

/// The stored recovery phrase, as the backend needs it to check the old files
/// against and, when none of them opens, to build the wallet from.
class MoneroMigrationSeed {
  const MoneroMigrationSeed.polyseed(this.phrase, {this.restoreHeight})
    : kind = 'polyseed',
      bip39Root = null;

  const MoneroMigrationSeed.legacy(this.phrase, {this.restoreHeight})
    : kind = 'legacy',
      bip39Root = null;

  /// [phrase] is the 25 words made from the BIP39 one, [bip39Root] the root of
  /// the wallet's files (`SeedPurpose.walletFiles`), as hex.
  const MoneroMigrationSeed.bip39(this.phrase, {required String this.bip39Root, this.restoreHeight})
    : kind = 'bip39';

  final String kind;
  final String phrase;
  final String? bip39Root;

  /// Where the scan starts, or null when the phrase was stored without saying.
  /// Only here does a 0 mean the first block; everywhere else it means that
  /// nothing was recorded.
  final int? restoreHeight;
}

/// A payment this app sent, from its own cache: who it paid and its key, which
/// no scan finds again.
class MoneroKnownSend {
  const MoneroKnownSend({
    required this.hash,
    required this.txKey,
    required this.destinations,
    required this.fee,
    required this.timestamp,
  });

  final String hash;
  final String txKey;
  final List<({String address, BigInt amount})> destinations;
  final BigInt fee;
  final int timestamp;
}

/// What the app's settings and cache know of the wallet beside the old files.
class MoneroKnownState {
  const MoneroKnownState({
    required this.appVersion,
    this.restoreHeight,
    this.highestSubaddress,
    this.oldTotal,
    this.oldTxs = const [],
    this.sends = const [],
  });

  /// The version doing the move, recorded in the wallet: the old files are only
  /// tidied away by a later one ([MoneroBackend.tidyLegacyFiles]).
  final String appVersion;

  final int? restoreHeight;

  /// The highest subaddress of account 0 handed out.
  final int? highestSubaddress;

  /// The total last shown, and the transactions it was the total of, each with
  /// the block it is in, or null for one that was still pending: the backend
  /// allows for the ones that came after when it compares totals.
  final BigInt? oldTotal;
  final List<({String hash, int? height})> oldTxs;

  final List<MoneroKnownSend> sends;
}

/// What a move did ([MoneroBackend.migrateWallet]).
class MoneroMigrationReport {
  const MoneroMigrationReport({
    required this.oldTotal,
    required this.newTotal,
    required this.matched,
    required this.scanUsed,
    required this.notSent,
    required this.otherAccounts,
    required this.unusedFiles,
  });

  final BigInt? oldTotal;

  /// Null when the old scan was not used: the total is known after a new one.
  final BigInt? newTotal;

  /// As [MoneroMigrationState.matched].
  final bool? matched;
  final bool scanUsed;
  final BigInt notSent;
  final BigInt otherAccounts;
  final List<String> unusedFiles;
}

/// What the wallet's own files say of the move that made them
/// ([MoneroBackend.migrationState]).
class MoneroMigrationState {
  const MoneroMigrationState({
    required this.oldTotal,
    required this.matched,
    required this.accepted,
    required this.time,
    required this.unusedFiles,
    required this.notSent,
    required this.otherAccounts,
  });

  final BigInt? oldTotal;

  /// Whether the total is [oldTotal], allowing for the payments made since:
  /// worked out afresh each time it is asked for. Null when there is nothing to
  /// compare: no old total, or no scan yet.
  final bool? matched;
  final bool accepted;

  /// When it moved, in Unix seconds.
  final int time;
  final List<String> unusedFiles;
  final BigInt notSent;
  final BigInt otherAccounts;
}
