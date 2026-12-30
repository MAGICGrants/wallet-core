import 'package:flutter/material.dart';

import 'brand.dart';

/// Things of one kind in one box, with a hairline between them. Each child
/// brings its own padding: 14 above and below, 11 where it holds buttons.
///
/// [header] is the box's first line, with no hairline under it.
class ListCard extends StatelessWidget {
  final Widget? header;
  final List<Widget> children;
  final double radius;

  const ListCard({super.key, this.header, required this.children, this.radius = 16});

  @override
  Widget build(BuildContext context) {
    // A Material, so that a row's ink shows and stops at the corners.
    return Material(
      color: BrandColors.card,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        side: BorderSide(color: BrandColors.border),
        borderRadius: BorderRadius.circular(radius),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          ?header,
          for (var i = 0; i < children.length; i++) ...[
            if (i != 0) const ListHairline(),
            children[i],
          ],
        ],
      ),
    );
  }
}

/// The line between two items of a [ListCard]; it takes no room of its own
/// beyond its one pixel. [indent] starts it further in.
class ListHairline extends StatelessWidget {
  final double indent;

  const ListHairline({super.key, this.indent = 0});

  @override
  Widget build(BuildContext context) =>
      Divider(height: 1, thickness: 1, indent: indent, color: BrandColors.surfaceTinted);
}
