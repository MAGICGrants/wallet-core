import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_infra/testing.dart';
import 'package:wallet_infra/wallet_infra.dart';

void main() {
  late MemoryPreferenceStore store;
  final settings = TorSettingsService.sharedInstance;

  setUp(() {
    store = MemoryPreferenceStore();
    SharedPreferencesService.store = store;
    settings.resetForTesting();
  });

  tearDown(() {
    SharedPreferencesService.resetForTesting();
    settings.resetForTesting();
  });

  group('mode encoding', () {
    test('round-trips every mode', () {
      for (final mode in TorMode.values) {
        expect(
          TorSettingsService.torModeFromString(TorSettingsService.torModeToString(mode)),
          mode,
        );
      }
    });

    test('an unknown value falls back to builtIn, never to disabled', () {
      // A corrupt or future preference must not silently turn Tor off.
      for (final junk in ['', 'BUILTIN', 'off', 'nonsense', 'Disabled']) {
        expect(TorSettingsService.torModeFromString(junk), TorMode.builtIn, reason: junk);
      }
    });

    test('the persisted strings are the ones the apps already wrote', () {
      // Renaming any of these resets the setting for every existing user.
      expect(TorSettingsService.torModeToString(TorMode.builtIn), 'builtIn');
      expect(TorSettingsService.torModeToString(TorMode.external), 'external');
      expect(TorSettingsService.torModeToString(TorMode.disabled), 'disabled');
      expect(InfraPreferenceKeys.torMode, 'torMode');
      expect(InfraPreferenceKeys.torSocksPort, 'torSocksPort');
      expect(InfraPreferenceKeys.torUseOrbot, 'torUseOrbot');
      expect(InfraPreferenceKeys.loggingEnabled, 'verboseLoggingEnabled');
    });
  });

  group('the built-in Tor runs only while it is the chosen mode', () {
    late List<String> calls;

    setUp(() {
      calls = [];
      settings.startBuiltIn = () async => calls.add('start');
      settings.stopBuiltIn = () async => calls.add('stop');
    });

    test('choosing Built-in starts it now, not at the next launch', () async {
      await settings.save(torMode: TorMode.disabled);
      calls.clear();
      await settings.save(torMode: TorMode.builtIn);
      await Future<void>.delayed(Duration.zero);
      expect(calls, ['start']);
    });

    test('switching away stops it, and coming back starts it again', () async {
      for (final mode in [TorMode.external, TorMode.disabled]) {
        await settings.save(torMode: TorMode.builtIn);
        await Future<void>.delayed(Duration.zero);
        calls.clear();
        await settings.save(torMode: mode, socksPort: '9150');
        await settings.save(torMode: TorMode.builtIn);
        await Future<void>.delayed(Duration.zero);
        expect(calls, ['stop', 'start'], reason: mode.name);
      }
    });

    test('a save between two other modes leaves it alone', () async {
      await settings.save(torMode: TorMode.external, socksPort: '9150');
      calls.clear();
      await settings.save(torMode: TorMode.disabled);
      expect(calls, isEmpty);
    });

    test('a start or stop that fails does not fail the save', () async {
      settings.startBuiltIn = () async => throw StateError('no bootstrap');
      settings.stopBuiltIn = () async => throw StateError('no release');
      await settings.save(torMode: TorMode.disabled);
      await expectLater(settings.save(torMode: TorMode.builtIn), completes);
      await Future<void>.delayed(Duration.zero);
      await expectLater(settings.save(torMode: TorMode.disabled), completes);
      expect(settings.torMode, TorMode.disabled);
    });

    test('at launch an external proxy gets no built-in Tor', () async {
      await SharedPreferencesService.set<String>(InfraPreferenceKeys.torMode, 'external');
      await settings.startBuiltInIfChosen(walletExists: true);
      expect(calls, isEmpty);
    });

    test('at launch before onboarding nothing starts: the default is not a choice', () async {
      await settings.startBuiltInIfChosen(walletExists: false);
      expect(settings.torMode, TorMode.builtIn, reason: 'still the fail-closed default');
      expect(calls, isEmpty);
    });

    test('at launch a saved Built-in starts, and a failed bootstrap does not throw', () async {
      await SharedPreferencesService.set<String>(InfraPreferenceKeys.torMode, 'builtIn');
      await settings.startBuiltInIfChosen(walletExists: false);
      expect(calls, ['start'], reason: 'chosen at onboarding, before the wallet was made');

      settings.startBuiltIn = () async => throw StateError('bootstrap timed out');
      await expectLater(settings.startBuiltInIfChosen(walletExists: true), completes);
    });

    test('at launch a wallet with nothing saved keeps the built-in default', () async {
      // Its onboarding predates the Tor step, and it has run on built-in since.
      await settings.startBuiltInIfChosen(walletExists: true);
      expect(calls, ['start']);
    });

    test('a choice saved this session counts at the next launch check', () async {
      await settings.save(torMode: TorMode.builtIn);
      await Future<void>.delayed(Duration.zero);
      calls.clear();
      await settings.startBuiltInIfChosen(walletExists: false);
      expect(calls, ['start']);
    });

    test('a mode saved by another isolate counts after a reload, and stops Tor here', () async {
      await settings.save(torMode: TorMode.builtIn);
      await Future<void>.delayed(Duration.zero);
      calls.clear();

      // Written beneath this isolate's copy of the settings.
      store.values[InfraPreferenceKeys.torMode] = 'external';
      store.values[InfraPreferenceKeys.torSocksPort] = '9150';
      await settings.ensureLoaded();
      expect(settings.torMode, TorMode.builtIn, reason: 'loaded once');

      await settings.reload();
      expect(settings.torMode, TorMode.external);
      expect((await settings.getProxy())?.port, 9150);
      expect(calls, ['stop']);

      calls.clear();
      store.values[InfraPreferenceKeys.torMode] = 'disabled';
      await settings.reload();
      expect(await settings.getProxy(), isNull);
      expect(calls, isEmpty, reason: 'there was no built-in Tor to stop');
    });

    test('ensureConnected starts no Tor for an external proxy or none', () async {
      await SharedPreferencesService.set<String>(InfraPreferenceKeys.torMode, 'external');
      expect(await settings.ensureConnected(), isTrue, reason: 'the proxy is the user\'s');

      settings.resetForTesting();
      settings.startBuiltIn = () async => calls.add('start');
      await SharedPreferencesService.set<String>(InfraPreferenceKeys.torMode, 'disabled');
      expect(await settings.ensureConnected(), isFalse, reason: 'there is no Tor to report');
      expect(calls, isEmpty);
    });
  });

  group('load and save', () {
    test('defaults when nothing is persisted', () async {
      await settings.loadSettings();
      expect(settings.torMode, TorMode.builtIn);
      expect(settings.socksPort, '9050');
      expect(settings.useOrbot, isFalse);
    });

    test('save then load round-trips', () async {
      await settings.save(torMode: TorMode.external, socksPort: '9150', useOrbot: true);
      settings.resetForTesting();
      await settings.loadSettings();

      expect(settings.torMode, TorMode.external);
      expect(settings.socksPort, '9150');
      expect(settings.useOrbot, isTrue);
    });

    test('omitted fields are left untouched', () async {
      await settings.save(torMode: TorMode.builtIn, socksPort: '9150', useOrbot: true);
      await settings.save(torMode: TorMode.disabled);

      expect(settings.torMode, TorMode.disabled);
      expect(settings.socksPort, '9150');
      expect(settings.useOrbot, isTrue);
      expect(store.values[InfraPreferenceKeys.torSocksPort], '9150');
    });

    test('a partially written preference set still loads', () async {
      store.values[InfraPreferenceKeys.torMode] = 'external';
      await settings.loadSettings();
      expect(settings.torMode, TorMode.external);
      expect(settings.socksPort, '9050');
    });
  });

  group('getProxy', () {
    test('disabled yields no proxy', () async {
      await settings.save(torMode: TorMode.disabled);
      expect(await settings.getProxy(), isNull);
    });

    test('external points at loopback on the configured port', () async {
      await settings.save(torMode: TorMode.external, socksPort: '9150');
      final proxy = await settings.getProxy();
      expect(proxy, isNotNull);
      expect(proxy!.port, 9150);
      expect(proxy.host.address, '127.0.0.1');
    });

    test('an unusable external port reads as Tor unavailable', () async {
      for (final bad in ['not-a-port', '', '  ', '0', '-1', '70000', '90.5']) {
        await settings.save(torMode: TorMode.external, socksPort: bad);
        expect(await settings.getProxy(), isNull, reason: 'port "$bad"');
      }
    });

    test('a usable external port still resolves', () async {
      await settings.save(torMode: TorMode.external, socksPort: ' 9150 ');
      expect((await settings.getProxy())?.port, 9150, reason: 'surrounding space is tolerated');
    });
  });

  group('settings reach a caller that asks before startup finishes', () {
    // The app calls `loadSettings()` at startup without awaiting it, so a
    // connection opened in that window used to see the constructed defaults —
    // built-in Tor on 9050 — whatever the user had chosen.
    test('getProxy loads the persisted mode rather than the default', () async {
      SharedPreferencesService.store = MemoryPreferenceStore();
      await SharedPreferencesService.set<String>(InfraPreferenceKeys.torMode, 'disabled');

      final settings = TorSettingsService.sharedInstance;
      // Deliberately no loadSettings() call: this is the un-awaited window.
      expect(await settings.getProxy(), isNull, reason: 'disabled must win over the default');
    });

    test('getProxy picks up a custom external port with no startup call', () async {
      SharedPreferencesService.store = MemoryPreferenceStore();
      await SharedPreferencesService.set<String>(InfraPreferenceKeys.torMode, 'external');
      await SharedPreferencesService.set<String>(InfraPreferenceKeys.torSocksPort, '9150');

      final proxy = await TorSettingsService.sharedInstance.getProxy();
      expect(proxy?.port, 9150, reason: 'not the 9050 default');
    });

    test('the load happens once, not on every proxy lookup', () async {
      SharedPreferencesService.store = MemoryPreferenceStore();
      await SharedPreferencesService.set<String>(InfraPreferenceKeys.torMode, 'external');

      final settings = TorSettingsService.sharedInstance;
      await settings.getProxy();

      // A later save must not be undone by a re-read on the next lookup.
      await settings.save(torMode: TorMode.external, socksPort: '9151');
      expect((await settings.getProxy())?.port, 9151);
    });
  });
}
