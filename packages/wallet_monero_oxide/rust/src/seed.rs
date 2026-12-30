//! Seeds: Polyseed and Monero's 25-word legacy seed.
//!
//! Both through the crates written alongside monero-oxide (`polyseed`,
//! `monero-seed`). Neither crate guesses the language, so a phrase is tried
//! against each word list in turn; the checksum makes a wrong-language match
//! negligible. A Polyseed that still decodes to two different seeds (the two
//! Chinese lists share words) is refused, as tevador's `polyseed_decode` does.
//!
//! Three things that decoder checks and the `polyseed` crate leaves to its
//! caller are done here: the text's Unicode form, the number of words, and that
//! what is typed past a word's first four letters belongs to it.
//!
//! Seed passphrases ("seed offsets") are not supported by this proof of
//! concept. wallet2 applies them to the derived key with CryptoNight
//! (`cryptonote::decrypt_key`), which is here only to read wallet2's files
//! (`legacy`); a phrase with a passphrase is refused rather than silently
//! restored to a different wallet.

use std::{collections::HashMap, panic::catch_unwind, sync::LazyLock};

use blake2::{
  digest::{consts::U32, Mac as _},
  Blake2bMac,
};
use unicode_normalization::UnicodeNormalization as _;
use zeroize::Zeroizing;

use monero_seed::{Language as LegacyLanguage, Seed as LegacySeed};
use polyseed::{Language as PolyLanguage, Polyseed};

use crate::{
  error::{Error, Result},
  kdf::pbkdf2_sha256,
};

/// The words in every Polyseed.
const POLYSEED_WORDS: usize = 16;

const POLY_LANGUAGES: [PolyLanguage; 10] = [
  PolyLanguage::English,
  PolyLanguage::Spanish,
  PolyLanguage::French,
  PolyLanguage::Italian,
  PolyLanguage::Japanese,
  PolyLanguage::Korean,
  PolyLanguage::Czech,
  PolyLanguage::Portuguese,
  PolyLanguage::ChineseSimplified,
  PolyLanguage::ChineseTraditional,
];

const LEGACY_LANGUAGES: [LegacyLanguage; 13] = [
  LegacyLanguage::English,
  LegacyLanguage::Chinese,
  LegacyLanguage::Dutch,
  LegacyLanguage::French,
  LegacyLanguage::Spanish,
  LegacyLanguage::German,
  LegacyLanguage::Italian,
  LegacyLanguage::Portuguese,
  LegacyLanguage::Japanese,
  LegacyLanguage::Russian,
  LegacyLanguage::Esperanto,
  LegacyLanguage::Lojban,
  LegacyLanguage::DeprecatedEnglish,
];

/// `characters` as text with one space between words. Its Unicode form is the
/// caller's to choose, since the crates compare text as it is and their word
/// lists differ: Polyseed's are decomposed (NFKD) and the 25-word seeds'
/// composed (NFC). Keyboards type the composed form.
fn normalize(characters: impl Iterator<Item = char>) -> Zeroizing<String> {
  let text = Zeroizing::new(characters.collect::<String>());
  Zeroizing::new(text.split_whitespace().collect::<Vec<_>>().join(" "))
}

fn refuse_passphrase(passphrase: &str) -> Result<()> {
  if passphrase.is_empty() {
    Ok(())
  } else {
    Err(Error::msg("seed passphrases (offsets) are not supported by the monero-oxide backend yet"))
  }
}

/// Decode a Polyseed phrase. The error string keeps wallet2's wording
/// ("Failed polyseed decode"), which the Dart layer matches on.
pub fn decode_polyseed(phrase: &str, passphrase: &str) -> Result<Polyseed> {
  refuse_passphrase(passphrase)?;
  let failed = || Error::msg("Failed polyseed decode");
  let phrase = normalize(phrase.nfkd());
  // The crate panics on more words, and reads fewer as if the first word of
  // the list stood in for the rest.
  if phrase.split(' ').count() != POLYSEED_WORDS {
    return Err(failed());
  }
  let mut found: Option<Polyseed> = None;
  for language in POLY_LANGUAGES {
    let Ok(seed) = Polyseed::from_string(language, phrase.clone()) else { continue };
    if !spells(&phrase, &seed.to_string()) {
      continue;
    }
    match &found {
      None => found = Some(seed),
      Some(first) if same_seed(first, &seed) => {}
      Some(_) => return Err(failed()),
    }
  }
  found.ok_or_else(failed)
}

/// Whether each word of `typed` is the word of `full` in its place, or the
/// start of it. The crate has matched the first four letters already, but looks
/// at nothing after them. Accents may be left out, as it allows: only ASCII is
/// compared, which in the lists with other scripts, matched whole, is nothing.
fn spells(typed: &str, full: &str) -> bool {
  typed.split(' ').zip(full.split(' ')).all(|(typed, full)| {
    let mut full = full.chars().filter(char::is_ascii);
    typed.chars().filter(char::is_ascii).all(|c| full.next() == Some(c))
  })
}

fn same_seed(a: &Polyseed, b: &Polyseed) -> bool {
  a.entropy() == b.entropy() && a.birthday() == b.birthday() && a.features() == b.features()
}

/// A new English Polyseed, created now.
pub fn new_polyseed() -> Polyseed {
  Polyseed::new(&mut rand_core::OsRng, PolyLanguage::English)
}

/// The phrase of `seed`, every word in full and composed as a keyboard types
/// it: the form to show, store and compare.
pub fn polyseed_phrase(seed: &Polyseed) -> Zeroizing<String> {
  Zeroizing::new(seed.to_string().nfc().collect())
}

/// The name [`legacy_language_name`] has for a seed language that wallet2 or
/// LWSF stored under its name in itself ("Español" for 25 words, "español" for
/// a Polyseed). Any other name is returned as it is.
pub fn english_name(stored: &str) -> &str {
  match stored.to_lowercase().as_str() {
    "deutsch" => "German",
    "español" => "Spanish",
    "français" => "French",
    "italiano" => "Italian",
    "nederlands" => "Dutch",
    "português" => "Portuguese",
    "русский язык" => "Russian",
    "日本語" => "Japanese",
    "한국어" => "Korean",
    "čeština" => "Czech",
    "englishold" => "English",
    "简体中文 (中国)" | "中文(简体)" | "chinese (simplified)" => "Chinese",
    "中文(繁體)" | "中文(繁体)" => "Chinese (Traditional)",
    _ => stored,
  }
}

/// The phrase of a Polyseed in the 32 bytes the reference library stores one
/// as, which wallet2 and LWSF keep: "POLYSEED", the features and the birthday
/// (5 and 10 bits), the secret (19 bytes), 0xff, and a checksum. `language` is
/// its name as they store it ([`english_name`]). `None` if it is not one this wallet can
/// write out: the checksum is left to the caller, who has the spend key.
pub fn polyseed_from_storage(stored: &[u8; 32], language: &str) -> Option<Polyseed> {
  const EPOCH: u64 = 1_635_768_000;
  const TIME_STEP: u64 = 2_629_746;
  if &stored[..8] != b"POLYSEED" || stored[29] != 0xff {
    return None;
  }
  let packed = u16::from_le_bytes([stored[8], stored[9]]);
  // Only a seed with no features set: "encrypted" is one, and says that these
  // words alone are not the wallet.
  if packed >> 10 != 0 {
    return None;
  }
  let language = match english_name(language) {
    "Spanish" => PolyLanguage::Spanish,
    "French" => PolyLanguage::French,
    "Italian" => PolyLanguage::Italian,
    "Japanese" => PolyLanguage::Japanese,
    "Korean" => PolyLanguage::Korean,
    "Czech" => PolyLanguage::Czech,
    "Portuguese" => PolyLanguage::Portuguese,
    "Chinese" => PolyLanguage::ChineseSimplified,
    "Chinese (Traditional)" => PolyLanguage::ChineseTraditional,
    _ => PolyLanguage::English,
  };
  let mut secret = Zeroizing::new([0u8; 32]);
  secret[..19].copy_from_slice(&stored[10..29]);
  // The middle of its month, which the crate rounds back to the same one.
  let birthday = EPOCH + u64::from(packed & 0x3ff) * TIME_STEP + TIME_STEP / 2;
  Polyseed::from(language, 0, birthday, secret).ok()
}

/// 64 bytes of the reference library's `polyseed_keygen`, for Monero: the
/// spend key's 32, which are all [`Polyseed::key`] gives, and 32 that no wallet
/// uses for keys. wallet-core derives its seed secrets from the latter.
pub fn polyseed_key_64(seed: &Polyseed) -> Zeroizing<[u8; 64]> {
  // The crate's own constants, which it does not export. A test holds this to
  // `Polyseed::key`.
  const EPOCH: u64 = 1_635_768_000;
  const TIME_STEP: u64 = 2_629_746;
  const ITERATIONS: u32 = 10_000;
  let birthday = (seed.birthday() - EPOCH) / TIME_STEP;
  let mut salt = [0; 32];
  salt[.. 12].copy_from_slice(b"POLYSEED key");
  salt[13 .. 16].fill(0xff);
  // 16 .. 20 is the coin: Monero's is 0.
  salt[20 .. 24].copy_from_slice(&birthday.to_le_bytes()[.. 4]);
  salt[24] = seed.features();
  let mut key = Zeroizing::new([0; 64]);
  pbkdf2_sha256(seed.entropy().as_slice(), &salt, ITERATIONS, key.as_mut_slice());
  key
}

/// The root of a Polyseed wallet's files: `H_32[r_p]("Monero wallet files
/// secret")`, with `r_p` the second half of [`polyseed_key_64`]. wallet_domain's
/// `SeedSecret` has the same for its other purposes, and a test vector for
/// this one. It never changes: typing the phrase again opens the records by it.
///
/// `H_32` is BLAKE2b with a key, "Monero" as personalisation, and the length of
/// the domain string before it.
pub fn polyseed_files_root(seed: &Polyseed) -> Zeroizing<[u8; 32]> {
  const DOMAIN: &[u8] = b"Monero wallet files secret";
  let key = polyseed_key_64(seed);
  let mut mac = Blake2bMac::<U32>::new_with_salt_and_personal(Some(&key[32 ..]), &[], b"Monero")
    .expect("a 32-byte key and a short personalisation");
  mac.update(&[DOMAIN.len() as u8]);
  mac.update(DOMAIN);
  let mut root = Zeroizing::new([0; 32]);
  root.copy_from_slice(&mac.finalize().into_bytes());
  root
}

/// Decode a 25-word (or 24-word, checksum-less) legacy phrase to the private
/// spend key it encodes. The error keeps wallet2's wording ("word list failed
/// verification"), which the Dart layer matches on.
pub fn decode_legacy(
  phrase: &str,
  passphrase: &str,
) -> Result<(Zeroizing<[u8; 32]>, LegacyLanguage)> {
  refuse_passphrase(passphrase)?;
  let phrase = normalize(phrase.nfc());
  let decode = |language, phrase: &Zeroizing<String>| {
    // The crate panics where three words give a number past 32 bits.
    let decoded = catch_unwind(|| LegacySeed::from_string(language, phrase.clone()));
    decoded.ok()?.ok().map(|seed| (seed.entropy(), language))
  };
  LEGACY_LANGUAGES
    .into_iter()
    .find_map(|language| decode(language, &phrase))
    .or_else(|| decode(LegacyLanguage::German, &german(&phrase)?))
    .ok_or_else(|| Error::msg("Electrum-style word list failed verification"))
}

/// What tells two words of the German list apart.
const GERMAN_PREFIX: usize = 4;

/// The German list, by the start of each word in lower case. The crate does not
/// export its lists, but the first of the three words that four bytes give is
/// the one at their value, for a value within the list.
static GERMAN: LazyLock<HashMap<String, String>> = LazyLock::new(|| {
  let mut list = HashMap::new();
  for eight in (0..1626u32).collect::<Vec<_>>().chunks(8) {
    let mut entropy = Zeroizing::new([0; 32]);
    for (bytes, number) in entropy.chunks_mut(4).zip(eight) {
      bytes.copy_from_slice(&number.to_le_bytes());
    }
    let seed = LegacySeed::from_entropy(LegacyLanguage::German, entropy);
    let words = seed.expect("small numbers are canonical").to_string();
    for word in words.split(' ').step_by(3).take(eight.len()) {
      list.insert(word.to_lowercase().chars().take(GERMAN_PREFIX).collect(), word.to_owned());
    }
  }
  list
});

/// `phrase` with every word as the German list spells it, or `None` if one is
/// not in it. That list alone has capitals, and wallet2 takes its words in any
/// case, so people type them, and the apps have stored them, in lower case.
fn german(phrase: &str) -> Option<Zeroizing<String>> {
  let mut spelled = Zeroizing::new(String::with_capacity(2 * phrase.len()));
  for word in phrase.split(' ') {
    let start: Zeroizing<String> =
      Zeroizing::new(word.to_lowercase().chars().take(GERMAN_PREFIX).collect());
    if !spelled.is_empty() {
      spelled.push(' ');
    }
    spelled.push_str(GERMAN.get(&*start)?);
  }
  Some(spelled)
}

/// The name a legacy seed's language is stored under in the wallet file.
/// A phrase in the deprecated (checksum-less) English list is shown in today's
/// English list, as wallet2 does for a wallet restored from one.
pub fn legacy_language_name(language: LegacyLanguage) -> &'static str {
  match language {
    LegacyLanguage::Chinese => "Chinese",
    LegacyLanguage::English | LegacyLanguage::DeprecatedEnglish => "English",
    LegacyLanguage::Dutch => "Dutch",
    LegacyLanguage::French => "French",
    LegacyLanguage::Spanish => "Spanish",
    LegacyLanguage::German => "German",
    LegacyLanguage::Italian => "Italian",
    LegacyLanguage::Portuguese => "Portuguese",
    LegacyLanguage::Japanese => "Japanese",
    LegacyLanguage::Russian => "Russian",
    LegacyLanguage::Esperanto => "Esperanto",
    LegacyLanguage::Lojban => "Lojban",
  }
}

/// The language stored under `name`; English for a name it does not know
/// (and for a wallet with no recorded language), as wallet2's `get_seed`
/// falls back to.
fn legacy_language(name: &str) -> LegacyLanguage {
  LEGACY_LANGUAGES
    .into_iter()
    .find(|language| {
      *language != LegacyLanguage::DeprecatedEnglish && legacy_language_name(*language) == name
    })
    .unwrap_or(LegacyLanguage::English)
}

/// The 25-word legacy phrase for a private spend key, in the language stored
/// under `language` (see [`legacy_language_name`]).
pub fn legacy_phrase(
  spend: Zeroizing<[u8; 32]>,
  language: &str,
  offset: &str,
) -> Result<Zeroizing<String>> {
  refuse_passphrase(offset)?;
  LegacySeed::from_entropy(legacy_language(language), spend)
    .map(|seed| seed.to_string())
    .ok_or_else(|| Error::msg("spend key is not a canonical scalar"))
}

#[cfg(test)]
mod tests {
  use super::*;
  use rand_core::OsRng;

  #[test]
  fn polyseed_round_trips_in_every_language() {
    for language in POLY_LANGUAGES {
      let seed = Polyseed::new(&mut OsRng, language);
      let phrase = seed.to_string();
      let decoded = decode_polyseed(&phrase, "").unwrap();
      assert_eq!(decoded.key(), seed.key());
    }
  }

  /// `count` seeds in each language, of any birthday the format holds.
  fn polyseeds(count: usize) -> impl Iterator<Item = Polyseed> {
    use rand_core::RngCore as _;
    POLY_LANGUAGES.into_iter().flat_map(move |language| {
      (0 .. count).map(move |_| {
        let entropy = Polyseed::new(&mut OsRng, language).entropy().clone();
        let birthday = 1_635_768_000 + (u64::from(OsRng.next_u32()) % (1024 * 2_629_746));
        Polyseed::from(language, 0, birthday, entropy).unwrap()
      })
    })
  }

  #[test]
  fn polyseeds_decode_in_either_unicode_form() {
    for seed in polyseeds(20) {
      let phrase = seed.to_string();
      for text in [phrase.nfkd().collect::<String>(), phrase.nfc().collect()] {
        let decoded = decode_polyseed(&text, "").unwrap();
        assert!(same_seed(&decoded, &seed), "{text}");
        assert_eq!(*polyseed_phrase(&decoded), phrase.nfc().collect::<String>());
      }
    }
  }

  #[test]
  fn legacy_seeds_decode_in_either_unicode_form() {
    for language in LEGACY_LANGUAGES {
      if language == LegacyLanguage::DeprecatedEnglish {
        continue;
      }
      for _ in 0 .. 5 {
        let seed = LegacySeed::new(&mut OsRng, language);
        let phrase = seed.to_string();
        for text in [phrase.nfd().collect::<String>(), phrase.nfc().collect()] {
          assert_eq!(decode_legacy(&text, "").unwrap().0, seed.entropy(), "{text}");
        }
      }
    }
  }

  #[test]
  fn a_polyseed_has_sixteen_words() {
    let phrase = Polyseed::new(&mut OsRng, PolyLanguage::English).to_string();
    assert!(decode_polyseed(&format!("{} abandon", *phrase), "").is_err());
    assert!(decode_polyseed(&["abandon"; 17].join(" "), "").is_err());
    assert!(decode_polyseed("", "").is_err());
    // A seed whose last word is the list's first (its ten bits of the secret,
    // and the birthday's lowest, are 0), which is also what the crate reads for
    // a word that is not there.
    let mut entropy = Polyseed::new(&mut OsRng, PolyLanguage::English).entropy().clone();
    entropy[17] &= 0xf0;
    entropy[18] = 0;
    let seed = Polyseed::from(PolyLanguage::English, 0, 1_635_768_000, entropy).unwrap();
    let phrase = seed.to_string();
    let short = phrase.strip_suffix(" abandon").unwrap().to_owned();
    assert!(Polyseed::from_string(PolyLanguage::English, Zeroizing::new(short.clone())).is_ok());
    assert!(decode_polyseed(&short, "").is_err());
  }

  #[test]
  fn a_polyseed_word_may_be_shortened_but_not_misspelled() {
    let seed = decode_polyseed(RAVEN, "").unwrap();
    let four = |word: &str| word[.. word.len().min(4)].to_owned();
    let short = RAVEN.split(' ').map(four).collect::<Vec<_>>().join(" ");
    assert_eq!(*polyseed_phrase(&decode_polyseed(&short, "").unwrap()), RAVEN);
    assert!(same_seed(&decode_polyseed(&short, "").unwrap(), &seed));
    for wrong in ["infamy", "infants"] {
      assert!(decode_polyseed(&RAVEN.replace("infant", wrong), "").is_err(), "{wrong}");
    }
  }

  /// `r_p` from the reference C library, as `seed_secret_test.dart` has it.
  const RAVEN: &str =
    "raven tail swear infant grief assist regular lamp duck valid someone little \
                       harsh puppy airport language";

  #[test]
  fn the_long_key_starts_with_the_spend_key() {
    let key = polyseed_key_64(&decode_polyseed(RAVEN, "").unwrap());
    assert_eq!(
      hex::encode(&key[32 ..]),
      "4fc0b85f6898ac7a75bcf7662edbc14160b9dca3ccb0b110a327b53ede5a4926"
    );
    for seed in polyseeds(2) {
      assert_eq!(polyseed_key_64(&seed)[.. 32], *seed.key());
    }
  }

  /// The value wallet_domain's `seed_secret_test.dart` has for it, computed by
  /// neither.
  #[test]
  fn the_root_of_a_polyseeds_files() {
    let root = |phrase| hex::encode(*polyseed_files_root(&decode_polyseed(phrase, "").unwrap()));
    assert_eq!(root(RAVEN), "86472c376490d9084153299ce6610ec9a061f877d26866f400758f4bcffd22e7");
  }

  #[test]
  fn an_out_of_range_legacy_phrase_is_refused() {
    // Three of its words give a number past 2^32; the checksum is valid.
    let phrase = "hemlock abducts abbey hacksaw boil superior inroads epoxy exhale orders \
                  cavernous second brunt saved richly lower upgrade hitched launching deepest \
                  mostly playful layout lower hemlock";
    assert!(decode_legacy(phrase, "").is_err());
  }

  #[test]
  fn legacy_round_trips_in_every_language() {
    for language in LEGACY_LANGUAGES {
      if language == LegacyLanguage::DeprecatedEnglish {
        continue;
      }
      let seed = LegacySeed::new(&mut OsRng, language);
      let (key, decoded) = decode_legacy(&seed.to_string(), "").unwrap();
      assert_eq!(decoded, language);
      let phrase = legacy_phrase(key, legacy_language_name(decoded), "").unwrap();
      assert_eq!(*phrase, *seed.to_string(), "{language:?}");
    }
  }

  /// As people type them, and as the apps have stored them. wallet2 takes both.
  #[test]
  fn a_german_phrase_is_taken_in_any_case() {
    let mut capitals = 0;
    for _ in 0..200 {
      let seed = LegacySeed::new(&mut OsRng, LegacyLanguage::German);
      let phrase = seed.to_string();
      capitals += phrase.chars().filter(|c| c.is_uppercase()).count();
      let lower = phrase.to_lowercase();
      let short: Vec<String> =
        lower.split(' ').map(|word| word.chars().take(4).collect()).collect();
      for typed in [&phrase, &lower, &phrase.to_uppercase(), &short.join(" ")] {
        // Uppercase has no single ß to come back from.
        if typed.contains("SS") && phrase.contains('ß') {
          continue;
        }
        let (key, language) = decode_legacy(typed, "").unwrap();
        assert_eq!((key, language), (seed.entropy(), LegacyLanguage::German), "{typed}");
      }
      // The checksum still counts.
      let mut words: Vec<_> = lower.split(' ').collect();
      if words[0] != words[1] {
        words.swap(0, 1);
        if let Ok((key, _)) = decode_legacy(&words.join(" "), "") {
          assert_ne!(key, seed.entropy());
        }
      }
    }
    assert!(capitals > 1_000, "{capitals}");
    // Every word of the list was found, and told from the others.
    assert_eq!(GERMAN.len(), 1626);
    assert!(german("nosuchword").is_none());
  }

  #[test]
  fn an_unrecorded_legacy_language_is_english() {
    let seed = LegacySeed::new(&mut OsRng, LegacyLanguage::English);
    let (key, _) = decode_legacy(&seed.to_string(), "").unwrap();
    assert_eq!(*legacy_phrase(key, "", "").unwrap(), *seed.to_string());
  }

  #[test]
  fn passphrases_are_refused() {
    let seed = Polyseed::new(&mut OsRng, PolyLanguage::English);
    assert!(decode_polyseed(&seed.to_string(), "offset").is_err());
  }
}

/// Known answers from wallet-core's fixture corpus (`test_fixtures/wallets/
/// MANIFEST.json`): the stagenet addresses wallet2 derived from these
/// published seeds. Agreement here is agreement with wallet2.
#[cfg(test)]
mod known_answers {
  use super::*;
  use crate::keys::AccountKeys;
  use monero_wallet::address::Network;

  #[test]
  fn polyseed_matches_wallet2() {
    let decoded = decode_polyseed(
      "eagle make win stable gift guide few series obscure envelope oblige inflict over proof assault gossip",
      "",
    )
    .unwrap();
    let keys = AccountKeys::from_spend_bytes(decoded.key(), Network::Stagenet).unwrap();
    assert_eq!(
      keys.address(0, 0).unwrap().to_string(),
      "56hNZTVouEDhDZfofcaUjWaKN2DPpyZjW4jJfa36BAHtR9FwTvgzf17hX4eN4v7vazgdjZqnK6cGvLZGRz7X168ZRmWi3XB"
    );
  }

  #[test]
  fn legacy_matches_wallet2() {
    let (spend, _) = decode_legacy(
      "galaxy rounded ability vinegar betting light natural token toffee gemstone maul dreams sphere \
       offend tomorrow rash awkward seismic doing unquoted gags aztec maze medicate token",
      "",
    )
    .unwrap();
    let keys = AccountKeys::from_spend_bytes(spend, Network::Stagenet).unwrap();
    assert_eq!(
      keys.address(0, 0).unwrap().to_string(),
      "59jqaPJK6JaCEJHcuVyBSTEuVbbVQrxnPF824wSUyqnJeCKT9B9cmaAjgGUQP56Q9pWfaxiWWa47odUGLzjBaHgg95C2Joo"
    );
  }
}
