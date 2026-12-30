import 'package:flutter/material.dart';

import '../design/brand.dart';
import '../design/brand_button.dart';
import '../l10n/wallet_ui_localizations.dart';

/// Shown at launch when the app cannot find out whether there is a wallet,
/// because the system would not read its files. Never the welcome screen: that
/// would have the user make a new wallet over one that is there.
class StartupErrorView extends StatefulWidget {
  const StartupErrorView({super.key, required this.onRetry});

  /// Asks again. The app leaves this screen when that works.
  final Future<void> Function() onRetry;

  @override
  State<StartupErrorView> createState() => _StartupErrorViewState();
}

class _StartupErrorViewState extends State<StartupErrorView> {
  bool _trying = false;

  Future<void> _retry() async {
    setState(() => _trying = true);
    try {
      await widget.onRetry();
    } finally {
      if (mounted) setState(() => _trying = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final strings = WalletUiLocalizations.of(context);
    return PopScope(
      canPop: false,
      child: Scaffold(
        backgroundColor: BrandColors.paper,
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 500),
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(BrandSpacing.xl),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: BrandSpacing.lg,
                  children: [
                    Semantics(
                      container: true,
                      header: true,
                      namesRoute: true,
                      child: Text(
                        strings.startupErrorTitle,
                        textAlign: TextAlign.center,
                        style: BrandText.title,
                      ),
                    ),
                    Semantics(
                      container: true,
                      liveRegion: true,
                      child: Text(
                        strings.walletFilesUnreadable,
                        textAlign: TextAlign.center,
                        style: BrandText.body,
                      ),
                    ),
                    BrandButton(label: strings.tryAgain, loading: _trying, onPressed: _retry),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
