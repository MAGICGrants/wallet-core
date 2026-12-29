import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../logging.dart';
import '../storage/preferences.dart';
import 'tor_service.dart';

enum TorMode { builtIn, external, disabled }

/// Preference keys owned by `wallet_infra`.
///
/// The string values must not change: they are what the shipped apps already
/// wrote, and renaming one silently resets that setting for every existing
/// user. App-level keys (theme, fiat currency, contacts…) stay in the app.
class InfraPreferenceKeys {
  InfraPreferenceKeys._();

  static const torMode = 'torMode';
  static const torSocksPort = 'torSocksPort';
  static const torUseOrbot = 'torUseOrbot';
  static const loggingEnabled = SettingsKeys.loggingEnabled;
}

class TorSettingsService {
  static final TorSettingsService sharedInstance = TorSettingsService._();

  TorSettingsService._();

  TorMode _torMode = TorMode.builtIn;
  String _socksPort = '9050';
  bool _useOrbot = false;

  TorMode get torMode => _torMode;
  String get socksPort => _socksPort;
  bool get useOrbot => _useOrbot;

  /// Whether a mode was ever saved: onboarding's Tor step saves one before any
  /// connection, so until then [torMode] is only the default.
  bool _modeChosen = false;

  Future<void>? _loaded;

  /// Loads the persisted settings once, and only once.
  ///
  /// [loadSettings] is called at startup so the synchronous [torMode] getter is
  /// populated for the UI, but nothing awaits it. [getProxy] awaits this instead
  /// of trusting that ordering: a connection opened before startup finishes
  /// would otherwise route on the constructed defaults — built-in Tor on 9050 —
  /// whatever the user actually chose.
  Future<void> ensureLoaded() => _loaded ??= loadSettings();

  /// Loads them again, for an isolate that outlives a change made in another
  /// one ([SharedPreferencesService.reload] first). Stops the built-in Tor of
  /// this isolate when it is no longer the chosen mode, as [save] does.
  Future<void> reload() async {
    final previous = _torMode;
    await (_loaded = loadSettings());
    await _stopBuiltInAfter(previous);
  }

  Future<void> loadSettings() async {
    final torModeString = await SharedPreferencesService.get<String>(InfraPreferenceKeys.torMode);
    final socksPortString = await SharedPreferencesService.get<String>(
      InfraPreferenceKeys.torSocksPort,
    );
    final useOrbotValue = await SharedPreferencesService.get<bool>(InfraPreferenceKeys.torUseOrbot);

    if (torModeString != null) {
      _torMode = torModeFromString(torModeString);
      _modeChosen = true;
    }
    if (socksPortString != null) _socksPort = socksPortString;
    if (useOrbotValue != null) _useOrbot = useOrbotValue;
  }

  /// Starts and stops the built-in Tor for [save]. Replaced in tests, where
  /// the real one is a native daemon.
  @visibleForTesting
  Future<void> Function() startBuiltIn = TorService.sharedInstance.start;
  @visibleForTesting
  Future<void> Function() stopBuiltIn = TorService.sharedInstance.disable;

  /// Persists the settings, and runs the built-in Tor only while it is the
  /// chosen mode.
  ///
  /// It used to start only at launch, so choosing Built-in left it off until
  /// the next one, and whatever waited on it (the connection form's "Starting
  /// Tor...") waited until then. Switching away stops it, rather than leaving
  /// a daemon running that nothing routes through; coming back starts it again
  /// in the same process. The start is not awaited: a bootstrap takes a while,
  /// and the screen that saved should not.
  Future<void> save({required TorMode torMode, String? socksPort, bool? useOrbot}) async {
    await ensureLoaded();
    final previous = _torMode;
    _torMode = torMode;
    _modeChosen = true;
    await SharedPreferencesService.set<String>(
      InfraPreferenceKeys.torMode,
      torModeToString(torMode),
    );

    if (socksPort != null) {
      _socksPort = socksPort;
      await SharedPreferencesService.set<String>(InfraPreferenceKeys.torSocksPort, socksPort);
    }

    if (useOrbot != null) {
      _useOrbot = useOrbot;
      await SharedPreferencesService.set<bool>(InfraPreferenceKeys.torUseOrbot, useOrbot);
    }

    if (torMode == TorMode.builtIn) {
      unawaited(
        startBuiltIn().catchError(
          (Object e) => log(LogLevel.warn, 'Built-in Tor start failed: $e'),
        ),
      );
    } else {
      await _stopBuiltInAfter(previous);
    }
  }

  Future<void> _stopBuiltInAfter(TorMode previous) async {
    if (previous != TorMode.builtIn || _torMode == TorMode.builtIn) return;
    try {
      await stopBuiltIn();
    } catch (e) {
      log(LogLevel.warn, 'Built-in Tor stop failed: $e');
    }
  }

  /// At launch: starts the built-in Tor when it is the chosen mode. External and
  /// disabled must not spin up an embedded Tor, whose status would then
  /// misreport the external proxy. Never throws: a failed bootstrap is logged
  /// inside [TorService.start], and the next [getProxy] retries it.
  ///
  /// Built-in is also the default, but a default is not a choice: a fresh
  /// install contacts no Tor relay until onboarding's Tor step saves Built-in
  /// (and [save] starts it then). An existing wallet with nothing saved
  /// predates that step and keeps running on the default.
  Future<void> startBuiltInIfChosen({required bool walletExists}) async {
    try {
      await ensureLoaded();
      if (_torMode != TorMode.builtIn) return;
      if (!_modeChosen && !walletExists) return;
      await startBuiltIn();
    } catch (_) {}
  }

  /// Brings the chosen Tor up and reports whether it is usable: the seam a
  /// background isolate (`wallet_background`) starts the *same* Tor through.
  /// External is the user's proxy, and [getProxy] fails closed if it is not
  /// usable; disabled has no Tor to report.
  Future<bool> ensureConnected({Duration timeout = const Duration(minutes: 2)}) async {
    await ensureLoaded();
    if (_torMode != TorMode.builtIn) return _torMode == TorMode.external;
    await startBuiltIn();
    return TorService.sharedInstance.waitUntilConnected(timeout: timeout);
  }

  /// The SOCKS proxy to route through, or null when Tor is unavailable.
  ///
  /// Null rather than a hang: callers treat it as "Tor unavailable" and refuse
  /// to connect. Awaiting an unbounded `waitUntilConnected()` here means a
  /// Tor that never comes up blocks the caller forever instead of failing
  /// closed. Failing closed is the point; a connection that silently fell
  /// back to clearnet would be far worse than one that did not happen.
  Future<({InternetAddress host, int port})?> getProxy() async {
    await ensureLoaded();
    switch (_torMode) {
      case TorMode.builtIn:
        final tor = TorService.sharedInstance;
        // A proxy that refuses connections would fail every caller instantly
        // and forever (iOS after a suspension); restart it before handing it out.
        try {
          await tor.reviveIfListenerGone();
        } catch (e) {
          log(LogLevel.warn, 'Tor restart failed: $e');
        }
        if (!await tor.waitUntilConnected()) return null;
        return tor.getProxyInfo();
      case TorMode.external:
        // `int.parse` threw here on an unusable saved port. That was inert
        // while nothing loaded the persisted settings; now that something does,
        // the throw escapes `_connectImpl` before it can latch
        // `_torRequirementBroken`, so the reconnect timer retried forever with
        // nothing shown to the user. Null is the "Tor unavailable" answer every
        // caller already handles.
        final port = int.tryParse(_socksPort.trim());
        if (port == null || port < 1 || port > 65535) {
          unawaited(log(LogLevel.error, 'External Tor SOCKS port is not usable: "$_socksPort"'));
          return null;
        }
        return (host: InternetAddress.loopbackIPv4, port: port);
      case TorMode.disabled:
        return null;
    }
  }

  /// Test-only: restores defaults between cases.
  void resetForTesting() {
    _torMode = TorMode.builtIn;
    _socksPort = '9050';
    _useOrbot = false;
    _modeChosen = false;
    _loaded = null;
    startBuiltIn = TorService.sharedInstance.start;
    stopBuiltIn = TorService.sharedInstance.disable;
  }

  static String torModeToString(TorMode mode) => switch (mode) {
    TorMode.builtIn => 'builtIn',
    TorMode.external => 'external',
    TorMode.disabled => 'disabled',
  };

  /// Unknown values fall back to [TorMode.builtIn], the private default. A
  /// corrupt preference must never silently disable Tor.
  static TorMode torModeFromString(String modeString) => switch (modeString) {
    'external' => TorMode.external,
    'disabled' => TorMode.disabled,
    _ => TorMode.builtIn,
  };
}
