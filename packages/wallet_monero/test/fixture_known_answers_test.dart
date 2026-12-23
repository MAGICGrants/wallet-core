import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bip32/bip32.dart' as bip32;
import 'package:bip39/bip39.dart' as bip39;
import 'package:blockchain_utils/blockchain_utils.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_domain/testing.dart';
import 'package:wallet_domain/wallet_domain.dart';
import 'package:wallet_monero/wallet_monero.dart';

/// Cross-checks the addresses `test_fixtures/wallets/MANIFEST.json` records
/// against a **second, independent implementation**.
///
/// Why this file exists: the manifest is a fixed record of the stagenet
/// addresses wallet2 derived from published seeds, and the oxide backend's
/// known-answer tests (`wallet_monero_oxide/rust/src/seed.rs`) check against
/// it. That proves agreement with wallet2, not that wallet2 was right: a
/// wrong-but-consistent derivation would be recorded as the known answer and
/// every check against it would defend it. `blockchain_utils` derives Monero
/// addresses in pure Dart, from the same private spend key, with no shared
/// code; so agreement between the two is evidence rather than tautology.
///
/// It needs no backend and no wallet files, only the committed manifest, so it
/// runs on **every push**.
///
/// The constants below are the inputs the record was made from, and a test
/// asserting the manifest matches inputs nobody checked would be theatre.

/// The published BIP39 phrase the 25-word fixtures were made from.
const _bip39Mnemonic =
    'abandon abandon abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon abandon abandon abandon address';

/// The BIP44 path `getLegacySeedFromBip39` derives the spend key at. SLIP-44
/// coin type 128 is Monero's and long predates any wallet's BIP39 support; this
/// is the standard, not our choice, and users' funds sit behind it.
const _spendKeyPath = "m/44'/128'/0'/0/0";

/// The ed25519 group order the spend key is reduced modulo.
const _curveOrder = '1000000000000000000000000000000014DEF9DEA2F79CD65812631A5CF5D3ED';

/// Fixtures made from the 25-word seed, so all six must record one identical
/// address.
const _legacyFixtures = [
  'skylight_lws_legacy25',
  'skylight_node',
  'skylight_both_modes',
  'skylight_node_only',
  'spice_v2_xmr',
  'spice_v1_legacy',
];

/// Reproduces `getLegacySeedFromBip39`'s spend key, independently of it.
///
/// Deliberately not a call to that function: this is the check, so computing it
/// with the code under test would compare a value to itself.
Uint8List _spendKeyFromBip39(String mnemonic) {
  final seed = bip39.mnemonicToSeed(mnemonic);
  final keyPair = bip32.BIP32.fromSeed(seed).derivePath(_spendKeyPath);

  var value = BigInt.zero;
  final priv = keyPair.privateKey!;
  for (var i = priv.length - 1; i >= 0; i--) {
    value = value * BigInt.from(256) + BigInt.from(priv[i]);
  }
  value %= BigInt.parse(_curveOrder, radix: 16);

  final out = Uint8List(32);
  for (var i = 0; i < 32; i++) {
    out[i] = (value & BigInt.from(0xff)).toInt();
    value = value >> 8;
  }
  return out;
}

void main() {
  setUpAll(() => MoneroSeedCodec.current = const RecordedSeedCodec());
  tearDownAll(() => MoneroSeedCodec.current = null);

  final manifestFile = File('../../test_fixtures/wallets/MANIFEST.json');

  // A fixed, committed record: without it there is nothing to check, which is
  // a failure, not a skip.
  test('the manifest is committed', () => expect(manifestFile.existsSync(), isTrue));
  if (!manifestFile.existsSync()) return;

  final manifest = jsonDecode(manifestFile.readAsStringSync()) as Map<String, dynamic>;
  final fixtures = manifest['fixtures'] as Map<String, dynamic>;

  String? recordedAddress(String fixture) =>
      (fixtures[fixture] as Map<String, dynamic>?)?['address'] as String?;

  test('the derivation path is the standard, and pinned', () {
    // Changing this silently produces a *valid but empty* wallet: no error, no
    // funds, and the user's real balance reachable only by whoever works out
    // what changed. bip39_legacy.dart says the same thing at more length.
    expect(_spendKeyPath, "m/44'/128'/0'/0/0");
  });

  test('the 25-word seed is what the pinned mnemonic derives', () {
    // The 25-word fixtures were made from the BIP39 phrase through this
    // conversion, and the oxide backend's known-answer test starts from the
    // 25-word phrase it gives. This pins that the derivation is stable.
    final seed = getLegacySeedFromBip39(_bip39Mnemonic);
    expect(seed.split(' ').length, 25);
    expect(
      seed,
      'galaxy rounded ability vinegar betting light natural token toffee '
      'gemstone maul dreams sphere offend tomorrow rash awkward seismic doing '
      'unquoted gags aztec maze medicate token',
    );
  });

  test('blockchain_utils agrees with wallet2 on the recorded address', () {
    final recorded = recordedAddress('skylight_lws_legacy25');
    expect(recorded, isNotNull, reason: 'skylight_lws_legacy25 records no address');

    final independent = Monero.fromPrivateSpendKey(
      _spendKeyFromBip39(_bip39Mnemonic),
      coinType: MoneroCoins.moneroStagenet,
    ).primaryAddress;

    // Two implementations, no shared code: wallet2's C++, which made the
    // record, and this pure-Dart one. If they ever disagree, the record or
    // blockchain_utils changed, and it matters which.
    expect(independent, recorded);
  });

  test('every fixture built from the 25-word seed records the same address', () {
    final recorded = {
      for (final name in _legacyFixtures)
        if (recordedAddress(name) != null) name: recordedAddress(name),
    };
    expect(recorded.keys, unorderedEquals(_legacyFixtures), reason: 'each records an address');

    // They share a seed, so they must share an address whatever the file is
    // called or which mode wrote it. A mismatch would mean the wallet *file*
    // influenced the derivation, which it must not.
    expect(recorded.values.toSet(), hasLength(1), reason: 'differing: $recorded');
  });

  test('the polyseed fixture is a different wallet, not a copy', () {
    final poly = recordedAddress('skylight_lws_polyseed');
    final legacy = recordedAddress('skylight_lws_legacy25');
    expect(poly, isNotNull);
    expect(legacy, isNotNull);

    // Guards the record rather than the crypto: a polyseed fixture made from
    // the wrong seed would still be a valid wallet.
    expect(poly, isNot(legacy));
  });

  test('no recorded address is on mainnet', () {
    final addresses = [
      for (final spec in fixtures.values)
        if ((spec as Map<String, dynamic>)['address'] != null) spec['address'] as String,
    ];
    expect(addresses, isNotEmpty);

    for (final address in addresses) {
      // Stagenet standard addresses start with '5'; mainnet with '4'. Every seed
      // the record was made from is published, so a mainnet address here would
      // be an invitation to lose money.
      expect(address, startsWith('5'), reason: address);
      expect(address, hasLength(95));
    }
    expect(manifest['networkType'], 2);
  });
}
