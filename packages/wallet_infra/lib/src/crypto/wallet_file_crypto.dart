import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

import '../logging.dart';
import 'pbkdf2.dart';
import 'secret_bytes.dart';

/// AES-256-GCM at-rest encryption for wallet files, keyed via PBKDF2-HMAC-SHA256.
///
/// Blob layout: `magic(4) | version(1) | iterations(4) | salt(32) | iv(12) | ct+tag`.
///
/// Used for the seed store and the per-coin wallet cache.
///
/// **Wiping.** The byte buffers made here (the UTF-8 plaintext, the copy the
/// cipher reads, the decrypted bytes) and the derived key are zeroed once
/// used. What cannot be: Dart `String`s (a password, a decrypted text from
/// [decryptFromBase64]); pointycastle's AES round keys and the last block it
/// buffered, which it keeps private and never clears; and copies the garbage
/// collector made by moving a buffer before it was zeroed. Files whose
/// contents are JSON go through [encryptJsonToBase64] and
/// [decryptJsonFromBase64], which make no `String` of the whole plaintext:
/// only its values become strings.
class WalletFileCrypto {
  /// 'SKLW'. Not renamed: test builds have written blobs with it and a change
  /// buys nothing.
  static const _magic = [0x53, 0x4B, 0x4C, 0x57];
  static const _version = 1;
  static const _saltLen = 32;
  static const _ivLen = 12;
  static const _keyLen = 32;
  static const _tagLenBits = 128;

  /// For anything encrypted with a password the user typed: OWASP's count for
  /// PBKDF2-HMAC-SHA256.
  static const typedPasswordIterations = 600000;

  /// For a full-entropy password: generated (128 bits, `genWalletPassword()`)
  /// or derived from the seed (FHSE's 256-bit root). Nobody can guess one, so
  /// iterations defend nothing there and only cost time.
  static const generatedPasswordIterations = 100000;

  /// The count for files encrypted with the wallet password, set by
  /// `WalletManager` from the kind of password it holds. It starts at the
  /// typed count, so anything written before the manager knows errs slow
  /// rather than weak.
  ///
  /// Per isolate, like every static: code that encrypts inside `Isolate.run`
  /// reads it first and passes it in as `iterations`.
  static int walletPasswordIterations = typedPasswordIterations;

  /// Bounds accepted when *reading* a blob's header.
  ///
  /// The header is not covered by the GCM tag (the AAD is empty), so a corrupt
  /// or hostile file can claim any iteration count. Deriving at 2^32-1 would
  /// wedge the app for hours; refusing out-of-range counts turns that into an
  /// immediate error. Tampering is not otherwise exploitable; a wrong count
  /// yields a wrong key and the tag check fails.
  static const minAcceptedIterations = 1000;
  static const maxAcceptedIterations = 10000000;

  /// Smallest on-disk blob that [decrypt] accepts (empty plaintext + GCM tag).
  static const int minBlobLength = 4 + 1 + 4 + 32 + 12 + 16;

  static final _random = Random.secure();

  /// Returns false for empty, truncated, or non-base64 wallet files.
  static bool isValidEncryptedBlobBase64(String base64Blob) {
    final trimmed = base64Blob.trim();
    if (trimmed.isEmpty) return false;
    try {
      return base64.decode(trimmed).length >= minBlobLength;
    } catch (_) {
      return false;
    }
  }

  /// Encrypts [plaintext] with [password], returning a base64 blob.
  ///
  /// [iterations] overrides [walletPasswordIterations]: for a file under some
  /// other password ([typedPasswordIterations] for one the user typed), for
  /// code that encrypts in another isolate, and for tests.
  static Future<String> encryptToBase64(
    String plaintext,
    String password, {
    int? iterations,
    Pbkdf2Kdf? kdf,
  }) async {
    final bytes = utf8.encode(plaintext);
    try {
      return base64.encode(await encrypt(bytes, password, iterations: iterations, kdf: kdf));
    } finally {
      wipeBytes(bytes);
    }
  }

  /// Decrypts a blob previously produced by [encryptToBase64].
  static Future<String> decryptFromBase64(
    String base64Blob,
    String password, {
    Pbkdf2Kdf? kdf,
  }) async {
    final plaintext = await decrypt(base64.decode(base64Blob), password, kdf: kdf);
    try {
      return utf8.decode(plaintext);
    } finally {
      wipeBytes(plaintext);
    }
  }

  /// Encrypts [json] (what `jsonEncode` takes) as UTF-8 JSON, returning a
  /// base64 blob: as `encryptToBase64(jsonEncode(json), ...)`, but written
  /// straight to bytes, wiped once sealed, with no `String` of the whole
  /// plaintext. For files that hold a seed or keys.
  static Future<String> encryptJsonToBase64(
    Object? json,
    String password, {
    int? iterations,
    Pbkdf2Kdf? kdf,
  }) async {
    final bytes = jsonToUtf8Bytes(json);
    try {
      return base64.encode(await encrypt(bytes, password, iterations: iterations, kdf: kdf));
    } finally {
      wipeBytes(bytes);
    }
  }

  /// Decrypts a blob of UTF-8 JSON and parses it from the bytes themselves:
  /// as `jsonDecode(await decryptFromBase64(...))`, but with no `String` of
  /// the whole plaintext, and the decrypted bytes wiped once parsed.
  static Future<Object?> decryptJsonFromBase64(
    String base64Blob,
    String password, {
    Pbkdf2Kdf? kdf,
  }) async {
    final plaintext = await decrypt(base64.decode(base64Blob), password, kdf: kdf);
    try {
      return const Utf8Decoder().fuse(const JsonDecoder()).convert(plaintext);
    } finally {
      wipeBytes(plaintext);
    }
  }

  static Future<Uint8List> encrypt(
    List<int> plaintext,
    String password, {
    int? iterations,
    Pbkdf2Kdf? kdf,
  }) async {
    final rounds = iterations ?? walletPasswordIterations;
    final salt = _randomBytes(_saltLen);
    final iv = _randomBytes(_ivLen);
    final key = await _deriveKey(password, salt, rounds, kdf);
    // The cipher reads a `Uint8List`; a copy made for it is ours to wipe.
    final input = plaintext is Uint8List ? plaintext : Uint8List.fromList(plaintext);
    try {
      final cipher = GCMBlockCipher(AESEngine())
        ..init(true, AEADParameters(KeyParameter(key), _tagLenBits, iv, Uint8List(0)));

      final ciphertext = cipher.process(input);

      final iterationsBytes = Uint8List(4)..buffer.asByteData().setUint32(0, rounds, Endian.big);

      final out = BytesBuilder()
        ..add(_magic)
        ..addByte(_version)
        ..add(iterationsBytes)
        ..add(salt)
        ..add(iv)
        ..add(ciphertext);
      return out.toBytes();
    } finally {
      if (!identical(input, plaintext)) wipeBytes(input);
      wipeBytes(key);
    }
  }

  static Future<Uint8List> decrypt(List<int> blob, String password, {Pbkdf2Kdf? kdf}) async {
    if (blob.length < minBlobLength) {
      throw const FormatException('Wallet blob is too short');
    }

    var offset = 0;
    for (var i = 0; i < _magic.length; i++) {
      if (blob[offset + i] != _magic[i]) {
        throw const FormatException('Wallet blob magic mismatch');
      }
    }
    offset += _magic.length;

    final version = blob[offset++];
    if (version != _version) {
      throw FormatException('Unsupported wallet blob version: $version');
    }

    final iterations = ByteData.sublistView(Uint8List.fromList(blob.sublist(offset, offset + 4)))
        .getUint32(0, Endian.big);
    offset += 4;

    if (iterations < minAcceptedIterations || iterations > maxAcceptedIterations) {
      throw FormatException('Wallet blob iteration count out of range: $iterations');
    }

    final salt = Uint8List.fromList(blob.sublist(offset, offset + _saltLen));
    offset += _saltLen;
    final iv = Uint8List.fromList(blob.sublist(offset, offset + _ivLen));
    offset += _ivLen;
    final ciphertext = Uint8List.fromList(blob.sublist(offset));

    final key = await _deriveKey(password, salt, iterations, kdf);
    try {
      final cipher = GCMBlockCipher(AESEngine())
        ..init(false, AEADParameters(KeyParameter(key), _tagLenBits, iv, Uint8List(0)));
      return cipher.process(ciphertext);
    } on InvalidCipherTextException {
      throw const FormatException('Wallet decryption failed (wrong password or corrupt file)');
    } finally {
      wipeBytes(key);
    }
  }

  /// Key derivation backend. The app sets it once in every isolate that has an
  /// entry point of its own (`installWalletCore`), before any wallet file is
  /// touched; unit tests set a pure-Dart one.
  ///
  /// Read before it is set, it throws, here and not where a key is derived: the
  /// stores take a failed decrypt for a wrong password or a damaged file, and
  /// a cache that does not open is replaced.
  static Pbkdf2Kdf get kdf =>
      _kdf ??
      (throw StateError('WalletFileCrypto.kdf is not set: this isolate never installed one'));
  static set kdf(Pbkdf2Kdf? value) => _kdf = value;
  static Pbkdf2Kdf? _kdf;

  static var _derivationsTimed = false;

  /// Logs how long one key derivation takes on this device at each count, so
  /// the counts can be chosen from real numbers. Once per process, only with
  /// logging on, and off the UI thread. The times include starting an
  /// isolate, a few milliseconds.
  static Future<void> logDerivationTimes() async {
    if (_derivationsTimed || !await WalletLog.isLoggingOn()) return;
    _derivationsTimed = true;
    final backend = kdf;
    for (final iterations in [generatedPasswordIterations, typedPasswordIterations]) {
      final watch = Stopwatch()..start();
      await Isolate.run(
        () => backend.derive(
          password: 'timing',
          salt: Uint8List(_saltLen),
          iterations: iterations,
          keyLengthBytes: _keyLen,
        ),
      );
      await log(
        LogLevel.info,
        '[WalletFileCrypto] PBKDF2 at $iterations iterations: ${watch.elapsedMilliseconds} ms',
      );
    }
    await log(
      LogLevel.info,
      '[WalletFileCrypto] wallet files use $walletPasswordIterations iterations',
    );
  }

  /// [override] wins over the static [kdf].
  ///
  /// This exists because **static state does not cross an isolate boundary**.
  /// `SeedStore` and `WalletCacheStore` decrypt inside `Isolate.run` to keep
  /// 600k PBKDF2 rounds off the UI thread, and the spawned isolate gets a fresh
  /// copy of this class with [kdf] unset. Callers that cross an isolate must
  /// capture `WalletFileCrypto.kdf` outside and pass it in; the backends are
  /// const and field-free, so they send cheaply.
  static Future<Uint8List> _deriveKey(
    String password,
    Uint8List salt,
    int iterations,
    Pbkdf2Kdf? override,
  ) => (override ?? kdf).derive(
    password: password,
    salt: salt,
    iterations: iterations,
    keyLengthBytes: _keyLen,
  );

  /// [json] as UTF-8 JSON bytes, as `utf8.encode(jsonEncode(json))` gives,
  /// with no `String` made on the way. The encoder writes into buffers of its
  /// own, which are joined into one and then wiped.
  static Uint8List jsonToUtf8Bytes(Object? json) {
    final sink = _ChunkSink();
    JsonUtf8Encoder(null, null, 4096).startChunkedConversion(sink)
      ..add(json)
      ..close();
    return sink.take();
  }

  static Uint8List _randomBytes(int length) {
    final out = Uint8List(length);
    for (var i = 0; i < length; i++) {
      out[i] = _random.nextInt(256);
    }
    return out;
  }
}

/// Collects the encoder's buffers (it starts a new one each time one fills,
/// so none is written again after it is handed over), then joins them and
/// wipes each.
class _ChunkSink extends ByteConversionSinkBase {
  final _chunks = <Uint8List>[];
  var _length = 0;

  @override
  void add(List<int> chunk) => addSlice(chunk, 0, chunk.length, false);

  @override
  void addSlice(List<int> chunk, int start, int end, bool isLast) {
    if (end <= start) return;
    _chunks.add(
      chunk is Uint8List
          ? Uint8List.sublistView(chunk, start, end)
          : Uint8List.fromList(chunk.sublist(start, end)),
    );
    _length += end - start;
  }

  @override
  void close() {}

  Uint8List take() {
    final out = Uint8List(_length);
    var at = 0;
    for (final chunk in _chunks) {
      out.setRange(at, at + chunk.length, chunk);
      at += chunk.length;
      wipeBytes(chunk);
    }
    _chunks.clear();
    return out;
  }
}
