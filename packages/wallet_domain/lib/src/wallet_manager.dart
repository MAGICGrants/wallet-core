import 'dart:async';

import 'package:bip39/bip39.dart' as bip39;
import 'package:flutter/foundation.dart';
import 'package:wallet_infra/wallet_infra.dart';

import 'app_config.dart';
import 'app_session.dart';
import 'crypto_wallet.dart';
import 'guard_upgrade_files.dart';
import 'labels/address_label_store.dart';
import 'metadata_backup.dart';
import 'seed/monero_seed_codec.dart';
import 'seed/seed.dart';
import 'seed/seed_policy.dart';
import 'stores/seed_check_store.dart';
import 'stores/seed_store.dart';
import 'wallet_files.dart';
import 'wallet_password_guard.dart';
import 'wallet_password_store.dart';

/// Supplies the coins this app supports. Called once, at construction.
///
/// **App-owned, not compiled in.** A multicoin app registers Monero, Bitcoin,
/// Ethereum and the tokens; a Monero-only app registers Monero and never links
/// the others. Beyond binary size, that keeps its audit surface small.
///
/// **Must return freshly constructed wallets on every call.** A [WalletManager]
/// takes ownership of what it is given and disposes it, and two managers can
/// exist over the same registry; `runTxNotifier` builds a throwaway probe
/// manager, disposes it, then builds the real one. A registry that hands out a
/// captured list gives the second manager already-disposed wallets, which throw
/// on `addListener`.
typedef CoinRegistry = List<CryptoWallet> Function();

/// Preference keys owned by the domain layer.
class DomainPreferenceKeys {
  DomainPreferenceKeys._();

  static const testnetCoinsEnabled = 'testnetCoinsEnabled';

  /// App Lock's old on/off switch. App Lock is always on now; the key is only
  /// removed with the wallet.
  static const legacyAppLockEnabled = 'appLockEnabled';
}

/// Top-level state holder shared by every screen.
///
/// Owns every registered [CryptoWallet] and orchestrates the flows that touch
/// all of them: opening from a stored password, restoring from a seed,
/// deleting. Each child wallet is its own [ChangeNotifier]; the manager
/// re-broadcasts their notifications (debounced) so widgets watching only the
/// manager still update.
class WalletManager with ChangeNotifier {
  WalletManager({required CoinRegistry coins}) : _wallets = {} {
    for (final wallet in coins()) {
      _register(wallet);
    }
  }

  final Map<String, CryptoWallet> _wallets;

  /// Installed by an app that keeps the generated (mobile) password somewhere
  /// safer than the keystore; see [WalletPasswordGuard]. Null keeps the
  /// keystore behaviour.
  static WalletPasswordGuard? passwordGuard;

  String? _walletPassword;

  /// The wallet password, while the wallet is unlocked. Every change reaches
  /// the address labels, which are encrypted with it ([AddressLabelKey]): they
  /// open when it arrives and close when it goes.
  String? get _password => _walletPassword;
  set _password(String? value) {
    _walletPassword = value;
    AddressLabelKey.password = value;
  }

  /// Where [_password] came from.
  _PasswordSource _passwordSource = _PasswordSource.typed;

  bool _testnetCoinsEnabled = false;
  Timer? _notifyDebounce;

  SeedPolicy get _seedPolicy => WalletAppConfig.instance.seedPolicy;

  void _register(CryptoWallet wallet) {
    _wallets[wallet.coinSymbol.toUpperCase()] = wallet;
    wallet.addListener(_onWalletChanged);
  }

  /// Coalesces a burst of per-wallet notifications into one rebuild. With
  /// several coins syncing at once this is the difference between a handful of
  /// rebuilds and hundreds.
  void _onWalletChanged() {
    _notifyDebounce?.cancel();
    _notifyDebounce = Timer(const Duration(milliseconds: 100), notifyListeners);
  }

  // ----- Visibility -----

  Future<void> loadPreferences() async {
    _testnetCoinsEnabled =
        await SharedPreferencesService.get<bool>(DomainPreferenceKeys.testnetCoinsEnabled) ?? false;
    _applyTestnetVisibility();
    notifyListeners();
  }

  bool get testnetCoinsEnabled => _testnetCoinsEnabled;

  Future<void> setTestnetCoinsEnabled(bool enabled) async {
    if (_testnetCoinsEnabled == enabled) return;
    _testnetCoinsEnabled = enabled;
    await SharedPreferencesService.set<bool>(DomainPreferenceKeys.testnetCoinsEnabled, enabled);
    _applyTestnetVisibility();
    notifyListeners();
    if (enabled && _password != null) openWalletFilesAndSync();
  }

  void _applyTestnetVisibility() {
    for (final w in _wallets.values) {
      if (w.isTestnet) w.setEnabledInApp(_testnetCoinsEnabled);
    }
  }

  bool _isVisible(CryptoWallet w) => !w.isTestnet || _testnetCoinsEnabled;

  Iterable<CryptoWallet> get _visibleWallets => _wallets.values.where(_isVisible);

  // ----- Public surface -----

  Map<String, CryptoWallet> get wallets => Map.unmodifiable(_wallets);
  List<CryptoWallet> get allWallets => List.unmodifiable(_visibleWallets);
  List<CryptoWallet> get activeWallets =>
      _visibleWallets.where((w) => w.isActive).toList(growable: false);
  List<CryptoWallet> get loadedWallets =>
      _visibleWallets.where((w) => w.isLoaded).toList(growable: false);

  CryptoWallet? getWallet(String coinSymbol) {
    final wallet = _wallets[coinSymbol.toUpperCase()];
    if (wallet == null || !_isVisible(wallet)) return null;
    return wallet;
  }

  // ----- Password -----

  bool get hasPassword => _password != null;

  /// The in-memory password, for a [passwordGuard]'s own set-up and release
  /// (moving it between the keystore and the guard). Null while locked. Not
  /// for anything else.
  String? get passwordForGuard => _password;

  void setWalletPassword(String password) => _setPassword(password, _PasswordSource.typed);

  /// Sets the in-memory password and, with it, the cost of encrypting files
  /// under it: [WalletFileCrypto.typedPasswordIterations] for one the user
  /// typed, the lower [WalletFileCrypto.generatedPasswordIterations] for a
  /// generated or seed-derived one, which nobody can guess anyway.
  void _setPassword(String? password, _PasswordSource source) {
    if (password != null && isUnattendedRun) {
      log(LogLevel.error, '[WalletManager] An unattended run was handed the wallet password');
      return;
    }
    _password = password;
    _passwordSource = source;
    if (password != null) _useFileCost(typed: source == _PasswordSource.typed);
  }

  static void _useFileCost({required bool typed}) {
    WalletFileCrypto.walletPasswordIterations = typed
        ? WalletFileCrypto.typedPasswordIterations
        : WalletFileCrypto.generatedPasswordIterations;
  }

  /// True if [password] decrypts the stored seed.
  Future<bool> verifyWalletPassword(String password) async {
    try {
      return await SeedStore.load(password) != null;
    } catch (_) {
      return false;
    }
  }

  /// The Linux and Windows unlock: true if the typed [password] is right.
  ///
  /// What it opens is the [WalletPasswordStore]'s business: the wallet
  /// password kept in `wallet.key`, or for an older wallet the typed password
  /// itself. With a [passwordGuard] engaged (security keys on) it only proves
  /// the typed password: this returns true with no password in memory, and the
  /// guard's own unlock comes next ([isPasswordGuarded], then
  /// [unlockWithGuardedPassword]).
  ///
  /// A wallet with neither a `wallet.key` nor a stored seed has nothing to
  /// prove the password with but its own files, so there the wallet is opened
  /// here, and one that does not open means a wrong password. Throws
  /// [WalletFileException] when the files did not say: a file the system would
  /// not read, or one from a newer version.
  Future<bool> unlockWithTypedPassword(String password) async {
    await _settleInterruptedRestore();
    await _settleTypedGuardUpgrade();
    final opened = await WalletPasswordStore.current.unlockTyped(password, guard: passwordGuard);
    switch (opened.kind) {
      case TypedUnlockKind.wrongPassword:
        return false;
      case TypedUnlockKind.engaged:
        _password = null;
      case TypedUnlockKind.unlocked:
        _setPassword(
          opened.walletPassword,
          opened.walletPasswordIsTyped ? _PasswordSource.typed : _PasswordSource.guard,
        );
        if (!opened.proven) return _provePasswordByOpening();
    }
    return true;
  }

  /// Opens the wallets with the password just typed, which nothing else can
  /// check; false, with the password forgotten, when they are under another.
  Future<bool> _provePasswordByOpening() async {
    await _openWalletFiles();
    if (loadedWallets.isNotEmpty) return true;
    final problem = _openProblem;
    _password = null;
    WalletPasswordStore.current.endSession();
    // Also drops the caches the wrong password read as empty.
    await _closeWallets();
    switch (problem?.problem) {
      case WalletFileProblem.newer ||
          WalletFileProblem.io ||
          WalletFileProblem.damaged ||
          WalletFileProblem.alreadyOpen:
        throw problem!;
      default:
        return false;
    }
  }

  /// Re-authentication on Linux and Windows: true if [password] is the one the
  /// user unlocks with (with security keys on, FHSE's outer password), checked
  /// without changing what is unlocked or held.
  Future<bool> checkTypedPassword(String password) =>
      WalletPasswordStore.current.checkTyped(password, guard: passwordGuard);

  /// Mints a random password. Used on mobile, where the user authenticates via
  /// the device rather than typing one; [restoreAll] persists it to the
  /// keystore.
  void useGeneratedPassword() => _setPassword(genWalletPassword(), _PasswordSource.generated);

  /// Drops the in-memory password, as a lock would, without closing anything.
  /// The apps lock through [lockSpend] and [fullyLock].
  @visibleForTesting
  void clearPassword() => _password = null;

  /// Whether an engaged [passwordGuard] holds the password, so the keystore
  /// has none and an open needs [unlockWithGuardedPassword] first.
  Future<bool> isPasswordGuarded() async => await passwordGuard?.isEngaged() ?? false;

  /// Takes the password a [passwordGuard] released once the user unlocked it,
  /// for this session. Held in memory only, across App Lock relocks, until
  /// [fullyLock].
  ///
  /// Throws [StateError], taking nothing, when the keystore still keeps a
  /// different password: the guard is then not this wallet's (left by an
  /// earlier wallet whose delete was cut short), and the kept copy is what
  /// still opens this one.
  Future<void> unlockWithGuardedPassword(String password) async {
    final store = WalletPasswordStore.current;
    String? copy;
    try {
      copy = await store.readCopy();
    } catch (e) {
      log(LogLevel.error, '[WalletManager] Failed to read the kept password: $e');
    }
    if (copy != null && copy != password) {
      throw StateError("The password guard does not hold this wallet's password");
    }
    _setPassword(password, _PasswordSource.guard);
    // Engaging a guard writes the guard first and deletes the kept copy last,
    // so a crash in between leaves both, holding the same password. The guard
    // has just proven it works; finish the delete. (On Linux and Windows the
    // copy is `wallet.key`, which [WalletPasswordStore.readCopy] never returns.)
    try {
      await store.deleteCopy();
    } catch (e) {
      log(LogLevel.error, '[WalletManager] Failed to delete the kept password: $e');
    }
  }

  /// Has every open wallet keep what an unattended run needs to check in
  /// without the password (see [CryptoWallet.prepareViewOnly]). Call when a
  /// [passwordGuard] engages, before the keystore copy goes; otherwise
  /// [applyViewOnlySetting] keeps it in step with the toggles.
  Future<void> prepareViewOnlyAll() async {
    await Future.wait([
      for (final w in loadedWallets)
        w.prepareViewOnly().catchError((Object e) {
          log(LogLevel.warn, 'prepareViewOnly failed: $e', coin: w.coinSymbol);
        }),
    ]);
  }

  /// Undoes [prepareViewOnlyAll]; see [applyViewOnlySetting] for when.
  Future<void> forgetViewOnlyAll() async {
    await Future.wait([
      for (final w in _wallets.values)
        w.forgetViewOnly().catchError((Object e) {
          log(LogLevel.warn, 'forgetViewOnly failed: $e', coin: w.coinSymbol);
        }),
    ]);
  }

  /// Keeps the view-only material ([prepareViewOnlyAll]) in step with what runs
  /// without the user: kept while any unattended run is on
  /// ([unattendedRunsEnabled]: any Sync Frequency but off) or security keys
  /// are (an unattended run there has nothing else), forgotten otherwise. Runs
  /// after every open with the password; best effort.
  ///
  /// Every unattended run is view-only, keys or not ([isUnattendedRun]), so
  /// without this material it can check nothing.
  Future<void> applyViewOnlySetting() async {
    if (isUnattendedRun || _password == null) return;
    // Only where the keystore holds the password (Android, iOS, macOS). Linux
    // and Windows run nothing in the background, and their keystores are weak:
    // a Bitcoin xpub there would show the account's whole history for nothing.
    if (!WalletSecrets.holdsWalletPassword) return;
    try {
      if (await unattendedRunsEnabled() || await isPasswordGuarded()) {
        await prepareViewOnlyAll();
      } else {
        await forgetViewOnlyAll();
      }
    } catch (e) {
      log(LogLevel.warn, '[WalletManager] Could not update the view-only material: $e');
    }
  }

  /// After the user changes Sync Frequency: sets up or removes
  /// Monero's view-only background copy ([applyBackgroundSyncSettingAll]) and
  /// the other coins' view-only material ([applyViewOnlySetting]) now, so the
  /// next background run finds them, rather than at the next launch.
  Future<void> applySyncSettings() async {
    await applyBackgroundSyncSettingAll();
    await applyViewOnlySetting();
  }

  /// Closes every wallet and forgets the password and everything decrypted
  /// with it, keeping the files. The next open needs the password again: from
  /// the keystore, the typed password, or for a guarded password, from
  /// unlocking the guard.
  ///
  /// App Lock alone only covers the screen; this is the lock that takes the
  /// key out of memory.
  Future<void> fullyLock() => _locking(_fullyLock);

  /// How many locks there have been: whoever waits for something can tell
  /// afterwards whether one came meanwhile.
  int get lockCount => _locks;

  /// The lock under way, if any ([_openWalletFiles]).
  Future<void>? _lockInFlight;

  Future<void> _locking(Future<void> Function() lock) {
    final locked = lock();
    final before = _lockInFlight;
    final settled = locked.then((_) {}, onError: (Object _) {});
    late final Future<void> under;
    under = (before == null ? settled : Future.wait([before, settled])).whenComplete(() {
      if (identical(_lockInFlight, under)) _lockInFlight = null;
    });
    _lockInFlight = under;
    return locked;
  }

  Future<void> _fullyLock() async {
    // A security-key upgrade or a move from an earlier version's files finishes
    // first ([_filesInFlight]). Only then an await: with none under way, the
    // password goes before this yields.
    final files = _filesInFlight;
    if (files != null) await files;
    AppSession.lock();
    // The password goes first, before the slow part (each close stores its
    // wallet). Nothing below needs it: every wallet closes with its own cache
    // password and native state. And nothing else can use it meanwhile.
    _locks++;
    _password = null;
    WalletPasswordStore.current.endSession();
    // Side by side: nothing of one may keep a key of the other in memory.
    await Future.wait([_closeBackup(), _closeWallets()]);
    notifyListeners();
  }

  Future<void> _closeWallets() => Future.wait([
    for (final w in _wallets.values)
      w.close().catchError((Object e) {
        log(LogLevel.warn, 'close failed: $e', coin: w.coinSymbol);
      }),
  ]);

  /// The spend wallet locks: the wallet password leaves memory, and every open
  /// wallet drops its spending keys ([CryptoWallet.enterViewOnly]). Monero on a
  /// node keeps scanning with its view key (wallet2's background mode, when its
  /// view-only copy is set up), Bitcoin keeps watching with the account xpub and
  /// Ethereum with the address; anything else closes. [AppSession] locks first.
  ///
  /// When: App Lock locking with security keys off ([armAppLockRelock]); the
  /// full lock with security keys on, when Continuous Sync keeps the app
  /// running (otherwise [fullyLock] closes everything). The next open with the
  /// password ([unlockSpend], [openWalletFilesAndSync]) takes the keys back.
  Future<void> lockSpend() => _locking(_lockSpend);

  Future<void> _lockSpend() async {
    // As in [fullyLock]: work on the files under way finishes first.
    final files = _filesInFlight;
    if (files != null) await files;
    AppSession.lock();
    // The password first, as in [fullyLock]: nothing below needs it.
    _locks++;
    _password = null;
    WalletPasswordStore.current.endSession();
    await Future.wait([
      _closeBackup(),
      for (final w in _wallets.values)
        w.enterViewOnly().catchError((Object e) {
          log(LogLevel.warn, 'locking the spend wallet failed: $e', coin: w.coinSymbol);
        }),
    ]);
    notifyListeners();
  }

  /// Whether a wallet is waiting for the password: view-only since
  /// [lockSpend], or not open.
  bool get isSpendLocked => _visibleWallets.any((w) => w.isViewOnly || !w.isLoaded);

  /// After the password is back: wallets [lockSpend] left view-only take their
  /// keys back (Monero replays what it watched), and closed ones open again,
  /// then everything syncs. Joins an open under way.
  Future<void> unlockSpend() async {
    if (isUnattendedRun || _password == null) return;
    await _openWalletFiles();
    syncInBackground();
    notifyListeners();
  }

  /// Locks App Lock: the app has been away for its "Lock after" time.
  ///
  /// Returns whether there is a wallet to lock (false during onboarding), and
  /// drops the in-memory password so nothing can be decrypted until the user
  /// authenticates again. App Lock is always on; how long the app may be away
  /// first is the app's setting.
  Future<bool> armAppLockRelock() async {
    if (!await _hasWalletOrUnknown()) return false;
    // From here until the user passes App Lock again, nothing may open a
    // screen or a payment link ([AppSession]).
    AppSession.lock();
    // With security keys off the spend wallet locks here: the password and
    // every spending key leave memory ([lockSpend]). A guarded password cannot
    // be read back from the keystore after a relock, so it stays in memory
    // until the full lock; App Lock is the screen in front of it. Linux and
    // Windows keep theirs too: it was typed and cannot be read back, and their
    // App Lock checks the password again rather than reopening.
    if (WalletSecrets.holdsWalletPassword && !await isPasswordGuarded()) await lockSpend();
    return true;
  }

  /// App Lock's way in when the device cannot confirm its owner (a biometric
  /// lockout, a prompt that keeps failing): true when [mnemonic] is this
  /// wallet's recovery phrase, checked against the stored seed. The password
  /// then stays in memory, or comes back from the keystore.
  ///
  /// False, with nothing loaded, for any other phrase. Never reads a guarded
  /// password: with security keys on and the wallet locked this is false, and
  /// the keys' own recovery is the way in.
  Future<bool> unlockWithRecoveryPhrase(String mnemonic) async {
    final SeedSource? typed;
    try {
      // A keyboard that capitalises the first word must not make it wrong.
      typed = SeedSource.detect(_phrase(mnemonic));
    } catch (_) {
      return false;
    }
    if (typed == null) return false;
    final password =
        _password ??
        (await isPasswordGuarded() ? null : await WalletPasswordStore.current.readCopy());
    if (password == null) return false;
    final ({SeedSource seed, RestorePoint from})? stored;
    try {
      stored = await SeedStore.load(password);
    } catch (e) {
      log(LogLevel.error, '[WalletManager] Failed to read stored seed: $e');
      return false;
    }
    if (stored == null) return false;
    // Both as `detect` writes them. A stored polyseed can be as an earlier
    // version took it, and an accented letter has two spellings in Unicode.
    final own = SeedSource.detect(_phrase(stored.seed.mnemonic)) ?? stored.seed;
    if (_phrase(own.mnemonic) != _phrase(typed.mnemonic)) return false;
    if (_password == null) _setPassword(password, _PasswordSource.generated);
    return true;
  }

  static String _phrase(String mnemonic) =>
      mnemonic.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');

  /// Takes the password from its kept copy, where one can be read without the
  /// user: the keystore. Always false on Linux and Windows, so nothing there
  /// opens or decrypts before the user types the password, and false behind an
  /// engaged guard, whose leftover copy (if any) is not read back.
  ///
  /// A copy in the keystore is generated or seed-derived, so files under it
  /// get the generated-password cost.
  Future<bool> loadStoredPassword() async {
    // Never in an unattended run: it checks in with view-only material.
    if (isUnattendedRun) return false;
    final locks = _locks;
    await _settleInterruptedRestore();
    if (await isPasswordGuarded()) return false;
    final stored = await WalletPasswordStore.current.readCopy();
    // Not back into memory behind a lock that came meanwhile.
    if (stored == null || _locks != locks) return false;
    _setPassword(stored, _PasswordSource.generated);
    return true;
  }

  /// The wallet password for work that goes on by itself: the one in memory, or
  /// else the kept copy. Null once a lock has taken it, until the user is back.
  Future<String?> _passwordForWork() async {
    final locked = _locks > 0 && !AppSession.isUnlocked;
    if (_password == null && !locked) await loadStoredPassword();
    return _password;
  }

  // ----- Lifecycle across all wallets -----

  /// The first thing a launch asks, before it shows a screen: finishes a
  /// delete, and settles a restore, that the app did not live to end, and says
  /// whether there is a wallet ([hasAnyExistingWallet]).
  ///
  /// Throws when the system would not say what files there are. That is not a
  /// no: the app shows the error and tries again, never the welcome screen.
  Future<bool> startUp() async {
    await _settleInterruptedDelete();
    await _settleInterruptedRestore();
    return hasAnyExistingWallet();
  }

  /// Whether there is a wallet: any coin's files, or the stored seed alone,
  /// which every coin's files can be made from. Not once its delete has begun
  /// ([WalletDeletion]), whatever is left. Only asks, so a background run may;
  /// throws as [startUp] does.
  Future<bool> hasAnyExistingWallet() async {
    if (await WalletDeletion.isPending()) return false;
    for (final w in _wallets.values) {
      if (await w.hasExistingWallet()) return true;
    }
    return SeedStore.exists();
  }

  /// [hasAnyExistingWallet] for a lock, which must also land when the files
  /// cannot be read just now.
  Future<bool> _hasWalletOrUnknown() async {
    try {
      return await hasAnyExistingWallet();
    } catch (e) {
      log(LogLevel.warn, '[WalletManager] Could not tell whether there is a wallet: $e');
      return true;
    }
  }

  Future<void> openAll({String? password, bool displayOnly = false}) async {
    if (isUnattendedRun) {
      assert(password == null, 'An unattended run never holds the wallet password');
      assert(
        _wallets.values.every((w) => w.unattended),
        'A manager is unattended for every coin or for none',
      );
      await loadCachedDisplayState();
      if (displayOnly) return;
      // A Periodic run or Continuous Sync: whatever the configuration, only view-only material (see [isUnattendedRun]). A coin
      // without it is skipped.
      await _openViewOnly();
      return;
    }

    if (password != null) setWalletPassword(password);

    final locks = _locks;
    await loadCachedDisplayState();
    // A lock came meanwhile: the password is not fetched again behind it.
    if (displayOnly || _locks != locks) return;

    if (_password == null && !await loadStoredPassword()) {
      log(LogLevel.warn, '[WalletManager] openAll called without a password');
      return;
    }

    await _openWalletFiles();
  }

  /// A run the user is not doing (a Periodic run, Continuous Sync): its
  /// wallets were marked
  /// [CryptoWallet.markUnattended] before opening. It holds view-only material
  /// only, whether or not security keys are on: it never loads the wallet
  /// password, never decrypts the seed store and never opens a wallet with its
  /// spend key ([openAll], [loadStoredPassword], [_setPassword]).
  bool get isUnattendedRun => _wallets.values.any((w) => w.unattended);

  Future<void> _openViewOnly() async {
    await Future.wait([
      for (final w in _visibleWallets)
        () async {
          try {
            if (!await w.openViewOnly()) {
              log(
                LogLevel.info,
                'No password and no view-only path; skipping.',
                coin: w.coinSymbol,
              );
            }
          } catch (e) {
            log(LogLevel.warn, 'View-only open failed: $e', coin: w.coinSymbol);
          }
        }(),
    ]);
  }

  /// Restores persisted connection settings and cached balances. Fast; meant
  /// to run before navigating to the home screen.
  Future<void> loadCachedDisplayState() async {
    await loadPreferences();

    await Future.wait(
      _visibleWallets.map((w) async {
        try {
          await w.loadPersistedConnection();
        } catch (e) {
          log(LogLevel.error, 'Failed to load connection: $e', coin: w.coinSymbol);
        }
      }),
    );

    // Cached balances live in the password-encrypted cache. App Lock is always
    // on, so nothing is decrypted before the user authenticates: without a
    // password in memory, hydration waits for the post-unlock open path. Linux
    // and Windows wait for the typed password the same way.
    await Future.wait(_visibleWallets.map(_hydrateWalletCache));
  }

  Future<void> _hydrateWalletCache(CryptoWallet w) async {
    if (_password == null) return;
    try {
      w.setCachePassword(_password);
      await w.loadCache();
      await w.loadPersistedSnapshot();
    } catch (e) {
      log(LogLevel.error, 'Failed to hydrate cache: $e', coin: w.coinSymbol);
    }
  }

  Future<void>? _openWalletFilesInFlight;

  /// [_locks] as [_openWalletFilesInFlight] began.
  int _openedAtLocks = 0;

  /// How many times [fullyLock] or [lockSpend] has dropped the password. An
  /// open that finds it moved since it began knows a lock landed meanwhile.
  int _locks = 0;

  /// Opens the wallets, joining an open under way.
  ///
  /// Not one that a lock has landed in: the lock waits for what it opened, and
  /// closes it again ([CryptoWallet.takingKeys]). An unlock right after waits
  /// for both, and then opens.
  Future<void> _openWalletFiles() async {
    while (true) {
      final lock = _lockInFlight;
      final open = _openWalletFilesInFlight;
      if (lock != null) {
        await lock;
      } else if (open == null) {
        break;
      } else if (_openedAtLocks == _locks) {
        return open;
      } else {
        try {
          await open;
        } catch (_) {}
      }
    }
    _openedAtLocks = _locks;
    late final Future<void> opening;
    opening = _openWalletFilesOnce().whenComplete(() {
      if (identical(_openWalletFilesInFlight, opening)) _openWalletFilesInFlight = null;
    });
    _openWalletFilesInFlight = opening;
    return opening;
  }

  /// Asked before this app opens its wallet files with the password, so
  /// nothing else in the process holds them: on Android, the Continuous Sync
  /// service lets go of its view-only copies first (wallet_background's
  /// `ForegroundSyncLink`). Null where nothing else can hold them.
  static Future<void> Function()? claimWalletFiles;

  /// Closes the native wallets an app isolate of this process left open when
  /// Android destroyed it, other than [exceptToken]'s (a live isolate's,
  /// [WalletIsolate.token]). Called by whoever takes the wallets next: the
  /// Continuous Sync service, or the app's next isolate. Installed by the app's
  /// bootstrap in every isolate (wallet_monero's `closeOrphanedMoneroWallets`);
  /// null where no coin keeps native wallets.
  static Future<void> Function({String? exceptToken})? closeOrphanedWallets;

  /// Work on the wallet files that a lock waits for, because it must not drop
  /// the password or close a wallet halfway through: a security-key upgrade, or
  /// a move from an earlier version's files.
  Future<void>? _filesInFlight;

  final Map<String, WalletFileException> _openProblems = {};
  WalletFileException? _openProblem;

  /// Why no wallet is open, after an open with the password that opened none;
  /// null otherwise. With this set there is nothing to show behind the unlock
  /// screen, which says what is wrong and offers a way on.
  WalletFileException? get openProblem => _openProblem;

  /// Why [coinSymbol] did not open, at the last open with the password.
  WalletFileException? openProblemFor(String coinSymbol) => _openProblems[coinSymbol.toUpperCase()];

  Future<void> _openWalletFilesOnce() async {
    final password = _password;
    final locks = _locks;
    if (isUnattendedRun || password == null) return;
    // Trying again: what was wrong the last time says nothing now.
    _openProblem = null;
    try {
      await claimWalletFiles?.call();
    } catch (e) {
      log(LogLevel.warn, '[WalletManager] Could not claim the wallet files: $e');
    }
    // A lock came during the wait. Nothing is open yet, and nothing opens.
    if (_locks != locks) return;
    // Wallets left view-only by [lockSpend] take their keys back first,
    // before the seed is read: a send right after an unlock waits on exactly
    // this ([CryptoWallet.leaveViewOnly]).
    final leaving = {
      for (final w in _visibleWallets)
        if (w.isViewOnly) w: w.leaveViewOnly(password),
    };
    // An upgrade to security keys the app did not live to finish is kept or
    // put back before anything else touches the files.
    await _settleGuardUpgrade(password, locks: locks);
    // Then a wallet still in an earlier version's files is moved over, and
    // the upgrade to security keys waits for the next launch: a wallet is
    // never moved and re-keyed in one go, so whichever of the two is cut
    // short finds the other's files whole.
    final migrating = await _migrationDue();
    // Set while a restore has replaced the stored seed but not yet every
    // coin's files ([restoreAll]).
    final finishingRestore = await WalletPasswordStore.current.hasPrevious();
    // One that is due copies the files, before any wallet file is opened: on
    // Windows an open Monero wallet locks its keys file.
    final upgrading =
        !migrating &&
        !finishingRestore &&
        await _guardUpgradeDue() &&
        await _backUpForGuardUpgrade();
    var storedSeed = await _loadStoredSeed();
    final restoring = finishingRestore ? storedSeed : null;

    // Fan out so per-wallet opens (each in its own isolate or FFI thread)
    // overlap. A failure in one wallet must not cancel the others.
    Future<void> openEach() async {
      _openProblems.clear();
      await Future.wait([
        for (final w in _visibleWallets)
          leaving.containsKey(w)
              ? _afterLeavingViewOnly(w, leaving[w]!, storedSeed, locks: locks)
              : _openOneWallet(w, storedSeed, locks: locks, finishingRestore: restoring != null),
      ]);
      _setOpenProblem(locked: _locks != locks);
    }

    if (migrating && _locks != locks) {
      // A lock landed first and took the password. Nothing has begun.
      log(LogLevel.info, '[WalletManager] A lock came first; the wallet moves at the next unlock');
      return;
    }
    // No await since the check: from here a lock waits for the move.
    final opening = openEach();
    if (migrating) _filesInFlight = opening;
    try {
      await opening;
    } finally {
      if (migrating) _filesInFlight = null;
    }
    if (restoring != null) await _finishRestoreIfWhole(restoring.seed);
    // With logging on, once per process: how long a key derivation
    // takes here, to choose the iteration counts from real numbers.
    unawaited(WalletFileCrypto.logDerivationTimes());

    if (upgrading && (_locks != locks || _openProblems.isNotEmpty)) {
      // A lock landed while the wallets opened, before the upgrade began,
      // and took the password it would move from. The wallets stay under
      // that password for the rest of the session, so copies left marked
      // would be put back at the next launch over everything it writes.
      // Nothing was re-keyed: they go now, and the upgrade is due again at
      // the next launch. The same when a wallet did not open: it would keep
      // the old password.
      log(LogLevel.info, '[WalletManager] The security-key upgrade waits for the next launch');
      try {
        await GuardUpgradeFiles.cancel();
      } catch (e) {
        log(LogLevel.error, '[WalletManager] Could not delete the upgrade copies: $e');
      }
    } else if (upgrading) {
      // No await since the check: from here a lock waits for the upgrade.
      final upgrade = _upgradeToGuard(storedSeed, from: password);
      _filesInFlight = upgrade;
      try {
        switch (await upgrade) {
          case _GuardUpgrade.kept:
            storedSeed = await _loadStoredSeed();
          case _GuardUpgrade.putBack:
            await openEach();
          case _GuardUpgrade.notDue:
            break;
        }
      } finally {
        _filesInFlight = null;
      }
    }

    // Not opened again behind a lock that landed meanwhile; an unlock since
    // then opens it as usual.
    if (storedSeed != null && _locks == locks && _password != null) _openBackup(storedSeed.seed);
    await applyViewOnlySetting();
  }

  /// Whether opening the wallets moves one over from an earlier version's files
  /// ([CryptoWallet.needsMigration]): an unlock that does takes a while, and
  /// the unlock screen waits for it. False when the files will not say; the
  /// open then reports why.
  Future<bool> migrationDue() => _migrationDue();

  Future<bool> _migrationDue() async {
    for (final w in _visibleWallets) {
      if (w.isLoaded) continue;
      try {
        if (await w.needsMigration()) return true;
      } catch (e) {
        log(LogLevel.warn, 'Could not tell which files there are: $e', coin: w.coinSymbol);
      }
    }
    return false;
  }

  /// [openProblem], once every wallet was tried: only when none is open, and
  /// not when a lock came meanwhile ([locked]), which leaves them untried or
  /// closed again. A coin with nothing to open and no stored seed that opened
  /// counts as missing.
  void _setOpenProblem({required bool locked}) {
    if (locked) _openProblems.clear();
    _openProblem = locked || _visibleWallets.any((w) => w.isLoaded)
        ? null
        : _openProblems.values.firstOrNull ?? const WalletFileException(WalletFileProblem.missing);
    if (_openProblem != null) notifyListeners();
  }

  /// A wallet that could not take its keys back in place is closed and opened
  /// again, which also merges what it watched (Monero's open replays its
  /// view-only copy).
  Future<void> _afterLeavingViewOnly(
    CryptoWallet w,
    Future<bool> leaving,
    ({SeedSource seed, RestorePoint from})? storedSeed, {
    required int locks,
  }) async {
    if (await leaving) return;
    // Behind a lock too: how far it got is not known. Only opening it again
    // waits for the next unlock.
    log(LogLevel.warn, 'Keys not taken back in place; reopening.', coin: w.coinSymbol);
    try {
      await w.close();
    } catch (e) {
      log(LogLevel.warn, 'close failed: $e', coin: w.coinSymbol);
    }
    await _openOneWallet(w, storedSeed, locks: locks);
  }

  /// The persisted original mnemonic for the reveal-seed screen, or null when
  /// nothing has been stored yet.
  Future<({SeedSource seed, RestorePoint from})?> loadStoredSeed() => _loadStoredSeed();

  Future<({SeedSource seed, RestorePoint from})?> _loadStoredSeed() async {
    final password = _password;
    if (password == null || isUnattendedRun) return null;
    try {
      return await SeedStore.load(password);
    } catch (e) {
      log(LogLevel.error, '[WalletManager] Failed to read stored seed: $e');
      return null;
    }
  }

  /// Re-runs the open path for one wallet, after a connection change that needs
  /// the wallet rebuilt for a different server kind (Monero LWS↔node).
  Future<void> reopenWallet(String coinSymbol) async {
    final locks = _locks;
    if (await _passwordForWork() == null) return;

    final w = getWallet(coinSymbol);
    if (w == null) return;

    // Only a server-kind change needs a rebuild; plain tweaks (Tor, SSL,
    // address) are picked up by the following load() without reopening.
    if (!await w.needsRebuildForCurrentConnection()) return;

    await _openOneWallet(w, await _loadStoredSeed(), locks: locks);
  }

  /// Applies a change to the background-sync setting the app has already
  /// persisted.
  ///
  /// Call it next to the background-task re-registration, for the same reason
  /// that exists: the setting has two effects and only one of them is
  /// scheduling. The other is written **into the wallet file**; Monero in node
  /// mode gains or loses a view-only background cache; so it needs an
  /// open wallet and the wallet password, and without this hook nothing would
  /// reach the wallet until the next launch. A wake-up in between would fall
  /// back to syncing the real wallet while the UI said otherwise.
  ///
  /// A no-op for every coin whose unattended run is a check. Per-wallet failures
  /// are logged and swallowed: a wallet that cannot configure background sync
  /// still syncs in the foreground.
  Future<void> applyBackgroundSyncSettingAll() async {
    final password = await _passwordForWork();
    if (password == null) {
      log(LogLevel.warn, '[WalletManager] no password; background sync setting not applied');
      return;
    }

    await Future.wait([
      for (final w in loadedWallets)
        w.applyBackgroundSyncSetting(password: password).catchError((Object e) {
          log(LogLevel.warn, 'applyBackgroundSyncSetting failed: $e', coin: w.coinSymbol);
        }),
    ]);
  }

  /// Saves the server of [coinSymbol], for it and for every coin that uses the
  /// same one ([CryptoWallet.sharesConnectionWith]), such as the tokens on its
  /// chain. All of them have it before this first waits for the disk.
  ///
  /// Connects nothing; [applyConnectionChange] comes next.
  Future<void> saveConnection(
    String coinSymbol, {
    required String address,
    required String proxyPort,
    required bool useTor,
    String connectionType = '',
  }) async {
    final saved = getWallet(coinSymbol);
    if (saved == null) return;
    for (final w in _wallets.values.where(saved.sharesConnectionWith)) {
      w.setConnection(
        address: address,
        proxyPort: proxyPort,
        useTor: useTor,
        connectionType: connectionType,
      );
    }
    await saved.persistCurrentConnection();
  }

  /// [saveConnection] for the optional explorer. An empty [address] removes it.
  Future<void> saveExplorerConnection(
    String coinSymbol, {
    required String address,
    required String proxyPort,
    required bool useTor,
  }) async {
    final saved = getWallet(coinSymbol);
    if (saved == null) return;
    for (final w in _wallets.values.where(saved.sharesConnectionWith)) {
      w.setExplorerConnection(address: address, proxyPort: proxyPort, useTor: useTor);
    }
    await saved.persistExplorerConnection();
  }

  /// Applies a connection change the app has already set + persisted: rebuilds
  /// the wallet for a new server kind if needed (Monero LWS↔node), then syncs.
  /// Unlike [reopenWallet] this always reconnects, so plain tweaks (Tor, SSL,
  /// address) take effect too.
  Future<void> applyConnectionChange(String coinSymbol) async {
    final password = await _passwordForWork();
    if (password == null) return;

    final w = getWallet(coinSymbol);
    if (w == null) return;

    await w.applyConnectionChange(password: password);
  }

  /// Opens [w], unless a lock has come since [locks]. One that comes while it
  /// opens waits for it, and closes it again ([CryptoWallet.takingKeys]).
  ///
  /// [finishingRestore] only with a [storedSeed]: a restore replaced it, and
  /// may not have got as far as this coin's files.
  Future<void> _openOneWallet(
    CryptoWallet w,
    ({SeedSource seed, RestorePoint from})? storedSeed, {
    required int locks,
    bool finishingRestore = false,
  }) async {
    if (_locks != locks) return;
    await w.takingKeys(
      () => _openWithPassword(w, storedSeed, locks: locks, finishingRestore: finishingRestore),
    );
  }

  Future<void> _openWithPassword(
    CryptoWallet w,
    ({SeedSource seed, RestorePoint from})? storedSeed, {
    required int locks,
    required bool finishingRestore,
  }) async {
    // Coins whose daemon connect needs no wallet state can handshake in the
    // shadow of the file open, so the sync that follows already has a socket.
    // Not awaited: a slow Tor handshake must not stall the open path, and
    // load() dedupes via the connect's in-flight future.
    unawaited(_connectBeforeOpenSafely(w));

    // Decrypt the cache now the password is available; covers the typed unlock,
    // where loadCachedDisplayState ran before there was one.
    await _hydrateWalletCache(w);
    if (_locks != locks) return;

    try {
      // The user chose a new wallet over this one, and the app was killed
      // before it was made: made now, not moved over from the old files.
      if (finishingRestore && await w.needsMigration()) {
        await _restoreOver(w, storedSeed!);
      } else if (await w.hasExistingWallet()) {
        final timer = Stopwatch()..start();
        await w.openWithStoredSeed(password: _password!, stored: storedSeed);
        log(LogLevel.info, 'Wallet opened in ${timer.elapsedMilliseconds}ms', coin: w.coinSymbol);
      } else if (storedSeed != null) {
        log(LogLevel.info, 'Bootstrapping from stored seed.', coin: w.coinSymbol);
        await _restoreOne(w, storedSeed.seed, storedSeed.from, _password!);
      }
    } catch (e) {
      log(LogLevel.error, 'Failed to open: $e', coin: w.coinSymbol);
      _openProblems[w.coinSymbol.toUpperCase()] = _problemOf(e);
      if (storedSeed == null || _locks != locks || _password == null) return;

      // The stored seed opened with this same password, so the password is
      // right and the seed is this wallet's. Only then is anything done about
      // a file that did not open, and only for the problems that ask for it.
      final problem = e is WalletFileException ? e.problem : null;
      final overOldFiles = finishingRestore && (problem?.offersRestore ?? true);
      final rebuild = problem?.canRebuild ?? _isCorruptWalletFile(e);
      if (!overOldFiles && !rebuild) return;
      try {
        if (overOldFiles) {
          await _restoreOver(w, storedSeed);
        } else {
          log(LogLevel.warn, 'Rebuilding the wallet from the stored seed.', coin: w.coinSymbol);
          await _restoreOne(w, storedSeed.seed, storedSeed.from, _password!, rebuild: true);
        }
        _openProblems.remove(w.coinSymbol.toUpperCase());
      } catch (e2) {
        log(LogLevel.error, 'Failed to re-bootstrap: $e2', coin: w.coinSymbol);
        _openProblems[w.coinSymbol.toUpperCase()] = _problemOf(e2);
      }
    }
  }

  static WalletFileException _problemOf(Object error) =>
      error is WalletFileException ? error : WalletFileException(WalletFileProblem.other, '$error');

  /// Makes [w] from [stored] where files that do not open under this password
  /// still are, which are set aside.
  Future<void> _restoreOver(CryptoWallet w, ({SeedSource seed, RestorePoint from}) stored) async {
    log(LogLevel.warn, 'Finishing a restore the app did not live to end.', coin: w.coinSymbol);
    await w.setAsideFiles(AsideFiles.newStamp());
    await _restoreOne(w, stored.seed, stored.from, _password!, rebuild: true);
  }

  /// Restores one wallet, skipping coins the seed cannot derive.
  ///
  /// A multicoin wallet restored from a polyseed would otherwise throw for
  /// every non-Monero coin. The two-sided check makes "this coin can't use
  /// this seed" a skip rather than a failure of the whole restore. [rebuild]
  /// is over files of this coin that do not open
  /// ([CryptoWallet.rebuildFromSeed]).
  Future<void> _restoreOne(
    CryptoWallet w,
    SeedSource seed,
    RestorePoint from,
    String password, {
    bool freshSeed = false,
    bool rebuild = false,
  }) async {
    if (!_canRestore(w, seed)) {
      log(
        LogLevel.info,
        'Skipping restore: ${seed.format.name} seeds are not supported by this coin.',
        coin: w.coinSymbol,
      );
      return;
    }
    await (rebuild ? w.rebuildFromSeed : w.restoreFromSeed)(
      seed: seed,
      from: from,
      password: password,
    );
    if (freshSeed) w.markFreshlyGenerated();

    // Everything this seed already received is history, not news. Done here
    // rather than inside each coin's `restoreFromSeed` so a coin added later
    // cannot forget it; without the marker, the scan that follows announces
    // every historical receipt as if it had just arrived.
    await w.markExistingTxsAsNotified();
  }

  bool _canRestore(CryptoWallet w, SeedSource seed) =>
      _seedPolicy.accepts(seed.format) && w.supportedSeedFormats.contains(seed.format);

  /// Announces incoming transactions across every open wallet.
  ///
  /// The app calls this from wherever it wants notifications to come from; a
  /// periodic task, a foreground service, and **not** from the refresh path.
  /// Each isolate refreshes history on its own timer, so announcing there would
  /// let whichever one ran first consume the marker for all of them.
  ///
  /// [announce] false records current history as seen without firing any
  /// notification; the foreground uses it (e.g. on app pause) so a tx the user
  /// just watched arrive is not re-announced by a background isolate.
  Future<void> notifyNewIncomingTxsAll({bool announce = true}) async {
    await Future.wait([
      for (final w in loadedWallets)
        w.notifyNewIncomingTxs(announce: announce).catchError((Object e) {
          log(LogLevel.warn, 'notifyNewIncomingTxs failed: $e', coin: w.coinSymbol);
        }),
    ]);
  }

  Future<void> _connectBeforeOpenSafely(CryptoWallet w) async {
    if (!w.canConnectBeforeOpen) return;
    try {
      final timer = Stopwatch()..start();
      await w.connectBeforeOpen();
      log(LogLevel.info, 'Pre-open connect in ${timer.elapsedMilliseconds}ms', coin: w.coinSymbol);
    } catch (e) {
      log(LogLevel.warn, 'Pre-open connect failed: $e', coin: w.coinSymbol);
    }
  }

  void openWalletFilesAndSync() {
    unawaited(() async {
      if (await _passwordForWork() == null) return;
      await _openWalletFiles();
      syncInBackground();
    }());
  }

  /// Steady-state refresh for every configured wallet, in parallel, with
  /// per-coin failures isolated so one bad node can't sink the rest.
  Future<void> loadAll() async {
    await Future.wait([
      for (final w in _visibleWallets)
        if (w.isActive)
          w.load().catchError((Object e) {
            log(LogLevel.warn, 'load failed: $e', coin: w.coinSymbol);
          }),
    ]);
  }

  Future<void> bootstrap() async {
    await loadCachedDisplayState();
    if (loadedWallets.isEmpty) {
      if (await _passwordForWork() != null) await _openWalletFiles();
    }
    syncInBackground();
  }

  void syncInBackground() => unawaited(loadAll());

  /// Checkpoints every open wallet before a background task ends.
  ///
  /// Nothing closes a wallet when a background isolate finishes, so a refresh
  /// left running keeps pulling blocks past the end of the task and everything
  /// scanned since the last checkpoint goes with the isolate.
  Future<void> pauseSyncAndStoreAll() async {
    await Future.wait([
      for (final w in loadedWallets)
        w.pauseSyncAndStore().catchError((Object e) {
          log(LogLevel.warn, 'pauseSyncAndStore failed: $e', coin: w.coinSymbol);
        }),
    ]);
  }

  /// Whether [error], from a coin that keeps its file in this package's own
  /// envelope (Bitcoin, Ethereum), says the file is damaged. Monero's library
  /// says what is wrong with its files itself ([WalletFileProblem]).
  static bool _isCorruptWalletFile(Object error) {
    if (error is! FormatException) return false;
    final msg = error.message.toLowerCase();
    return msg.contains('too short') ||
        msg.contains('magic mismatch') ||
        msg.contains('corrupt') ||
        msg.contains('decryption failed') ||
        msg.contains('unsupported wallet blob');
  }

  // ----- Seed generation and restore -----

  /// Generates a new seed in the app's configured format. Nothing is created or
  /// persisted until [restoreAll] runs, after the user confirms they wrote it
  /// down.
  ///
  /// BIP39 is generated in Dart, a polyseed by the library that will restore it
  /// ([MoneroSeedCodec]).
  ({SeedSource seed, DateTime restoreDate}) generateSeed() {
    final now = DateTime.now();
    return switch (_seedPolicy.generate) {
      // 160 bits -> 15 words.
      SeedFormat.bip39 => (
        seed: Bip39Seed(bip39.generateMnemonic(strength: 160)),
        restoreDate: now,
      ),
      SeedFormat.polyseed => (
        seed: PolyseedSeed(MoneroSeedCodec.current.newPolyseed()),
        restoreDate: now,
      ),
      // Never generated; only ever accepted on restore.
      SeedFormat.moneroLegacy => throw StateError(
        'A 25-word legacy seed can be restored but never generated.',
      ),
    };
  }

  /// Restores every supported coin from one seed.
  ///
  /// Coins that cannot derive from this seed format are skipped rather than
  /// failing the restore; see [_restoreOne].
  ///
  /// [freshSeed] is for a seed [generateSeed] just produced, never a typed one:
  /// such a seed has received nothing, so each wallet starts at a known zero
  /// balance instead of none until its first sync. See
  /// [CryptoWallet.markFreshlyGenerated].
  ///
  /// Refuses to write over a wallet that is there, unless [startOver] says the
  /// user chose to: the wallet does not open, and they are restoring from the
  /// recovery phrase. What is there is then set aside, never deleted
  /// ([CryptoWallet.setAsideFiles]).
  ///
  /// The app can be killed between any two of the files this writes. What the
  /// next start finds is always one of two things, told apart by which files
  /// there are ([SeedStore.stage]):
  ///
  /// - The stored seed is not replaced yet. Nothing of the old wallet has
  ///   changed but the password's kept copy, which goes back
  ///   ([_settleInterruptedRestore]).
  /// - It is. The new wallet is the one there is, and the next unlock makes
  ///   whatever is missing from its stored seed ([_openWalletFilesOnce]).
  ///
  /// The same holds for a failure here, except that one before any coin has
  /// written a file puts the stored seed back too.
  Future<void> restoreAll({
    required SeedSource seed,
    required RestorePoint from,
    bool freshSeed = false,
    bool startOver = false,
  }) async {
    if (_password == null) {
      throw StateError('Wallet password must be set before restoring wallets.');
    }
    // Linux and Windows keep no copy of a generated password, so a wallet
    // encrypted with one could not be opened again.
    if (_passwordSource == _PasswordSource.generated && WalletPasswordStore.current.typesPassword) {
      throw StateError('On Linux and Windows the wallet password must be the one the user typed.');
    }
    if (!_seedPolicy.accepts(seed.format)) {
      throw UnsupportedSeedFormatException(
        seed.format,
        'this app does not accept ${seed.format.name} seeds',
      );
    }

    final store = WalletPasswordStore.current;
    final guard = passwordGuard;
    if (_passwordSource == _PasswordSource.guard && store.typesPassword && guard != null) {
      // The typed password that must open the new wallet is not in memory.
      throw StateError('On Linux and Windows a new wallet needs the password the user typed.');
    }
    // Before anything is changed: a stored seed no coin can be made from, over
    // a wallet that is there, would keep both from opening.
    for (final w in _visibleWallets) {
      if (_canRestore(w, seed)) await w.checkSeed(seed);
    }
    // What an earlier delete or restore left goes first: the mark of a delete
    // would otherwise have the next start delete this wallet too.
    if (!await _settleInterruptedDelete(forNewWallet: true)) {
      throw StateError('The wallet deleted before this one is not gone yet');
    }
    await _settleInterruptedRestore();
    if (await SeedStore.isStaged() || await SeedStore.isUndoing()) {
      // The old password's copy is still in the second place, and this restore
      // would write over it.
      throw StateError('The restore before this one is not put back yet');
    }
    // Set by a restore that failed halfway, in this session: this is the user
    // trying again, over what it wrote.
    final again = await store.hasPrevious();
    if (!startOver && !again && await hasAnyExistingWallet()) {
      throw StateError('There is a wallet already');
    }

    _restoring = true;
    try {
      await _restoreAll(seed, from, freshSeed: freshSeed, over: startOver || again);
    } finally {
      _restoring = false;
    }

    for (final w in _visibleWallets) {
      await w.loadPersistedConnection();
    }

    // Onboarding is done: the user who just created or restored the wallet is
    // past every lock it has (none yet).
    AppSession.markUnlocked();
    _openBackup(seed, restored: true);
  }

  /// A [restoreAll] is running, so what it has staged is not one cut short.
  bool _restoring = false;

  /// Told each step of a restore and of a delete as it is reached. A test
  /// stops there, as a kill would.
  @visibleForTesting
  static Future<void> Function(String step)? atStep;

  static Future<void> _at(String step) async => await atStep?.call(step);

  Future<void> _restoreAll(
    SeedSource seed,
    RestorePoint from, {
    required bool freshSeed,
    required bool over,
  }) async {
    // A guard supplies the password in place of the random one minted at
    // onboarding. Where the user types one (Linux, Windows) it supplies it too,
    // and the typed one only unlocks it (WalletPasswordStore). Without a guard
    // a typed password is the wallet password.
    final guard = passwordGuard;
    final store = WalletPasswordStore.current;
    final typed = _passwordSource == _PasswordSource.typed ? _password : null;
    final guarded = guard != null && (typed == null || store.typesPassword);

    // Held here, and only made the manager's once the restore succeeds: a
    // retry after a failure then starts from the same typed or generated
    // password, and derives and keeps a copy again.
    var walletPassword = _password!;
    if (guarded) walletPassword = await guard.passwordForNewWallet(seed);
    _useFileCost(typed: !guarded && typed != null);

    final stamp = AsideFiles.newStamp();
    if (over) {
      // Something else in the process may hold what is about to be set aside.
      try {
        await claimWalletFiles?.call();
      } catch (e) {
        log(LogLevel.warn, '[WalletManager] Could not claim the wallet files: $e');
      }
      // Of an earlier try, which this one replaces.
      await SeedStore.releasePrevious(stamp: stamp);
      await store.forgetPrevious();
    }

    try {
      // The stored seed is what a coin added in a future release is made from
      // on the next unlock, what is shown back verbatim (the wallet only yields
      // its derived legacy seed), and what finishes this restore if the app
      // does not live to.
      await SeedStore.stage(seed: seed, from: from, password: walletPassword);
      await _at('seed staged');
      await SeedStore.keepPrevious();
      await _at('old seed kept');
      await store.keepPrevious();
      await _at('old password kept');
      // The copy before any file: if the keystore refuses it (on macOS, a
      // release build that is not team-signed), onboarding stops with nothing
      // encrypted under a password no one holds. On Linux and Windows the copy
      // is `wallet.key`, under the typed password.
      await store.saveCopy(walletPassword, typed: typed);
      await _at('password kept');
      await SeedStore.commitStaged();
    } catch (_) {
      await _settleInterruptedRestore(duringRestore: true);
      rethrow;
    }
    await _at('seed replaced');

    // Whether what is there now is other than it was, so that putting the old
    // seed and password back would leave files neither opens.
    var changed = false;
    try {
      // The guard's own record goes next, before any coin's files: a restore
      // cut short after those would otherwise leave a wallet the guard can
      // never serve. One cut short before it is brought over at the next
      // launch, as a wallet from before the guard is ([_guardUpgradeDue]).
      try {
        if (guarded) await guard.keepForNewWallet(walletPassword);
      } catch (_) {
        await _undoRestore();
        rethrow;
      }
      await _at('guard record kept');

      for (final w in _visibleWallets) {
        if (over) {
          await w.close();
          changed = changed || await w.hasExistingWallet();
          await w.setAsideFiles(stamp);
          await _at('${w.coinSymbol} set aside');
        }
        w.setCachePassword(walletPassword);
        try {
          await _restoreOne(w, seed, from, walletPassword, freshSeed: freshSeed, rebuild: over);
        } catch (e) {
          // These two say that nothing was written.
          final nothingWritten = e is WalletFileException || e is InvalidSeedException;
          if (nothingWritten && !changed) await _undoRestore();
          rethrow;
        }
        changed = true;
        await _at('${w.coinSymbol} made');
      }

      // A new wallet starts unverified: the keystore can outlive an uninstall
      // (iOS), so a record from a wallet that was here before must not carry
      // over.
      await SeedCheckStore.delete();
      // Address labels outlive an uninstall the same way. A new wallet starts
      // with none; a restore gets its own back from the metadata backup, which
      // opens afterwards.
      await clearAddressLabels();
    } finally {
      _openProblems.clear();
      _openProblem = null;
    }
    await _finishRestore(stamp);
    _setPassword(walletPassword, guarded ? _PasswordSource.guard : _passwordSource);
  }

  /// Every coin's files are made: the wallet that was here before, if there was
  /// one, is no longer needed to go back to.
  Future<void> _finishRestore(String stamp) async {
    await SeedStore.releasePrevious(stamp: stamp);
    await _at('old seed released');
    await WalletPasswordStore.current.forgetPrevious();
  }

  /// [_finishRestore] at an unlock, once every coin [seed] can make is open.
  Future<void> _finishRestoreIfWhole(SeedSource seed) async {
    if (_visibleWallets.any((w) => !w.isLoaded && _canRestore(w, seed))) return;
    try {
      await _finishRestore(AsideFiles.newStamp());
      log(LogLevel.info, '[WalletManager] Finished a restore the app did not live to end');
    } catch (e) {
      log(LogLevel.error, '[WalletManager] Could not clean up after a restore yet: $e');
    }
  }

  /// Puts the stored seed and the password back as they were before a restore
  /// that has written no coin's files. Cut short, the next start goes on with
  /// it ([_settleInterruptedRestore]).
  Future<void> _undoRestore() async {
    try {
      await SeedStore.undo();
      await _at('old seed back');
      await WalletPasswordStore.current.putBackPrevious();
      await _at('old password back');
      // Its record is for the wallet that was not made. Without one the wallet
      // is brought over again at its next unlock.
      await passwordGuard?.forgetKept();
      await SeedStore.undone();
    } catch (e) {
      log(LogLevel.error, '[WalletManager] Could not put a failed restore back yet: $e');
    }
  }

  /// A restore the app did not live to end, before the password is read: one
  /// that had not replaced the stored seed is put back, going by which files
  /// there are and needing no password. One that had is finished by the unlock
  /// that follows. Never in a background run, which could meet a restore the
  /// app is in the middle of.
  Future<void> _settleInterruptedRestore({bool duringRestore = false}) async {
    if (isUnattendedRun || (_restoring && !duringRestore)) return;
    try {
      if (await SeedStore.isUndoing()) return await _undoRestore();
      if (!await SeedStore.isStaged()) return;
      await WalletPasswordStore.current.putBackPrevious();
      await SeedStore.dropStaged();
      log(LogLevel.warn, '[WalletManager] Put back a restore the app did not live to end');
    } catch (e) {
      log(LogLevel.error, '[WalletManager] Could not settle an interrupted restore yet: $e');
    }
  }

  // ----- Security-key upgrade -----
  //
  // A wallet made before its [passwordGuard] existed has a password the guard
  // cannot serve: a random one in the keystore, or on Linux and Windows the
  // typed one. At its first unlock after the update it is moved onto the
  // guard, as a wallet created now is made: the password becomes the guard's
  // ([WalletPasswordGuard.passwordForNewWallet], derived from the seed, or
  // random for a 25-word seed), every file under the password is re-encrypted
  // with it, and the guard keeps its record. On Linux and Windows the typed
  // password then unlocks `wallet.key`, as for a new wallet.
  //
  // Crash safety: every file is copied first ([GuardUpgradeFiles]), while
  // nothing holds it open. The commit is the kept copy taking the new
  // password ([WalletPasswordStore.saveCopy]), after the guard's record, which
  // only the new password opens. An upgrade the app did not live to finish is
  // therefore kept when the password the kept copy gives opens the guard's
  // record, and put back from the copies otherwise; a failure short of the
  // commit puts it back at once. A lock that lands while the wallets open,
  // before the upgrade begins, cancels it: the copies go, unused.

  /// Whether this unlock moves the wallet onto the guard: one is installed and
  /// not engaged, its record for this wallet is missing, and nothing is open
  /// yet (an unlock after a relock waits for the next launch).
  Future<bool> _guardUpgradeDue() async {
    final guard = passwordGuard;
    final password = _password;
    if (guard == null || password == null || isUnattendedRun) return false;
    if (_wallets.values.any((w) => w.isLoaded)) return false;
    final store = WalletPasswordStore.current;
    if (store.typesPassword && store.typedPassword == null) return false;
    try {
      if (await guard.isEngaged() || await guard.keptUnder(password)) return false;
      return await hasAnyExistingWallet();
    } catch (e) {
      log(
        LogLevel.warn,
        '[WalletManager] Could not tell whether a security-key upgrade is due: $e',
      );
      return false;
    }
  }

  /// Copies every file the upgrade may write; false, with nothing left behind,
  /// when the copies could not all be taken.
  Future<bool> _backUpForGuardUpgrade() async {
    try {
      await GuardUpgradeFiles.backUp([
        await SeedStore.path(),
        await addressLabelsPath(),
        for (final w in _wallets.values) ...await w.walletPasswordFilePaths(),
      ]);
      return true;
    } catch (e) {
      log(
        LogLevel.error,
        '[WalletManager] Could not copy the files for a security-key upgrade: $e',
      );
      try {
        await GuardUpgradeFiles.discard();
      } catch (_) {}
      return false;
    }
  }

  /// The upgrade, with the wallets open under [from], the password the open
  /// began with. Any failure, however early, puts it back.
  Future<_GuardUpgrade> _upgradeToGuard(
    ({SeedSource seed, RestorePoint from})? storedSeed, {
    required String from,
  }) async {
    try {
      final guard = passwordGuard!;
      final store = WalletPasswordStore.current;
      // Every wallet with a file must be open: one left closed would keep the
      // old password after the commit, and never open again.
      for (final w in _visibleWallets) {
        if (!w.isLoaded && await w.hasExistingWallet()) {
          throw StateError('${w.coinSymbol} did not open');
        }
      }
      final kept = storedSeed ?? await _seedFromWallets();
      if (kept == null || !_seedPolicy.accepts(kept.seed.format)) {
        log(LogLevel.warn, '[WalletManager] No seed to upgrade to security keys from');
        await GuardUpgradeFiles.discard();
        return _GuardUpgrade.notDue;
      }
      final to = await guard.passwordForWallet(kept.seed, current: from);
      // A seed-derived password the wallet already has (a creation cut short
      // before the guard's record) needs only that record.
      if (to != from) {
        _useFileCost(typed: false);
        for (final w in _wallets.values) {
          await w.changeWalletPassword(from: from, to: to);
        }
        await rekeyAddressLabels(from: from, to: to);
      }
      await SeedStore.save(seed: kept.seed, from: kept.from, password: to);
      await guard.keepForNewWallet(to);
      // The commit.
      await store.saveCopy(to, typed: store.typedPassword);
      _setPassword(to, _PasswordSource.guard);
    } catch (e) {
      log(LogLevel.error, '[WalletManager] Security-key upgrade failed; putting it back: $e');
      await _putBackGuardUpgrade();
      return _GuardUpgrade.putBack;
    }
    log(LogLevel.info, '[WalletManager] Upgraded the wallet for security keys');
    // Kept: what is left is cleaning up, which the next unlock finishes if
    // this does not ([_settleGuardUpgrade]).
    try {
      await GuardUpgradeFiles.discard();
    } catch (e) {
      log(LogLevel.warn, '[WalletManager] Could not delete the upgrade copies yet: $e');
    }
    return _GuardUpgrade.kept;
  }

  /// Puts a failed upgrade back within the session: every wallet closes, so
  /// nothing holds its files, the copies go back, and the old password stays
  /// in memory. The caller opens the wallets again.
  Future<void> _putBackGuardUpgrade() async {
    await _closeWallets();
    try {
      await GuardUpgradeFiles.restore();
      await passwordGuard?.forgetKept();
    } catch (e) {
      // The copies and the marker stay, and the next unlock tries again.
      log(LogLevel.error, '[WalletManager] Could not put the upgrade back yet: $e');
    }
    _useFileCost(typed: _passwordSource == _PasswordSource.typed);
  }

  /// An upgrade the app did not live to finish: kept when [password] (from the
  /// kept copy) opens the guard's record, which only the new one does; put back
  /// from the copies otherwise.
  ///
  /// [password] is the one this open began with, not the one in memory: a lock
  /// takes that, and an upgrade that was kept would look like one that was not.
  Future<void> _settleGuardUpgrade(String password, {required int locks}) async {
    // Never under an open wallet, which would write over what is put back.
    if (_wallets.values.any((w) => w.isLoaded)) return;
    if (!await GuardUpgradeFiles.inProgress()) return;
    final guard = passwordGuard;
    final kept = guard != null && await guard.keptUnder(password);
    try {
      if (kept) {
        await GuardUpgradeFiles.discard();
        if (_locks == locks) _setPassword(password, _PasswordSource.guard);
        log(LogLevel.info, '[WalletManager] Finished an interrupted security-key upgrade');
      } else {
        await GuardUpgradeFiles.restore();
        await guard?.forgetKept();
        log(LogLevel.warn, '[WalletManager] Put back an interrupted security-key upgrade');
      }
    } catch (e) {
      log(LogLevel.error, '[WalletManager] Could not settle an interrupted upgrade yet: $e');
    }
  }

  /// Linux and Windows, before the typed password is checked: an upgrade cut
  /// short before its commit (no `wallet.key`) is put back first, since the
  /// typed password no longer opens a stored seed it already re-encrypted.
  /// One that got as far as `wallet.key` is settled after the unlock.
  Future<void> _settleTypedGuardUpgrade() async {
    if (_wallets.values.any((w) => w.isLoaded)) return;
    try {
      if (!await GuardUpgradeFiles.inProgress()) return;
      if (await (await TypedPasswordStore.wrapFile()).exists()) return;
      await GuardUpgradeFiles.restore();
      await passwordGuard?.forgetKept();
      log(LogLevel.warn, '[WalletManager] Put back an interrupted security-key upgrade');
    } catch (e) {
      log(LogLevel.error, '[WalletManager] Could not settle an interrupted upgrade yet: $e');
    }
  }

  /// The seed read back from the first open wallet that can give one.
  Future<({SeedSource seed, RestorePoint from})?> _seedFromWallets() async {
    for (final w in loadedWallets) {
      try {
        final seed = await w.seedFromWallet();
        if (seed != null) return seed;
      } catch (e) {
        log(LogLevel.warn, 'Could not read the seed back: $e', coin: w.coinSymbol);
      }
    }
    return null;
  }

  // ----- Metadata backup -----

  /// Opens the metadata backup, if the app installed one. Not awaited by the
  /// callers: it derives keys (PBKDF2) and reads storage, and neither may hold
  /// up an unlock or a restore.
  void _openBackup(SeedSource seed, {bool restored = false}) {
    final backup = MetadataBackup.instance;
    if (backup == null) return;
    unawaited(
      backup.open(seed, wallets: _visibleWallets.toList(), restored: restored).catchError((
        Object e,
      ) {
        log(LogLevel.warn, '[WalletManager] Metadata backup did not open: $e');
      }),
    );
  }

  Future<void> _closeBackup() async {
    try {
      await MetadataBackup.instance?.close();
    } catch (e) {
      log(LogLevel.warn, '[WalletManager] Metadata backup did not close: $e');
    }
  }

  /// Deletes every wallet file and clears the keys this layer owns.
  ///
  /// [extraPrefKeys] lets the app clear its own (pending txs, notification
  /// state) in the same pass; the manager does not know them. The address book
  /// and the app's settings outlive the wallet; its address labels do not.
  ///
  /// Marked first ([WalletDeletion]), so one the app does not live to finish,
  /// or that could not delete every file (Windows, while something has one
  /// open), is finished at the next start, and the wallet is gone meanwhile.
  /// Throws, with nothing deleted, only when the mark cannot be written.
  ///
  /// A lock as well: an open under way opens nothing more, or would make a
  /// wallet again from the seed it has read.
  Future<void> deleteAll({List<String> extraPrefKeys = const []}) => _locking(() async {
    final files = _filesInFlight;
    if (files != null) await files;
    await WalletDeletion.begin(prefKeys: extraPrefKeys);
    AppSession.lock();
    _locks++;
    await _at('delete marked');
    await _delete();
  });

  /// Finishes a delete the app did not live to end; true when there is none
  /// left. [forNewWallet] also when only things that cannot bring the old
  /// wallet back, or mix with the new one, could not be deleted.
  Future<bool> _settleInterruptedDelete({bool forNewWallet = false}) async {
    if (isUnattendedRun || !await WalletDeletion.isPending()) return true;
    log(LogLevel.warn, '[WalletManager] Finishing a delete the app did not live to end');
    return _delete(forNewWallet: forNewWallet);
  }

  /// Everything a delete does after its mark. Each step may find its work done
  /// already, and a step that fails does not stop the others. The mark goes
  /// last, and only when every step worked.
  Future<bool> _delete({bool forNewWallet = false}) async {
    var walletLeft = false;
    var anythingLeft = false;
    Future<void> step(String what, Future<void> Function() run, {bool wallet = true}) async {
      await _at('delete $what');
      try {
        await run();
      } catch (e) {
        log(LogLevel.error, '[WalletManager] Failed to delete $what: $e');
        anythingLeft = true;
        walletLeft = walletLeft || wallet;
      }
    }

    final prefKeys = await WalletDeletion.prefKeys();
    // The guard first: one left behind by a delete cut short would make the
    // next wallet look guarded, and release this one's password for it.
    await step('the password guard', () async => passwordGuard?.walletDeleted());
    await step(
      'the local metadata backup',
      () async => MetadataBackup.instance?.deleteLocal(),
      wallet: false,
    );
    for (final w in _wallets.values) {
      await step(w.coinSymbol, w.delete);
    }
    await step('the stored seed', SeedStore.delete);
    await step('the files set aside', AsideFiles.deleteAll);
    // Copies an upgrade to security keys left: under the wallet's password,
    // and put back at the next unlock if its mark stayed.
    await step('the upgrade copies', GuardUpgradeFiles.cancel);
    await step('the seed check', SeedCheckStore.delete, wallet: false);
    // The labels name this seed's addresses. A restore from the seed brings
    // them back from the metadata backup.
    await step('the address labels', clearAddressLabels, wallet: false);

    _openProblems.clear();
    _openProblem = null;
    final store = WalletPasswordStore.current;
    // On the way to a new wallet, the one in memory is the new wallet's.
    if (!forNewWallet) _password = null;
    await step('the kept password', store.deleteCopy);
    if (!forNewWallet) store.endSession();
    // After the guard: its file may be bound too. Nothing bound is left.
    await step('the PC binding', PcBinding.deleteRecord, wallet: false);
    await step('the settings', () async {
      await SharedPreferencesService.remove(DomainPreferenceKeys.legacyAppLockEnabled);
      for (final key in prefKeys) {
        await SharedPreferencesService.remove(key);
      }
    }, wallet: false);

    if (forNewWallet ? walletLeft : anythingLeft) return false;
    await _at('delete done');
    try {
      await WalletDeletion.done();
    } catch (e) {
      log(LogLevel.error, '[WalletManager] Could not remove the mark of a delete yet: $e');
      return false;
    }
    return true;
  }

  // ----- Files an earlier version left -----

  /// Whether security keys may be turned on as far as old wallet files go:
  /// every wallet that was moved over from an earlier version's is settled
  /// ([CryptoWallet.pendingMigration]). Asked before the user sets a key up.
  /// Only where the user types the password: elsewhere the old files are under
  /// one the keystore held, which goes when keys take over.
  bool get oldFilesAllowSecurityKeys =>
      !WalletPasswordStore.current.typesPassword || _visibleWallets.every((w) => w.oldFilesSettled);

  /// Deletes the files an earlier version left, before security keys take
  /// over: the typed password may open them by itself, and from then on nothing
  /// it opens alone may be left. False when one is still there, and keys must
  /// not be turned on.
  Future<bool> dropOldFilesForSecurityKeys() async {
    if (!WalletPasswordStore.current.typesPassword) return true;
    for (final w in _visibleWallets) {
      if (!await w.dropOldFiles()) return false;
    }
    return true;
  }

  // ----- Aggregates -----

  /// Sum of unlocked balance × fiat rate across visible mainnet coins.
  ///
  /// `double` is fine here and only here: this is a fiat display total, not a
  /// coin amount. Rates are doubles to begin with, and the result is rounded
  /// for display. Anything that moves money still goes through base units.
  double totalUnlockedFiat(Map<String, double?> ratesBySymbol) {
    var total = 0.0;
    for (final w in _visibleWallets) {
      if (w.isTestnet) continue;
      total += (w.unlockedBalance ?? 0) * (ratesBySymbol[w.fiatBaseSymbol] ?? 0);
    }
    return total;
  }

  @override
  void dispose() {
    _notifyDebounce?.cancel();
    for (final w in _wallets.values) {
      w.removeListener(_onWalletChanged);
      w.dispose();
    }
    super.dispose();
  }
}

/// Where [WalletManager]'s in-memory password came from.
/// How a security-key upgrade ended ([WalletManager]'s open path).
enum _GuardUpgrade {
  /// Moved onto the guard: the new password is in memory and kept.
  kept,

  /// Failed and put back: the wallets are closed, to be opened again.
  putBack,

  /// No seed to derive the new password from: nothing changed.
  notDue,
}

enum _PasswordSource {
  /// Typed by the user (Linux, Windows).
  typed,

  /// Minted by [WalletManager.useGeneratedPassword] (mobile, macOS).
  generated,

  /// Supplied or released by [WalletManager.passwordGuard].
  guard,
}
