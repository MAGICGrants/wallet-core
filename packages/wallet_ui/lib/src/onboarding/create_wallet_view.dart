import 'package:flutter/material.dart';

import '../design/mode_select_card.dart';
import '../design/step_dots.dart';
import 'setup_step_view.dart';

/// Translated strings for [CreateWalletView]. Injected so the view stays
/// localization-agnostic — each app passes its own generated l10n.
class CreateWalletLabels {
  final String title;
  final String subtitle;
  final String createNew;
  final String createNewDesc;
  final String restore;
  final String restoreDesc;
  final String continueText;

  const CreateWalletLabels({
    required this.title,
    required this.subtitle,
    required this.createNew,
    required this.createNewDesc,
    required this.restore,
    required this.restoreDesc,
    required this.continueText,
  });
}

/// Onboarding wallet-choice screen: "Create New" or "Restore", picked like the
/// Tor and price steps before it, then Continue. Nothing is picked at first, so
/// Continue starts off. Presentational only — the app supplies strings, step
/// progress and the navigation callbacks. Identical layout in both apps.
class CreateWalletView extends StatefulWidget {
  final CreateWalletLabels labels;
  final int stepCount;
  final int stepIndex;
  final VoidCallback onCreateNew;
  final VoidCallback onRestore;

  const CreateWalletView({
    super.key,
    required this.labels,
    required this.stepCount,
    required this.stepIndex,
    required this.onCreateNew,
    required this.onRestore,
  });

  @override
  State<CreateWalletView> createState() => _CreateWalletViewState();
}

class _CreateWalletViewState extends State<CreateWalletView> {
  /// Null until one is picked.
  bool? _restore;

  @override
  Widget build(BuildContext context) {
    final labels = widget.labels;
    return SetupStepView(
      onBack: () => Navigator.maybePop(context),
      center: StepDots(count: widget.stepCount, index: widget.stepIndex),
      title: labels.title,
      subtitle: labels.subtitle,
      continueText: labels.continueText,
      onContinue: switch (_restore) {
        null => null,
        true => widget.onRestore,
        false => widget.onCreateNew,
      },
      children: [
        ModeSelectCard(
          title: labels.createNew,
          description: labels.createNewDesc,
          selected: _restore == false,
          onTap: () => setState(() => _restore = false),
        ),
        const SizedBox(height: 9),
        ModeSelectCard(
          title: labels.restore,
          description: labels.restoreDesc,
          selected: _restore == true,
          onTap: () => setState(() => _restore = true),
        ),
      ],
    );
  }
}
