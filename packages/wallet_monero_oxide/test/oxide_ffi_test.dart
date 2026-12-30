import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_monero_oxide/src/oxide_ffi.dart';

/// Requests are written straight into native memory rather than through
/// `jsonEncode` and `toNativeUtf8`, which each leave a copy of a password or a
/// seed in Dart's heap. These pin that the native side gets the same request.
void main() {
  String written(Object? value) {
    final (memory, size) = nativeJson(value);
    try {
      final bytes = memory.asTypedList(size);
      expect(bytes.last, 0, reason: 'NUL-terminated');
      return utf8.decode(bytes.sublist(0, size - 1));
    } finally {
      malloc.free(memory);
    }
  }

  test('a request is the JSON jsonEncode writes', () {
    final request = {
      'method': 'wallet.restore_polyseed',
      'params': {
        'manager': 2,
        'mnemonic': 'eagle make win stable gift guide few series obscure envelope oblige',
        'password': r'pa"ss\word',
        'restore_height': 3000000,
        'new_wallet': false,
        'destinations': ['a', 'b'],
        'amounts': ['1', '2'],
        'fee': 2.5,
        'none': null,
        'words': 'naïve 日本語 ünïcödé 🦄',
      },
    };
    expect(written(request), jsonEncode(request));
  });

  test('control characters and lone surrogates are written as valid JSON', () {
    const text = 'tab\there\nnew\u0001\u001f';
    expect(jsonDecode(written({'s': text})), {'s': text});
    // A lone surrogate becomes U+FFFD, as `utf8.encode` (and so
    // `toNativeUtf8`) writes it.
    expect(jsonDecode(written({'s': 'a\uD800b'})), {'s': 'a�b'});
  });

  test('an answer is parsed from its native bytes', () {
    Object? parse(String json) {
      final answer = json.toNativeUtf8();
      try {
        return answerValue(answer);
      } finally {
        malloc.free(answer);
      }
    }

    expect(parse('{"ok":"naïve 日本語 🦄 words"}'), 'naïve 日本語 🦄 words');
    expect(parse('{"ok":[1,"two",{"three":true}]}'), [
      1,
      'two',
      {'three': true},
    ]);
    expect(parse('{"ok":null}'), isNull);
    expect(
      () => parse('{"err":"invalid password"}'),
      throwsA(isA<OxideException>().having((e) => e.message, 'message', 'invalid password')),
    );
    expect(
      () => parse('{"err":"disk full","kind":"io"}'),
      throwsA(isA<OxideException>().having((e) => e.kind, 'kind', 'io')),
    );
  });

  test('values JSON cannot hold are refused', () {
    expect(() => nativeJson({'x': Object()}), throwsA(isA<JsonUnsupportedObjectError>()));
  });

  // Against the real library: set MONERO_OXIDE_LIBRARY to a host build
  // (`cargo build --release`, `rust/target/release/libmonero_oxide_ffi.dylib`).
  final library = Platform.environment['MONERO_OXIDE_LIBRARY'];
  test('a seed sent to the library and read back is the same', () {
    const phrase =
        'eagle make win stable gift guide few series obscure envelope oblige inflict '
        'over proof assault gossip';
    final dir = Directory.systemTemp.createTempSync('oxide_ffi');
    addTearDown(() => dir.deleteSync(recursive: true));
    final manager = OxideFfi.callSync('manager.get', {'kind': 'node'});
    final wallet = OxideFfi.callSync('wallet.restore_polyseed', {
      'manager': manager,
      'path': '${dir.path}/w',
      'password': 'pä"ss\\wörd',
      'mnemonic': phrase,
      'offset': '',
      'network': 2,
      'new_wallet': false,
      'restore_height': 1,
      'replace': false,
    });
    expect(OxideFfi.callSync('wallet.error', {'wallet': wallet}), '');
    expect(OxideFfi.callSync('wallet.polyseed', {'wallet': wallet, 'passphrase': ''}), phrase);
    OxideFfi.callSync('wallet.close', {'wallet': wallet, 'store': true});
    // The password went through as it was typed: the file opens with it.
    final again = OxideFfi.callSync('wallet.open', {
      'manager': manager,
      'path': '${dir.path}/w',
      'password': 'pä"ss\\wörd',
      'network': 2,
    });
    expect(OxideFfi.callSync('wallet.error', {'wallet': again}), '');
    OxideFfi.callSync('wallet.close', {'wallet': again, 'store': false});
  }, skip: library == null ? 'set MONERO_OXIDE_LIBRARY to a host build of the library' : null);
}
