import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../design/brand.dart';
import '../design/click_cursor.dart';
import '../design/brand_button.dart';
import '../design/brand_card.dart';
import '../design/contact_tile.dart';
import '../design/list_card.dart';
import '../design/sheet.dart';
import '../l10n/ui_strings.dart';
import 'coin_mark.dart';

/// Translated strings for the contact picker sheet. Injected so the sheet stays
/// localization-agnostic — each app passes its own generated l10n.
class ContactPickerLabels {
  final String title;

  /// Sub-line under the title (Spice describes the chain); null omits it
  /// (Skylight).
  final String? subtitle;
  final String searchHint;
  final String cancel;

  /// Shown when there are no contacts at all (empty query).
  final String noContacts;

  /// Shown when a non-empty search matches nothing.
  final String noResults;

  const ContactPickerLabels({
    required this.title,
    required this.searchHint,
    required this.cancel,
    required this.noContacts,
    required this.noResults,
    this.subtitle,
  });
}

/// One row in the contact picker. Presentational: the app maps its own contact
/// model to these. Selectable rows return their [value] from the sheet.
class ContactPickerEntry<T> {
  final T value;
  final String name;

  /// The address to show, already shortened (`shortAddress`). Null means the contact has no
  /// usable address on this chain — the row is greyed out and unselectable,
  /// showing [disabledReason] instead.
  final String? addressShort;

  /// Why the row is disabled (e.g. "No Ethereum address"). Rendered in place of
  /// the address when [addressShort] is null.
  final String? disabledReason;

  /// Optional coin badge shown before the address (Spice's per-chain mark).
  final String? badgeCoinSymbol;
  final String badgeIconAsset;

  const ContactPickerEntry({
    required this.value,
    required this.name,
    this.addressShort,
    this.disabledReason,
    this.badgeCoinSymbol,
    this.badgeIconAsset = '',
  });

  bool get enabled => addressShort != null;
}

/// Opens the contact picker as a brand bottom sheet, resolving to the chosen
/// entry's [value] (or null on dismiss/cancel).
///
/// Presentational only — [search] runs the app's own contact lookup for the
/// current query and returns the rows to show (already ordered as the app
/// wants, e.g. selectable-first). The sheet owns the search field + its
/// stable-height layout.
///
/// [headerIcon] is drawn beside the title (Spice: a [CoinMark]; Skylight: its
/// Monero glyph).
Future<T?> showContactPickerSheet<T>({
  required BuildContext context,
  required ContactPickerLabels labels,
  required Widget headerIcon,
  required List<ContactPickerEntry<T>> Function(String query) search,
}) {
  return showBrandSheet<T>(
    context: context,
    isScrollControlled: true,
    builder: (_) => _ContactPickerSheet<T>(labels: labels, headerIcon: headerIcon, search: search),
  );
}

class _ContactPickerSheet<T> extends StatefulWidget {
  final ContactPickerLabels labels;
  final Widget headerIcon;
  final List<ContactPickerEntry<T>> Function(String query) search;

  const _ContactPickerSheet({required this.labels, required this.headerIcon, required this.search});

  @override
  State<_ContactPickerSheet<T>> createState() => _ContactPickerSheetState<T>();
}

class _ContactPickerSheetState<T> extends State<_ContactPickerSheet<T>> {
  final TextEditingController _searchController = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final labels = widget.labels;
    final mq = MediaQuery.of(context);
    // Fixed height so filtering the results — or getting none — never shrinks the
    // sheet. Capped to the space above the keyboard, and below the status bar
    // (viewPadding.top, since padding.top reads 0 inside a modal sheet).
    final height = math.min(mq.size.height * 0.72, maxSheetHeight(context, fraction: 1) - 40);

    final results = widget.search(_query);
    // Desktop modal: the card owns the edge padding.
    final hpad = isDesktopModal ? 0.0 : 22.0;

    // No keyboard padding here: showBrandSheet applies it once for the whole
    // sheet, and a second one lifts this clear off the keyboard.
    return SafeArea(
      top: false,
      child: SizedBox(
        height: height,
        child: Padding(
          padding: EdgeInsets.only(top: isDesktopModal ? 0 : 10),
          child: Column(
            mainAxisSize: MainAxisSize.max,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SheetHandle(),
              Padding(
                padding: EdgeInsets.fromLTRB(hpad, 0, hpad, 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        // Decoration beside the title.
                        ExcludeSemantics(child: widget.headerIcon),
                        const SizedBox(width: 11),
                        Expanded(
                          child: Semantics(
                            header: true,
                            namesRoute: true,
                            child: Text(labels.title, style: BrandText.sheetTitle),
                          ),
                        ),
                      ],
                    ),
                    if (labels.subtitle != null) ...[
                      const SizedBox(height: 7),
                      // Its own node, so the sheet's heading stays the title alone.
                      Semantics(
                        container: true,
                        child: Text(
                          labels.subtitle!,
                          style: BrandText.bodyMuted.copyWith(fontSize: 13, height: 1.5),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              Padding(
                padding: EdgeInsets.fromLTRB(hpad, 0, hpad, 20),
                child: BrandCard(
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  child: Row(
                    children: [
                      Icon(Icons.search, size: 18, color: BrandColors.inkFaint),
                      const SizedBox(width: 10),
                      Expanded(
                        // Named, so it keeps a name once the placeholder goes.
                        child: Semantics(
                          label: uiStringsOf(context)?.a11ySearch,
                          child: TextField(
                            controller: _searchController,
                            onChanged: (q) => setState(() => _query = q),
                            textInputAction: TextInputAction.search,
                            style: TextStyle(fontSize: 13.5, color: BrandColors.ink),
                            decoration: InputDecoration(
                              isCollapsed: true,
                              contentPadding: const EdgeInsets.symmetric(vertical: 14),
                              border: InputBorder.none,
                              hintText: labels.searchHint,
                              hintStyle: TextStyle(fontSize: 13.5, color: BrandColors.inkFaint),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              Expanded(
                child: results.isEmpty
                    ? Center(
                        child: Padding(
                          padding: EdgeInsets.fromLTRB(hpad, 8, hpad, 24),
                          // Spoken when a search finds nothing.
                          child: Semantics(
                            container: true,
                            liveRegion: true,
                            child: Text(
                              _query.isEmpty ? labels.noContacts : labels.noResults,
                              style: BrandText.bodyMuted.copyWith(fontSize: 13),
                              textAlign: TextAlign.center,
                            ),
                          ),
                        ),
                      )
                    : CustomScrollView(
                        slivers: [
                          SliverPadding(
                            padding: EdgeInsets.symmetric(horizontal: hpad),
                            // One box around them all, and only the rows on
                            // screen built.
                            sliver: DecoratedSliver(
                              decoration: BoxDecoration(
                                color: BrandColors.card,
                                borderRadius: BrandRadii.rField,
                                border: Border.all(color: BrandColors.border),
                              ),
                              sliver: SliverList.separated(
                                itemCount: results.length,
                                separatorBuilder: (_, _) => const Padding(
                                  padding: EdgeInsets.symmetric(horizontal: 1),
                                  child: ListHairline(),
                                ),
                                itemBuilder: (context, index) => _ContactPickRow<T>(
                                  entry: results[index],
                                  onTap: () => Navigator.of(context).pop(results[index].value),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
              ),
              // Desktop modal closes with the top-right X, not a Cancel button.
              if (!isDesktopModal)
                Padding(
                  padding: EdgeInsets.fromLTRB(hpad, 16, hpad, 8),
                  child: BrandButton.ghost(
                    label: labels.cancel,
                    color: BrandColors.inkMuted,
                    onPressed: () => Navigator.pop(context),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// One contact in the picker. Selectable when it has an address; otherwise
/// greyed out, showing its disabled reason.
class _ContactPickRow<T> extends StatelessWidget {
  final ContactPickerEntry<T> entry;
  final VoidCallback onTap;

  const _ContactPickRow({required this.entry, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final enabled = entry.enabled;

    final row = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      child: Row(
        children: [
          ContactTile(name: entry.name, size: 38, enabled: enabled),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  entry.name,
                  style: TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w500,
                    color: BrandColors.ink,
                  ),
                ),
                const SizedBox(height: 5),
                Row(
                  children: [
                    if (entry.badgeCoinSymbol != null) ...[
                      CoinMark(
                        coinSymbol: entry.badgeCoinSymbol!,
                        iconAsset: entry.badgeIconAsset,
                        size: 18,
                      ),
                      const SizedBox(width: 7),
                    ],
                    Flexible(
                      child: Text(
                        enabled ? entry.addressShort! : (entry.disabledReason ?? ''),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: enabled ? BrandFonts.mono : null,
                          fontSize: 11,
                          color: BrandColors.inkMuted,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          if (enabled) ...[
            const SizedBox(width: 8),
            Icon(Icons.chevron_right, size: 20, color: BrandColors.inkDisabled),
          ],
        ],
      ),
    );

    // One button per contact; a contact with no address here reads as a
    // dimmed one, with the reason in place of the address.
    if (!enabled) {
      return Opacity(
        opacity: 0.45,
        child: Tappable(enabled: false, behavior: HitTestBehavior.deferToChild, child: row),
      );
    }
    return Tappable(behavior: HitTestBehavior.opaque, onTap: onTap, child: row);
  }
}
