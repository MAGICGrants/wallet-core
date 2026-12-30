import 'package:flutter/material.dart';

import '../design/brand.dart';
import '../design/brand_button.dart';
import '../design/brand_screen_header.dart';

/// A phone's setup step: back and the step dots, the title and what it is
/// about, the choices, and Continue at the bottom. [onContinue] null keeps the
/// button off until there is a choice.
class SetupStepView extends StatelessWidget {
  final VoidCallback? onBack;

  /// Between back and the edge: the step dots, or nothing.
  final Widget? center;
  final String title;
  final String subtitle;
  final List<Widget> children;
  final String continueText;
  final VoidCallback? onContinue;
  final bool loading;

  /// Replaces Continue.
  final Widget? action;

  const SetupStepView({
    super.key,
    required this.onBack,
    this.center,
    required this.title,
    required this.subtitle,
    required this.children,
    required this.continueText,
    required this.onContinue,
    this.loading = false,
    this.action,
  });

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: BrandColors.paper,
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 500),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: BrandSpacing.xl),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const SizedBox(height: BrandSpacing.sm),
                  BrandScreenHeader(onBack: onBack, center: center),
                  const SizedBox(height: BrandSpacing.lg),
                  Expanded(
                    // The title scrolls with the choices: with large text they
                    // would leave no room for each other.
                    child: ListView(
                      children: [
                        // The step dots name only the step: this is the
                        // screen's title.
                        Semantics(
                          container: true,
                          header: true,
                          namesRoute: true,
                          child: Text(title, style: BrandText.title),
                        ),
                        const SizedBox(height: BrandSpacing.sm),
                        Text(subtitle, style: BrandText.bodyMuted),
                        const SizedBox(height: BrandSpacing.xl),
                        ...children,
                      ],
                    ),
                  ),
                  action ??
                      BrandButton(label: continueText, loading: loading, onPressed: onContinue),
                  const SizedBox(height: BrandSpacing.sm),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
