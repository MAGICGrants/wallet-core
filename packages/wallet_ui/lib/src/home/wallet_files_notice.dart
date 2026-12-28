import 'dart:async';

import 'package:flutter/material.dart';
import 'package:wallet_domain/wallet_domain.dart'
    show CryptoWallet, WalletFileException, WalletFileProblem;

import '../design/brand.dart';
import '../design/brand_button.dart';
import '../design/warning_callout.dart';
import '../l10n/wallet_ui_localizations.dart';
import '../wallet/format.dart';

/// What to tell the user about a wallet that did not open, in words of their
/// own: the unlock screen when nothing opened, and a coin's home when only that
/// coin did not. With no [problem], the app has no password for the wallet.
String walletFileProblemMessage(
  WalletUiLocalizations strings,
  WalletFileException? problem, {
  required String appName,
}) => switch (problem?.problem) {
  null ||
  WalletFileProblem.wrongPassword ||
  WalletFileProblem.missing ||
  WalletFileProblem.damaged ||
  WalletFileProblem.legacyUnreadable => strings.walletFilesWontOpen,
  WalletFileProblem.newer => strings.walletFilesNewer(appName),
  WalletFileProblem.io => strings.walletFilesUnreadable,
  WalletFileProblem.alreadyOpen => strings.walletFilesAlreadyOpen(appName),
  WalletFileProblem.mismatch => strings.walletFilesMismatch(appName),
  WalletFileProblem.exists || WalletFileProblem.other => strings.walletFilesOther(problem!.message),
};

/// Everything a home has to say about [wallet] above its balance, or null when
/// that is nothing: [first] (what the app has to say itself, a server still
/// waiting to approve the wallet), that it did not open though others did
/// ([openProblem]), the notice after an update moved it to new files
/// ([MigrationNotice]), and coins it cannot send ([UnsendableCoinsNote]).
Widget? walletNotices({
  required CryptoWallet wallet,
  required String appName,
  WalletFileException? openProblem,
  Widget? first,
}) {
  final notices = [
    ?first,
    if (openProblem != null) _OpenProblemNote(problem: openProblem, appName: appName),
    if (MigrationNotice.isDue(wallet)) MigrationNotice(wallet: wallet, appName: appName),
    if (wallet.unsendableBaseUnits > BigInt.zero) UnsendableCoinsNote(wallet: wallet),
  ];
  if (notices.isEmpty) return null;
  if (notices.length == 1) return notices.single;
  return Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: BrandSpacing.md,
    children: notices,
  );
}

class _OpenProblemNote extends StatelessWidget {
  const _OpenProblemNote({required this.problem, required this.appName});

  final WalletFileException problem;
  final String appName;

  @override
  Widget build(BuildContext context) => WarningCallout(
    walletFileProblemMessage(WalletUiLocalizations.of(context), problem, appName: appName),
  );
}

String _amount(CryptoWallet wallet, BigInt baseUnits) =>
    formatExactAmount(baseUnits, wallet.baseUnitDecimals, symbol: wallet.coinSymbol);

/// "1.5 XMR can't be sent from this app": one line, there for as long as
/// [CryptoWallet.unsendableBaseUnits] is above zero. Those coins are in neither
/// the balance nor the history, so without it they look lost.
class UnsendableCoinsNote extends StatelessWidget {
  const UnsendableCoinsNote({super.key, required this.wallet});

  final CryptoWallet wallet;

  @override
  Widget build(BuildContext context) => WarningCallout(
    WalletUiLocalizations.of(context).unsendableCoins(_amount(wallet, wallet.unsendableBaseUnits)),
  );
}

/// The notice after an update moved the wallet to new files and not everything
/// matched ([CryptoWallet.pendingMigration]): both totals when they differ,
/// what did not come along, and two buttons. "This Is Right" settles it for
/// good; "Not Now" hides it until the app is launched again.
class MigrationNotice extends StatefulWidget {
  const MigrationNotice({super.key, required this.wallet, required this.appName});

  final CryptoWallet wallet;
  final String appName;

  static bool _hiddenThisLaunch = false;

  @visibleForTesting
  static void resetForTesting() => _hiddenThisLaunch = false;

  static bool isDue(CryptoWallet wallet) => !_hiddenThisLaunch && wallet.pendingMigration != null;

  @override
  State<MigrationNotice> createState() => _MigrationNoticeState();
}

class _MigrationNoticeState extends State<MigrationNotice> {
  bool _accepting = false;

  Future<void> _accept() async {
    setState(() => _accepting = true);
    try {
      // The wallet tells its listeners, and the home rebuilds without this.
      await widget.wallet.acceptMigration();
    } finally {
      if (mounted) setState(() => _accepting = false);
    }
  }

  void _later() => setState(() => MigrationNotice._hiddenThisLaunch = true);

  @override
  Widget build(BuildContext context) {
    final wallet = widget.wallet;
    final migration = wallet.pendingMigration;
    if (migration == null || !MigrationNotice.isDue(wallet)) return const SizedBox.shrink();
    final strings = WalletUiLocalizations.of(context);
    final before = migration.oldTotal;
    final now = wallet.totalBalanceBaseUnits;
    final lines = [
      if (migration.matched == false && before != null && now != null)
        strings.walletMoveTotals(widget.appName, _amount(wallet, before), _amount(wallet, now))
      else
        strings.walletMoveLeftOut(widget.appName),
      if (migration.notSent > BigInt.zero)
        strings.walletMoveNotSent(_amount(wallet, migration.notSent)),
      if (migration.otherAccounts > BigInt.zero)
        strings.walletMoveOtherAccounts(_amount(wallet, migration.otherAccounts), widget.appName),
      if (migration.unusedFiles.isNotEmpty)
        strings.walletMoveUnusedFiles(migration.unusedFiles.join(', ')),
    ];
    return WarningCard(
      // Spoken as it appears, some time after the screen did.
      child: Semantics(
        container: true,
        liveRegion: true,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: BrandSpacing.sm,
          children: [
            Semantics(
              header: true,
              child: Text(strings.walletMoveTitle, style: BrandText.sheetTitle),
            ),
            for (final line in lines) Text(line, style: BrandText.body),
            BrandButton(
              label: strings.walletMoveAccept,
              loading: _accepting,
              onPressed: () => unawaited(_accept()),
            ),
            BrandButton.ghost(label: strings.walletMoveLater, onPressed: _later),
          ],
        ),
      ),
    );
  }
}
