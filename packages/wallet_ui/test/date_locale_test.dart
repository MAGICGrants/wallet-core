import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_ui/wallet_ui.dart';

/// Dates name their month in the app's language, and in English where that
/// language's months are not loaded, rather than fail.
void main() {
  Future<String> shown(WidgetTester tester, Locale locale, {required bool loaded}) async {
    await tester.pumpWidget(
      Localizations(
        locale: locale,
        delegates: loaded
            ? GlobalMaterialLocalizations.delegates
            : const [DefaultWidgetsLocalizations.delegate],
        child: Builder(
          builder: (context) => Text(
            formatDate(DateTime(2026, 12, 7), locale: dateLocaleOf(context)),
            textDirection: TextDirection.ltr,
          ),
        ),
      ),
    );
    await tester.pump();
    return tester.widget<Text>(find.byType(Text)).data!;
  }

  testWidgets('without the months loaded it is English', (tester) async {
    expect(await shown(tester, const Locale('pt'), loaded: false), '7 Dec 2026');
  });

  testWidgets('with them it is the language in use', (tester) async {
    expect(await shown(tester, const Locale('pt'), loaded: true), '7 dez. 2026');
    expect(await shown(tester, const Locale('en'), loaded: true), '7 Dec 2026');
  });
}
