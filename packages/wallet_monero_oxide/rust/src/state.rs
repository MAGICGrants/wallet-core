//! What a wallet remembers between runs, and the figures derived from it.
//!
//! Both modes fill the same model: a list of owned outputs and a list of
//! transactions that touched the wallet. Node mode builds it block by block
//! from its own scan; light-wallet mode rebuilds it from the server's answers
//! on every refresh, after checking each one against the keys. Balances,
//! history and coin selection then work the same way for both.
//!
//! This is not a Monero protocol structure and not wallet2's file format. What
//! of it is written to which file is in `contents.rs`: the files hold what was
//! found and sent, and the figures here are worked out from that again on every
//! open.

use std::{
  collections::{BTreeMap, BTreeSet, HashMap, VecDeque},
  sync::Arc,
};

use polyseed::Polyseed;
use zeroize::{Zeroize, Zeroizing};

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
/// ... and only once the scan has been over this many blocks since, and is
/// within as many of the chain's end: a send can be in a block that a
/// light-wallet server has yet to scan for the wallet.
pub const FAILED_AFTER_BLOCKS: u64 = 10;
/// How long nodes keep a transaction that is not mined in their pools: Monero's
/// `CRYPTONOTE_MEMPOOL_TX_LIVETIME`. Light-wallet mode gives up on a send only
/// then, as a server can run without a view of the pool and does not say so.
pub const POOL_LIFETIME_SECS: u64 = 3 * DAY;
const DAY: u64 = 24 * 60 * 60;
/// How deep a send is when its signed transaction is no longer kept.
pub const SETTLED_BLOCKS: u64 = 10;
/// How long a server that took a send may not list it before that means
/// anything. A node lists one it is passing on privately (Dandelion++) only to
/// its operator, for up to a few minutes.
pub const UNLISTED_AFTER_SECS: u64 = 180;

/// Unix seconds now.
pub fn now() -> u64 {
  std::time::SystemTime::now()
    .duration_since(std::time::UNIX_EPOCH)
    .map(|d| d.as_secs())
    .unwrap_or(0)
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Mode {
  Lws,
  Node,
}

#[derive(Clone, Default)]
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
    language: String,
  },
  /// Restored from the 25 words an app made of a BIP39 phrase. The backend
  /// never sees that phrase, which the app keeps.
  Bip39,
}

/// A seed to make a wallet from: how the wallet records it, and the root its
/// files are encrypted under ([`WalletData::root`]).
pub struct NewSeed {
  pub record: SeedRecord,
  pub root: Root,
}

/// What the keys of a wallet's files are derived from ([`WalletData::root`]).
/// Shared, so that a copy of the wallet's data copies a pointer: a save may
/// make one on any thread.
pub type Root = Arc<Zeroizing<[u8; 32]>>;

impl NewSeed {
  pub fn polyseed(seed: &Polyseed) -> Self {
    let record = SeedRecord::Polyseed { phrase: crate::seed::polyseed_phrase(seed) };
    Self { record, root: Arc::new(crate::seed::polyseed_files_root(seed)) }
  }

  /// `root` is what the app derived from the phrase, which it keeps.
  pub fn bip39(root: Zeroizing<[u8; 32]>) -> Self {
    Self { record: SeedRecord::Bip39, root: Arc::new(root) }
  }

  /// 25 words are the spend key, whose public half is in every address:
  /// whoever could work back from that would have anything derived from them.
  /// So the root is random, and the words alone do not open the files.
  pub fn legacy(language: &str) -> Self {
    let record = SeedRecord::Legacy { language: language.to_owned() };
    Self { record, root: Arc::new(crate::file::random_root()) }
  }

  /// Keys with no seed, for tests.
  #[cfg(test)]
  pub fn none() -> Self {
    Self { record: SeedRecord::None, root: Arc::new(crate::file::random_root()) }
  }
}

impl Drop for SeedRecord {
  fn drop(&mut self) {
    if let SeedRecord::Polyseed { phrase } = self {
      phrase.zeroize();
    }
  }
}

/// A spend of one of our outputs, as observed on chain (or in the pool).
#[derive(Clone, Debug)]
pub struct SpentBy {
  pub tx: String,
  pub height: Option<u64>,
}

/// A transaction whose ring includes one of our outputs, recorded by a
/// wallet without the spend key (the background copy). It is a spend of that
/// output exactly when its key image is the output's, which only the spend
/// key can tell; the main wallet checks when it merges the copy back. The
/// same idea as a light-wallet server's "possible spends".
#[derive(Clone)]
pub struct SpendCandidate {
  pub key_image: String,
  pub tx: String,
  pub height: u64,
  pub timestamp: u64,
  pub fee: u64,
}

/// What kind of output one is, as far as sending it goes.
#[derive(Clone, Copy, PartialEq, Eq, Debug, Default)]
pub enum OutputKind {
  #[default]
  RingCt,
  /// From a version 1 transaction, with its amount in the open.
  Old,
  /// RingCT, with a time lock its sender set (not a miner's usual one),
  /// whether or not it has run out.
  TimeLocked,
}

impl OutputKind {
  /// The others are kept and shown apart from the balance, never sent.
  pub fn is_sendable(self) -> bool {
    self == OutputKind::RingCt
  }
}

/// One output the wallet owns.
#[derive(Clone)]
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
  pub kind: OutputKind,
  /// The transaction's `unlock_time` as the chain has it, for a
  /// [`OutputKind::TimeLocked`] one: a block below 500,000,000, else a time.
  pub time_lock: u64,
  pub spent: Option<SpentBy>,
  /// Shares its output key with another output, which is the one counted (the
  /// burning bug, [`count_outputs`]). Never counted or spent.
  pub burnt: bool,
  /// Without the spend key `key_image` is empty, and possible spends are
  /// kept here instead ([`SpendCandidate`]).
  pub spend_candidates: Vec<SpendCandidate>,
}

impl OwnedOutput {
  /// As a send that spends it keeps it ([`SentTx::inputs`]).
  pub fn as_input(&self) -> Self {
    Self { spent: None, burnt: false, spend_candidates: vec![], ..self.clone() }
  }
}

/// One transaction that touched the wallet, as the chain shows it.
#[derive(Clone, Default)]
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
#[derive(Clone, Default)]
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
  pub sent_height: u64,
  /// Given up on ([`WalletData::settle_sent`]): its inputs are spendable
  /// again and its change is not counted. Undone if it reappears.
  pub failed: bool,
  /// Given up on because the server refused it, which is the server's word and
  /// no proof that the payment is not in the network. The user was told that it
  /// was refused, so the history leaves it out, unless it turns up after all.
  pub refused: bool,
  /// It was refused and turned up after all, which the user has yet to be told:
  /// they may be about to pay again. Until then no other send is built
  /// ([`crate::wallet::WalletCell::build`]).
  pub untold: bool,
  /// When it was given up on, by this device's clock. Stored in place of the
  /// flag above.
  pub given_up_at: Option<u64>,
  /// The height it was seen mined at (0: seen, at a height not known). Kept
  /// with the send, because a scan that starts again, or another mode's, does
  /// not list it until it gets there, and it is no less confirmed meanwhile.
  pub mined_at: Option<u64>,
  /// How [`Self::tx_key`] is made up: `r` then any additional keys, or (a
  /// light-wallet send of an earlier app) one key for each destination.
  pub key_per_destination: bool,
  pub payment_id: String,
  /// The signed transaction, to hand to a server again if none has it: never
  /// another in its place, which could be mined as well as this one. Kept
  /// until this is given up on, or [`SETTLED_BLOCKS`] deep: a reorganization
  /// can take it out of a block. Empty then, in the background copy, and for a
  /// send recorded before it was kept.
  pub signed: Vec<u8>,
  /// When a server last said that it had it: its word, and no more than that.
  pub taken_at: Option<u64>,
  /// The outputs it spends, as the wallet knew them then: another send can have
  /// to spend one of them ([`WalletData::unsettled`]), whatever a server says of
  /// it by that time. Empty once it is settled either way
  /// ([`WalletData::let_go_of_inputs`]), and in the background copy.
  pub inputs: Vec<OwnedOutput>,
  /// The server it was handed to ([`crate::wallet::Wallet::server`]), if known.
  pub server: Option<[u8; 32]>,
  /// Entries a newer app wrote for this send, kept as they are.
  pub unknown: Unknown,
}

impl SentTx {
  /// Whether no server is known to have it: the answer was lost, or the app was
  /// closed before there was one.
  pub fn unanswered(&self) -> bool {
    !self.signed.is_empty() && self.taken_at.is_none() && self.mined_at.is_none()
  }

  /// When it last went out, for how long to wait for it.
  fn last_out(&self) -> u64 {
    self.sent_at.max(self.taken_at.unwrap_or(0))
  }

  /// Whether it has been out for so long that no node's pool has it any more.
  fn left_the_pools(&self, now: u64) -> bool {
    now >= self.last_out().saturating_add(POOL_LIFETIME_SECS)
  }

  /// What it paid, if the record says: one taken over from an earlier app can
  /// be no more than a transaction key.
  pub fn paid(&self) -> Option<u64> {
    (self.amount > 0 || !self.destinations.is_empty()).then_some(self.amount)
  }

  fn spends(&self, output: &OwnedOutput) -> bool {
    self.key_images.contains(&output.key_image)
  }
}

/// Entries of a wallet file this version does not know, by number, as the CBOR
/// they were read as. They are written back with the next save.
pub type Unknown = Vec<(u64, Vec<u8>)>;

/// Where a wallet came from.
#[derive(Clone, Copy, PartialEq, Eq, Debug, Default)]
pub enum Origin {
  #[default]
  Created,
  Restored,
  Wallet2,
  Lwsf,
}

/// An earlier app's file this wallet was read from, as it was then.
#[derive(Clone, PartialEq, Eq, Debug)]
pub struct LegacyFile {
  pub name: String,
  pub size: u64,
  pub hash: [u8; 32],
}

/// What is left to do after a wallet was taken over from an earlier app's
/// files, until those are deleted.
#[derive(Clone, PartialEq, Eq, Debug, Default)]
pub struct Migration {
  /// The total the earlier app last showed, where it is known.
  pub old_total: Option<u64>,
  /// The transactions that total was of: hash, and height (0 while pending).
  /// Kept until the difference is settled.
  pub old_txs: Vec<(String, u64)>,
  /// This wallet's matched it, or the user accepted the difference.
  pub accepted: bool,
  /// The version of the app that did it.
  pub app_version: String,
  /// When, by this device's clock.
  pub time: u64,
  /// Files found beside those that were read, and not used: they did not
  /// open, or hold another wallet.
  pub unused_files: Vec<String>,
  /// What the wallet held in accounts other than the first, which this app
  /// neither scans nor spends.
  pub other_accounts: u64,
}

/// Node mode's scan cursor.
#[derive(Clone, Default)]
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

#[derive(Clone, Default)]
pub struct LwsInfo {
  pub start_height: Option<u64>,
  pub scanned_height: u64,
  pub blockchain_height: u64,
}

/// Everything persisted for one wallet.
#[derive(Clone)]
pub struct WalletData {
  pub network: u8,
  pub mode: Mode,
  pub spend: Option<Zeroizing<String>>,
  pub view: Zeroizing<String>,
  pub seed: SeedRecord,
  /// What the keys of the records and scan files are derived from
  /// (`contents::root`). It is in the keys file. The background copy has none.
  pub root: Option<Root>,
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
  pub spend_public: Option<String>,
  /// True on the background copy itself.
  pub is_background: bool,
  /// On the background copy: the main wallet's newest block (height, hash)
  /// when the copy was written from it. A merge needs the main wallet to be
  /// at exactly that block.
  pub background_base: Option<(u64, String)>,
  /// On the background copy: the lowest height a reorganization made it
  /// rescan from. A merge is refused when that is at or below the base, as
  /// the main wallet then holds blocks no longer on the chain.
  pub background_rescanned_from: Option<u64>,
  /// Node mode: the ring (absolute output indexes, sorted, the real one
  /// included) chosen for each output by key image. A later transaction
  /// spending the same output asks the node for the same ring again, so the
  /// node never sees two rings whose overlap is the real output (wallet2's
  /// ring database).
  pub rings: BTreeMap<String, Vec<u64>>,
  /// When a new wallet (one created with no restore height) was made, by this
  /// device's clock. Node mode's first sync starts from the block mined then,
  /// not from the tip it finds: the address may have been paid before the
  /// node could first be reached.
  pub created_at: Option<u64>,
  pub origin: Origin,
  /// The files of an earlier app it was read from.
  pub legacy_files: Vec<LegacyFile>,
  pub migration: Option<Migration>,
  /// Notes on transactions from an earlier app, by hash. The app keeps its own
  /// elsewhere; these are only carried along.
  pub notes: BTreeMap<String, String>,
  /// Entries a newer app wrote in the keys file and the records.
  pub unknown_keys: Unknown,
  pub unknown_records: Unknown,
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
      network,
      mode,
      spend,
      view,
      seed,
      root: None,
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
      is_background: false,
      background_base: None,
      background_rescanned_from: None,
      rings: BTreeMap::new(),
      created_at: restore_height.is_none().then(now),
      origin: if restore_height.is_none() { Origin::Created } else { Origin::Restored },
      legacy_files: vec![],
      migration: None,
      notes: BTreeMap::new(),
      unknown_keys: vec![],
      unknown_records: vec![],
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
    copy.root = None;
    copy.attributes.clear();
    for sent in copy.sent.values_mut() {
      sent.tx_key.zeroize();
      *sent.tx_key = String::new();
      sent.destinations.clear();
      sent.signed = vec![];
      sent.inputs.clear();
      sent.unknown.clear();
    }
    (copy.unknown_keys, copy.unknown_records) = (vec![], vec![]);
    (copy.legacy_files, copy.migration) = (vec![], None);
    copy.notes.clear();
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
    !sent.failed && self.unmined(sent)
  }

  /// Not seen mined, now or before.
  fn unmined(&self, sent: &SentTx) -> bool {
    sent.mined_at.is_none() && !self.txs.get(&sent.hash).is_some_and(|tx| tx.height.is_some())
  }

  /// The send `hash`, if it is one to hand to a server again should the server
  /// not have it: still waiting, with its signed transaction at hand, and not
  /// taken by a server moments ago.
  pub fn resendable(&self, hash: &str, now: u64) -> Option<&SentTx> {
    self.sent.get(hash).filter(|sent| {
      let listed_by_now =
        sent.taken_at.is_none_or(|at| now >= at.saturating_add(UNLISTED_AFTER_SECS));
      self.awaiting(sent) && !sent.signed.is_empty() && listed_by_now
    })
  }

  /// Whether the scan has been over the block at `height`.
  fn has_covered(&self, height: u64) -> bool {
    // 0 is "seen mined, at a height not known".
    height > 0
      && self.scan_start().is_some_and(|start| start <= height)
      && height < self.synced_height
  }

  /// The first block the scan looks at.
  fn scan_start(&self) -> Option<u64> {
    match self.mode {
      Mode::Node => self.restore_height,
      Mode::Lws => self.lws.start_height,
    }
  }

  /// Whether the scan has found an output that `sent` spends. Without one it
  /// says nothing of a send it does not list: a light-wallet server whose account
  /// began later, or that scans no subaddresses, cannot tell that it is ours.
  fn holds_an_input(&self, sent: &SentTx) -> bool {
    self.outputs.iter().any(|output| sent.spends(output))
  }

  /// A send seen mined that the scan does not list, though it has been over its
  /// block ([`Self::settle_sent`] keeps one whose inputs the scan does not have).
  pub fn mined_unlisted(&self, sent: &SentTx) -> bool {
    sent.mined_at.is_some_and(|height| self.has_covered(height))
      && !self.txs.contains_key(&sent.hash)
  }

  /// Key images spent by sent transactions the chain does not show yet: those
  /// waiting, and those seen mined, by a scan that has not got back to them.
  pub fn pending_key_images(&self) -> BTreeSet<&str> {
    let shown = |sent: &SentTx| self.txs.get(&sent.hash).is_some_and(|tx| tx.height.is_some());
    self
      .sent
      .values()
      .filter(|sent| !sent.failed && !shown(sent))
      .flat_map(|sent| sent.key_images.iter().map(String::as_str))
      .collect()
  }

  /// What each earlier send spends whose end is not known: refused, or given up
  /// on because nothing showed it. A new send has to spend an output of each
  /// (`send::select`). A server's refusal is its word, and so is that it does not
  /// have a payment; whatever became of the first, the two can then never both
  /// be mined.
  ///
  /// That ends when the first can no longer be mined: a mined transaction spent
  /// one of its outputs, no node's pool has it any more, or one of its outputs
  /// never was on the chain ([`Self::give_up_on_unknown_inputs`]). A later send
  /// of ours that still stands and spends one rules it out as well. In
  /// light-wallet mode the first two are a server's word: it can list a spend
  /// that is not there, or keep the payment for longer than pools do.
  ///
  /// The outputs are the wallet's own copies, as a server can call one locked or
  /// not list it. Where it lists one that can be sent at `chain_height`, that is
  /// taken, as a reorganization can have moved it; and so is one of the same key
  /// that is worth more, which spending the copy would lose.
  pub fn unsettled(&self, now: u64, chain_height: u64) -> Vec<Vec<OwnedOutput>> {
    let mined =
      self.outputs.iter().filter(|o| o.spent.as_ref().is_some_and(|s| s.height.is_some()));
    let standing = self.sent.values().filter(|sent| !sent.failed);
    let ruled_out: BTreeSet<&str> = mined
      .map(|o| o.key_image.as_str())
      .chain(standing.flat_map(|sent| sent.key_images.iter().map(String::as_str)))
      .collect();
    let as_listed = |copy: &OwnedOutput| {
      let listed = self.outputs.iter().find(|o| !o.burnt && o.key_image == copy.key_image);
      let better = |o: &&OwnedOutput| {
        o.amount > copy.amount
          || (o.kind.is_sendable() && o.height.is_some() && o.unlock_height <= chain_height)
      };
      listed.filter(better).unwrap_or(copy).clone()
    };
    self
      .sent
      .values()
      .filter(|sent| sent.failed && !sent.left_the_pools(now) && !sent.inputs.is_empty())
      .filter(|sent| !sent.key_images.iter().any(|image| ruled_out.contains(image.as_str())))
      .map(|sent| sent.inputs.iter().map(as_listed).collect())
      .collect()
  }

  /// Whether any sent transaction is not mined yet (failed ones included:
  /// they are pending again if they reappear).
  pub fn has_unmined_sends(&self) -> bool {
    self.sent.values().any(|sent| self.unmined(sent))
  }

  /// Whether [`Self::settle_sent`] would give up on a send that nothing lists,
  /// if it knew the pool. Light-wallet mode's feed starts afresh to find out.
  pub fn sends_due_to_settle(&self, now: u64, chain_height: u64) -> bool {
    let waiting = |sent: &&SentTx| sent.mined_at.is_none();
    self.sent.values().filter(waiting).any(|sent| self.overdue(sent, now, chain_height))
  }

  /// Whether nothing lists a send, and it has been out for long enough to give
  /// up on it. Counted in blocks the scan has been over: those it has not say
  /// nothing.
  fn overdue(&self, sent: &SentTx, now: u64, chain_height: u64) -> bool {
    let scanned = chain_height.min(self.synced_height);
    !sent.failed
      && !self.txs.contains_key(&sent.hash)
      && scanned >= sent.sent_height.saturating_add(FAILED_AFTER_BLOCKS)
      && scanned.saturating_add(FAILED_AFTER_BLOCKS) >= chain_height
      && match self.mode {
        Mode::Node => now >= sent.last_out().saturating_add(FAILED_AFTER_SECS),
        Mode::Lws => sent.left_the_pools(now) && self.holds_an_input(sent),
      }
  }

  /// After a successful sync, decide which unmined sends are given up on, as
  /// wallet2's `process_unconfirmed_transfer` does. `pool` is the pool's
  /// transaction hashes, `None` when unknown (then only a conflicting spend on
  /// chain fails a send).
  ///
  /// - Mined, or in the pool (also: listed by a light-wallet server without
  ///   a height): pending, even if refused or given up on before.
  /// - Seen mined before, by a scan that has not got back to that block or does
  ///   not have what it spends: confirmed, and left as it is.
  /// - One of its inputs spent on chain by another transaction: failed.
  /// - Otherwise failed once it has been out for [`FAILED_AFTER_SECS`] and
  ///   [`FAILED_AFTER_BLOCKS`], and it stays failed. The time starts again when a
  ///   server takes it on being sent again. In light-wallet mode the time is
  ///   [`POOL_LIFETIME_SECS`], and only a scan that has one of its inputs counts.
  pub fn settle_sent(&mut self, now: u64, chain_height: u64, pool: Option<&BTreeSet<String>>) {
    // Sent under a height, or at a time, that was wrong: it would be waited for
    // until the chain, or the clock, got there. A chain that ends before the
    // wallet's own blocks is no measure, nor is a clock that is behind them.
    let ahead = chain_height >= self.synced_height;
    let blocks = self.txs.values().filter(|tx| tx.height.is_some());
    let newest = blocks.map(|tx| tx.timestamp).max().unwrap_or(0);
    let corrected = |at: u64| if now > newest && at > now.saturating_add(DAY) { now } else { at };
    for sent in self.sent.values_mut().filter(|sent| sent.mined_at.is_none()) {
      if ahead {
        sent.sent_height = sent.sent_height.min(chain_height);
      }
      sent.sent_at = corrected(sent.sent_at);
      sent.taken_at = sent.taken_at.map(corrected);
    }
    let spent_on_chain: BTreeMap<&str, (&str, u64)> = self
      .outputs
      .iter()
      .filter_map(|o| match &o.spent {
        Some(SpentBy { tx, height: Some(height) }) if !o.key_image.is_empty() => {
          Some((o.key_image.as_str(), (tx.as_str(), *height)))
        }
        _ => None,
      })
      .collect();
    let hashes = |which: &dyn Fn(&SentTx) -> bool| -> BTreeSet<String> {
      self.sent.values().filter(|sent| which(sent)).map(|sent| sent.hash.clone()).collect()
    };
    let waits = |hash: &str| {
      self.txs.get(hash).is_some_and(|tx| tx.height.is_none())
        || pool.is_some_and(|p| p.contains(hash))
    };
    // The scan has been over that block and it is not there: a reorganization
    // took it out.
    let gone = hashes(&|sent| {
      sent.mined_at.is_some_and(|height| self.has_covered(height))
        && (waits(&sent.hash) || self.mined_unlisted(sent) && self.holds_an_input(sent))
    });
    // In light-wallet mode the three days start again with that: it was a
    // server's word that it was mined, and is one that it is not.
    let taken_back = |hash: &str| self.mode == Mode::Lws && gone.contains(hash);
    let overdue = hashes(&|sent| {
      pool.is_some()
        && (sent.mined_at.is_none() || gone.contains(&sent.hash))
        && !taken_back(&sent.hash)
        && self.overdue(sent, now, chain_height)
    });
    for sent in self.sent.values_mut() {
      let listed = self.txs.get(&sent.hash);
      let mined = listed.is_some_and(|tx| tx.height.is_some());
      if let Some(height) = listed.and_then(|tx| tx.height) {
        sent.mined_at = Some(height);
      } else if gone.contains(&sent.hash) {
        sent.mined_at = None;
      } else if sent.mined_at.is_some() {
        continue;
      }
      let in_pool = listed.is_some_and(|tx| tx.height.is_none())
        || pool.is_some_and(|p| p.contains(&sent.hash));
      let conflict = sent
        .key_images
        .iter()
        .filter_map(|ki| spent_on_chain.get(ki.as_str()))
        .find(|(tx, _)| *tx != sent.hash);
      if in_pool && (sent.failed || sent.unanswered()) || taken_back(&sent.hash) {
        // The attempt whose answer was lost, or that was refused, had arrived; or
        // the wait starts again.
        sent.taken_at = Some(now);
      }
      sent.failed = if mined || in_pool {
        false
      } else {
        conflict.is_some() || sent.failed || overdue.contains(&sent.hash)
      };
      sent.untold = !sent.failed && (sent.untold || sent.refused);
      sent.refused &= sent.failed;
      sent.given_up_at = sent.failed.then(|| sent.given_up_at.unwrap_or(now));
      let deep = |height: u64| chain_height >= height.saturating_add(SETTLED_BLOCKS);
      let settled = sent.mined_at.is_some_and(deep);
      if settled || sent.failed {
        sent.signed = vec![];
      }
      if sent.failed && conflict.is_some_and(|(_, height)| deep(*height)) {
        sent.inputs.clear();
      } else if sent.inputs.is_empty() && !settled && !(sent.failed && sent.left_the_pools(now)) {
        // Recorded without them, by an earlier version or an earlier app.
        let spent = self.outputs.iter().filter(|o| !o.burnt && sent.spends(o));
        sent.inputs = spent.map(OwnedOutput::as_input).collect();
      }
    }
    // Which output of a key counts depends on the sends given up on.
    if self.outputs.iter().any(|o| o.burnt) {
      self.settle_burnt();
    }
  }

  /// The server refused the send `hash`: its inputs are free again, but for what
  /// [`Self::unsettled`] says. False if a sync has found it meanwhile, in the
  /// pool or a block: it went out, whatever the answer says.
  pub fn refuse(&mut self, hash: &str, now: u64) -> bool {
    let listed = self.txs.contains_key(hash);
    let Some(sent) = self.sent.get_mut(hash) else { return true };
    if listed || sent.mined_at.is_some() || sent.taken_at.is_some() {
      return false;
    }
    (sent.failed, sent.refused, sent.given_up_at) = (true, true, Some(now));
    sent.signed = vec![];
    if self.outputs.iter().any(|o| o.burnt) {
      self.settle_burnt();
    }
    true
  }

  /// Let go of what each send spends that is mined deep enough to be settled. The
  /// wallet's own scan settles that; in light-wallet mode it takes two servers,
  /// the one the send was handed to and `server`, as until then
  /// [`Self::give_up_on_unknown_inputs`] can find that there was no such payment.
  pub fn let_go_of_inputs(&mut self, server: Option<&[u8; 32]>, chain_height: u64) {
    let own_scan = self.mode == Mode::Node;
    for sent in self.sent.values_mut().filter(|sent| !sent.inputs.is_empty()) {
      let mined = self.txs.get(&sent.hash).and_then(|tx| tx.height);
      let settled = mined.is_some_and(|at| chain_height >= at.saturating_add(SETTLED_BLOCKS));
      if settled && (own_scan || sent.server.as_ref() != server) {
        sent.inputs.clear();
      }
    }
  }

  /// Give up on each send that spends an output `server` does not know, though
  /// it would if there were such an output: it never was on the chain, so the
  /// send cannot be mined. Another server than the one that the send was handed
  /// to has to say so, or, in node mode, this wallet's own scan. Without this,
  /// the wallet could pay with nothing but that output after the user has moved
  /// on. One that waits, or that the first server called mined, is given up on
  /// only when it has left every pool, as this is one server's word again.
  ///
  /// Known it would be if the scan goes from where the wallet began to the
  /// chain's end, the output's block with it, and looked for its subaddress. A
  /// light-wallet server need not scan any but the primary address, and does not
  /// say so; one that lists an output no newer, to as high a subaddress, did.
  pub fn give_up_on_unknown_inputs(&mut self, server: &[u8; 32], now: u64, chain_height: u64) {
    let whole = self.scan_start().is_some_and(|start| self.restore_height.unwrap_or(0) >= start)
      && self.synced_height.saturating_add(FAILED_AFTER_BLOCKS) >= chain_height;
    if !whole {
      return;
    }
    let looked_for = |input: &OwnedOutput| match self.mode {
      Mode::Node => input.account == 0 && input.subaddress <= self.max_subaddress,
      Mode::Lws => {
        (input.account, input.subaddress) == (0, 0)
          || self.outputs.iter().any(|o| {
            o.account == input.account
              && o.subaddress >= input.subaddress
              && o.height.is_some_and(|height| input.height.is_some_and(|h| height <= h))
          })
      }
    };
    let made_up = |input: &OwnedOutput| {
      input.height.is_some_and(|height| self.has_covered(height))
        && looked_for(input)
        && !self.outputs.iter().any(|o| o.key_image == input.key_image)
    };
    let hopeless: Vec<String> = self
      .sent
      .values()
      .filter(|sent| sent.mined_at.is_none() || self.mined_unlisted(sent))
      .filter(|sent| !self.txs.contains_key(&sent.hash))
      .filter(|sent| sent.server.is_some_and(|its| its != *server))
      .filter(|sent| sent.failed || sent.left_the_pools(now))
      .filter(|sent| sent.inputs.iter().any(made_up))
      .map(|sent| sent.hash.clone())
      .collect();
    for hash in hopeless {
      let Some(sent) = self.sent.get_mut(&hash) else { continue };
      (sent.failed, sent.given_up_at) = (true, Some(sent.given_up_at.unwrap_or(now)));
      (sent.signed, sent.inputs, sent.mined_at) = (vec![], vec![], None);
    }
  }

  /// Decide again which outputs count ([`count_outputs`]), and what the
  /// transactions of those that share a key received. After anything that
  /// adds or removes outputs, or on data from elsewhere.
  pub fn settle_burnt(&mut self) {
    let credits = count_outputs(&mut self.outputs, &self.sent);
    let mut received: BTreeMap<&str, u64> =
      credits.keys().map(|i| (self.outputs[*i].tx.as_str(), 0)).collect();
    for (i, output) in self.outputs.iter().enumerate() {
      if let Some(sum) = received.get_mut(output.tx.as_str()) {
        *sum = sum.saturating_add(credits.get(&i).copied().unwrap_or_else(|| credit(output)));
      }
    }
    for (hash, sum) in received {
      if let Some(tx) = self.txs.get_mut(hash) {
        tx.received = sum;
      }
    }
  }

  fn unspent_now(&self, output: &OwnedOutput, pending: &BTreeSet<&str>) -> bool {
    output.spent.is_none() && !output.burnt && !pending.contains(output.key_image.as_str())
  }

  fn spendable_now(&self, output: &OwnedOutput, pending: &BTreeSet<&str>) -> bool {
    output.kind.is_sendable() && self.unspent_now(output, pending)
  }

  /// What the wallet holds of the kinds it does not send ([`OutputKind`]),
  /// which is no part of the balance.
  pub fn not_sent(&self) -> u64 {
    let pending = self.pending_key_images();
    let kept = |o: &&OwnedOutput| !o.kind.is_sendable() && self.unspent_now(o, &pending);
    saturating_sum(self.outputs.iter().filter(kept).map(|o| o.amount))
  }

  /// Outputs neither spent on chain nor by a pending transaction of ours.
  pub fn unspent(&self) -> Vec<&OwnedOutput> {
    let pending = self.pending_key_images();
    self.outputs.iter().filter(|o| self.spendable_now(o, &pending)).collect()
  }

  /// Whether this wallet holds what the earlier app last showed
  /// ([`Migration::old_total`]), allowing for what came and went since. `None`
  /// where nothing tells: no total was kept, or something it counted as
  /// pending then has been settled since, one way or the other.
  pub fn matches_old_total(&self) -> Option<bool> {
    let migration = self.migration.as_ref()?;
    let then = i128::from(migration.old_total?);
    let old: BTreeMap<&str, u64> =
      migration.old_txs.iter().map(|(hash, height)| (hash.as_str(), *height)).collect();
    let since: i128 = self
      .txs
      .values()
      .filter(|tx| !old.contains_key(tx.hash.as_str()))
      .map(|tx| i128::from(tx.received) - i128::from(tx.spent))
      .sum();
    // As the earlier apps counted: everything the wallet holds.
    let now = i128::from(self.balance()) + i128::from(self.not_sent());
    if now == then + since {
      return Some(true);
    }
    let settled_since =
      old.iter().any(|(hash, height)| *height == 0 && self.txs.contains_key(*hash));
    if settled_since {
      None
    } else {
      Some(false)
    }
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
    // pool, but its change is not an output yet. Only of a send the scan knows
    // something of: change of what is not in the balance is not either.
    let known = |sent: &&SentTx| self.txs.contains_key(&sent.hash) || self.holds_an_input(sent);
    let waiting = self.sent.values().filter(|sent| self.awaiting(sent)).filter(known);
    unspent.saturating_add(saturating_sum(waiting.map(|sent| sent.change)))
  }

  pub fn unlocked_balance(&self, chain_height: u64) -> u64 {
    saturating_sum(self.unlocked(chain_height).iter().map(|o| o.amount))
  }
}

/// Outputs that share a one-time key share its key image, so only one of them
/// can ever be spent (the burning bug). Marks all but one of each such group
/// `burnt`, as wallet2 counts them:
///
/// - the largest counts, the earliest of equals;
/// - a transaction is credited with only what its output added to those before
///   it, so a repeat never looks like a second payment;
/// - an output that arrives once the key is spent adds nothing, a send of ours
///   that is not mined yet included: it can never be spent;
/// - one of a kind this wallet does not send ([`OutputKind`]) does not take the
///   place of one it does, and is credited to no transaction.
///
/// Without the key image (the background copy, a view-only session) nothing
/// tells whether the key is spent, so the first counts and a repeat adds
/// nothing; the main wallet decides again when it merges.
///
/// Returns what each output that shares its key, or did until now, is worth
/// to its transaction, by position. Any other is worth what [`credit`] says.
pub fn count_outputs(
  outputs: &mut [OwnedOutput],
  sent: &BTreeMap<String, SentTx>,
) -> BTreeMap<usize, u64> {
  let mut by_key: BTreeMap<&str, Vec<usize>> = BTreeMap::new();
  for (i, output) in outputs.iter().enumerate() {
    by_key.entry(&output.output_key).or_default().push(i);
  }
  let groups: Vec<Vec<usize>> =
    by_key.into_values().filter(|group| group.len() > 1 || outputs[group[0]].burnt).collect();

  let mut credits = BTreeMap::new();
  for mut group in groups {
    // In chain order, which a light-wallet server's list need not be in.
    let height = |i: usize| outputs[i].height.unwrap_or(u64::MAX);
    group.sort_by_key(|i| (height(*i), outputs[*i].global_index));

    let image = group.iter().map(|i| outputs[*i].key_image.as_str()).find(|k| !k.is_empty());
    let spent = group.iter().find_map(|i| outputs[*i].spent.clone());
    // The first height at which an output came too late to be the one spent. A
    // send's `sent_height` is a block count, so the next block's height; 0 is
    // not known.
    let spent_from = match image {
      None => Some(0),
      Some(image) => sent
        .values()
        .filter(|s| !s.failed && s.sent_height > 0 && s.key_images.iter().any(|k| k == image))
        .map(|s| s.sent_height)
        .chain(spent.as_ref().and_then(|s| s.height))
        .min(),
    };

    let mut counted = group[0];
    credits.insert(counted, outputs[counted].amount);
    for &i in &group[1..] {
      let too_late = spent_from.is_some_and(|from| height(i) >= from);
      let more = outputs[i].amount.saturating_sub(outputs[counted].amount);
      let less_use = outputs[counted].kind.is_sendable() && !outputs[i].kind.is_sendable();
      if too_late || less_use || more == 0 {
        credits.insert(i, 0);
      } else {
        credits.insert(i, more);
        counted = i;
      }
    }
    for i in group {
      outputs[i].burnt = i != counted;
      if !outputs[i].kind.is_sendable() {
        credits.insert(i, 0);
      }
    }
    // The key image is spent, whichever of them the spend was found through.
    if outputs[counted].spent.is_none() {
      outputs[counted].spent = spent;
    }
  }
  credits
}

/// What an output that shares its key with no other is worth to its
/// transaction, as the history shows it: its amount, or nothing for one that is
/// kept apart from the balance.
pub fn credit(output: &OwnedOutput) -> u64 {
  if output.kind.is_sendable() {
    output.amount
  } else {
    0
  }
}

/// What the wallet already has for each output key, for payments still in the
/// pool: one to a key it knows adds only what it is worth beyond that, and
/// nothing once the key is spent or where nothing tells ([`count_outputs`]).
pub fn worth_by_key(
  outputs: &[OwnedOutput],
  sent: &BTreeMap<String, SentTx>,
) -> HashMap<[u8; 32], u64> {
  let spent: BTreeSet<&str> = sent
    .values()
    .filter(|s| !s.failed)
    .flat_map(|s| s.key_images.iter().map(String::as_str))
    .collect();
  outputs
    .iter()
    .filter(|o| !o.burnt)
    .filter_map(|o| {
      let mut key = [0u8; 32];
      hex::decode_to_slice(&o.output_key, &mut key).ok()?;
      let closed =
        o.spent.is_some() || o.key_image.is_empty() || spent.contains(o.key_image.as_str());
      Some((key, if closed { u64::MAX } else { o.amount }))
    })
    .collect()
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

#[cfg(test)]
mod tests {
  use super::*;

  const KEY: &str = "aa";

  /// An output with the key and key image of every other made here.
  fn output(tx: &str, amount: u64, height: u64) -> OwnedOutput {
    OwnedOutput {
      tx: tx.to_owned(),
      index_in_tx: 0,
      global_index: height * 10,
      amount,
      height: Some(height),
      unlock_height: height + 10,
      account: 0,
      subaddress: 0,
      output_key: KEY.repeat(32),
      key_offset: Zeroizing::default(),
      mask: Zeroizing::default(),
      key_image: "ee".repeat(32),
      kind: OutputKind::RingCt,
      time_lock: 0,
      spent: None,
      burnt: false,
      spend_candidates: vec![],
    }
  }

  fn send(sent_height: u64, failed: bool) -> BTreeMap<String, SentTx> {
    let sent = SentTx {
      hash: "send".to_owned(),
      tx_key: Zeroizing::default(),
      destinations: vec![],
      amount: 1,
      fee: 1,
      change: 0,
      sent_at: 0,
      key_images: vec!["ee".repeat(32)],
      sent_height,
      failed,
      ..Default::default()
    };
    [(sent.hash.clone(), sent)].into()
  }

  /// The transaction whose output counts, and what each output is credited.
  fn count(
    mut outputs: Vec<OwnedOutput>,
    sent: &BTreeMap<String, SentTx>,
  ) -> (Vec<String>, Vec<u64>) {
    let credits = count_outputs(&mut outputs, sent);
    let counted = outputs.iter().filter(|o| !o.burnt).map(|o| o.tx.clone()).collect();
    let worth = |(i, o): (usize, &OwnedOutput)| credits.get(&i).copied().unwrap_or(credit(o));
    (counted, outputs.iter().enumerate().map(worth).collect())
  }

  #[test]
  fn of_outputs_that_share_a_key_the_largest_counts() {
    let none = BTreeMap::new();
    let (a, b, c) = (output("a", 5, 100), output("b", 9, 101), output("c", 7, 102));
    // Each is credited with what it adds to those before it.
    let all = vec![a.clone(), b.clone(), c.clone()];
    assert_eq!(count(all, &none), (vec!["b".to_owned()], vec![5, 4, 0]));
    // In chain order, whatever order they are listed in.
    let listed = vec![c, b, a.clone()];
    assert_eq!(count(listed, &none), (vec!["b".to_owned()], vec![0, 4, 5]));
    // The earliest of equals.
    let equal = vec![a.clone(), output("d", 5, 103)];
    assert_eq!(count(equal, &none), (vec!["a".to_owned()], vec![5, 0]));
    // One alone counts, also if it was not the one counted before.
    let mut alone = a;
    alone.burnt = true;
    assert_eq!(count(vec![alone], &none), (vec!["a".to_owned()], vec![5]));
  }

  #[test]
  fn an_output_that_comes_after_its_key_was_spent_adds_nothing() {
    let none = BTreeMap::new();
    let by = |height| Some(SpentBy { tx: "spend".to_owned(), height: Some(height) });
    let mut first = output("a", 5, 100);
    first.spent = by(120);
    let after = vec![first.clone(), output("b", 9, 121)];
    assert_eq!(count(after, &none), (vec!["a".to_owned()], vec![5, 0]));
    // One from before the spend counts, and is spent: they share a key image.
    let mut before = vec![first, output("b", 9, 110)];
    count_outputs(&mut before, &none);
    assert_eq!(before.iter().map(|o| o.burnt).collect::<Vec<_>>(), [true, false]);
    assert_eq!(before[1].spent.as_ref().map(|s| s.height), Some(Some(120)));

    // A send of ours that is not mined yet has spent the key as well: block
    // 120 is the first that can come after a send at block count 120.
    let both = || vec![output("a", 5, 100), output("b", 9, 120)];
    assert_eq!(count(both(), &send(120, false)).1, [5, 0]);
    assert_eq!(count(both(), &send(121, false)).1, [5, 4]);
    // Not one that was given up on, or whose height is not known.
    assert_eq!(count(both(), &send(120, true)).1, [5, 4]);
    assert_eq!(count(both(), &send(0, false)).1, [5, 4]);
  }

  #[test]
  fn without_a_key_image_a_repeat_adds_nothing() {
    let mut outputs = vec![output("a", 5, 100), output("b", 9, 101)];
    for output in &mut outputs {
      output.key_image.clear();
    }
    assert_eq!(count(outputs, &BTreeMap::new()), (vec!["a".to_owned()], vec![5, 0]));
  }

  #[test]
  fn giving_up_on_a_send_decides_again_which_output_counts() {
    let spend = Some(Zeroizing::new("01".repeat(32)));
    let view = Zeroizing::new("02".repeat(32));
    let mut data = WalletData::new(1, Mode::Node, spend, view, SeedRecord::None, Some(0));
    data.outputs = vec![output("a", 5, 100), output("b", 9, 125)];
    for (tx, received) in [("a", 5), ("b", 9)] {
      data.txs.insert(tx.to_owned(), ChainTx { received, ..Default::default() });
    }
    data.sent = send(120, false);
    data.settle_burnt();
    // Spent by the send, and the later output can never be.
    assert_eq!((data.balance(), data.txs["a"].received, data.txs["b"].received), (0, 5, 0));

    let pool = BTreeSet::new();
    data.synced_height = 120 + FAILED_AFTER_BLOCKS;
    data.settle_sent(FAILED_AFTER_SECS, 120 + FAILED_AFTER_BLOCKS, Some(&pool));
    assert!(data.sent["send"].failed);
    assert_eq!((data.balance(), data.txs["a"].received, data.txs["b"].received), (9, 5, 4));
  }

  /// A scan that starts again does not list a payment until it gets there, and
  /// meanwhile the payment is no less sent.
  #[test]
  fn a_send_seen_mined_stays_so_until_the_scan_has_been_there() {
    let spend = Some(Zeroizing::new("01".repeat(32)));
    let view = Zeroizing::new("02".repeat(32));
    let mut data = WalletData::new(1, Mode::Node, spend, view, SeedRecord::None, Some(100));
    data.sent = send(120, false);
    data.sent.get_mut("send").unwrap().change = 7;
    let listed = ChainTx { hash: "send".into(), height: Some(121), ..Default::default() };
    data.txs.insert("send".to_owned(), listed);
    let pool = BTreeSet::new();
    let much_later = |data: &mut WalletData| {
      data.settle_sent(FAILED_AFTER_SECS * 10, 5_000, Some(&pool));
      (data.sent["send"].failed, data.sent["send"].mined_at, data.balance())
    };
    data.synced_height = 5_000;
    assert_eq!(much_later(&mut data), (false, Some(121), 0));

    // Starting again: neither failed nor waiting, so its change, which the scan
    // will find, is not counted on top.
    data.reset_scan();
    for synced in [100, 121] {
      data.synced_height = synced;
      assert_eq!(much_later(&mut data), (false, Some(121), 0), "synced to {synced}");
      assert!(!data.has_unmined_sends() && !data.sends_due_to_settle(u64::MAX, 5_000));
    }
    // One from before the scan's start is not looked for.
    data.restore_height = Some(200);
    data.synced_height = 5_000;
    assert_eq!(much_later(&mut data), (false, Some(121), 0));
    // The scan has been over its block, and it is not there. That says nothing
    // while the scan does not have what it spends either.
    data.restore_height = Some(100);
    assert_eq!(much_later(&mut data), (false, Some(121), 0));
    data.outputs = vec![output("a", 5, 100)];
    assert_eq!(much_later(&mut data), (true, None, 5));
  }

  /// A scan that starts again finds the output before it gets to the payment
  /// that spent it.
  #[test]
  fn what_a_mined_send_spent_is_not_offered_again_while_a_scan_repeats() {
    let (spend, view) = (Zeroizing::new("01".repeat(32)), Zeroizing::new("02".repeat(32)));
    let mut data = WalletData::new(1, Mode::Node, Some(spend), view, SeedRecord::None, Some(100));
    data.outputs = vec![output("a", 5, 100)];
    data.sent = send(120, false);
    data.sent.get_mut("send").unwrap().mined_at = Some(121);
    data.synced_height = 111;
    data.settle_sent(FAILED_AFTER_SECS * 10, 5_000, Some(&BTreeSet::new()));
    assert_eq!((data.balance(), data.unlocked(5_000).len()), (0, 0));
    assert!(!data.sent["send"].failed);
    // A height that is not known (0) is never one the scan has been over.
    data.sent.get_mut("send").unwrap().mined_at = Some(0);
    (data.restore_height, data.synced_height) = (Some(0), 5_000);
    data.settle_sent(FAILED_AFTER_SECS * 10, 5_000, Some(&BTreeSet::new()));
    assert_eq!((data.sent["send"].mined_at, data.balance()), (Some(0), 0));
  }

  #[test]
  fn a_pool_payment_to_a_known_key_adds_only_what_is_more() {
    let key = [0xaa; 32];
    let none = BTreeMap::new();
    let mut outputs = vec![output("a", 5, 100)];
    assert_eq!(worth_by_key(&outputs, &none)[&key], 5);
    // Nothing once the key is spent, on the chain or by a send of ours.
    assert_eq!(worth_by_key(&outputs, &send(120, false))[&key], u64::MAX);
    assert_eq!(worth_by_key(&outputs, &send(120, true))[&key], 5);
    outputs[0].spent = Some(SpentBy { tx: "spend".to_owned(), height: None });
    assert_eq!(worth_by_key(&outputs, &none)[&key], u64::MAX);
  }
}
