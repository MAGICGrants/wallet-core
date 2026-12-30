import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:bip39/bip39.dart' as bip39;
import 'package:pointycastle/export.dart';

import '../app_config.dart';
import 'monero_seed_codec.dart';
import 'seed.dart';

/// Carrot's keyed hash: BLAKE2b with the "Monero" personalisation over a
/// transcript whose first byte is the length of the domain string
/// (`carrot_core/hash_functions.cpp`, `transcript_fixed.h`).
///
/// `H_n[key](domain ‖ data)`: [length] is n in bytes, [key] may be empty.
Uint8List carrotHash(int length, Uint8List key, String domain, [List<int> data = const []]) {
  final domainBytes = ascii.encode(domain);
  if (domainBytes.length > 255) throw ArgumentError('domain string too long');
  final personal = Uint8List(16)..setRange(0, 6, ascii.encode('Monero'));
  final digest = Blake2bDigest(
    digestSize: length,
    key: key.isEmpty ? null : key,
    personalization: personal,
  );
  final input = Uint8List(1 + domainBytes.length + data.length)
    ..[0] = domainBytes.length
    ..setRange(1, 1 + domainBytes.length, domainBytes)
    ..setRange(1 + domainBytes.length, 1 + domainBytes.length + data.length, data);
  final out = digest.process(input);
  input.fillRange(0, input.length, 0);
  return out;
}

/// `H_32`, the 32-byte [carrotHash].
Uint8List carrotHash32(Uint8List key, String domain, [List<int> data = const []]) =>
    carrotHash(32, key, domain, data);

/// Thrown when a seed cannot have seed secrets: a 25-word seed (it *is* the
/// spend key), or a polyseed with an offset passphrase, whose
/// `cn_slow_hash` mix-in is not implemented here.
class SeedSecretUnavailable implements Exception {
  const SeedSecretUnavailable(this.reason);

  final String reason;

  @override
  String toString() => 'SeedSecretUnavailable: $reason';
}

/// What a seed secret is for. Each purpose has its own strings, and all of them
/// are listed here, so no two can share one.
enum SeedPurpose {
  /// The metadata root `M`, behind the metadata backup. Both apps find the same
  /// backup from the same phrase, so it is under no app's label.
  metadata('Monero metadata secret'),

  /// The security-key (FHSE) seed `s_f`, behind the wallet password.
  fhse('Monero FHSE seed', inApp: 'FHSE seed'),

  /// The root of the Monero wallet's files, under which what no scan can find
  /// again (transaction keys, who was paid) is encrypted. The library that keeps
  /// the files derives a polyseed's itself, by the same formula. It sees only
  /// the 25 words made from a BIP39 phrase, so the app derives that root and
  /// hands it over. A wallet of 25 words has a random one.
  walletFiles('Monero wallet files secret', inApp: 'Monero wallet files');

  const SeedPurpose(this.domain, {this.inApp});

  final String domain;

  /// For a BIP39 phrase, the label under the app's own
  /// ([WalletAppConfig.seedLabel]). Null for what is not the app's alone.
  final String? inApp;
}

/// A secret for one [SeedPurpose], straight from the seed:
///
/// ```
/// polyseed  r_p = polyseed_keygen(seed, POLYSEED_MONERO, 64)[32:64]
///           key = H_32[r_p](purpose ‖ o)
/// BIP39     r   = SLIP-21 Key(m/"Monero")
///           key = H_32[r](purpose ‖ IntToBytes32(a))            the metadata root
///           key = SLIP-21 Key(m/"<the app's label>"/purpose)    the app's own
/// 25-word   none
/// ```
///
/// `m` is the SLIP-21 master of the BIP39 seed (passphrase included).
///
/// **A BIP39 phrase can hold other coins than Monero**, and the wallet password
/// and the wallet's files are the app's own business: they are under the app's
/// label, not Monero's. The same phrase in the other app gives others. Skylight
/// 2.3.0 and Spice 1.3.0 had the security-key seed under `"Monero"` too; wallets
/// made then keep it ([deriveAsReleased]).
///
/// Every purpose is a sibling, so none is derived from another: the
/// security-key seed does not hang off the metadata secret. What sets one
/// wallet apart from another on the same words therefore goes into every
/// purpose under `r_p` or `r`: `o`, the `cn_slow_hash` of a polyseed offset
/// passphrase (empty without one; offset passphrases are refused), and `a`, the
/// BIP39 account. The app's own secrets are for all it keeps of a phrase, so
/// they have no account.
///
/// Every step is a hash, so nothing on the path is exposed by a discrete-log
/// solver that knows the wallet's public keys. A 25-word seed is the private
/// spend key itself, whose public key is in the address, so nothing is derived
/// from it.
///
/// **The strings and labels are fixed.** The values here match the test vectors
/// in `test/seed_secret_test.dart`; changing any of them would move that
/// purpose's backups, security-key setups or wallet files to a new key.
class SeedSecret {
  SeedSecret._();

  static const slip21Label = 'Monero';

  /// Both apps hold one wallet per seed, at account 0.
  static const defaultAccount = 0;

  /// Whether [seed] can have seed secrets at all. False for 25-word seeds and
  /// polyseed offset passphrases.
  static bool isAvailableFor(SeedSource seed) => switch (seed) {
    PolyseedSeed(:final passphrase) => passphrase.isEmpty,
    Bip39Seed() => true,
    MoneroLegacySeed() => false,
  };

  /// The secret for [purpose] from [seed], computed off the calling isolate
  /// (PBKDF2: 10,000 rounds for polyseed, 2,048 for BIP39).
  ///
  /// Throws [SeedSecretUnavailable] where [isAvailableFor] is false. The
  /// caller wipes the result when done with it.
  static Future<Uint8List> derive(SeedSource seed, SeedPurpose purpose) {
    // Read out here: static state does not cross into the spawned isolate.
    final app = seed is Bip39Seed && purpose.inApp != null
        ? WalletAppConfig.instance.seedLabel
        : null;
    return _derive(seed, purpose, app: app);
  }

  /// [derive], as Skylight 2.3.0 and Spice 1.3.0 did it: a BIP39 phrase's under
  /// `"Monero"` for every purpose. Only to give a wallet made then its password
  /// back; nothing new is made with it.
  static Future<Uint8List> deriveAsReleased(SeedSource seed, SeedPurpose purpose) =>
      _derive(seed, purpose, app: null);

  static Future<Uint8List> _derive(SeedSource seed, SeedPurpose purpose, {required String? app}) {
    if (!isAvailableFor(seed)) {
      throw SeedSecretUnavailable(switch (seed) {
        MoneroLegacySeed() => '25-word seeds are the spend key; nothing is derived from them',
        _ => 'polyseed offset passphrases are not supported',
      });
    }
    final format = seed.format;
    final mnemonic = seed.mnemonic;
    final passphrase = seed.passphrase;
    // As above.
    final codec = format == SeedFormat.polyseed ? MoneroSeedCodec.current : null;
    return Isolate.run(
      () => deriveSync(format, mnemonic, passphrase, purpose, app: app, codec: codec),
    );
  }

  /// [derive], on the calling isolate. For tests and for code already off the
  /// UI isolate, which has to pass a [codec] where none is installed.
  ///
  /// [app] is the app's label ([WalletAppConfig.seedLabel]), for a BIP39 phrase
  /// and a purpose that is the app's own; without it, [deriveAsReleased].
  static Uint8List deriveSync(
    SeedFormat format,
    String mnemonic,
    String passphrase,
    SeedPurpose purpose, {
    String? app,
    int account = defaultAccount,
    MoneroSeedCodec? codec,
  }) {
    switch (format) {
      case SeedFormat.polyseed:
        if (passphrase.isNotEmpty) {
          throw const SeedSecretUnavailable('polyseed offset passphrases are not supported');
        }
        final rp = polyseedBase(mnemonic, codec: codec);
        try {
          // `o` is empty: no offset passphrase.
          return carrotHash32(rp, purpose.domain);
        } finally {
          rp.fillRange(0, rp.length, 0);
        }
      case SeedFormat.bip39:
        final inApp = purpose.inApp;
        if (app != null && inApp != null) {
          assert(account == defaultAccount, "the app's own secrets have no account");
          return _bip39Key(mnemonic, passphrase, [app, inApp]);
        }
        final r = bip39Base(mnemonic, passphrase);
        try {
          return carrotHash32(r, purpose.domain, _u32le(account));
        } finally {
          r.fillRange(0, r.length, 0);
        }
      case SeedFormat.moneroLegacy:
        throw const SeedSecretUnavailable(
          '25-word seeds are the spend key; nothing is derived from them',
        );
    }
  }

  /// `r_p`: bytes 32–63 of `polyseed_keygen(seed, POLYSEED_MONERO, 64)`, the
  /// second PBKDF2 block, which no wallet uses for keys. The first 32 bytes are
  /// the legacy spend key's.
  ///
  /// An encrypted polyseed is used as decoded, without its passphrase; that is
  /// the same (wrong) wallet the restore produces.
  static Uint8List polyseedBase(String mnemonic, {MoneroSeedCodec? codec}) {
    final full = (codec ?? MoneroSeedCodec.current).polyseedKey(mnemonic);
    final rp = Uint8List.fromList(full.sublist(32, 64));
    full.fillRange(0, full.length, 0);
    return rp;
  }

  /// `r`: SLIP-21 `Key(m/"Monero")` of the BIP39 seed, [passphrase] included.
  static Uint8List bip39Base(String mnemonic, String passphrase) =>
      _bip39Key(mnemonic, passphrase, const [slip21Label]);

  static Uint8List _bip39Key(String mnemonic, String passphrase, List<String> labels) {
    final s = bip39.mnemonicToSeed(mnemonic, passphrase: passphrase);
    try {
      return slip21Key(s, [for (final label in labels) utf8.encode(label)]);
    } finally {
      s.fillRange(0, s.length, 0);
    }
  }

  /// SLIP-21 `Key(m/label/…)`.
  static Uint8List slip21Key(Uint8List seed, List<List<int>> labels) {
    var node = _hmacSha512(ascii.encode('Symmetric key seed'), seed);
    for (final label in labels) {
      final parent = node;
      final key = parent.sublist(0, 32);
      node = _hmacSha512(key, [0, ...label]);
      key.fillRange(0, key.length, 0);
      parent.fillRange(0, parent.length, 0);
    }
    final key = Uint8List.fromList(node.sublist(32, 64));
    node.fillRange(0, node.length, 0);
    return key;
  }

  static Uint8List _hmacSha512(List<int> key, List<int> data) {
    final mac = HMac(SHA512Digest(), 128)..init(KeyParameter(Uint8List.fromList(key)));
    return mac.process(Uint8List.fromList(data));
  }

  static Uint8List _u32le(int v) =>
      Uint8List(4)..buffer.asByteData().setUint32(0, v, Endian.little);
}
