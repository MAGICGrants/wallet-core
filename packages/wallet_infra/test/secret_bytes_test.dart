import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_infra/wallet_infra.dart';

void main() {
  test('base64 as bytes is what dart:convert writes and reads, at every padding', () {
    final random = Random(7);
    for (var length = 0; length <= 100; length++) {
      final data = Uint8List.fromList(List.generate(length, (_) => random.nextInt(256)));
      final text = base64EncodeToBytes(data);
      expect(ascii.decode(text), base64.encode(data), reason: 'length $length');
      expect(base64DecodeFromBytes(text), data, reason: 'length $length');
      expect(base64DecodeFromBytes(ascii.encode(base64Url.encode(data))), data);
    }
  });

  test('malformed base64 is refused', () {
    for (final bad in ['abc', 'ab=c', 'a===', 'ab!d', 'ab c']) {
      expect(() => base64DecodeFromBytes(ascii.encode(bad)), throwsFormatException, reason: bad);
    }
  });

  test('wipeBytes zeroes a buffer in place', () {
    final bytes = Uint8List.fromList([1, 2, 3]);
    wipeBytes(bytes);
    expect(bytes, [0, 0, 0]);
  });
}
