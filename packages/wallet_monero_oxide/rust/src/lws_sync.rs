//! Light-wallet mode: a wallet's outputs and history rebuilt from a
//! light-wallet server's answers, and every answer checked against the
//! wallet's keys using monero-oxide's primitives.
//!
//! The REST API (monero-patina) logs in (creating the account), asks for
//! rescans, fees and decoys, and publishes. What the wallet owns comes from the
//! server's `/feed` websocket (`feed.rs`) where it has one, and otherwise from
//! polling `get_address_txs` and `get_unspent_outs` here, at every refresh.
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
//! - Outputs with an additional timelock (but for a miner's usual one), and
//!   those of version 1 transactions, which have no commitment, are kept apart
//!   and not sent, as in node mode.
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
use zeroize::Zeroizing;

use monero_patina::{unix_time, AddressMeta, AddressTxs, UnspentOuts};
use monero_wallet::ed25519::{Commitment, CompressedPoint};

use crate::{
  error::{Error, ErrorKind, Result},
  feed::{self, unlock_height, Opened},
  http::Http,
  keys::{decompress, dpoint, hash_to_dscalar, mscalar, AccountKeys},
  node::window_for,
  state::{count_outputs, worth_by_key, ChainTx, OutputKind, OwnedOutput, SpentBy, MAX_SUBADDRESS},
  wallet::{Session, Wallet},
};

/// Monero's `CRYPTONOTE_MAX_BLOCK_NUMBER`: `unlock_time`s below it are block
/// heights.
pub(crate) const MAX_BLOCK_NUMBER: u64 = 500_000_000;

/// One light-wallet server connection.
#[derive(Clone)]
pub struct LwsClient {
  /// The REST API and the `/feed` websocket, over the same HTTP client as the
  /// daemon.
  pub api: monero_patina::Client<Http>,
  /// The server refused the `/feed` upgrade on this connection: poll.
  no_feed: Arc<AtomicBool>,
}

impl LwsClient {
  pub fn new(http: Http) -> Self {
    Self { api: monero_patina::Client::new(http), no_feed: Arc::new(AtomicBool::new(false)) }
  }
}

pub(crate) fn hex32(s: &str) -> Result<[u8; 32]> {
  let v = hex::decode(s).map_err(|_| Error::msg("light-wallet server sent invalid hex"))?;
  v.try_into().map_err(|_| Error::msg("light-wallet server sent a value of the wrong length"))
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

/// Which subaddress the server says an output was paid to, unless it is past
/// [`MAX_SUBADDRESS`]: the wallet hands out none there, asks for none to be
/// scanned, and does not name its address. One that is merely higher than this
/// device knows of is kept: another with the same seed can have handed it out.
pub(crate) fn within_limit(recipient: Option<AddressMeta>) -> Result<AddressMeta> {
  let meta = recipient.unwrap_or_default();
  if meta.min_i > MAX_SUBADDRESS {
    return Err(Error::msg("an output to a subaddress no wallet reaches"));
  }
  Ok(meta)
}

/// What an output's key opens to, checked: `(shared secret, key offset, output
/// key, key image)`. The key image needs the spend key, so a view-only wallet
/// gets `None` and still keeps every output it can open.
pub(crate) type OpenedOutput = (DScalar, DScalar, [u8; 32], Option<[u8; 32]>);

/// Opens an output's key; see [`OpenedOutput`].
pub(crate) fn open_output(
  keys: &AccountKeys,
  tx_pub_key: &str,
  index: u64,
  meta: AddressMeta,
  output_key: Option<&str>,
) -> Result<OpenedOutput> {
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
  let image =
    if keys.has_spend() { Some(keys.key_image(&decompress(key)?, &offset)?) } else { None };
  Ok((shared, offset, key, image))
}

/// One refresh: log in if needed, then keep the feed open, or poll a server
/// that has none.
///
/// With the feed open the server pushes every change as it happens, so a
/// refresh only checks the stream is still open and current (`feed.rs`), and
/// otherwise opens it again, which brings the whole history once more.
pub async fn sync(cell: &Session<'_>, client: &LwsClient) -> Result<()> {
  // The subaddresses the server is asked to scan: node mode's window, which goes
  // as far beyond the highest handed out as lwsf asked for (wallet2's 200). lwsf
  // also asked for 50 accounts; this wallet has one, so the request is for
  // account 0 alone, which a server's cap (monero-lws's `--max-subaddresses`, on
  // accounts times subaddresses) allows more easily. A server that refuses it
  // still gets the request again without one.
  let (address, view_key, logged_in, generated_locally, lookahead, current) = cell.with(|w| {
    Ok((
      w.keys.address(0, 0)?.to_string(),
      Zeroizing::new(w.keys.secret_view_hex()),
      w.lws_logged_in,
      w.data.restore_height.is_none(),
      window_for(w.data.max_subaddress),
      w.lws_feed.as_ref().filter(|feed| feed.is_current(&w.data)).map(|feed| feed.awaiting_rescan),
    ))
  })?;

  // The feed only logs in to an account that exists; this creates it, and
  // answers whether the server has approved it.
  if !logged_in {
    client.api.login(&address, &view_key, generated_locally, lookahead).await?;
    cell.with(|w| {
      w.lws_logged_in = true;
      Ok(())
    })?;
  }

  if client.no_feed.load(Ordering::Relaxed) {
    return poll(cell, client, &address, &view_key, lookahead).await;
  }
  match current {
    Some(false) => return Ok(()),
    Some(true) => {}
    None => match feed::start(cell, &client.api).await {
      Ok(Opened::Whole) => return Ok(()),
      Ok(Opened::StartsLate) => {}
      // Any answer but the upgrade: an older server (monero-lws's releases up
      // to v1.0.5 have no feed), a disabled one, or a proxy without
      // websockets. Poll for as long as this connection lasts.
      Err(e) if matches!(e.kind, ErrorKind::Status(_)) => {
        client.no_feed.store(true, Ordering::Relaxed);
        return poll(cell, client, &address, &view_key, lookahead).await;
      }
      Err(e) => return Err(e),
    },
  }
  // The history starts after the wallet does. What there is of it shows
  // meanwhile, as in lwsf; the server may leave the request to its operator,
  // for days or for good.
  let approved = rescan(cell, client, &address, &view_key, lookahead).await;
  cell.with(|w| {
    if let Some(feed) = &mut w.lws_feed {
      feed.awaiting_rescan = approved.is_err();
    }
    Ok(())
  })?;
  approved?;
  // Once for each connection: the server may still answer with its old start.
  feed::start(cell, &client.api).await.map(|_| ())
}

/// Ask for the history from before the account's start on this server, which
/// a wallet restored from an earlier height needs. A server that approves
/// these by hand leaves it pending; lwsf words that "awaiting approval", which
/// MoneroWallet matches on.
async fn rescan(
  cell: &Session<'_>,
  client: &LwsClient,
  address: &str,
  view_key: &str,
  lookahead: u32,
) -> Result<()> {
  let restore = cell.with(|w| Ok(w.data.restore_height.unwrap_or(0)))?;
  if client.api.import_from(address, view_key, restore, lookahead).await? {
    return Ok(());
  }
  Err(Error::new(ErrorKind::AwaitingApproval, "Import request awaiting approval"))
}

/// One refresh without the feed: rebuild outputs and history from the
/// server's lists.
async fn poll(
  cell: &Session<'_>,
  client: &LwsClient,
  address: &str,
  view_key: &str,
  lookahead: u32,
) -> Result<()> {
  let restore = cell.with(|w| Ok(w.data.restore_height))?;
  let fetch = || async {
    let txs = client.api.address_txs(address, view_key).await?;
    let outs = client.api.unspent_outs(address, view_key).await?;
    let start = txs.start_height;
    cell.with(|w| apply(w, txs, outs)).map(|()| start)
  };
  let start = fetch().await?;
  // monero-lws's login answer carries no start height, so it is read here, as
  // with the feed.
  if restore.is_some_and(|restore| restore < start) {
    rescan(cell, client, address, view_key, lookahead).await?;
    fetch().await?;
  }
  Ok(())
}

/// What a transaction spent of ours, as the wallet shows it. A view-only wallet
/// cannot check a key image, so a transaction that pays it and lists possible
/// spends of its outputs may be its own send, whose change came back: shown as
/// outgoing (at least what came back was spent), never as a payment received.
/// The other case, someone's ring that used one of our outputs as a decoy, is
/// shown the same way; the cost is a missed alert for that rare payment.
pub(crate) fn shown_spent(view_only: bool, received: u64, spent: u64, lists_spends: bool) -> u64 {
  if view_only && received > 0 && lists_spends {
    spent.max(received)
  } else {
    spent
  }
}

fn apply(wallet: &mut Wallet, txs: AddressTxs, outs: UnspentOuts) -> Result<()> {
  let keys = &wallet.keys;
  let view_only = !keys.has_spend();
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
  // As in node mode, an additional timelock makes an output one that is not
  // sent. A miner transaction's `unlock_time` is the usual coinbase lock.
  let timelocked =
    |hash: &str| !coinbase.contains(hash) && unlock_times.get(hash).copied().unwrap_or(0) != 0;

  // Verified spends: key image -> (tx hash, height).
  let mut spends: BTreeMap<[u8; 32], (String, Option<u64>)> = BTreeMap::new();
  let mut spent_by_tx: BTreeMap<String, u64> = BTreeMap::new();
  for tx in &txs.transactions {
    for spend in &tx.spent_outputs {
      let opened = within_limit(spend.sender)
        .and_then(|meta| open_output(keys, &spend.tx_pub_key, spend.out_index, meta, None));
      let Ok((.., Some(image))) = opened else { continue };
      if hex32(&spend.key_image).ok() == Some(image) && !spends.contains_key(&image) {
        spends
          .insert(image, (tx.hash.clone(), tx_heights.get(tx.hash.as_str()).copied().flatten()));
        let spent = spent_by_tx.entry(tx.hash.clone()).or_default();
        *spent = spent.saturating_add(spend.amount);
      }
    }
  }

  let mut outputs = Vec::with_capacity(outs.outputs.len());
  for out in &outs.outputs {
    let Ok(meta) = within_limit(out.recipient) else { continue };
    let is_coinbase = coinbase.contains(out.tx_hash.as_str());
    // With no commitment it is a version 1 output, its amount in the open.
    let old = out.rct.as_deref().is_none_or(str::is_empty);
    let opened = open_output(keys, &out.tx_pub_key, out.index, meta, Some(&out.public_key))
      .and_then(|(shared, offset, key, image)| {
        if old {
          return Ok((offset, key, image, Zeroizing::default()));
        }
        open_commitment(out.rct.as_deref(), &shared, out.amount, is_coinbase)
          .map(|mask| (offset, key, image, Zeroizing::new(hex::encode(mask.to_bytes()))))
      });
    let Ok((offset, key, image, mask)) = opened else { continue };

    let height =
      out.height.filter(|_| tx_heights.get(out.tx_hash.as_str()).copied().flatten().is_some());
    let unlock_time = unlock_times.get(out.tx_hash.as_str()).copied().unwrap_or(0);
    let spent = image
      .and_then(|image| spends.get(&image))
      .map(|(tx, height)| SpentBy { tx: tx.clone(), height: *height });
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
      mask,
      key_image: image.map(hex::encode).unwrap_or_default(),
      kind: match (old, timelocked(&out.tx_hash)) {
        (true, _) => OutputKind::Old,
        (false, true) => OutputKind::TimeLocked,
        (false, false) => OutputKind::RingCt,
      },
      time_lock: if timelocked(&out.tx_hash) { unlock_time } else { 0 },
      spent,
      burnt: false,
      spend_candidates: vec![],
    });
  }

  // Of outputs that share a key, one counts: node mode's rule.
  let credits = count_outputs(&mut outputs, &wallet.data.sent);
  let mut received: BTreeMap<String, (u64, BTreeSet<u32>, u32)> = BTreeMap::new();
  for (i, output) in outputs.iter().enumerate() {
    if !output.kind.is_sendable() {
      continue;
    }
    let credit = credits.get(&i).copied().unwrap_or(output.amount);
    if credit > 0 || !output.burnt {
      let entry = received.entry(output.tx.clone()).or_insert((0, BTreeSet::new(), output.account));
      entry.0 = entry.0.saturating_add(credit);
      entry.1.insert(output.subaddress);
    }
  }

  // Payments still in the pool. `get_unspent_outs` lists mined outputs only;
  // these come from `receives` and are checked the same way. They count
  // towards the transaction's history entry alone: neither spendable nor in
  // the balance until mined, as wallet2 treats pool payments.
  let mut worth = worth_by_key(&outputs, &wallet.data.sent);
  for tx in txs.transactions.iter().filter(|t| t.mempool) {
    // Mined between the two requests: already counted from the unspent list.
    if received.contains_key(&tx.hash) || timelocked(&tx.hash) {
      continue;
    }
    for out in &tx.receives {
      let Ok(meta) = within_limit(out.recipient) else { continue };
      let opened = open_output(keys, &out.tx_pub_key, out.index, meta, Some(&out.public_key))
        .and_then(|(shared, _, key, _)| {
          open_commitment(out.rct.as_deref(), &shared, out.amount, false).map(|_| key)
        });
      let Ok(key) = opened else { continue };
      let before = worth.get(&key).copied().unwrap_or(0);
      if out.amount <= before {
        continue;
      }
      worth.insert(key, out.amount);
      let entry = received.entry(tx.hash.clone()).or_insert((0, BTreeSet::new(), meta.maj_i));
      entry.0 = entry.0.saturating_add(out.amount - before);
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
    let spent = shown_spent(view_only, got, spent, !tx.spent_outputs.is_empty());
    let payment_id = tx.payment_id.clone().unwrap_or_default();
    chain_txs.insert(
      tx.hash.clone(),
      ChainTx {
        hash: tx.hash.clone(),
        height: if tx.mempool { None } else { tx.height },
        timestamp: tx.timestamp.as_deref().and_then(unix_time).unwrap_or(0),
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
  // What the server knows of the pool is in its list too. Some know nothing of
  // it, and do not say so, which is why a send that is not listed is given up on
  // only once it has left every pool.
  wallet.settle_sent(chain_height, Some(&BTreeSet::new()));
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
      files: None,
      copy_key: None,
      notes: vec![],
      background_mode: false,
      daemon_height: 0,
      lws_logged_in: true,
      lws_fees: None,
      lws_feed: None,
      ca_pem: None,
      endpoint: None,
      conn: None,
      connected: false,
      paused: false,
      pool: Default::default(),
      scanner: None,
      _lock: crate::file::Lock::none(),
      network: tokio::sync::watch::Sender::new(0),
      for_main: Default::default(),
    }
  }

  /// An output paying `amount` to subaddress `(0, minor)` of `keys`, as
  /// monero-lws lists it: the mask and amount re-encrypted in RingCT's
  /// original form behind the commitment.
  fn output_to(keys: &AccountKeys, amount: u64, minor: u32) -> Value {
    output_from(keys, &(&random_scalar() * ED25519_BASEPOINT_TABLE), amount, minor)
  }

  /// As [`output_to`], from a transaction key `r`: another from the same `r`
  /// has the same one-time key.
  fn output_from(
    keys: &AccountKeys,
    r: &curve25519_dalek::EdwardsPoint,
    amount: u64,
    minor: u32,
  ) -> Value {
    let shared = keys.output_shared_scalar(r, 0);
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
  fn a_view_only_wallet_never_shows_a_possible_send_of_its_own_as_received() {
    let full = wallet();
    let address = full.keys.address(0, 0).unwrap().to_string();
    let mut w = Wallet::lws_view_only(&address, &full.keys.secret_view_hex(), 1).unwrap();
    // A spend of one of ours that a view-only wallet cannot check.
    let possible_spend = json!({
      "amount": "9000", "key_image": "11".repeat(32),
      "tx_pub_key": hex::encode((&random_scalar() * ED25519_BASEPOINT_TABLE).compress().to_bytes()),
      "out_index": 0,
    });
    let (paid, ours) = ("aa".repeat(32), "bb".repeat(32));
    let txs = address_txs(json!([
      {"hash": paid, "height": 900, "total_received": "5000"},
      {"hash": ours, "height": 950, "total_received": "3000", "spent_outputs": [possible_spend]},
    ]));
    let outs = unspent(json!([
      unspent_output(&output_to(&full.keys, 5_000, 0), &paid, 900),
      unspent_output(&output_to(&full.keys, 3_000, 0), &ours, 950),
    ]));

    apply(&mut w, txs, outs).unwrap();

    let history = w.history(false);
    let direction = |hash: String| {
      history.as_array().unwrap().iter().find(|t| t["hash"] == json!(hash)).unwrap()["direction"]
        .clone()
    };
    assert_eq!(direction("aa".repeat(32)), json!(0), "a payment");
    assert_eq!(direction("bb".repeat(32)), json!(1), "perhaps our own send: not announced");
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
  fn an_output_past_the_last_subaddress_is_left_out() {
    let mut w = wallet();
    let hash = |i: u8| hex::encode([i; 32]);
    let within = output_to(&w.keys, 1, MAX_SUBADDRESS);
    let beyond = output_to(&w.keys, 2, MAX_SUBADDRESS + 1);
    let image = |output: &Value| {
      let meta = AddressMeta { maj_i: 0, min_i: MAX_SUBADDRESS + 1 };
      let key = output["tx_pub_key"].as_str().unwrap();
      hex::encode(open_output(&w.keys, key, 0, meta, None).unwrap().3.unwrap())
    };
    let spend = json!({
      "amount": "2", "key_image": image(&beyond), "tx_pub_key": beyond["tx_pub_key"],
      "out_index": 0, "sender": beyond["recipient"],
    });
    let txs = address_txs(json!([
      {"hash": hash(1), "height": 900}, {"hash": hash(2), "height": 901},
      {"hash": hash(3), "mempool": true, "receives": [output_to(&w.keys, 4, MAX_SUBADDRESS + 1)]},
      {"hash": hash(4), "height": 902, "spent_outputs": [spend]},
    ]));
    let outs =
      json!([unspent_output(&within, &hash(1), 900), unspent_output(&beyond, &hash(2), 901),]);
    apply(&mut w, txs, unspent(outs)).unwrap();
    assert_eq!((w.data.outputs.len(), w.data.balance()), (1, 1));
    assert_eq!(w.data.txs.keys().collect::<Vec<_>>(), [&hash(1)]);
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
        ..Default::default()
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
  fn outputs_that_are_not_sent_are_kept_apart_as_in_node_mode() {
    let mut w = wallet();
    let (locked, plain, old) = ("aa".repeat(32), "bb".repeat(32), "dd".repeat(32));
    // Of a version 1 transaction: no commitment.
    let mut old_output = output_to(&w.keys, 9_000, 0);
    old_output.as_object_mut().unwrap().remove("rct");
    let txs = address_txs(json!([
      {"hash": old, "height": 800, "unlock_time": 0, "mempool": false},
      {"hash": locked, "height": 900, "unlock_time": 3_000_000, "mempool": false},
      {"hash": plain, "height": 900, "unlock_time": 0, "mempool": false},
      {"hash": "cc".repeat(32), "mempool": true, "unlock_time": 2_000,
       "receives": [output_to(&w.keys, 30_000, 0)]},
    ]));
    let outs = unspent(json!([
      unspent_output(&output_to(&w.keys, 1_000_000, 0), &locked, 900),
      unspent_output(&output_to(&w.keys, 70_000, 0), &plain, 900),
      unspent_output(&old_output, &old, 800),
    ]));

    apply(&mut w, txs, outs).unwrap();

    let kinds: Vec<_> = w.data.outputs.iter().map(|o| (o.kind, o.time_lock)).collect();
    use OutputKind::{Old, RingCt, TimeLocked};
    assert_eq!(kinds, [(TimeLocked, 3_000_000), (RingCt, 0), (Old, 0)]);
    assert_eq!(w.data.txs.keys().cloned().collect::<Vec<_>>(), vec![plain]);
    assert_eq!((w.data.balance(), w.data.not_sent()), (70_000, 1_009_000));
    assert_eq!(w.data.unlocked(u64::MAX).len(), 1);
  }

  #[test]
  fn of_outputs_that_share_a_key_the_largest_counts() {
    let mut w = wallet();
    let r = &random_scalar() * ED25519_BASEPOINT_TABLE;
    let small = output_from(&w.keys, &r, 1_000_000, 0);
    let large = output_from(&w.keys, &r, 4_000_000, 0);
    let (first, second) = ("aa".repeat(32), "bb".repeat(32));
    let listed =
      |hash: &str, height: u64| json!({"hash": hash, "height": height, "total_received": "1"});
    let txs = || address_txs(json!([listed(&first, 900), listed(&second, 950)]));
    // Listed out of order.
    let outs =
      unspent(json!([unspent_output(&large, &second, 950), unspent_output(&small, &first, 900)]));
    apply(&mut w, txs(), outs).unwrap();
    assert_eq!(w.data.balance(), 4_000_000);
    assert_eq!(w.data.unspent().len(), 1);
    // The second is worth what it adds.
    assert_eq!((w.data.txs[&first].received, w.data.txs[&second].received), (1_000_000, 3_000_000));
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
        key_images: vec![hex::encode(image.unwrap())],
        sent_height: 0,
        ..Default::default()
      },
    );
    let listed = |with_send: bool| {
      let mut list = vec![json!({"hash": paid, "height": 900, "mempool": false})];
      if with_send {
        list.push(json!({
          "hash": sent, "mempool": true,
          "spent_outputs": [{
            "amount": "5000000", "key_image": hex::encode(image.unwrap()),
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

  /// The words and kinds `MoneroWallet` and `commit` rely on survive the
  /// move of the protocol into monero-patina.
  #[tokio::test]
  async fn the_servers_errors_keep_their_words_and_kinds() {
    use crate::error::ErrorKind;
    use std::sync::Arc;
    let client = |status: u16| async move {
      let port = crate::test_support::serve(Arc::new(move |_, _| (status, b"no".to_vec()))).await;
      LwsClient::new(Http::new(&format!("http://127.0.0.1:{port}"), "", None).unwrap())
    };

    let error =
      Error::from(client(403).await.api.login("addr", "view", false, 0).await.unwrap_err());
    assert_eq!(
      (error.kind, error.message.as_str()),
      (ErrorKind::Status(403), "Account needs approval")
    );

    let error = Error::from(client(500).await.api.address_txs("addr", "view").await.unwrap_err());
    assert_eq!(error.kind, ErrorKind::Status(500));
    assert_eq!(error.message, "light-wallet server answered HTTP 500 to get_address_txs: no");

    let error = Error::from(client(200).await.api.address_txs("addr", "view").await.unwrap_err());
    assert!(error.message.starts_with("schema: "), "{}", error.message);

    // A port nothing listens on: the transport's own kind comes through.
    let port = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
    let down = LwsClient::new(Http::new(&format!("http://127.0.0.1:{port}"), "", None).unwrap());
    let error = Error::from(down.api.submit("00").await.unwrap_err());
    assert_eq!(error.kind, ErrorKind::NotConnected);
  }
}
