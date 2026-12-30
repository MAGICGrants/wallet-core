import 'package:flutter/material.dart';

/// An address still to be filled in: [mark] and [label], and the [buttons] that
/// fill it, which go under the label where they do not fit beside it.
class EmptyAddressRow extends StatelessWidget {
  final Widget mark;
  final Widget label;
  final List<Widget> buttons;

  const EmptyAddressRow({
    super.key,
    required this.mark,
    required this.label,
    required this.buttons,
  });

  @override
  Widget build(BuildContext context) => SizedBox(
    width: double.infinity,
    child: Wrap(
      alignment: WrapAlignment.spaceBetween,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 11,
      runSpacing: 9,
      children: [
        Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 11,
          children: [
            mark,
            Flexible(child: label),
          ],
        ),
        Wrap(spacing: 7, runSpacing: 7, children: buttons),
      ],
    ),
  );
}
