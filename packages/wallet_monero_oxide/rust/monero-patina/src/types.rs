//! The answers, as the server sends them. Keys, hashes and commitments stay
//! hex strings: a value that does not parse is the wallet's to skip, and one
//! bad output must not make the whole list unreadable.

use serde::{Deserialize, Deserializer, Serialize};

/// A u64 the API may send as a string ("uint64 as string") or a number.
fn u64_str<'de, D: Deserializer<'de>>(d: D) -> Result<u64, D::Error> {
  #[derive(Deserialize)]
  #[serde(untagged)]
  enum Either {
    S(String),
    N(u64),
  }
  match Either::deserialize(d)? {
    Either::S(s) => s.parse().map_err(serde::de::Error::custom),
    Either::N(n) => Ok(n),
  }
}

fn u64_str_opt<'de, D: Deserializer<'de>>(d: D) -> Result<Option<u64>, D::Error> {
  #[derive(Deserialize)]
  #[serde(untagged)]
  enum Either {
    S(String),
    N(u64),
  }
  Ok(match Option::<Either>::deserialize(d)? {
    None => None,
    Some(Either::S(s)) => Some(s.parse().map_err(serde::de::Error::custom)?),
    Some(Either::N(n)) => Some(n),
  })
}

/// Which subaddress: account (`maj_i`) and index in it (`min_i`).
#[derive(Deserialize, Default, Clone, Copy, Debug, PartialEq, Eq)]
pub struct AddressMeta {
  #[serde(default)]
  pub maj_i: u32,
  #[serde(default)]
  pub min_i: u32,
}

/// monero-lws's `address_meta` as a lookahead: how many accounts, and how
/// many subaddresses in each, to scan for.
#[derive(Serialize)]
pub(crate) struct Lookahead {
  maj_i: u32,
  min_i: u32,
}

impl Lookahead {
  pub(crate) fn account0(subaddresses: u32) -> Self {
    Lookahead { maj_i: 1, min_i: subaddresses }
  }
}

#[derive(Deserialize)]
pub(crate) struct LoginResponse {
  #[serde(default)]
  pub new_address: bool,
}

/// One of the wallet's outputs that a transaction's rings include: a
/// *possible* spend. The server cannot compute key images; `key_image` is the
/// one in the transaction, which is ours only if ours matches it.
#[derive(Deserialize, Debug, Clone)]
pub struct Spend {
  #[serde(deserialize_with = "u64_str")]
  pub amount: u64,
  pub key_image: String,
  pub tx_pub_key: String,
  pub out_index: u64,
  #[serde(default)]
  pub sender: Option<AddressMeta>,
}

#[derive(Deserialize, Debug, Clone)]
pub struct Tx {
  pub hash: String,
  /// `YYYY-MM-DDTHH:MM:SSZ`; see [`unix_time`].
  #[serde(default)]
  pub timestamp: Option<String>,
  #[serde(default, deserialize_with = "u64_str_opt")]
  pub fee: Option<u64>,
  #[serde(default)]
  pub height: Option<u64>,
  #[serde(default)]
  pub payment_id: Option<String>,
  #[serde(default)]
  pub coinbase: bool,
  #[serde(default)]
  pub mempool: bool,
  /// The transaction's `unlock_time`: a block height below Monero's
  /// `CRYPTONOTE_MAX_BLOCK_NUMBER` (500,000,000), a Unix time above it, 0 for
  /// none.
  #[serde(default, deserialize_with = "u64_str_opt")]
  pub unlock_time: Option<u64>,
  #[serde(default)]
  pub spent_outputs: Vec<Spend>,
  /// Filled only when asked for (`receives`, a monero-lws extension).
  #[serde(default)]
  pub receives: Vec<Receive>,
}

/// One of a transaction's outputs to the wallet, as monero-lws lists them in
/// `get_address_txs` when asked for `receives`. The only place it lists those
/// of a transaction still in the pool.
#[derive(Deserialize, Debug, Clone)]
pub struct Receive {
  #[serde(deserialize_with = "u64_str")]
  pub amount: u64,
  pub public_key: String,
  pub index: u64,
  pub tx_pub_key: String,
  /// As [`Output::rct`].
  #[serde(default)]
  pub rct: Option<String>,
  #[serde(default)]
  pub recipient: Option<AddressMeta>,
}

/// `get_address_txs`.
#[derive(Deserialize, Debug, Clone)]
pub struct AddressTxs {
  #[serde(default)]
  pub transactions: Vec<Tx>,
  pub scanned_block_height: u64,
  /// Where the server's scan of this account starts.
  pub start_height: u64,
  pub blockchain_height: u64,
}

/// One unspent (mined) output.
#[derive(Deserialize, Debug, Clone)]
pub struct Output {
  #[serde(deserialize_with = "u64_str")]
  pub amount: u64,
  pub public_key: String,
  pub index: u64,
  #[serde(deserialize_with = "u64_str")]
  pub global_index: u64,
  /// monero-lws's `commitment || encrypted mask || encrypted amount`, the
  /// mask and amount re-encrypted in RingCT's original (pre-compact) form
  /// whatever the output's own type; from other servers, the commitment
  /// alone; or "coinbase".
  #[serde(default)]
  pub rct: Option<String>,
  pub tx_hash: String,
  pub tx_pub_key: String,
  #[serde(default)]
  pub timestamp: Option<String>,
  #[serde(default)]
  pub height: Option<u64>,
  #[serde(default)]
  pub spend_key_images: Vec<String>,
  #[serde(default)]
  pub recipient: Option<AddressMeta>,
}

/// `get_unspent_outs`: the outputs, and the fee figures sends are built with.
#[derive(Deserialize, Debug, Clone)]
pub struct UnspentOuts {
  #[serde(default)]
  pub per_byte_fee: u64,
  #[serde(default)]
  pub fee_mask: u64,
  #[serde(default)]
  pub fees: Vec<u64>,
  #[serde(default)]
  pub outputs: Vec<Output>,
}

/// A decoy candidate.
#[derive(Deserialize, Debug, Clone)]
pub struct RandomOut {
  #[serde(deserialize_with = "u64_str")]
  pub global_index: u64,
  pub public_key: String,
  pub rct: String,
}

/// The decoy candidates for one input.
#[derive(Deserialize, Debug, Clone)]
pub struct RandomOutsForAmount {
  #[serde(default)]
  pub outputs: Vec<RandomOut>,
}

#[derive(Deserialize)]
pub(crate) struct RandomOuts {
  #[serde(default)]
  pub amount_outs: Vec<RandomOutsForAmount>,
}

/// A timestamp as the API sends it, `YYYY-MM-DDTHH:MM:SSZ`, in Unix seconds.
pub fn unix_time(s: &str) -> Option<u64> {
  let b = s.as_bytes();
  if b.len() < 20 || b[4] != b'-' || b[7] != b'-' || b[10] != b'T' || b[13] != b':' || b[16] != b':'
  {
    return None;
  }
  let num = |r: core::ops::Range<usize>| s.get(r)?.parse::<i64>().ok();
  let (y, m, d) = (num(0..4)?, num(5..7)?, num(8..10)?);
  let (hh, mm, ss) = (num(11..13)?, num(14..16)?, num(17..19)?);
  // Days from civil (Howard Hinnant's algorithm).
  let y = if m <= 2 { y - 1 } else { y };
  let era = y.div_euclid(400);
  let yoe = y - era * 400;
  let mp = (m + 9) % 12;
  let doy = (153 * mp + 2) / 5 + d - 1;
  let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
  let days = era * 146097 + doe - 719468;
  u64::try_from(days * 86400 + hh * 3600 + mm * 60 + ss).ok()
}

#[cfg(test)]
mod tests {
  use super::*;

  #[test]
  fn iso_timestamps() {
    assert_eq!(unix_time("1970-01-01T00:00:00Z"), Some(0));
    assert_eq!(unix_time("2026-11-25T18:00:00Z"), Some(1_795_629_600));
    assert_eq!(unix_time("garbage"), None);
  }

  #[test]
  fn amounts_come_as_strings_or_numbers() {
    let out: RandomOut =
      serde_json::from_str(r#"{"global_index": "7", "public_key": "", "rct": ""}"#).unwrap();
    assert_eq!(out.global_index, 7);
    let out: RandomOut =
      serde_json::from_str(r#"{"global_index": 7, "public_key": "", "rct": ""}"#).unwrap();
    assert_eq!(out.global_index, 7);
    let tx: Tx = serde_json::from_str(r#"{"hash": "", "fee": "30000"}"#).unwrap();
    assert_eq!((tx.fee, tx.unlock_time), (Some(30_000), None));
  }
}
