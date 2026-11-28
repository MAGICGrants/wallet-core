//! Light-wallet mode's push channel: monero-lws's `/feed` websocket.
//!
//! Instead of asking for the whole history at every refresh
//! (`get_address_txs` and `get_unspent_outs`), the wallet logs in on a
//! websocket once. The server answers with the whole history (`tx_sync`),
//! then pushes what changes: each stretch of blocks it scans for the account
//! (`blocks`), payments it sees in the pool (`mempool`), and warnings
//! (`warning`), such as a reorganization. As monero-lws implements it
//! (`src/rpc/feed*.cpp`, `docs/api/feed.md`; `develop` at bd6256d):
//!
//! - The subprotocol is `lws.feed.v0.json` (`lws.feed.v0.msgpack` is the
//!   other), and every message is `<type>:<payload>`. The history's type is
//!   `tx_sync`, as the server sends it and the docs' example shows it (the
//!   docs' prose says `tx-sync`; both are read).
//! - The server subscribes to the account's updates before it reads the
//!   history, so a transaction can arrive twice. Everything is merged by
//!   transaction hash, and by output index within one.
//! - An output carries its global index (`id`, absent while in the pool) and
//!   its commitment mask in the clear, where `get_unspent_outs` sends a
//!   commitment and an encrypted mask and amount that it derives from that
//!   same mask. A spend carries the key image and the spent output's index.
//! - `mempool` messages list payments only. A spend still in the pool (a send
//!   of ours waiting to be mined) is only ever in a `tx_sync`; a send pushed
//!   as its change alone takes its inputs from the wallet's own record.
//! - An `error` closes the stream, and the client is to connect again: the
//!   next refresh does, with a fresh history. At bd6256d every warning came
//!   as an `error` (code 0) too, a server bug fixed by vtnerd/monero-lws#320
//!   (`prep_update` returned the warning's parse result on success).
//! - A reorganization `warning` carries the last block both chains share.
//!   The server goes on with the new branch's blocks only when the account
//!   resumes from exactly there (its own continuity check ends the stream
//!   with an error otherwise), so listings above that block are dropped and
//!   the stream goes on.
//!
//! The wallet keeps the server's lists in memory ([`View`]), checks each
//! output once as it arrives, as `lws.rs` checks `get_unspent_outs`, and
//! rebuilds outputs and history from the view after every message. Nothing
//! here is persisted: a new connection starts from a new `tx_sync`.
//!
//! Starting afresh is also how everything a push does not carry is settled.
//! The refresh that finds the stream open asks for a new one when:
//!
//! - a pool transaction has been listed for [`STALE_POOL_BLOCKS`] blocks
//!   (nothing says when one leaves the pool unmined);
//! - a send of ours is due to be given up on (`settle_sent`): only a
//!   `tx_sync` lists one waiting in the pool, so only after one is it
//!   known not to be there;
//! - the restore height is below the account's start (a rescan request,
//!   made on the next `tx_sync`).
//!
//! The stream itself ends, to be started again by the next refresh, on an
//! error or [`SILENCE`] without a message.

use std::{
  collections::{BTreeMap, BTreeSet},
  sync::{
    atomic::{AtomicU64, Ordering},
    Weak,
  },
  time::Duration,
};

use curve25519_dalek::scalar::Scalar as DScalar;
use futures_util::{SinkExt as _, StreamExt as _};
use serde::{Deserialize, Deserializer, Serialize};
use tokio_tungstenite::tungstenite::Message;
use zeroize::Zeroizing;

use monero_wallet::{COINBASE_LOCK_WINDOW, DEFAULT_LOCK_WINDOW};

use crate::{
  error::{Error, Result},
  http::{Http, WebSocket},
  keys::AccountKeys,
  lws::{hex32, open_output, AddressMeta, MAX_BLOCK_NUMBER},
  state::{ChainTx, OwnedOutput, SpentBy, WalletData},
  wallet::{Wallet, WalletCell},
};

pub const PROTOCOL: &str = "lws.feed.v0.json";
/// A `tx_sync` is the whole history: as large as `get_address_txs` may be.
const MESSAGE_LIMIT: usize = 32 * 1024 * 1024;
/// The whole history takes the server a read and the wallet a download.
const TX_SYNC_TIMEOUT: Duration = Duration::from_secs(180);
/// A server at the chain tip sends every block (one every two minutes on
/// average); this long without a message, the stream is started again.
const SILENCE: Duration = Duration::from_secs(15 * 60);
/// A pool transaction listed this many blocks is asked about again.
const STALE_POOL_BLOCKS: u64 = 10;
/// monero-lws's warning code for a reorganization.
const REORG: u16 = 4;

/// Each connection's number, so a stream that outlived its connection never
/// writes into the next one's view.
static GENERATION: AtomicU64 = AtomicU64::new(1);

// ----- Messages -----

/// A count as monero-lws writes it: a JSON number (an int64 timestamp
/// included). A numeric string is taken too, as in the REST API, and a
/// negative number is 0.
fn count<'de, D: Deserializer<'de>>(d: D) -> core::result::Result<u64, D::Error> {
  #[derive(Deserialize)]
  #[serde(untagged)]
  enum Either {
    U(u64),
    I(i64),
    S(String),
  }
  match Either::deserialize(d)? {
    Either::U(n) => Ok(n),
    Either::I(n) => Ok(u64::try_from(n).unwrap_or(0)),
    Either::S(s) => s.parse().map_err(serde::de::Error::custom),
  }
}

fn count_opt<'de, D: Deserializer<'de>>(d: D) -> core::result::Result<Option<u64>, D::Error> {
  #[derive(Deserialize)]
  struct Wrap(#[serde(deserialize_with = "count")] u64);
  Ok(Option::<Wrap>::deserialize(d)?.map(|Wrap(n)| n))
}

/// An output's identity on chain. `legacy` is (amount, index among outputs
/// of that amount): amount 0 for RingCT, whose index is what rings use.
#[derive(Deserialize, Clone, Copy)]
#[serde(rename_all = "lowercase")]
enum OutputId {
  Legacy {
    #[serde(deserialize_with = "count")]
    amount: u64,
    #[serde(deserialize_with = "count")]
    index: u64,
  },
  Unified(#[serde(deserialize_with = "count")] u64),
}

#[derive(Deserialize)]
struct FeedReceive {
  #[serde(deserialize_with = "count")]
  amount: u64,
  public_key: String,
  #[serde(deserialize_with = "count")]
  index: u64,
  #[serde(default)]
  id: Option<OutputId>,
  tx_pub_key: String,
  #[serde(default)]
  rct: Option<String>,
  #[serde(default)]
  recipient: Option<AddressMeta>,
}

#[derive(Deserialize)]
struct FeedSpend {
  key_image: String,
}

#[derive(Deserialize)]
struct FeedTx {
  hash: String,
  #[serde(default, deserialize_with = "count")]
  timestamp: u64,
  #[serde(default, deserialize_with = "count")]
  fee: u64,
  #[serde(default, deserialize_with = "count")]
  unlock_time: u64,
  #[serde(default, deserialize_with = "count_opt")]
  height: Option<u64>,
  #[serde(default)]
  payment_id: Option<String>,
  #[serde(default)]
  coinbase: bool,
  #[serde(default)]
  mempool: bool,
  #[serde(default)]
  spends: Vec<FeedSpend>,
  #[serde(default)]
  receives: Vec<FeedReceive>,
}

#[derive(Deserialize)]
struct TxSync {
  #[serde(deserialize_with = "count")]
  scanned_block_height: u64,
  /// Sent by monero-lws, though not in its schema.
  #[serde(default, deserialize_with = "count_opt")]
  start_height: Option<u64>,
  #[serde(deserialize_with = "count")]
  blockchain_height: u64,
  #[serde(default)]
  transactions: Vec<FeedTx>,
}

#[derive(Deserialize)]
struct Blocks {
  #[serde(deserialize_with = "count")]
  scan_end: u64,
  #[serde(deserialize_with = "count")]
  blockchain_height: u64,
  #[serde(default)]
  transactions: Vec<FeedTx>,
}

/// One payment in the pool: its transaction's fields and one output's, flat.
#[derive(Deserialize)]
struct Mempool {
  hash: String,
  #[serde(default, deserialize_with = "count")]
  fee: u64,
  #[serde(default, deserialize_with = "count")]
  unlock_time: u64,
  #[serde(default)]
  payment_id: Option<String>,
  #[serde(flatten)]
  output: FeedReceive,
}

/// A `warning` or an `error`.
#[derive(Deserialize)]
struct Notice {
  #[serde(default)]
  msg: String,
  #[serde(default)]
  code: u16,
  /// A warning's: for a reorganization, the last block both chains share.
  #[serde(default, deserialize_with = "count_opt")]
  height: Option<u64>,
}

enum Event {
  TxSync(TxSync),
  Blocks(Blocks),
  Mempool(Mempool),
  Warning(Notice),
  Error(Notice),
  /// A type this version does not know: skipped.
  Other,
}

fn parse(text: &str) -> Result<Event> {
  let (kind, payload) = text
    .split_once(':')
    .ok_or_else(|| Error::msg("light-wallet feed sent a message with no type"))?;
  let json =
    |e: serde_json::Error| Error::msg(format!("light-wallet feed sent an unreadable {kind}: {e}"));
  Ok(match kind {
    "tx_sync" | "tx-sync" => Event::TxSync(serde_json::from_str(payload).map_err(json)?),
    "blocks" => Event::Blocks(serde_json::from_str(payload).map_err(json)?),
    "mempool" => Event::Mempool(serde_json::from_str(payload).map_err(json)?),
    "warning" => Event::Warning(serde_json::from_str(payload).map_err(json)?),
    "error" => Event::Error(serde_json::from_str(payload).map_err(json)?),
    _ => Event::Other,
  })
}

fn notice_error(notice: &Notice) -> Error {
  Error::msg(format!("light-wallet feed closed: {} (code {})", notice.msg, notice.code))
}

/// The next message, answering pings on the way (tungstenite queues the
/// pong; the next read or write sends it).
async fn next_event(ws: &mut WebSocket) -> Result<Event> {
  loop {
    let message = ws
      .next()
      .await
      .ok_or_else(|| Error::msg("light-wallet feed closed"))?
      .map_err(|e| Error::msg(format!("light-wallet feed: {e}")))?;
    match message {
      Message::Text(text) => return parse(text.as_str()),
      Message::Binary(bytes) => {
        return parse(
          std::str::from_utf8(&bytes)
            .map_err(|_| Error::msg("light-wallet feed sent a message that is not text"))?,
        );
      }
      Message::Close(_) => return Err(Error::msg("light-wallet feed closed")),
      Message::Ping(_) | Message::Pong(_) | Message::Frame(_) => {}
    }
  }
}

/// Open the feed and log in; the server's first answer is the whole history.
///
/// `ErrorKind::Status` means the server has no feed (or something between
/// refused the upgrade).
async fn open(http: &Http, address: &str, view_key: &str) -> Result<(WebSocket, TxSync)> {
  #[derive(Serialize)]
  struct Account<'a> {
    address: &'a str,
    view_key: &'a str,
  }
  #[derive(Serialize)]
  struct Login<'a> {
    account: Account<'a>,
    tx_sync: bool,
    receives_only: bool,
  }
  let mut ws = http.websocket("feed", PROTOCOL, MESSAGE_LIMIT).await?;
  let login = Login { account: Account { address, view_key }, tx_sync: true, receives_only: false };
  let login = Zeroizing::new(format!("login:{}", serde_json::to_string(&login)?));
  ws.send(Message::text(login.as_str()))
    .await
    .map_err(|e| Error::msg(format!("light-wallet feed: {e}")))?;
  match tokio::time::timeout(TX_SYNC_TIMEOUT, next_event(&mut ws)).await {
    Err(_) => Err(Error::msg("light-wallet feed sent no history")),
    Ok(Err(e)) => Err(e),
    Ok(Ok(Event::TxSync(sync))) => Ok((ws, sync)),
    Ok(Ok(Event::Error(notice))) => Err(notice_error(&notice)),
    Ok(Ok(_)) => Err(Error::msg("light-wallet feed answered the login with something else")),
  }
}

/// Close politely, without waiting long for the server's answer.
async fn close(mut ws: WebSocket) {
  let _ = tokio::time::timeout(Duration::from_secs(5), ws.close(None)).await;
}

// ----- The server's lists, checked -----

/// One output to us, checked, with what spending it needs.
struct Received {
  index: u64,
  amount: u64,
  /// `None` while in the pool.
  global_index: Option<u64>,
  meta: AddressMeta,
  key: [u8; 32],
  key_offset: Zeroizing<String>,
  mask: Zeroizing<String>,
  key_image: [u8; 32],
}

/// One transaction as the server lists it.
struct ViewTx {
  /// `None` while in the pool.
  height: Option<u64>,
  timestamp: u64,
  fee: u64,
  unlock_time: u64,
  payment_id: String,
  coinbase: bool,
  /// Outputs to us that opened with our keys, by index in the transaction.
  receives: BTreeMap<u64, Received>,
  /// Key images the server says it may spend. Ours are found by matching.
  spends: BTreeSet<[u8; 32]>,
  /// In the pool: the chain height when it was first listed there.
  pool_since: Option<u64>,
}

/// The output's commitment mask. A miner output's is 1, which monero-lws
/// sends as the identity point (whose encoding is the scalar 1).
///
/// Nothing on the feed can check it: `get_unspent_outs`'s commitment is the
/// server's own computation from the same mask and amount, so it never
/// could either. A wrong one only makes a spend of the output invalid.
fn mask(rct: Option<&str>, coinbase: bool) -> Result<DScalar> {
  let rct = rct.filter(|r| !r.is_empty()).ok_or_else(|| Error::msg("not a RingCT output"))?;
  if coinbase {
    return Ok(DScalar::ONE);
  }
  Option::<DScalar>::from(DScalar::from_canonical_bytes(hex32(rct)?))
    .filter(|m| *m != DScalar::ZERO)
    .ok_or_else(|| Error::msg("light-wallet server sent an invalid mask"))
}

fn check(keys: &AccountKeys, out: &FeedReceive, coinbase: bool) -> Result<Received> {
  let global_index = match out.id {
    None => None,
    Some(OutputId::Legacy { amount: 0, index }) | Some(OutputId::Unified(index)) => Some(index),
    Some(OutputId::Legacy { .. }) => return Err(Error::msg("not a RingCT output")),
  };
  let meta = out.recipient.unwrap_or_default();
  let (_, offset, key, key_image) =
    open_output(keys, &out.tx_pub_key, out.index, meta, Some(&out.public_key))?;
  let mask = mask(out.rct.as_deref(), coinbase)?;
  Ok(Received {
    index: out.index,
    amount: out.amount,
    global_index,
    meta,
    key,
    key_offset: Zeroizing::new(hex::encode(offset.to_bytes())),
    mask: Zeroizing::new(hex::encode(mask.to_bytes())),
    key_image,
  })
}

/// What the server has listed on this connection.
#[derive(Default)]
pub struct View {
  txs: BTreeMap<String, ViewTx>,
  start_height: u64,
  scanned: u64,
  chain: u64,
}

impl View {
  fn from_sync(keys: &AccountKeys, sync: TxSync) -> Self {
    let mut view = View {
      start_height: sync.start_height.unwrap_or(0),
      scanned: sync.scanned_block_height,
      chain: sync.blockchain_height,
      ..Default::default()
    };
    for tx in sync.transactions {
      view.merge(keys, tx);
    }
    view
  }

  /// Add a listing, or what it adds to an earlier one. A mined listing wins
  /// over a pool one; a pool listing after the block (monero-lws can send
  /// one late) changes nothing mined.
  fn merge(&mut self, keys: &AccountKeys, tx: FeedTx) {
    let mined = if tx.mempool { None } else { tx.height };
    let chain = self.chain;
    let entry = self.txs.entry(tx.hash).or_insert_with(|| ViewTx {
      height: None,
      timestamp: 0,
      fee: 0,
      unlock_time: 0,
      payment_id: String::new(),
      coinbase: false,
      receives: BTreeMap::new(),
      spends: BTreeSet::new(),
      pool_since: Some(chain),
    });
    if mined.is_some() || entry.height.is_none() {
      entry.height = mined;
      if mined.is_some() {
        entry.pool_since = None;
      }
      entry.timestamp = if tx.timestamp == 0 { entry.timestamp } else { tx.timestamp };
      entry.fee = if tx.fee == 0 { entry.fee } else { tx.fee };
      entry.unlock_time = tx.unlock_time;
      entry.payment_id = tx.payment_id.unwrap_or_default();
      entry.coinbase = tx.coinbase;
    }
    for out in &tx.receives {
      let Ok(checked) = check(keys, out, entry.coinbase) else { continue };
      // A mined output's index is kept over a pool listing's absence of one.
      let keep_old = entry
        .receives
        .get(&out.index)
        .is_some_and(|old| old.global_index.is_some() && checked.global_index.is_none());
      if !keep_old {
        entry.receives.insert(out.index, checked);
      }
    }
    for spend in &tx.spends {
      if let Ok(image) = hex32(&spend.key_image) {
        entry.spends.insert(image);
      }
    }
  }

  fn blocks(&mut self, keys: &AccountKeys, blocks: Blocks) {
    // Overlapping the history (the server subscribed before reading it)
    // repeats what is known; it never moves the scan back.
    self.scanned = self.scanned.max(blocks.scan_end);
    self.chain = blocks.blockchain_height;
    for tx in blocks.transactions {
      self.merge(keys, tx);
    }
  }

  /// A reorganization from above `height`: what was mined above it is gone
  /// (back in the pool, or nowhere), and the server sends the new branch's
  /// blocks next. Pool listings stay.
  fn rollback(&mut self, height: u64) {
    self.txs.retain(|_, tx| tx.height.is_none_or(|h| h <= height));
    self.scanned = self.scanned.min(height);
  }

  fn mempool(&mut self, keys: &AccountKeys, m: Mempool) {
    let tx = FeedTx {
      hash: m.hash,
      timestamp: 0,
      fee: m.fee,
      unlock_time: m.unlock_time,
      height: None,
      payment_id: m.payment_id,
      coinbase: false,
      mempool: true,
      spends: vec![],
      receives: vec![m.output],
    };
    self.merge(keys, tx);
  }

  /// Whether something only a fresh `tx_sync` settles is due ([module
  /// docs](self)).
  fn wants_resync(&self, data: &WalletData, now: u64) -> bool {
    self.txs.values().any(|t| {
      t.pool_since.is_some_and(|since| self.chain >= since.saturating_add(STALE_POOL_BLOCKS))
    }) || data.restore_height.is_some_and(|restore| restore < self.start_height)
      || data.sends_due_to_settle(now, self.chain.saturating_add(1))
  }
}

/// A block height (block count when `lock` is added): when an output of a
/// transaction mined at `height` unlocks. A miner transaction's
/// `unlock_time` is a block height, and never earlier than its lock.
pub(crate) fn unlock_height(height: u64, coinbase: bool, unlock_time: u64) -> u64 {
  let lock = if coinbase { COINBASE_LOCK_WINDOW } else { DEFAULT_LOCK_WINDOW } as u64;
  let coinbase_unlock = if coinbase && unlock_time < MAX_BLOCK_NUMBER { unlock_time } else { 0 };
  height.saturating_add(lock).max(coinbase_unlock)
}

/// Rebuild outputs and history from the view, with `lws.rs`'s rules for the
/// REST lists. `pool_known`: the view lists the pool in full (right after a
/// `tx_sync`), so a send it does not list may be given up on.
fn derive(wallet: &mut Wallet, view: &View, pool_known: bool) {
  // As in node mode and `lws.rs`: an additional timelock hides an output,
  // except a miner transaction's usual one.
  let timelocked = |tx: &ViewTx| !tx.coinbase && tx.unlock_time != 0;
  let chain_height = view.chain.saturating_add(1);

  // Mined outputs in chain order, so that of two with one key (the burning
  // bug) the earlier is counted and the later is the burnt repeat.
  let mut mined: Vec<(&String, &ViewTx, &Received, u64)> = view
    .txs
    .iter()
    .filter(|(_, tx)| tx.height.is_some() && !timelocked(tx))
    .flat_map(|(hash, tx)| {
      tx.receives.values().filter_map(move |r| r.global_index.map(|g| (hash, tx, r, g)))
    })
    .collect();
  mined.sort_by_key(|(_, tx, _, g)| (tx.height, *g));

  let mut seen_keys = BTreeSet::new();
  let mut burnt = Vec::with_capacity(mined.len());
  // Our key images, counted once each, with their amounts.
  let mut ours: BTreeMap<[u8; 32], u64> = BTreeMap::new();
  for (_, _, r, _) in &mined {
    let repeat = !seen_keys.insert(r.key);
    burnt.push(repeat);
    if !repeat {
      ours.entry(r.key_image).or_insert(r.amount);
    }
  }

  // A send of ours that the server lists: its inputs are ours for certain
  // (we built it), and in the pool they may be all the wallet knows of its
  // spends, since a `mempool` message lists the change and no spend.
  let own_spends: BTreeMap<&str, BTreeSet<[u8; 32]>> = wallet
    .data
    .sent
    .iter()
    .filter(|(hash, _)| view.txs.contains_key(*hash))
    .map(|(hash, sent)| {
      (hash.as_str(), sent.key_images.iter().filter_map(|image| hex32(image).ok()).collect())
    })
    .collect();

  // Each of our key images is spent by the earliest listing that has it: on
  // chain before the pool.
  let mut spent_by: BTreeMap<[u8; 32], (&String, Option<u64>)> = BTreeMap::new();
  for (hash, tx) in &view.txs {
    let listed = tx.spends.iter().chain(own_spends.get(hash.as_str()).into_iter().flatten());
    for image in listed.filter(|i| ours.contains_key(*i)) {
      let earlier = spent_by
        .get(image)
        .is_none_or(|(_, h)| tx.height.unwrap_or(u64::MAX) < h.unwrap_or(u64::MAX));
      if earlier {
        spent_by.insert(*image, (hash, tx.height));
      }
    }
  }
  let mut spent_by_tx: BTreeMap<&str, u64> = BTreeMap::new();
  for (image, (hash, _)) in &spent_by {
    let spent = spent_by_tx.entry(hash.as_str()).or_default();
    *spent = spent.saturating_add(ours[image]);
  }

  let mut received: BTreeMap<&str, (u64, BTreeSet<u32>, u32)> = BTreeMap::new();
  let mut outputs = Vec::with_capacity(mined.len());
  for ((hash, tx, r, global_index), burnt) in mined.iter().zip(burnt) {
    if !burnt {
      let entry = received.entry(hash.as_str()).or_insert((0, BTreeSet::new(), r.meta.maj_i));
      entry.0 = entry.0.saturating_add(r.amount);
      entry.1.insert(r.meta.min_i);
    }
    let height = tx.height.unwrap_or(0);
    outputs.push(OwnedOutput {
      tx: (*hash).clone(),
      index_in_tx: r.index,
      global_index: *global_index,
      amount: r.amount,
      height: Some(height),
      unlock_height: unlock_height(height, tx.coinbase, tx.unlock_time),
      account: r.meta.maj_i,
      subaddress: r.meta.min_i,
      output_key: hex::encode(r.key),
      key_offset: r.key_offset.clone(),
      mask: r.mask.clone(),
      key_image: hex::encode(r.key_image),
      wallet_output: None,
      spent: spent_by
        .get(&r.key_image)
        .map(|(tx, height)| SpentBy { tx: (*tx).clone(), height: *height }),
      burnt,
      spend_candidates: vec![],
    });
  }

  // Payments still in the pool: history only, neither spendable nor in the
  // balance until mined, as wallet2 treats them.
  for (hash, tx) in view.txs.iter().filter(|(_, tx)| tx.height.is_none() && !timelocked(tx)) {
    for r in tx.receives.values() {
      if seen_keys.insert(r.key) {
        let entry = received.entry(hash.as_str()).or_insert((0, BTreeSet::new(), r.meta.maj_i));
        entry.0 = entry.0.saturating_add(r.amount);
        entry.1.insert(r.meta.min_i);
      }
    }
  }

  let mut chain_txs = BTreeMap::new();
  for (hash, tx) in &view.txs {
    let (got, subaddresses, account) = received.remove(hash.as_str()).unwrap_or_default();
    let spent = spent_by_tx.get(hash.as_str()).copied().unwrap_or(0);
    // A ring that merely included one of our outputs: not ours.
    if got == 0 && spent == 0 {
      continue;
    }
    let payment_id = &tx.payment_id;
    chain_txs.insert(
      hash.clone(),
      ChainTx {
        hash: hash.clone(),
        height: tx.height,
        timestamp: tx.timestamp,
        received: got,
        spent,
        fee: tx.fee,
        account,
        subaddresses,
        payment_id: if payment_id.chars().all(|c| c == '0') {
          String::new()
        } else {
          payment_id.clone()
        },
        coinbase: tx.coinbase,
      },
    );
  }

  let data = &mut wallet.data;
  data.outputs = outputs;
  data.txs = chain_txs;
  data.lws.start_height = Some(view.start_height);
  data.lws.scanned_height = view.scanned;
  data.lws.blockchain_height = view.chain;
  data.synced_height = view.scanned.saturating_add(1);
  if data.restore_height.is_none() {
    data.restore_height = Some(view.start_height);
  }
  data.settle_sent(crate::state::now(), chain_height, pool_known.then_some(&BTreeSet::new()));
  wallet.daemon_height = chain_height;
}

// ----- The connection -----

/// Aborts the stream's task when dropped: with the wallet, the connection, or
/// a pause.
struct Task(tokio::task::JoinHandle<()>);

impl Drop for Task {
  fn drop(&mut self) {
    self.0.abort();
  }
}

/// An open feed, as the wallet holds it.
pub struct Feed {
  view: View,
  generation: u64,
  task: Option<Task>,
}

impl Feed {
  /// Open and reading, with nothing due that only a fresh history settles.
  pub fn is_current(&self, data: &WalletData) -> bool {
    self.task.as_ref().is_some_and(|t| !t.0.is_finished())
      && !self.view.wants_resync(data, crate::state::now())
  }
}

/// What a fresh connection found before it starts streaming.
pub enum Opened {
  /// The history is applied, and the stream goes on in the background.
  Streaming,
  /// The account starts after the restore height: ask for a rescan, then
  /// open again.
  NeedsRescan,
}

/// Open the feed, apply the history, and keep reading in the background
/// (until [`Feed`] is dropped). Any earlier feed is dropped first.
///
/// The view key goes to the server, as it does with every REST request.
pub async fn start(cell: &WalletCell, http: &Http, rescan_asked: bool) -> Result<Opened> {
  let (address, view_key, restore) = cell.with(|w| {
    w.lws_feed = None;
    Ok((
      w.keys.address(0, 0)?.to_string(),
      Zeroizing::new(w.keys.secret_view_hex()),
      w.data.restore_height,
    ))
  })?;
  let (ws, sync) = open(http, &address, &view_key).await?;
  let start_height = sync.start_height.unwrap_or(0);
  // A restore from before the account's start on this server needs a rescan
  // request, once per connection: the server may still answer with its old
  // start, and the next refresh asks again.
  if !rescan_asked && restore.is_some_and(|restore| restore < start_height) {
    close(ws).await;
    return Ok(Opened::NeedsRescan);
  }
  let generation = GENERATION.fetch_add(1, Ordering::Relaxed);
  cell.with(|w| {
    let view = View::from_sync(&w.keys, sync);
    derive(w, &view, true);
    w.lws_fees = None;
    w.lws_feed = Some(Feed { view, generation, task: None });
    Ok(())
  })?;
  let task = tokio::spawn(run(cell.weak(), ws, generation));
  cell.with(|w| {
    match w.lws_feed.as_mut().filter(|f| f.generation == generation) {
      Some(feed) => feed.task = Some(Task(task)),
      // Dropped meanwhile (a pause): so is the stream.
      None => task.abort(),
    }
    Ok(())
  })?;
  Ok(Opened::Streaming)
}

enum Flow {
  Continue,
  Stop,
}

/// Apply one pushed message, under the wallet's lock.
fn ingest(wallet: &mut Wallet, generation: u64, event: Event) -> Result<Flow> {
  let Some(mut feed) = wallet.lws_feed.take_if(|f| f.generation == generation) else {
    return Ok(Flow::Stop);
  };
  let flow = match event {
    Event::Blocks(blocks) => {
      feed.view.blocks(&wallet.keys, blocks);
      // Fees may change with every block; the next send asks again.
      wallet.lws_fees = None;
      derive(wallet, &feed.view, false);
      Ok(Flow::Continue)
    }
    Event::Mempool(payment) => {
      feed.view.mempool(&wallet.keys, payment);
      derive(wallet, &feed.view, false);
      Ok(Flow::Continue)
    }
    Event::Warning(Notice { code: REORG, height: Some(height), .. }) => {
      feed.view.rollback(height);
      derive(wallet, &feed.view, false);
      Ok(Flow::Continue)
    }
    // One without a height (none so far): start afresh rather than guess.
    Event::Warning(Notice { code: REORG, height: None, .. }) => Ok(Flow::Stop),
    Event::Warning(_) | Event::Other => Ok(Flow::Continue),
    Event::Error(notice) => Err(notice_error(&notice)),
    Event::TxSync(_) => Err(Error::msg("light-wallet feed sent its history twice")),
  };
  wallet.lws_feed = Some(feed);
  flow
}

/// Read and apply until the stream ends or is no longer wanted.
async fn run(cell: Weak<WalletCell>, mut ws: WebSocket, generation: u64) {
  let ended = loop {
    let event = match tokio::time::timeout(SILENCE, next_event(&mut ws)).await {
      Err(_) => break Ok(()),
      Ok(Err(e)) => break Err(e),
      Ok(Ok(event)) => event,
    };
    // Held only to apply, so that the stream never keeps a closed wallet.
    let Some(this) = cell.upgrade() else { return };
    match this.with(|w| ingest(w, generation, event)) {
      Ok(Flow::Continue) => {}
      Ok(Flow::Stop) => break Ok(()),
      Err(e) => break Err(e),
    }
  };
  close(ws).await;
  // No longer current: the next refresh starts again. Only an error means
  // the server is unreachable or unwilling, and is shown until then.
  if let (Some(this), Err(e)) = (cell.upgrade(), ended) {
    let _ = this.with(|w| {
      if w.lws_feed.as_ref().is_some_and(|f| f.generation == generation) {
        w.connected = false;
      }
      Ok(())
    });
    this.set_error(e.message);
  }
}

#[cfg(test)]
#[path = "feed_tests.rs"]
mod tests;
