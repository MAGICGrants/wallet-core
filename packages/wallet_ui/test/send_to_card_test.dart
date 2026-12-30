import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_ui/wallet_ui.dart';

const _address =
    '461qQuRxsfjAJawskpPKqo7qhBtZdm7uMXzca8U2Cp8gTz6D8fqG1HWJPqn4Y91jNL7fAbX8XjgR3LCJcoxCha1HVVf8K7T';
const _other =
    '45JEhQFxsfjAJawskpPKqo7qhBtZdm7uMXzca8U2Cp8gTz6D8fqG1HWJPqn4Y91jNL7fAbX8XjgR3LCJcoxCha1cD933fzZ';

SendLabels _labels({String? hint = 'Type OpenAlias or click a button below'}) => SendLabels(
  title: 'Send',
  toLabel: 'To',
  amount: 'Amount',
  priorityHeading: 'Priority',
  networkFee: 'Network Fee',
  sendButton: 'Review',
  cancel: 'Cancel',
  pasteButton: 'Paste',
  scanButton: 'Scan',
  contactsButton: 'Contacts',
  maxButton: 'MAX',
  addressHint: hint,
  priorityLabels: const ['Low', 'Normal', 'High'],
  switchUnit: 'Switch Amount Unit',
);

void main() {
  late TextEditingController controller;
  setUp(() => controller = TextEditingController());
  tearDown(() => controller.dispose());

  Future<void> pump(
    WidgetTester tester, {
    String? hint = 'Type OpenAlias or click a button below',
    String? contactName,
    String? openAlias,
    String error = '',
    double textScale = 1,
  }) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [WalletUiLocalizations.delegate],
        home: MediaQuery(
          data: MediaQueryData(
            size: const Size(390, 844),
            textScaler: TextScaler.linear(textScale),
          ),
          child: Scaffold(
            body: ListView(
              children: [
                SendToCard(
                  labels: _labels(hint: hint),
                  controller: controller,
                  isAddress: (text) => text == _address || text == _other,
                  coinSymbol: 'XMR',
                  iconAsset: '',
                  contactName: contactName,
                  openAlias: openAlias,
                  error: error,
                  onPaste: () => controller.text = _address,
                  onScan: () {},
                  onPickContact: () {},
                  onClear: controller.clear,
                ),
                const TextField(key: Key('elsewhere')),
              ],
            ),
          ),
        ),
      ),
    );
  }

  final field = find.descendant(of: find.byType(SendToCard), matching: find.byType(TextField));

  testWidgets('an address, however it got there, takes the place of the field', (tester) async {
    await pump(tester);
    expect(field, findsOneWidget);
    expect(find.text('Scan'), findsOneWidget);

    await tester.tap(find.text('Paste'));
    await tester.pump();
    expect(find.text('461qQuRx…1HVVf8K7T'), findsNothing);
    expect(find.text('461qQuRx…HVVf8K7T'), findsOneWidget);
    expect(field, findsNothing);
    for (final button in ['Paste', 'Scan', 'Contacts']) {
      expect(find.text(button), findsNothing);
    }

    await tester.tap(find.byIcon(Icons.close));
    await tester.pump();
    expect(controller.text, isEmpty);
    expect(field, findsOneWidget);

    await tester.enterText(field, _address);
    await tester.pump();
    expect(find.text('461qQuRx…HVVf8K7T'), findsOneWidget);
  });

  testWidgets('it follows the field, so it never shows another address than is paid', (
    tester,
  ) async {
    controller.text = _address;
    await pump(tester);
    controller.text = _other;
    await tester.pump();
    expect(find.text('45JEhQFx…cD933fzZ'), findsOneWidget);
    expect(find.text('461qQuRx…HVVf8K7T'), findsNothing);
  });

  testWidgets('a contact shows the name and the short address', (tester) async {
    controller.text = _address;
    await pump(tester, contactName: 'Alice');
    expect(find.text('Alice'), findsOneWidget);
    expect(find.byType(ContactTile), findsOneWidget);
    expect(find.text('461qQuRx…HVVf8K7T'), findsOneWidget);
    expect(field, findsNothing);
  });

  testWidgets('a name that was looked up stands for the address once typing is over', (
    tester,
  ) async {
    await pump(tester, openAlias: 'alice@example.com');
    await tester.tap(field);
    await tester.enterText(field, 'alice@example.com');
    await tester.pump();
    expect(field, findsOneWidget, reason: 'still typing');
    await tester.tap(find.byKey(const Key('elsewhere')));
    await tester.pump();
    expect(field, findsNothing);
    expect(find.text('alice@example.com'), findsOneWidget);
  });

  testWidgets('a name that was not found stays in the field, with why under it', (tester) async {
    controller.text = 'alice@example';
    await pump(tester, error: 'Invalid OpenAlias.');
    expect(field, findsOneWidget);
    final card = tester.getRect(find.byType(SendToCard));
    final error = tester.getRect(find.text('Invalid OpenAlias.'));
    expect(card.contains(error.topLeft) && card.contains(error.bottomRight), isTrue);
    expect(error.bottom, lessThan(tester.getRect(find.text('Paste')).top));
  });

  testWidgets('with no name to type there are only the buttons, until something is pasted', (
    tester,
  ) async {
    await pump(tester, hint: null);
    expect(field, findsNothing);
    expect(find.text('Paste'), findsOneWidget);
    controller.text = 'not an address';
    await tester.pump();
    expect(field, findsOneWidget, reason: 'to see and correct it');
  });

  testWidgets('at the largest text size every button is whole', (tester) async {
    await pump(tester, textScale: 3);
    expect(tester.takeException(), isNull);
    for (final button in ['Paste', 'Scan', 'Contacts']) {
      expect(tester.getSize(find.text(button)).width, lessThan(358));
      expect(tester.getRect(find.text(button)).right, lessThan(390));
    }
  });

  testWidgets('the buttons go under each other where a word would break', (tester) async {
    double top(String button) => tester.getTopLeft(find.text(button)).dy;
    // The test font is a third wider than the app's, so this is a tablet's room.
    Future<void> at(double width, double textScale) async {
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: MediaQueryData(textScaler: TextScaler.linear(textScale)),
            child: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: width,
                  child: SendToCard(
                    labels: _labels(),
                    controller: controller,
                    isAddress: (_) => false,
                    coinSymbol: 'XMR',
                    iconAsset: '',
                    error: '',
                    onPaste: () {},
                    onScan: () {},
                    onPickContact: () {},
                    onClear: () {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    await at(560, 1);
    expect(top('Contacts'), top('Paste'));
    for (final (width, scale) in [(560.0, 1.3), (400.0, 1.0)]) {
      await at(width, scale);
      expect(top('Scan'), greaterThan(top('Paste')));
      expect(top('Contacts'), greaterThan(top('Scan')));
      final text = tester.renderObject<RenderParagraph>(find.text('Contacts'));
      expect(text.size.height, lessThan(13.5 * 1.3 * scale * 1.5), reason: 'on one line');
    }
  });
}
