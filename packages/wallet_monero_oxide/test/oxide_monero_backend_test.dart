import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_domain/wallet_domain.dart' show WalletFileException, WalletFileProblem;
import 'package:wallet_monero/wallet_monero.dart';
import 'package:wallet_monero_oxide/src/oxide_ffi.dart' show OxideException, OxideFfi;
import 'package:wallet_monero_oxide/wallet_monero_oxide.dart' show OxideMoneroBackend;

/// What the backend asks of the native library about a wallet's files, call by
/// call, and what it makes of the answers. No library here: these are the words
/// the two sides agree on, and the native side's own tests hold it to them.
void main() {
  const backend = OxideMoneroBackend();
  const manager = NativeHandle(3);
  const wallet = NativeHandle(8);

  late List<(String, Map<String, Object?>)> calls;
  late Object? answer;

  setUp(() {
    calls = [];
    answer = null;
    OxideMoneroBackend.native = (method, params) async {
      calls.add((method, params));
      final a = answer;
      if (a is OxideException) throw a;
      return a;
    };
  });
  tearDown(() => OxideMoneroBackend.native = OxideFfi.call);

  void expectCall(String method, Map<String, Object?> params) {
    expect(calls.single.$1, method);
    expect(calls.single.$2, params);
  }

  test('probe, delete and set aside take the path alone', () async {
    for (final presence in MoneroWalletPresence.values) {
      answer = presence.name;
      expect(await backend.probeWallet('/d/w'), presence);
    }
    expect(calls.map((c) => c.$1).toSet(), {'manager.wallet_probe'});
    expect(calls.first.$2, {'path': '/d/w'});

    calls.clear();
    answer = null;
    await backend.deleteWallet('/d/w');
    expectCall('manager.delete_wallet', {'path': '/d/w'});
    calls.clear();
    await backend.setAsideWallet('/d/w');
    expectCall('manager.set_aside', {'path': '/d/w'});
  });

  test('a probe answer it does not know is not "none"', () async {
    answer = 'something newer';
    await expectLater(backend.probeWallet('/d/w'), throwsA(isA<WalletFileException>()));
  });

  test('a failure with no wallet to ask says what kind it is', () async {
    for (final problem in WalletFileProblem.values) {
      answer = OxideException('why', kind: problem.word);
      await expectLater(
        backend.probeWallet('/d/w'),
        throwsA(
          isA<WalletFileException>()
              .having((e) => e.problem, 'problem', problem)
              .having((e) => e.message, 'message', 'why'),
        ),
      );
    }
    for (final kind in ['', 'a word of a later version']) {
      answer = OxideException('why', kind: kind);
      await expectLater(
        backend.deleteWallet('/d/w'),
        throwsA(
          isA<WalletFileException>().having((e) => e.problem, 'problem', WalletFileProblem.other),
        ),
      );
    }
  });

  test('migrate hands over everything the app knows', () async {
    answer = <String, Object?>{
      'done': true,
      'old_total': '500',
      'new_total': null,
      'matched': null,
      'scan_used': false,
      'not_sent': '7',
      'other_accounts': '0',
      'unused_files': ['w_node.keys'],
    };
    final report = await backend.migrateWallet(
      manager,
      path: '/d/w',
      password: 'pw',
      networkType: 1,
      seed: const MoneroMigrationSeed.bip39('25 words', bip39Root: 'ab', restoreHeight: 0),
      known: MoneroKnownState(
        appVersion: '3.0.0',
        restoreHeight: 5,
        highestSubaddress: 9,
        oldTotal: BigInt.from(500),
        oldTxs: const [(hash: 'aa', height: 10), (hash: 'bb', height: null)],
        sends: [
          MoneroKnownSend(
            hash: 'aa',
            txKey: 'cc',
            destinations: [(address: '4x', amount: BigInt.from(12))],
            fee: BigInt.from(3),
            timestamp: 1700000000,
          ),
        ],
      ),
    );
    expectCall('wallet.migrate', {
      'manager': 3,
      'path': '/d/w',
      'password': 'pw',
      'network': 1,
      'seed': {'kind': 'bip39', 'phrase': '25 words', 'bip39_root': 'ab', 'restore_height': 0},
      'known': {
        'restore_height': 5,
        'highest_subaddress': 9,
        'old_total': '500',
        'old_txs': [
          ['aa', 10],
          ['bb', null],
        ],
        'sends': [
          {
            'hash': 'aa',
            'tx_key': 'cc',
            'destinations': [
              ['4x', '12'],
            ],
            'fee': '3',
            'timestamp': 1700000000,
          },
        ],
        'app_version': '3.0.0',
      },
    });
    expect((report.oldTotal, report.newTotal, report.matched), (BigInt.from(500), null, null));
    expect((report.scanUsed, report.notSent), (false, BigInt.from(7)));
    expect(report.unusedFiles, ['w_node.keys']);
  });

  test('migrate with nothing known, and one that is not done', () async {
    answer = OxideException('no file opened', kind: 'legacy_unreadable');
    Future<void> migrate() => backend.migrateWallet(
      manager,
      path: '/d/w',
      password: 'pw',
      seed: null,
      known: const MoneroKnownState(appVersion: ''),
    );
    await expectLater(
      migrate(),
      throwsA(
        isA<WalletFileException>().having(
          (e) => e.problem,
          'problem',
          WalletFileProblem.legacyUnreadable,
        ),
      ),
    );
    expect(calls.single.$2['seed'], isNull);
    expect(calls.single.$2['known'], {
      'restore_height': null,
      'highest_subaddress': null,
      'old_total': null,
      'old_txs': <Object?>[],
      'sends': <Object?>[],
      'app_version': '',
    });

    answer = <String, Object?>{'done': false};
    await expectLater(migrate(), throwsA(isA<WalletFileException>()));
  });

  test('restore says whether it may replace, and a BIP39 one gives the root', () async {
    answer = 8;
    await backend.recoveryWallet(
      manager,
      mnemonic: 'm',
      seedOffset: '',
      restoreHeight: 1,
      password: 'pw',
      path: '/d/w',
      replace: true,
      bip39Root: 'ab',
    );
    expectCall('wallet.restore_legacy', {
      'manager': 3,
      'mnemonic': 'm',
      'offset': '',
      'restore_height': 1,
      'password': 'pw',
      'path': '/d/w',
      'network': 0,
      'replace': true,
      'bip39_root': 'ab',
    });
    calls.clear();
    await backend.createWalletFromPolyseed(
      manager,
      mnemonic: 'm',
      seedOffset: '',
      restoreHeight: 1,
      path: '/d/w',
      password: 'pw',
      newWallet: false,
      kdfRounds: 1,
    );
    expectCall('wallet.restore_polyseed', {
      'manager': 3,
      'mnemonic': 'm',
      'offset': '',
      'restore_height': 1,
      'path': '/d/w',
      'password': 'pw',
      'new_wallet': false,
      'network': 0,
      'replace': false,
    });
  });

  test('what an open ended in', () async {
    answer = '';
    expect(await backend.walletErrorKind(wallet), isNull);
    answer = 'newer';
    expect(await backend.walletErrorKind(wallet), WalletFileProblem.newer);
    answer = 'a word of a later version';
    expect(await backend.walletErrorKind(wallet), WalletFileProblem.other);
    expect(calls.map((c) => c.$1).toSet(), {'wallet.error_kind'});
    expect(calls.first.$2, {'wallet': 8});

    calls.clear();
    answer = ['records_lost', 'a word of a later version', 'scan_lost'];
    expect(await backend.openNotes(wallet), {MoneroOpenNote.recordsLost, MoneroOpenNote.scanLost});
    expectCall('wallet.open_notes', {'wallet': 8});
  });

  test('the migration, accepting it, and tidying up after it', () async {
    expect(await backend.migrationState(wallet), isNull);
    expectCall('wallet.migration', {'wallet': 8});
    for (final matched in [true, false, null]) {
      answer = <String, Object?>{
        'old_total': '5',
        'matched': matched,
        'accepted': false,
        'time': 17,
        'unused_files': <Object?>[],
        'not_sent': '1',
        'other_accounts': '2',
      };
      final state = (await backend.migrationState(wallet))!;
      expect((state.oldTotal, state.matched, state.accepted), (BigInt.from(5), matched, false));
      expect((state.notSent, state.otherAccounts), (BigInt.one, BigInt.two));
    }

    calls.clear();
    answer = null;
    await backend.acceptMigration(wallet);
    expectCall('wallet.accept_migration', {'wallet': 8});
    calls.clear();
    answer = true;
    expect(await backend.tidyLegacyFiles(wallet, appVersion: '3.1.0'), isTrue);
    await backend.tidyLegacyFiles(wallet, appVersion: '3.1.0', now: true);
    expect(calls.map((c) => c.$1).toSet(), {'wallet.tidy_legacy'});
    expect(calls.map((c) => c.$2), [
      {'wallet': 8, 'app_version': '3.1.0', 'now': false},
      {'wallet': 8, 'app_version': '3.1.0', 'now': true},
    ]);
  });

  test('an address to be paid to, and one that a payment came to', () async {
    answer = '8a';
    expect(await backend.address(wallet, addressIndex: 5), '8a');
    expectCall('wallet.address', {'wallet': 8, 'account': 0, 'index': 5});
    calls.clear();
    expect(await backend.paidAddress(wallet, accountIndex: 1, addressIndex: 6), '8a');
    expectCall('wallet.paid_address', {'wallet': 8, 'account': 1, 'index': 6});
  });

  test('a build that a refused send stopped, by its word, until the user is told', () async {
    const tx = NativeHandle(12);
    for (final (word, stopped) in [('refused_went_out', true), ('other', false), ('', false)]) {
      answer = word;
      calls.clear();
      expect(await backend.stoppedByRefusedSend(tx), stopped);
      expectCall('tx.error_kind', {'tx': 12});
    }
    answer = null;
    calls.clear();
    await backend.toldOfRefusedSends(wallet);
    expectCall('wallet.told_of_refused', {'wallet': 8});
  });

  test('background sync: the key comes from the native side', () async {
    answer = 'the-key';
    expect(
      await backend.setupBackgroundSync(
        wallet,
        type: MoneroBackgroundSyncType.customPassword,
        walletPassword: 'pw',
      ),
      'the-key',
    );
    expectCall('wallet.setup_background_sync', {'wallet': 8, 'type': 2, 'wallet_password': 'pw'});
    calls.clear();
    expect(await backend.backgroundKey(wallet), 'the-key');
    expectCall('wallet.background_key', {'wallet': 8});
    calls.clear();
    answer = 9;
    final copy = await backend.openBackgroundWallet(path: '/d/w', key: 'the-key', networkType: 2);
    expect(copy, const NativeHandle(9));
    expectCall('wallet.open_background', {'path': '/d/w', 'key': 'the-key', 'network': 2});
  });

  test('stats carry the coins that cannot be sent', () async {
    answer = <String, Object?>{
      'synchronized': true,
      'height': 10,
      'balance': '5',
      'unlocked': '4',
      'not_sent': '3',
    };
    expect((await backend.walletStats(wallet)).notSent, BigInt.from(3));
  });
}
