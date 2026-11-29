//! What a wallet remembers between runs, and the figures derived from it.
//!
//! Both modes fill the same model: a list of owned outputs and a list of
//! transactions that touched the wallet. Node mode builds it block by block
//! from its own scan; light-wallet mode rebuilds it from the server's answers
//! on every refresh, after checking each one against the keys. Balances,
//! history and coin selection then work the same way for both.
//!
//! This is not a Monero protocol structure and not wallet2's file format; it
//! is serialized as JSON inside the encrypted wallet file (`file.rs`).

use std::collections::{BTreeMap, BTreeSet, VecDeque};

use serde::{Deserialize, Serialize};
use zeroize::{Zeroize, Zeroizing};

pub const FORMAT_VERSION: u32 = 1;

/// How many recent block hashes node mode keeps to find a reorganization's
/// fork point. A deeper reorganization rescans from the restore height.
pub const RECENT_BLOCKS: usize = 128;

/// The highest subaddress index (account 0) the wallet hands out or scans
/// for. Far above what the app uses (one per payment), and it bounds what a
/// scan registers: node mode looks a lookahead beyond the highest, so an index
/// near `u32::MAX` would stall every sync.
pub const MAX_SUBADDRESS: u32 = 100_000;

/// A send neither mined nor in the pool is given up on this long after it was
/// sent: wallet2's `tx_propagation_timeout`.
pub const FAILED_AFTER_SECS: u64 = 500;
/// ... and only once this many blocks have passed since, because a
/// light-wallet server's view of the pool can lag or be missing.
pub const FAILED_AFTER_BLOCKS: u64 = 10;

/// Unix seconds now.
pub fn now() -> u64 {
  std::time::SystemTime::now()
    .duration_since(std::time::UNIX_EPOCH)
    .map(|d| d.as_secs())
    .unwrap_or(0)
}

#[derive(Clone, Copy, PartialEq, Eq, Debug, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Mode {
  Lws,
  Node,
}

#[derive(Clone, Serialize, Deserialize, Default)]
#[serde(tag = "kind", rename_all = "lowercase")]
pub enum SeedRecord {
  #[default]
  None,
  Polyseed {
    phrase: Zeroizing<String>,
  },
  /// Restored from a 25-word seed: its language, as
  /// [`crate::seed::legacy_language_name`] names it, so the seed is shown in
  /// the words the user wrote down.
  Legacy {
    #[serde(default)]
    language: String,
  },
}

impl Drop for SeedRecord {
  fn drop(&mut self) {
    if let SeedRecord::Polyseed { phrase } = self {
      phrase.zeroize();
    }
  }
}

/// A spend of one of our outputs, as observed on chain (or in the pool).
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SpentBy {
  pub tx: String,
  pub height: Option<u64>,
}

/// A transaction whose ring includes one of our outputs, recorded by a
/// wallet without the spend key (the background copy). It is a spend of that
/// output exactly when its key image is the output's, which only the spend
/// key can tell; the main wallet checks when it merges the copy back. The
/// same idea as a light-wallet server's "possible spends".
#[derive(Clone, Serialize, Deserialize)]
pub struct SpendCandidate {
  pub key_image: String,
  pub tx: String,
  pub height: u64,
  pub timestamp: u64,
  pub fee: u64,
}

/// One output the wallet owns.
#[derive(Clone, Serialize, Deserialize)]
pub struct OwnedOutput {
  /// Transaction hash and index within it: the output's identity.
  pub tx: String,
  pub index_in_tx: u64,
  /// Index among all RingCT outputs on the chain; what rings reference.
  pub global_index: u64,
  pub amount: u64,
  /// Block the output was created in; `None` while in the pool.
  pub height: Option<u64>,
  /// The first chain height (block count) at which it may be spent.
  pub unlock_height: u64,
  pub account: u32,
  pub subaddress: u32,
  pub output_key: String,
  /// The scalar added to the private spend key to spend this output. Secret
  /// enough (it links the output to the wallet) to be kept only encrypted.
  pub key_offset: Zeroizing<String>,
  /// The commitment's mask, likewise.
  pub mask: Zeroizing<String>,
  pub key_image: String,
  /// Node mode: monero-oxide's own `WalletOutput` serialization, which is
  /// what its decoy selection takes.
  pub wallet_output: Option<Zeroizing<String>>,
  pub spent: Option<SpentBy>,
  /// A second output with an already-seen output key (the burning bug). Never
  /// counted or spent.
  #[serde(default)]
  pub burnt: bool,
  /// Without the spend key `key_image` is empty, and possible spends are
  /// kept here instead ([`SpendCandidate`]).
  #[serde(default)]
  pub spend_candidates: Vec<SpendCandidate>,
}

/// One transaction that touched the wallet, as the chain shows it.
#[derive(Clone, Serialize, Deserialize, Default)]
pub struct ChainTx {
  pub hash: String,
  pub height: Option<u64>,
  pub timestamp: u64,
  pub received: u64,
  pub spent: u64,
  pub fee: u64,
  pub account: u32,
  pub subaddresses: BTreeSet<u32>,
  pub payment_id: String,
  pub coinbase: bool,
}

/// A transaction this wallet built and published.
#[derive(Clone, Serialize, Deserialize)]
pub struct SentTx {
  pub hash: String,
  /// `r` then any additional keys, hex, as wallet2's `get_tx_key` returns.
  pub tx_key: Zeroizing<String>,
  pub destinations: Vec<(String, u64)>,
  pub amount: u64,
  pub fee: u64,
  pub change: u64,
  pub sent_at: u64,
  /// Key images of the outputs it spends: they are not spendable again, and
  /// not counted, while it is pending.
  pub key_images: Vec<String>,
  /// The chain height (block count) when it was sent.
  #[serde(default)]
  pub sent_height: u64,
  /// Given up on ([`WalletData::settle_sent`]): its inputs are spendable
  /// again and its change is not counted. Undone if it reappears.
  #[serde(default)]
  pub failed: bool,
}

/// Node mode's scan cursor.
#[derive(Clone, Serialize, Deserialize, Default)]
pub struct NodeScan {
  /// The next block to scan. `None` until the restore height is known.
  pub next_height: Option<u64>,
  /// What the next block's first RingCT output index must be, tracked locally
  /// from the first block scanned on (monero-interface's `ScannableBlock`
  /// asks callers to keep this rather than trust the node per block).
  pub next_ringct_index: Option<u64>,
  /// `(height, hash, ringct index before the block)` for the last
  /// [`RECENT_BLOCKS`] blocks, newest last.
  pub recent: VecDeque<(u64, String, Option<u64>)>,
}

#[derive(Clone, Serialize, Deserialize, Default)]
pub struct LwsInfo {
  pub start_height: Option<u64>,
  pub scanned_height: u64,
  pub blockchain_height: u64,
}

/// Everything persisted for one wallet.
#[derive(Clone, Serialize, Deserialize)]
pub struct WalletData {
  pub version: u32,
  pub network: u8,
  pub mode: Mode,
  pub spend: Option<Zeroizing<String>>,
  pub view: Zeroizing<String>,
  pub seed: SeedRecord,
  /// The first block to scan. `None` for a new wallet until the first
  /// successful sync, which sets it: in node mode to where the chain was when
  /// the wallet was made ([`Self::created_at`]), in light-wallet mode to the
  /// account's start on the server.
  pub restore_height: Option<u64>,
  pub attributes: BTreeMap<String, String>,
  pub outputs: Vec<OwnedOutput>,
  pub txs: BTreeMap<String, ChainTx>,
  pub sent: BTreeMap<String, SentTx>,
  /// Highest subaddress index (account 0) handed out, or found paid by node
  /// mode's scan; both modes scan for this many plus a lookahead.
  pub max_subaddress: u32,
  /// Wallet's synced height, in wallet2's sense: the number of blocks it has
  /// processed (the next block's height).
  pub synced_height: u64,
  pub node: NodeScan,
  pub lws: LwsInfo,
  /// The public spend key, hex. What a wallet without the private spend key
  /// (the background copy) derives its addresses from.
  #[serde(default)]
  pub spend_public: Option<String>,
  /// On the main wallet with background sync set up: the key of its view-only
  /// background copy, so every save can refresh the copy and an open can read
  /// it back, without the copy's own password.
  #[serde(default)]
  pub background: Option<crate::file::FileKeyRecord>,
  /// True on the background copy itself.
  #[serde(default)]
  pub is_background: bool,
  /// On the background copy: the main wallet's newest block (height, hash)
  /// when the copy was written from it. A merge needs the main wallet to be
  /// at exactly that block.
  #[serde(default)]
  pub background_base: Option<(u64, String)>,
  /// On the background copy: the lowest height a reorganization made it
  /// rescan from. A merge is refused when that is at or below the base, as
  /// the main wallet then holds blocks no longer on the chain.
  #[serde(default)]
  pub background_rescanned_from: Option<u64>,
  /// Node mode: the ring (absolute output indexes, sorted, the real one
  /// included) chosen for each output by key image. A later transaction
  /// spending the same output asks the node for the same ring again, so the
  /// node never sees two rings whose overlap is the real output (wallet2's
  /// ring database).
  #[serde(default)]
  pub rings: BTreeMap<String, Vec<u64>>,
  /// When a new wallet (one created with no restore height) was made, by this
  /// device's clock. Node mode's first sync starts from the block mined then,
  /// not from the tip it finds: the address may have been paid before the
  /// node could first be reached.
  #[serde(default)]
  pub created_at: Option<u64>,
}

impl WalletData {
  pub fn new(
    network: u8,
    mode: Mode,
    spend: Option<Zeroizing<String>>,
    view: Zeroizing<String>,
    seed: SeedRecord,
    restore_height: Option<u64>,
  ) -> Self {
    Self {
      version: FORMAT_VERSION,
      network,
      mode,
      spend,
      view,
      seed,
      restore_height,
      attributes: BTreeMap::new(),
      outputs: vec![],
      txs: BTreeMap::new(),
      sent: BTreeMap::new(),
      max_subaddress: 0,
      synced_height: restore_height.unwrap_or(0),
      node: NodeScan { next_height: restore_height, ..Default::default() },
      lws: LwsInfo::default(),
      spend_public: None,
      background: None,
      is_background: false,
      background_base: None,
      background_rescanned_from: None,
      rings: BTreeMap::new(),
      created_at: restore_height.is_none().then(now),
    }
  }

  /// The background copy of this wallet: everything a scan with the view key
  /// needs, and nothing that spends or proves a payment, or says whom the
  /// wallet paid. No spend key, no seed, no transaction keys, no recipients
  /// (as wallet2's background cache), none of the app's attributes, and no
  /// link to a background copy of its own. Outputs keep their key images, so the copy
  /// recognises spends of outputs the main wallet already knew.
  pub fn background_projection(&self, spend_public: &str) -> WalletData {
    let mut copy = self.clone();
    if let Some(spend) = copy.spend.as_mut() {
      spend.zeroize();
    }
    copy.spend = None;
    copy.seed = SeedRecord::None;
    copy.attributes.clear();
    for sent in copy.sent.values_mut() {
      sent.tx_key.zeroize();
      *sent.tx_key = String::new();
      sent.destinations.clear();
    }
    copy.background = None;
    copy.is_background = true;
    copy.spend_public = Some(spend_public.to_owned());
    copy.background_base = self.node.recent.back().map(|(height, hash, _)| (*height, hash.clone()));
    copy.background_rescanned_from = None;
    // Rings name the real input of past and future spends.
    copy.rings.clear();
    copy
  }

  /// Whether this wallet has scanned anything yet.
  pub fn has_scanned(&self) -> bool {
    match self.mode {
      Mode::Node => !self.node.recent.is_empty(),
      Mode::Lws => self.lws.scanned_height > 0,
    }
  }

  /// Point the scan back at the restore height (`None`: a new wallet's first
  /// sync decides it), keeping what was found. Light-wallet mode keeps no
  /// cursor of its own: the server says how far it scanned.
  pub fn restart_scan(&mut self) {
    self.synced_height = self.restore_height.unwrap_or(0);
    if self.mode == Mode::Node {
      self.node.recent.clear();
      self.node.next_ringct_index = None;
      self.node.next_height = self.restore_height;
    }
  }

  /// Forget everything scanned and start again from the restore height.
  pub fn reset_scan(&mut self) {
    self.outputs.clear();
    self.txs.clear();
    self.node = NodeScan::default();
    self.lws = LwsInfo::default();
    self.restart_scan();
  }

  /// wallet2's `set_refresh_from_block_height`: before anything was scanned
  /// it moves the start; afterwards it applies to the next rescan.
  pub fn set_restore_height(&mut self, height: u64) {
    self.restore_height = Some(height);
    if !self.has_scanned() {
      self.restart_scan();
    }
  }

  /// A sent transaction still waiting: not mined, and not given up on.
  fn awaiting(&self, sent: &SentTx) -> bool {
    !sent.failed && !self.txs.get(&sent.hash).is_some_and(|tx| tx.height.is_some())
  }

  /// Key images spent by sent transactions the chain does not show yet.
  pub fn pending_key_images(&self) -> BTreeSet<&str> {
    self
      .sent
      .values()
      .filter(|sent| self.awaiting(sent))
      .flat_map(|sent| sent.key_images.iter().map(String::as_str))
      .collect()
  }

  /// Whether any sent transaction is not mined yet (failed ones included:
  /// they are pending again if they reappear).
  pub fn has_unmined_sends(&self) -> bool {
    self.sent.values().any(|sent| !self.txs.get(&sent.hash).is_some_and(|tx| tx.height.is_some()))
  }

  /// Whether [`Self::settle_sent`] would give up on a send that nothing lists
  /// (not failed yet, with both its time and its blocks passed), if it knew
  /// the pool. Light-wallet mode's feed starts afresh to find out.
  pub fn sends_due_to_settle(&self, now: u64, chain_height: u64) -> bool {
    self.sent.values().any(|sent| {
      !sent.failed
        && !self.txs.contains_key(&sent.hash)
        && now >= sent.sent_at.saturating_add(FAILED_AFTER_SECS)
        && chain_height >= sent.sent_height.saturating_add(FAILED_AFTER_BLOCKS)
    })
  }

  /// After a successful sync, decide which unmined sends are given up on, as
  /// wallet2's `process_unconfirmed_transfer` does. `pool` is the pool's
  /// transaction hashes, `None` when unknown (then only a conflicting spend on
  /// chain fails a send).
  ///
  /// - Mined, or in the pool (also: listed by a light-wallet server without
  ///   a height): pending, even if given up on before.
  /// - One of its inputs spent on chain by another transaction: failed.
  /// - Otherwise failed once [`FAILED_AFTER_SECS`] and [`FAILED_AFTER_BLOCKS`]
  ///   have passed since it was sent, and it stays failed.
  pub fn settle_sent(&mut self, now: u64, chain_height: u64, pool: Option<&BTreeSet<String>>) {
    let spent_on_chain: BTreeMap<&str, &str> = self
      .outputs
      .iter()
      .filter_map(|o| match &o.spent {
        Some(SpentBy { tx, height: Some(_) }) if !o.key_image.is_empty() => {
          Some((o.key_image.as_str(), tx.as_str()))
        }
        _ => None,
      })
      .collect();
    for sent in self.sent.values_mut() {
      let listed = self.txs.get(&sent.hash);
      let mined = listed.is_some_and(|tx| tx.height.is_some());
      let in_pool = listed.is_some_and(|tx| tx.height.is_none())
        || pool.is_some_and(|p| p.contains(&sent.hash));
      let conflicted = sent
        .key_images
        .iter()
        .any(|ki| spent_on_chain.get(ki.as_str()).is_some_and(|tx| *tx != sent.hash));
      sent.failed = if mined || in_pool {
        false
      } else if conflicted || sent.failed {
        true
      } else {
        pool.is_some()
          && now >= sent.sent_at.saturating_add(FAILED_AFTER_SECS)
          && chain_height >= sent.sent_height.saturating_add(FAILED_AFTER_BLOCKS)
      };
    }
  }

  fn spendable_now(&self, output: &OwnedOutput, pending: &BTreeSet<&str>) -> bool {
    output.spent.is_none() && !output.burnt && !pending.contains(output.key_image.as_str())
  }

  /// Outputs neither spent on chain nor by a pending transaction of ours.
  pub fn unspent(&self) -> Vec<&OwnedOutput> {
    let pending = self.pending_key_images();
    self.outputs.iter().filter(|o| self.spendable_now(o, &pending)).collect()
  }

  /// Outputs that may be spent at chain height (block count) `chain_height`.
  pub fn unlocked(&self, chain_height: u64) -> Vec<&OwnedOutput> {
    self
      .unspent()
      .into_iter()
      .filter(|o| o.height.is_some() && o.unlock_height <= chain_height)
      .collect()
  }

  /// wallet2's balance: unspent outputs plus the change of pending sends.
  /// Summed with saturation: a light-wallet server can report outputs whose
  /// amounts together overflow.
  pub fn balance(&self) -> u64 {
    let unspent = saturating_sum(self.unspent().iter().map(|o| o.amount));
    // Until mined: a light-wallet server lists the send while it is in the
    // pool, but its change is not an output yet.
    let pending_change =
      saturating_sum(self.sent.values().filter(|sent| self.awaiting(sent)).map(|sent| sent.change));
    unspent.saturating_add(pending_change)
  }

  pub fn unlocked_balance(&self, chain_height: u64) -> u64 {
    saturating_sum(self.unlocked(chain_height).iter().map(|o| o.amount))
  }
}

pub fn saturating_sum(amounts: impl IntoIterator<Item = u64>) -> u64 {
  amounts.into_iter().fold(0, u64::saturating_add)
}

impl Drop for WalletData {
  fn drop(&mut self) {
    if let Some(spend) = self.spend.as_mut() {
      spend.zeroize();
    }
    self.view.zeroize();
  }
}
