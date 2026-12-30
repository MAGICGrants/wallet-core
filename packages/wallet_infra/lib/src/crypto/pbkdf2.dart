import 'dart:convert';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

/// PBKDF2-HMAC-SHA256, behind an interface.
///
/// The round counts [WalletFileCrypto] uses need native code, and this package
/// has none of its own. So the app installs the backend
/// (`WalletFileCrypto.kdf = const OxidePbkdf2()`, from `wallet_monero_oxide`,
/// whose Rust library both apps already carry), and unit tests substitute
/// [PointyCastlePbkdf2] (pure Dart, far too slow for production rounds but fine
/// at test rounds), so that the single most security-critical primitive in this
/// repo is not covered only where a native library was built.
///
/// The substitution is only safe because the two are proven byte-identical:
/// `test/pbkdf2_test.dart` here and `test/oxide_pbkdf2_test.dart` there check
/// them against the same published vectors, and the latter against each other.
abstract class Pbkdf2Kdf {
  const Pbkdf2Kdf();

  Future<Uint8List> derive({
    required String password,
    required Uint8List salt,
    required int iterations,
    required int keyLengthBytes,
  });
}

/// Pure Dart. No native dependency, so it runs anywhere `dart test` runs.
///
/// Do not use in production: at the desktop count of 600k rounds this takes
/// seconds, not milliseconds.
class PointyCastlePbkdf2 extends Pbkdf2Kdf {
  const PointyCastlePbkdf2();

  @override
  Future<Uint8List> derive({
    required String password,
    required Uint8List salt,
    required int iterations,
    required int keyLengthBytes,
  }) async {
    final derivator = PBKDF2KeyDerivator(HMac(SHA256Digest(), 64))
      ..init(Pbkdf2Parameters(salt, iterations, keyLengthBytes));
    final bytes = utf8.encode(password);
    try {
      return derivator.process(bytes);
    } finally {
      bytes.fillRange(0, bytes.length, 0);
    }
  }
}

// `FastTestPbkdf2` lives in `package:wallet_infra/testing.dart`. It clamps the
// round count, so it is kept out of the import an application reaches for.
