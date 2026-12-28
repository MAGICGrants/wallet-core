/// Coin-agnostic wallet domain shared by Skylight Wallet and Spice Wallet.
///
/// Layering: `wallet_infra` (transport/storage/logging) <- `wallet_domain`
/// (this package) <- `wallet_monero` and future per-coin packages <- the apps.

library;

export 'src/alias.dart';
export 'src/amounts.dart';
export 'src/app_config.dart';
export 'src/app_session.dart';
export 'src/background_sync_mode.dart';
export 'src/contacts/contact.dart';
export 'src/contacts/contact_model.dart';
export 'src/contacts/contacts_store.dart';
export 'src/crypto_wallet.dart';
export 'src/guard_upgrade_files.dart';
export 'src/labels/address_label.dart';
export 'src/labels/address_label_model.dart';
export 'src/labels/address_label_store.dart';
export 'src/metadata_backup.dart';
export 'src/payment_uri.dart';
export 'src/receive/used_receive_address.dart';
export 'src/seed/monero_seed_codec.dart';
export 'src/seed/seed_secret.dart';
export 'src/seed/restore_qr.dart';
export 'src/seed/seed.dart';
export 'src/seed/seed_policy.dart';
export 'src/stores/rekey_file.dart';
export 'src/stores/seed_check_store.dart';
export 'src/stores/seed_store.dart';
export 'src/stores/tx_notification_store.dart';
export 'src/stores/wallet_cache_store.dart';
export 'src/tx/broadcast_outcome.dart';
export 'src/tx/fee_share.dart';
export 'src/tx/tx_build_failure.dart';
export 'src/tx/tx_details.dart';
export 'src/tx/tx_notifications.dart';
export 'src/wallet_files.dart';
export 'src/wallet_isolate.dart';
export 'src/wallet_manager.dart';
export 'src/wallet_password_guard.dart';
export 'src/wallet_password_store.dart';
