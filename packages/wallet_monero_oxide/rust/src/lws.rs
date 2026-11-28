//! Light-wallet mode: a client for monero-lws's REST API (the MyMonero
//! protocol), with every answer checked against the wallet's keys using
//! monero-oxide's primitives.
//!
//! The REST API logs in (creating the account), asks for rescans, fees and
//! decoys, and publishes. What the wallet owns comes from the server's
//! `/feed` websocket (`feed.rs`) where it has one, and otherwise from polling
//! `get_address_txs` and `get_unspent_outs` here, at every refresh.
//!
//! A light-wallet server holds the private view key, so it already knows what
//! the wallet receives; the trust model is the server's, not monero-oxide's
//! remote-node model. Nothing below proves the server honest: every check can
//! be computed from the view key and the public spend key, which the server
//! has, so a server that lies on purpose can make up outputs that pass them.
//! They catch mistakes and inconsistent answers, and keep the server's data
//! out of places where a lie would do more harm:
//!
//! - Each output reported as ours must open with our keys: its key must equal
//!   `Hs(8vR || i) G + B_sub` for the reported transaction key, index and
//!   subaddress, and its commitment must equal `mask G + amount H` after
//!   decrypting the mask. An output that fails either check is dropped.
//! - Outputs with an additional timelock are ignored except in miner
//!   transactions, as in node mode.
//! - The server cannot compute key images, so it reports every transaction
//!   whose rings include one of our outputs as a *possible* spend. A spend is
//!   counted only when the key image we compute ourselves matches.
//! - Decoys come from the server (`get_random_outs`), as in every light wallet:
//!   the protocol has no output distribution to sample from locally. Each
//!   decoy is checked to be a valid, torsion-free, non-identity point with a
//!   distinct index, and the real output is never taken from that list. The
//!   decoys used are picked from the candidates at random (`send::lws_ring`).

use std::{
  collections::{BTreeMap, BTreeSet},
  sync::{
    atomic::{AtomicBool, Ordering},
    Arc,
  },
};

use curve25519_dalek::{constants::ED25519_BASEPOINT_TABLE, scalar::Scalar as DScalar};
use serde::{Deserialize, Deserializer, Serialize};
use zeroize::Zeroizing;

use monero_wallet::ed25519::{Commitment, CompressedPoint};

use crate::{
  error::{Error, ErrorKind, Result},
  feed::{self, unlock_height, Opened},
  http::Http,
  keys::{decompress, dpoint, hash_to_dscalar, mscalar, AccountKeys},
  state::{ChainTx, OwnedOutput, SpentBy},
  wallet::{Wallet, WalletCell},
};

/// Light-wallet answers are JSON lists of a wallet's outputs and
/// transactions; generous, but bounded.
const RESPONSE_LIMIT: usize = 32 * 1024 * 1024;
/// Subaddresses the server is asked to scan beyond the highest handed out.
/// Smaller than node mode's: servers cap it (monero-lws's
/// `--max-subaddresses`), and refuse a lookahead above the cap.
const SUBADDRESS_LOOKAHEAD: u32 = 50;

#[derive(Clone)]
pub struct LwsClient {
  http: Http,
  /// The server refused the `/feed` upgrade on this connection: poll.
  no_feed: Arc<AtomicBool>,
}

/// A u64 the API may send as a string ("uint64 as string") or a number.
fn u64_str<'de, D: Deserializer<'de>>(d: D) -> core::result::Result<u64, D::Error> {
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

fn u64_str_opt<'de, D: Deserializer<'de>>(d: D) -> core::result::Result<Option<u64>, D::Error> {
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

#[derive(Deserialize, Default, Clone, Copy)]
pub(crate) struct AddressMeta {
  #[serde(default)]
  pub maj_i: u32,
  #[serde(default)]
  pub min_i: u32,
}

/// monero-lws's `address_meta` as a lookahead: how many accounts, and how
/// many subaddresses in each, to scan for.
#[derive(Serialize)]
struct Lookahead {
  maj_i: u32,
  min_i: u32,
}

impl Lookahead {
  fn account0(subaddresses: u32) -> Self {
    Lookahead { maj_i: 1, min_i: subaddresses }
  }
}

#[derive(Deserialize)]
struct LoginResponse {
  #[serde(default)]
  new_address: bool,
}

#[derive(Deserialize)]
struct Spend {
  #[serde(deserialize_with = "u64_str")]
  amount: u64,
  key_image: String,
  tx_pub_key: String,
  out_index: u64,
  #[serde(default)]
  sender: Option<AddressMeta>,
}

#[derive(Deserialize)]
struct Tx {
  hash: String,
  #[serde(default)]
  timestamp: Option<String>,
  #[serde(default, deserialize_with = "u64_str_opt")]
  fee: Option<u64>,
  #[serde(default)]
  height: Option<u64>,
  #[serde(default)]
  payment_id: Option<String>,
  #[serde(default)]
  coinbase: bool,
  #[serde(default)]
  mempool: bool,
  /// The transaction's `unlock_time`: a block height below
  /// [`MAX_BLOCK_NUMBER`], a Unix time above it, 0 for none.
  #[serde(default, deserialize_with = "u64_str_opt")]
  unlock_time: Option<u64>,
  #[serde(default)]
  spent_outputs: Vec<Spend>,
  #[serde(default)]
  receives: Vec<Receive>,
}

/// Monero's `CRYPTONOTE_MAX_BLOCK_NUMBER`: `unlock_time`s below it are block
/// heights.
pub(crate) const MAX_BLOCK_NUMBER: u64 = 500_000_000;

/// One of a transaction's outputs to us, as monero-lws lists them in
/// `get_address_txs` when asked for `receives`.
#[derive(Deserialize)]
struct Receive {
  #[serde(deserialize_with = "u64_str")]
  amount: u64,
  public_key: String,
  index: u64,
  tx_pub_key: String,
  #[serde(default)]
  rct: Option<String>,
  #[serde(default)]
  recipient: Option<AddressMeta>,
}

#[derive(Deserialize)]
struct AddressTxs {
  #[serde(default)]
  transactions: Vec<Tx>,
  scanned_block_height: u64,
  start_height: u64,
  blockchain_height: u64,
}

#[derive(Deserialize)]
struct Output {
  #[serde(deserialize_with = "u64_str")]
  amount: u64,
  public_key: String,
  index: u64,
  #[serde(deserialize_with = "u64_str")]
  global_index: u64,
  #[serde(default)]
  rct: Option<String>,
  tx_hash: String,
  tx_pub_key: String,
  #[serde(default)]
  timestamp: Option<String>,
  #[serde(default)]
  height: Option<u64>,
  #[serde(default)]
  spend_key_images: Vec<String>,
  #[serde(default)]
  recipient: Option<AddressMeta>,
}

#[derive(Deserialize)]
pub struct UnspentOuts {
  #[serde(default)]
  pub per_byte_fee: u64,
  #[serde(default)]
  pub fee_mask: u64,
  #[serde(default)]
  pub fees: Vec<u64>,
  #[serde(default)]
  outputs: Vec<Output>,
}

#[derive(Deserialize)]
pub struct RandomOut {
  #[serde(deserialize_with = "u64_str")]
  pub global_index: u64,
  pub public_key: String,
  pub rct: String,
}

#[derive(Deserialize)]
pub struct RandomOutsForAmount {
  #[serde(default)]
  pub outputs: Vec<RandomOut>,
}

#[derive(Deserialize)]
struct RandomOuts {
  #[serde(default)]
  amount_outs: Vec<RandomOutsForAmount>,
}

/// `YYYY-MM-DDTHH:MM:SSZ` to Unix seconds.
fn parse_iso(s: &str) -> Option<u64> {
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

/// A lookahead the server will not scan (monero-lws answers 409 when it is
/// above its `--max-subaddresses`; another server may answer another 4xx).
/// 403 is the account's approval, not the lookahead.
fn lookahead_refused(error: &Error) -> bool {
  matches!(error.kind, ErrorKind::Status(status) if (400..500).contains(&status) && status != 403)
}

pub(crate) fn hex32(s: &str) -> Result<[u8; 32]> {
  let v = hex::decode(s).map_err(|_| Error::msg("light-wallet server sent invalid hex"))?;
  v.try_into().map_err(|_| Error::msg("light-wallet server sent a value of the wrong length"))
}

impl LwsClient {
  pub fn new(http: Http) -> Self {
    Self { http, no_feed: Arc::new(AtomicBool::new(false)) }
  }

  async fn call<T: for<'de> Deserialize<'de>>(
    &self,
    route: &str,
    body: &impl Serialize,
  ) -> Result<T> {
    let body = Zeroizing::new(serde_json::to_vec(body)?);
    let (status, response) = self.http.post(route, body.to_vec(), true, RESPONSE_LIMIT).await?;
    match status {
      200 => Ok(serde_json::from_slice(&response)?),
      // monero-lws answers 403 for an account it has not approved yet; lwsf
      // words that "Account needs approval", which MoneroWallet matches on.
      403 => Err(Error::new(ErrorKind::Status(403), "Account needs approval")),
      _ => Err(Error::new(
        ErrorKind::Status(status),
        format!(
          "light-wallet server answered HTTP {status} to {route}: {}",
          String::from_utf8_lossy(&response[..response.len().min(200)])
        ),
      )),
    }
  }

  /// Log in, creating the account if the server has none. `lookahead` asks
  /// the server to scan that many subaddresses of account 0 from the start,
  /// as lwsf does: a subaddress registered later (`upsert_subaddrs`) is only
  /// scanned from then on, so one already handed out needs to be covered
  /// here. A server whose subaddress limit is lower refuses it
  /// ([`lookahead_refused`]); the login is then retried without, and the
  /// app's own `upsert_subaddrs` takes over.
  pub async fn login(
    &self,
    address: &str,
    view_key: &str,
    generated_locally: bool,
    lookahead: u32,
  ) -> Result<bool> {
    #[derive(Serialize)]
    struct Login<'a> {
      address: &'a str,
      view_key: &'a str,
      #[serde(skip_serializing_if = "Option::is_none")]
      lookahead: Option<Lookahead>,
      create_account: bool,
      generated_locally: bool,
    }
    let request =
      |lookahead| Login { address, view_key, lookahead, create_account: true, generated_locally };
    let r: LoginResponse =
      match self.call("login", &request(Some(Lookahead::account0(lookahead)))).await {
        Ok(r) => r,
        Err(e) if lookahead_refused(&e) => self.call("login", &request(None)).await?,
        Err(e) => return Err(e),
      };
    Ok(r.new_address)
  }

  /// Ask for a rescan from `from_height` (with the same lookahead as `login`).
  /// `false` while the request waits for the server's approval, including
  /// when one is already waiting (monero-lws answers that with 403).
  pub async fn import_from(
    &self,
    address: &str,
    view_key: &str,
    from_height: u64,
    lookahead: u32,
  ) -> Result<bool> {
    #[derive(Serialize)]
    struct Import<'a> {
      address: &'a str,
      view_key: &'a str,
      from_height: u64,
      #[serde(skip_serializing_if = "Option::is_none")]
      lookahead: Option<Lookahead>,
    }
    #[derive(Deserialize)]
    struct ImportResponse {
      #[serde(default)]
      request_fulfilled: bool,
    }
    let request = |lookahead| Import { address, view_key, from_height, lookahead };
    let r: ImportResponse = match self
      .call("import_wallet_request", &request(Some(Lookahead::account0(lookahead))))
      .await
    {
      Ok(r) => r,
      Err(e) if e.kind == ErrorKind::Status(403) => return Ok(false),
      Err(e) if lookahead_refused(&e) => self.call("import_wallet_request", &request(None)).await?,
      Err(e) => return Err(e),
    };
    Ok(r.request_fulfilled)
  }

  async fn address_txs(&self, address: &str, view_key: &str) -> Result<AddressTxs> {
    #[derive(Serialize)]
    struct Req<'a> {
      address: &'a str,
      view_key: &'a str,
      receives: bool,
    }
    // `receives` makes monero-lws list each transaction's outputs to us, the
    // only place it reports those of a transaction still in the pool.
    self.call("get_address_txs", &Req { address, view_key, receives: true }).await
  }

  pub async fn unspent_outs(&self, address: &str, view_key: &str) -> Result<UnspentOuts> {
    #[derive(Serialize)]
    struct Req<'a> {
      address: &'a str,
      view_key: &'a str,
      amount: &'a str,
      mixin: u32,
      use_dust: bool,
      dust_threshold: &'a str,
    }
    self
      .call(
        "get_unspent_outs",
        // mixin 0, as lwsf asks: monero-lws drops outputs whose creating
        // transaction had fewer ring members than this, which with 15 would
        // drop every coinbase output.
        &Req { address, view_key, amount: "0", mixin: 0, use_dust: true, dust_threshold: "0" },
      )
      .await
  }

  /// `count` ring members for each of `inputs` RingCT inputs.
  pub async fn random_outs(&self, inputs: usize, count: u32) -> Result<Vec<RandomOutsForAmount>> {
    #[derive(Serialize)]
    struct Req {
      amounts: Vec<String>,
      count: u32,
    }
    let r: RandomOuts =
      self.call("get_random_outs", &Req { amounts: vec!["0".to_owned(); inputs], count }).await?;
    if r.amount_outs.len() != inputs {
      return Err(Error::msg("light-wallet server returned the wrong number of rings"));
    }
    Ok(r.amount_outs)
  }

  /// Publish. An `Err` means the outcome is unknown: the request may have
  /// reached the server and the transaction the network.
  pub async fn submit(&self, tx_hex: &str) -> Result<Submitted> {
    #[derive(Serialize)]
    struct Req<'a> {
      tx: &'a str,
    }
    #[derive(Deserialize)]
    struct Resp {
      #[serde(default)]
      status: String,
      #[serde(default)]
      reason: String,
      #[serde(default)]
      not_relayed: bool,
    }
    let body = Zeroizing::new(serde_json::to_vec(&Req { tx: tx_hex })?);
    let (status, response) =
      self.http.post("submit_raw_tx", body.to_vec(), true, RESPONSE_LIMIT).await?;
    let parsed: Option<Resp> = serde_json::from_slice(&response).ok();
    match status {
      200 => {
        let r =
          parsed.ok_or_else(|| Error::msg("light-wallet server sent an unreadable answer"))?;
        // monero-lws answers "OK", with `not_relayed` when the node kept the
        // transaction without relaying it (it may yet reach the network). An
        // answer with no status says nothing either way, so the outcome is
        // unknown, not a success.
        match r.status.as_str() {
          "OK" | "success" if r.not_relayed => {
            Err(Error::msg("the node did not relay the transaction"))
          }
          "OK" | "success" => Ok(Submitted::Accepted),
          "" => Err(Error::msg("the light-wallet server's answer had no status")),
          _ => Ok(Submitted::Rejected(if r.reason.is_empty() { r.status } else { r.reason })),
        }
      }
      // monero-lws answers 422 with the node's reason when the node refused
      // the transaction, and another 4xx when it refused the request itself.
      400..=499 => Ok(Submitted::Rejected(
        parsed
          .map(|r| if r.reason.is_empty() { r.status } else { r.reason })
          .filter(|s| !s.is_empty())
          .unwrap_or_else(|| format!("HTTP {status}")),
      )),
      _ => Err(Error::msg(format!("light-wallet server answered HTTP {status}"))),
    }
  }
}

/// What a light-wallet server said to a transaction it was given.
pub enum Submitted {
  Accepted,
  /// Refused, with the reason: it was not relayed.
  Rejected(String),
}

/// The mask and commitment of an output the server reports, checked.
///
/// `rct` is monero-lws's `commitment || encrypted mask || encrypted amount`,
/// with the mask and amount re-encrypted by the server in RingCT's original
/// (pre-compact) form whatever the output's own type; or, from other servers,
/// the commitment alone, meaning the compact mask is to be derived; or
/// "coinbase". A coinbase output's mask is 1.
fn open_commitment(
  rct: Option<&str>,
  shared: &DScalar,
  amount: u64,
  coinbase: bool,
) -> Result<DScalar> {
  let rct = rct.unwrap_or("");
  if rct.is_empty() {
    return Err(Error::msg("not a RingCT output"));
  }
  if rct == "coinbase" {
    return Ok(DScalar::ONE);
  }
  let bytes = hex::decode(rct).map_err(|_| Error::msg("invalid rct field"))?;
  let shared_bytes = Zeroizing::new(shared.to_bytes());
  let (mask, claimed) = match bytes.len() {
    96 => {
      let enc_mask: [u8; 32] = bytes[32..64].try_into().expect("32 bytes");
      let enc_amount: [u8; 32] = bytes[64..96].try_into().expect("32 bytes");
      let identity = CompressedPoint::IDENTITY.to_bytes();
      if coinbase || (enc_mask == identity && enc_amount == [0; 32]) {
        (DScalar::ONE, None)
      } else {
        // RingCT's original ecdhDecode: mask - Hs(s), amount - Hs(Hs(s)).
        let k1 = hash_to_dscalar(shared_bytes.as_slice());
        let k2 = hash_to_dscalar(&k1.to_bytes());
        let mask = DScalar::from_bytes_mod_order(enc_mask) - k1;
        let decoded = DScalar::from_bytes_mod_order(enc_amount) - k2;
        let decoded_amount =
          u64::from_le_bytes(decoded.to_bytes()[..8].try_into().expect("8 bytes"));
        if decoded_amount != amount {
          return Err(Error::msg("encrypted amount does not match the reported amount"));
        }
        (mask, Some(<[u8; 32]>::try_from(&bytes[..32]).expect("32 bytes")))
      }
    }
    32 => {
      // Compact: mask = Hs("commitment_mask" || s).
      let mut data = Zeroizing::new(b"commitment_mask".to_vec());
      data.extend_from_slice(shared_bytes.as_slice());
      (hash_to_dscalar(&data), Some(<[u8; 32]>::try_from(&bytes[..]).expect("32 bytes")))
    }
    _ => return Err(Error::msg("unrecognised rct field")),
  };
  if let Some(claimed) = claimed {
    let ours = Commitment::new(mscalar(&mask), amount).commit().compress().to_bytes();
    if ours != claimed {
      return Err(Error::msg("commitment does not open with the decrypted mask"));
    }
  }
  Ok(mask)
}

/// What an output's key opens to, checked: `(key offset, key image)`.
pub(crate) fn open_output(
  keys: &AccountKeys,
  tx_pub_key: &str,
  index: u64,
  meta: AddressMeta,
  output_key: Option<&str>,
) -> Result<(DScalar, DScalar, [u8; 32], [u8; 32])> {
  let r = dpoint(&decompress(hex32(tx_pub_key)?)?);
  let shared = keys.output_shared_scalar(&r, index);
  let offset = shared + keys.subaddress_offset(meta.maj_i, meta.min_i);
  let expected =
    (&shared * ED25519_BASEPOINT_TABLE) + keys.subaddress_spend_public(meta.maj_i, meta.min_i);
  let key = expected.compress().to_bytes();
  if let Some(reported) = output_key {
    if hex32(reported)? != key {
      return Err(Error::msg("output key does not match our keys"));
    }
  }
  let image = keys.key_image(&decompress(key)?, &offset)?;
  Ok((shared, offset, key, image))
}

/// One refresh: log in if needed, then keep the feed open, or poll a server
/// that has none.
///
/// With the feed open the server pushes every change as it happens, so a
/// refresh only checks the stream is still open and current (`feed.rs`), and
/// otherwise opens it again, which brings the whole history once more.
pub async fn sync(cell: &WalletCell, client: &LwsClient) -> Result<()> {
  let (address, view_key, logged_in, generated_locally, lookahead, current) = cell.with(|w| {
    Ok((
      w.keys.address(0, 0)?.to_string(),
      Zeroizing::new(w.keys.secret_view_hex()),
      w.lws_logged_in,
      w.data.restore_height.is_none(),
      w.data.max_subaddress.saturating_add(SUBADDRESS_LOOKAHEAD),
      w.lws_feed.as_ref().is_some_and(|feed| feed.is_current(&w.data)),
    ))
  })?;

  // The feed only logs in to an account that exists; this creates it, and
  // answers whether the server has approved it.
  if !logged_in {
    client.login(&address, &view_key, generated_locally, lookahead).await?;
    cell.with(|w| {
      w.lws_logged_in = true;
      Ok(())
    })?;
  }

  if client.no_feed.load(Ordering::Relaxed) {
    return poll(cell, client, &address, &view_key, lookahead).await;
  }
  if current {
    return Ok(());
  }
  match feed::start(cell, &client.http, false).await {
    Ok(Opened::Streaming) => Ok(()),
    // A restore from before the account's start on this server needs a
    // rescan request (the history carries the start). A server that
    // approves them by hand leaves it pending; lwsf words that "awaiting
    // approval", which MoneroWallet matches on.
    Ok(Opened::NeedsRescan) => {
      let restore = cell.with(|w| Ok(w.data.restore_height.unwrap_or(0)))?;
      if !client.import_from(&address, &view_key, restore, lookahead).await? {
        return Err(Error::msg("Import request awaiting approval"));
      }
      feed::start(cell, &client.http, true).await.map(|_| ())
    }
    // Any answer but the upgrade: an older server (monero-lws's releases up
    // to v1.0.5 have no feed), a disabled one, or a proxy without
    // websockets. Poll for as long as this connection lasts.
    Err(e) if matches!(e.kind, ErrorKind::Status(_)) => {
      client.no_feed.store(true, Ordering::Relaxed);
      poll(cell, client, &address, &view_key, lookahead).await
    }
    Err(e) => Err(e),
  }
}

/// One refresh without the feed: rebuild outputs and history from the
/// server's lists.
async fn poll(
  cell: &WalletCell,
  client: &LwsClient,
  address: &str,
  view_key: &str,
  lookahead: u32,
) -> Result<()> {
  let restore = cell.with(|w| Ok(w.data.restore_height))?;
  let mut txs = client.address_txs(address, view_key).await?;
  // A restore from before the account's start on this server needs a rescan
  // request (monero-lws's login answer carries no start height, so it is read
  // here), as with the feed.
  if let Some(restore) = restore {
    if restore < txs.start_height {
      if !client.import_from(address, view_key, restore, lookahead).await? {
        return Err(Error::msg("Import request awaiting approval"));
      }
      txs = client.address_txs(address, view_key).await?;
    }
  }
  let outs = client.unspent_outs(address, view_key).await?;
  cell.with(|w| apply(w, txs, outs))
}

fn apply(wallet: &mut Wallet, txs: AddressTxs, outs: UnspentOuts) -> Result<()> {
  let keys = &wallet.keys;
  // Every figure from the server is added with saturation: the crate panics
  // on overflow, and a made-up height or amount must not stop refreshes or
  // break every later balance call.
  let chain_height = txs.blockchain_height.saturating_add(1);

  // Which transactions the server places at which height, for spends.
  let tx_heights: BTreeMap<&str, Option<u64>> = txs
    .transactions
    .iter()
    .map(|t| (t.hash.as_str(), if t.mempool { None } else { t.height }))
    .collect();
  let coinbase: BTreeSet<&str> =
    txs.transactions.iter().filter(|t| t.coinbase).map(|t| t.hash.as_str()).collect();
  let unlock_times: BTreeMap<&str, u64> =
    txs.transactions.iter().map(|t| (t.hash.as_str(), t.unlock_time.unwrap_or(0))).collect();
  // As node mode does (monero-oxide's `Timelocked` advises it): outputs with
  // an additional timelock are ignored, except a miner transaction's, whose
  // `unlock_time` is the usual coinbase lock.
  let timelocked =
    |hash: &str| !coinbase.contains(hash) && unlock_times.get(hash).copied().unwrap_or(0) != 0;

  // Verified spends: key image -> (tx hash, height).
  let mut spends: BTreeMap<[u8; 32], (String, Option<u64>)> = BTreeMap::new();
  let mut spent_by_tx: BTreeMap<String, u64> = BTreeMap::new();
  for tx in &txs.transactions {
    for spend in &tx.spent_outputs {
      let meta = spend.sender.unwrap_or_default();
      let Ok((.., image)) = open_output(keys, &spend.tx_pub_key, spend.out_index, meta, None)
      else {
        continue;
      };
      if hex32(&spend.key_image).ok() == Some(image) && !spends.contains_key(&image) {
        spends
          .insert(image, (tx.hash.clone(), tx_heights.get(tx.hash.as_str()).copied().flatten()));
        let spent = spent_by_tx.entry(tx.hash.clone()).or_default();
        *spent = spent.saturating_add(spend.amount);
      }
    }
  }

  let mut outputs = Vec::with_capacity(outs.outputs.len());
  let mut received: BTreeMap<String, (u64, BTreeSet<u32>, u32)> = BTreeMap::new();
  let mut seen_keys = BTreeSet::new();
  for out in &outs.outputs {
    if timelocked(&out.tx_hash) {
      continue;
    }
    let meta = out.recipient.unwrap_or_default();
    let is_coinbase = coinbase.contains(out.tx_hash.as_str());
    let opened = open_output(keys, &out.tx_pub_key, out.index, meta, Some(&out.public_key))
      .and_then(|(shared, offset, key, image)| {
        open_commitment(out.rct.as_deref(), &shared, out.amount, is_coinbase)
          .map(|mask| (offset, key, image, mask))
      });
    let Ok((offset, key, image, mask)) = opened else { continue };
    let burnt = !seen_keys.insert(key);

    let height =
      out.height.filter(|_| tx_heights.get(out.tx_hash.as_str()).copied().flatten().is_some());
    let unlock_time = unlock_times.get(out.tx_hash.as_str()).copied().unwrap_or(0);
    let spent = spends.get(&image).map(|(tx, height)| SpentBy { tx: tx.clone(), height: *height });
    if !burnt {
      let entry = received.entry(out.tx_hash.clone()).or_insert((0, BTreeSet::new(), meta.maj_i));
      entry.0 = entry.0.saturating_add(out.amount);
      entry.1.insert(meta.min_i);
    }
    let _ = &out.spend_key_images;
    let _ = &out.timestamp;
    outputs.push(OwnedOutput {
      tx: out.tx_hash.clone(),
      index_in_tx: out.index,
      global_index: out.global_index,
      amount: out.amount,
      height,
      unlock_height: height.map_or(u64::MAX, |h| unlock_height(h, is_coinbase, unlock_time)),
      account: meta.maj_i,
      subaddress: meta.min_i,
      output_key: hex::encode(key),
      key_offset: Zeroizing::new(hex::encode(offset.to_bytes())),
      mask: Zeroizing::new(hex::encode(mask.to_bytes())),
      key_image: hex::encode(image),
      wallet_output: None,
      spent,
      burnt,
      spend_candidates: vec![],
    });
  }

  // Payments still in the pool. `get_unspent_outs` lists mined outputs only;
  // these come from `receives` and are checked the same way. They count
  // towards the transaction's history entry alone: neither spendable nor in
  // the balance until mined, as wallet2 treats pool payments.
  for tx in txs.transactions.iter().filter(|t| t.mempool) {
    // Mined between the two requests: already counted from the unspent list.
    if received.contains_key(&tx.hash) || timelocked(&tx.hash) {
      continue;
    }
    for out in &tx.receives {
      let meta = out.recipient.unwrap_or_default();
      let opened = open_output(keys, &out.tx_pub_key, out.index, meta, Some(&out.public_key))
        .and_then(|(shared, _, key, _)| {
          open_commitment(out.rct.as_deref(), &shared, out.amount, false).map(|_| key)
        });
      let Ok(key) = opened else { continue };
      if !seen_keys.insert(key) {
        continue;
      }
      let entry = received.entry(tx.hash.clone()).or_insert((0, BTreeSet::new(), meta.maj_i));
      entry.0 = entry.0.saturating_add(out.amount);
      entry.1.insert(meta.min_i);
    }
  }

  let mut chain_txs = BTreeMap::new();
  for tx in &txs.transactions {
    let (got, subaddresses, account) = received.remove(&tx.hash).unwrap_or_default();
    let spent = spent_by_tx.get(&tx.hash).copied().unwrap_or(0);
    // A ring that merely included one of our outputs: not ours.
    if got == 0 && spent == 0 {
      continue;
    }
    let payment_id = tx.payment_id.clone().unwrap_or_default();
    chain_txs.insert(
      tx.hash.clone(),
      ChainTx {
        hash: tx.hash.clone(),
        height: if tx.mempool { None } else { tx.height },
        timestamp: tx.timestamp.as_deref().and_then(parse_iso).unwrap_or(0),
        received: got,
        spent,
        fee: tx.fee.unwrap_or(0),
        account,
        subaddresses,
        payment_id: if payment_id.chars().all(|c| c == '0') { String::new() } else { payment_id },
        coinbase: tx.coinbase,
      },
    );
  }

  wallet.data.outputs = outputs;
  wallet.data.txs = chain_txs;
  wallet.data.lws.start_height = Some(txs.start_height);
  wallet.data.lws.scanned_height = txs.scanned_block_height;
  wallet.data.lws.blockchain_height = txs.blockchain_height;
  wallet.data.synced_height = txs.scanned_block_height.saturating_add(1);
  wallet.daemon_height = chain_height;
  if wallet.data.restore_height.is_none() {
    wallet.data.restore_height = Some(txs.start_height);
  }
  wallet.lws_fees = Some((outs.per_byte_fee, outs.fee_mask, outs.fees));
  // The server lists pool transactions too, so what it does not list is in
  // neither the chain nor the pool.
  wallet.data.settle_sent(crate::state::now(), chain_height, Some(&BTreeSet::new()));
  Ok(())
}

#[cfg(test)]
mod tests {
  use super::*;
  use crate::state::{Mode, SeedRecord, SentTx, WalletData};
  use monero_wallet::address::Network;
  use rand_core::{OsRng, RngCore as _};
  use serde_json::{json, Value};

  fn random_scalar() -> DScalar {
    let mut wide = [0u8; 64];
    OsRng.fill_bytes(&mut wide);
    DScalar::from_bytes_mod_order_wide(&wide)
  }

  fn wallet() -> Wallet {
    let mut spend = Zeroizing::new([0u8; 32]);
    OsRng.fill_bytes(spend.as_mut());
    let keys = AccountKeys::from_spend_bytes(spend, Network::Testnet).unwrap();
    let data = WalletData::new(
      1,
      Mode::Lws,
      keys.secret_spend_bytes().map(|s| Zeroizing::new(hex::encode(*s))),
      Zeroizing::new(keys.secret_view_hex()),
      SeedRecord::None,
      Some(100),
    );
    Wallet {
      path: std::path::PathBuf::new(),
      keys,
      data,
      file_key: None,
      background_key: None,
      background_mode: false,
      daemon_height: 0,
      lws_logged_in: true,
      lws_fees: None,
      lws_feed: None,
      ca_pem: None,
      endpoint: None,
      conn: None,
      connected: false,
      pool: Default::default(),
    }
  }

  /// An output paying `amount` to subaddress `(0, minor)` of `keys`, as
  /// monero-lws lists it: the mask and amount re-encrypted in RingCT's
  /// original form behind the commitment.
  fn output_to(keys: &AccountKeys, amount: u64, minor: u32) -> Value {
    let r = &random_scalar() * ED25519_BASEPOINT_TABLE;
    let shared = keys.output_shared_scalar(&r, 0);
    let key = (&shared * ED25519_BASEPOINT_TABLE) + keys.subaddress_spend_public(0, minor);
    let mask = random_scalar();
    let k1 = hash_to_dscalar(&shared.to_bytes());
    let k2 = hash_to_dscalar(&k1.to_bytes());
    let mut rct = Commitment::new(mscalar(&mask), amount).commit().compress().to_bytes().to_vec();
    rct.extend_from_slice(&(mask + k1).to_bytes());
    rct.extend_from_slice(&(DScalar::from(amount) + k2).to_bytes());
    json!({
      "amount": amount.to_string(),
      "public_key": hex::encode(key.compress().to_bytes()),
      "index": 0,
      "global_index": "0",
      "tx_pub_key": hex::encode(r.compress().to_bytes()),
      "rct": hex::encode(rct),
      "recipient": {"maj_i": 0, "min_i": minor},
    })
  }

  fn address_txs(transactions: Value) -> AddressTxs {
    serde_json::from_value(json!({
      "transactions": transactions,
      "scanned_block_height": 1_000,
      "start_height": 100,
      "blockchain_height": 1_000,
    }))
    .unwrap()
  }

  fn unspent(outputs: Value) -> UnspentOuts {
    serde_json::from_value(json!({"per_byte_fee": 20, "fee_mask": 10_000, "outputs": outputs}))
      .unwrap()
  }

  #[test]
  fn a_pool_payment_is_shown_pending_but_not_counted() {
    let mut w = wallet();
    let paid = output_to(&w.keys, 70_000, 2);
    let mut forged = output_to(&w.keys, 1_000_000, 0);
    forged["public_key"] = json!(hex::encode([0x58; 32]));
    let mut inflated = output_to(&w.keys, 5_000, 0);
    inflated["amount"] = json!("5000000");
    let txs = address_txs(json!([{
      "hash": "aa".repeat(32), "mempool": true, "total_received": "6070000",
      "receives": [paid, forged, inflated],
    }]));

    apply(&mut w, txs, unspent(json!([]))).unwrap();

    let tx = &w.data.txs[&"aa".repeat(32)];
    assert_eq!((tx.height, tx.received), (None, 70_000));
    assert_eq!(tx.subaddresses, BTreeSet::from([2]));
    assert!(w.data.outputs.is_empty());
    assert_eq!(w.data.balance(), 0);
    let history = w.history(false);
    assert_eq!(history[0]["isPending"], json!(true));
    assert_eq!(history[0]["direction"], json!(0));
    assert_eq!(history[0]["amount"], json!("70000"));
  }

  #[test]
  fn a_payment_mined_between_the_two_requests_counts_once() {
    let mut w = wallet();
    let paid = output_to(&w.keys, 70_000, 0);
    let mut mined = paid.clone();
    mined["tx_hash"] = json!("bb".repeat(32));
    mined["height"] = json!(1_000);
    let txs = address_txs(json!([{
      "hash": "bb".repeat(32), "mempool": true, "receives": [paid],
    }]));

    apply(&mut w, txs, unspent(json!([mined]))).unwrap();

    assert_eq!(w.data.txs[&"bb".repeat(32)].received, 70_000);
    assert_eq!(w.data.outputs.len(), 1);
  }

  #[test]
  fn a_send_listed_in_the_pool_keeps_its_change_in_the_balance() {
    let mut w = wallet();
    let hash = "cc".repeat(32);
    w.data.sent.insert(
      hash.clone(),
      SentTx {
        hash: hash.clone(),
        tx_key: Zeroizing::new(String::new()),
        destinations: vec![],
        amount: 10_000,
        fee: 100,
        change: 40_000,
        sent_at: 0,
        key_images: vec![],
        sent_height: 0,
        failed: false,
      },
    );
    let listed = |height| ChainTx { hash: hash.clone(), height, ..Default::default() };

    w.data.txs.insert(hash.clone(), listed(None));
    assert_eq!(w.data.balance(), 40_000);

    w.data.txs.insert(hash.clone(), listed(Some(1_000)));
    assert_eq!(w.data.balance(), 0);
  }

  /// `output_to`'s output as `get_unspent_outs` lists it.
  fn unspent_output(output: &Value, tx: &str, height: u64) -> Value {
    let mut out = output.clone();
    out["tx_hash"] = json!(tx);
    out["height"] = json!(height);
    out
  }

  #[test]
  fn a_timelocked_payment_is_ignored_as_in_node_mode() {
    let mut w = wallet();
    let (locked, plain) = ("aa".repeat(32), "bb".repeat(32));
    let txs = address_txs(json!([
      {"hash": locked, "height": 900, "unlock_time": 3_000_000, "mempool": false},
      {"hash": plain, "height": 900, "unlock_time": 0, "mempool": false},
      {"hash": "cc".repeat(32), "mempool": true, "unlock_time": 2_000,
       "receives": [output_to(&w.keys, 30_000, 0)]},
    ]));
    let outs = unspent(json!([
      unspent_output(&output_to(&w.keys, 1_000_000, 0), &locked, 900),
      unspent_output(&output_to(&w.keys, 70_000, 0), &plain, 900),
    ]));

    apply(&mut w, txs, outs).unwrap();

    assert_eq!(w.data.outputs.len(), 1);
    assert_eq!(w.data.outputs[0].tx, plain);
    assert_eq!(w.data.txs.keys().cloned().collect::<Vec<_>>(), vec![plain]);
    assert_eq!(w.data.balance(), 70_000);
  }

  #[test]
  fn a_coinbase_output_unlocks_at_its_unlock_time() {
    let mut w = wallet();
    let hash = "aa".repeat(32);
    let txs = address_txs(json!([
      {"hash": hash, "height": 900, "unlock_time": 1_000, "coinbase": true, "mempool": false},
    ]));
    let outs = unspent(json!([unspent_output(&output_to(&w.keys, 600_000, 0), &hash, 900)]));
    apply(&mut w, txs, outs).unwrap();
    assert_eq!(w.data.outputs[0].unlock_height, 1_000, "not 900 + 60");
  }

  #[test]
  fn figures_that_overflow_saturate_instead_of_panicking() {
    let mut w = wallet();
    let (a, b) = ("aa".repeat(32), "bb".repeat(32));
    let mut txs = address_txs(json!([
      {"hash": a, "height": 900, "mempool": false},
      {"hash": b, "height": 901, "mempool": false},
    ]));
    txs.blockchain_height = u64::MAX;
    txs.scanned_block_height = u64::MAX;
    // Each opens with the wallet's keys; together they overflow a u64.
    let huge = u64::MAX / 2 + 1;
    let outs = unspent(json!([
      unspent_output(&output_to(&w.keys, huge, 0), &a, 900),
      unspent_output(&output_to(&w.keys, huge, 0), &b, 901),
    ]));
    apply(&mut w, txs, outs).unwrap();
    assert_eq!(w.data.outputs.len(), 2);
    assert_eq!(w.data.balance(), u64::MAX);
    assert_eq!(w.data.synced_height, u64::MAX);
  }

  #[test]
  fn a_send_the_server_stops_listing_is_given_up() {
    let mut w = wallet();
    let output = output_to(&w.keys, 5_000_000, 0);
    let paid = "aa".repeat(32);
    let (.., image) = open_output(
      &w.keys,
      output["tx_pub_key"].as_str().unwrap(),
      0,
      AddressMeta::default(),
      Some(output["public_key"].as_str().unwrap()),
    )
    .unwrap();
    let sent = "5e".repeat(32);
    w.data.sent.insert(
      sent.clone(),
      SentTx {
        hash: sent.clone(),
        tx_key: Zeroizing::new(String::new()),
        destinations: vec![],
        amount: 1_000_000,
        fee: 30_000,
        change: 3_970_000,
        sent_at: 0,
        key_images: vec![hex::encode(image)],
        sent_height: 0,
        failed: false,
      },
    );
    let listed = |with_send: bool| {
      let mut list = vec![json!({"hash": paid, "height": 900, "mempool": false})];
      if with_send {
        list.push(json!({
          "hash": sent, "mempool": true,
          "spent_outputs": [{
            "amount": "5000000", "key_image": hex::encode(image),
            "tx_pub_key": output["tx_pub_key"], "out_index": 0,
          }],
        }));
      }
      address_txs(Value::Array(list))
    };
    let outs = || unspent(json!([unspent_output(&output, &paid, 900)]));

    // Listed in the pool: still waiting, its input reserved, its change counted.
    apply(&mut w, listed(true), outs()).unwrap();
    assert!(!w.data.sent[&sent].failed);
    assert_eq!(w.data.balance(), 3_970_000);

    // Gone from the list long after it was sent: given up, its input free.
    apply(&mut w, listed(false), outs()).unwrap();
    assert!(w.data.sent[&sent].failed);
    assert!(w.data.pending_key_images().is_empty());
    assert_eq!(w.data.balance(), 5_000_000);
    let history = w.history(false);
    let entry = history.as_array().unwrap().iter().find(|t| t["hash"] == sent.as_str()).unwrap();
    assert_eq!(entry["isFailed"], json!(true));

    // Back in the pool: waiting again.
    apply(&mut w, listed(true), outs()).unwrap();
    assert!(!w.data.sent[&sent].failed);
  }

  #[test]
  fn iso_timestamps() {
    assert_eq!(parse_iso("1970-01-01T00:00:00Z"), Some(0));
    assert_eq!(parse_iso("2026-11-25T18:00:00Z"), Some(1_795_629_600));
    assert_eq!(parse_iso("garbage"), None);
  }

  /// A light-wallet server that answers `login` and `import_wallet_request`
  /// with `with_lookahead` when the request carries a lookahead and
  /// `without` otherwise, and counts the requests.
  async fn server(
    with_lookahead: u16,
    without: u16,
  ) -> (LwsClient, std::sync::Arc<std::sync::atomic::AtomicUsize>) {
    use std::sync::{atomic::AtomicUsize, Arc};
    let requests = Arc::new(AtomicUsize::new(0));
    let counted = requests.clone();
    let port = crate::test_support::serve(Arc::new(move |_route, body| {
      counted.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
      let has_lookahead = String::from_utf8_lossy(body).contains("lookahead");
      let status = if has_lookahead { with_lookahead } else { without };
      let answer = json!({"new_address": false, "request_fulfilled": true});
      (status, answer.to_string().into_bytes())
    }))
    .await;
    let http = Http::new(&format!("http://127.0.0.1:{port}"), "", None).unwrap();
    (LwsClient::new(http), requests)
  }

  fn count(requests: &std::sync::atomic::AtomicUsize) -> usize {
    requests.load(std::sync::atomic::Ordering::SeqCst)
  }

  #[tokio::test]
  async fn a_refused_lookahead_is_dropped_and_the_request_repeated() {
    // monero-lws answers 409 to a lookahead above its limit.
    let (client, requests) = server(409, 200).await;
    assert!(!client.login("addr", "view", false, 250).await.unwrap());
    assert_eq!(count(&requests), 2);
    assert!(client.import_from("addr", "view", 1000, 250).await.unwrap());
    assert_eq!(count(&requests), 4);
  }

  #[tokio::test]
  async fn an_unapproved_account_or_a_server_error_is_not_retried() {
    let (client, requests) = server(403, 200).await;
    let error = client.login("addr", "view", false, 250).await.unwrap_err();
    assert_eq!(error.message, "Account needs approval");
    assert_eq!(count(&requests), 1);

    let (client, requests) = server(500, 200).await;
    assert!(client.login("addr", "view", false, 250).await.is_err());
    assert_eq!(count(&requests), 1);
  }

  #[tokio::test]
  async fn an_import_already_waiting_for_approval_is_pending() {
    // monero-lws answers 403 to a second request while one waits.
    let (client, requests) = server(403, 200).await;
    assert!(!client.import_from("addr", "view", 1000, 250).await.unwrap());
    assert_eq!(count(&requests), 1);
  }

  #[tokio::test]
  async fn only_an_ok_broadcast_is_accepted() {
    let submit = |answer: Value| async move {
      let port = crate::test_support::serve(std::sync::Arc::new(move |_route, _body| {
        (200, answer.to_string().into_bytes())
      }))
      .await;
      let http = Http::new(&format!("http://127.0.0.1:{port}"), "", None).unwrap();
      LwsClient::new(http).submit("00").await
    };
    assert!(matches!(submit(json!({"status": "OK"})).await, Ok(Submitted::Accepted)));
    // No status: unknown, so the send is kept and settled later.
    assert!(submit(json!({})).await.is_err());
    // Kept by the node but not relayed: unknown too.
    assert!(submit(json!({"status": "OK", "not_relayed": true})).await.is_err());
    let refused = submit(json!({"status": "Failed", "reason": "double spend"})).await;
    assert!(matches!(refused, Ok(Submitted::Rejected(reason)) if reason == "double spend"));
  }
}
