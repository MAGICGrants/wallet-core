import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_domain/testing.dart';
import 'package:wallet_domain/wallet_domain.dart';

String hex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

Uint8List unhex(String s) => Uint8List.fromList([
  for (var i = 0; i < s.length; i += 2) int.parse(s.substring(i, i + 2), radix: 16),
]);

/// Vectors computed independently of this code: `r_p` from the reference C
/// polyseed library, the rest from a standalone Python implementation of
/// SLIP-21 and Carrot's hash (stdlib `hashlib`), which also reproduces the
/// SLIP-21 spec's own vector.
void main() {
  setUpAll(() => MoneroSeedCodec.current = const RecordedSeedCodec());
  tearDownAll(() => MoneroSeedCodec.current = null);

  const raven =
      'raven tail swear infant grief assist regular lamp duck valid someone little harsh '
      'puppy airport language';
  const abandon =
      'abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon '
      'abandon about';

  String polyseed(SeedPurpose purpose) =>
      hex(SeedSecret.deriveSync(SeedFormat.polyseed, raven, '', purpose));
  String bip39(SeedPurpose purpose, {String passphrase = '', String? app}) =>
      hex(SeedSecret.deriveSync(SeedFormat.bip39, abandon, passphrase, purpose, app: app));

  test('polyseed: r_p is the second PBKDF2 block of polyseed_keygen', () {
    expect(
      hex(SeedSecret.polyseedBase(raven)),
      '4fc0b85f6898ac7a75bcf7662edbc14160b9dca3ccb0b110a327b53ede5a4926',
    );
  });

  test('polyseed: M and the FHSE seed', () {
    expect(
      polyseed(SeedPurpose.metadata),
      '9abb0ca6e643fffe0e397e411f7dd005a403994ce9b0e02d50560cf8e603e50e',
    );
    expect(
      polyseed(SeedPurpose.fhse),
      '0cd96b9ca2aae3af3eaea5d679c272c40a216886c041fd1364f1d1ade565f4d8',
    );
  });

  test('polyseed: the root of the wallet files, which the Monero library derives', () {
    // wallet_monero_oxide's seed.rs has the same value.
    expect(
      polyseed(SeedPurpose.walletFiles),
      '86472c376490d9084153299ce6610ec9a061f877d26866f400758f4bcffd22e7',
    );
  });

  test('SLIP-21 matches the spec vectors for one level and two', () {
    final s = unhex(
      'c76c4ac4f4e4a00d6b274d5c39c700bb4a7ddc04fbc6f78e85ca75007b5b495f'
      '74a9043eeb77bdd53aa6fc3a0e31462270316fa04b8c19114c8798706cd02ac8',
    );
    expect(
      hex(SeedSecret.slip21Key(s, ['SLIP-0021'.codeUnits])),
      '1d065e3ac1bbe5c7fad32cf2305f7d709dc070d672044a19e610c77cdf33de0d',
    );
    expect(
      hex(SeedSecret.slip21Key(s, ['SLIP-0021'.codeUnits, 'Master encryption key'.codeUnits])),
      'ea163130e35bbafdf5ddee97a17b39cef2be4b4f390180d65b54cf05c6a82fde',
    );
  });

  test('BIP39: r is SLIP-21 m/"Monero" of the BIP39 seed', () {
    expect(
      hex(SeedSecret.bip39Base(abandon, '')),
      'c72a7cd56dd4c99c474d0fc04c862643d083bc58b3466000cb2407ff10d48405',
    );
  });

  test('BIP39: M for account 0, the same in both apps', () {
    for (final app in [null, 'Skylight Wallet', 'Spice Wallet']) {
      expect(
        bip39(SeedPurpose.metadata, app: app),
        '99ac2ade2bbcd583c98f2c37b51cae3ed402258ffd9f0971cd864aa11bab2861',
      );
    }
  });

  test("BIP39: the FHSE seed and the root of the wallet files are the app's own", () {
    // Another value here would leave wallets whose phrase no longer gives their
    // password back, and files the phrase no longer opens.
    const values = {
      ('Skylight Wallet', SeedPurpose.fhse):
          'ed79d2aca57cf35e6e1ea2d5f4e1d788e4fb9e4edebcf69ab1f42b2457183325',
      ('Skylight Wallet', SeedPurpose.walletFiles):
          'cc609675a57805d79aca585b461d56f60c3261b1c52d095f6ef20423bc24af3e',
      ('Spice Wallet', SeedPurpose.fhse):
          'cea4e06fee231b2421e55fe30dee221142ed35ad1334967a4547ad97c903aaa6',
      ('Spice Wallet', SeedPurpose.walletFiles):
          '0554bb6687971e7a8de64c688a8f4d7429e595d20adabd5e6b01c5fef877f2f7',
    };
    for (final MapEntry(key: (app, purpose), :value) in values.entries) {
      expect(bip39(purpose, app: app), value);
    }
  });

  test('BIP39: the FHSE seed Skylight 2.3.0 and Spice 1.3.0 derived', () async {
    const released = '524b1b466ea9bb86e19cdc221886da67e3463687660f45151809883815354625';
    expect(bip39(SeedPurpose.fhse), released);
    expect(
      hex(await SeedSecret.deriveAsReleased(const Bip39Seed(abandon), SeedPurpose.fhse)),
      released,
    );
  });

  test('every purpose has strings of its own', () {
    final domains = SeedPurpose.values.map((p) => p.domain);
    final inApp = SeedPurpose.values.map((p) => p.inApp).nonNulls;
    expect(domains.toSet(), hasLength(domains.length));
    expect(inApp.toSet(), hasLength(inApp.length));
  });

  test('the BIP39 passphrase changes every purpose, and the account the metadata root', () {
    for (final purpose in SeedPurpose.values) {
      for (final app in [null, 'Skylight Wallet']) {
        expect(bip39(purpose, app: app, passphrase: 'x'), isNot(bip39(purpose, app: app)));
      }
    }
    final other = SeedSecret.deriveSync(
      SeedFormat.bip39,
      abandon,
      '',
      SeedPurpose.metadata,
      account: 1,
    );
    expect(hex(other), isNot(bip39(SeedPurpose.metadata)));
  });

  test("derive takes the installed app's label", () async {
    addTearDown(WalletAppConfig.resetForTesting);
    for (final config in [WalletAppConfig.skylight, WalletAppConfig.spice]) {
      WalletAppConfig.install(config);
      for (final purpose in SeedPurpose.values) {
        expect(
          hex(await SeedSecret.derive(const Bip39Seed(abandon), purpose)),
          bip39(purpose, app: config.seedLabel),
        );
      }
    }
  });

  test('25-word seeds and polyseed offsets have no seed secrets', () async {
    final legacy = MoneroLegacySeed(List.filled(25, 'abbey').join(' '));
    expect(SeedSecret.isAvailableFor(legacy), isFalse);
    expect(
      () => SeedSecret.derive(legacy, SeedPurpose.metadata),
      throwsA(isA<SeedSecretUnavailable>()),
    );
    const offset = PolyseedSeed(raven, passphrase: 'offset');
    expect(SeedSecret.isAvailableFor(offset), isFalse);
  });

  test('derive runs off-isolate and agrees with deriveSync', () async {
    expect(
      hex(await SeedSecret.derive(const PolyseedSeed(raven), SeedPurpose.metadata)),
      '9abb0ca6e643fffe0e397e411f7dd005a403994ce9b0e02d50560cf8e603e50e',
    );
  });
}
