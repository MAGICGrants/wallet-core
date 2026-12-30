import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart'
    show AppLifecycleState, WidgetsBinding, WidgetsBindingObserver;
import 'package:pointycastle/export.dart' show SHA256Digest;
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_infra/wallet_infra.dart';

import 'backup_file.dart';
import 'bundle.dart';
import 'cbor.dart';
import 'crypto.dart';
import 'keys.dart';
import 'location.dart';
import 'merge.dart';
import 'monero_address.dart';
import 'naming.dart';
import 'records.dart';

/// Why the backup is or is not running.
enum BackupAvailability {
  /// No wallet unlocked yet, or locked again.
  closed,

  /// Keys are being derived and the local copy read.
  opening,
  open,

  /// A 25-word seed: it *is* the spend key, so nothing is derived from it.
  legacySeed,

  /// A polyseed with an offset passphrase, which this version cannot key.
  unsupportedPassphrase,
}

/// One storage location the app offers, and how the service treats it. Every
/// location is off until the user turns it on.
class BackupLocationConfig {
  const BackupLocationConfig({
    required this.location,
    this.delayPayments = false,
    this.onDevice = false,
    this.retryUnreadable = false,
  });

  final BackupLocation location;

  /// Upload payment records after a random delay, so an
  /// upload right after a send says less about it. For locations that do not
  /// already see the send.
  final bool delayPayments;

  /// The location is a folder on this device that the OS copies off it
  /// (Android Auto Backup). Deleting the wallet deletes it.
  final bool onDevice;

  /// Files there can be seen before they are whole: a sync app's empty
  /// placeholder, or a copy still arriving. One that fails to open is read
  /// again at the next sync, rather than set aside until the next unlock.
  final bool retryUnreadable;
}

/// What the service last saw at one location.
class LocationStatus {
  const LocationStatus({
    required this.id,
    required this.enabled,
    this.available,
    this.fileCount,
    this.pendingUploads = 0,
    this.awaitingConfirmation = 0,
    this.bytes,
    this.lastUpload,
    this.lastError,
  });

  final String id;
  final bool enabled;

  /// Null until checked.
  final bool? available;

  /// Files there for this wallet, as last listed.
  final int? fileCount;

  /// Local files not there yet (including payments held back by the delay).
  final int pendingUploads;

  /// Files handed over that the provider has not yet reported as uploaded.
  final int awaitingConfirmation;

  /// Bytes used, for an on-device folder.
  final int? bytes;
  final DateTime? lastUpload;
  final String? lastError;
}

/// What one location holds for the unlocked wallet, as [MetadataBackupService.findBackups]
/// saw it without writing anything.
class LocationProbe {
  const LocationProbe({required this.id, required this.available, required this.files});

  final String id;

  /// Whether the location could be reached (e.g. iCloud Drive signed in).
  final bool available;

  /// Files there for this wallet; 0 when there are none or it is unavailable.
  final int files;

  bool get found => available && files > 0;
}

/// A file that could not be used, and why.
class FailedFile {
  const FailedFile(this.locationId, this.name, this.reason);

  final String locationId;
  final String name;
  final String reason;
}

/// What a restore found.
class RestoreReport {
  const RestoreReport({
    required this.at,
    required this.filesRead,
    required this.payments,
    required this.contactsRestored,
    this.labelsRestored = 0,
    required this.failed,
    required this.gaps,
    required this.missingTails,
    required this.conflictingPayments,
  });

  final DateTime at;
  final int filesRead;
  final int payments;
  final int contactsRestored;

  /// Address labels added or changed from the backup.
  final int labelsRestored;
  final List<FailedFile> failed;

  /// Device (hex) → missing seqs.
  final Map<String, List<int>> gaps;

  /// Device (hex) → seqs another device saw that no file here holds.
  final Map<String, int> missingTails;
  final List<String> conflictingPayments;

  bool get isClean =>
      failed.isEmpty && gaps.isEmpty && missingTails.isEmpty && conflictingPayments.isEmpty;
}

/// The session a task began in is over: the wallet was locked, closed or deleted
/// while it waited. It ends the task there, and is a [StateError] as for a call
/// with the backup not open.
class _SessionEnded extends StateError {
  _SessionEnded() : super('The backup is not open.');
}

/// A change file on its way to the local copy.
class _NewFile {
  _NewFile({
    required this.folder,
    required this.numbered,
    required this.name,
    required this.hashedName,
    required this.body,
    required this.bytes,
  });

  final String folder;

  /// The device state as it is once this file's seq is used.
  final List<int> numbered;
  final String name;
  final String hashedName;
  final BackupFileBody body;
  final Uint8List bytes;

  /// Written to the local copy.
  bool kept = false;
}

/// The result of importing a backup file.
class ImportResult {
  const ImportResult({required this.added, required this.alreadyPresent, required this.failed});

  final int added;
  final int alreadyPresent;
  final int failed;
}

/// Persisted per wallet: the device id, the next seq, the Lamport clock, and
/// the address book and address labels as of the last sync, which are the
/// bases the next sync compares against to tell a local edit from a remote one.
class _DeviceState {
  _DeviceState({
    required this.deviceId,
    required this.nextSeq,
    required this.lamport,
    required this.contactBase,
    required this.contactsJoined,
    required this.labelBase,
    required this.labelsJoined,
  });

  /// A device that has not synced its address book or labels yet: both join
  /// first.
  factory _DeviceState.fresh() => _DeviceState(
    deviceId: randomBytes(16),
    nextSeq: 1,
    lamport: 0,
    contactBase: {},
    contactsJoined: false,
    labelBase: {},
    labelsJoined: false,
  );

  Uint8List deviceId;
  int nextSeq;
  int lamport;

  /// Contact id → fingerprint of the version this device last had.
  Map<String, String> contactBase;

  /// Whether [contactBase] is this device's own last sync. Until it is, the
  /// address book joins the backup rather than merging against a base (see
  /// [MetadataBackupService._syncContacts]).
  bool contactsJoined;

  /// `COIN:address` → fingerprint of the label this device last had.
  Map<String, String> labelBase;

  /// Whether [labelBase] is this device's own last sync, as [contactsJoined].
  bool labelsJoined;

  Map<String, Object?> toJson() => {
    'v': 1,
    'device': toHex(deviceId),
    'nextSeq': nextSeq,
    'lamport': lamport,
    'contacts': contactBase,
    'joined': contactsJoined,
    'labels': labelBase,
    'labelsJoined': labelsJoined,
  };

  List<int> get encoded => utf8.encode(json.encode(toJson()));

  static _DeviceState? fromJson(Object? j) {
    if (j is! Map<String, dynamic> || j['v'] != 1) return null;
    try {
      return _DeviceState(
        deviceId: fromHex(j['device'] as String),
        nextSeq: j['nextSeq'] as int,
        lamport: j['lamport'] as int,
        contactBase: (j['contacts'] as Map<String, dynamic>).cast<String, String>(),
        // A state written before joining existed comes from a device that was
        // already syncing.
        contactsJoined: j['joined'] as bool? ?? true,
        // A state written before labels existed has synced none: they join,
        // so the backup's labels win over whatever this device holds.
        labelBase: (j['labels'] as Map<String, dynamic>?)?.cast<String, String>() ?? {},
        labelsJoined: j['labelsJoined'] as bool? ?? false,
      );
    } catch (_) {
      return null;
    }
  }
}

/// The seed-keyed metadata backup: payment destinations and
/// transaction keys of Monero sends, the address book and the address labels,
/// as many small sealed files in every chosen location.
///
/// Opt-in: off until the user turns it on ([setEnabled]), and then each
/// location is off until the user turns that on too. While it is off nothing is
/// written, not even the local copy or the device state, and no location is
/// read; the service only holds the keys of the unlocked wallet, so turning it
/// on works without unlocking again.
///
/// Each change becomes one file: written to the local copy first, then
/// uploaded to every enabled location. Every sync lists each location, opens
/// anything new, merges it, applies what changed elsewhere to the address book,
/// and uploads what a location is missing. Nothing is ever deleted from a
/// location here: compaction is not in this version.
class MetadataBackupService extends ChangeNotifier
    with WidgetsBindingObserver
    implements MetadataBackup {
  MetadataBackupService({
    required Future<Directory> Function() localRoot,
    Future<Directory> Function()? stateRoot,
    this._locations = const [],
    this.paymentUploadDelay = const Duration(minutes: 10),
    this.pollInterval = const Duration(minutes: 5),
    this.watchDelay = const Duration(seconds: 3),
    this.locationPatience = const Duration(minutes: 2),
    this.observeLifecycle = true,
    Future<List<String>?> Function()? readContacts,
    Future<void> Function(Map<String, Contact?> changes)? applyContactChanges,
    Future<List<AddressLabel>?> Function()? readLabels,
    Future<void> Function(Map<String, AddressLabel?> changes)? applyLabelChanges,
    DateTime Function()? clock,
    Random? random,
  }) : _localRoot = localRoot,
       _stateRoot = stateRoot ?? localRoot,
       _readContacts = readContacts ?? readEncodedContacts,
       _applyContacts = applyContactChanges ?? ContactsSync.applyRemote,
       _readLabels = readLabels ?? readAddressLabels,
       _applyLabels = applyLabelChanges ?? AddressLabelsSync.applyRemote,
       _clock = clock ?? DateTime.now,
       _random = random ?? Random.secure();

  /// Preference key of the backup's own switch; off when absent.
  static const enabledPrefKey = 'metadataBackup.enabled';

  /// Preference keys: `metadataBackup.enabled.<location id>`; off when absent.
  static String enabledKey(String locationId) => 'metadataBackup.enabled.$locationId';

  /// Preference key of the Lamport clock of the last saved file's address
  /// book ([_addressBookSnapshot]), so a newer file's contacts win over an
  /// older one's even though no copy is kept between saves.
  static const exportLamportPrefKey = 'metadataBackup.exportLamport';

  final Future<Directory> Function() _localRoot;

  /// Where the device state lives. Kept out of phone backups where the app
  /// can arrange it (iOS), so a phone restored from a backup starts a new
  /// device id instead of writing as the old phone.
  final Future<Directory> Function() _stateRoot;
  final List<BackupLocationConfig> _locations;
  final Duration paymentUploadDelay;
  final Duration pollInterval;

  /// How long after a location reports a change ([BackupLocation.watch]) the
  /// sync starts, so a burst of changes (a sync app copying many files) is
  /// read in one go.
  final Duration watchDelay;

  /// How long one call to a location may take. One that stalls longer (a network
  /// drive that went away, a provider that stopped answering) counts as failed
  /// and is asked again at the next sync, so the others still get their turn. A
  /// file it writes after all does no harm: locations never overwrite one.
  final Duration locationPatience;
  final bool observeLifecycle;
  final Future<List<String>?> Function() _readContacts;
  final Future<void> Function(Map<String, Contact?>) _applyContacts;
  final Future<List<AddressLabel>?> Function() _readLabels;
  final Future<void> Function(Map<String, AddressLabel?>) _applyLabels;
  final DateTime Function() _clock;
  final Random _random;

  BackupAvailability _availability = BackupAvailability.closed;
  BackupKeys? _keys;
  String? _folder;
  _DeviceState? _state;
  BackupState _merged = BackupState();
  List<CryptoWallet> _wallets = const [];

  /// Plain names in the local copy, and each one's name at other locations.
  final Map<String, String> _hashedNames = {};

  /// Names at a location that failed to open, so they are not fetched again
  /// every sync. Per location id.
  final Map<String, Set<String>> _rejected = {};

  /// Names that failed to open at a [BackupLocationConfig.retryUnreadable]
  /// location, read again each sync; each is reported once in [failedFiles].
  final Map<String, Set<String>> _retrying = {};
  final List<FailedFile> _failed = [];

  /// Payment files held back from delayed locations until this time.
  final Map<String, DateTime> _notBefore = {};

  /// Files handed to a location, not yet reported uploaded.
  final Map<String, Set<String>> _awaiting = {};

  /// Locations whose files have been checked for upload once this session:
  /// nothing here remembers what an earlier session handed over.
  final Set<String> _uploadChecked = {};

  final Map<String, LocationStatus> _locationStatus = {};
  final Map<String, bool> _enabled = {};
  bool? _on;

  Timer? _pollTimer;
  Timer? _delayTimer;
  Timer? _historyDebounce;

  /// Each enabled location's [BackupLocation.watch], while the backup is on.
  final Map<String, StreamSubscription<void>> _watches = {};
  Timer? _watchTimer;
  bool _observing = false;

  /// The number of the session. [close], and turning the backup off, end one at
  /// once by moving it on ([_endWork]): they wait for nothing, since a location
  /// can stall for as long as it likes and a lock must not. What was waiting
  /// then stops as it comes back ([_still]), before it can touch what is there
  /// by then.
  int _session = 0;
  Future<void> _chain = Future.value();

  /// Ends the wait of each caller whose task has not finished ([_serial]).
  final Set<void Function()> _unanswered = {};

  /// The last step on this device's own files ([_onDisk]), under way or done.
  Future<void> _disk = Future.value();
  DateTime? _lastSync;
  String? _lastError;
  RestoreReport? _lastRestore;
  Completer<RestoreReport?>? _restoreDone;

  // ----- Status for the UI -----

  BackupAvailability get availability => _availability;
  bool get isOpen => _availability == BackupAvailability.open;

  /// The wallets of a seed the backup cannot key (25 words, an offset
  /// passphrase), until the next [close]: what Settings > Backup offers to
  /// export as a history CSV instead. Empty otherwise.
  List<CryptoWallet> get walletsWithoutBackup => _walletsWithoutBackup;
  List<CryptoWallet> _walletsWithoutBackup = const [];

  /// Whether the user has turned the backup on, as last read ([isEnabled]).
  bool get enabled => _on ?? false;

  /// On and open: the device state and the local copy are loaded, so changes
  /// can be written. Every write and sync checks this.
  bool get _active => isOpen && _state != null;
  DateTime? get lastSync => _lastSync;
  String? get lastError => _lastError;
  int get fileCount => _merged.fileCount;
  int get paymentCount => _merged.paymentCount;

  /// The contacts a file saved now would carry: the backup's, or with no
  /// location on (when the address book is not recorded), the address book's.
  int get contactCount => _contactsSyncing ? _merged.contacts.length : _addressBookSize;

  /// The address labels a file saved now would carry, as [contactCount].
  int get addressLabelCount => _contactsSyncing ? _merged.labels.length : _labelStoreSize;
  List<FailedFile> get failedFiles => List.unmodifiable(_failed);
  RestoreReport? get lastRestoreReport => _lastRestore;

  /// What the restore in progress found, once its first sync is done; null if
  /// the seed has no backup or the backup could not open. Completes at once
  /// when no restore is running.
  Future<RestoreReport?> restoreResult() => _restoreDone?.future ?? Future.value(_lastRestore);
  List<BackupLocationConfig> get locations => List.unmodifiable(_locations);

  LocationStatus statusOf(String locationId) =>
      _locationStatus[locationId] ??
      LocationStatus(id: locationId, enabled: _enabled[locationId] ?? false);

  /// Outgoing Monero transactions in history with no backup record: sent from
  /// another wallet, or before this backup existed and since lost.
  int get unrecordedOutgoingCount {
    var n = 0;
    for (final w in _wallets.where(_eligible)) {
      for (final tx in w.txHistory) {
        if (tx.direction == txDirectionOutgoing && !_merged.hasPayment(tx.hash)) n++;
      }
    }
    return n;
  }

  // ----- Settings -----

  /// Whether the user has turned the backup on. Off by default.
  Future<bool> isEnabled() async =>
      _on ??= await SharedPreferencesService.get<bool>(enabledPrefKey) ?? false;

  /// Turns the backup on or off.
  ///
  /// On: keeps the local copy (from which a backup file is saved), and records
  /// every past payment and the address book in it. [locations] are turned on in
  /// the same step, so the first sync already reads and writes them; with
  /// [reportRestore] it reports what they held, as after a restore, and starts a
  /// new device id. The copy is kept only while a location is on: saving or
  /// importing a file with none on turns it on for that step alone (the
  /// Backup screens turn it off again).
  ///
  /// Off: turns every location off, and deletes the local copy and the device
  /// state. Every location keeps its files: nothing but [deleteFromLocation]
  /// deletes them. Nothing else on the device is touched: the wallets and the
  /// address book keep what they hold.
  Future<void> setEnabled(
    bool enabled, {
    Iterable<String> locations = const [],
    bool reportRestore = false,
  }) async {
    if (enabled) {
      final wasOn = await isEnabled();
      for (final id in locations) {
        _enabled[id] = true;
        await SharedPreferencesService.set<bool>(enabledKey(id), true);
      }
      _on = true;
      await SharedPreferencesService.set<bool>(enabledPrefKey, true);
      await _quietly(() async {
        // What is left of the last time it was on is no base for this one.
        if (isOpen && _state == null) {
          await _still(_activate(restored: reportRestore || !wasOn));
        }
      });
      notifyListeners();
      if (_active) {
        _startTimers();
        await sync(reportRestore: reportRestore);
      }
      return;
    }

    _on = false;
    await SharedPreferencesService.set<bool>(enabledPrefKey, false);
    _stopTimers();
    for (final c in _locations) {
      final id = c.location.id;
      _enabled[id] = false;
      await SharedPreferencesService.set<bool>(enabledKey(id), false);
    }
    // An open under way goes on: with the backup off it is only the keys, which
    // turning it on again needs. It asks no location, so it is not long.
    if (!isOpen) await _opening;
    // Not behind a sync a location holds up, nor cut short by a lock: what is
    // under way ends here, and the copy goes.
    _endWork();
    _deactivate();
    await _deleteOwnFiles();
    notifyListeners();
  }

  /// Deletes the local copy and the device state, also behind a lock, which has
  /// taken the folder's name: there is only ever the one wallet's. The
  /// directories themselves stay, as the app set them up: iOS was told to leave
  /// the state's out of the phone's own backups.
  Future<void> _deleteOwnFiles() async {
    try {
      await _onDisk(() async {
        for (final root in {(await _localRoot()).path, (await _stateRoot()).path}) {
          final dir = Directory(root);
          if (!await dir.exists()) continue;
          for (final entry in await dir.list().toList()) {
            await entry.delete(recursive: true);
          }
        }
      });
    } on _SessionEnded {
      // Locked meanwhile. They went all the same.
    }
  }

  Future<bool> isLocationEnabled(String id) async =>
      _enabled[id] ??= await SharedPreferencesService.get<bool>(enabledKey(id)) ?? false;

  /// Turns a location on or off. Turning on reads what is there and uploads
  /// everything it lacks, adding files and never removing or replacing one.
  /// Turning off only stops adding: the files stay, and Android backup keeps
  /// carrying an on-device location's, until [deleteFromLocation].
  ///
  /// With the last one off, the address book stops syncing: the next one
  /// turned on joins ([_syncContacts]).
  Future<void> setLocationEnabled(String id, bool enabled) async {
    _enabled[id] = enabled;
    await SharedPreferencesService.set<bool>(enabledKey(id), enabled);
    if (!enabled && !await _anyLocationEnabled()) {
      // Before anything asked for from here on, but the caller does not wait for
      // it: a location that does not answer may be what is being turned off.
      unawaited(
        _quietly(() async {
          final state = _state;
          if (state != null) await _still(_leaveContactSync(state));
        }),
      );
    }
    _locationStatus[id] = LocationStatus(id: id, enabled: enabled);
    if (!enabled) await _watches.remove(id)?.cancel();
    notifyListeners();
    if (enabled) unawaited(sync());
  }

  /// [id] now points somewhere else (the user chose another folder): what
  /// this session learned about the old place is dropped, and the new one is
  /// read in full and given every file it lacks.
  Future<void> locationChanged(String id) async {
    await _quietly(() async {
      _rejected.remove(id);
      _retrying.remove(id);
      _failed.removeWhere((f) => f.locationId == id);
      _awaiting.remove(id);
      _uploadChecked.remove(id);
      unawaited(_watches.remove(id)?.cancel());
      _locationStatus[id] = LocationStatus(id: id, enabled: await _still(isLocationEnabled(id)));
    });
    notifyListeners();
    if (await isLocationEnabled(id)) unawaited(sync());
  }

  /// Looks in every location for this wallet's backup without writing anything
  /// or turning anything on, even with the backup off: the after-restore
  /// question asks this before the user has chosen to use any location.
  /// Needs the wallet unlocked ([isOpen]).
  Future<List<LocationProbe>> findBackups() => _serial(() async {
    final folder = _folder;
    if (!isOpen || folder == null) throw StateError('The backup is not open.');
    return [for (final c in _locations) await _still(_probe(c.location, folder))];
  });

  Future<LocationProbe> _probe(BackupLocation location, String folder) async {
    try {
      if (!await _ask(location.isAvailable)) {
        return LocationProbe(id: location.id, available: false, files: 0);
      }
      final files = (await _ask(() => location.list(folder))).length;
      return LocationProbe(id: location.id, available: true, files: files);
    } on _SessionEnded {
      rethrow;
    } catch (e) {
      log(LogLevel.warn, '[Backup] Location ${location.id}: $e');
      return LocationProbe(id: location.id, available: false, files: 0);
    }
  }

  /// How many of this wallet's files [id] holds, without reading or writing
  /// any, even with the backup or [id] off. A location that is off can still
  /// hold some: the files stay when it is turned off, and Android puts back a
  /// copy with the app's files. They stay until the user deletes them
  /// ([deleteFromLocation]); turning the location on reads them. Needs the
  /// wallet unlocked ([isOpen]); 0 otherwise.
  Future<int> filesIn(String id) => _serial(() async {
    final folder = _folder;
    if (!isOpen || folder == null) return 0;
    final location = _locations.firstWhere((c) => c.location.id == id).location;
    return (await _still(_probe(location, folder))).files;
  }).catchError((Object _) => 0, test: (e) => e is _SessionEnded);

  /// Deletes this wallet's files from [id], e.g. the iCloud copy: the only
  /// way a location's files are ever deleted. The local copy and every other
  /// location keep theirs.
  Future<void> deleteFromLocation(String id) => _serial(() async {
    final folder = _folder;
    if (folder == null) return;
    final location = _locations.firstWhere((c) => c.location.id == id).location;
    await _ask(() => location.deleteFolder(folder));
    _rejected.remove(id);
    _retrying.remove(id);
    _awaiting.remove(id);
    _uploadChecked.remove(id);
    _locationStatus[id] = LocationStatus(id: id, enabled: await _still(isLocationEnabled(id)));
    notifyListeners();
  });

  // ----- MetadataBackup -----

  @override
  Future<void> open(
    SeedSource seed, {
    required List<CryptoWallet> wallets,
    bool restored = false,
  }) async {
    if (restored) {
      _restoreDone = Completer<RestoreReport?>();
      _lastRestore = null;
    }
    try {
      await _open(seed, wallets: wallets, restored: restored);
    } on _SessionEnded {
      // Locked before it was open. The next unlock opens it.
    } finally {
      if (_restoreDone?.isCompleted == false) _restoreDone!.complete(_lastRestore);
    }
  }

  Future<void> _open(
    SeedSource seed, {
    required List<CryptoWallet> wallets,
    required bool restored,
  }) async {
    if (!SeedSecret.isAvailableFor(seed)) {
      await close();
      _walletsWithoutBackup = List.unmodifiable(wallets);
      _availability = seed is MoneroLegacySeed
          ? BackupAvailability.legacySeed
          : BackupAvailability.unsupportedPassphrase;
      notifyListeners();
      return;
    }

    final opening = Completer<void>();
    _opening = opening.future;
    try {
      if (!await _takeKeys(seed, wallets: wallets, restored: restored)) return;
    } finally {
      opening.complete();
      if (identical(_opening, opening.future)) _opening = null;
    }

    if (!_active) {
      notifyListeners();
      return;
    }
    _startTimers();
    await sync(reportRestore: restored);
  }

  /// The part of an [open] that gives the session its keys, while it runs.
  Future<void>? _opening;

  /// Derives the keys of [seed] and makes them this session's. False when a
  /// lock came first.
  Future<bool> _takeKeys(
    SeedSource seed, {
    required List<CryptoWallet> wallets,
    required bool restored,
  }) async {
    final session = _session;
    final m = await SeedSecret.derive(seed, SeedPurpose.metadata);
    // A lock during the derivation found no keys to take. None are made of it.
    if (session != _session) {
      m.fillRange(0, m.length, 0);
      return false;
    }
    final keys = BackupKeys.fromMetadataRoot(m);
    m.fillRange(0, m.length, 0);
    final folder = BackupNames.folder(keys);

    // Until the session has them, nothing else wipes them.
    var held = false;
    try {
      await _serial(() async {
        held = await _install(keys, folder, wallets: wallets, restored: restored);
      });
    } finally {
      if (!held && !identical(_keys, keys)) keys.wipe();
    }
    return true;
  }

  /// Makes [keys] this session's, and loads what being on needs. False when the
  /// session has the same ones already.
  Future<bool> _install(
    BackupKeys keys,
    String folder, {
    required List<CryptoWallet> wallets,
    required bool restored,
  }) async {
    // The same wallet again (a re-open after a connection change): keep the
    // state, just sync.
    if (isOpen && folder == _folder && !restored) {
      _wallets = wallets;
      return false;
    }
    _resetSession();
    _keys = keys;
    _folder = folder;
    _wallets = wallets;
    _availability = BackupAvailability.opening;
    notifyListeners();

    // Off: only the keys, so the user can turn it on from here. Nothing is
    // read or written until then.
    if (await _still(isEnabled())) await _still(_activate(restored: restored));
    _availability = BackupAvailability.open;
    return true;
  }

  /// Loads (or starts) the device state and the local copy: what being on
  /// needs. A restore always starts a new device id; so does a first run.
  Future<void> _activate({required bool restored}) async {
    // After a write the last session left under way, so what is read is whole.
    await _still(_disk);
    _state = restored ? null : await _still(_loadState());
    if (_state == null) {
      // A restore or a first run joins the backup's address book; no earlier
      // base carries over.
      _state = _DeviceState.fresh();
      await _saveState();
    }
    await _still(_loadLocalCopy());
  }

  /// At once, whatever is under way: the keys are wiped before this returns, and
  /// a location that does not answer holds nothing up ([_session]).
  @override
  Future<void> close() async {
    _stopTimers();
    _endWork();
    _resetSession();
    _availability = BackupAvailability.closed;
    notifyListeners();
  }

  /// Also forgets the switches, so a wallet made after this one starts with
  /// the backup off. Every location keeps its files, as [setEnabled] leaves
  /// them: only the user deletes those ([deleteFromLocation]).
  @override
  Future<void> deleteLocal() async {
    await close();
    _on = null;
    _enabled.clear();
    await SharedPreferencesService.remove(enabledPrefKey);
    await SharedPreferencesService.remove(exportLamportPrefKey);
    for (final c in _locations) {
      await SharedPreferencesService.remove(enabledKey(c.location.id));
    }
    await _deleteOwnFiles();
  }

  @override
  void contactsChanged() {
    if (_active) unawaited(sync());
  }

  @override
  void addressLabelsChanged() {
    if (_active) unawaited(sync());
  }

  @override
  void historyChanged(CryptoWallet wallet) {
    if (!_active || !_eligible(wallet)) return;
    _historyDebounce?.cancel();
    _historyDebounce = Timer(const Duration(seconds: 2), () {
      unawaited(
        _quietly(() async {
          if (await _still(_recordPaymentsFromHistory())) await _still(_upload());
          notifyListeners();
        }),
      );
    });
  }

  @override
  void outgoingPaymentSent(
    CryptoWallet wallet, {
    required String txid,
    required int accountIndex,
    required BigInt fee,
    required List<TxRecipient> recipients,
    required String txKey,
  }) {
    // Without its key the record could never gain one (records are written
    // once); the history scan writes it instead, once the key is known.
    if (!_active || !_eligible(wallet) || txKey.isEmpty) return;
    unawaited(
      _serial(() async {
        if (_merged.hasPayment(txid)) return;
        final record = _paymentRecord(txid, accountIndex, fee, recipients, txKey);
        if (record == null) return;
        await _still(_writeChange([(_) => record], payment: true));
        await _still(_upload());
        notifyListeners();
      }).catchError((Object e) {
        log(LogLevel.warn, '[Backup] Payment record not written: $e');
      }),
    );
  }

  @override
  BackedUpPayment? outgoingPayment(CryptoWallet wallet, String txid) {
    if (!isOpen || !_eligible(wallet)) return null;
    final p = _merged.payment(txid);
    return p == null ? null : _backedUp(p);
  }

  BackedUpPayment _backedUp(OutgoingPaymentRecord p) => BackedUpPayment(
    recipients: [
      for (final d in p.destinations)
        if (_addressOf(d) case final address?) TxRecipient(address, d.amount),
    ],
    txKey: p.txKeyHex,
  );

  // ----- Sync -----

  /// Lists every enabled location, merges what is new, applies remote
  /// address-book changes, records new payments, and uploads what each
  /// location lacks.
  Future<void> sync({bool reportRestore = false}) =>
      _quietly(() => _sync(reportRestore: reportRestore));

  Future<void> _sync({required bool reportRestore}) async {
    if (!_active) return;
    final failedBefore = _failed.length;
    final listings = <String, Set<String>>{};
    _lastError = null;

    // Whether every enabled location was read: an address book joins only
    // against the whole backup.
    var readAll = true;
    var syncing = false;
    // Not asked a second time in one sync.
    final stalled = <String>{};
    for (final config in _locations) {
      final id = config.location.id;
      if (!await _still(isLocationEnabled(id))) continue;
      syncing = true;
      try {
        listings[id] = await _still(_ingest(config));
        final read = _locationStatus[id];
        if (read?.available != true || read?.lastError != null) readAll = false;
      } on _SessionEnded {
        rethrow;
      } catch (e) {
        readAll = false;
        if (e is TimeoutException) stalled.add(id);
        _setLocationError(id, e);
      }
    }
    await _still(_checkDeviceIdClash());

    // Both merges apply an imported file the same way, so the flag is read
    // once for both.
    final imported = _importToApply;
    _importToApply = false;
    var contactsRestored = 0;
    try {
      contactsRestored = await _still(
        _syncContacts(backupRead: readAll, syncing: syncing, imported: imported),
      );
    } on _SessionEnded {
      rethrow;
    } catch (e) {
      _lastError = 'Address book: $e';
      log(LogLevel.warn, '[Backup] Address book sync failed: $e');
    }
    var labelsRestored = 0;
    try {
      labelsRestored = await _still(
        _syncLabels(backupRead: readAll, syncing: syncing, imported: imported),
      );
    } on _SessionEnded {
      rethrow;
    } catch (e) {
      _lastError ??= 'Address labels: $e';
      log(LogLevel.warn, '[Backup] Address label sync failed: $e');
    }
    try {
      await _still(_recordPaymentsFromHistory());
    } on _SessionEnded {
      rethrow;
    } catch (e) {
      log(LogLevel.warn, '[Backup] Payment scan failed: $e');
    }
    await _still(_upload(listings: listings, stalled: stalled));
    _watchLocations();

    _lastSync = _clock();
    if (reportRestore) {
      _lastRestore = RestoreReport(
        at: _lastSync!,
        filesRead: _merged.fileCount,
        payments: _merged.paymentCount,
        contactsRestored: contactsRestored,
        labelsRestored: labelsRestored,
        failed: _failed.sublist(failedBefore),
        gaps: _merged.gaps,
        missingTails: _merged.missingTails,
        conflictingPayments: _merged.conflictingPayments,
      );
    }
    notifyListeners();
  }

  /// Reads every file at a location this device has not seen. Returns the
  /// names listed, for the upload step.
  Future<Set<String>> _ingest(BackupLocationConfig config) async {
    final location = config.location;
    final id = location.id;
    if (!await _ask(location.isAvailable)) {
      _locationStatus[id] = LocationStatus(id: id, enabled: true, available: false);
      return {};
    }
    final keys = _keys!;
    final folder = _folder!;
    final names = (await _ask(() => location.list(folder))).toSet();
    final known = _hashedNames.values.toSet();
    final rejected = _rejected[id] ??= {};

    Object? readError;
    for (final name in names) {
      if (known.contains(name) || rejected.contains(name)) continue;
      if (!BackupNames.isHashedName(name)) continue; // not ours
      final Uint8List? bytes;
      try {
        bytes = await _ask(() => location.read(folder, name));
      } on _SessionEnded {
        rethrow;
      } on TimeoutException {
        // Not answering at all: the rest would each wait as long.
        rethrow;
      } on BackupFileTooLarge {
        // No backup file is this large: rejected like a malformed one, never
        // read into memory, and the rest are read.
        rejected.add(name);
        _failed.add(FailedFile(id, name, 'too large'));
        continue;
      } catch (e) {
        // Possibly passing (a download that timed out): skipped this time and
        // tried again at the next sync. The rest are still read, but the
        // location does not count as read in full (the error in its status),
        // so the address book does not join against it yet.
        readError ??= e;
        continue;
      }
      if (bytes == null) continue; // removed since the listing; not an error
      final BackupFileBody body;
      final retrying = _retrying[id] ??= {};
      try {
        body = openBackupFile(keys, bytes);
      } on BackupFileException catch (e) {
        // Perhaps still arriving: read again next sync, reported once.
        if (config.retryUnreadable) {
          if (retrying.add(name)) _failed.add(FailedFile(id, name, e.error.name));
          continue;
        }
        rejected.add(name);
        _failed.add(FailedFile(id, name, e.error.name));
        continue;
      }
      if (retrying.remove(name)) _failed.removeWhere((f) => f.locationId == id && f.name == name);
      final plain = BackupNames.plainNameOf(body);
      if (BackupNames.hashed(keys, plain) != name) {
        // Names are locators only; the sealed content is what is trusted. It
        // is merged, and its rightly named copy uploaded; not fetched again.
        _failed.add(FailedFile(id, name, 'name does not match content'));
        rejected.add(name);
      }
      if (!_merged.containsFile(plain)) {
        await _keepLocally(folder, plain, bytes);
        _hashedNames[plain] = BackupNames.hashed(keys, plain);
        _merged.add(plain, body);
      }
    }
    final bytes = location is FolderLocation ? await _ask(location.totalBytes) : null;
    _locationStatus[id] = LocationStatus(
      id: id,
      enabled: true,
      available: true,
      fileCount: names.length,
      bytes: bytes,
      lastUpload: _locationStatus[id]?.lastUpload,
      lastError: readError == null ? null : 'A backup file could not be read: $readError',
    );
    return names;
  }

  /// A file carrying this device's id at or past its next seq means another
  /// instance (a cloned or restored copy) is writing as this device. Start a
  /// new id so no seq is ever used twice.
  Future<void> _checkDeviceIdClash() async {
    final state = _state!;
    if (_merged.maxSeqOf(toHex(state.deviceId)) >= state.nextSeq) {
      log(
        LogLevel.warn,
        '[Backup] Another instance wrote as this device; starting a new device id.',
      );
      state
        ..deviceId = randomBytes(16)
        ..nextSeq = 1;
      await _saveState();
    }
  }

  /// The address-book merge. Only changes made while syncing travel (see the
  /// README).
  ///
  /// A device that has synced before merges three ways. The base is what the
  /// address book held at the end of the last sync, kept in the device state
  /// as fingerprints:
  /// - A contact that differs from what this device last had is a local edit,
  ///   and one missing from it a local deletion: either is written as a new
  ///   version, which then wins (it has the highest clock).
  /// - Everything else that differs from the merged state is a change made
  ///   elsewhere, and is applied to the address book.
  ///
  /// A device that joins (first sync, restore, or a location turned back on
  /// after none was) has no base of its own, so it cannot tell its edits from
  /// a stale copy: the backup's version wins for every contact it knows,
  /// deletions included, and only contacts it has never seen are written. It
  /// joins only once [backupRead] says every enabled location was read.
  ///
  /// With no location on ([syncing] false: a copy kept for saving files), the
  /// address book does not sync at all. Nothing is recorded, so no change
  /// made meanwhile can travel later, and the next location turned on joins.
  /// A file imported meanwhile is applied as a join applies the backup.
  ///
  /// Returns how many contacts were added or changed from the backup.
  Future<int> _syncContacts({
    required bool backupRead,
    required bool syncing,
    required bool imported,
  }) async {
    final state = _state!;
    final folder = _folder!;
    _contactsSyncing = syncing;
    if (!syncing) {
      await _still(_leaveContactSync(state));
      final local = await _still(_localContacts());
      if (local == null) return 0;
      if (!imported) {
        _addressBookSize = local.length;
        return 0;
      }
      final applied = await _still(_applyMerged(local));
      _addressBookSize = (await _still(_localContacts()))?.length ?? local.length;
      return applied;
    }
    final joining = !state.contactsJoined;
    if (joining && !backupRead) return 0; // join against the whole backup, later
    final local = await _still(_localContacts());
    if (local == null) return 0; // unreadable: change nothing, try next time
    final lastSeen = state.contactBase;

    // What this device has to say, by contact id.
    final writes = <String, BackupRecord Function(int lamport)>{};
    final deviceId = state.deviceId;
    BackupRecord version(Contact c, int lamport) => ContactRecord(
      id: c.id,
      name: c.name,
      addresses: c.addresses,
      lamport: lamport,
      deviceId: deviceId,
    );
    if (joining) {
      for (final c in local.values) {
        if (!_merged.contactVersions.containsKey(c.id)) writes[c.id] = (l) => version(c, l);
      }
    } else {
      for (final c in local.values) {
        final fp = _fingerprint(c.name, c.addresses);
        final merged = _merged.contactVersions[c.id];
        final mergedFp = merged == null || merged.deleted
            ? null
            : _fingerprint(merged.name, merged.addresses);
        if (lastSeen[c.id] != fp && mergedFp != fp) writes[c.id] = (l) => version(c, l);
      }
      for (final id in lastSeen.keys) {
        if (local.containsKey(id)) continue;
        final merged = _merged.contactVersions[id];
        if (merged != null && merged.deleted) continue;
        writes[id] = (lamport) =>
            ContactRecord.deletion(id: id, lamport: lamport, deviceId: deviceId);
      }
    }
    // What this device writes wins, having the highest clock; the rest of what
    // differs is a change made elsewhere.
    final changes = _mergedChanges(local)..removeWhere((id, _) => writes.containsKey(id));
    final base = {for (final v in _merged.contacts) v.id: _fingerprint(v.name, v.addresses)};
    void keepMine(String id) {
      final mine = local[id];
      if (mine == null) {
        base.remove(id);
      } else {
        base[id] = _fingerprint(mine.name, mine.addresses);
      }
    }

    writes.keys.forEach(keepMine);
    final files = _newFiles(writes.values.toList());
    // One step: a lock between the files and the new base would have the next
    // session take what was written here for news, and bring back a contact
    // deleted since.
    final stored = await _write(files, () async {
      final stored = await _storeChanges(changes);
      // The new base is what the address book now holds: the merged state,
      // except for changes that were not stored. For those it still holds what
      // it did, and so must the base: a contact the base has and the address
      // book lacks would be recorded as deleted here, and an older version as an
      // edit made here, undoing the change everywhere. Left out, they are
      // applied again by the next sync.
      if (!stored) changes.keys.forEach(keepMine);
      state
        ..contactBase = base
        ..contactsJoined = true;
      await _writeState(folder, state.encoded);
      return stored;
    });
    return stored ? changes.values.whereType<Contact>().length : 0;
  }

  /// Set by [importBundle] for the sync that follows it.
  bool _importToApply = false;

  /// Whether the last sync had a location to sync the address book with, and
  /// the address book's size when it had none ([contactCount]).
  bool _contactsSyncing = true;
  int _addressBookSize = 0;

  /// The address book, by id; null when it cannot be read.
  Future<Map<String, Contact>?> _localContacts() async {
    final stored = await _still(_readContacts());
    if (stored == null) return null;
    return {
      for (final e in stored)
        if (Contact.fromJson(json.decode(e) as Map<String, dynamic>) case final c) c.id: c,
    };
  }

  /// No location left to sync with: the bases go, the address book's and the
  /// labels', and the next sync with one joins.
  Future<void> _leaveContactSync(_DeviceState state) async {
    if (!state.contactsJoined &&
        state.contactBase.isEmpty &&
        !state.labelsJoined &&
        state.labelBase.isEmpty) {
      return;
    }
    state
      ..contactsJoined = false
      ..contactBase = {}
      ..labelsJoined = false
      ..labelBase = {};
    await _saveState();
  }

  /// Applies to the address book ([local]) what the merged state says and it
  /// does not. Returns how many contacts were added or changed: none when the
  /// changes could not be stored.
  Future<int> _applyMerged(Map<String, Contact> local) async {
    final changes = _mergedChanges(local);
    return await _still(_storeChanges(changes)) ? changes.values.whereType<Contact>().length : 0;
  }

  /// Stores [changes] in the address book. False when they were not stored
  /// (it could not be read or written): it keeps what it had, and the next
  /// sync applies them again.
  Future<bool> _storeChanges(Map<String, Contact?> changes) async {
    if (changes.isEmpty) return true;
    try {
      await _applyContacts(changes);
      return true;
    } catch (e) {
      unawaited(log(LogLevel.warn, 'Address book changes from the backup not stored: $e'));
      return false;
    }
  }

  /// What the merged state says and the address book ([local]) does not: a
  /// contact's new version, or null where it was deleted.
  Map<String, Contact?> _mergedChanges(Map<String, Contact> local) {
    final changes = <String, Contact?>{};
    for (final v in _merged.contactVersions.values) {
      final mine = local[v.id];
      if (v.deleted) {
        if (mine != null) changes[v.id] = null;
        continue;
      }
      if (mine == null ||
          _fingerprint(mine.name, mine.addresses) != _fingerprint(v.name, v.addresses)) {
        changes[v.id] = Contact(id: v.id, name: v.name, addresses: v.addresses);
      }
    }
    return changes;
  }

  String _fingerprint(String name, Map<String, String> addresses) {
    final encoded = cborEncode({0: name, 1: Map<Object, Object?>.from(addresses)});
    return toHex(SHA256Digest().process(encoded).sublist(0, 16));
  }

  /// The address-label merge: the address book's ([_syncContacts]) rule for
  /// rule, over labels keyed by `COIN:address` instead of contact ids. A
  /// device that has synced labels before merges three ways against its base;
  /// one that joins (first sync, restore, a location turned back on, or a
  /// device state from before labels) lets the backup win for every address it
  /// knows and adds only labels it has never seen. With no location on, labels
  /// do not sync, and an imported file is applied as a join applies it.
  ///
  /// Returns how many labels were added or changed from the backup.
  Future<int> _syncLabels({
    required bool backupRead,
    required bool syncing,
    required bool imported,
  }) async {
    final state = _state!;
    final folder = _folder!;
    if (!syncing) {
      // The base went with the address book's ([_leaveContactSync]).
      final local = await _still(_localLabels());
      if (local == null) return 0;
      if (!imported) {
        _labelStoreSize = local.length;
        return 0;
      }
      final changes = _mergedLabelChanges(local);
      final applied = await _still(_storeLabelChanges(changes))
          ? changes.values.whereType<AddressLabel>().length
          : 0;
      _labelStoreSize = (await _still(_localLabels()))?.length ?? local.length;
      return applied;
    }
    final joining = !state.labelsJoined;
    if (joining && !backupRead) return 0; // join against the whole backup, later
    final local = await _still(_localLabels());
    if (local == null) return 0; // unreadable: change nothing, try next time
    final lastSeen = state.labelBase;

    // What this device has to say, by `COIN:address`.
    final writes = <String, BackupRecord Function(int lamport)>{};
    final deviceId = state.deviceId;
    BackupRecord version(AddressLabel l, int lamport) => AddressLabelRecord(
      coin: l.coin,
      address: l.address,
      label: l.label,
      lamport: lamport,
      deviceId: deviceId,
    );
    if (joining) {
      for (final l in local.values) {
        if (!_merged.labelVersions.containsKey(l.key)) writes[l.key] = (n) => version(l, n);
      }
    } else {
      for (final l in local.values) {
        final fp = _labelFingerprint(l.label);
        final merged = _merged.labelVersions[l.key];
        final mergedFp = merged == null || merged.deleted ? null : _labelFingerprint(merged.label);
        if (lastSeen[l.key] != fp && mergedFp != fp) writes[l.key] = (n) => version(l, n);
      }
      for (final key in lastSeen.keys) {
        if (local.containsKey(key)) continue;
        final merged = _merged.labelVersions[key];
        if (merged != null && merged.deleted) continue;
        final (coin, address) = _splitLabelKey(key);
        writes[key] = (lamport) => AddressLabelRecord.deletion(
          coin: coin,
          address: address,
          lamport: lamport,
          deviceId: deviceId,
        );
      }
    }
    // As for the address book, the files, the labels and the new base in one step.
    final changes = _mergedLabelChanges(local)..removeWhere((key, _) => writes.containsKey(key));
    final base = {for (final v in _merged.labels) v.key: _labelFingerprint(v.label)};
    void keepMine(String key) {
      final mine = local[key];
      if (mine == null) {
        base.remove(key);
      } else {
        base[key] = _labelFingerprint(mine.label);
      }
    }

    writes.keys.forEach(keepMine);
    final files = _newFiles(writes.values.toList());
    final stored = await _write(files, () async {
      final stored = await _storeLabelChanges(changes);
      if (!stored) changes.keys.forEach(keepMine);
      // The address book's merge has just saved the state, so it is saved again
      // only when the labels changed it: most syncs have no label news.
      if (!state.labelsJoined || !mapEquals(state.labelBase, base)) {
        state
          ..labelBase = base
          ..labelsJoined = true;
        await _writeState(folder, state.encoded);
      }
      return stored;
    });
    return stored ? changes.values.whereType<AddressLabel>().length : 0;
  }

  /// The label store's size when the last sync had no location ([addressLabelCount]).
  int _labelStoreSize = 0;

  /// The labels, by `COIN:address`; null when they cannot be read.
  Future<Map<String, AddressLabel>?> _localLabels() async {
    final stored = await _still(_readLabels());
    if (stored == null) return null;
    return {for (final l in stored) l.key: l};
  }

  /// Stores [changes] in the labels; false when they were not stored, as
  /// [_storeChanges].
  Future<bool> _storeLabelChanges(Map<String, AddressLabel?> changes) async {
    if (changes.isEmpty) return true;
    try {
      await _applyLabels(changes);
      return true;
    } catch (e) {
      unawaited(log(LogLevel.warn, 'Address label changes from the backup not stored: $e'));
      return false;
    }
  }

  /// What the merged state says and the labels ([local]) do not: a label's new
  /// text, or null where it was removed. A label longer than the app saves is
  /// cut to [maxAddressLabelLength]; the next sync then records the cut one,
  /// and a blank one is not applied, so the next sync records its removal.
  Map<String, AddressLabel?> _mergedLabelChanges(Map<String, AddressLabel> local) {
    final changes = <String, AddressLabel?>{};
    for (final v in _merged.labelVersions.values) {
      final mine = local[v.key];
      if (v.deleted) {
        if (mine != null) changes[v.key] = null;
        continue;
      }
      final trimmed = v.label.trim();
      final label = trimmed.length > maxAddressLabelLength
          ? trimmed.substring(0, maxAddressLabelLength).trimRight()
          : trimmed;
      if (label.isEmpty) continue;
      if (mine == null || mine.label != label) {
        changes[v.key] = AddressLabel(coin: v.coin, address: v.address, label: label);
      }
    }
    return changes;
  }

  String _labelFingerprint(String label) =>
      toHex(SHA256Digest().process(Uint8List.fromList(utf8.encode(label))).sublist(0, 16));

  /// A `COIN:address` key back into its parts. Symbols hold no colon.
  (String, String) _splitLabelKey(String key) {
    final at = key.indexOf(':');
    return (key.substring(0, at), key.substring(at + 1));
  }

  /// Records every outgoing Monero payment in history that this wallet built
  /// and that has no backup record yet, including sends from before the
  /// backup existed. Returns whether anything was written.
  ///
  /// Each destination carries the transaction key, so a payment needs its
  /// destinations to be recorded. A record is immutable, so it also waits for
  /// the key: a payment with no key is recorded only once it has 10
  /// confirmations, by when a key that was coming has arrived.
  Future<bool> _recordPaymentsFromHistory() async {
    if (!_active) return false;
    final writes = <BackupRecord Function(int)>[];
    final seen = <String>{};
    for (final w in _wallets.where(_eligible)) {
      for (final tx in w.txHistory) {
        if (tx.direction != txDirectionOutgoing) continue;
        if (tx.recipients.isEmpty) continue;
        if (tx.key.isEmpty && tx.confirmations < 10) continue;
        if (_merged.hasPayment(tx.hash) || !seen.add(tx.hash)) continue;
        final record = _paymentRecord(
          tx.hash,
          tx.accountIndex ?? 0,
          tx.feeBaseUnits,
          tx.recipients.where((r) => !r.isChange).toList(),
          tx.key,
        );
        if (record != null) writes.add((_) => record);
      }
    }
    if (writes.isEmpty) return false;
    await _still(_writeChange(writes, payment: true));
    return true;
  }

  OutgoingPaymentRecord? _paymentRecord(
    String txid,
    int account,
    BigInt fee,
    List<TxRecipient> recipients,
    String txKeyHex,
  ) {
    final Uint8List txidBytes;
    try {
      txidBytes = fromHex(txid);
    } on FormatException {
      return null;
    }
    if (txidBytes.length != 32) return null;

    Uint8List? r;
    final additional = <Uint8List>[];
    if (txKeyHex.length >= 64 && txKeyHex.length % 64 == 0) {
      try {
        final all = fromHex(txKeyHex);
        r = Uint8List.fromList(all.sublist(0, 32));
        for (var i = 32; i < all.length; i += 32) {
          additional.add(Uint8List.fromList(all.sublist(i, i + 32)));
        }
      } on FormatException {
        r = null;
        additional.clear();
      }
    }

    // Each destination carries the key. For a legacy transaction that is `r`
    // and every additional key: which additional key is which destination's
    // output is not known without scanning the transaction.
    final destinations = <PaymentDestination>[];
    for (final recipient in recipients) {
      final a = MoneroAddress.tryParse(recipient.address);
      if (a == null || a.network != MoneroNetwork.mainnet) {
        log(LogLevel.warn, '[Backup] Skipping a destination that is not a mainnet address.');
        continue;
      }
      destinations.add(
        PaymentDestination(
          kind: a.kind.index,
          spendPublicKey: a.spendPublicKey,
          viewPublicKey: a.viewPublicKey,
          amount: recipient.amountBaseUnits,
          txKey: r,
          additionalTxKeys: r == null ? const [] : additional,
          paymentId: a.paymentId,
        ),
      );
    }
    // The key belongs to a destination, so a payment with none has nothing to
    // record.
    if (destinations.isEmpty) return null;
    return OutgoingPaymentRecord(
      txid: txidBytes,
      account: account,
      fee: fee,
      destinations: destinations,
    );
  }

  String? _addressOf(PaymentDestination d) {
    if (d.kind < 0 || d.kind >= MoneroAddressKind.values.length) return null;
    final kind = MoneroAddressKind.values[d.kind];
    if (kind == MoneroAddressKind.integrated && d.paymentId == null) return null;
    return MoneroAddress(
      network: MoneroNetwork.mainnet,
      kind: kind,
      spendPublicKey: d.spendPublicKey,
      viewPublicKey: d.viewPublicKey,
      paymentId: kind == MoneroAddressKind.integrated ? d.paymentId : null,
    ).encode();
  }

  /// Mainnet Monero only, in this version.
  bool _eligible(CryptoWallet w) => w.coinSymbol.toUpperCase() == 'XMR' && !w.isTestnet;

  // ----- Writing -----

  /// Writes [builders] as one or more change files, which go to every location
  /// on the next upload. Each builder gets the file's Lamport clock.
  Future<void> _writeChange(
    List<BackupRecord Function(int lamport)> builders, {
    bool payment = false,
  }) async {
    await _write(_newFiles(builders), () async {}, payment: payment);
  }

  /// Writes [files] to the local copy, and then does [rest], as one step on the
  /// disk. The files that were written are part of the backup from
  /// then on, also when something after them fails (a full disk): the base has
  /// them already, and without them the next sync would take what they say for
  /// something still to undo.
  Future<T> _write<T>(
    List<_NewFile> files,
    Future<T> Function() rest, {
    bool payment = false,
  }) async {
    final state = _state;
    try {
      return await _onDisk(() async {
        await _keep(files);
        return rest();
      });
    } finally {
      // Not in a session that began since: it reads them from the disk.
      if (state != null && identical(_state, state)) _took(files, state, payment: payment);
    }
  }

  /// The change files that hold [builders], numbered and sealed. Nothing is
  /// written yet ([_keep]).
  List<_NewFile> _newFiles(List<BackupRecord Function(int lamport)> builders) {
    final folder = _folder!;
    final state = _state!;
    final keys = _keys!;
    final seen = _merged.seenExcept(toHex(state.deviceId));
    final files = <_NewFile>[];
    var i = 0;
    while (i < builders.length) {
      final lamport = max(state.lamport, _merged.maxLamport) + 1;
      final records = <BackupRecord>[];
      var size = 0;
      // Room for the body's own fields, generously.
      const fixed = 256;
      while (i < builders.length) {
        final r = builders[i](lamport);
        if (records.isNotEmpty && fixed + size + r.raw.length > maxBodyLength) break;
        if (fixed + r.raw.length > maxBodyLength) {
          log(LogLevel.warn, '[Backup] Skipping a record too large for one file.');
          i++;
          continue;
        }
        records.add(r);
        size += r.raw.length;
        i++;
      }
      if (records.isEmpty) continue;

      final seq = state.nextSeq;
      state
        ..nextSeq = seq + 1
        ..lamport = lamport;
      final body = BackupFileBody(
        deviceId: state.deviceId,
        seq: seq,
        lamport: lamport,
        created: _clock().millisecondsSinceEpoch ~/ 1000,
        seen: seen,
        records: records,
      );
      final plain = BackupNames.change(state.deviceId, seq);
      files.add(
        _NewFile(
          folder: folder,
          numbered: state.encoded,
          name: plain,
          hashedName: BackupNames.hashed(keys, plain),
          body: body,
          bytes: sealBackupFile(keys, body),
        ),
      );
    }
    return files;
  }

  /// Writes [files] to the local copy, each after the seq it uses is saved, so
  /// a crash never reuses one. Part of one [_onDisk] step: a lock that came
  /// between a number and its file would leave a gap, which every device reads
  /// as a change it is missing, for good.
  Future<void> _keep(List<_NewFile> files) async {
    for (final f in files) {
      await _writeState(f.folder, f.numbered);
      await _local.create(f.folder, f.name, f.bytes);
      f.kept = true;
    }
  }

  /// Makes those of [files] that were kept part of the backup, to upload.
  void _took(List<_NewFile> files, _DeviceState state, {required bool payment}) {
    for (final f in files) {
      if (!f.kept) {
        // The numbers after it were never used.
        state.nextSeq = f.body.seq + 1;
        return;
      }
      _hashedNames[f.name] = f.hashedName;
      _merged.add(f.name, f.body);
      if (payment) {
        final delayMs = paymentUploadDelay.inMilliseconds;
        _notBefore[f.name] = _clock().add(
          Duration(milliseconds: delayMs <= 0 ? 0 : _random.nextInt(delayMs + 1)),
        );
      }
    }
  }

  /// Uploads every local file a location lacks (self-healing).
  /// [listings] reuses names already listed this sync; a location in [stalled]
  /// did not answer in it and waits for the next.
  Future<void> _upload({
    Map<String, Set<String>> listings = const {},
    Set<String> stalled = const {},
  }) async {
    final folder = _folder;
    if (folder == null) return;
    final now = _clock();
    DateTime? nextDue;

    for (final config in _locations) {
      final location = config.location;
      final id = location.id;
      if (stalled.contains(id) || !await _still(isLocationEnabled(id))) continue;
      try {
        if (!await _ask(location.isAvailable)) {
          _locationStatus[id] = LocationStatus(id: id, enabled: true, available: false);
          continue;
        }
        final there = listings[id] ?? (await _ask(() => location.list(folder))).toSet();
        var pending = 0;
        var uploaded = 0;
        for (final e in _hashedNames.entries) {
          if (there.contains(e.value)) continue;
          final due = _notBefore[e.key];
          if (config.delayPayments && due != null && due.isAfter(now)) {
            pending++;
            if (nextDue == null || due.isBefore(nextDue)) nextDue = due;
            continue;
          }
          final bytes = await _still(_local.read(folder, e.key));
          if (bytes == null) continue;
          try {
            await _ask(() => location.create(folder, e.value, bytes));
          } on BackupNameConflict {
            // Different bytes under this file's name: another instance wrote
            // as this device. Never overwritten; the device id check starts a
            // new id once that instance's later files arrive.
            log(
              LogLevel.warn,
              '[Backup] Location $id holds a different file under one of our names.',
            );
            continue;
          }
          there.add(e.value);
          (_awaiting[id] ??= {}).add(e.value);
          uploaded++;
        }

        // After a restart, a file an earlier session handed over may still not
        // be uploaded, so every file there is checked once per session; one
        // confirmed uploaded is not asked about again.
        if (_uploadChecked.add(id)) (_awaiting[id] ??= {}).addAll(there);
        final awaiting = _awaiting[id] ?? {};
        for (final name in awaiting.toList()) {
          final up = await _ask(() => location.isUploaded(folder, name));
          if (up == null || up) awaiting.remove(name);
        }

        final used = location is FolderLocation ? await _ask(location.totalBytes) : null;
        final previous = _locationStatus[id];
        _locationStatus[id] = LocationStatus(
          id: id,
          enabled: true,
          available: true,
          fileCount: there.length,
          pendingUploads: pending,
          awaitingConfirmation: awaiting.length,
          bytes: used ?? previous?.bytes,
          lastUpload: uploaded > 0 ? now : previous?.lastUpload,
          // What this sync's read found stays shown until a read finds none.
          lastError: previous?.lastError,
        );
      } on _SessionEnded {
        rethrow;
      } catch (e) {
        _setLocationError(id, e);
      }
    }

    _delayTimer?.cancel();
    if (nextDue != null) {
      _delayTimer = Timer(nextDue.difference(now) + const Duration(seconds: 1), () {
        unawaited(
          _quietly(() async {
            await _still(_upload());
            notifyListeners();
          }),
        );
      });
    }
  }

  void _setLocationError(String id, Object e) {
    log(LogLevel.warn, '[Backup] Location $id: $e');
    final previous = _locationStatus[id];
    _locationStatus[id] = LocationStatus(
      id: id,
      enabled: true,
      available: previous?.available,
      fileCount: previous?.fileCount,
      lastUpload: previous?.lastUpload,
      lastError: '$e',
    );
  }

  // ----- Export and import -----

  /// Every file of this wallet's backup as one file, to save anywhere.
  ///
  /// With no location on, the address book is not recorded here
  /// ([_syncContacts]); the file carries it as it is now instead.
  Future<Uint8List> exportBundle() async {
    await sync();
    return _serial(() async {
      final folder = _requireOpen();
      final files = <Uint8List>[];
      for (final plain in _hashedNames.keys) {
        final bytes = await _still(_local.read(folder, plain));
        if (bytes != null) files.add(bytes);
      }
      if (!await _still(_anyLocationEnabled())) {
        files.addAll(await _still(_addressBookSnapshot()));
      }
      return BackupBundle.encode(files);
    });
  }

  /// Whether any location is on; the local copy is not one.
  Future<bool> _anyLocationEnabled() async {
    for (final c in _locations) {
      if (await isLocationEnabled(c.location.id)) return true;
    }
    return false;
  }

  /// How the address book and the address labels differ from the backup's, as
  /// change files for [exportBundle] only: never written to the local copy, so
  /// they cannot reach a location this device later turns on. They carry a
  /// device id of their own, so this device's own sequence has no gap where
  /// they would be.
  Future<List<Uint8List>> _addressBookSnapshot() async {
    final local = await _still(_localContacts());
    final labels = await _still(_localLabels());
    if (local == null && labels == null) return const [];
    final state = _state!;
    final deviceId = randomBytes(16);
    // Kept, so the next file's snapshot is the newer one. Also in the
    // preferences: with no location on, the device state goes with the copy
    // once the file is saved.
    final saved = await _still(SharedPreferencesService.get<int>(exportLamportPrefKey)) ?? 0;
    final lamport = max(max(state.lamport, saved), _merged.maxLamport) + 1;
    state.lamport = lamport;
    await _saveState();
    await _still(SharedPreferencesService.set<int>(exportLamportPrefKey, lamport));
    final records = <BackupRecord>[
      if (local != null) ...[
        for (final c in local.values)
          if (_merged.contactVersions[c.id] case final v
              when v == null ||
                  v.deleted ||
                  _fingerprint(v.name, v.addresses) != _fingerprint(c.name, c.addresses))
            ContactRecord(
              id: c.id,
              name: c.name,
              addresses: c.addresses,
              lamport: lamport,
              deviceId: deviceId,
            ),
        for (final v in _merged.contactVersions.values)
          if (!v.deleted && !local.containsKey(v.id))
            ContactRecord.deletion(id: v.id, lamport: lamport, deviceId: deviceId),
      ],
      if (labels != null) ...[
        for (final l in labels.values)
          if (_merged.labelVersions[l.key] case final v
              when v == null || v.deleted || v.label != l.label)
            AddressLabelRecord(
              coin: l.coin,
              address: l.address,
              label: l.label,
              lamport: lamport,
              deviceId: deviceId,
            ),
        for (final v in _merged.labelVersions.values)
          if (!v.deleted && !labels.containsKey(v.key))
            AddressLabelRecord.deletion(
              coin: v.coin,
              address: v.address,
              lamport: lamport,
              deviceId: deviceId,
            ),
      ],
    ];
    final files = <Uint8List>[];
    // Room for the body's own fields, generously, as in [_writeChange].
    const fixed = 256;
    var i = 0;
    while (i < records.length) {
      final chunk = <BackupRecord>[];
      var size = 0;
      while (i < records.length) {
        final r = records[i];
        if (chunk.isNotEmpty && fixed + size + r.raw.length > maxBodyLength) break;
        i++;
        if (fixed + r.raw.length > maxBodyLength) continue;
        chunk.add(r);
        size += r.raw.length;
      }
      if (chunk.isEmpty) continue;
      final body = BackupFileBody(
        deviceId: deviceId,
        seq: files.length + 1,
        lamport: lamport,
        created: _clock().millisecondsSinceEpoch ~/ 1000,
        seen: _merged.seenExcept(toHex(deviceId)),
        records: chunk,
      );
      files.add(sealBackupFile(_keys!, body));
    }
    return files;
  }

  /// Adds the files in a file made by [exportBundle] (on any device with the
  /// same seed), then syncs: the address book takes what it lacked, and every
  /// enabled location gets the files.
  ///
  /// Throws [FormatException] if [bundle] is not an export, or none of its
  /// files opens with this wallet's keys (a different seed).
  Future<ImportResult> importBundle(Uint8List bundle) async {
    final files = BackupBundle.decode(bundle);
    final result = await _serial(() async {
      final folder = _requireOpen();
      var added = 0;
      var present = 0;
      var failed = 0;
      for (final bytes in files) {
        final BackupFileBody body;
        try {
          body = openBackupFile(_keys!, bytes);
        } on BackupFileException catch (e) {
          failed++;
          _failed.add(FailedFile('import', '', e.error.name));
          continue;
        }
        final plain = BackupNames.plainNameOf(body);
        if (_merged.containsFile(plain)) {
          present++;
          continue;
        }
        await _keepLocally(folder, plain, bytes);
        _hashedNames[plain] = BackupNames.hashed(_keys!, plain);
        _merged.add(plain, body);
        added++;
      }
      return ImportResult(added: added, alreadyPresent: present, failed: failed);
    });
    if (result.added == 0 && result.alreadyPresent == 0 && result.failed > 0) {
      throw const FormatException('This backup file belongs to a different wallet.');
    }
    // A lock that ends it is an error here: nothing would have been applied.
    await _serial(() async {
      _requireOpen();
      _importToApply = true;
      await _still(_sync(reportRestore: true));
    });
    return result;
  }

  /// Before the copy an import went into is deleted (no location on): hands
  /// every payment it holds to each wallet to keep in the wallet's own storage
  /// ([CryptoWallet.keepPaymentDetails]: for Monero, the wallet file), synced
  /// yet or not, then reloads each wallet's history so the synced ones show
  /// their destinations and keys at once.
  Future<void> carryImportIntoWallets() async {
    final payments = {for (final p in _merged.payments) p.txidHex: _backedUp(p)};
    for (final w in _wallets.where(_eligible)) {
      try {
        if (payments.isNotEmpty && !await w.keepPaymentDetails(payments)) {
          unawaited(
            log(LogLevel.warn, '[Backup] ${w.coinSymbol} kept no imported payment details'),
          );
        }
        await w.loadTxHistory(persistCount: false);
        await w.persistWalletSnapshot();
        await w.persistCache();
      } catch (e) {
        unawaited(log(LogLevel.warn, '[Backup] Imported details not kept for ${w.coinSymbol}: $e'));
      }
    }
  }

  String _requireOpen() {
    final folder = _folder;
    if (!_active || folder == null) throw StateError('The backup is off or not open.');
    return folder;
  }

  // ----- Local copy and state -----

  late final FolderLocation _local = FolderLocation('local', _localRoot);

  Future<File> _stateFile(String folder) async =>
      File('${(await _stateRoot()).path}/$folder.state');

  Future<void> _keepLocally(String folder, String name, Uint8List bytes) =>
      _onDisk(() => _local.create(folder, name, bytes));

  Future<_DeviceState?> _loadState() async {
    final f = await _stateFile(_folder!);
    if (!await f.exists()) return null;
    try {
      return _DeviceState.fromJson(json.decode(await f.readAsString()));
    } catch (_) {
      return null;
    }
  }

  Future<void> _saveState() {
    final folder = _folder!;
    final encoded = _state!.encoded;
    return _onDisk(() => _writeState(folder, encoded));
  }

  Future<void> _writeState(String folder, List<int> encoded) async {
    final f = await _stateFile(folder);
    await f.parent.create(recursive: true);
    final tmp = File('${f.path}.${toHex(randomBytes(4))}.tmp');
    final raf = await tmp.open(mode: FileMode.writeOnly);
    try {
      await raf.writeFrom(encoded);
      await raf.flush();
    } finally {
      await raf.close();
    }
    await tmp.rename(f.path);
  }

  /// Opens every file in the local copy. A file that fails is reported and
  /// left alone; it is never deleted.
  Future<void> _loadLocalCopy() async {
    final folder = _folder!;
    final keys = _keys!;
    for (final name in await _still(_local.list(folder))) {
      if (!BackupNames.isPlainName(name)) continue;
      final bytes = await _still(_local.read(folder, name));
      if (bytes == null) continue;
      try {
        final body = openBackupFile(keys, bytes);
        final plain = BackupNames.plainNameOf(body);
        _hashedNames[plain] = BackupNames.hashed(keys, plain);
        _merged.add(plain, body);
      } on BackupFileException catch (e) {
        _failed.add(FailedFile('local', name, e.error.name));
      }
    }
  }

  // ----- Plumbing -----

  /// Completes once every queued sync, write and upload has run, and any write
  /// that a [close] left under way ([_onDisk]).
  @visibleForTesting
  Future<void> idle() async {
    await _chain;
    await _disk;
  }

  @visibleForTesting
  String? get deviceIdHex => _state == null ? null : toHex(_state!.deviceId);

  @visibleForTesting
  String? get folderName => _folder;

  /// Back to off: the keys and wallets stay, everything being on loaded goes.
  void _deactivate() {
    _state = null;
    _merged = BackupState();
    _hashedNames.clear();
    _rejected.clear();
    _retrying.clear();
    _failed.clear();
    _notBefore.clear();
    _awaiting.clear();
    _uploadChecked.clear();
    _locationStatus.clear();
    _lastRestore = null;
    _lastSync = null;
    _lastError = null;
  }

  void _resetSession() {
    _keys?.wipe();
    _keys = null;
    _folder = null;
    _state = null;
    _merged = BackupState();
    _wallets = const [];
    _walletsWithoutBackup = const [];
    _hashedNames.clear();
    _rejected.clear();
    _retrying.clear();
    _failed.clear();
    _notBefore.clear();
    _awaiting.clear();
    _uploadChecked.clear();
    _locationStatus.clear();
  }

  void _startTimers() {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(pollInterval, (_) => unawaited(sync()));
    if (observeLifecycle && !_observing) {
      WidgetsBinding.instance.addObserver(this);
      _observing = true;
    }
  }

  void _stopTimers() {
    _pollTimer?.cancel();
    _pollTimer = null;
    _delayTimer?.cancel();
    _delayTimer = null;
    _historyDebounce?.cancel();
    _historyDebounce = null;
    _watchTimer?.cancel();
    _watchTimer = null;
    for (final w in _watches.values) {
      unawaited(w.cancel());
    }
    _watches.clear();
    if (_observing) {
      WidgetsBinding.instance.removeObserver(this);
      _observing = false;
    }
  }

  /// Watches each enabled location that can say when its files change, and
  /// stops watching the rest. Run after every sync, so a watch that ended
  /// (the folder was not there yet) starts again.
  void _watchLocations() {
    final folder = _folder;
    for (final c in _locations) {
      final id = c.location.id;
      if (!_active || folder == null || !(_enabled[id] ?? false)) {
        final w = _watches.remove(id);
        if (w != null) unawaited(w.cancel());
        continue;
      }
      if (_watches.containsKey(id)) continue;
      _watches[id] = c.location
          .watch(folder)
          .listen(
            (_) {
              _watchTimer?.cancel();
              _watchTimer = Timer(watchDelay, () => unawaited(sync()));
            },
            onError: (Object e) {
              log(LogLevel.warn, '[Backup] Location $id stopped watching: $e');
              unawaited(_watches.remove(id)?.cancel());
            },
            onDone: () => _watches.remove(id),
          );
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && isOpen) unawaited(sync());
  }

  /// Ends every task, waiting or under way, and starts a queue of its own for
  /// what comes next ([_session]).
  void _endWork() {
    _session++;
    _chain = Future.value();
    final unanswered = _unanswered.toList();
    _unanswered.clear();
    for (final end in unanswered) {
      end();
    }
  }

  /// Runs [task] after every task before it, so syncs, writes and uploads
  /// never interleave. A [close] meanwhile ends the wait for it with
  /// [_SessionEnded]; the task itself stops at its next step.
  Future<T> _serial<T>(Future<T> Function() task) {
    final session = _session;
    final answer = Completer<T>();
    void end() {
      if (!answer.isCompleted) answer.completeError(_SessionEnded());
    }

    _unanswered.add(end);
    final run = _chain.then((_) {
      if (session != _session) throw _SessionEnded();
      return task();
    });
    _chain = run.then(
      (value) {
        _unanswered.remove(end);
        if (!answer.isCompleted) answer.complete(value);
      },
      onError: (Object e, StackTrace st) {
        _unanswered.remove(end);
        if (e is! _SessionEnded) log(LogLevel.warn, '[Backup] $e');
        if (!answer.isCompleted) answer.completeError(e, st);
      },
    );
    return answer.future;
  }

  /// [_serial] for work whose caller has nothing to learn from a [close]: it
  /// just ends.
  Future<void> _quietly(Future<void> Function() task) =>
      _serial(task).catchError((Object _) {}, test: (e) => e is _SessionEnded);

  /// Waits for [work], part of a task. Throws [_SessionEnded] instead of its
  /// result when the session it began in is over. Every wait in a task goes
  /// through here, so none of it runs in a session it does not belong to.
  Future<T> _still<T>(Future<T> work) async {
    final session = _session;
    final T result;
    try {
      result = await work;
    } catch (_) {
      if (session != _session) throw _SessionEnded();
      rethrow;
    }
    if (session != _session) throw _SessionEnded();
    return result;
  }

  /// One call to a location, for no longer than [locationPatience].
  Future<T> _ask<T>(Future<T> Function() call) => _still(call().timeout(locationPatience));

  /// One step on this device's own files, always finished once asked for, a
  /// [close] or not, and after every one before it. So [write] uses nothing of
  /// the session but what it was given: that can be over by then.
  Future<T> _onDisk<T>(Future<T> Function() write) {
    final run = _disk.then((_) => write());
    _disk = run.then((_) {}, onError: (Object _) {});
    return _still(run);
  }

  @override
  void dispose() {
    _stopTimers();
    _keys?.wipe();
    super.dispose();
  }
}
