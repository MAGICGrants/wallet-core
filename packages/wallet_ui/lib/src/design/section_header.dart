import 'package:flutter/material.dart';

import 'brand.dart';

/// The icon in front of each heading, so the same heading has the same one on
/// every screen of both apps.
class HeadingIcons {
  HeadingIcons._();

  static const wallet = Icons.account_balance_wallet_outlined;
  static const to = Icons.send_outlined;
  static const amount = Icons.payments_outlined;
  static const priority = Icons.speed;
  static const history = Icons.history;
  static const balance = Icons.show_chart;
  static const assets = Icons.toll;
  static const incoming = Icons.hourglass_bottom_rounded;
  static const secure = Icons.shield_outlined;
  static const general = Icons.settings_outlined;
  static const lock = Icons.lock_outline;
  static const data = Icons.folder_outlined;
  static const behavior = Icons.sync;
  static const about = Icons.info_outline;
  static const server = Icons.dns_outlined;
  static const explorer = Icons.travel_explore;
  static const port = Icons.settings_ethernet;
  static const contact = Icons.person_outline;
  static const labels = Icons.sell_outlined;
  static const phrase = Icons.format_list_numbered;
  static const keys = Icons.key;
  static const viewKeys = Icons.visibility_outlined;
  static const height = Icons.layers_outlined;
  static const manage = Icons.tune;
  static const automatic = Icons.autorenew;
  static const manual = Icons.save_outlined;
  static const currency = Icons.currency_exchange;
  static const decimalSeparator = Icons.pin_outlined;
  static const digitSeparator = Icons.space_bar;
  static const homeScreen = Icons.home_outlined;
  static const reminders = Icons.notifications_none;
}

/// The heading of a box or a group ("Assets", "Contents"): an optional icon
/// from [HeadingIcons], then the text as written. It goes inside the box it
/// names, as its first line.
class SectionHeader extends StatelessWidget {
  final String label;
  final IconData? icon;
  final EdgeInsetsGeometry padding;

  /// Beside the heading, at the end of its line; under it where the two do not
  /// fit.
  final Widget? trailing;

  const SectionHeader({
    super.key,
    required this.label,
    this.icon,
    this.trailing,
    this.padding = const EdgeInsets.only(bottom: BrandSpacing.sm),
  });

  @override
  Widget build(BuildContext context) {
    // Its own node, so a header inside a card does not take in the text
    // around it.
    final heading = Semantics(
      container: true,
      header: true,
      child: Text(label, style: BrandText.section),
    );
    final named = icon == null
        ? heading
        : Row(
            mainAxisSize: trailing == null ? MainAxisSize.max : MainAxisSize.min,
            children: [
              Icon(icon, size: 18, color: BrandColors.primaryDeep),
              const SizedBox(width: 8),
              Flexible(child: heading),
            ],
          );
    return Padding(
      padding: padding,
      child: trailing == null
          ? named
          : SizedBox(
              width: double.infinity,
              child: Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 12,
                runSpacing: 8,
                children: [named, trailing!],
              ),
            ),
    );
  }
}

/// A white box whose first line is the heading that names it.
class SectionCard extends StatelessWidget {
  final String label;
  final IconData? icon;
  final Widget? trailing;
  final Widget child;
  final EdgeInsetsGeometry padding;

  /// Between the heading and [child].
  final double gap;
  final double radius;
  final Color? borderColor;

  const SectionCard({
    super.key,
    required this.label,
    required this.child,
    this.icon,
    this.trailing,
    this.padding = const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
    this.gap = 10,
    this.radius = 16,
    this.borderColor,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: padding,
      decoration: BoxDecoration(
        color: BrandColors.card,
        border: Border.all(color: borderColor ?? BrandColors.border),
        borderRadius: BorderRadius.circular(radius),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          SectionHeader(
            label: label,
            icon: icon,
            trailing: trailing,
            padding: EdgeInsets.only(bottom: gap),
          ),
          child,
        ],
      ),
    );
  }
}
