import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_ui/wallet_ui.dart';

/// A seed pasted into the restore grid is taken off the clipboard, where any
/// app could read it; anything else pasted there is left alone.
void main() {
  final labels = RestoreWalletLabels(
    title: 'Enter Your Recovery Phrase',
    seedLength: 'Length',
    paste: 'Paste',
    restoreButton: 'Restore',
    badWord: (position) => 'Word $position is not in the list',
    didYouMean: (word) => 'Did you mean $word?',
  );

  /// Pastes [clip] through the screen's Paste button; what the clipboard holds
  /// afterwards.
  Future<String?> paste(WidgetTester tester, String clip) async {
    String? clipboard = clip;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      switch (call.method) {
        case 'Clipboard.getData':
          return {'text': clipboard};
        case 'Clipboard.setData':
          clipboard = (call.arguments as Map)['text'] as String?;
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: RestoreWalletView(
            labels: labels,
            seedTypes: const [
              SeedTypeOption(id: 'polyseed', label: 'Polyseed', fixedWordCount: 16),
            ],
            restorePointFields: const SizedBox(),
            onRestore: (_, _) {},
            embedded: true,
          ),
        ),
      ),
    );
    await tester.tap(find.text('Paste'));
    await tester.pumpAndSettle();
    return clipboard;
  }

  testWidgets('the title is above the words on a phone, and left to the shell on desktop', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    Future<void> show({required bool embedded}) => tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: RestoreWalletView(
            labels: labels,
            seedTypes: const [
              SeedTypeOption(id: 'polyseed', label: 'Polyseed', fixedWordCount: 16),
              SeedTypeOption(id: 'legacy', label: 'Legacy', fixedWordCount: 25),
            ],
            restorePointFields: const SizedBox(),
            onRestore: (_, _) {},
            stepCount: embedded ? null : 6,
            stepIndex: embedded ? null : 4,
            embedded: embedded,
          ),
        ),
      ),
    );

    final semantics = tester.ensureSemantics();
    await show(embedded: false);
    final title = find.text('Enter Your Recovery Phrase');
    expect(
      tester.getSemantics(title),
      isSemantics(label: 'Enter Your Recovery Phrase', isHeader: true, namesRoute: true),
    );
    expect(
      tester.getBottomLeft(title).dy,
      lessThan(tester.getTopLeft(find.byType(BrandSegmented)).dy),
    );
    expect(find.byType(StepDots), findsOneWidget);

    await show(embedded: true);
    expect(title, findsNothing);
    semantics.dispose();
  });

  testWidgets('a pasted seed fills the grid and leaves the clipboard', (tester) async {
    final words = [for (var i = 0; i < 16; i++) 'word$i'];
    expect(await paste(tester, words.join(' ')), '');
    expect(find.text('word0'), findsOneWidget);
    expect(find.text('word15'), findsOneWidget);
  });

  testWidgets('pasted text that is no seed stays on the clipboard', (tester) async {
    expect(await paste(tester, 'not a seed'), 'not a seed');
  });
}
