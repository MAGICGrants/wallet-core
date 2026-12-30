/// wallet_monero's [MoneroBackend] in Rust, on monero-oxide.
///
/// ```dart
/// MoneroWallet(backend: const OxideMoneroBackend());
/// ```
///
/// The same library gives wallet_infra's encrypted files their key derivation
/// and wallet_domain Monero's seed formats:
///
/// ```dart
/// WalletFileCrypto.kdf = const OxidePbkdf2();
/// MoneroSeedCodec.current = const OxideSeedCodec();
/// ```
library;

export 'src/oxide_ffi.dart' show OxideException;
export 'src/oxide_monero_backend.dart';
export 'src/oxide_pbkdf2.dart';
export 'src/oxide_seed_codec.dart';
