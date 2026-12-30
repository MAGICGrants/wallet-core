import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_backup/wallet_backup.dart';
import 'package:wallet_domain/testing.dart';
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_infra/testing.dart';
import 'package:wallet_infra/wallet_infra.dart';

import 'support/fake_wallet.dart';

/// A location can stop answering: a network drive that went away, a cloud
/// folder with files to fetch. The backup may wait for it. A lock, an unlock
/// and a delete do not.

const _seed = PolyseedSeed(
  'raven tail swear infant grief assist regular lamp duck valid someone little harsh puppy '
  'airport language',
);
const _address =
    '49vDbkSo7eve3J41sBdjvjaBUyz8qHohsQcGtRf63qEUTMBvmA45fpp5pSacMdSg7A3b71RejLzB8EkGbfjp5PELVF2N4Zn';

/// A location whose calls wait for [stall], when set, or take [slow].
class _Location extends MemoryLocation {
  _Location(super.id);

  Completer<void>? stall;
  Duration Function()? slow;
  int waiting = 0;

  Future<void> _wait() async {
    if (slow?.call() case final time?) await Future<void>.delayed(time);
    final gate = stall;
    if (gate == null) return;
    waiting++;
    await gate.future;
  }

  @override
  Future<List<String>> list(String folder) async {
    await _wait();
    return super.list(folder);
  }

  @override
  Future<Uint8List?> read(String folder, String name) async {
    await _wait();
    return super.read(folder, name);
  }

  @override
  Future<void> create(String folder, String name, Uint8List data) async {
    await _wait();
    return super.create(folder, name, data);
  }
}

class _Device {
  _Device(this.root, this.locations, {Duration patience = const Duration(minutes: 2)}) {
    all.add(this);
    service = MetadataBackupService(
      localRoot: () => _dir('local'),
      stateRoot: () => _dir('state'),
      locations: [for (final l in locations) BackupLocationConfig(location: l)],
      paymentUploadDelay: Duration.zero,
      watchDelay: Duration.zero,
      locationPatience: patience,
      observeLifecycle: false,
      readContacts: () async {
        await onRead?.call();
        return contacts;
      },
      applyContactChanges: (c) async => contacts = applyContactChanges(contacts, c),
      readLabels: () async => labels,
      applyLabelChanges: (c) async => labels = applyAddressLabelChanges(labels, c),
    );
  }

  /// Each use of this device's disk asks for one of these first. The one that
  /// brings [diskSteps] to 0 finds the disk full.
  Future<Directory> _dir(String name) async {
    if (diskSteps case final left?) {
      diskSteps = left - 1;
      if (left == 1) throw const FileSystemException('No space left on device');
    }
    return Directory('${root.path}/$name');
  }

  /// Every device of the running test.
  static final all = <_Device>[];

  int? diskSteps;
  Future<void> Function()? onRead;

  final Directory root;
  final List<MemoryLocation> locations;
  late final MetadataBackupService service;
  final wallet = FakeWallet('XMR', seedFormats: {SeedFormat.polyseed});
  List<String> contacts = [];
  List<AddressLabel> labels = [];

  Set<String> get names => {
    for (final e in contacts) Contact.fromJson(json.decode(e) as Map<String, dynamic>).name,
  };

  void addContact(String name) => contacts = [
    ...contacts,
    json.encode(Contact(id: name, name: name, addresses: const {'XMR': _address}).toJson()),
  ];

  Future<void> open() => service.open(_seed, wallets: [wallet]);

  bool get hasFiles =>
      root.existsSync() && root.listSync(recursive: true).whereType<File>().isNotEmpty;
}

/// Says when it was told to drop its keys.
class _Wallet extends FakeWallet {
  _Wallet() : super('XMR', existing: true, seedFormats: {SeedFormat.polyseed});
  bool keysDropped = false;

  @override
  Future<void> close() {
    keysDropped = true;
    return super.close();
  }

  @override
  Future<bool> enterViewOnlyMode() async => keysDropped = true;
}

void main() {
  late Directory tmp;
  late _Location place;

  setUpAll(() {
    MoneroSeedCodec.current = const RecordedSeedCodec();
    WalletFileCrypto.kdf = const FastTestPbkdf2();
  });
  tearDownAll(() {
    MoneroSeedCodec.current = null;
    WalletFileCrypto.kdf = null;
  });

  setUp(() async {
    SharedPreferencesService.store = MemoryPreferenceStore();
    WalletSecrets.store = MemorySecretStore();
    WalletLog.sink = MemoryLogSink();
    AddressLabelKey.resetForTesting();
    await SharedPreferencesService.set<bool>(MetadataBackupService.enabledPrefKey, true);
    for (final id in ['place', 'other']) {
      await SharedPreferencesService.set<bool>(MetadataBackupService.enabledKey(id), true);
    }
    tmp = await Directory.systemTemp.createTemp('stalled_location');
    WalletAppConfig.install(WalletAppConfig.skylight, directories: FixedDirectories(tmp));
    place = _Location('place');
  });

  tearDown(() async {
    // Closed first, as its location may never answer. A write under way still
    // finishes, and has to before its folder goes.
    for (final d in _Device.all) {
      await d.service.close();
      await d.service.idle();
    }
    _Device.all.clear();
    MetadataBackup.instance = null;
    AddressLabelKey.resetForTesting();
    WalletAppConfig.resetForTesting();
    WalletSecrets.resetForTesting();
    SharedPreferencesService.resetForTesting();
    WalletLog.resetForTesting();
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  _Device device(String name, {List<MemoryLocation>? at, Duration? patience}) => _Device(
    Directory('${tmp.path}/$name'),
    at ?? [place],
    patience: patience ?? const Duration(minutes: 2),
  );

  /// [place] stops answering with a sync under way.
  Future<void> stallDuringSync(_Device d) async {
    place.stall = Completer<void>();
    unawaited(d.service.sync());
    while (place.waiting == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
  }

  void answerAgain() {
    place.stall?.complete();
    place.stall = null;
  }

  Future<void> soon(Future<void> work) => work.timeout(const Duration(seconds: 1));

  for (final (name, act) in [
    ('a full lock', (WalletManager m) => m.fullyLock()),
    ('App Lock', (WalletManager m) => m.lockSpend()),
    ('a delete', (WalletManager m) => m.deleteAll()),
  ]) {
    test('$name does not wait for it', () async {
      final d = device('a');
      final wallet = _Wallet()..setIsLoadedForTesting(true);
      await d.service.open(_seed, wallets: [wallet]);
      MetadataBackup.instance = d.service;
      final m = WalletManager(coins: () => [wallet])..setWalletPassword('pw');
      await stallDuringSync(d);

      await soon(act(m));
      if (name == 'a delete') {
        expect(wallet.deleteFileCount, 1);
        expect(d.hasFiles, isFalse);
      } else {
        expect(wallet.keysDropped, isTrue);
      }
      expect(d.service.availability, BackupAvailability.closed);

      // It answers after all. Nothing comes of it.
      answerAgain();
      await pumpEventQueue();
      expect(d.service.availability, BackupAvailability.closed);
      if (name == 'a delete') expect(d.hasFiles, isFalse, reason: 'nothing put back');
      m.dispose();
    });
  }

  test('an unlock opens it again while the old sync still waits', () async {
    final d = device('a')..addContact('Alice');
    await d.open();
    d.addContact('Bob');
    await stallDuringSync(d);
    await d.service.close();
    final old = place.stall!;
    place.stall = null;

    await soon(d.open());
    d.addContact('Carol');
    await d.service.sync();
    old.complete();
    await pumpEventQueue();
    await d.service.sync();
    expect(d.service.isOpen, isTrue);
    expect(d.service.lastError, isNull);

    final other = device('b');
    await other.open();
    expect(other.names, {'Alice', 'Bob', 'Carol'});
  });

  test('a lock during the unlock\'s key derivation leaves it closed', () async {
    final d = device('a');
    final opening = d.open(); // Not awaited by the wallet manager either.
    await d.service.close();
    await opening;
    expect(d.service.availability, BackupAvailability.closed);
    expect(d.service.folderName, isNull);
  });

  test('whoever waits for an answer gets one when it closes', () async {
    final d = device('a');
    await d.open();
    await stallDuringSync(d);
    final waiting = [
      expectLater(d.service.findBackups(), throwsStateError),
      expectLater(d.service.exportBundle(), throwsStateError),
      expectLater(d.service.deleteFromLocation('place'), throwsStateError),
      expectLater(d.service.filesIn('place'), completion(0)),
      expectLater(d.service.sync(), completes),
    ];
    await d.service.close();
    await soon(Future.wait(waiting));
  });

  test('turning it off does not wait for it, and leaves no copy behind', () async {
    final d = device('a')..addContact('Alice');
    await d.open();
    expect(d.hasFiles, isTrue);
    await stallDuringSync(d);
    final off = d.service.setEnabled(false);
    await soon(off);
    expect(d.hasFiles, isFalse);
    // Which the app may have marked: iOS leaves it out of the phone's backups.
    expect(Directory('${d.root.path}/state').existsSync(), isTrue);
    answerAgain();
    await pumpEventQueue();
    expect(d.hasFiles, isFalse);

    // On again, it starts from what the location holds.
    await d.service.setEnabled(true, locations: ['place']);
    expect(d.names, {'Alice'});
    expect(d.service.fileCount, greaterThan(0));
  });

  test('nor does the switch of the last location', () async {
    final d = device('a')..addContact('Alice');
    await d.open();
    await stallDuringSync(d);
    await soon(d.service.setLocationEnabled('place', false));
    expect(d.service.statusOf('place').enabled, isFalse);
    answerAgain();
    await d.service.idle();
  });

  test('what an earlier time left on the disk is no base for the next', () async {
    final a = device('a')
      ..addContact('Alice')
      ..addContact('Bob');
    final b = device('b');
    await a.open();
    await b.open();
    // Killed as it was turned off, before its files went.
    await a.service.close();
    await SharedPreferencesService.set<bool>(MetadataBackupService.enabledPrefKey, false);
    final again = device('a')..contacts = a.contacts.take(1).toList();
    await again.open();
    await again.service.setEnabled(true, locations: ['place']);
    await b.service.sync();
    expect((again.names, b.names).toString(), '({Alice, Bob}, {Alice, Bob})');
  });

  test('its switch turned off, then a lock: nothing stays, and the next time joins', () async {
    final a = device('a')
      ..addContact('Alice')
      ..addContact('Bob');
    final b = device('b');
    await a.open();
    await b.open();
    expect(b.names, {'Alice', 'Bob'});

    // As the screen does it, once the last location is off.
    await stallDuringSync(a);
    final off = a.service
        .setLocationEnabled('place', false)
        .then((_) => a.service.setEnabled(false));
    await a.service.close();
    answerAgain();
    await soon(off);
    expect(a.hasFiles, isFalse);

    // What goes from the address book while it is off goes from this one only.
    await a.open();
    a.contacts = a.contacts.take(1).toList();
    await a.service.setEnabled(true, locations: ['place']);
    await b.service.sync();
    expect(b.names, {'Alice', 'Bob'});
  });

  test('turned off while it opens, it is open and off, and goes on again', () async {
    for (var moment = 0; moment < 12; moment++) {
      final d = device('off $moment')..addContact('Alice');
      final opening = d.open();
      await Future<void>.delayed(Duration(microseconds: moment * 400));
      await d.service.setEnabled(false);
      await opening;
      expect(d.service.isOpen, isTrue, reason: 'at $moment');
      await d.service.setEnabled(true, locations: ['place']);
      expect(d.service.fileCount, greaterThan(0), reason: 'at $moment');
      await d.service.close();
    }
  });

  test('a lock at any moment of a change leaves no gap, and nothing deleted comes back', () async {
    const label = AddressLabel(coin: 'XMR', address: _address, label: 'Rent');
    for (var moment = 0; moment < 60; moment++) {
      final here = _Location('place');
      final d = device('gap $moment', at: [here]);
      await d.open();
      d
        ..addContact('Alice')
        ..labels = [label];
      unawaited(d.service.sync());
      await Future<void>.delayed(Duration(microseconds: moment * 60));
      await d.service.close();

      d
        ..contacts = []
        ..labels = [];
      await d.open();
      await d.service.sync();
      expect([...d.names, ...d.labels], isEmpty, reason: 'at $moment');
      await d.service.close();

      final other = device('gap $moment, other', at: [here]);
      await other.service.open(_seed, wallets: [other.wallet], restored: true);
      final report = other.service.lastRestoreReport!;
      expect(report.gaps, isEmpty, reason: 'at $moment');
      expect(report.missingTails, isEmpty, reason: 'at $moment');
      expect([...other.names, ...other.labels], isEmpty, reason: 'at $moment');
      await other.service.close();
    }
  });

  test('a disk that is full for a moment undoes no change', () async {
    const rent = AddressLabel(coin: 'XMR', address: _address, label: 'Rent');
    var step = 0;
    for (var full = true; full;) {
      step++;
      final here = _Location('place');
      final d = device('full $step', at: [here])
        ..addContact('Alice')
        ..addContact('Bob')
        ..labels = [rent];
      await d.open();
      d
        ..contacts = d.contacts.take(1).toList()
        ..addContact('Carol')
        ..labels = []
        ..diskSteps = step;
      await d.service.sync();
      full = d.diskSteps! <= 0;
      d.diskSteps = null;
      await d.service.sync();
      expect([...d.names, ...d.labels], ['Alice', 'Carol'], reason: 'at $step');

      final other = device('full $step, other', at: [here]);
      await other.open();
      expect([...other.names, ...other.labels], ['Alice', 'Carol'], reason: 'at $step');
      await d.service.close();
      await other.service.close();
    }
    expect(step, greaterThan(4));
  });

  test('a lock during an import is not reported as an import', () async {
    final from = device('from', at: [])..addContact('Alice');
    await from.open();
    final file = await from.service.exportBundle();

    final to = device('to', at: []);
    await to.open();
    to.onRead = to.service.close;
    await expectLater(to.service.importBundle(file), throwsStateError);
    to.onRead = null;
    expect(to.names, isEmpty);

    await to.open();
    await to.service.importBundle(file);
    expect(to.names, {'Alice'});
  });

  test('a lock during a delete does not make it fail', () async {
    for (var turns = 0; turns < 20; turns++) {
      final d = device('delete $turns')..addContact('Alice');
      await SharedPreferencesService.set<bool>(MetadataBackupService.enabledPrefKey, true);
      await SharedPreferencesService.set<bool>(MetadataBackupService.enabledKey('place'), true);
      await d.open();
      expect(d.hasFiles, isTrue);
      final deleted = d.service.deleteLocal();
      for (var i = 0; i < turns; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      await d.service.close();
      await deleted;
      expect(d.hasFiles, isFalse, reason: 'at $turns');
    }
  });

  test('another location gets its turn, and it is asked again later', () async {
    final other = MemoryLocation('other');
    final d = device('a', at: [place, other], patience: const Duration(milliseconds: 50))
      ..addContact('Alice');
    place.stall = Completer<void>();
    await soon(d.open());
    expect(place.waiting, 1, reason: 'asked once in a sync, not once a file');
    expect(d.service.statusOf('place').lastError, isNotNull);
    expect(d.service.statusOf('other').lastError, isNull);
    // The address book waits until every location was read, so give it one.
    expect(other.folders.values.expand((f) => f.keys), isEmpty);

    answerAgain();
    await d.service.sync();
    expect(d.service.statusOf('place').lastError, isNull);
    for (final l in [place, other]) {
      expect(l.folders.values.expand((f) => f.keys), isNotEmpty, reason: l.id);
    }
  });

  test('locks and unlocks at any moment lose nothing and break no sequence', () async {
    final random = Random(7);
    place.slow = () => Duration(microseconds: random.nextInt(3000));
    final d = device('a');
    final added = <String>{};
    for (var round = 0; round < 60; round++) {
      final opening = d.open();
      if (random.nextBool()) await opening;
      final name = 'contact $round';
      d.addContact(name);
      added.add(name);
      d.service.contactsChanged();
      await Future<void>.delayed(Duration(microseconds: random.nextInt(12000)));
      await d.service.close();
    }
    place.slow = null;
    await d.open();
    await d.service.sync();
    expect(d.service.failedFiles, isEmpty);

    final other = device('b');
    await other.service.open(_seed, wallets: [other.wallet], restored: true);
    expect(other.names, added);
    expect(other.service.lastRestoreReport!.failed, isEmpty);
    expect(other.service.lastRestoreReport!.missingTails, isEmpty);
    expect(other.service.lastRestoreReport!.gaps, isEmpty);
  });
}
