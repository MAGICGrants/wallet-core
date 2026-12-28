import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:wallet_domain/wallet_domain.dart' show MoneroSeedCodec, PolyseedInfo;

import 'oxide_ffi.dart';

/// The production [MoneroSeedCodec], in the Rust library (`rust/src/seed.rs`):
/// the decoder a wallet is then restored with. Const and field-free, so it
/// crosses an `Isolate.run`.
class OxideSeedCodec extends MoneroSeedCodec {
  const OxideSeedCodec();

  @override
  String newPolyseed() => OxideFfi.callSync('seed.new_polyseed', const {})! as String;

  @override
  PolyseedInfo? decodePolyseed(String phrase) {
    final seed = OxideFfi.callSync('seed.decode_polyseed', {'phrase': phrase});
    if (seed is! Map<String, Object?>) return null;
    return (
      phrase: seed['phrase']! as String,
      // Unix seconds, not milliseconds.
      birthday: DateTime.fromMillisecondsSinceEpoch((seed['birthday']! as int) * 1000),
    );
  }

  @override
  bool isLegacyPhrase(String phrase) =>
      OxideFfi.callSync('seed.is_legacy', {'phrase': phrase})! as bool;

  @override
  Uint8List polyseedKey(String phrase) {
    const keyLength = 64;
    // One block for both, wiped whole: the key, then the phrase.
    final bytes = utf8.encode(phrase);
    final size = keyLength + bytes.length;
    final memory = calloc<Uint8>(size);
    final block = memory.asTypedList(size);
    try {
      block.setAll(keyLength, bytes);
      bytes.fillRange(0, bytes.length, 0);
      if (!OxideFfi.polyseedKeySync(memory + keyLength, size - keyLength, memory)) {
        throw const FormatException('Not a polyseed');
      }
      return Uint8List.fromList(Uint8List.sublistView(block, 0, keyLength));
    } finally {
      block.fillRange(0, size, 0);
      calloc.free(memory);
    }
  }

  @override
  String legacyPhrase(Uint8List spendKey) {
    final hex = [for (final b in spendKey) b.toRadixString(16).padLeft(2, '0')].join();
    return OxideFfi.callSync('seed.legacy_phrase', {'spend_key': hex})! as String;
  }
}
