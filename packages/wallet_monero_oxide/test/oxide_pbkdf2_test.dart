import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_infra/wallet_infra.dart';
import 'package:wallet_monero_oxide/wallet_monero_oxide.dart';

/// Covers the *production* KDF backend, [OxidePbkdf2], in the Rust library.
/// The library is loaded once, from where a host build is
/// (`cargo build --release` in `rust/`):
///
///   - macOS: `MONERO_OXIDE_LIBRARY=<path>/libmonero_oxide_ffi.dylib`
///   - Linux: `LD_LIBRARY_PATH=<directory of libmonero_oxide_ffi.so>`
///
///   - library available          -> run the assertions
///   - unavailable, env unset     -> skip with an actionable message
///   - unavailable, REQUIRE_NATIVE_CRYPTO=1 -> **fail**
///
/// That last case is the point. This file is what makes substituting
/// [PointyCastlePbkdf2] in the unit tier legitimate; if it silently skipped in
/// CI, the fast tests would be proving something about a backend we do not
/// ship.
const _vectors = [
  (
    password: 'password',
    salt: 'salt',
    iterations: 1,
    length: 32,
    expected: '120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b',
  ),
  (
    password: 'password',
    salt: 'salt',
    iterations: 4096,
    length: 32,
    expected: 'c5e478d59288c841aa530db6845c4c8d962893a001ce4e11a4963873aa98134a',
  ),
  (
    password: 'passwordPASSWORDpassword',
    salt: 'saltSALTsaltSALTsaltSALTsaltSALTsalt',
    iterations: 4096,
    length: 40,
    expected:
        '348c89dbcbd32b2f32d814b8116e84cf2b17347ebc1800181c4e2a1fb8dd53e1'
        'c635518c7dac47e9',
  ),
];

/// Files written by the releases before this backend, whose PBKDF2 was
/// BoringSSL's (`package:webcrypto` 0.6.2), at the two counts in use. Made up
/// for this test; if one stops opening, so do users' wallets.
const _webcryptoFiles = [
  (
    password: 'correct horse battery staple',
    iterations: WalletFileCrypto.generatedPasswordIterations,
    blob:
        'U0tMVwEAAYagjTaCmEKbpONyt6p0R+yej+bP7IALNRqXigLDKYODjasI9EeGe515a8emOkCnF8eDxLx4rl6v'
        'UbmBLJooUfFoDbY1ZyhcEq4E9gDg6LsUido8wZ5cK4eVvPmTno3/vjN5',
  ),
  (
    password: 'пароль 🦄',
    iterations: WalletFileCrypto.typedPasswordIterations,
    blob:
        'U0tMVwEACSfAJvabiCQsOlh2lcM4sdtxskAk90NnMCig8oTibNUAKLdZmkB4JPzLwOeCUkZeizSboA1pCYw+'
        '+pQpScLmmhk/FREDcFUcOxcxE/X08F+3ZqeWNf+K17rmCc5l0cfaV5kB',
  ),
];

String _hex(Uint8List b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

Future<Uint8List> _derive(Pbkdf2Kdf kdf, String password, List<int> salt, int c, int length) =>
    kdf.derive(
      password: password,
      salt: Uint8List.fromList(salt),
      iterations: c,
      keyLengthBytes: length,
    );

bool get _required => Platform.environment['REQUIRE_NATIVE_CRYPTO'] == '1';

void main() {
  const kdf = OxidePbkdf2();
  Object? unavailable;

  setUpAll(() async {
    try {
      await _derive(kdf, 'probe', Uint8List(16), 1, 32);
    } catch (e) {
      unavailable = e;
    }
  });

  /// [body], unless there is no library to run it on.
  void native(String description, Future<void> Function() body) {
    test(description, () async {
      if (unavailable == null) return body();
      if (_required) fail('REQUIRE_NATIVE_CRYPTO=1 but the Rust library is missing: $unavailable');
      markTestSkipped('needs a host build of the Rust library (see the top of this file)');
    });
  }

  group('OxidePbkdf2', () {
    for (final v in _vectors) {
      native('matches the vector for c=${v.iterations}, dkLen=${v.length}', () async {
        final key = await _derive(kdf, v.password, utf8.encode(v.salt), v.iterations, v.length);
        expect(_hex(key), v.expected);
      });
    }

    native('agrees byte-for-byte with PointyCastlePbkdf2', () async {
      // Either side of SHA-256's 64-byte block, where HMAC starts hashing the
      // password first; a NUL, which must not end it; and a lone surrogate.
      final passwords = ['', 'a\u0000b', 'naïve 日本語 🦄', 'x' * 64, 'x' * 65, 'a\uD800b'];
      for (final password in passwords) {
        for (final salt in [<int>[], utf8.encode('salt'), List.filled(100, 7)]) {
          for (final (c, length) in [(1, 32), (3, 100), (50, 20)]) {
            expect(
              _hex(await _derive(kdf, password, salt, c, length)),
              _hex(await _derive(const PointyCastlePbkdf2(), password, salt, c, length)),
              reason: '${jsonEncode(password)}, ${salt.length}-byte salt, c=$c, dkLen=$length',
            );
          }
        }
      }
    });

    native('leaves the calling isolate free while it derives', () async {
      var ticks = 0;
      final timer = Timer.periodic(const Duration(milliseconds: 1), (_) => ticks++);
      await _derive(kdf, 'pw', Uint8List(32), 3000000, 32);
      timer.cancel();
      expect(ticks, greaterThan(5));
    });

    test('refuses counts a uint32 cannot hold, before the library sees them', () {
      for (final c in [0, -1, 0x100000001]) {
        expect(_derive(kdf, 'pw', Uint8List(32), c, 32), throwsRangeError, reason: '$c');
      }
    });
  });

  group('WalletFileCrypto on the production KDF', () {
    setUpAll(() => WalletFileCrypto.kdf = kdf);
    tearDownAll(() => WalletFileCrypto.kdf = null);

    // The unit tier always runs at 1000 rounds against pointycastle. These are
    // the only place the shipped configuration is exercised end to end.
    native('round-trips at the real platform iteration count', () async {
      const secret = '{"v":2,"format":"polyseed","mnemonic":"not a real seed"}';
      final blob = await WalletFileCrypto.encryptToBase64(secret, 'pw');
      expect(await WalletFileCrypto.decryptFromBase64(blob, 'pw'), secret);
      await expectLater(WalletFileCrypto.decryptFromBase64(blob, 'pW'), throwsFormatException);
    });

    for (final file in _webcryptoFiles) {
      native('opens a file made with webcrypto at ${file.iterations} rounds', () async {
        expect(
          await WalletFileCrypto.decryptFromBase64(file.blob, file.password),
          '{"v":3,"note":"made with webcrypto"}',
        );
      });
    }
  });
}
