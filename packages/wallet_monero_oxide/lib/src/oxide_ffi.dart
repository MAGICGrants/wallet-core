import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';

const _libName = 'monero_oxide_ffi';

/// An error the Rust backend reported for a call (not a wallet's own error
/// string, which the `MoneroBackend` contract has methods return as data).
class OxideException implements Exception {
  OxideException(this.message);

  final String message;

  @override
  String toString() => 'OxideException: $message';
}

DynamicLibrary _load() {
  if (Platform.isAndroid || Platform.isLinux) {
    return DynamicLibrary.open('lib$_libName.so');
  } else if (Platform.isIOS || Platform.isMacOS) {
    // Linked into the app binary by the podspec (`-force_load`), as
    // wallet_openalias does; a test on the host may point at a dylib instead.
    final override = Platform.environment['MONERO_OXIDE_LIBRARY'];
    if (override != null && override.isNotEmpty) return DynamicLibrary.open(override);
    return DynamicLibrary.process();
  } else if (Platform.isWindows) {
    return DynamicLibrary.open('$_libName.dll');
  }
  throw UnsupportedError('${Platform.operatingSystem} is not supported');
}

typedef _CallNative = Pointer<Utf8> Function(Pointer<Utf8>);
typedef _FreeNative = Void Function(Pointer<Utf8>);
typedef _FreeDart = void Function(Pointer<Utf8>);

/// The whole native surface: one JSON request in, one JSON answer out.
abstract final class OxideFfi {
  /// Calls [method] on this isolate. Blocks while the native side works (a
  /// network round trip, a wallet file's key derivation), so never from the
  /// UI isolate; [call] wraps it in `Isolate.run`.
  static Object? callSync(String method, Map<String, Object?> params) {
    final lib = _load();
    final call = lib.lookupFunction<_CallNative, _CallNative>('moxw_call');
    final free = lib.lookupFunction<_FreeNative, _FreeDart>('moxw_free');

    final request = jsonEncode({'method': method, 'params': params}).toNativeUtf8();
    try {
      final answer = call(request);
      try {
        final decoded = jsonDecode(answer.toDartString()) as Map<String, Object?>;
        if (decoded.containsKey('err')) throw OxideException(decoded['err'] as String);
        return decoded['ok'];
      } finally {
        // The native side wipes the answer before freeing it: answers can hold
        // keys and seeds.
        free(answer);
      }
    } finally {
      // Requests can hold a password or a seed. Dart's own copies of those
      // strings cannot be wiped, but this native one can.
      request.cast<Uint8>().asTypedList(request.length).fillRange(0, request.length, 0);
      malloc.free(request);
    }
  }

  static Future<Object?> call(String method, Map<String, Object?> params) =>
      Isolate.run(() => callSync(method, params));
}
