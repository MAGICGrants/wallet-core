import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_infra/testing.dart';
import 'package:wallet_infra/wallet_infra.dart';
import 'package:wallet_monero/wallet_monero.dart';
import 'package:wallet_monero_oxide/wallet_monero_oxide.dart';

const _oldSeed =
    'raven tail swear infant grief assist regular lamp duck valid someone little harsh '
    'puppy airport language';
const _newSeed =
    'eagle make win stable gift guide few series obscure envelope oblige inflict '
    'over proof assault gossip';
const _bip39 =
    'abandon abandon abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon about';

/// The wallet manager on the real library: what the app does with a wallet's
/// files, on the files the library really writes. Every other test has a fake
/// on one side or the other, and two halves can each be right about a different
/// contract.
///
/// Nothing is contacted. Moving an earlier version's files over is tested in
/// the library (`rust/src/api.rs`), which can write such files.
///
/// Needs MONERO_OXIDE_LIBRARY, a host build of the library, and skips without
/// one; CI has one, and sets REQUIRE_NATIVE_CRYPTO=1 so that it cannot skip.
void main() {
  final library = Platform.environment['MONERO_OXIDE_LIBRARY'];
  final required = Platform.environment['REQUIRE_NATIVE_CRYPTO'] == '1';

  void native(String description, Future<void> Function() body) =>
      test(description, body, skip: library == null && !required ? 'no host library' : null);

  late Directory tmp;

  setUpAll(() {
    WalletFileCrypto.kdf = const FastTestPbkdf2();
    MoneroSeedCodec.current = const OxideSeedCodec();
  });
  tearDownAll(() {
    WalletFileCrypto.kdf = null;
    MoneroSeedCodec.current = null;
  });

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('oxide_wallet_files');
    SharedPreferencesService.store = MemoryPreferenceStore();
    syncFrequencyPlatform = 'android';
    await saveSyncFrequency(SyncFrequency.off);
    WalletSecrets.store = MemorySecretStore();
    WalletSecrets.holdsWalletPassword = true;
    WalletAppConfig.install(WalletAppConfig.skylight, directories: FixedDirectories(tmp));
    useTestCaBundle();
    AddressLabelKey.resetForTesting();
    WalletLog.sink = MemoryLogSink();
  });

  tearDown(() {
    syncFrequencyPlatform = Platform.operatingSystem;
    WalletManager.atStep = null;
    AddressLabelKey.resetForTesting();
    WalletAppConfig.resetForTesting();
    CaBundle.resetForTesting();
    SharedPreferencesService.resetForTesting();
    WalletSecrets.resetForTesting();
    WalletLog.resetForTesting();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  (WalletManager, MoneroWallet) launch() {
    final w = MoneroWallet(backend: const OxideMoneroBackend(), appVersion: '3.0.0');
    final m = WalletManager(coins: () => [w]);
    addTearDown(m.dispose);
    return (m, w);
  }

  Future<void> connection(MoneroWallet w, String type) async {
    w.setConnection(
      // Nothing listens there.
      address: '127.0.0.1:9',
      proxyPort: '',
      useTor: false,
      connectionType: type,
    );
    await w.persistCurrentConnection();
  }

  Future<void> mode(String type) async {
    final w = MoneroWallet(backend: const OxideMoneroBackend());
    await connection(w, type);
    w.dispose();
  }

  Future<void> restore(WalletManager m, SeedSource seed, {bool startOver = false}) =>
      m.restoreAll(seed: seed, from: const RestorePoint.seedBirthday(), startOver: startOver);

  /// A wallet from [seed], as an earlier session left it: its address.
  Future<String> wallet(SeedSource seed) async {
    final (m, w) = launch();
    m.useGeneratedPassword();
    await restore(m, seed);
    final address = w.getPrimaryAddress();
    await m.fullyLock();
    return address;
  }

  /// The next start, up to an open wallet: its address, or null when there is
  /// no wallet.
  Future<String?> nextStart() async {
    final (m, w) = launch();
    if (!await m.startUp()) return null;
    await m.openAll();
    expect(m.openProblem, isNull);
    expect(w.isLoaded, isTrue);
    final address = w.getPrimaryAddress();
    await m.fullyLock();
    return address;
  }

  Future<void> empty() async {
    final (m, _) = launch();
    await m.deleteAll();
  }

  String path(String file) => '${tmp.path}/mywallet.mox/$file';

  List<String> names() => [for (final e in tmp.listSync()) e.path.split('/').last]..sort();

  void damage(String file) {
    final bytes = File(path(file)).readAsBytesSync();
    bytes[bytes.length ~/ 2] ^= 1;
    File(path(file)).writeAsBytesSync(bytes);
  }

  /// See `interrupted_restore_test.dart` in wallet_domain.
  Future<bool> killedAt(int step, Future<void> Function() action) async {
    final killed = Completer<bool>();
    var at = 0;
    WalletManager.atStep = (_) async {
      if (at++ != step) return;
      killed.complete(true);
      await Completer<void>().future;
    };
    unawaited(
      action().then(
        (_) => killed.isCompleted ? null : killed.complete(false),
        onError: (Object e, StackTrace s) => killed.isCompleted ? null : killed.completeError(e, s),
      ),
    );
    final result = await killed.future;
    WalletManager.atStep = null;
    AppSession.lock();
    return result;
  }

  for (final (format, type) in [('polyseed', 'node'), ('polyseed', 'lws'), ('bip39', 'node')]) {
    native('a new wallet from a $format seed opens again, for $type', () async {
      if (format == 'bip39') {
        WalletAppConfig.install(WalletAppConfig.spice, directories: FixedDirectories(tmp));
      }
      await mode(type);
      final address = await wallet(
        format == 'bip39' ? const Bip39Seed(_bip39) : const PolyseedSeed(_newSeed),
      );
      expect(address, startsWith('4'));
      expect(await nextStart(), address);
      // Nothing under an earlier version's names.
      expect(names().where((n) => n.contains('wallet') && !n.contains('.mox')), isEmpty);
      await empty();
      expect(await nextStart(), isNull);
      expect(names().where((n) => !n.endsWith('.lock')), isEmpty);
    });
  }

  native('switching the mode keeps one set of keys and a scan for each', () async {
    await mode('node');
    final address = await wallet(const PolyseedSeed(_newSeed));
    final keys = File(path('keys')).readAsBytesSync();
    final (m, w) = launch();
    expect(await m.startUp(), isTrue);
    await m.openAll();
    for (final type in ['lws', 'node', 'lws']) {
      await connection(w, type);
      await w.applyConnectionChange(password: m.passwordForGuard!);
      expect(w.isLoaded, isTrue);
      expect(w.getPrimaryAddress(), address);
    }
    await m.fullyLock();
    expect(File(path('keys')).readAsBytesSync(), keys);
    expect(File(path('scan-node')).existsSync() && File(path('scan-lws')).existsSync(), isTrue);
    expect(await nextStart(), address);
  });

  for (final file in ['keys', 'records', 'scan-node']) {
    for (final gone in [false, true]) {
      native('$file ${gone ? 'gone' : 'damaged'}: the same wallet opens', () async {
        await mode('node');
        final address = await wallet(const PolyseedSeed(_newSeed));
        gone ? File(path(file)).deleteSync() : damage(file);
        expect(await nextStart(), address);
        expect(await nextStart(), address, reason: 'and stays mended');
      });
    }
  }

  native('files under another password are left exactly as they are', () async {
    await mode('node');
    await wallet(const PolyseedSeed(_newSeed));
    final stored = await WalletPasswordStore.current.readCopy();
    final keys = File(path('keys')).readAsBytesSync();
    await storeKeystoreWalletPassword('another');
    final (m, w) = launch();
    expect(await m.startUp(), isTrue);
    await m.openAll();
    expect(w.isLoaded, isFalse);
    expect(m.openProblem?.problem, WalletFileProblem.wrongPassword);
    expect(File(path('keys')).readAsBytesSync(), keys);
    await storeKeystoreWalletPassword(stored!);
    expect(await nextStart(), isNotNull);
  });

  native('killed at any step of a new wallet, it is there whole or not at all', () async {
    await mode('node');
    final address = await wallet(const PolyseedSeed(_newSeed));
    await empty();
    final found = <String?>[];
    for (var step = 0; ; step++) {
      await mode('node');
      final (m, _) = launch();
      m.useGeneratedPassword();
      final killed = await killedAt(step, () => restore(m, const PolyseedSeed(_newSeed)));
      found.add(await nextStart());
      await empty();
      if (!killed) break;
    }
    expect(found.first, isNull);
    expect(found.skipWhile((a) => a == null), everyElement(address));
    expect(found.where((a) => a != null).length, greaterThan(2));
  });

  native('killed at any step of starting over, the old wallet or the new one is whole', () async {
    await mode('node');
    final newAddress = await wallet(const PolyseedSeed(_newSeed));
    await empty();
    final found = <String?>[];
    String? oldAddress;
    for (var step = 0; ; step++) {
      await mode('node');
      oldAddress = await wallet(const PolyseedSeed(_oldSeed));
      final (m, _) = launch();
      m.useGeneratedPassword();
      final killed = await killedAt(
        step,
        () => restore(m, const PolyseedSeed(_newSeed), startOver: true),
      );
      found.add(await nextStart());
      if (found.last == newAddress) {
        expect(names().where((n) => n.contains('mywallet.mox.aside-')), isNotEmpty);
      }
      await empty();
      if (!killed) break;
    }
    final firstNew = found.indexOf(newAddress);
    expect(firstNew, greaterThan(0));
    expect(found.take(firstNew), everyElement(oldAddress));
    expect(found.skip(firstNew), everyElement(newAddress));
  });

  /// 25 words of the list whose last is not the checksum: a typing mistake.
  final typo = MoneroLegacySeed([...List.filled(24, 'abbey'), 'zones'].join(' '));

  native('a phrase the library refuses changes nothing over a wallet that is there', () async {
    await mode('node');
    final address = await wallet(const PolyseedSeed(_newSeed));
    Map<String, List<int>> files() => {
      for (final e in tmp.listSync(recursive: true))
        if (e is File) e.path: e.readAsBytesSync(),
    };
    final before = files();
    final password = await WalletPasswordStore.current.readCopy();
    final (m, _) = launch();
    m.useGeneratedPassword();
    await expectLater(restore(m, typo, startOver: true), throwsA(isA<InvalidSeedException>()));
    expect(files(), before);
    expect(await WalletPasswordStore.current.readCopy(), password);
    expect(await nextStart(), address);
  });

  native('the same where the password is typed: the old one still opens the wallet', () async {
    WalletSecrets.holdsWalletPassword = false;
    addTearDown(TypedPasswordStore.instance.resetForTesting);
    await mode('node');
    final (first, _) = launch();
    first.setWalletPassword('old typed');
    await restore(first, const PolyseedSeed(_newSeed));
    await first.fullyLock();
    // An old wallet, from before the app stored the phrase.
    await SeedStore.delete();
    final (m, _) = launch();
    m.setWalletPassword('new typed');
    await expectLater(restore(m, typo, startOver: true), throwsA(isA<InvalidSeedException>()));
    await m.fullyLock();
    final (next, w) = launch();
    expect(await next.startUp(), isTrue);
    expect(await next.unlockWithTypedPassword('new typed'), isFalse);
    expect(await next.unlockWithTypedPassword('old typed'), isTrue);
    await next.openAll();
    expect(w.isLoaded, isTrue);
    await next.fullyLock();
  });

  native('the last subaddress there is opens, and a saved one after it does not matter', () async {
    const last = MoneroConsts.maxSubaddressIndex;
    for (final type in ['lws', 'node']) {
      await mode(type);
      final address = await wallet(const PolyseedSeed(_newSeed));
      // An earlier version could save one more, which the library refuses.
      for (final (saved, shown) in [(last, last), (last + 1, 1)]) {
        final (m, w) = launch();
        await SharedPreferencesService.set<int>('unusedSubaddressIndex', saved);
        await SharedPreferencesService.set<bool>('unusedSubaddressIndexIsSupported', true);
        expect(await m.startUp(), isTrue);
        await m.openAll();
        expect((m.openProblem, w.isLoaded), (null, true), reason: '$type at $saved');
        expect(w.getPrimaryAddress(), address);
        w.postJson = (_, _) async => 200;
        await w.setServerSupportsSubaddresses(true);
        await w.loadUnusedSubaddressIndex();
        expect(w.unusedSubaddress?.index, shown, reason: '$type at $saved');
        expect(w.getReceiveAddress(), startsWith('8'));
        await m.fullyLock();
      }
      await empty();
    }
  });

  native('the library says which 25 words are a phrase', () async {
    await mode('node');
    final (m, w) = launch();
    m.useGeneratedPassword();
    await restore(m, const PolyseedSeed(_newSeed));
    final codec = MoneroSeedCodec.current;
    expect(codec.isLegacyPhrase(await w.readLegacySeed()), isTrue);
    expect(codec.isLegacyPhrase(typo.mnemonic), isFalse);
    await m.fullyLock();
  });

  native('killed at any step of a delete, the next start has no wallet', () async {
    for (var step = 0; ; step++) {
      await mode('node');
      await wallet(const PolyseedSeed(_newSeed));
      final (m, _) = launch();
      final killed = await killedAt(step, m.deleteAll);
      expect(await nextStart(), isNull, reason: 'step $step');
      expect(names().where((n) => !n.endsWith('.lock')), isEmpty, reason: 'step $step');
      if (!killed) break;
    }
  });
}
