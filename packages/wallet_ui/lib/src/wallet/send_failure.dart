import 'package:flutter/material.dart';
import 'package:wallet_domain/wallet_domain.dart' show TxBuildFailure, TxBuildProblem;
import 'package:wallet_infra/wallet_infra.dart' show LogLevel, log;

import '../design/brand.dart';
import '../design/notice_sheet.dart';
import '../design/toast.dart';
import '../l10n/wallet_ui_localizations.dart';

extension SendFailureMessages on WalletUiLocalizations {
  /// What a Send form says when `createTx` failed with [error], after the app
  /// has handled the failures it marks on a field (low funds, gas).
  ///
  /// Only a failure the wallet classified gets its own words. Anything else
  /// stays "Unknown error.", and the wallet's log has the backend's reason.
  String txBuildFailureMessage(Object error) => switch (error) {
    TxBuildFailure(problem: TxBuildProblem.notConnected) => sendNoConnectionError,
    TxBuildFailure(problem: TxBuildProblem.coinsNotVerified) => sendCoinsNotVerifiedError,
    TxBuildFailure(problem: TxBuildProblem.refusedPaymentWentOut) => sendRefusedPaymentWentOutError,
    TxBuildFailure(problem: TxBuildProblem.refusedPaymentCoinGone) =>
      sendRefusedPaymentCoinGoneError,
    _ => unknownError,
  };
}

/// Whether a send failed with [error] to have the user read what became of an
/// earlier payment that their server had refused.
bool isAboutRefusedPayment(Object error) =>
    error is TxBuildFailure &&
    (error.problem == TxBuildProblem.refusedPaymentWentOut ||
        error.problem == TxBuildProblem.refusedPaymentCoinGone);

/// Tells the user why the payment they asked for failed with [error]: in a toast,
/// or, if it [isAboutRefusedPayment], in a sheet that is there until they close
/// it. They may be about to pay a second time, and can miss a toast.
///
/// The wallet builds payments again once the sheet is closed
/// ([TxBuildFailure.shown]). If it could not note that, the next one may stop in
/// the same way, and the form goes on working.
Future<void> showTxBuildFailure(
  BuildContext context,
  WalletUiLocalizations strings,
  Object error,
) async {
  final message = strings.txBuildFailureMessage(error);
  if (error is! TxBuildFailure || !isAboutRefusedPayment(error)) {
    showBrandToast(context, message);
    return;
  }
  await showNoticeSheet(
    context: context,
    icon: Icons.warning_rounded,
    iconBg: BrandColors.warningBg,
    iconColor: BrandColors.warning,
    title: strings.warning,
    body: message,
    closeLabel: strings.close,
  );
  try {
    await error.shown();
  } catch (e) {
    log(LogLevel.error, 'Could not note that a send failure was read: ${e.runtimeType}');
  }
}
