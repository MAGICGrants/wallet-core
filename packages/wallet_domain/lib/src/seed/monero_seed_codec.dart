import 'dart:typed_data';

/// A decoded polyseed: its phrase with every word in full and accents composed,
/// however it was typed, and the creation date it carries.
typedef PolyseedInfo = ({String phrase, DateTime birthday});

/// Monero's own seed formats, behind an interface.
///
/// The code is native (`OxideSeedCodec` in `wallet_monero_oxide`, the library
/// the wallets themselves are restored with, so the two cannot disagree on what
/// a phrase means), and this package has no native library. So the app installs
/// it, as it does `WalletFileCrypto.kdf`; unit tests install
/// `RecordedSeedCodec` from `package:wallet_domain/testing.dart`.
abstract class MoneroSeedCodec {
  const MoneroSeedCodec();

  /// The app sets it once in every isolate that has an entry point of its own
  /// (`installWalletCore`). Static state does not cross into `Isolate.run`: code
  /// that needs it there reads it first and passes it in.
  static MoneroSeedCodec get current =>
      _current ??
      (throw StateError('MoneroSeedCodec.current is not set: this isolate never installed one'));
  static set current(MoneroSeedCodec? value) => _current = value;
  static MoneroSeedCodec? _current;

  /// The phrase of a new English polyseed, created now.
  String newPolyseed();

  /// Null when [phrase] is not a polyseed, checksum included. No key derivation:
  /// cheap enough to run on every keystroke of a restore field. An encrypted
  /// polyseed decodes too; only its secret is encrypted.
  PolyseedInfo? decodePolyseed(String phrase);

  /// Whether [phrase] is a 25-word seed, checksum included, in any of its
  /// languages.
  bool isLegacyPhrase(String phrase);

  /// `polyseed_keygen(seed, POLYSEED_MONERO, 64)`: the spend key's 32 bytes,
  /// then 32 no wallet uses for keys. Blocks for 10,000 PBKDF2 rounds. The
  /// caller wipes it. Throws a [FormatException] when [phrase] is not a
  /// polyseed.
  Uint8List polyseedKey(String phrase);

  /// The English 25-word seed for a private spend key.
  String legacyPhrase(Uint8List spendKey);
}
