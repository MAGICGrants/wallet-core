import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:wallet_domain/wallet_domain.dart' show WalletFileException, WalletFileProblem;

import 'monero_backend.dart';
import 'monero_migration.dart';

/// A scriptable [MoneroBackend] with no native library behind it.
///
/// Exported from the package rather than hidden in `test/` on purpose: the
/// paths worth testing here have caused real bugs in both
/// apps, and the consuming apps should be able to write those tests too.
///
/// Models the two things the real backend actually keys on, which wallets
/// exist, and what problem and `errorString` a call leaves behind; because that
/// is what the interesting branches read.
///
/// A wallet is either a name in [existingWalletPaths], which opens with any
/// password, or real files, for a test about what is on disk: an earlier
/// version's ([writeLegacyWallet]) and, with [onDisk], the ones this backend
/// makes. Those are laid out as the real backend's are and hold what they stand
/// for in the clear, the password that opens them included.
class FakeMoneroBackend extends MoneroBackend {
  FakeMoneroBackend({this.onDisk = false});

  /// Whether a wallet this backend makes or moves is written to disk, rather
  /// than only added to [existingWalletPaths].
  final bool onDisk;

  final StreamController<NativeHandle> _changes = StreamController.broadcast();

  /// Post [wallet] on [walletChanges], as the native side does when a wallet's
  /// visible state changes.
  void emitWalletChange(NativeHandle wallet) => _changes.add(wallet);

  @override
  Stream<NativeHandle> walletChanges() => _changes.stream;

  // ----- Script -----

  /// Paths with a wallet of this version that opens with any password.
  final Set<String> existingWalletPaths = {};

  /// Error string each wallet handle reports, by handle id: what the last call
  /// to set it left behind.
  final Map<int, String> errorStrings = {};

  /// Why each handle's wallet did not open or was not made, by handle id.
  final Map<int, WalletFileProblem> errorKinds = {};

  /// What an [openWallet] or [openBackgroundWallet] of an existing path ends
  /// in, or null to open it. Asked on every such open.
  WalletFileProblem? Function(String path, String password)? openProblem;

  /// What the opens that work have to say.
  Set<MoneroOpenNote> openNotesValue = {};

  /// Thrown by [probeWallet]: the system will not say what is there.
  WalletFileException? probeError;

  /// Queued failures for the next `recoveryWallet` / `createWalletFromPolyseed`
  /// call, with the text each leaves.
  final List<({WalletFileProblem problem, String error})> queuedRestoreProblems = [];

  /// Told each step of [migrateWallet] and [deleteWallet] as it is reached,
  /// for a test that stops one there.
  Future<void> Function(String step)? atStep;

  /// Bare non-zero status to leave on the next restore *without* an
  /// errorString, the file still written. The wallet must not read a status
  /// with no message as a failure: a backend may leave one on a restore that
  /// worked (wallet2's C wrapper does, on the first restore of a fresh
  /// install).
  final List<int> queuedRestoreStatuses = [];

  /// Explicit per-wallet statuses set via [queuedRestoreStatuses]; otherwise the
  /// status is derived from the error string.
  final Map<int, int> _walletStatuses = {};

  /// Address returned for a wallet, keyed by the seed it was built from, so a
  /// restore of the same seed reproduces the same address.
  final Map<String, String> addressesBySeed = {};

  /// The form of a Monero address, base58 and 95 characters, like every
  /// address this fake hands out: the wallet refuses anything else before it
  /// asks the validator.
  String defaultAddress = '4${'F' * 94}';

  /// Stands in for the backend's base58-and-checksum validator.
  ///
  /// Deliberately not a re-implementation: reproducing the check here would
  /// only prove the fake agrees with itself. It accepts the addresses this fake
  /// hands out and rejects everything else, so a test can tell "the wallet asked
  /// the validator" from "the wallet guessed". The real decode is the backend's
  /// own (monero-oxide's address parser, for the oxide backend).
  bool Function(String address, int networkType) addressValidator = (address, _) => false;

  /// Every [addressValid] call, so a test can assert the wallet delegated.
  final List<({String address, int networkType})> addressValidCalls = [];

  /// Addresses this fake has handed out, which are the ones it considers valid.
  final Set<String> _issued = {};

  /// Stand-in private view key. A real one is 64 hex chars; this is deliberately
  /// not hex so that a test asserting it never reaches a log is unambiguous.
  String secretViewKeyValue = 'fake-view-key';
  String secretSpendKeyValue = 'fake-spend-key';
  String publicViewKeyValue = 'fake-pub-view-key';
  String publicSpendKeyValue = 'fake-pub-spend-key';

  /// Every `addressIndex` [address] was called with, in order. The subaddress
  /// tests assert on this because which index the wallet asks for is the whole
  /// question; an unprovisioned one means a payment nothing reports.
  final List<int> addressIndexRequests = [];

  /// `networkType` values passed to each wallet factory, in order. Both apps ship
  /// mainnet only, so anything other than 0 from the wallet layer is a bug.
  final List<int> networkTypesRequested = [];

  BigInt balanceValue = BigInt.zero;
  BigInt unlockedBalanceValue = BigInt.zero;

  /// [NativeWalletStats.notSent].
  BigInt notSentValue = BigInt.zero;
  bool synchronizedValue = false;
  int connectedValue = 1;
  int chainHeight = 3000000;
  int walletHeight = 3000000;
  int refreshFromBlockHeight = 0;
  BigInt? feeEstimate = BigInt.from(30000000);

  /// Thrown from [estimateTransactionFee] when set: a backend that could not
  /// estimate, and says why. A test can tell that branch from the one where
  /// the estimate comes back empty.
  Object? feeEstimateError;
  List<NativeTxInfo> transactions = [];

  // ----- Recording -----

  final List<String> calls = [];

  /// The password matters as much as the mnemonic here: a wallet made under
  /// one the app does not keep never opens again.
  final List<
    ({
      String mnemonic,
      int restoreHeight,
      String path,
      bool newWallet,
      String password,
      bool replace,
    })
  >
  polyseedRestores = [];
  final List<
    ({
      String mnemonic,
      int restoreHeight,
      String path,
      String password,
      bool replace,
      String? bip39Root,
    })
  >
  legacyRestores = [];
  final List<({String path, String password, MoneroManagerKind kind})> opens = [];
  final List<({String path, String key})> backgroundOpens = [];
  final List<
    ({
      String path,
      String password,
      MoneroManagerKind kind,
      MoneroMigrationSeed? seed,
      MoneroKnownState known,
    })
  >
  migrations = [];
  final List<String> deletedWallets = [];
  final List<String> asideWallets = [];
  final List<({String appVersion, bool now})> tidies = [];
  final List<int> setRefreshHeights = [];
  final List<MoneroManagerKind> managersRequested = [];

  /// The daemon address and derived SSL flag of each [init], so a test can assert
  /// the scheme the wallet derived for a host rather than infer it.
  final List<({String daemonAddress, bool useSsl})> initCalls = [];

  /// Every path handed to [setCaFilePath], and what the call answers.
  final List<String> caFilePaths = [];
  bool setCaFilePathResult = true;

  /// What [connectToDaemon] answers, and the reason it records for a failure.
  bool connectToDaemonResult = true;
  String? connectToDaemonError;

  /// What the one-shot [refresh] answers.
  bool refreshResult = true;

  /// What a [refresh] leaves in the error string, which a backend's refresh
  /// sets from the outcome ([MoneroBackend.refresh]): `''` is a refresh that
  /// succeeded and cleared it. Null leaves the string alone.
  String? refreshErrorString;

  int _nextId = 1;
  int _newId() => _nextId++;

  /// Seed a handle was created from, so [address] can be stable per seed.
  final Map<int, String> _seedForWallet = {};

  /// Test hooks for the connection-change rebuild: when [pauseNextClose] is set,
  /// [closeWallet] blocks on it, and completes [closeStarted] as it enters; so
  /// a test can pin the rebuild at the exact moment the native handle is freed.
  Completer<void>? pauseNextClose;
  Completer<void>? closeStarted;

  /// The same pair for [walletStats], the native call the connection tick sits
  /// in while a wallet syncs: lets a test pin a tick *inside* its native
  /// section and check that a close waits for it to come out.
  Completer<void>? pauseNextWalletStats;
  Completer<void>? walletStatsStarted;

  /// The same pair for [daemonBlockChainHeight], which the wallet starts
  /// without awaiting: lets a test pin that fetch inside its native call.
  Completer<void>? pauseNextDaemonHeight;
  Completer<void>? daemonHeightStarted;

  void _record(String name) => calls.add(name);

  bool called(String name) => calls.contains(name);
  int countOf(String name) => calls.where((c) => c == name).length;

  void reset() {
    existingWalletPaths.clear();
    errorStrings.clear();
    errorKinds.clear();
    openProblem = null;
    openNotesValue = {};
    probeError = null;
    queuedRestoreProblems.clear();
    atStep = null;
    backgroundOpens.clear();
    migrations.clear();
    migrationStates.clear();
    deletedWallets.clear();
    asideWallets.clear();
    tidies.clear();
    tidyDue = false;
    queuedRestoreStatuses.clear();
    _walletStatuses.clear();
    calls.clear();
    polyseedRestores.clear();
    legacyRestores.clear();
    opens.clear();
    setRefreshHeights.clear();
    managersRequested.clear();
    initCalls.clear();
    caFilePaths.clear();
    setCaFilePathResult = true;
    connectToDaemonResult = true;
    connectToDaemonError = null;
    refreshErrorString = null;
    refreshResult = true;
    createTransactionRequests.clear();
    txKeyRequests.clear();
    transactions = [];
    pauseNextClose = null;
    closeStarted = null;
    pauseNextWalletStats = null;
    walletStatsStarted = null;
    pauseNextDaemonHeight = null;
    daemonHeightStarted = null;
    feeEstimateError = null;
    backgroundSyncTypes.clear();
    backgroundSyncSetups.clear();
    backgroundKeys.clear();
    _backgroundWallets.clear();
    _pathForWallet.clear();
    backgroundSyncing.clear();
    walletPasswords.clear();
    closedWallets.clear();
  }

  // ----- Manager -----

  @override
  Future<NativeHandle> getWalletManager(MoneroManagerKind kind) async {
    _record('getWalletManager');
    managersRequested.add(kind);
    final manager = NativeHandle(_newId());
    _managerKinds[manager.id] = kind;
    return manager;
  }

  final Map<int, MoneroManagerKind> _managerKinds = {};

  // ----- Files -----

  static Directory _dir(String path) => Directory('$path.mox');
  static File _keys(String path) => File('$path.mox/keys');

  /// The old files' names: the light-wallet one's, then the node one's.
  static List<String> _legacyNames(String path) => [
    path,
    '$path.new',
    '$path.new.unopened',
    '${path}_node',
    '${path}_node.keys',
    '${path}_node.keys.new',
    '${path}_node.address.txt',
    '${path}_node.background',
    '${path}_node.background.keys',
  ];

  /// The file that opens an old wallet of [kind].
  static File _legacyKeys(String path, MoneroManagerKind kind) =>
      File(kind == MoneroManagerKind.node ? '${path}_node.keys' : path);

  /// Writes the files an earlier version kept for a wallet at [path] in
  /// [kind]'s mode, as [migrateWallet] reads them.
  static void writeLegacyWallet(
    String path, {
    required MoneroManagerKind kind,
    required String password,
    required String mnemonic,
    BigInt? total,
    BigInt? notSent,
    BigInt? otherAccounts,
  }) {
    _legacyKeys(path, kind).writeAsStringSync(
      jsonEncode({
        'password': password,
        'mnemonic': mnemonic,
        'total': total?.toString(),
        'not_sent': '${notSent ?? BigInt.zero}',
        'other_accounts': '${otherAccounts ?? BigInt.zero}',
      }),
    );
    if (kind == MoneroManagerKind.node) File('${path}_node').writeAsStringSync('cache');
  }

  static Map<String, Object?>? _read(File file) {
    try {
      return jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
    } on FormatException {
      return null;
    }
  }

  void _writeWallet(String path, Map<String, Object?> keys, {required bool replace}) {
    if (!onDisk) {
      existingWalletPaths.add(path);
      return;
    }
    final made = Directory('$path.mox.new');
    if (made.existsSync()) made.deleteSync(recursive: true);
    made.createSync(recursive: true);
    File('${made.path}/keys').writeAsStringSync(jsonEncode(keys));
    final replaced = Directory('$path.mox.replaced');
    if (replace && _dir(path).existsSync()) _dir(path).renameSync(replaced.path);
    made.renameSync(_dir(path).path);
    if (replaced.existsSync()) replaced.deleteSync(recursive: true);
  }

  bool _isCurrent(String path) => existingWalletPaths.contains(path) || _dir(path).existsSync();

  @override
  Future<MoneroWalletPresence> probeWallet(String path) async {
    _record('probeWallet');
    if (probeError case final error?) throw error;
    if (_isCurrent(path)) return MoneroWalletPresence.current;
    return _legacyNames(path).any((name) => File(name).existsSync())
        ? MoneroWalletPresence.legacy
        : MoneroWalletPresence.none;
  }

  @override
  Future<void> deleteWallet(String path) async {
    _record('deleteWallet');
    deletedWallets.add(path);
    for (final name in _legacyNames(path)) {
      final file = File(name);
      if (file.existsSync()) file.deleteSync();
      await atStep?.call('deleted ${name.split('/').last}');
    }
    existingWalletPaths.remove(path);
    backgroundSyncTypes.remove(path);
    backgroundKeys.remove(path);
    migrationStates.remove(path);
    final parent = File(path).parent;
    if (!parent.existsSync()) return;
    for (final entry in parent.listSync()) {
      if (entry.path.startsWith('$path.mox')) entry.deleteSync(recursive: true);
    }
  }

  int _aside = 0;

  @override
  Future<void> setAsideWallet(String path) async {
    _record('setAsideWallet');
    asideWallets.add(path);
    existingWalletPaths.remove(path);
    backgroundSyncTypes.remove(path);
    backgroundKeys.remove(path);
    migrationStates.remove(path);
    if (_dir(path).existsSync()) _dir(path).renameSync('$path.mox.aside-${1000 + _aside++}');
  }

  /// What [migrationState] answers in [MoneroMigrationState.matched] from now
  /// on, as after a sync. The state otherwise says what [migrateWallet] found.
  void compareTotals(String path, bool? matched) =>
      migrationStates[path] = _stateWith(migrationStates[path]!, matched: () => matched);

  static MoneroMigrationState _stateWith(
    MoneroMigrationState s, {
    bool? Function()? matched,
    bool? accepted,
  }) => MoneroMigrationState(
    oldTotal: s.oldTotal,
    matched: matched == null ? s.matched : matched(),
    accepted: accepted ?? s.accepted,
    time: s.time,
    unusedFiles: s.unusedFiles,
    notSent: s.notSent,
    otherAccounts: s.otherAccounts,
  );

  /// What [migrationState] answers, by path. [migrateWallet] adds one.
  final Map<String, MoneroMigrationState> migrationStates = {};

  @override
  Future<MoneroMigrationReport> migrateWallet(
    NativeHandle manager, {
    required String path,
    required String password,
    required MoneroMigrationSeed? seed,
    required MoneroKnownState known,
    int networkType = 0,
  }) async {
    _record('migrateWallet');
    networkTypesRequested.add(networkType);
    final kind = _managerKinds[manager.id]!;
    migrations.add((path: path, password: password, kind: kind, seed: seed, known: known));
    await atStep?.call('migration begun');

    // The file of the mode in the settings if it opens, else the other's; the
    // other's too when it is the same wallet.
    Map<String, Object?>? wallet;
    final unused = <String>[];
    for (final k in [kind, ...MoneroManagerKind.values.where((k) => k != kind)]) {
      final file = _legacyKeys(path, k);
      if (!file.existsSync()) continue;
      final old = _read(file);
      final opens = old != null && old['password'] == password;
      if (opens && wallet == null) {
        wallet = old;
      } else if (!opens || old['mnemonic'] != wallet!['mnemonic']) {
        unused.add(file.path.split('/').last);
      }
    }
    if (wallet == null && seed == null) {
      throw const WalletFileException(WalletFileProblem.legacyUnreadable, 'no old file opened');
    }
    if (wallet != null && seed != null && wallet['mnemonic'] != seed.phrase) {
      throw const WalletFileException(WalletFileProblem.mismatch, 'another wallet');
    }
    BigInt? big(Object? value) => value == null ? null : BigInt.parse(value as String);
    final total = big(wallet?['total']);
    final matched = total == null || known.oldTotal == null ? null : total == known.oldTotal;
    final state = MoneroMigrationState(
      oldTotal: known.oldTotal,
      matched: matched,
      accepted: false,
      time: 0,
      unusedFiles: unused,
      notSent: big(wallet?['not_sent']) ?? BigInt.zero,
      otherAccounts: big(wallet?['other_accounts']) ?? BigInt.zero,
    );
    await atStep?.call('migration built');
    _writeWallet(path, {
      'password': password,
      'mnemonic': wallet?['mnemonic'] ?? seed!.phrase,
      'version': known.appVersion,
    }, replace: false);
    migrationStates[path] = state;
    await atStep?.call('migration in place');
    return MoneroMigrationReport(
      oldTotal: known.oldTotal,
      newTotal: total,
      matched: matched,
      scanUsed: total != null,
      notSent: state.notSent,
      otherAccounts: state.otherAccounts,
      unusedFiles: unused,
    );
  }

  @override
  List<String> passwordFiles(String path) => [_keys(path).path];

  @override
  Future<String> managerErrorString(NativeHandle manager) async => '';

  @override
  Future<int> blockchainHeight(NativeHandle manager) async => chainHeight;

  @override
  Future<NativeHandle> openWallet(
    NativeHandle manager, {
    required String path,
    required String password,
    int networkType = 0,
  }) async {
    _record('openWallet');
    opens.add((path: path, password: password, kind: _managerKinds[manager.id]!));
    final handle = NativeHandle(_newId());
    _pathForWallet[handle.id] = path;
    walletPasswords[handle.id] = password;
    if (_openProblemAt(path, password) case final problem?) {
      _fail(handle, problem);
    } else if (_dir(path).existsSync()) {
      _seedForWallet[handle.id] = _read(_keys(path))!['mnemonic'] as String;
    }
    return handle;
  }

  WalletFileProblem? _openProblemAt(String path, String password) {
    if (!_isCurrent(path)) return WalletFileProblem.missing;
    if (openProblem?.call(path, password) case final problem?) return problem;
    if (existingWalletPaths.contains(path)) return null;
    if (!_keys(path).existsSync()) return WalletFileProblem.missing;
    final keys = _read(_keys(path));
    if (keys == null) return WalletFileProblem.damaged;
    return keys['password'] == password ? null : WalletFileProblem.wrongPassword;
  }

  void _fail(NativeHandle handle, WalletFileProblem problem, [String? error]) {
    errorKinds[handle.id] = problem;
    errorStrings[handle.id] = error ?? 'fake: ${problem.word}';
  }

  @override
  Future<NativeHandle> openBackgroundWallet({
    required String path,
    required String key,
    int networkType = 0,
  }) async {
    _record('openBackgroundWallet');
    backgroundOpens.add((path: path, key: key));
    final handle = NativeHandle(_newId());
    _pathForWallet[handle.id] = path;
    final kept = backgroundKeys[path];
    final problem = kept == null
        ? WalletFileProblem.missing
        : openProblem?.call(path, key) ?? (kept == key ? null : WalletFileProblem.wrongPassword);
    if (problem != null) {
      _fail(handle, problem);
    } else if (!backgroundCopyIsSpendable) {
      _backgroundWallets.add(handle.id);
    }
    return handle;
  }

  /// When set, [openBackgroundWallet] opens something that is not a view-only
  /// copy, for a test that the wallet looks.
  bool backgroundCopyIsSpendable = false;

  /// Path each wallet handle was opened or restored at.
  final Map<int, String> _pathForWallet = {};

  @override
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
  }) async {
    _record('recoveryWallet');
    networkTypesRequested.add(networkType);
    legacyRestores.add((
      mnemonic: mnemonic,
      restoreHeight: restoreHeight,
      path: path,
      password: password,
      replace: replace,
      bip39Root: bip39Root,
    ));
    return _finishRestore(mnemonic, path, password, replace: replace);
  }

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
    bool replace = false,
  }) async {
    _record('createWalletFromPolyseed');
    networkTypesRequested.add(networkType);
    polyseedRestores.add((
      mnemonic: mnemonic,
      restoreHeight: restoreHeight,
      path: path,
      newWallet: newWallet,
      password: password,
      replace: replace,
    ));
    return _finishRestore(mnemonic, path, password, replace: replace);
  }

  NativeHandle _finishRestore(
    String mnemonic,
    String path,
    String password, {
    required bool replace,
  }) {
    final handle = NativeHandle(_newId());
    _seedForWallet[handle.id] = mnemonic;
    _pathForWallet[handle.id] = path;
    walletPasswords[handle.id] = password;

    if (queuedRestoreProblems.isNotEmpty) {
      final failure = queuedRestoreProblems.removeAt(0);
      _fail(handle, failure.problem, failure.error);
      return handle;
    }
    if (_isCurrent(path) && !replace) {
      _fail(handle, WalletFileProblem.exists, 'file already exists');
      return handle;
    }

    if (queuedRestoreStatuses.isNotEmpty) {
      // Cold-start transient: status set, message empty, file still written.
      _walletStatuses[handle.id] = queuedRestoreStatuses.removeAt(0);
    }

    _writeWallet(path, {'password': password, 'mnemonic': mnemonic}, replace: replace);
    return handle;
  }

  /// Whether [openLwsViewOnly] gives a session, as monero-oxide's backend
  /// does; false answers null, as a backend without one.
  bool lwsViewOnlySessions = false;

  /// Every [openLwsViewOnly] asked for, in order.
  final List<({String address, String viewKey, int networkType})> lwsViewOnlyOpens = [];

  /// The handles [openLwsViewOnly] gave.
  final Set<int> lwsViewOnlyWallets = {};

  @override
  Future<NativeHandle?> openLwsViewOnly({
    required String address,
    required String viewKey,
    int networkType = 0,
  }) async {
    _record('openLwsViewOnly');
    if (!lwsViewOnlySessions) return null;
    lwsViewOnlyOpens.add((address: address, viewKey: viewKey, networkType: networkType));
    final handle = NativeHandle(_newId());
    lwsViewOnlyWallets.add(handle.id);
    return handle;
  }

  /// Every wallet handle [closeWallet] was asked to close, in order.
  final List<int> closedWallets = [];

  @override
  Future<bool> closeWallet(NativeHandle manager, NativeHandle wallet, {required bool store}) async {
    _record('closeWallet');
    closedWallets.add(wallet.id);
    if (closeStarted != null && !closeStarted!.isCompleted) closeStarted!.complete();
    final gate = pauseNextClose;
    if (gate != null) {
      pauseNextClose = null;
      await gate.future;
    }
    return true;
  }

  // ----- Wallet -----

  @override
  Future<WalletFileProblem?> walletErrorKind(NativeHandle wallet) async => errorKinds[wallet.id];

  @override
  Future<String> walletErrorString(NativeHandle wallet) async => errorStrings[wallet.id] ?? '';

  @override
  Future<Set<MoneroOpenNote>> openNotes(NativeHandle wallet) async => openNotesValue;

  @override
  Future<MoneroMigrationState?> migrationState(NativeHandle wallet) async =>
      migrationStates[_pathForWallet[wallet.id]];

  @override
  Future<void> acceptMigration(NativeHandle wallet) async {
    _record('acceptMigration');
    final path = _pathForWallet[wallet.id]!;
    migrationStates[path] = _stateWith(migrationStates[path]!, accepted: true);
  }

  /// Whether [tidyLegacyFiles] finds the 30 days over and a later version.
  bool tidyDue = false;

  @override
  Future<bool> tidyLegacyFiles(
    NativeHandle wallet, {
    required String appVersion,
    bool now = false,
  }) async {
    _record('tidyLegacyFiles');
    tidies.add((appVersion: appVersion, now: now));
    final path = _pathForWallet[wallet.id]!;
    final state = migrationStates[path];
    if (state == null || !state.accepted || !(now || tidyDue)) return false;
    for (final name in _legacyNames(path)) {
      final file = File(name);
      if (state.unusedFiles.contains(name.split('/').last)) continue;
      if (file.existsSync()) file.deleteSync();
    }
    migrationStates.remove(path);
    return true;
  }

  @override
  Future<int> walletStatus(NativeHandle wallet) async =>
      _walletStatuses[wallet.id] ?? ((errorStrings[wallet.id] ?? '').isEmpty ? 0 : 1);

  @override
  Future<void> init(
    NativeHandle wallet, {
    required String daemonAddress,
    required String proxyAddress,
    required bool useSsl,
    required bool lightWallet,
  }) async {
    initCalls.add((daemonAddress: daemonAddress, useSsl: useSsl));
    _record('init');
  }

  @override
  bool addressValid(String address, int networkType) {
    addressValidCalls.add((address: address, networkType: networkType));
    return addressValidator(address, networkType) ||
        address == defaultAddress ||
        _issued.contains(address);
  }

  @override
  Future<bool> connectToDaemon(NativeHandle wallet) async {
    _record('connectToDaemon');
    final error = connectToDaemonError;
    if (error != null) errorStrings[wallet.id] = error;
    return connectToDaemonResult;
  }

  @override
  Future<int> connected(NativeHandle wallet) async => connectedValue;

  @override
  Future<bool> synchronized(NativeHandle wallet) async => synchronizedValue;

  @override
  Future<int> blockChainHeight(NativeHandle wallet) async => walletHeight;

  @override
  Future<int> daemonBlockChainHeight(NativeHandle wallet) async {
    _record('daemonBlockChainHeight');
    if (daemonHeightStarted != null && !daemonHeightStarted!.isCompleted) {
      daemonHeightStarted!.complete();
    }
    final gate = pauseNextDaemonHeight;
    if (gate != null) {
      pauseNextDaemonHeight = null;
      await gate.future;
    }
    return chainHeight;
  }

  @override
  Future<NativeWalletStats> walletStats(NativeHandle wallet, {int accountIndex = 0}) async {
    _record('walletStats');
    if (walletStatsStarted != null && !walletStatsStarted!.isCompleted) {
      walletStatsStarted!.complete();
    }
    final gate = pauseNextWalletStats;
    if (gate != null) {
      pauseNextWalletStats = null;
      await gate.future;
    }
    return NativeWalletStats(
      synchronized: synchronizedValue,
      blockChainHeight: walletHeight,
      balance: balanceValue,
      unlockedBalance: unlockedBalanceValue,
      notSent: notSentValue,
    );
  }

  // ----- Background sync -----

  /// What [getBackgroundSyncType] reports, **per wallet path**. Absent ⇒ `off`,
  /// which is what a wallet that has never been set up returns.
  ///
  /// Keyed on the path rather than the handle because that is where a backend
  /// keeps it: the type lives in the wallet file, so it survives a close and a
  /// re-open, which is the whole reason the setup call can be made once instead
  /// of on every open.
  final Map<String, MoneroBackgroundSyncType> backgroundSyncTypes = {};

  /// Every [setupBackgroundSync] call, in order.
  final List<({MoneroBackgroundSyncType type, String walletPassword})> backgroundSyncSetups = [];

  /// The view-only copies there are: each one's key, by the wallet's path.
  /// Written by [setupBackgroundSync], and by a test directly.
  final Map<String, String> backgroundKeys = {};

  /// Wallet handles that came from [openBackgroundWallet], i.e. what
  /// [isBackgroundWallet] answers true for.
  final Set<int> _backgroundWallets = {};

  /// When set, `off` leaves the copy set up while reporting success, as a
  /// backend that ignores it does.
  bool ignoreOffType = false;

  /// Thrown by [setupBackgroundSync] when set.
  Object? backgroundSetupError;

  @override
  Future<String?> setupBackgroundSync(
    NativeHandle wallet, {
    required MoneroBackgroundSyncType type,
    required String walletPassword,
  }) async {
    _record('setupBackgroundSync');
    backgroundSyncSetups.add((type: type, walletPassword: walletPassword));
    if (backgroundSetupError case final error?) throw error;
    final path = _pathForWallet[wallet.id]!;
    if (type == MoneroBackgroundSyncType.off) {
      if (ignoreOffType) return null;
      backgroundSyncTypes[path] = type;
      backgroundKeys.remove(path);
      return null;
    }
    backgroundSyncTypes[path] = type;
    return backgroundKeys[path] = 'background-key-${_newId()}';
  }

  @override
  Future<String?> backgroundKey(NativeHandle wallet) async =>
      backgroundKeys[_pathForWallet[wallet.id]];

  @override
  Future<MoneroBackgroundSyncType> getBackgroundSyncType(NativeHandle wallet) async {
    _record('getBackgroundSyncType');
    final path = _pathForWallet[wallet.id];
    if (path == null) return MoneroBackgroundSyncType.off;
    return backgroundSyncTypes[path] ?? MoneroBackgroundSyncType.off;
  }

  @override
  Future<bool> isBackgroundWallet(NativeHandle wallet) async =>
      _backgroundWallets.contains(wallet.id);

  /// Main wallets in background mode ([startBackgroundSync]): no spend key
  /// until [stopBackgroundSync].
  final Set<int> backgroundSyncing = {};

  /// The password each wallet handle was opened with, which
  /// [stopBackgroundSync] checks, as the backend checks it against the wallet
  /// file.
  final Map<int, String> walletPasswords = {};

  @override
  Future<bool> startBackgroundSync(NativeHandle wallet) async {
    _record('startBackgroundSync');
    final path = _pathForWallet[wallet.id];
    // The backend refuses a wallet never set up, and a background wallet,
    // which is always in this mode.
    if (_backgroundWallets.contains(wallet.id) ||
        path == null ||
        backgroundSyncTypes[path] != MoneroBackgroundSyncType.customPassword) {
      errorStrings[wallet.id] = 'must setup background sync first before using background sync';
      return false;
    }
    backgroundSyncing.add(wallet.id);
    return true;
  }

  @override
  Future<bool> stopBackgroundSync(NativeHandle wallet, {required String walletPassword}) async {
    _record('stopBackgroundSync');
    if (walletPasswords[wallet.id] != walletPassword) {
      errorStrings[wallet.id] = 'invalid password';
      return false;
    }
    backgroundSyncing.remove(wallet.id);
    return true;
  }

  @override
  Future<bool> refresh(NativeHandle wallet) async {
    _record('refresh');
    final error = refreshErrorString;
    if (error != null) {
      if (error.isEmpty) {
        errorStrings.remove(wallet.id);
      } else {
        errorStrings[wallet.id] = error;
      }
    }
    return refreshResult;
  }

  @override
  Future<void> startRefresh(NativeHandle wallet) async => _record('startRefresh');

  @override
  Future<void> pauseRefresh(NativeHandle wallet) async => _record('pauseRefresh');

  @override
  Future<void> setAutoRefreshInterval(NativeHandle wallet, int millis) async =>
      _record('setAutoRefreshInterval');

  /// When true, [store] throws — to exercise post-broadcast bookkeeping failures.
  bool storeThrows = false;

  @override
  Future<bool> store(NativeHandle wallet) async {
    _record('store');
    if (storeThrows) throw Exception('fake store failure');
    return true;
  }

  /// When true, [setPassword] fails as the contract reports it: false, with a
  /// reason in the error string.
  bool setPasswordFails = false;

  @override
  Future<bool> setPassword(NativeHandle wallet, String password) async {
    _record('setPassword');
    if (setPasswordFails) {
      errorStrings[wallet.id] = 'fake setPassword failure';
      return false;
    }
    walletPasswords[wallet.id] = password;
    final keys = _keys(_pathForWallet[wallet.id]!);
    if (keys.existsSync()) {
      keys.writeAsStringSync(jsonEncode({..._read(keys)!, 'password': password}));
    }
    return true;
  }

  /// The wallet file's cache attributes, kept across close and reopen like the
  /// file itself.
  final Map<String, String> cacheAttributes = {};

  @override
  Future<String> cacheAttribute(NativeHandle wallet, String key) async =>
      cacheAttributes[key] ?? '';

  @override
  Future<bool> setCacheAttribute(NativeHandle wallet, String key, String value) async {
    _record('setCacheAttribute');
    cacheAttributes[key] = value;
    return true;
  }

  @override
  Future<BigInt> balance(NativeHandle wallet, {int accountIndex = 0}) async => balanceValue;

  @override
  Future<BigInt> unlockedBalance(NativeHandle wallet, {int accountIndex = 0}) async =>
      unlockedBalanceValue;

  String _issue(String address) {
    _issued.add(address);
    return address;
  }

  @override
  Future<String> address(NativeHandle wallet, {int accountIndex = 0, int addressIndex = 0}) async {
    addressIndexRequests.add(addressIndex);
    final seed = _seedForWallet[wallet.id];
    if (seed != null && addressesBySeed.containsKey(seed)) {
      return _issue(addressesBySeed[seed]!);
    }
    if (seed != null) {
      // Stable per seed, so "restoring the same seed gives the same address"
      // is a property the fake actually exhibits.
      return _issue(
        addressesBySeed.putIfAbsent(
          seed,
          // No 0: it is not in base58.
          () => '4${seed.hashCode.abs()}'.replaceAll('0', 'B').padRight(95, 'B'),
        ),
      );
    }
    return _issue(defaultAddress);
  }

  @override
  Future<String> seed(NativeHandle wallet, {String seedOffset = ''}) async =>
      _seedForWallet[wallet.id] ?? '';

  /// Recorded, unlike its siblings: a caller that refuses to transmit the view
  /// key must not read it out of the wallet either, and `countOf` is how a test
  /// pins that ordering.
  @override
  Future<String> secretViewKey(NativeHandle wallet) async {
    _record('secretViewKey');
    return secretViewKeyValue;
  }

  /// The all-zero spend key a background wallet reports here.
  ///
  /// Not a fake convenience: a wallet with no spend key in it answers with no
  /// key ([MoneroBackend.secretSpendKey]), and the null key is wallet2's way of
  /// saying so (its background keys file is written with `forget_spend_key()`
  /// applied). That is the usual way to detect a view-only wallet
  /// (`int.tryParse(secretSpendKey()) == 0`), and it proves a background run
  /// holds no spendable key rather than merely having been handed a different
  /// password.
  static const nullSpendKey = '0000000000000000000000000000000000000000000000000000000000000000';

  @override
  Future<String> secretSpendKey(NativeHandle wallet) async {
    _record('secretSpendKey');
    return _backgroundWallets.contains(wallet.id) || backgroundSyncing.contains(wallet.id)
        ? nullSpendKey
        : secretSpendKeyValue;
  }

  @override
  Future<String> publicViewKey(NativeHandle wallet) async => publicViewKeyValue;

  @override
  Future<String> publicSpendKey(NativeHandle wallet) async => publicSpendKeyValue;

  @override
  Future<String> getPolyseed(NativeHandle wallet, {String passphrase = ''}) async {
    final seed = _seedForWallet[wallet.id] ?? '';
    // A wallet built from a 16-word seed reports a polyseed; anything else
    // reports none, which is what the rebuild path keys on.
    return seed.split(' ').length == 16 ? seed : '';
  }

  @override
  Future<int> getRefreshFromBlockHeight(NativeHandle wallet) async => refreshFromBlockHeight;

  @override
  Future<void> setRefreshFromBlockHeight(NativeHandle wallet, int height) async {
    _record('setRefreshFromBlockHeight');
    setRefreshHeights.add(height);
    refreshFromBlockHeight = height;
  }

  @override
  Future<bool> setCaFilePath(NativeHandle wallet, String path) async {
    caFilePaths.add(path);
    _record('setCaFilePath');
    return setCaFilePathResult;
  }

  @override
  Future<BigInt?> estimateTransactionFee(
    NativeHandle wallet, {
    required List<String> destinations,
    required List<BigInt> amounts,
    int priority = 0,
  }) async {
    _record('estimateTransactionFee');
    final err = feeEstimateError;
    if (err != null) throw err;
    return feeEstimate;
  }

  // ----- Transactions -----

  @override
  Future<NativeHandle> history(NativeHandle wallet) async => NativeHandle(_newId());

  @override
  Future<void> historyRefresh(NativeHandle history) async {
    _record('historyRefresh');
    final gate = pauseNextHistoryRefresh;
    if (gate == null) return;
    pauseNextHistoryRefresh = null;
    historyRefreshStarted?.complete();
    await gate.future;
  }

  /// When set, the next [historyRefresh] completes [historyRefreshStarted] and
  /// waits for it: a history read under way.
  Completer<void>? pauseNextHistoryRefresh;
  Completer<void>? historyRefreshStarted;

  @override
  Future<List<NativeTxInfo>> historyTransactions(
    NativeHandle wallet,
    NativeHandle history, {
    Map<String, String> knownTxKeys = const {},
    bool withTxKeys = true,
  }) async {
    _record('historyTransactions');
    if (!withTxKeys) {
      // What a background wallet forces: asking for a key there sets an error on
      // the wallet for every transaction. Recording nothing is the assertion.
      return [for (final tx in transactions) _withKey(tx, '')];
    }
    return [
      for (final tx in transactions)
        if (knownTxKeys.containsKey(tx.hash))
          _withKey(tx, knownTxKeys[tx.hash]!)
        else
          () {
            txKeyRequests.add(tx.hash);
            return tx;
          }(),
    ];
  }

  static NativeTxInfo _withKey(NativeTxInfo tx, String key) => NativeTxInfo(
    direction: tx.direction,
    hash: tx.hash,
    amount: tx.amount,
    fee: tx.fee,
    timestamp: tx.timestamp,
    blockHeight: tx.blockHeight,
    confirmations: tx.confirmations,
    subaddrAccount: tx.subaddrAccount,
    subaddrIndex: tx.subaddrIndex,
    isPending: tx.isPending,
    isFailed: tx.isFailed,
    isUnanswered: tx.isUnanswered,
    paymentId: tx.paymentId,
    txKey: key,
    // Carried, not dropped. Rebuilding without this quietly emptied the
    // destinations of every transaction whose key was already cached, which is
    // every transaction after the first read.
    destinations: tx.destinations,
  );

  /// Hashes the transaction key was read for. The key comes off the wallet
  /// rather than the history entry, so a caller that forgets to pass the wallet
  /// handle silently loses it.
  final List<String> txKeyRequests = [];

  /// Every `createTransaction` request, in order.
  ///
  /// Recorded rather than merely counted because of [MoneroTxRequest.isSweepAll]:
  /// the backend decides between "send this amount" and "send everything, minus
  /// the fee it works out" from that flag alone, and the amount it is passed
  /// alongside is meaningless for a sweep. A caller that drops the flag builds a
  /// transaction for whatever the send screen passed instead, zero, and
  /// nothing else in the call looks wrong.
  final List<MoneroTxRequest> createTransactionRequests = [];

  @override
  Future<NativeHandle> createTransaction(
    NativeHandle wallet, {
    required List<String> destinations,
    required List<BigInt> amounts,
    required bool isSweepAll,
    required int mixinCount,
    int priority = 0,
    int subaddrAccount = 0,
  }) async {
    _record('createTransaction');
    createTransactionRequests.add(
      MoneroTxRequest(
        destinations: List.unmodifiable(destinations),
        amounts: List.unmodifiable(amounts),
        isSweepAll: isSweepAll,
        mixinCount: mixinCount,
        priority: priority,
        subaddrAccount: subaddrAccount,
      ),
    );
    return NativeHandle(_newId());
  }

  BigInt pendingAmount = BigInt.zero;
  BigInt pendingFee = BigInt.zero;
  String pendingError = '';

  /// How a commit ends; null: with an exception, as for a transaction handle
  /// the backend no longer knows.
  CommitOutcome? commitOutcome = CommitOutcome.taken;

  @override
  Future<BigInt> pendingTxAmount(NativeHandle tx) async => pendingAmount;

  @override
  Future<BigInt> pendingTxFee(NativeHandle tx) async => pendingFee;

  @override
  Future<String> pendingTxErrorString(NativeHandle tx) async =>
      refusedSendWentOut ? 'a refused payment went out' : pendingError;

  /// Every build stops, until the user is told, because of a refused send that
  /// went out after all.
  bool refusedSendWentOut = false;

  @override
  Future<bool> stoppedByRefusedSend(NativeHandle tx) async => refusedSendWentOut;

  @override
  Future<void> toldOfRefusedSends(NativeHandle wallet) async => refusedSendWentOut = false;

  /// What `pendingTxIds` answers.
  List<String> pendingIds = const [];

  /// What `txKey` answers, by txid.
  final Map<String, String> committedTxKeys = {};

  @override
  Future<List<String>> pendingTxIds(NativeHandle tx) async => pendingIds;

  @override
  Future<CommitOutcome> commitPendingTx(NativeHandle tx) async {
    _record('commitPendingTx');
    return commitOutcome ?? (throw Exception('unknown transaction handle'));
  }

  /// The sends the server says it does not have; null: it cannot be asked.
  Set<String>? lackedTxs = {};

  @override
  Future<bool> serverLacksTx(NativeHandle wallet, String txid) async =>
      (lackedTxs ?? (throw Exception('could not connect'))).contains(txid);

  /// Every [resendTx], and how it ends.
  final List<String> resent = [];
  CommitOutcome resendOutcome = CommitOutcome.taken;

  @override
  Future<CommitOutcome> resendTx(NativeHandle wallet, String txid) async {
    resent.add(txid);
    return resendOutcome;
  }

  @override
  Future<String> txKey(NativeHandle wallet, String txid) async {
    _record('txKey');
    return committedTxKeys[txid] ?? '';
  }
}

/// One recorded `createTransaction` call, as the backend received it.
class MoneroTxRequest {
  const MoneroTxRequest({
    required this.destinations,
    required this.amounts,
    required this.isSweepAll,
    required this.mixinCount,
    required this.priority,
    required this.subaddrAccount,
  });

  final List<String> destinations;

  /// Piconero, per destination. Ignored by the backend when [isSweepAll] is
  /// set.
  final List<BigInt> amounts;

  /// Send everything, less the fee the backend computes for the transaction it
  /// builds. A sweep therefore has exactly one destination and no change.
  final bool isSweepAll;

  final int mixinCount;
  final int priority;
  final int subaddrAccount;

  /// Redacted; this type names a destination and an amount.
  @override
  String toString() =>
      'MoneroTxRequest(${destinations.length} dest, sweep=$isSweepAll, '
      'mixin=$mixinCount, prio=$priority, account=$subaddrAccount)';
}
