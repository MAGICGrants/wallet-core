import 'dart:typed_data';

import '../seed/monero_seed_codec.dart';

/// **Tests only.** Answers for a fixed set of seeds, recorded from the Rust
/// library behind `OxideSeedCodec`, so that unit tests need no native library.
/// wallet_monero_oxide's `test/oxide_seed_codec_test.dart` holds every row to
/// that library, which is what makes the substitution sound.
///
/// Any other 16 words are not a polyseed to it, and deriving from anything it
/// has no row for throws. All of them are published here: never send funds to
/// one.
class RecordedSeedCodec extends MoneroSeedCodec {
  const RecordedSeedCodec();

  static var _next = 0;

  /// The recorded polyseeds in turn: two in a row differ.
  @override
  String newPolyseed() => polyseeds[_next++ % polyseeds.length].phrase;

  @override
  PolyseedInfo? decodePolyseed(String phrase) {
    final row = _row(phrase);
    if (row == null) return null;
    return (phrase: row.phrase, birthday: DateTime.fromMillisecondsSinceEpoch(row.birthday * 1000));
  }

  /// Any 25 words but [refused]: it cannot check them.
  @override
  bool isLegacyPhrase(String phrase) => phrase != refused && phrase.split(' ').length == 25;

  /// A 25-word phrase [isLegacyPhrase] says no to.
  static final refused = List.filled(25, 'typo').join(' ');

  @override
  Uint8List polyseedKey(String phrase) {
    final row = _row(phrase);
    if (row == null) throw FormatException('RecordedSeedCodec has no such polyseed', phrase);
    return Uint8List.fromList([
      for (var i = 0; i < row.key.length; i += 2) int.parse(row.key.substring(i, i + 2), radix: 16),
    ]);
  }

  @override
  String legacyPhrase(Uint8List spendKey) {
    final key = [for (final b in spendKey) b.toRadixString(16).padLeft(2, '0')].join();
    return legacyPhrases[key] ?? (throw StateError('RecordedSeedCodec has no phrase for $key'));
  }

  static ({String phrase, int birthday, String key})? _row(String phrase) {
    for (final row in polyseeds) {
      if (row.phrase == phrase) return row;
    }
    return null;
  }

  /// Phrase, creation date in Unix seconds, and the 64-byte key.
  static const polyseeds = [
    (
      phrase:
          'raven tail swear infant grief assist regular lamp duck valid someone little harsh '
          'puppy airport language',
      birthday: 1638397746,
      key:
          '21268a76048a3b25a4a9ac179d86b12fab5800b8d858da9facf4b0a778dc2840'
          '4fc0b85f6898ac7a75bcf7662edbc14160b9dca3ccb0b110a327b53ede5a4926',
    ),
    (
      phrase:
          'ankle age shift gain earn prison tortoise donate lounge isolate waste farm observe '
          'vehicle cycle install',
      birthday: 1796182506,
      key:
          '2160bf2806c115d0b2f600d8d0b88261ecc3524cfed282b7803690a507776d11'
          'b6227cc7adb37e294e3be77c3fed2e54705b34dff4b20984c169045501032509',
    ),
    (
      phrase:
          'misery trend print check process define trouble quantum army session sentence '
          'subway pioneer hill cool symbol',
      birthday: 1796182506,
      key:
          'c1367530131fa306101668905c339123a791d08bca4050f5c945fd57ad2a9e4b'
          '5acaf5e1841dcb5fb4d634e8473f51174bfccf33e8db4d774803c9b8c4200ac8',
    ),
    (
      phrase:
          'obvious torch vacuum need brave teach prosper novel dentist despair aisle ill '
          'blame shine embark all',
      birthday: 1796182506,
      key:
          'a2c14918b4f975d4451f5bcde4bcf5727f3eb74ec80ff4f24fb7cadf7aea0b13'
          '587079f605a6377c315490a7ba0afd557dba3b750ca8aa2f52cf78ac35a30cfd',
    ),
    (
      phrase:
          'object border mixture favorite valid pride reunion sample cover theory slow '
          'unknown lobster brief talk blame',
      birthday: 1796182506,
      key:
          '97f993f0b1a036714d47dd0d8dd875f1d18c89b898f017ba60f570b485e5d2e7'
          'c47c8325edd89b6e3e27e0a7238e6a9d54a4d24a23170a7cc7e23bcb0b60f0a1',
    ),
    (
      phrase:
          'metal wink volume bird hold tube luggage infant sample spatial seed discover '
          'diamond boss region athlete',
      birthday: 1796182506,
      key:
          'ac37803d2d0b1e65d0a6f22c42a7c7d8e9c4912bea6fa93eafb78e90305d5231'
          '3012d904050c301a6939e9c171b8b9ab79db36e820f52f508ce78c1565670e09',
    ),
    (
      phrase:
          'pilot immense venture reform stuff bamboo beyond move limb awesome return kiwi '
          'chalk super custom bullet',
      birthday: 1796182506,
      key:
          '04db0d5bf91a14673a9b7d926f67e5c9a7ed89e4f423c7f435800a0622741bf2'
          '44fd242a9181a28a160a922426d7b33a556fa522601d92b5775c14fca8551d00',
    ),
    (
      phrase:
          'ghost critic inform card faith damage toast lawn melody chest virtual spring '
          'together amateur ranch pottery',
      birthday: 1796182506,
      key:
          'b2d373de16664054173c5869f90999a0d58479f30656ba61800eda50a9ae1b96'
          '2136bf63a7e5b684117b28422b93533211bb401f7879d6641c00f80b83657313',
    ),
    (
      phrase:
          'cradle chuckle home acoustic day chest forget still feel resemble kit bachelor '
          'cost ankle brown upon',
      birthday: 1796182506,
      key:
          '8fb31879dc2a9034efb4fa6351a8e0c5a2bfabdc6154ded3bb57e9a4f1c55ff7'
          '202c3198dad37ce6f0a6cdb956f3ab034d34e2260c154ee0a0c73f3f639628b6',
    ),
    (
      phrase:
          'maze parade struggle lottery burst entire high shrug clog banner side private want '
          'cabbage detail frost',
      birthday: 1796182506,
      key:
          '270a98907947d9816bbf9fd2a0e9425d8f68030277459d6174172529ebe617dd'
          'dceca96e2d89339eb7dc3002f3c90287fa1f6ac8cb773714ed9a48a8bcd65a2c',
    ),
    (
      phrase:
          'rebel ginger under mimic blind knock vital middle peace salad cube like powder '
          'lucky damage coral',
      birthday: 1796182506,
      key:
          '55876da971adcc0ae6b8998795d40ea329f779694724af7970d4b01d497b2179'
          '312f0bcfa861651a5019f84b6a651ee50ad3226be591aa2505172ad0ce1fcd98',
    ),
    (
      phrase:
          'rural blush penalty spend wrestle pool weasel disagree country pyramid hollow '
          'museum language focus avoid brief',
      birthday: 1796182506,
      key:
          '14268ccf0d1053d4660fdfccd28701aff65243d0d9676c7763f10da10582b908'
          '55264445c6265e6114dfd0af029b5e8f0aabe96f6527234ec38ffdabbfbdb4db',
    ),
    (
      phrase:
          'lottery secret chuckle three lamp nation ring banner steak eternal trim chicken '
          'peanut glove invite choice',
      birthday: 1796182506,
      key:
          '721d87844dc25a6229e36341ac051e72aafd91644f495a7dc6678d050659c1a0'
          '08b55234b58265f47580369753d58d0f69e4ad38cbecacb58d9f6570ed309355',
    ),
    (
      phrase:
          'knock night luxury update pride jungle three narrow upper agree bomb equip pizza '
          'senior zone target',
      birthday: 1796182506,
      key:
          '573157647f818f664477be0059ff9d3a2eb878551d6318a1ea68bd2fc6c824fa'
          'f8bd06eaa6e6b0c721335032496c1bae372cdfe2dc46987b4a0b11f1001cc9f5',
    ),
    (
      phrase:
          'about raw into crystal yellow palm lounge puppy void welcome response unknown '
          'chicken sweet cinnamon unit',
      birthday: 1796182506,
      key:
          '09e363b741e8f9874ea843be1931133029b6a61e15c2ca9e352c6da6bd9f228b'
          '783cdb515b0abf500c9c21384b82e41cce161ee26728b50ed37545225c21738e',
    ),
    (
      phrase:
          'column slush hero salute what elegant jelly venture immense theme become disorder '
          'increase left wisdom canvas',
      birthday: 1796182506,
      key:
          '2d7c15be00d6180ec39f27caec409360d39e6af208e342c745f6ab82c2e5633b'
          '6d576fa8ba5262ac435e5c8fcf047a3d79e8d8c3d3545ab093fdc434779ace44',
    ),
    (
      phrase:
          'topple cat crush logic dune safe goose foam above clog okay artefact document '
          'galaxy satisfy master',
      birthday: 1796182506,
      key:
          '505eb8fda776583cd15a528df2692d122c72a5760df0199addec373101b7d306'
          '63ff50ec4e2c21d1cab1fd8461648e12077fb636dde8dbd54b665d61fdcc51fe',
    ),
    (
      phrase:
          'alpha genuine green series remain laugh member supply critic jacket category '
          'category black skirt fatal label',
      birthday: 1796182506,
      key:
          'e583ba1f999d468cb8dd83f24a5fc9967a164b766b8778e662fb60cbdc1036ea'
          'ac1f5759a364c084abf535d21f34d4088f5bd163c8e5f1c6784dd948aea171e3',
    ),
    (
      phrase:
          'school perfect shift approve inherit zone march basic tortoise pool unfold guess '
          'push spider foster plunge',
      birthday: 1796182506,
      key:
          '8e17da9ca885ea27028a5e024938ce66b56bf3a1ee2570a619086428ee2b4298'
          'ad2c057081a5b3e44888c51fa46bd5b375d439462e5cb8088e670efda7ab8508',
    ),
    (
      phrase:
          'wrestle crew oil office must style scare skull pattern treat square fuel social '
          'winner outer twenty',
      birthday: 1796182506,
      key:
          '3753d372e7954f2c82ba97f19008c661959238f6e499c19363fa8859b2c9040b'
          'f86a01f39b889682dc0c0e7e24a50f01033ce4bd8544c46efb9652b95abeec20',
    ),
    (
      phrase:
          'flee grain chat donor velvet cover glad crime snap absorb zero wreck second gossip '
          'pitch gather',
      birthday: 1796182506,
      key:
          '4585c2cb4f642ca879ae96530b79d649ff76d77a73f06347b172e5bf0c24d2d3'
          '4c1e22e33b299f1d5b6a78a55495d7953e00a0ea1f560e940cd86db191cbbb23',
    ),
    (
      phrase:
          'decline crime mean they chaos zone absurd shy prosper tunnel stick bus nose rotate '
          'dolphin negative',
      birthday: 1796182506,
      key:
          '02cc3e2399ff381c32fba6a135e92e96b6042287e056e5957e21e2cbdc7c254c'
          'c45c042b45bb2ab0d8d6b4f809c9a9cc473cad90994b98e31a4c44c9c8f5eb3d',
    ),
    (
      phrase:
          'awake village nuclear speak agree feel slush winter also diesel squirrel planet '
          'photo brass end whip',
      birthday: 1796182506,
      key:
          'd4f4471a930b7c34fe66dac478f79e6bb82470d6f21e656c48ec2cde4a69715a'
          '7017a1b98f0c6693b0a9d8369ed32594d0fcdd1c07275300c7ba07d13b2840fc',
    ),
    (
      phrase:
          'toddler travel leader devote also escape express identify blind collect steel '
          'element trick upgrade dog shrimp',
      birthday: 1796182506,
      key:
          '1b936306a24924052147932db302cd95f4140d40baee33f5427c335b0f7f0625'
          '36d6db1d40c516dcec1e6de253c3abe03620f35e981d21a8dc8381cc49dc3de1',
    ),
    (
      phrase:
          'caught fantasy insect crowd bacon wine exact general wink proof police slice '
          'section attack eagle hotel',
      birthday: 1796182506,
      key:
          'febffd423dfcf131ac7f9da5c3f146d35c8b1129f8d233c7452cf1817da1dda1'
          'f2adf1796e0afc16d99c807c579a0650529db3587118198eb6806255753364d3',
    ),
  ];

  /// Private spend key to 25 words: those `bip39_legacy_test.dart` and its
  /// neighbours derive from BIP39's published test mnemonics.
  static const legacyPhrases = {
    'bfafd1eb0e43da200c5c11537d355e458e7c326b3bc1b19f4546573d6bac9d0f':
        'subtly emerge cucumber wield jester neutral echo guide problems hiding necklace '
        'tapestry offend tell erase ugly envy turnip click iguana pebbles idols listen nail '
        'cucumber',
    '0166e7628aa39b3497633dd918dc256b6961ee18be321214e4a4f042fc4ea109':
        'jive aquarium jingle sensible obnoxious southern altitude nineteen irate present '
        'older agenda bounced gecko irony flying pliers sadness dapper weavers duke having '
        'last lymph irony',
    'bac53123c0e141a86fa5c68d2b6ab283e337bd18b18e73506820b81e24f60404':
        'essential obnoxious rover pivot heels ahead fancy vocal loaded video pebbles code '
        'palace ostrich richly syringe goldfish pirate weekday unhappy adopt gimmick tender '
        'toaster gimmick',
    'e9a574e0035a3e958371a4209e780cf0eefca029b4f3d2f246001d3606a2770e':
        'unhappy dullness beer pegs rarest faxed stockpile vowels austere liquid shrugged '
        'regular gyrate mayor purged junk glide festival sphere dented identity axis ultimate '
        'vocal pegs',
    '674ba1caeaf8a79e66a026858c78d4e565032953e98d39bdea12559bcae86a0c':
        'hedgehog digit yearbook luxury firm urchins wade twice igloo likewise vacation '
        'sulking obnoxious fonts oval vessel rafts jagged adrenalin reef frying avatar tudor '
        'vampire urchins',
    'c0fc0c2beefef4953322dd3e17bb1f5927e0179dd56b4e4ab6405239ab1a2d0f':
        'haystack myriad ringing bulb relic films jewels gumball odometer adhesive neon urban '
        'obtains keyboard audio love akin galaxy hounded buzzer gumball fibula obedient '
        'phrases obedient',
    '4fe2e8fa6ad56846a4b70b5cf85a8a5ff310d8eb5daaf5b11af9591d79fc0a02':
        'coal gourmet geometry raking lilac sewage pawnshop rudely bays ascend gifts reinvest '
        'voted moisture kept podcast vocal paradise acidic espionage hijack wrap vogue waist '
        'sewage',
    '893cee444c47c76390cccfffe49e28b1a40342434eb131ae7d276d6bd4c48a00':
        'galaxy rounded ability vinegar betting light natural token toffee gemstone maul '
        'dreams sphere offend tomorrow rash awkward seismic doing unquoted gags aztec maze '
        'medicate token',
    '38c5910b3120e594d83ef8661fd4e27a029343c765d6ac1e5804406dbe480404':
        'feast rapid safety humid edgy suffice tacit elbow pebbles jester eels rewind raking '
        'copy violin waist omission robot bugs hunter sushi alpine mechanic moment suffice',
    '90788d2cbb88e0e52f433c6b0a608d5bf05b5259590477e41a67f07f0476cd0b':
        'zodiac rest ugly rated itinerary gaze orders bested mammal inline highway rover nuns '
        'huts sailor ruined losing hurried abnormal tonic hairy bobsled adapt apricot '
        'itinerary',
  };
}
