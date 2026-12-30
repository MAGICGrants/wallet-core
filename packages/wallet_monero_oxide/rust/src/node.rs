//! Node mode: scan the chain from a Monero daemon with monero-oxide.
//!
//! What this keeps from monero-oxide's design, and where:
//!
//! - Blocks come through monero-interface's *validated* `ProvidesScannableBlocks`
//!   (contiguity, numbers, transactions matching the block's list), and only
//!   `Scanner` turns them into outputs. No output is ever built from a
//!   server's claim.
//! - The first RingCT output index of each block is tracked locally from the
//!   first block scanned on and overrides the node's claim; a node whose claim
//!   disagrees is treated as invalid (`ScannableBlock`'s documentation asks
//!   for exactly this).
//! - Nothing wallet-specific is ever asked of the node. Spends are found by
//!   recognising our key images in the blocks we download anyway, never with
//!   `is_key_image_spent`; decoys are selected by monero-oxide, which asks for
//!   the real output among its first batch of candidates.
//!   The ring chosen for an output is kept and asked for again by a later
//!   build (`send::stored_ring`).
//! - Every scanned output key is checked against those already seen. Of
//!   outputs that share one (the burning bug) the largest counts, as in
//!   wallet2; the others are recorded as burnt, never counted, nor matched to
//!   a spend (they share its key image).
//! - Outputs are bound to the blocks they were found in. The last
//!   `RECENT_BLOCKS` hashes are kept; on a reorganization everything above the
//!   fork point is discarded and rescanned. Each batch must build on the
//!   wallet's last block. A node behind the wallet is waited for, not followed
//!   down, and a node on another network (its genesis block) is refused.
//! - Outputs this wallet does not send are found as well ([`OutputKind`]):
//!   those a sender put a time lock on, which `Timelocked`'s documentation
//!   recommends ignoring, and those of version 1 transactions, which `Scanner`
//!   passes over ([`SubaddressScanner::find_old`]). wallet2 shows both, so a
//!   wallet taken over from it would otherwise hold less than it did, without
//!   a word. They are in neither the balance nor the history.
//! - A batch's blocks are scanned on several threads, each with its own copy
//!   of the `Scanner`, and the result is what scanning them one by one gives
//!   ([`scan_blocks`]).
//! - Once the wallet is at the tip, the pool is scanned too: every
//!   transaction in it not scanned before is downloaded (never only some
//!   picked for the wallet) and scanned as a stand-in block, since `Scanner`
//!   scans blocks, not single transactions. What it finds is shown as pending
//!   and kept in memory only, never as an output ([`PoolView`]).

use std::{
  collections::{BTreeSet, HashMap, HashSet, VecDeque},
  sync::{
    atomic::{AtomicBool, AtomicUsize, Ordering},
    Arc,
  },
};

use curve25519_dalek::{constants::ED25519_BASEPOINT_TABLE, scalar::Scalar as DScalar};
use monero_daemon_rpc::MoneroDaemon;
use monero_wallet::{
  address::{Network, SubaddressIndex},
  block::{Block, BlockHeader},
  ed25519::Point,
  extra::{Extra, PaymentId},
  interface::prelude::*,
  transaction::{Input, PotentiallyPruned, Pruned, Timelock, Transaction, TransactionPrefix},
  Scanner, WalletOutput, DEFAULT_LOCK_WINDOW,
};
use zeroize::Zeroizing;

use crate::{
  error::{Error, Result},
  http::Http,
  keys::{decompress, dpoint, dscalar, AccountKeys},
  state::{
    worth_by_key, ChainTx, OutputKind, OwnedOutput, SpendCandidate, SpentBy, WalletData,
    MAX_SUBADDRESS, RECENT_BLOCKS,
  },
  wallet::Wallet,
};

pub type Daemon = MoneroDaemon<Http>;

/// Blocks per `get_blocks.bin` request.
const BATCH: usize = 100;
/// Batches downloaded at once from a node on this device, the local network,
/// or an onion or I2P service. With today's monerod releases monero-oxide
/// cannot check `get_blocks.bin`'s pruned transactions (the node sends no
/// prunable hashes), so it fetches each block again over about three JSON
/// requests in turn, and a sync mostly waits on round trips. Several batches
/// in flight hide that wait.
const LOCAL_FETCHES: usize = 8;
/// Batches downloaded at once from any other node. monerod allows 3 RPC
/// connections per public address by default and drops the rest; this leaves
/// one for the wallet's other calls.
const PUBLIC_FETCHES: usize = 2;
/// The most threads that scan a batch's blocks side by side. Fewer run on a
/// device with fewer cores. Scanning is about one scalar multiplication per
/// transaction, and once blocks arrive fast enough (a node that sends
/// prunable hashes, such as Cuprate) it is what a sync waits on.
const MAX_SCAN_THREADS: usize = 16;
/// Subaddresses scanned for beyond the highest one handed out or paid, as
/// wallet2's minor lookahead. A payment found to one moves the window on, so
/// a restored wallet finds subaddresses handed out one by one.
const SUBADDRESS_LOOKAHEAD: u32 = 200;
/// The most transaction hashes a pool listing may hold (a hash is 64 hex
/// characters plus quotes and a comma).
const POOL_RESPONSE_LIMIT: usize = 16 * 1024 * 1024;
/// New pool transactions downloaded per sync, at most. A pool far larger than
/// usual (a flood of transactions) is worked through over several syncs, not
/// in one long download.
const POOL_SCAN_LIMIT: usize = 1_000;
/// Pool transactions per request: as many as a restricted monerod serves at
/// once.
const POOL_FETCH_BATCH: usize = 100;
/// Pool transactions per stand-in block, so that the scan threads share them.
const POOL_TXS_PER_BLOCK: usize = 25;
/// The hard fork version a stand-in block claims: the newest that
/// monero-oxide scans. Beyond that, it only decides that unencrypted payment
/// IDs are dropped (from version 12 on, as wallet2 does).
const POOL_HARDFORK_VERSION: u8 = 16;

/// Each network's genesis block hash.
const MAINNET_GENESIS: &str = "418015bb9ae982a1975da7d79277c2705727a56894ba0fb246adaabb1f4632e3";
const TESTNET_GENESIS: &str = "48ca7cd3c8de5b6a4d53d2861fbdaedca141553559f9be9520068053cda8430b";
const STAGENET_GENESIS: &str = "76ee3cc98646292206cd3e86f74d88b4dcc1d937088645e9b0cbca84b7ce74eb";

/// Refuse a node on another network: its chain would look like a
/// reorganization deeper than any the wallet remembers, and a rescan.
pub async fn check_network(daemon: &Daemon, network: Network) -> Result<()> {
  let expected = match network {
    Network::Mainnet => MAINNET_GENESIS,
    Network::Testnet => TESTNET_GENESIS,
    Network::Stagenet => STAGENET_GENESIS,
  };
  if hex::encode(daemon.block_hash(0).await?) != expected {
    return Err(Error::msg("node is on a different network"));
  }
  Ok(())
}

/// The pool's transaction hashes, which tell nothing about the wallet.
pub(crate) async fn pool_hashes(daemon: &Daemon) -> Result<BTreeSet<String>> {
  #[derive(serde::Deserialize)]
  struct Pool {
    #[serde(default)]
    status: String,
    #[serde(default)]
    tx_hashes: Vec<String>,
  }
  let body = daemon
    .rpc_call("get_transaction_pool_hashes", None, POOL_RESPONSE_LIMIT)
    .await
    .map_err(|e| Error::msg(e.to_string()))?;
  let pool: Pool = serde_json::from_str(&body)?;
  if pool.status != "OK" {
    return Err(Error::msg(format!("pool listing failed: {}", pool.status)));
  }
  Ok(pool.tx_hashes.into_iter().collect())
}

/// One transaction's hash, fee, and each input's key image and ring.
type TxSpends = ([u8; 32], u64, Vec<([u8; 32], Vec<u64>)>);

/// What one block holds for this wallet, found outside the wallet lock.
pub struct BlockScan {
  height: u64,
  hash: [u8; 32],
  timestamp: u64,
  ringct_before: Option<u64>,
  ringct_after: Option<u64>,
  miner_tx: [u8; 32],
  outputs: Vec<WalletOutput>,
  old: Vec<OldOutput>,
  /// Every non-miner transaction's hash, fee, and each input's key image and
  /// ring (absolute output indexes). Matched against our key images when
  /// applied, under the lock, so outputs found earlier in the same batch
  /// count; the rings serve a wallet without the spend key ([`SpendCandidate`]).
  spends: Vec<TxSpends>,
}

fn ringct_outputs<P: PotentiallyPruned>(tx: &Transaction<P>) -> u64 {
  match tx {
    Transaction::V2 { prefix, .. } => prefix.outputs.len() as u64,
    Transaction::V1 { .. } => 0,
  }
}

fn fee(tx: &Transaction<Pruned>) -> u64 {
  match tx {
    Transaction::V2 { proofs: Some(proofs), .. } => proofs.base.fee,
    _ => 0,
  }
}

/// An output of ours in a version 1 transaction.
#[derive(Clone)]
pub struct OldOutput {
  tx: [u8; 32],
  index: u64,
  amount: u64,
  key: [u8; 32],
  key_offset: Zeroizing<DScalar>,
  subaddress: u32,
}

/// What one block holds for this wallet.
#[derive(Default)]
struct Found {
  outputs: Vec<WalletOutput>,
  old: Vec<OldOutput>,
}

/// Each input's key image and ring (absolute output indexes). Empty for an
/// input spending a version 1 output, whose ring counts among the outputs of
/// its amount: those numbers name nothing of ours.
fn key_images_and_rings(tx: &Transaction<Pruned>) -> Vec<([u8; 32], Vec<u64>)> {
  tx.prefix()
    .inputs
    .iter()
    .filter_map(|input| match input {
      Input::ToKey { key_image, key_offsets, amount } => {
        // Offsets are relative; the ring is their running sum.
        let mut at = 0u64;
        let ring = key_offsets
          .iter()
          .filter(|_| amount.unwrap_or(0) == 0)
          .map(|offset| {
            at = at.saturating_add(*offset);
            at
          })
          .collect();
        Some((key_image.to_bytes(), ring))
      }
      Input::Gen(_) => None,
    })
    .collect()
}

/// A `Scanner` with account 0's subaddresses registered up to `window`. The
/// open wallet keeps it between syncs ([`Wallet::scanner`]), so each
/// subaddress is registered once, not once a sync.
pub struct SubaddressScanner {
  scanner: Scanner,
  window: u32,
  /// The view key and the public spend key.
  keys: AccountKeys,
  /// The public spend keys of the addresses up to `old_window`, to know a
  /// version 1 output by: `Scanner` has its own, and does not give them out.
  /// Filled only once such a transaction is met, as the last ordinary ones
  /// are from 2019.
  addresses: HashMap<[u8; 32], u32>,
  old_window: Option<u32>,
}

impl SubaddressScanner {
  pub fn new(keys: &AccountKeys) -> Result<Self> {
    Ok(Self {
      scanner: Scanner::new(keys.view_pair()?),
      window: 0,
      keys: keys.without_spend()?,
      addresses: HashMap::new(),
      old_window: None,
    })
  }

  /// Have [`Self::addresses`] ready if any of `blocks` needs them.
  fn prepare_for(&mut self, blocks: &[ScannableBlock]) {
    let is_old = |b: &ScannableBlock| {
      matches!(b.block.miner_transaction(), Transaction::V1 { .. })
        || b.transactions.iter().any(|tx| matches!(tx, Transaction::V1 { .. }))
    };
    if self.old_window != Some(self.window) && blocks.iter().any(is_old) {
      for index in self.old_window.map_or(0, |w| w + 1)..=self.window {
        let spend = self.keys.subaddress_spend_public(0, index).compress().to_bytes();
        self.addresses.insert(spend, index);
      }
      self.old_window = Some(self.window);
    }
  }

  /// The outputs of ours in a block's version 1 transactions, the miner's
  /// included. As `Scanner` does for the others, but there is no view tag to
  /// look at first, and the amount is in the open.
  fn find_old(&self, block: &ScannableBlock) -> Vec<OldOutput> {
    let mut found = vec![];
    let mut look = |hash: [u8; 32], prefix: &TransactionPrefix| {
      let Ok(extra) = Extra::read(&mut prefix.extra.as_slice()) else { return };
      let Some((keys, additional)) = extra.keys() else { return };
      let derive = |key: &Point| self.keys.derivation(&dpoint(key));
      let shared: Vec<_> = keys.iter().map(derive).collect();
      for (i, output) in prefix.outputs.iter().enumerate() {
        let Some(amount) = output.amount.filter(|amount| *amount > 0) else { continue };
        let Some(key) = output.key.decompress() else { continue };
        let own = additional.as_ref().and_then(|keys| keys.get(i)).map(derive);
        for derivation in shared.iter().chain(&own) {
          let shared = AccountKeys::shared_scalar(derivation, i as u64);
          let spend = dpoint(&key) - (&shared * ED25519_BASEPOINT_TABLE);
          let Some(index) = self.addresses.get(&spend.compress().to_bytes()) else { continue };
          found.push(OldOutput {
            tx: hash,
            index: i as u64,
            amount,
            key: output.key.to_bytes(),
            key_offset: Zeroizing::new(shared + self.keys.subaddress_offset(0, *index)),
            subaddress: *index,
          });
          break;
        }
      }
    };
    let miner = block.block.miner_transaction();
    if let Transaction::V1 { prefix, .. } = miner {
      look(miner.hash(), prefix);
    }
    for (hash, tx) in block.block.transactions.iter().zip(&block.transactions) {
      if let Transaction::V1 { prefix, .. } = tx {
        look(*hash, prefix);
      }
    }
    found
  }

  /// Register subaddresses up to [`SUBADDRESS_LOOKAHEAD`] beyond `highest`,
  /// and none past [`MAX_SUBADDRESS`]: a payer reaching for the window's edge
  /// block after block could otherwise grow it without end.
  fn cover(&mut self, highest: u32) {
    let wanted = window_for(highest);
    for index in self.window + 1..=wanted {
      self.scanner.register_subaddress(SubaddressIndex::new(0, index).expect("index > 0"));
    }
    self.window = self.window.max(wanted);
  }
}

/// How many threads scan a batch: one per core, up to [`MAX_SCAN_THREADS`].
fn scan_threads() -> usize {
  std::thread::available_parallelism().map_or(1, |n| n.get()).clamp(1, MAX_SCAN_THREADS)
}

/// How many batches to fetch at once from the node at `address`.
fn fetch_width(address: &str) -> usize {
  if local_node(address) {
    LOCAL_FETCHES
  } else {
    PUBLIC_FETCHES
  }
}

/// Whether monerod would count this wallet's connections against its limit
/// for private addresses: the node is on this device or the local network
/// (monerod's private ranges are loopback, 10/8, 172.16/12, 192.168/16 and
/// IPv6 link-local), or is an onion or I2P service, which sees its own router
/// as the client.
fn local_node(address: &str) -> bool {
  let Ok(url) = reqwest::Url::parse(address) else {
    return false;
  };
  let Some(host) = url.host_str() else {
    return false;
  };
  match host.trim_start_matches('[').trim_end_matches(']').parse::<std::net::IpAddr>() {
    Ok(std::net::IpAddr::V4(ip)) => ip.is_loopback() || ip.is_private(),
    Ok(std::net::IpAddr::V6(ip)) => ip.is_loopback() || (ip.segments()[0] & 0xffc0) == 0xfe80,
    Err(_) => {
      let host = host.trim_end_matches('.').to_ascii_lowercase();
      host == "localhost"
        || [".localhost", ".local", ".onion", ".i2p"].iter().any(|s| host.ends_with(s))
    }
  }
}

/// A spawned batch download, stopped when dropped: a sync that fails or is
/// cancelled stops its downloads with it.
struct Fetch(tokio::task::JoinHandle<Result<Vec<ScannableBlock>>>);

impl Drop for Fetch {
  fn drop(&mut self) {
    self.0.abort();
  }
}

/// Downloads the batches of `[next, tip]` in order, up to `width` at once
/// and ahead of the scan.
///
/// The first batch is fetched alone, and the others only once it has passed
/// the sync's checks, so a sync that stops at its first check (a chain that
/// changed under the wallet) downloads one batch, not a window of them. A
/// fetch that fails once others have run may be a connection the node refused
/// over its per-address limit: its range is fetched again alone, and the rest
/// of the sync goes one batch at a time.
struct Fetcher {
  daemon: Daemon,
  next: u64,
  tip: u64,
  width: usize,
  started: bool,
  queue: VecDeque<(u64, u64, Fetch)>,
}

impl Fetcher {
  fn new(daemon: &Daemon, next: u64, tip: u64, width: usize) -> Self {
    Self { daemon: daemon.clone(), next, tip, width, started: false, queue: VecDeque::new() }
  }

  fn fill(&mut self) {
    let width = if self.started { self.width } else { 1 };
    while self.queue.len() < width && self.next <= self.tip {
      let (start, end) = (self.next, (self.next + BATCH as u64 - 1).min(self.tip));
      let daemon = self.daemon.clone();
      let fetch = Fetch(tokio::spawn(async move {
        Ok(daemon.contiguous_scannable_blocks(start as usize..=end as usize).await?)
      }));
      self.queue.push_back((start, end, fetch));
      self.next = end + 1;
    }
  }

  /// The next batch and its first height, or `None` past the tip.
  async fn next(&mut self) -> Result<Option<(u64, Vec<ScannableBlock>)>> {
    let first = !self.started;
    self.fill();
    let Some((start, end, mut fetch)) = self.queue.pop_front() else {
      return Ok(None);
    };
    let fetched = (&mut fetch.0)
      .await
      .unwrap_or_else(|e| Err(Error::msg(format!("block download stopped: {e}"))));
    let blocks = match fetched {
      Ok(blocks) => blocks,
      Err(_) if self.started && self.width > 1 => {
        self.queue.clear();
        self.width = 1;
        self.next = end + 1;
        self.daemon.contiguous_scannable_blocks(start as usize..=end as usize).await?
      }
      Err(e) => return Err(e),
    };
    self.started = true;
    // Keep downloading while this batch is scanned. After the first batch
    // the window opens on the next call instead, once the first has passed.
    if !first {
      self.fill();
    }
    Ok(Some((start, blocks)))
  }
}

/// The hash of the block before the wallet's next one, when it holds it.
fn previous_hash(data: &WalletData) -> Option<[u8; 32]> {
  let next = data.node.next_height;
  data
    .node
    .recent
    .back()
    .filter(|(h, ..)| next == Some(h + 1))
    .and_then(|(_, hash, _)| hex::decode(hash).ok()?.try_into().ok())
}

/// How a sync scans its batches: on how many threads, and the flag that stops
/// them between blocks.
#[derive(Clone)]
struct ScanControl {
  threads: usize,
  stop: Arc<AtomicBool>,
}

impl ScanControl {
  fn new(threads: usize) -> Self {
    Self { threads, stop: Arc::new(AtomicBool::new(false)) }
  }
}

/// Raises a sync's stop flag when the sync is dropped (paused, or the wallet
/// closed). Its scan runs on threads the sync cannot take back, and each holds
/// a copy of the view key; they stop at the next block instead of finishing
/// the batch.
struct StopOnDrop(Arc<AtomicBool>);

impl Drop for StopOnDrop {
  fn drop(&mut self) {
    self.0.store(true, Ordering::Relaxed);
  }
}

/// Each block's outputs for this wallet, as `scanner` finds them, on up to
/// `control.threads` threads. `first` is the first block's height. Blocks
/// are handed out one at a time, so a thread that drew small blocks takes
/// more.
fn scan_outputs(
  with: &SubaddressScanner,
  blocks: &[ScannableBlock],
  first: u64,
  control: &ScanControl,
) -> Result<Vec<Found>> {
  let scan = |scanner: &mut Scanner, i: usize| -> Result<Found> {
    let height = first + i as u64;
    let outputs = scanner
      .scan(blocks[i].clone())
      .map_err(|e| Error::msg(format!("scan failed at block {height}: {e}")))?
      .ignore_additional_timelock();
    Ok(Found { outputs, old: with.find_old(&blocks[i]) })
  };

  let next = AtomicUsize::new(0);
  let work = || {
    let mut scanner = with.scanner.clone();
    let mut mine = Vec::new();
    while !control.stop.load(Ordering::Relaxed) {
      let i = next.fetch_add(1, Ordering::Relaxed);
      if i >= blocks.len() {
        break;
      }
      mine.push((i, scan(&mut scanner, i)));
    }
    mine
  };
  let threads = control.threads.clamp(1, blocks.len().max(1));
  let mut done = Vec::with_capacity(threads);
  let mut panicked = false;
  std::thread::scope(|s| {
    // This thread takes a share too. A thread the system refuses leaves its
    // share to the others.
    let helpers: Vec<_> =
      (1..threads).filter_map(|_| std::thread::Builder::new().spawn_scoped(s, work).ok()).collect();
    done.push(work());
    // Every thread is joined, so none is left for the scope to find stopped.
    for helper in helpers {
      match helper.join() {
        Ok(mine) => done.push(mine),
        Err(_) => panicked = true,
      }
    }
  });
  if panicked {
    return Err(Error::msg("a scan thread stopped"));
  }
  if control.stop.load(Ordering::Relaxed) {
    return Err(Error::msg("the sync stopped"));
  }
  let mut found: Vec<Option<Result<Found>>> = (0..blocks.len()).map(|_| None).collect();
  for (i, result) in done.into_iter().flatten() {
    found[i] = Some(result);
  }
  // In block order, so the first failing block is the one reported.
  found
    .into_iter()
    .map(|r| r.unwrap_or_else(|| Err(Error::msg("a block was not scanned"))))
    .collect()
}

/// Scan `blocks`, which start at height `start`, covering subaddresses up to
/// `max_subaddress` and the lookahead, as `control` says. `previous`
/// is the hash of the block before `start` when the wallet has it: the first
/// block must build on it (monero-oxide checks the range's own links, not its
/// link to what the wallet already holds).
///
/// The result is what scanning the blocks one by one would give. A payment
/// that moves the subaddress window on changes what the blocks after it are
/// scanned for, so those blocks are scanned again with the wider window.
/// That happens for a payment to a subaddress above the highest handed out
/// or paid before, as when a restored wallet finds the subaddresses it handed
/// out earlier, once for each.
fn scan_blocks(
  scanner: &mut SubaddressScanner,
  max_subaddress: u32,
  start: u64,
  mut blocks: Vec<ScannableBlock>,
  mut next_ringct: Option<u64>,
  previous: Option<[u8; 32]>,
  control: &ScanControl,
) -> Result<Vec<BlockScan>> {
  scanner.cover(max_subaddress);

  if let (Some(previous), Some(first)) = (previous, blocks.first()) {
    if first.block.header.previous != previous {
      return Err(Error::msg("the node's chain changed under the wallet; it will resync"));
    }
  }
  // In block order, and cheap: numbers, RingCT indexes and spends.
  let mut out = Vec::with_capacity(blocks.len());
  for (offset, block) in blocks.iter_mut().enumerate() {
    let height = start + offset as u64;
    if block.block.number() as u64 != height {
      return Err(Error::msg("node returned a block with the wrong number"));
    }

    let count = ringct_outputs(block.block.miner_transaction())
      + block.transactions.iter().map(ringct_outputs).sum::<u64>();
    let ringct_before = next_ringct;
    if count != 0 {
      let first = match (next_ringct, block.output_index_for_first_ringct_output) {
        (Some(expected), Some(claimed)) if expected != claimed => {
          return Err(Error::msg(format!(
            "invalid node: block {height} claims RingCT outputs start at {claimed}, expected {expected}"
          )));
        }
        (Some(expected), _) => expected,
        (None, Some(claimed)) => claimed,
        (None, None) => {
          return Err(Error::msg(format!(
            "invalid node: block {height} has RingCT outputs but no index"
          )));
        }
      };
      block.output_index_for_first_ringct_output = Some(first);
      next_ringct = Some(first + count);
    } else {
      block.output_index_for_first_ringct_output = None;
    }

    let hash = block.block.hash();
    let timestamp = block.block.header.timestamp;
    let miner_tx = block.block.miner_transaction().hash();

    let mut spends = Vec::new();
    for (tx_hash, tx) in block.block.transactions.iter().zip(&block.transactions) {
      let images = key_images_and_rings(tx);
      if !images.is_empty() {
        spends.push((*tx_hash, fee(tx), images));
      }
    }

    out.push(BlockScan {
      height,
      hash,
      timestamp,
      ringct_before,
      ringct_after: next_ringct,
      miner_tx,
      outputs: Vec::new(),
      old: Vec::new(),
      spends,
    });
  }

  // The expensive part, side by side.
  scanner.prepare_for(&blocks);
  let mut found = scan_outputs(scanner, &blocks, start, control)?;
  for i in 0..blocks.len() {
    // A payment to a subaddress near the window's edge moves the window on,
    // for the blocks after this one.
    let subaddresses = found[i].outputs.iter().filter_map(|o| o.subaddress());
    let highest = subaddresses
      .filter(|s| s.account() == 0)
      .map(|s| s.address())
      .chain(found[i].old.iter().map(|o| o.subaddress))
      .max()
      .unwrap_or(0);
    let window = scanner.window;
    scanner.cover(highest);
    if scanner.window > window && i + 1 < blocks.len() {
      scanner.prepare_for(&blocks[i + 1..]);
      let rest = scan_outputs(scanner, &blocks[i + 1..], start + i as u64 + 1, control)?;
      found.truncate(i + 1);
      found.extend(rest);
    }
  }
  for (scan, found) in out.iter_mut().zip(found) {
    (scan.outputs, scan.old) = (found.outputs, found.old);
  }
  Ok(out)
}

fn payment_id_hex(id: Option<PaymentId>) -> String {
  match id {
    Some(PaymentId::Encrypted(bytes)) if bytes != [0; 8] => hex::encode(bytes),
    Some(PaymentId::Unencrypted(bytes)) => hex::encode(bytes),
    _ => String::new(),
  }
}

/// The subaddresses scanned for when `highest` is the highest handed out or
/// paid. None past the last the wallet hands out, whose address it would not
/// name.
pub(crate) fn window_for(highest: u32) -> u32 {
  highest.saturating_add(SUBADDRESS_LOOKAHEAD).min(MAX_SUBADDRESS)
}

fn bytes32(hex_str: &str) -> Option<[u8; 32]> {
  hex::decode(hex_str).ok()?.try_into().ok()
}

/// The lookups every block needs over the wallet's outputs, built once per
/// batch (under the lock, so nothing changes them meanwhile) and kept up to
/// date as its blocks are applied.
pub struct ScanIndex {
  /// Every output key the wallet holds: a repeat is the burning bug.
  seen_keys: HashSet<[u8; 32]>,
  /// Counted outputs by key image. A burnt duplicate has the same key image
  /// as the counted output and is left out, so a spend is always the counted
  /// output's.
  ours: HashMap<[u8; 32], usize>,
  /// Unspent outputs whose key image is unknown (the background copy has no
  /// spend key), by global index: any ring that includes one may be its
  /// spend. Burnt ones too: a wallet elsewhere may have spent through them.
  unknown: HashMap<u64, usize>,
}

impl ScanIndex {
  pub fn new(data: &WalletData) -> Self {
    let mut index =
      ScanIndex { seen_keys: HashSet::new(), ours: HashMap::new(), unknown: HashMap::new() };
    for (i, output) in data.outputs.iter().enumerate() {
      if let Some(key) = bytes32(&output.output_key) {
        index.seen_keys.insert(key);
      }
      index.add(i, output);
    }
    index
  }

  /// Add `output`, whose one-time key is `key`, to the wallet. If it is not
  /// the first with that key, which of them counts is decided again.
  fn keep(&mut self, data: &mut WalletData, key: [u8; 32], output: OwnedOutput) {
    let i = data.outputs.len();
    data.outputs.push(output);
    if self.seen_keys.insert(key) {
      self.add(i, &data.outputs[i]);
      return;
    }
    data.settle_burnt();
    let key = data.outputs[i].output_key.clone();
    for (i, twin) in data.outputs.iter().enumerate().filter(|(_, o)| o.output_key == key) {
      self.add(i, twin);
    }
  }

  fn add(&mut self, i: usize, output: &OwnedOutput) {
    if output.key_image.is_empty() {
      if output.spent.is_none() {
        self.unknown.insert(output.global_index, i);
      }
    } else if let Some(image) = bytes32(&output.key_image).filter(|_| !output.burnt) {
      self.ours.insert(image, i);
    }
  }
}

/// Apply one scanned block to the wallet. Must be called in block order, with
/// an `index` built from this wallet ([`ScanIndex::new`]) since its outputs
/// last changed otherwise.
pub fn apply_block(wallet: &mut Wallet, index: &mut ScanIndex, block: BlockScan) -> Result<()> {
  let expected = wallet.data.node.next_height;
  if expected != Some(block.height) {
    return Err(Error::msg(format!(
      "scan out of order: expected block {expected:?}, got {}",
      block.height
    )));
  }

  let tip_index = block.height;

  if !block.old.is_empty() && !wallet.keys.has_spend() {
    // Whose spend a ring is cannot be told for these, not even as possible
    // ones (`key_images_and_rings`), so a copy without the spend key would
    // pass over it. It stops here, and the wallet itself goes on.
    return Err(Error::msg("a block with an old output is left for the wallet itself to scan"));
  }
  for output in block.old {
    let key = decompress(output.key)?;
    if output.subaddress > wallet.data.max_subaddress {
      wallet.data.max_subaddress = output.subaddress.min(MAX_SUBADDRESS);
    }
    let owned = OwnedOutput {
      tx: hex::encode(output.tx),
      index_in_tx: output.index,
      global_index: 0,
      amount: output.amount,
      height: Some(block.height),
      unlock_height: tip_index + DEFAULT_LOCK_WINDOW as u64,
      account: 0,
      subaddress: output.subaddress,
      output_key: hex::encode(output.key),
      key_offset: Zeroizing::new(hex::encode(output.key_offset.to_bytes())),
      mask: Zeroizing::default(),
      key_image: hex::encode(wallet.keys.key_image(&key, &output.key_offset)?),
      kind: OutputKind::Old,
      time_lock: 0,
      spent: None,
      burnt: false,
      spend_candidates: vec![],
    };
    index.keep(&mut wallet.data, output.key, owned);
  }

  for output in block.outputs {
    let tx_hex = hex::encode(output.transaction());
    let key_bytes = output.key().compress().to_bytes();
    let key_hex = hex::encode(key_bytes);
    let repeat = index.seen_keys.contains(&key_bytes);
    let key_offset = dscalar(<[u8; 32]>::from(output.key_offset()))?;
    // Without the spend key (the background copy) there is no key image;
    // possible spends are recorded below instead.
    let key_image = if wallet.keys.has_spend() {
      hex::encode(wallet.keys.key_image(&output.key(), &key_offset)?)
    } else if repeat {
      // The same key's is the same, where the main wallet already knew it.
      let twin = |o: &&OwnedOutput| o.output_key == key_hex && !o.key_image.is_empty();
      wallet.data.outputs.iter().find(twin).map(|o| o.key_image.clone()).unwrap_or_default()
    } else {
      String::new()
    };
    let commitment = output.commitment().clone();
    let amount = commitment.amount;

    // A miner's lock is the usual one, and a block. Any other is the sender's.
    let from_miner = output.transaction() == block.miner_tx;
    let (kind, time_lock, additional) = match output.additional_timelock() {
      Timelock::None => (OutputKind::RingCt, 0, 0),
      Timelock::Block(b) if from_miner => (OutputKind::RingCt, 0, b as u64),
      Timelock::Time(_) if from_miner => (OutputKind::RingCt, 0, u64::MAX),
      Timelock::Block(b) => (OutputKind::TimeLocked, b as u64, b as u64),
      Timelock::Time(t) => (OutputKind::TimeLocked, t, u64::MAX),
    };
    let unlock_height = (tip_index + DEFAULT_LOCK_WINDOW as u64).max(additional);
    let (account, subaddress) =
      output.subaddress().map(|s| (s.account(), s.address())).unwrap_or((0, 0));
    if account == 0 && subaddress > wallet.data.max_subaddress {
      wallet.data.max_subaddress = subaddress.min(MAX_SUBADDRESS);
    }

    if kind.is_sendable() {
      let tx = wallet.data.txs.entry(tx_hex.clone()).or_insert_with(|| ChainTx {
        hash: tx_hex.clone(),
        height: Some(block.height),
        timestamp: block.timestamp,
        coinbase: from_miner,
        ..Default::default()
      });
      tx.received = tx.received.saturating_add(amount);
      tx.account = account;
      tx.subaddresses.insert(subaddress);
      if tx.payment_id.is_empty() {
        tx.payment_id = payment_id_hex(output.payment_id());
      }
    }

    let owned = OwnedOutput {
      tx: tx_hex,
      index_in_tx: output.index_in_transaction(),
      global_index: output.index_on_blockchain(),
      amount,
      height: Some(block.height),
      unlock_height,
      account,
      subaddress,
      output_key: key_hex,
      key_offset: Zeroizing::new(hex::encode(<[u8; 32]>::from(output.key_offset()))),
      mask: Zeroizing::new(hex::encode(<[u8; 32]>::from(commitment.mask))),
      key_image,
      kind,
      time_lock,
      spent: None,
      burnt: false,
      spend_candidates: vec![],
    };
    index.keep(&mut wallet.data, key_bytes, owned);
  }

  // Spends: our key images among this block's inputs, or, for outputs whose
  // key image is unknown, any ring that includes them.
  for (tx_hash, fee, images) in block.spends {
    let tx_hex = hex::encode(tx_hash);
    let mut spent = 0u64;
    for (image, ring) in images {
      if let Some(&i) = index.ours.get(&image) {
        let output = &mut wallet.data.outputs[i];
        if output.spent.is_none() && output.kind.is_sendable() {
          spent = spent.saturating_add(output.amount);
        }
        output.spent = Some(SpentBy { tx: tx_hex.clone(), height: Some(block.height) });
        continue;
      }
      for member in ring {
        if let Some(&i) = index.unknown.get(&member) {
          wallet.data.outputs[i].spend_candidates.push(SpendCandidate {
            key_image: hex::encode(image),
            tx: tx_hex.clone(),
            height: block.height,
            timestamp: block.timestamp,
            fee,
          });
        }
      }
    }
    if spent > 0 {
      let tx = wallet.data.txs.entry(tx_hex.clone()).or_insert_with(|| ChainTx {
        hash: tx_hex.clone(),
        height: Some(block.height),
        timestamp: block.timestamp,
        ..Default::default()
      });
      tx.spent = tx.spent.saturating_add(spent);
      tx.fee = fee;
    }
  }

  let node = &mut wallet.data.node;
  node.recent.push_back((block.height, hex::encode(block.hash), block.ringct_before));
  while node.recent.len() > RECENT_BLOCKS {
    node.recent.pop_front();
  }
  node.next_ringct_index = block.ringct_after;
  node.next_height = Some(block.height + 1);
  wallet.data.synced_height = block.height + 1;
  Ok(())
}

/// Discard everything above `fork` (the highest block still on the chain), or
/// everything when `fork` is `None`.
pub fn rollback(wallet: &mut Wallet, fork: Option<u64>) {
  let data = &mut wallet.data;
  if data.is_background {
    // The main wallet may still hold the discarded blocks; merging must not
    // carry them over (see `background::merge`).
    let from = fork.map_or(data.restore_height.unwrap_or(0), |f| f + 1);
    data.background_rescanned_from =
      Some(data.background_rescanned_from.map_or(from, |earlier| earlier.min(from)));
  }
  let above = |h: Option<u64>| match (h, fork) {
    (Some(h), Some(f)) => h > f,
    (Some(_), None) => true,
    (None, _) => false,
  };
  data.outputs.retain(|o| !above(o.height));
  for output in &mut data.outputs {
    if output.spent.as_ref().is_some_and(|s| above(s.height)) {
      output.spent = None;
    }
    output.spend_candidates.retain(|c| !above(Some(c.height)));
  }
  data.txs.retain(|_, tx| !above(tx.height));
  // What is gone may have been the counted one of several with its key.
  data.settle_burnt();
  match fork {
    Some(f) => {
      let removed_first = data.node.recent.iter().find(|(h, ..)| *h == f + 1).map(|(.., r)| *r);
      data.node.recent.retain(|(h, ..)| *h <= f);
      data.node.next_ringct_index = removed_first.unwrap_or(data.node.next_ringct_index);
      data.node.next_height = Some(f + 1);
      data.synced_height = f + 1;
    }
    None => data.restart_scan(),
  }
}

/// The pool as this wallet sees it, kept in memory only. Its transactions
/// show in the history as pending and are never counted in the balance or
/// spent, as wallet2 treats pool payments; each goes once it is mined or
/// leaves the pool. It is not kept while the spend key is away (background
/// mode, the background copy), as wallet2's background wallet does not scan
/// the pool either: without key images, a send's change would look like a
/// payment.
#[derive(Default)]
pub struct PoolView {
  /// Every pool transaction scanned, by hash, and what it holds for this
  /// wallet (`None`: nothing).
  scanned: HashMap<String, Option<PoolEntry>>,
}

struct PoolEntry {
  tx: ChainTx,
  /// The output keys it pays this wallet and what each is worth, to catch a
  /// repeat in another pool transaction (the burning bug).
  output_keys: Vec<([u8; 32], u64)>,
}

impl PoolView {
  /// The pool transactions that pay or spend this wallet.
  pub fn txs(&self) -> impl Iterator<Item = &ChainTx> {
    self.scanned.values().flatten().map(|entry| &entry.tx)
  }
}

/// What one pool transaction holds for this wallet, found outside the lock.
struct PoolScan {
  hash: [u8; 32],
  fee: u64,
  key_images: Vec<[u8; 32]>,
  outputs: Vec<WalletOutput>,
}

/// A block that holds `txs` and nothing else, for monero-oxide's `Scanner`,
/// which scans blocks, not single transactions. Its number, header and RingCT
/// index are made up, so what is found in it is never kept as an output
/// ([`PoolView`]).
fn stand_in_block(txs: Vec<([u8; 32], Transaction<Pruned>)>) -> ScannableBlock {
  let miner = Transaction::V2 {
    prefix: TransactionPrefix {
      additional_timelock: Timelock::None,
      inputs: vec![Input::Gen(0)],
      outputs: vec![],
      extra: vec![],
    },
    proofs: None,
  };
  let header = BlockHeader {
    hardfork_version: POOL_HARDFORK_VERSION,
    hardfork_signal: 0,
    timestamp: 0,
    previous: [0; 32],
    nonce: 0,
  };
  let (hashes, transactions) = txs.into_iter().unzip();
  ScannableBlock {
    block: Block::new(header, miner, hashes).expect("a miner transaction with one Gen input"),
    transactions,
    // `Scanner` scans nothing without one.
    output_index_for_first_ringct_output: Some(0),
  }
}

/// Scan pool transactions as stand-in blocks, on up to `control.threads`
/// threads.
fn scan_pool(
  scanner: &SubaddressScanner,
  txs: Vec<([u8; 32], Transaction<Pruned>)>,
  control: &ScanControl,
) -> Result<Vec<PoolScan>> {
  let mut scans: Vec<PoolScan> = txs
    .iter()
    .map(|(hash, tx)| PoolScan {
      hash: *hash,
      fee: fee(tx),
      key_images: key_images_and_rings(tx).into_iter().map(|(image, _)| image).collect(),
      outputs: vec![],
    })
    .collect();
  let position: HashMap<[u8; 32], usize> =
    scans.iter().enumerate().map(|(i, scan)| (scan.hash, i)).collect();
  let mut blocks = Vec::new();
  let mut txs = txs.into_iter().peekable();
  while txs.peek().is_some() {
    blocks.push(stand_in_block(txs.by_ref().take(POOL_TXS_PER_BLOCK).collect()));
  }
  for output in scan_outputs(scanner, &blocks, 0, control)?.into_iter().flat_map(|f| f.outputs) {
    // Nodes do not pass on a transaction with a time lock; one that lists it
    // all the same is not followed.
    if output.additional_timelock() != Timelock::None {
      continue;
    }
    if let Some(&i) = position.get(&output.transaction()) {
      scans[i].outputs.push(output);
    }
  }
  Ok(scans)
}

/// Bring the wallet's pool view up to date: drop what is no longer `listed`
/// and add what was scanned, against the wallet as it is now. A transaction
/// the wallet already lists (mined meanwhile, or one of its own sends, which
/// the history shows already) adds nothing.
fn apply_pool(wallet: &mut Wallet, listed: &BTreeSet<String>, scans: Vec<PoolScan>, now: u64) {
  let data = &wallet.data;
  let pool = &mut wallet.pool;
  pool.scanned.retain(|hash, _| listed.contains(hash));

  let mut worth = worth_by_key(&data.outputs, &data.sent);
  for (key, amount) in pool.scanned.values().flatten().flat_map(|e| e.output_keys.iter().copied()) {
    let most = worth.entry(key).or_default();
    *most = amount.max(*most);
  }
  // Our unspent outputs by key image, as a block's spends are matched.
  let ours: HashMap<[u8; 32], u64> = data
    .outputs
    .iter()
    .filter(|o| o.spent.is_none() && !o.burnt && o.kind.is_sendable())
    .filter_map(|o| Some((bytes32(&o.key_image)?, o.amount)))
    .collect();

  for scan in scans {
    let hash = hex::encode(scan.hash);
    if !listed.contains(&hash) {
      continue;
    }
    if data.txs.contains_key(&hash) || data.sent.contains_key(&hash) {
      pool.scanned.insert(hash, None);
      continue;
    }
    let mut tx = ChainTx { hash: hash.clone(), timestamp: now, ..Default::default() };
    let mut output_keys = Vec::new();
    for output in scan.outputs {
      let key = output.key().compress().to_bytes();
      let amount = output.commitment().amount;
      let before = worth.get(&key).copied().unwrap_or(0);
      if amount <= before {
        continue;
      }
      worth.insert(key, amount);
      output_keys.push((key, amount));
      let (account, subaddress) =
        output.subaddress().map(|s| (s.account(), s.address())).unwrap_or((0, 0));
      tx.received = tx.received.saturating_add(amount - before);
      tx.account = account;
      tx.subaddresses.insert(subaddress);
      if tx.payment_id.is_empty() {
        tx.payment_id = payment_id_hex(output.payment_id());
      }
    }
    for image in &scan.key_images {
      if let Some(amount) = ours.get(image) {
        tx.spent = tx.spent.saturating_add(*amount);
      }
    }
    if tx.spent > 0 {
      tx.fee = scan.fee;
    }
    let found = tx.received > 0 || tx.spent > 0;
    pool.scanned.insert(hash, found.then_some(PoolEntry { tx, output_keys }));
  }
}

/// Scan the pool transactions `listed` holds that were not scanned before,
/// up to [`POOL_SCAN_LIMIT`] of them, and update the wallet's pool view.
/// Every new transaction is downloaded, in hash order, whatever it holds, so
/// the requests tell the node nothing about the wallet.
async fn update_pool(
  cell: &crate::wallet::Session<'_>,
  daemon: &Daemon,
  listed: &BTreeSet<String>,
  control: &ScanControl,
) -> Result<()> {
  let new: Vec<[u8; 32]> = cell.with(|w| {
    Ok(
      listed
        .iter()
        .filter(|hash| !w.pool.scanned.contains_key(*hash))
        .filter_map(|hash| bytes32(hash))
        .take(POOL_SCAN_LIMIT)
        .collect(),
    )
  })?;
  let mut fetched = Vec::with_capacity(new.len());
  for chunk in new.chunks(POOL_FETCH_BATCH) {
    match daemon.pruned_transactions(chunk).await {
      Ok(txs) => fetched.extend(chunk.iter().copied().zip(txs)),
      // Most likely one left the pool meanwhile: the rest wait for the next
      // sync, which lists the pool again.
      Err(_) => break,
    }
  }
  let (mut scanner, max_subaddress) =
    cell.with(|w| Ok((w.take_scanner()?, w.data.max_subaddress)))?;
  let control = control.clone();
  let (scanner, scans) = tokio::task::spawn_blocking(move || {
    scanner.cover(max_subaddress);
    let scans = scan_pool(&scanner, fetched, &control);
    (scanner, scans)
  })
  .await
  .map_err(|e| Error::msg(format!("pool scan stopped: {e}")))?;
  cell.with(|w| {
    w.scanner = Some(scanner);
    apply_pool(w, listed, scans?, crate::state::now());
    Ok(())
  })
}

/// Find the highest recent block the daemon still has, newest first.
async fn find_fork(
  daemon: &Daemon,
  recent: &[(u64, String, Option<u64>)],
  tip: u64,
) -> Result<Option<u64>> {
  for (height, hash, _) in recent.iter().rev() {
    if *height > tip {
      continue;
    }
    let actual = daemon.block_hash(*height as usize).await?;
    if hex::encode(actual) == *hash {
      return Ok(Some(*height));
    }
  }
  Ok(None)
}

/// Where a new wallet's first sync starts, with the node's newest block at
/// `tip`: the block mined when the wallet was made (`created_at`, by this
/// device's clock), not the tip. A wallet whose address was handed out and
/// paid before the node could first be reached (no connection, Tor still
/// starting, made offline) would otherwise never see that payment, and a
/// rescan would go back no further.
///
/// wallet2 sets a generated wallet's start when it is made, from the node's
/// height or, with no node, its clock's estimate less a month. Here no node
/// is known yet at that moment, so the time is kept and counted back from
/// the tip at the first sync: the blocks expected since (one every
/// [`BLOCK_TIME`] seconds), half as many again for blocks that came faster,
/// and [`NEW_WALLET_MARGIN`]. Only the difference between two readings of the
/// clock is used, so a clock that is simply wrong does no harm; one set back
/// in between reads as no time passed. With no time recorded (a file from
/// before it was), the tip.
pub(crate) fn new_wallet_start(tip: u64, created_at: Option<u64>, now: u64) -> u64 {
  let Some(created_at) = created_at else { return tip };
  let blocks = now.saturating_sub(created_at).div_ceil(BLOCK_TIME);
  tip.saturating_sub(blocks.saturating_add(blocks / 2).saturating_add(NEW_WALLET_MARGIN))
}

/// Monero's target block time, in seconds.
const BLOCK_TIME: u64 = 120;
/// Blocks a new wallet's first sync goes back beyond its estimate.
const NEW_WALLET_MARGIN: u64 = 10;

/// One sync pass: resolve a new wallet's start, handle a reorganization, scan
/// up to the daemon's tip in batches (each applied under the lock), then
/// settle the wallet's own unmined sends.
///
/// A node behind the wallet is waited for, never followed down: only blocks
/// it has are compared with the wallet's, and with none in common there is
/// nothing to decide yet. The restore height changes only for a wallet that
/// has scanned nothing. Every network round trip happens before the state it
/// informs is changed, so a failed or cancelled call leaves it as it was.
pub async fn sync(cell: &crate::wallet::Session<'_>, daemon: &Daemon) -> Result<()> {
  let tip = daemon.latest_block_number().await? as u64;
  let chain_height = tip.saturating_add(1);

  let recent = cell.with(|w| {
    w.daemon_height = chain_height;
    if w.data.node.recent.is_empty() {
      if w.data.restore_height.is_none() {
        // A new wallet has no history before it was made, but this may not
        // be the moment it was made: start where the chain was then.
        let start = new_wallet_start(tip, w.data.created_at, crate::state::now());
        w.data.restore_height = Some(start);
        w.data.node.next_height = Some(start);
        w.data.synced_height = start;
      } else if w.data.node.next_height.is_some_and(|n| n > chain_height) {
        // A restore height above the tip (a mainnet date on testnet, say)
        // would scan nothing until the chain caught up; start at the tip.
        // Nothing was scanned, so this only lowers it.
        w.data.node.next_height = Some(tip);
        w.data.restore_height = Some(tip);
        w.data.synced_height = tip;
      }
    }
    Ok(w.data.node.recent.iter().cloned().collect::<Vec<_>>())
  })?;

  if let Some((newest_height, newest_hash, _)) = recent.last().cloned() {
    let shared: Vec<_> = recent.iter().filter(|(h, ..)| *h <= tip).cloned().collect();
    let Some((height, hash, _)) = shared.last().cloned() else {
      // The node is behind every block the wallet remembers: wait for it.
      return Ok(());
    };
    if hex::encode(daemon.block_hash(height as usize).await?) != hash {
      let fork = find_fork(daemon, &shared[..shared.len() - 1], tip).await?;
      let applied = cell.with(|w| {
        // Not if the state moved meanwhile (a background copy merged).
        let unchanged = w
          .data
          .node
          .recent
          .back()
          .is_some_and(|(h, hash, _)| *h == newest_height && *hash == newest_hash);
        if unchanged {
          rollback(w, fork);
        }
        Ok(unchanged)
      })?;
      if !applied {
        return Ok(());
      }
    } else if newest_height > tip {
      // Behind, but on the wallet's chain: nothing to scan yet.
      return Ok(());
    }
  }

  let (first, width) = cell.with(|w| {
    let address = w.endpoint.as_ref().map_or("", |(address, ..)| address.as_str());
    Ok((w.data.node.next_height, fetch_width(address)))
  })?;
  let mut fetcher = Fetcher::new(daemon, first.unwrap_or(chain_height), tip, width);
  let control = ScanControl::new(scan_threads());
  let _stop_on_drop = StopOnDrop(control.stop.clone());
  while let Some((start, blocks)) = fetcher.next().await? {
    // Read after the download: the wallet may have moved on meanwhile (a
    // background copy merged), and the next sync carries on from there. The
    // scanner is taken only now, so a download that fails does not lose it.
    let ready = cell.with(|w| {
      if w.data.node.next_height != Some(start) {
        return Ok(None);
      }
      let scanner = w.take_scanner()?;
      let data = &w.data;
      Ok(Some((scanner, data.max_subaddress, data.node.next_ringct_index, previous_hash(data))))
    })?;
    let Some((mut scanner, max_sub, next_ringct, previous)) = ready else {
      break;
    };
    // Off the runtime's threads, which keep the next batches downloading.
    let control = control.clone();
    let (scanner, scans) = tokio::task::spawn_blocking(move || {
      let scans =
        scan_blocks(&mut scanner, max_sub, start, blocks, next_ringct, previous, &control);
      (scanner, scans)
    })
    .await
    .map_err(|e| Error::msg(format!("scan stopped: {e}")))?;
    let applied = cell.with(|w| {
      w.scanner = Some(scanner);
      let scans = scans?;
      // And again after the scan, which ran outside the lock.
      if w.data.node.next_height != Some(start) || previous_hash(&w.data) != previous {
        return Ok(None);
      }
      let before = (w.data.txs.len(), w.data.outputs.len());
      let mut index = ScanIndex::new(&w.data);
      for scan in scans {
        apply_block(w, &mut index, scan)?;
      }
      Ok(Some((w.data.txs.len(), w.data.outputs.len()) != before))
    })?;
    let Some(found) = applied else {
      break;
    };
    // A batch that found something is told to the app at once, not at the end
    // of a catch-up that can run for minutes: an unattended run announces the
    // payment then. Only then, so the app does not read the wallet (and stall
    // the scan) after every batch.
    if found {
      cell.notify_if_changed();
    }
  }
  // Stop any downloads still under way before the pool is asked for.
  drop(fetcher);

  // The pool is scanned once the wallet is at the tip, and only with the
  // spend key ([`PoolView`]). It is also asked for while a send is unmined;
  // without it, only a conflicting spend on chain gives a send up.
  let (watch_pool, unmined) = cell.with(|w| {
    let watch = w.keys.has_spend() && w.data.node.next_height == Some(chain_height);
    if !w.keys.has_spend() {
      w.pool = PoolView::default();
    }
    Ok((watch, w.data.has_unmined_sends()))
  })?;
  let pool = if watch_pool || unmined { pool_hashes(daemon).await.ok() } else { None };
  if let (true, Some(listed)) = (watch_pool, &pool) {
    // Best effort: a pool the node cannot serve leaves the view as it was.
    let _ = update_pool(cell, daemon, listed, &control).await;
  }
  cell.with(|w| {
    w.settle_sent(chain_height, pool.as_ref());
    Ok(())
  })
}

#[cfg(test)]
#[path = "node_tests.rs"]
mod tests;
