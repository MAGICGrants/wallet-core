import 'package:flutter/material.dart';

import '../design/brand.dart';
import '../design/brand_button.dart';
import '../design/brand_screen_header.dart';
import '../design/check_box.dart';
import '../design/inset_field.dart';
import '../design/mode_select_card.dart';
import '../design/section_header.dart';
import '../design/step_dots.dart';
import '../l10n/ui_strings.dart';

/// Translated strings for [TorChoiceView]. Injected so the view stays
/// localization-agnostic — each app passes its own generated l10n.
class TorChoiceLabels {
  final String title;
  final String subtitle;
  final String builtIn;
  final String builtInDesc;
  final String external;
  final String externalDesc;
  final String noTor;
  final String noTorDesc;
  final String socksPortLabel;
  final String orbotLabel;
  final String testButton;
  final String connected;
  final String testFailed;
  final String continueText;

  const TorChoiceLabels({
    required this.title,
    required this.subtitle,
    required this.builtIn,
    required this.builtInDesc,
    required this.external,
    required this.externalDesc,
    required this.noTor,
    required this.noTorDesc,
    required this.socksPortLabel,
    required this.orbotLabel,
    required this.testButton,
    required this.connected,
    required this.testFailed,
    required this.continueText,
  });
}

/// Onboarding "Tor choice" screen: a [StepDots] header plus three
/// [ModeSelectCard]s (Built-in / External / No Tor). External expands inline
/// with a SOCKS port field, an Orbot checkbox (mobile), and a connection test
/// with a live status row. Built-in, the recommended mode, starts selected, as
/// on the apps' desktop screens and as the price step starts on Tor-Only;
/// External also requires a passing test before Continue. Selecting saves and
/// starts nothing: the app does both in [onContinue].
///
/// Presentational only: mode is an int index (0=built-in, 1=external,
/// 2=disabled) so the view doesn't couple to any Tor enum. The view owns the
/// transient selection/port/orbot/test state; the app supplies strings, runs
/// its own [onTest] (a socks-http Tor check), and persists + navigates in
/// [onContinue].
class TorChoiceView extends StatefulWidget {
  final TorChoiceLabels labels;
  final String initialPort;
  final bool initialUseOrbot;
  final bool isMobile;
  final Future<bool> Function(String port) onTest;
  final void Function({required int modeIndex, required String port, required bool useOrbot})
  onContinue;
  final int stepCount;
  final int stepIndex;

  const TorChoiceView({
    super.key,
    required this.labels,
    required this.onTest,
    required this.onContinue,
    required this.stepCount,
    required this.stepIndex,
    this.initialPort = '9050',
    this.initialUseOrbot = false,
    this.isMobile = false,
  });

  @override
  State<TorChoiceView> createState() => _TorChoiceViewState();
}

class _TorChoiceViewState extends State<TorChoiceView> {
  static const int _builtIn = 0;
  static const int _external = 1;
  static const int _disabled = 2;

  int _selected = _builtIn;
  late final TextEditingController _portController = TextEditingController(
    text: widget.initialPort,
  );
  late bool _useOrbot = widget.initialUseOrbot;
  bool _testing = false;
  bool _tested = false;
  bool _testOk = false;

  bool get _canCommit => _selected != _external || _testOk;

  @override
  void dispose() {
    _portController.dispose();
    super.dispose();
  }

  void _select(int index) {
    setState(() {
      _selected = index;
      _tested = false;
      _testOk = false;
    });
  }

  Future<void> _test() async {
    if (_testing) return;
    setState(() {
      _testing = true;
      _tested = true;
      _testOk = false;
    });
    try {
      final ok = await widget.onTest(_portController.text);
      if (mounted) setState(() => _testOk = ok);
    } catch (_) {
      if (mounted) setState(() => _testOk = false);
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  void _continue() {
    widget.onContinue(modeIndex: _selected, port: _portController.text, useOrbot: _useOrbot);
  }

  @override
  Widget build(BuildContext context) {
    final labels = widget.labels;

    final column = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: BrandSpacing.sm),
        BrandScreenHeader(
          onBack: () => Navigator.maybePop(context),
          center: StepDots(count: widget.stepCount, index: widget.stepIndex),
        ),
        const SizedBox(height: BrandSpacing.lg),
        // The step dots name only the step: this is the screen's title.
        Semantics(
          container: true,
          header: true,
          namesRoute: true,
          child: Text(labels.title, style: BrandText.title),
        ),
        const SizedBox(height: BrandSpacing.sm),
        Text(labels.subtitle, style: BrandText.bodyMuted),
        const SizedBox(height: BrandSpacing.xl),
        Expanded(
          child: ListView(
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ModeSelectCard(
                    title: labels.builtIn,
                    description: labels.builtInDesc,
                    selected: _selected == _builtIn,
                    onTap: () => _select(_builtIn),
                  ),
                  const SizedBox(height: 9),
                  ModeSelectCard(
                    title: labels.external,
                    description: labels.externalDesc,
                    selected: _selected == _external,
                    onTap: () => _select(_external),
                    expanded: _externalFields(),
                  ),
                  const SizedBox(height: 9),
                  ModeSelectCard(
                    title: labels.noTor,
                    description: labels.noTorDesc,
                    selected: _selected == _disabled,
                    onTap: () => _select(_disabled),
                  ),
                ],
              ),
            ],
          ),
        ),
        BrandButton(label: labels.continueText, onPressed: _canCommit ? _continue : null),
        const SizedBox(height: BrandSpacing.sm),
      ],
    );

    return Scaffold(
      backgroundColor: BrandColors.paper,
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 500),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: BrandSpacing.xl),
              child: column,
            ),
          ),
        ),
      ),
    );
  }

  Widget _externalFields() {
    final labels = widget.labels;
    final portEnabled = !_useOrbot || !widget.isMobile;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InsetField(
          nested: true,
          number: true,
          label: labels.socksPortLabel,
          icon: HeadingIcons.port,
          controller: _portController,
          hint: '9050',
          enabled: portEnabled,
          onChanged: (_) => setState(() {
            _tested = false;
            _testOk = false;
          }),
        ),
        if (widget.isMobile)
          OrbotCheck(
            value: _useOrbot,
            label: labels.orbotLabel,
            onChanged: (v) => setState(() {
              _useOrbot = v;
              if (v) _portController.text = '9050';
              _tested = false;
              _testOk = false;
            }),
          ),
        const SizedBox(height: BrandSpacing.md),
        Row(
          children: [
            Expanded(child: _testStatus()),
            const SizedBox(width: BrandSpacing.md),
            BrandButton.secondary(
              label: labels.testButton,
              dense: true,
              expand: false,
              onPressed: _testing ? null : _test,
            ),
          ],
        ),
      ],
    );
  }

  Widget _testStatus() {
    final labels = widget.labels;
    if (_testing) {
      return Align(
        alignment: Alignment.centerLeft,
        child: SizedBox(
          width: 16,
          height: 16,
          child: CircularProgressIndicator(
            strokeWidth: 2,
            color: BrandColors.primary,
            semanticsLabel: uiStringsOf(context)?.a11yLoading,
          ),
        ),
      );
    }
    if (!_tested) return const SizedBox.shrink();
    // The result is spoken as it appears.
    if (_testOk) {
      return Semantics(
        container: true,
        liveRegion: true,
        child: Row(
          children: [
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(color: BrandColors.success, shape: BoxShape.circle),
            ),
            const SizedBox(width: BrandSpacing.sm),
            Text(
              labels.connected,
              style: BrandText.caption.copyWith(
                color: BrandColors.success,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
      );
    }
    return Semantics(
      container: true,
      liveRegion: true,
      child: Row(
        children: [
          Icon(Icons.error_outline, color: BrandColors.error, size: 18),
          const SizedBox(width: BrandSpacing.sm),
          Text(
            labels.testFailed,
            style: BrandText.caption.copyWith(
              color: BrandColors.error,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }
}

/// "Use Orbot" under the port, which fills in Orbot's. Shared with the apps'
/// Tor settings.
class OrbotCheck extends StatelessWidget {
  final bool value;
  final String label;
  final ValueChanged<bool> onChanged;

  const OrbotCheck({super.key, required this.value, required this.label, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    // The row is the checkbox: one node named by its text, and one tab stop.
    return Semantics(
      container: true,
      checked: value,
      child: InkWell(
        mouseCursor: WidgetStateMouseCursor.clickable,
        onTap: () => onChanged(!value),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: BrandSpacing.md),
          child: Row(
            children: [
              BrandCheckBox(checked: value),
              const SizedBox(width: BrandSpacing.sm),
              Expanded(child: Text(label, style: BrandText.caption)),
            ],
          ),
        ),
      ),
    );
  }
}
