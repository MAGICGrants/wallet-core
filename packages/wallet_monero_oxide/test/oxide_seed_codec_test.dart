import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:wallet_domain/testing.dart';
import 'package:wallet_monero_oxide/wallet_monero_oxide.dart';

/// Covers the *production* seed codec, [OxideSeedCodec], in the Rust library,
/// and holds [RecordedSeedCodec], which stands in for it in the unit tests, to
/// what the library answers. Needs a host build of the library, found as
/// `oxide_pbkdf2_test.dart` describes; without one these skip, or fail with
/// `REQUIRE_NATIVE_CRYPTO=1`.

/// A seed in each language but English, composed as a keyboard types it, with
/// the date and key the `polyseed` package gave. That is a separate
/// implementation (pure Dart), and the one the apps shipped before this.
/// Published here: never send funds to one.
const _seeds = [
  (
    language: 'Czech',
    phrase:
        'proton hadice veverka cibule stres krutost flanel kostka lastura radiace zticha '
        'matrika matice obyvatel vyhnout hrozen',
    birthday: 1754106570,
    key:
        '7f39f13c74ef28d5c84aa0da8b6511727c5d9b73cc046294a44daceab0800884'
        '6bbaeef2dd6b248122d8a3562ee80c31fd2758e5ec400bb2c0c77ba6b2a17ae5',
  ),
  (
    language: 'Spanish',
    phrase:
        'cerdo inútil nevar rebote rumbo oreja precoz surgir fijar nación materia croqueta '
        'dragón millón limpio colgar',
    birthday: 1927669806,
    key:
        'd58658cdde8d3dc6f05ab1600d7d5e9c33cadc7781d7471a8c36e787858fa1d0'
        'b22af07f2d425b90d916be3d65331d37de71d98d62e63293abe3d790605b52be',
  ),
  (
    language: 'French',
    phrase:
        'frivole cordage entourer trèfle avouer admirer spiral féodal délice zèbre crayon '
        'jongler gélule décembre panorama arbitre',
    birthday: 2069676090,
    key:
        'da316c553a9588f4f1d20d328d95007ede5f9ff886a71c22b24cf36ea983bad2'
        '654991c1097a861bdabe00ea364114be2504e70668961b2f77c57260bd119bb0',
  ),
  (
    language: 'Italian',
    phrase:
        'occasione ingrosso parziale gemmato ragione bandire trespolo immane lardoso zavorra '
        'frassino rapina orzo grazia mana metodo',
    birthday: 1990783710,
    key:
        '00ab60668d831d289572c5ade96965e2bcce9305b128b7775e4711ecfb254b92'
        'bdaa9c291b48502524f4c96cba0cf1ab721c6c40f9ef9f174685739764b0c987',
  ),
  (
    language: 'Japanese',
    phrase: 'ねんぴ ほしょう かいつう ろこつ かんこう けとばす はっぴょう いがく ぎゅうにく ゆうめい すあし ことり のんき めいわく ぬすむ そもそも',
    birthday: 1801441998,
    key:
        'b34195b1701820b2d800e3f673c390159c7f4d4affd51692e4007391aff61984'
        'ecfb3da934e426760e5a3fa17b9afed147cb0a34466e16552515a8bab253319b',
  ),
  (
    language: 'Korean',
    phrase: '방금 초청 활기 입대 고객 운전 반장 부동산 선전 교통 정오 교과서 구역 형부 약간 구분',
    birthday: 1946078028,
    key:
        '39da4c2f433c3a6280331e408cc15c3d481780bf40bab1f3e31b658ff94d92cf'
        '874a2dd706f9b117fe3abb490c42547257ea3a1322e512b9f1fd7ed40c6c7624',
  ),
  (
    language: 'Portuguese',
    phrase:
        'implante praxe arara congelar umbigo deboche resgatar adega peitoral cirurgia '
        'imunizar puxador granada pelicano orgasmo medusa',
    birthday: 1730438856,
    key:
        '71cce7a4914ba250fb10e101c056b46827a5d8a11ddb0d18ed1225ea89b09be2'
        '1fb819fdde762ab37b6aa862b3613323415eae25faaadbcc492a692875f82eb8',
  ),
  (
    language: 'ChineseSimplified',
    phrase: '掷 狠 完 史 奔 恰 盘 区 草 喷 赵 府 雄 燕 瓶 长',
    birthday: 2143308978,
    key:
        'c91973c501387c722843c3ac53cfefd404d31fcd6e32644864651c97624be795'
        '98497495addfe6d31b2ca467907f51bd2e9805d4bada2fc7da685e10ccea9550',
  ),
  (
    language: 'ChineseTraditional',
    phrase: '索 豪 尊 貿 等 師 觀 溝 玉 疏 牲 抽 巡 丈 烈 媽',
    birthday: 2067046344,
    key:
        '6eb7b77b92d502d6866bf70c751f7d382ecdcbdd3198ba9afc1b27b7b3f62adc'
        'b1c3c7672ad3dc681386cca227b406a7a7e5ed5d6b2a9df8efb9f7ae61e9ba00',
  ),
];

String _hex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

Uint8List _bytes(String hex) => Uint8List.fromList([
  for (var i = 0; i < hex.length; i += 2) int.parse(hex.substring(i, i + 2), radix: 16),
]);

bool get _required => Platform.environment['REQUIRE_NATIVE_CRYPTO'] == '1';

void main() {
  const codec = OxideSeedCodec();
  Object? unavailable;

  setUpAll(() {
    try {
      codec.decodePolyseed('');
    } catch (e) {
      unavailable = e;
    }
  });

  /// [body], unless there is no library to run it on.
  void native(String description, void Function() body) {
    test(description, () {
      if (unavailable == null) return body();
      if (_required) fail('REQUIRE_NATIVE_CRYPTO=1 but the Rust library is missing: $unavailable');
      markTestSkipped('needs a host build of the Rust library (see oxide_pbkdf2_test.dart)');
    });
  }

  native('the recorded codec answers as the library does', () {
    for (final row in RecordedSeedCodec.polyseeds) {
      final seed = codec.decodePolyseed(row.phrase);
      expect(seed, const RecordedSeedCodec().decodePolyseed(row.phrase));
      expect(_hex(codec.polyseedKey(row.phrase)), row.key);
    }
    RecordedSeedCodec.legacyPhrases.forEach((key, phrase) {
      expect(codec.legacyPhrase(_bytes(key)), phrase);
    });
  });

  for (final seed in _seeds) {
    native('${seed.language} decodes to the date and key it always has', () {
      final decoded = codec.decodePolyseed(seed.phrase)!;
      expect(decoded.phrase, seed.phrase);
      expect(decoded.birthday.millisecondsSinceEpoch, seed.birthday * 1000);
      expect(_hex(codec.polyseedKey(seed.phrase)), seed.key);
    });
  }

  native('a new polyseed is sixteen English words from this month', () {
    final phrase = codec.newPolyseed();
    expect(phrase.split(' '), hasLength(16));
    final seed = codec.decodePolyseed(phrase)!;
    expect(seed.phrase, phrase);
    // It keeps the month it was made in, as a twelfth of a year.
    final age = DateTime.now().difference(seed.birthday);
    expect(age.isNegative, isFalse);
    expect(age, lessThan(const Duration(days: 31)));
    expect(codec.newPolyseed(), isNot(phrase));
  });

  native('words may be shortened to four letters; the full phrase comes back', () {
    final phrase = RecordedSeedCodec.polyseeds.first.phrase;
    final short = [for (final w in phrase.split(' ')) w.length > 4 ? w.substring(0, 4) : w];
    expect(codec.decodePolyseed(short.join(' '))!.phrase, phrase);
  });

  native('what is not a polyseed is refused', () {
    final words = RecordedSeedCodec.polyseeds.first.phrase.split(' ');
    for (final phrase in [
      '',
      'not a seed',
      words.skip(1).join(' '),
      [...words, 'abandon'].join(' '),
      List.filled(17, 'abandon').join(' '),
      // Two words changed places; one is misspelled past its fourth letter.
      [words[1], words[0], ...words.skip(2)].join(' '),
      words.join(' ').replaceFirst('infant', 'infamy'),
      '\u0000',
      'lone \uD800 surrogate',
    ]) {
      expect(codec.decodePolyseed(phrase), isNull, reason: phrase);
      expect(() => codec.polyseedKey(phrase), throwsFormatException, reason: phrase);
    }
  });
}
