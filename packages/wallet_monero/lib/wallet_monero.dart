/// Monero implementation of `CryptoWallet`: light-wallet and full-node modes,
/// polyseed / BIP39 / 25-word legacy restore, subaddresses, fee estimation.
///
/// No native library here: `MoneroWallet` takes its [MoneroBackend] from the
/// app (wallet_monero_oxide's `OxideMoneroBackend`), and tests give it a
/// [FakeMoneroBackend].
library;

export 'src/consts.dart';
export 'src/fake_monero_backend.dart';
export 'src/height_by_date.dart';
export 'src/monero_backend.dart';
export 'src/monero_migration.dart';
export 'src/monero_wallet.dart';
export 'src/native_wallet_registry.dart';
export 'src/seed/bip39_legacy.dart';
