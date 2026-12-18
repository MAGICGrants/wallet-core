import 'dart:typed_data';

/// Zeroes [bytes]: for a buffer that held a secret, once it is no longer
/// needed. Dart's garbage collector may already have copied a buffer it moved,
/// so this is the best a `Uint8List` allows; only native memory can be wiped
/// for certain.
void wipeBytes(List<int> bytes) => bytes.fillRange(0, bytes.length, 0);

const _alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
const _pad = 0x3D; // '='

/// [data] as base64 text (the standard alphabet, padded, as `base64.encode`
/// writes it), in ASCII bytes rather than a `String`, which could not be
/// wiped. For a secret kept as base64 text, such as the FHSE seed's file.
Uint8List base64EncodeToBytes(List<int> data) {
  final out = Uint8List((data.length + 2) ~/ 3 * 4);
  var o = 0;
  for (var i = 0; i < data.length; i += 3) {
    final rest = data.length - i;
    final n = data[i] << 16 | (rest > 1 ? data[i + 1] << 8 : 0) | (rest > 2 ? data[i + 2] : 0);
    out[o++] = _alphabet.codeUnitAt(n >> 18 & 63);
    out[o++] = _alphabet.codeUnitAt(n >> 12 & 63);
    out[o++] = rest > 1 ? _alphabet.codeUnitAt(n >> 6 & 63) : _pad;
    out[o++] = rest > 2 ? _alphabet.codeUnitAt(n & 63) : _pad;
  }
  return out;
}

/// Decodes base64 text given as ASCII bytes (standard or URL-safe alphabet,
/// padded), with no `String` made on the way: the counterpart of
/// [base64EncodeToBytes], and of `base64.encode`'s output.
Uint8List base64DecodeFromBytes(List<int> text) {
  var end = text.length;
  while (end > 0 && text[end - 1] == _pad) {
    end--;
  }
  if (text.length % 4 != 0 || text.length - end > 2) {
    throw const FormatException('Invalid base64 length or padding');
  }
  final out = Uint8List(end * 3 ~/ 4);
  var acc = 0;
  var bits = 0;
  var o = 0;
  for (var i = 0; i < end; i++) {
    acc = acc << 6 | _value(text[i]);
    bits += 6;
    if (bits >= 8) {
      bits -= 8;
      out[o++] = acc >> bits & 0xFF;
    }
    acc &= (1 << bits) - 1;
  }
  return out;
}

int _value(int c) {
  if (c >= 0x41 && c <= 0x5A) return c - 0x41; // A-Z
  if (c >= 0x61 && c <= 0x7A) return c - 0x61 + 26; // a-z
  if (c >= 0x30 && c <= 0x39) return c - 0x30 + 52; // 0-9
  if (c == 0x2B || c == 0x2D) return 62; // + or -
  if (c == 0x2F || c == 0x5F) return 63; // / or _
  throw const FormatException('Invalid base64 character');
}
