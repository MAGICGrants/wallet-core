//! Seeds: Polyseed and Monero's 25-word legacy seed.
//!
//! Both through the crates written alongside monero-oxide (`polyseed`,
//! `monero-seed`). Neither crate guesses the language, so a phrase is tried
//! against each word list in turn; the checksum makes a wrong-language match
//! negligible, the same approach tevador's `polyseed_decode` takes.
//!
//! Seed passphrases ("seed offsets") are not supported by this proof of
//! concept. wallet2 applies them to the derived key with CryptoNight
//! (`cryptonote::decrypt_key`), and there is no CryptoNight in this crate's
//! dependency tree yet; a phrase with a passphrase is refused rather than
//! silently restored to a different wallet.

use zeroize::Zeroizing;

use monero_seed::{Language as LegacyLanguage, Seed as LegacySeed};
use polyseed::{Language as PolyLanguage, Polyseed};

use crate::error::{Error, Result};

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

fn normalize(phrase: &str) -> Zeroizing<String> {
  Zeroizing::new(phrase.split_whitespace().collect::<Vec<_>>().join(" "))
}

fn refuse_passphrase(passphrase: &str) -> Result<()> {
  if passphrase.is_empty() {
    Ok(())
  } else {
    Err(Error::msg("seed passphrases (offsets) are not supported by the monero-oxide backend yet"))
  }
}

/// A decoded Polyseed.
pub struct DecodedPolyseed {
  pub seed: Polyseed,
}

/// Decode a Polyseed phrase. The error string keeps wallet2's wording
/// ("Failed polyseed decode"), which the Dart layer matches on.
pub fn decode_polyseed(phrase: &str, passphrase: &str) -> Result<DecodedPolyseed> {
  refuse_passphrase(passphrase)?;
  let phrase = normalize(phrase);
  for language in POLY_LANGUAGES {
    if let Ok(seed) = Polyseed::from_string(language, phrase.clone()) {
      return Ok(DecodedPolyseed { seed });
    }
  }
  Err(Error::msg("Failed polyseed decode"))
}

/// Decode a 25-word (or 24-word, checksum-less) legacy phrase to the private
/// spend key it encodes. The error keeps wallet2's wording ("word list failed
/// verification"), which the Dart layer matches on.
pub fn decode_legacy(
  phrase: &str,
  passphrase: &str,
) -> Result<(Zeroizing<[u8; 32]>, LegacyLanguage)> {
  refuse_passphrase(passphrase)?;
  let phrase = normalize(phrase);
  for language in LEGACY_LANGUAGES {
    if let Ok(seed) = LegacySeed::from_string(language, phrase.clone()) {
      return Ok((seed.entropy(), language));
    }
  }
  Err(Error::msg("Electrum-style word list failed verification"))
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
      assert_eq!(decoded.seed.key(), seed.key());
    }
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
    let keys = AccountKeys::from_spend_bytes(decoded.seed.key(), Network::Stagenet).unwrap();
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
