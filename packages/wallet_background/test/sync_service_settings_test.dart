import 'dart:io';
import 'dart:ui' show IsolateNameServer;

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_background/wallet_background.dart';
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_infra/testing.dart';
import 'package:wallet_infra/wallet_infra.dart';

import 'fake_background_wallet.dart';

/// The Continuous Sync service runs beside the app, in an isolate of its own
/// that can live for days. The user changes the settings in the app's.

/// Settings on disk as this isolate sees them: from the copy it made when it
/// first read them, like `shared_preferences`.
class _CopiedStore extends PreferenceStore {
  final Map<String, Object> disk = {};
  Map<String, Object>? _copy;

  /// When set, [reload] throws it.
  Object? unreadable;

  @override
  Future<Object?> read(String key) async => (_copy ??= {...disk})[key];

  @override
  Future<void> write(String key, Object value) async {
    disk[key] = value;
    (_copy ??= {...disk})[key] = value;
  }

  @override
  Future<void> remove(String key) async {
    disk.remove(key);
    _copy?.remove(key);
  }

  @override
  Future<void> reload() async {
    if (unreadable case final error?) throw error;
    _copy = null;
  }
}

/// A wallet that reads its connection from the settings, as every coin does.
class _Wallet extends FakeBackgroundWallet {
  _Wallet() : super('ETH');

  static final List<_Wallet> built = [];
  static final List<String> connects = [];

  @override
  bool get supportsExplorerUrl => true;

  @override
  List<String> get connectionTypeOptions => const [];

  @override
  Future<void> loadPersistedConnection() async {
    final c = await getPersistedConnection();
    setConnection(address: c.address, proxyPort: c.proxyPort, useTor: c.useTor);
    final e = await getPersistedExplorerConnection();
    setExplorerConnection(address: e.address, proxyPort: e.proxyPort, useTor: e.useTor);
  }

  @override
  Future<void> connectToDaemonImpl({
    required String address,
    String? proxyPort,
    String? password,
  }) async => connects.add('$address via ${proxyPort ?? ''}');

  String key(String name) => connPrefKey(name);
}

void main() {
  late Directory tmp;
  late _CopiedStore settings;
  late BackgroundSyncTaskHandler service;

  setUpAll(() => WalletFileCrypto.kdf = const FastTestPbkdf2());
  tearDownAll(() => WalletFileCrypto.kdf = null);

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('sync_service_settings');
    settings = _CopiedStore();
    SharedPreferencesService.store = settings;
    WalletSecrets.store = MemorySecretStore();
    WalletAppConfig.install(WalletAppConfig.spice, directories: FixedDirectories(tmp));
    WalletLog.sink = MemoryLogSink();
    TorSettingsService.sharedInstance.resetForTesting();
    _Wallet.built.clear();
    _Wallet.connects.clear();
    BackgroundSync.coins = () {
      final w = _Wallet();
      _Wallet.built.add(w);
      return [w];
    };
    service = BackgroundSyncTaskHandler();
  });

  tearDown(() async {
    await service.onDestroy(DateTime.now(), false);
    BackgroundSync.coins = () => const [];
    WalletAppConfig.resetForTesting();
    SharedPreferencesService.resetForTesting();
    WalletSecrets.resetForTesting();
    TorSettingsService.sharedInstance.resetForTesting();
    WalletLog.resetForTesting();
    tmp.deleteSync(recursive: true);
  });

  Future<void> until(bool Function() done) async {
    for (var i = 0; i < 600 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(done(), isTrue, reason: 'timed out');
  }

  bool registered() => IsolateNameServer.lookupPortByName(WalletHolders.serviceName) != null;

  /// The app was closed or locked: the service takes the wallets.
  void appLetsGo() =>
      service.onReceiveData(SyncMessage.pong(holds: false, synced: false, token: 'app'));

  /// The user opens the app: the service closes its wallets.
  Future<void> appOpens() async {
    service.onReceiveData(SyncMessage.hello);
    await until(() => !registered());
  }

  /// What the app's isolate leaves on disk when the user saves.
  void saves({required String server, required bool tor, String torPort = '9050'}) {
    final names = _Wallet();
    addTearDown(names.dispose);
    settings.disk.addAll({
      names.key('connectionAddress'): server,
      names.key('connectionUseTor'): tor,
      names.key('explorerAddress'): 'explorer.$server',
      names.key('explorerUseTor'): tor,
      SettingsKeys.torMode: 'external',
      SettingsKeys.torSocksPort: torPort,
    });
  }

  test('what the user changed in the app holds the next time the service syncs', () async {
    saves(server: 'old.example.com', tor: false);
    settings.disk[SettingsKeys.notificationsEnabled] = true;
    appLetsGo();
    await until(() => _Wallet.connects.isNotEmpty);
    expect(_Wallet.connects, ['old.example.com via ']);

    await appOpens();
    saves(server: 'new.example.com', tor: true, torPort: '9150');
    settings.disk[SettingsKeys.notificationsEnabled] = false;

    appLetsGo();
    await until(() => _Wallet.connects.length == 2);
    expect(_Wallet.connects.last, 'new.example.com via 9150');
    final wallet = _Wallet.built.last;
    expect(wallet.explorerAddress, 'explorer.new.example.com');
    expect(wallet.explorerUseTor, isTrue);
    expect(await SharedPreferencesService.get<bool>(SettingsKeys.notificationsEnabled), isFalse);
  });

  test('settings that cannot be read are not taken from the old copy', () async {
    saves(server: 'old.example.com', tor: false);
    appLetsGo();
    await until(() => _Wallet.connects.isNotEmpty);
    await appOpens();

    settings.unreadable = const FileSystemException('unreadable');
    appLetsGo();
    await until(registered);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(_Wallet.connects, ['old.example.com via '], reason: 'nothing was connected');
  });
}
