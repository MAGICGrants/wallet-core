import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

const _libName = 'monero_oxide_ffi';

/// An error the Rust backend reported for a call (not a wallet's own error
/// string, which the `MoneroBackend` contract has methods return as data).
class OxideException implements Exception {
  OxideException(this.message, {this.kind = ''});

  final String message;

  /// What kind of failure it was, for a call that has no wallet to ask
  /// (`wallet.error_kind`): a `WalletFileProblem`'s word, or empty when the
  /// native side gave none.
  final String kind;

  @override
  String toString() => 'OxideException: $message';
}

typedef _Pbkdf2Native = Int32 Function(
  Pointer<Uint8>,
  Size,
  Pointer<Uint8>,
  Size,
  Uint32,
  Pointer<Uint8>,
  Size,
);
typedef _Pbkdf2Dart = int Function(
  Pointer<Uint8>,
  int,
  Pointer<Uint8>,
  int,
  int,
  Pointer<Uint8>,
  int,
);

typedef _PolyseedKeyNative = Int32 Function(Pointer<Uint8>, Size, Pointer<Uint8>);
typedef _PolyseedKeyDart = int Function(Pointer<Uint8>, int, Pointer<Uint8>);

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

/// The native surface: one JSON request in, one JSON answer out; change
/// notices; and the two that write a key, PBKDF2 and a polyseed's.
abstract final class OxideFfi {
  /// Calls [method] on this isolate. Blocks while the native side works (a
  /// network round trip, a wallet file's key derivation), so never from the
  /// UI isolate; [call] wraps it in `Isolate.run`.
  static Object? callSync(String method, Map<String, Object?> params) {
    final lib = _load();
    final call = lib.lookupFunction<_CallNative, _CallNative>('moxw_call');
    final free = lib.lookupFunction<_FreeNative, _FreeDart>('moxw_free');

    // Requests can hold a password or a seed, answers a seed or a key. The
    // caller's strings and the value returned cannot be wiped, but no other
    // copy is made in Dart: the request is written straight into native
    // memory (not `jsonEncode`, then `toNativeUtf8`, each a copy), and the
    // answer parsed straight from it (not `toDartString`, then `jsonDecode`).
    final (request, size) = nativeJson({'method': method, 'params': params});
    try {
      final answer = call(request.cast());
      try {
        return answerValue(answer);
      } finally {
        // The native side wipes the answer before freeing it.
        free(answer);
      }
    } finally {
      request.asTypedList(size).fillRange(0, size, 0);
      malloc.free(request);
    }
  }

  static Future<Object?> call(String method, Map<String, Object?> params) =>
      Isolate.run(() => callSync(method, params));

  /// PBKDF2-HMAC-SHA256 into [out]. Blocks until done; see [OxidePbkdf2],
  /// which runs it in an isolate of its own.
  static void pbkdf2Sync({
    required Pointer<Uint8> password,
    required int passwordLength,
    required Pointer<Uint8> salt,
    required int saltLength,
    required int iterations,
    required Pointer<Uint8> out,
    required int length,
  }) {
    final derive = _load().lookupFunction<_Pbkdf2Native, _Pbkdf2Dart>('moxw_pbkdf2_sha256');
    final status = derive(password, passwordLength, salt, saltLength, iterations, out, length);
    if (status != 0) throw OxideException('PBKDF2 failed ($status)');
  }

  /// A polyseed's 64-byte key into [out]; false when [phrase] is not one.
  /// Blocks for its 10,000 rounds of PBKDF2.
  static bool polyseedKeySync(Pointer<Uint8> phrase, int length, Pointer<Uint8> out) {
    final key = _load().lookupFunction<_PolyseedKeyNative, _PolyseedKeyDart>('moxw_polyseed_key');
    return key(phrase, length, out) == 0;
  }

  static StreamController<int>? _changes;

  /// Handles of wallets whose balance, history, heights or connection state
  /// changed, posted by the native side as it happens: a push from the
  /// light-wallet feed, the end of a sync. Lets a wallet read itself then
  /// instead of waiting for its next timer.
  ///
  /// The first use in an isolate opens a [ReceivePort] there and registers it
  /// with the native side (`moxw_set_notify_port`); it stays open for the
  /// isolate's life. Empty where the library cannot be loaded (a host test).
  static Stream<int> get walletChanges {
    final existing = _changes;
    if (existing != null) return existing.stream;
    final controller = StreamController<int>.broadcast();
    _changes = controller;
    try {
      final setPort = _load().lookupFunction<_SetNotifyNative, _SetNotifyDart>(
        'moxw_set_notify_port',
      );
      final port = ReceivePort('monero-oxide wallet changes');
      port.listen((message) {
        if (message is int) controller.add(message);
      });
      setPort(NativeApi.postCObject.cast(), port.sendPort.nativePort);
    } on Object {
      // No native library here: nothing will ever be posted.
    }
    return controller.stream;
  }
}

/// The value of an answer (`{"ok": value}`), parsed from its native bytes:
/// one Dart string for each string in it, none for the whole answer. Throws
/// [OxideException] for `{"err": message}`, which may have a `"kind"` too.
@visibleForTesting
Object? answerValue(Pointer<Utf8> answer) {
  final bytes = answer.cast<Uint8>().asTypedList(answer.length);
  final decoded =
      const Utf8Decoder().fuse(const JsonDecoder()).convert(bytes) as Map<String, Object?>;
  if (decoded.containsKey('err')) {
    throw OxideException(decoded['err'] as String, kind: decoded['kind'] as String? ?? '');
  }
  return decoded['ok'];
}

/// [value] as UTF-8 JSON with a NUL after it, in native memory allocated with
/// `malloc` at its exact size (returned with it): what `jsonEncode(value)
/// .toNativeUtf8()` gives, but with no Dart string or buffer of it made on the
/// way, so nothing in it is left behind in Dart's heap. For null, booleans,
/// numbers, strings, lists and maps with string keys.
@visibleForTesting
(Pointer<Uint8>, int) nativeJson(Object? value) {
  final count = _JsonWriter(null)..value(value);
  final size = count.at + 1;
  final memory = malloc<Uint8>(size);
  final writer = _JsonWriter(memory.asTypedList(size))..value(value);
  assert(writer.at == size - 1, 'the same value counted to another length');
  writer.out![size - 1] = 0;
  return (memory, size);
}

/// Writes JSON into [out], or with no [out] only counts its bytes.
class _JsonWriter {
  _JsonWriter(this.out);

  final Uint8List? out;
  var at = 0;

  static const _hex = '0123456789abcdef';

  void byte(int b) {
    out?[at] = b;
    at++;
  }

  void ascii(String text) {
    for (var i = 0; i < text.length; i++) {
      byte(text.codeUnitAt(i));
    }
  }

  void value(Object? value) {
    switch (value) {
      case null:
        ascii('null');
      case bool():
        ascii(value ? 'true' : 'false');
      case num():
        // Not secret, and `jsonEncode` already writes numbers as JSON wants.
        ascii(jsonEncode(value));
      case String():
        string(value);
      case List<Object?>():
        byte(0x5B);
        for (final (i, item) in value.indexed) {
          if (i > 0) byte(0x2C);
          this.value(item);
        }
        byte(0x5D);
      case Map<String, Object?>():
        byte(0x7B);
        for (final (i, entry) in value.entries.indexed) {
          if (i > 0) byte(0x2C);
          string(entry.key);
          byte(0x3A);
          this.value(entry.value);
        }
        byte(0x7D);
      default:
        throw JsonUnsupportedObjectError(value);
    }
  }

  /// A JSON string, its characters as UTF-8 (a lone surrogate as U+FFFD, as
  /// `utf8.encode` writes one).
  void string(String s) {
    byte(0x22);
    for (var i = 0; i < s.length; i++) {
      var c = s.codeUnitAt(i);
      if (c == 0x22 || c == 0x5C) {
        byte(0x5C);
        byte(c);
      } else if (c < 0x20) {
        ascii(r'\u00');
        byte(_hex.codeUnitAt(c >> 4));
        byte(_hex.codeUnitAt(c & 0xF));
      } else if (c < 0x80) {
        byte(c);
      } else if (c < 0x800) {
        byte(0xC0 | c >> 6);
        byte(0x80 | c & 0x3F);
      } else if (c >= 0xD800 &&
          c <= 0xDBFF &&
          i + 1 < s.length &&
          s.codeUnitAt(i + 1) & 0xFC00 == 0xDC00) {
        final point = 0x10000 + (c - 0xD800 << 10) + (s.codeUnitAt(++i) - 0xDC00);
        byte(0xF0 | point >> 18);
        byte(0x80 | point >> 12 & 0x3F);
        byte(0x80 | point >> 6 & 0x3F);
        byte(0x80 | point & 0x3F);
      } else {
        if (c >= 0xD800 && c <= 0xDFFF) c = 0xFFFD;
        byte(0xE0 | c >> 12);
        byte(0x80 | c >> 6 & 0x3F);
        byte(0x80 | c & 0x3F);
      }
    }
    byte(0x22);
  }
}

typedef _SetNotifyNative = Void Function(Pointer<Void> post, Int64 port);
typedef _SetNotifyDart = void Function(Pointer<Void> post, int port);
