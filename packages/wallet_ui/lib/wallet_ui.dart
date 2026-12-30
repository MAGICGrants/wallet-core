/// Shared Flutter widgets built on the wallet engine.
///
/// Kept separate so `wallet_infra` and `wallet_domain` stay Material-free, and
/// so an app that doesn't want these widgets doesn't compile them.
///
/// Widgets carry no localization. The app passes its own translated strings in
/// (e.g. [TxDetailsLabels]) instead of the package depending on app l10n.
/// Strings both apps word the same way live in [WalletUiLocalizations], which
/// the apps read for their own screens.
library;

export 'design.dart';
export 'src/l10n/wallet_ui_localizations.dart';

// The services both apps run beside their screens, for the root State.
export 'src/app/wallet_app_services.dart';
export 'src/export_logs_dialog.dart';

// The mobile home both apps share: layout, cards and the data behind them.
export 'src/home/balance_chart_card.dart';
export 'src/home/balance_hero.dart';
export 'src/home/desktop_home_layout.dart';
export 'src/home/home_activity.dart';
export 'src/home/home_card.dart';
export 'src/home/home_sections.dart';
export 'src/home/incoming_card.dart';
export 'src/home/security_checklist.dart';
export 'src/home/security_checklist_card.dart';
export 'src/home/security_checklist_sheet.dart';
export 'src/home/wallet_files_notice.dart';
export 'src/home/wallet_home_view.dart';

// Legal pages both apps show, in each app's own chrome (SubPageChrome).
export 'src/legal/open_source_licenses.dart';
export 'src/legal/privacy_policy_screen.dart';
export 'src/legal/terms_of_service_screen.dart';

// Onboarding views — presentational (injected labels + callbacks).
export 'src/onboarding/app_lock_cover.dart';
export 'src/onboarding/create_password_view.dart';
export 'src/onboarding/create_wallet_view.dart';
export 'src/onboarding/desktop_generate_seed_view.dart';
export 'src/onboarding/fiat_setup_view.dart';
export 'src/onboarding/generate_seed_view.dart';
export 'src/onboarding/onboarding_scaffold.dart';
export 'src/onboarding/restore_wallet_view.dart';
export 'src/onboarding/scan_from_card.dart';
export 'src/onboarding/scan_qr_view.dart';
export 'src/onboarding/setup_step_view.dart';
export 'src/onboarding/seed_word_slot.dart';
export 'src/onboarding/startup_error_view.dart';
export 'src/onboarding/tor_choice_view.dart';
export 'src/onboarding/unlock_view.dart';
export 'src/onboarding/welcome_view.dart';
export 'src/routing/payment_links.dart';
export 'src/routing/route_policy.dart';

// Wallet-coupled widgets (depend on wallet_domain / wallet_fiat).
export 'src/wallet/address_detail_view.dart';
export 'src/wallet/amount_entry_controller.dart';
export 'src/wallet/coin_badge.dart';
export 'src/wallet/coin_mark.dart';
export 'src/wallet/confirm_send_view.dart';
export 'src/wallet/connection_address.dart';
export 'src/wallet/connection_form.dart';
export 'src/wallet/contact_picker_sheet.dart';
export 'src/wallet/filter_panel_body.dart';
export 'src/wallet/connection_pills.dart';
export 'src/wallet/format.dart';
export 'src/wallet/key_reveal_view.dart';
export 'src/wallet/labeled_addresses.dart';
export 'src/wallet/lws_keys_view.dart';
export 'src/wallet/open_alias_settings_sheet.dart';
export 'src/wallet/receive_view.dart';
export 'src/wallet/seed_verify_view.dart';
export 'src/wallet/send_failure.dart';
export 'src/wallet/send_view.dart';
export 'src/wallet/sync_frequency_sheet.dart';
export 'src/wallet/time_ago.dart';
export 'src/wallet/tor_status_pill.dart';
export 'src/wallet/tx_activity_row.dart';
export 'src/wallet/tx_details_sheet.dart';
export 'src/wallet/tx_csv.dart';
export 'src/wallet/tx_timeline.dart';
