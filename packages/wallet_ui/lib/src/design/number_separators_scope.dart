import 'package:flutter/widgets.dart';
import 'package:wallet_infra/wallet_infra.dart' show NumberSeparators;

/// Builds everything below it again when the user picks other
/// [NumberSeparators]. The formatters read them as they write, so no widget
/// depends on them, and nothing else would tell the screens already open. Goes
/// around the navigator, once.
class NumberSeparatorsScope extends StatefulWidget {
  const NumberSeparatorsScope({super.key, required this.child});

  final Widget child;

  @override
  State<NumberSeparatorsScope> createState() => _NumberSeparatorsScopeState();
}

class _NumberSeparatorsScopeState extends State<NumberSeparatorsScope> {
  @override
  void initState() {
    super.initState();
    NumberSeparators.changes.addListener(_rebuild);
  }

  @override
  void dispose() {
    NumberSeparators.changes.removeListener(_rebuild);
    super.dispose();
  }

  void _rebuild() {
    void mark(Element element) {
      element.markNeedsBuild();
      element.visitChildren(mark);
    }

    context.visitChildElements(mark);
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
