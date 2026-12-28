import 'dart:async';

import 'package:flutter/material.dart';
import 'package:wallet_infra/wallet_infra.dart' show TorService, TorConnectionStatus;

import '../design/brand.dart';
import '../design/brand_button.dart';
import '../design/brand_text_field.dart';
import '../l10n/ui_strings.dart';

/// Translated strings for [UnlockView]. Injected so the view stays
/// localization-agnostic — each app passes its own generated l10n.
class UnlockLabels {
  final String title;
  final String passwordHint;
  final String unlockButton;

  /// Desktop caption above the password field; null hides it.
  final String? passwordLabel;

  const UnlockLabels({
    required this.title,
    required this.passwordHint,
    required this.unlockButton,
    this.passwordLabel,
  });
}

/// The app-lock screen: the app mark, a title, and either a biometric unlock
/// button (mobile) or a password field + unlock button (desktop). Wrapped in a
/// [PopScope] so the system back button can't reveal the screen behind a relock.
///
/// Presentational only — the app owns the biometric/password logic and supplies
/// the [logo], labels, controller and callbacks.
class UnlockView extends StatelessWidget {
  final Widget logo;
  final UnlockLabels labels;
  final bool isDesktop;
  final TextEditingController passwordController;
  final bool obscure;
  final VoidCallback onToggleObscure;
  final String? error;
  final bool loading;

  /// Mobile unlock button label (e.g. a resolved "Face ID"); falls back to
  /// [UnlockLabels.unlockButton].
  final String? biometricLabel;
  final IconData biometricIcon;
  final VoidCallback onUnlockPassword;
  final VoidCallback onUnlockBiometric;

  /// Desktop footer version line (e.g. "Spice Wallet 2.1.0 · build 4127"); null
  /// hides the bottom status bar.
  final String? version;

  /// A second way on: past the device prompt when the device cannot confirm its
  /// owner ("Use recovery phrase"), or to the restore screen when the wallet
  /// cannot be opened ("Restore Wallet", under the [error] that says so). Null hides it.
  final String? recoveryLabel;
  final VoidCallback? onUseRecoveryPhrase;

  const UnlockView({
    super.key,
    required this.logo,
    required this.labels,
    required this.isDesktop,
    required this.passwordController,
    required this.obscure,
    required this.onToggleObscure,
    required this.onUnlockPassword,
    required this.onUnlockBiometric,
    this.error,
    this.loading = false,
    this.biometricLabel,
    this.biometricIcon = Icons.lock_outline,
    this.version,
    this.recoveryLabel,
    this.onUseRecoveryPhrase,
  });

  @override
  Widget build(BuildContext context) {
    final content = isDesktop ? _desktopContent(context) : _mobileContent();

    return PopScope(
      canPop: false,
      child: Scaffold(
        backgroundColor: BrandColors.paper,
        body: isDesktop && version != null
            ? Column(
                children: [
                  Expanded(child: content),
                  _statusBar(),
                ],
              )
            : content,
      ),
    );
  }

  // Desktop: logo, title, field and button as one vertically-centred group.
  /// The screen's title: its heading, and the name screen readers give it.
  Widget _title() => Semantics(
    container: true,
    header: true,
    namesRoute: true,
    child: Text(labels.title, textAlign: TextAlign.center, style: BrandText.title),
  );

  Widget _desktopContent(BuildContext context) {
    final strings = uiStringsOf(context);
    return SafeArea(
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 500),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: BrandSpacing.xl),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Center(child: logo),
                const SizedBox(height: BrandSpacing.lg),
                _title(),
                const SizedBox(height: BrandSpacing.xl),
                if (labels.passwordLabel != null) ...[
                  // Names the field below, read as written rather than
                  // upper-cased, so it is not also read on its own.
                  ExcludeSemantics(
                    child: Text(labels.passwordLabel!.toUpperCase(), style: BrandText.section),
                  ),
                  const SizedBox(height: BrandSpacing.sm),
                ],
                BrandTextField(
                  controller: passwordController,
                  // Desktop only (this layout): the screen is for typing it.
                  autofocus: true,
                  hint: labels.passwordHint,
                  // The hint goes once the field holds text; this stays.
                  semanticLabel: labels.passwordLabel ?? labels.passwordHint,
                  obscureText: obscure,
                  sensitive: true,
                  onSubmitted: (_) => onUnlockPassword(),
                  suffix: IconButton(
                    icon: Icon(
                      obscure ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                      color: BrandColors.inkMuted,
                      // Says what pressing it does.
                      semanticLabel: obscure
                          ? strings?.a11yShowPassword
                          : strings?.a11yHidePassword,
                    ),
                    onPressed: onToggleObscure,
                  ),
                ),
                if (error != null) ...[const SizedBox(height: BrandSpacing.sm), _error()],
                const SizedBox(height: BrandSpacing.lg),
                ValueListenableBuilder(
                  valueListenable: passwordController,
                  builder: (context, value, _) => BrandButton(
                    label: labels.unlockButton,
                    loading: loading,
                    onPressed: value.text.isEmpty ? null : onUnlockPassword,
                  ),
                ),
                ..._recovery(),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Spoken as it appears or changes.
  Widget _error() => Semantics(
    container: true,
    liveRegion: true,
    child: Text(error!, style: BrandText.caption.copyWith(color: BrandColors.error)),
  );

  List<Widget> _recovery() => [
    if (recoveryLabel != null && onUseRecoveryPhrase != null) ...[
      const SizedBox(height: BrandSpacing.sm),
      BrandButton.ghost(label: recoveryLabel!, onPressed: onUseRecoveryPhrase),
    ],
  ];

  // Mobile: logo/title in the upper third, biometric button lower.
  Widget _mobileContent() {
    return SafeArea(
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 500),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: BrandSpacing.xl),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Spacer(flex: 3),
                Center(child: logo),
                const SizedBox(height: BrandSpacing.xl),
                _title(),
                if (error != null) ...[const SizedBox(height: BrandSpacing.lg), _error()],
                const Spacer(flex: 4),
                BrandButton(
                  label: biometricLabel ?? labels.unlockButton,
                  icon: biometricIcon,
                  loading: loading,
                  onPressed: onUnlockBiometric,
                ),
                ..._recovery(),
                const SizedBox(height: BrandSpacing.sm),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _statusBar() {
    return Container(
      decoration: BoxDecoration(
        color: BrandColors.surfaceSunken,
        border: Border(top: BorderSide(color: BrandColors.border)),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          const _TorStatusLine(),
          Text(
            version!,
            style: TextStyle(
              fontFamily: 'Ubuntu Mono',
              fontSize: 10.5,
              height: 1,
              color: BrandColors.inkFaint,
            ),
          ),
        ],
      ),
    );
  }
}

/// The Tor status dot + label in the desktop unlock footer. Stateful so it polls
/// [TorService] (which exposes no change notification) and updates on its own,
/// e.g. connecting → connected after launch.
class _TorStatusLine extends StatefulWidget {
  const _TorStatusLine();

  @override
  State<_TorStatusLine> createState() => _TorStatusLineState();
}

class _TorStatusLineState extends State<_TorStatusLine> {
  Timer? _poll;
  TorConnectionStatus _status = TorService.sharedInstance.status;

  @override
  void initState() {
    super.initState();
    _poll = Timer.periodic(const Duration(seconds: 1), (_) {
      final status = TorService.sharedInstance.status;
      if (mounted && status != _status) setState(() => _status = status);
    });
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final (Color color, String text) = switch (_status) {
      TorConnectionStatus.connected => (BrandColors.purple, 'Tor · connected'),
      TorConnectionStatus.connecting => (BrandColors.warning, 'Tor · connecting'),
      TorConnectionStatus.disconnected => (BrandColors.inkFaint, 'Tor · off'),
    };
    // A change of state (connecting to connected) is spoken.
    return Semantics(
      container: true,
      liveRegion: true,
      child: Row(
        children: [
          Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 9),
          Text(
            text,
            style: TextStyle(
              fontFamily: 'Ubuntu',
              fontSize: 12,
              height: 1,
              color: BrandColors.inkMuted,
            ),
          ),
        ],
      ),
    );
  }
}
