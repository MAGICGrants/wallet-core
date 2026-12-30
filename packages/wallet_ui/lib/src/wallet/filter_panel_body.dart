import 'package:flutter/material.dart';

/// What one of History's filter panels holds above its footer (Reset and Done).
///
/// It scrolls once it is half the window high. The panel sits above the list
/// with no scroll of its own, and a wallet can have labeled more addresses, or
/// its user can have set text larger, than a phone has room for.
class FilterPanelBody extends StatelessWidget {
  final Widget child;

  const FilterPanelBody({super.key, required this.child});

  @override
  Widget build(BuildContext context) => ConstrainedBox(
    constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.5),
    child: SingleChildScrollView(child: child),
  );
}
