import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_domain/testing.dart';
import 'package:wallet_domain/wallet_domain.dart';

/// Standard BIP39 all-zeros entropy vectors. Public test vectors with no value;
/// never put a seed with mainnet funds in a fixture.
const _bip39Twelve =
    'abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon abandon abandon about';

/// 15 words is what `SeedPolicy.spice` generates, so it is the length real
/// users hold, and the one a 12/24-only vector set would miss.
const _bip39Fifteen =
    'abandon abandon abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon abandon abandon abandon address';
const _bip39TwentyFour =
    'abandon abandon abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon abandon abandon abandon abandon art';

/// 25 words from the Monero legacy English list. Word count is what the legacy
/// branch keys on; the backend's own word-list check rejects a bad checksum.
const _legacyTwentyFive =
    'sequence atlas unveil summon pebbles tuesday beer rudely snake rockets '
    'different fuselage woven tagged bested dented pastry unusual sober '
    'hidden ritual older okay dolphin okay';

String _freshPolyseed() => MoneroSeedCodec.current.newPolyseed();

void main() {
  setUpAll(() => MoneroSeedCodec.current = const RecordedSeedCodec());
  tearDownAll(() => MoneroSeedCodec.current = null);

  group('SeedSource.detect', () {
    test('classifies a polyseed', () {
      final seed = SeedSource.detect(_freshPolyseed());
      expect(seed, isA<PolyseedSeed>());
      expect(seed!.format, SeedFormat.polyseed);
    });

    test('classifies BIP39 at 12, 15 and 24 words', () {
      // BIP39 also permits 18 and 21; those are valid and would classify the
      // same way, but neither app generates them so no vector is pinned.
      expect(SeedSource.detect(_bip39Twelve)!.format, SeedFormat.bip39);
      expect(SeedSource.detect(_bip39Fifteen)!.format, SeedFormat.bip39);
      expect(SeedSource.detect(_bip39TwentyFour)!.format, SeedFormat.bip39);
    });

    test('a 15-word BIP39 seed is never mistaken for a polyseed', () {
      // Polyseed is exactly 16 words and BIP39 has no 16-word length, so they
      // cannot collide, but 15 sits right next to it, and Spice generates 15,
      // so the boundary is worth pinning rather than assuming.
      final seed = SeedSource.detect(_bip39Fifteen);
      expect(seed, isA<Bip39Seed>());
      expect(seed!.mnemonic.split(' '), hasLength(15));
    });

    test('classifies a 25-word Monero legacy seed', () {
      final seed = SeedSource.detect(_legacyTwentyFive);
      expect(seed, isA<MoneroLegacySeed>());
      expect(seed!.format, SeedFormat.moneroLegacy);
    });

    test('normalizes surrounding and repeated whitespace', () {
      final seed = SeedSource.detect('  $_bip39Twelve  '.replaceAll(' ', '   '));
      expect(seed?.format, SeedFormat.bip39);
      expect(seed!.mnemonic, _bip39Twelve);
    });

    test('returns null for input that matches no encoding', () {
      expect(SeedSource.detect(''), isNull);
      expect(SeedSource.detect('   '), isNull);
      expect(SeedSource.detect('not a mnemonic at all'), isNull);
      // Valid BIP39 words, wrong checksum, and not a legacy word count.
      expect(SeedSource.detect('abandon abandon abandon'), isNull);
    });

    test('polyseed birthday decodes as a plausible date', () {
      // Regression guard: a polyseed's birthday is Unix *seconds*. Read as
      // millis, it puts every restore in 1970 and silently rescans the whole
      // chain.
      final seed = SeedSource.detect(_freshPolyseed()) as PolyseedSeed;
      final birthday = seed.birthday;
      expect(birthday.year, greaterThanOrEqualTo(2021));
      expect(birthday.isAfter(DateTime(2014, 4, 18)), isTrue);
      expect(birthday.isBefore(DateTime.now().add(const Duration(days: 2))), isTrue);
    });

    test('a detected seed round-trips its mnemonic unchanged', () {
      final phrase = _freshPolyseed();
      expect(SeedSource.detect(phrase)!.mnemonic, phrase);
    });

    test('sixteen words the codec does not take are no seed at all', () {
      final words = _freshPolyseed().split(' ');
      expect(SeedSource.detect([words.last, ...words.skip(1)].join(' ')), isNull);
      expect(SeedSource.detect(List.filled(16, 'abandon').join(' ')), isNull);
    });

    test('a polyseed is kept as the codec writes it, not as it was typed', () {
      MoneroSeedCodec.current = const _Shortening();
      addTearDown(() => MoneroSeedCodec.current = const RecordedSeedCodec());
      final seed = SeedSource.detect(List.filled(16, 'aban').join(' '), passphrase: 'offset');
      expect(seed, isA<PolyseedSeed>());
      expect(seed!.mnemonic, List.filled(16, 'abandon').join(' '));
      expect(seed.passphrase, 'offset');
    });

    test('only sixteen words need a codec', () {
      MoneroSeedCodec.current = null;
      addTearDown(() => MoneroSeedCodec.current = const RecordedSeedCodec());
      expect(SeedSource.detect(_bip39Fifteen), isA<Bip39Seed>());
      expect(SeedSource.detect(_legacyTwentyFive), isA<MoneroLegacySeed>());
      expect(SeedSource.detect('not a mnemonic at all'), isNull);
      expect(() => SeedSource.detect(List.filled(16, 'abandon').join(' ')), throwsStateError);
    });
  });
}

/// Takes `aban` for `abandon`, and only that.
class _Shortening extends RecordedSeedCodec {
  const _Shortening();

  @override
  PolyseedInfo? decodePolyseed(String phrase) =>
      (phrase: phrase.replaceAll(RegExp(r'\baban\b'), 'abandon'), birthday: DateTime.utc(2026));
}
