import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_infra/wallet_infra.dart';

/// Files holding a seed or keys are encrypted from JSON bytes and parsed from
/// the decrypted bytes, with no string of the whole file. These pin that the
/// result is the same file either way, so files written before still open.
void main() {
  const kdf = PointyCastlePbkdf2();
  const iterations = WalletFileCrypto.minAcceptedIterations;
  final json = <String, Object?>{
    'mnemonic': '${'abandon ' * 11}about',
    'text': 'naïve 日本 🦄 "quoted" \\ \n\t\u0001',
    'values': [1, 2.5, -3, true, false, null],
    // Larger than the encoder's 4 KiB buffer, so it is written in several.
    'many': List.generate(2000, (i) => 'entry $i'),
  };

  test('JSON is written as the bytes jsonEncode then utf8.encode give', () {
    expect(WalletFileCrypto.jsonToUtf8Bytes(json), utf8.encode(jsonEncode(json)));
    expect(WalletFileCrypto.jsonToUtf8Bytes(<String, Object?>{}), utf8.encode('{}'));
  });

  test('a JSON file reads back through either path', () async {
    final blob = await WalletFileCrypto.encryptJsonToBase64(
      json,
      'pw',
      iterations: iterations,
      kdf: kdf,
    );
    expect(jsonDecode(await WalletFileCrypto.decryptFromBase64(blob, 'pw', kdf: kdf)), json);

    final older = await WalletFileCrypto.encryptToBase64(
      jsonEncode(json),
      'pw',
      iterations: iterations,
      kdf: kdf,
    );
    expect(await WalletFileCrypto.decryptJsonFromBase64(older, 'pw', kdf: kdf), json);

    await expectLater(
      WalletFileCrypto.decryptJsonFromBase64(blob, 'other', kdf: kdf),
      throwsFormatException,
    );
  });

  test("the caller's own plaintext bytes are left as they were", () async {
    final plain = Uint8List.fromList(utf8.encode('secret'));
    final blob = await WalletFileCrypto.encrypt(plain, 'pw', iterations: iterations, kdf: kdf);
    expect(utf8.decode(plain), 'secret');
    expect(utf8.decode(await WalletFileCrypto.decrypt(blob, 'pw', kdf: kdf)), 'secret');
  });
}
