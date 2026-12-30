import 'package:flutter/material.dart';

import 'brand.dart';

/// A contact's initial on a tile of the same shape as the coins' logos.
/// Decoration: the name is always beside it.
class ContactTile extends StatelessWidget {
  final String name;
  final double size;

  /// False greys it out, for a contact that cannot be picked.
  final bool enabled;

  const ContactTile({super.key, required this.name, this.size = 44, this.enabled = true});

  @override
  Widget build(BuildContext context) {
    return ExcludeSemantics(
      child: Container(
        width: size,
        height: size,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: enabled ? BrandColors.primaryDeep : BrandColors.inkDisabled,
          borderRadius: BorderRadius.circular(size * 0.3),
        ),
        // The tile keeps its size with large text, so the letter does too.
        child: Text(
          name.isEmpty ? '?' : name.characters.first.toUpperCase(),
          textScaler: TextScaler.noScaling,
          style: TextStyle(
            fontSize: (size * 0.4).floorToDouble(),
            height: 1.2,
            fontWeight: FontWeight.w700,
            color: BrandColors.onPrimary,
          ),
        ),
      ),
    );
  }
}
