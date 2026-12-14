import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_ui/testing.dart';

/// Commas that start a clause rather than end a list: looked at, and allowed
/// by their exact words, so an edit that turns one into a list is caught.
const _clauses = {
  'securityKeysLegacySeedNote': ['only, not your labels or payment'],
  'unlockBoundToAnotherPc': ['PC, restart the PC and try'],
};

/// Every English ARB file in wallet-core: `packages/*/lib/src/l10n/*_en.arb`.
List<File> _englishArbFiles() => [
  for (final package in Directory('..').listSync().whereType<Directory>())
    if (Directory('${package.path}/lib/src/l10n').existsSync())
      for (final file in Directory('${package.path}/lib/src/l10n').listSync().whereType<File>())
        if (file.path.endsWith('_en.arb')) file,
];

void main() {
  group('serialCommaMisses', () {
    test('finds a list of three with no comma before "and" or "or"', () {
      expect(serialCommaMisses('Ask for your face, fingerprint or passcode again.'), [
        'face, fingerprint or passcode',
      ]);
      expect(serialCommaMisses('Send, confirm and transaction details'), [
        'Send, confirm and transaction',
      ]);
      expect(serialCommaMisses('Red, green, blue and yellow'), ['green, blue and yellow']);
    });

    test('counts a placeholder or a plural block as one word', () {
      expect(serialCommaMisses('Input words {first}, {second} and {third} below.'), ['X, X and X']);
      expect(
        serialCommaMisses(
          '{a, plural, =1{1 payment} other{{a} payments}}, '
          '{b, plural, =1{1 contact} other{{b} contacts}} and {c} backed up',
        ),
        ['X, X and X'],
      );
    });

    test('passes a list with the serial comma, and two items with none', () {
      expect(serialCommaMisses('face, fingerprint, or passcode'), isEmpty);
      expect(serialCommaMisses('{first}, {second}, and {third}'), isEmpty);
      expect(serialCommaMisses('the address and amount'), isEmpty);
      expect(serialCommaMisses('Orbot, or a daemon you run yourself'), isEmpty);
    });
  });

  test("wallet-core's English strings use the serial comma", () {
    final files = _englishArbFiles();
    expect(
      files.map((f) => f.uri.pathSegments.last),
      containsAll(['ui_en.arb', 'fhse_en.arb', 'backup_en.arb']),
      reason: 'run from packages/wallet_ui, as CI does',
    );
    final misses = <String>[];
    for (final file in files) {
      final json = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
      arbSerialCommaMisses(json).forEach((key, found) {
        for (final words in found) {
          if (!(_clauses[key]?.contains(words) ?? false)) {
            misses.add('${file.uri.pathSegments.last} $key: "$words"');
          }
        }
      });
    }
    expect(misses, isEmpty, reason: 'add the comma before the last "and" or "or"');
  });
}
