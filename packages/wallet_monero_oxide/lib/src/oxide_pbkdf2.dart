import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:wallet_infra/wallet_infra.dart' show Pbkdf2Kdf;

import 'oxide_ffi.dart';

/// The production PBKDF2 for wallet_infra's `WalletFileCrypto`, in the Rust
/// library (`rust/src/kdf.rs`).
///
/// Derives in an isolate of its own, so a caller on the UI isolate (saving the
/// seed, changing the password) does not stop the screen for it. Const and
/// field-free, so it also crosses the `Isolate.run` the stores decrypt in.
class OxidePbkdf2 extends Pbkdf2Kdf {
  const OxidePbkdf2();

  @override
  Future<Uint8List> derive({
    required String password,
    required Uint8List salt,
    required int iterations,
    required int keyLengthBytes,
  }) async {
    // A larger count would wrap to a smaller one on its way through a uint32.
    RangeError.checkValueInInterval(iterations, 1, 0xFFFFFFFF, 'iterations');
    RangeError.checkNotNegative(keyLengthBytes, 'keyLengthBytes');

    // One block for all three, wiped whole: password, salt, key.
    final bytes = utf8.encode(password);
    final (passwordLength, saltLength) = (bytes.length, salt.length);
    final size = passwordLength + saltLength + keyLengthBytes;
    final memory = calloc<Uint8>(size + 1);
    final block = memory.asTypedList(size);
    try {
      block.setAll(0, bytes);
      bytes.fillRange(0, passwordLength, 0);
      block.setAll(passwordLength, salt);
      await _deriveIn(memory, passwordLength, saltLength, iterations, keyLengthBytes);
      return Uint8List.fromList(Uint8List.sublistView(block, passwordLength + saltLength));
    } finally {
      block.fillRange(0, size, 0);
      calloc.free(memory);
    }
  }
}

/// A function of its own so that the closure sent to the isolate holds the
/// block's address and lengths, and not the password.
Future<void> _deriveIn(
  Pointer<Uint8> memory,
  int passwordLength,
  int saltLength,
  int iterations,
  int length,
) => Isolate.run(
  () => OxideFfi.pbkdf2Sync(
    password: memory,
    passwordLength: passwordLength,
    salt: memory + passwordLength,
    saltLength: saltLength,
    iterations: iterations,
    out: memory + passwordLength + saltLength,
    length: length,
  ),
  debugName: 'PBKDF2',
);
