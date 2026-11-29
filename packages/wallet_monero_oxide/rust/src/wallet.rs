//! One open wallet: keys, persisted state, the connection, and the refresh
//! loop.
//!
//! Locking: the wallet's state sits behind a plain mutex that is only ever
//! held for local work (never across a network round trip). A sync fetches
//! and scans outside it and applies the result under it, so balance and
//! history reads never wait on the network. A second, async mutex makes sure
//! only one sync runs at a time.

use std::{
  hash::{Hash as _, Hasher},
  path::PathBuf,
  sync::{
    atomic::{AtomicU64, Ordering},
    Arc, Mutex, Weak,
  },
  time::Duration,
};

use serde_json::{json, Value};
use zeroize::Zeroizing;

use monero_patina::Submitted;
use monero_wallet::{address::MoneroAddress, interface::prelude::*};

use crate::{
  background,
  error::{Error, ErrorKind, Result},
  file::{self, FileKey},
  http::Http,
  keys::{network_from, network_to, AccountKeys},
  lws_sync::{self, LwsClient},
  seed,
  node::{self, Daemon},
  send::{self, BuildInput, BuiltTx, Source},
  state::{Mode, SeedRecord, SentTx, WalletData, MAX_SUBADDRESS},
};

#[derive(Clone)]
pub enum Connection {
  Node(Daemon),
  Lws(LwsClient),
}

pub struct Wallet {
  pub path: PathBuf,
  pub keys: AccountKeys,
  pub data: WalletData,
  /// The key this wallet's own file is sealed with. `None` while the main
  /// wallet is in background mode: the cache key leaves memory with the
  /// spend key, as in wallet2.
  pub file_key: Option<FileKey>,
  /// The main wallet's key for its background copy, when set up.
  pub background_key: Option<FileKey>,
  /// The main wallet, in background mode: `data` and `keys` are the view-only
  /// copy, and saves go to the copy's file.
  pub background_mode: bool,
  /// The daemon's height (block count), or the light-wallet server's.
  pub daemon_height: u64,
  pub lws_logged_in: bool,
  /// The light-wallet server's fees, from `get_unspent_outs`: cached until
  /// the next block (or poll).
  pub lws_fees: Option<(u64, u64, Vec<u64>)>,
  /// The light-wallet server's `/feed`, while open.
  pub lws_feed: Option<crate::feed::Feed>,
  pub ca_pem: Option<Vec<u8>>,
  pub endpoint: Option<(String, String, bool)>,
  pub conn: Option<Connection>,
  pub connected: bool,
  /// Node mode: what the pool holds for this wallet, kept in memory only.
  pub pool: node::PoolView,
}

impl Wallet {
  pub fn mode(&self) -> Mode {
    self.data.mode
  }

  /// Restore from a 25-word seed, keeping its language for [`Self::legacy_seed`].
  pub fn restore_legacy(
    path: PathBuf,
    password: &str,
    mnemonic: &str,
    offset: &str,
    network: i64,
    mode: Mode,
    restore_height: u64,
  ) -> Result<Self> {
    let (spend, language) = seed::decode_legacy(mnemonic, offset)?;
    let keys = AccountKeys::from_spend_bytes(spend, network_from(network)?)?;
    let seed = SeedRecord::Legacy { language: seed::legacy_language_name(language).to_owned() };
    Self::create(path, password, keys, mode, seed, Some(restore_height))
  }

  /// Restore from (or, with `restore_height` `None`, create from) a Polyseed.
  /// A new wallet has no history: its start is the chain tip at the first
  /// sync.
  pub fn restore_polyseed(
    path: PathBuf,
    password: &str,
    mnemonic: &str,
    offset: &str,
    network: i64,
    mode: Mode,
    restore_height: Option<u64>,
  ) -> Result<Self> {
    let decoded = seed::decode_polyseed(mnemonic, offset)?;
    let keys = AccountKeys::from_spend_bytes(decoded.seed.key(), network_from(network)?)?;
    let seed = SeedRecord::Polyseed { phrase: decoded.seed.to_string() };
    Self::create(path, password, keys, mode, seed, restore_height)
  }

  /// wallet2's `get_seed`: the 25-word phrase, in the language the wallet was
  /// restored from (English when it has none).
  pub fn legacy_seed(&self, offset: &str) -> Result<Zeroizing<String>> {
    let spend =
      self.keys.secret_spend_bytes().ok_or_else(|| Error::msg("wallet has no spend key"))?;
    let language = match &self.data.seed {
      SeedRecord::Legacy { language } => language.as_str(),
      _ => "",
    };
    seed::legacy_phrase(spend, language, offset)
  }

  /// The Polyseed the wallet was created or restored from; empty when it has
  /// none.
  pub fn polyseed(&self, passphrase: &str) -> Result<Zeroizing<String>> {
    match &self.data.seed {
      SeedRecord::Polyseed { .. } if !passphrase.is_empty() => {
        Err(Error::msg("seed passphrases are not supported yet"))
      }
      SeedRecord::Polyseed { phrase } => Ok(phrase.clone()),
      _ => Ok(Zeroizing::new(String::new())),
    }
  }

  /// The address at `(account, index)`. Handing out an account-0 subaddress
  /// widens the scan to cover it, up to [`MAX_SUBADDRESS`].
  pub fn address(&mut self, account: u32, index: u32) -> Result<String> {
    if account == 0 && index > MAX_SUBADDRESS {
      return Err(Error::msg(format!("subaddress index above {MAX_SUBADDRESS}")));
    }
    let address = self.keys.address(account, index)?.to_string();
    if account == 0 && index > self.data.max_subaddress {
      self.data.max_subaddress = index;
    }
    Ok(address)
  }

  /// Seal the wallet file under a new password, and save.
  pub fn set_password(&mut self, password: &str) -> Result<()> {
    if self.background_mode {
      return Err(Error::msg("the wallet is in background mode"));
    }
    self.file_key = Some(FileKey::new(password)?);
    self.store()
  }

  /// Trust only `pem`'s certificates from the next connection on.
  pub fn set_ca_bundle(&mut self, pem: Vec<u8>) {
    self.ca_pem = Some(pem);
    self.drop_connection();
  }

  /// Forget the connection: the next sync makes a new one (and logs in to a
  /// light-wallet server again). Closes the light-wallet feed.
  pub fn drop_connection(&mut self) {
    self.conn = None;
    self.lws_logged_in = false;
    self.lws_feed = None;
  }

  /// Save. The main wallet also refreshes its background copy, as every
  /// wallet2 store does with background sync set up; in background mode only
  /// the copy is written.
  pub fn store(&self) -> Result<()> {
    // A memory-only view-only session ([`Self::lws_view_only`]) has no file.
    if self.is_memory_only() {
      return Ok(());
    }
    if self.background_mode {
      let key = self.background_key.as_ref().ok_or_else(|| Error::msg("no background copy"))?;
      let plaintext = Zeroizing::new(serde_json::to_vec(&self.data)?);
      return file::write(&background::copy_path(&self.path), key, &plaintext);
    }
    let key = self.file_key.as_ref().ok_or_else(|| Error::msg("wallet key is not in memory"))?;
    let plaintext = Zeroizing::new(serde_json::to_vec(&self.data)?);
    file::write(&self.path, key, &plaintext)?;
    if let Some(background_key) = &self.background_key {
      let copy = self.data.background_projection(&self.keys.public_spend_hex());
      let plaintext = Zeroizing::new(serde_json::to_vec(&copy)?);
      file::write(&background::copy_path(&self.path), background_key, &plaintext)?;
    }
    Ok(())
  }

  /// wallet2's `BackgroundSyncType`: 2 (custom password) when this main
  /// wallet has a background copy, 0 otherwise.
  pub fn background_sync_type(&self) -> u8 {
    if self.data.background.is_some() || self.background_mode {
      2
    } else {
      0
    }
  }

  /// `setupBackgroundSync`. `kind` 0 removes the copy; 2 writes a fresh one
  /// under `cache_password` (never the wallet password). Like wallet2's, it is
  /// not idempotent: setting up again replaces the copy. The wallet password
  /// is checked first.
  pub fn setup_background_sync(
    &mut self,
    kind: u8,
    wallet_password: &str,
    cache_password: &str,
  ) -> Result<()> {
    if self.data.is_background || self.background_mode {
      return Err(Error::msg("background sync cannot be configured from a background wallet"));
    }
    let key = self.file_key.as_ref().ok_or_else(|| Error::msg("wallet key is not in memory"))?;
    if !key.verify(wallet_password)? {
      return Err(Error::msg("invalid password"));
    }
    match kind {
      0 => {
        // The copy goes first, as in wallet2: a crash in between then leaves
        // a main file naming a copy that is gone (ignored on open, and gone
        // at the next save), never a copy that nothing will remove.
        file::remove(&background::copy_path(&self.path))?;
        self.background_key = None;
        self.data.background = None;
        self.store()
      }
      2 => {
        if wallet_password == cache_password {
          return Err(Error::msg("background sync password is the wallet password"));
        }
        let background_key = FileKey::new(cache_password)?;
        self.data.background = Some(background_key.to_record());
        self.background_key = Some(background_key);
        // Writes the main file with the new key and the copy beside it.
        self.store()
      }
      _ => Err(Error::msg("only custom-password background sync is supported")),
    }
  }

  /// `startBackgroundSync`: save, then keep only the background copy in
  /// memory (no spend key, seed, transaction keys or main-file key) and carry
  /// on scanning into it.
  pub fn start_background_mode(&mut self) -> Result<()> {
    if self.data.is_background {
      return Err(Error::msg("already a background wallet"));
    }
    if self.background_mode {
      return Ok(());
    }
    if self.background_key.is_none() || self.mode() != Mode::Node {
      return Err(Error::msg("background sync is not set up"));
    }
    self.store()?;
    self.data = self.data.background_projection(&self.keys.public_spend_hex());
    self.keys.forget_spend();
    self.file_key = None;
    self.pool = node::PoolView::default();
    self.background_mode = true;
    Ok(())
  }

  /// `stopBackgroundSync`: check `password` against the main file, reload it,
  /// and merge what was scanned meanwhile. A copy that cannot be merged is
  /// left out, as on open: the main wallet scans those blocks itself. A wrong
  /// password or an unreadable main file keeps the wallet in background mode.
  pub fn stop_background_mode(&mut self, password: &str) -> Result<()> {
    if !self.background_mode {
      return Ok(());
    }
    let (plaintext, file_key) =
      file::read(&self.path, password).map_err(|_| Error::msg("invalid password"))?;
    let mut main: WalletData = serde_json::from_slice(&plaintext)?;
    let keys = Self::keys_of(&main)?;
    let _ = background::merge(&mut main, &self.data, &keys);
    let background_key = main.background.as_ref().map(FileKey::from_record).transpose()?;
    self.data = main;
    self.keys = keys;
    self.file_key = Some(file_key);
    self.background_key = background_key;
    self.background_mode = false;
    self.store()
  }

  pub fn synchronized(&self) -> bool {
    self.connected && self.daemon_height > 0 && self.data.synced_height >= self.daemon_height
  }

  /// The chain height the wallet's figures are counted against: the node's,
  /// or the wallet's own scan when that is further. Otherwise, with no node
  /// yet, every output would show as locked, and with a node behind the
  /// wallet (one still syncing, say) every output above the node's tip would.
  /// wallet2 counts unlocking against its own scanned height in the same way.
  pub fn chain_height(&self) -> u64 {
    self.daemon_height.max(self.data.synced_height)
  }

  /// The unlocked balance as shown, counted against [`Self::chain_height`].
  /// A send can use only the outputs the node's own height unlocks
  /// ([`Self::build_input`]).
  pub fn unlocked_balance(&self) -> u64 {
    self.data.unlocked_balance(self.chain_height())
  }

  /// The keys a stored wallet holds: both secrets, or for the background
  /// copy the view key and the public spend key.
  fn keys_of(data: &WalletData) -> Result<AccountKeys> {
    let network = network_from(i64::from(data.network))?;
    let hex32 = |value: &str, what: &str| -> Result<Zeroizing<[u8; 32]>> {
      Ok(Zeroizing::new(
        hex::decode(value)
          .ok()
          .and_then(|v| v.try_into().ok())
          .ok_or_else(|| Error::msg(format!("schema: corrupt {what}")))?,
      ))
    };
    let view = hex32(data.view.as_str(), "view key")?;
    match (&data.spend, &data.spend_public) {
      (Some(spend), _) => {
        AccountKeys::from_secrets(hex32(spend.as_str(), "spend key")?, view, network)
      }
      (None, Some(public)) => {
        AccountKeys::view_only(*hex32(public, "public spend key")?, view, network)
      }
      (None, None) => Err(Error::msg("schema: no spend key")),
    }
  }

  fn from_data(path: PathBuf, data: WalletData, file_key: FileKey) -> Result<Self> {
    let keys = Self::keys_of(&data)?;
    let background_key = data.background.as_ref().map(FileKey::from_record).transpose()?;
    Ok(Self {
      path,
      keys,
      data,
      file_key: Some(file_key),
      background_key,
      background_mode: false,
      daemon_height: 0,
      lws_logged_in: false,
      lws_fees: None,
      lws_feed: None,
      ca_pem: None,
      endpoint: None,
      conn: None,
      connected: false,
      pool: node::PoolView::default(),
    })
  }

  /// A light-wallet wallet held only in memory, from the primary address and
  /// the private view key: how an unattended run (Continuous Sync) follows the
  /// server's `/feed` without the wallet file, its password or the spend key.
  /// It sees what the wallet receives as the server pushes it, and holds
  /// nothing it could sign with.
  ///
  /// Without the spend key it computes no key images, so it cannot tell the
  /// wallet's own sends from other people's rings: a transaction the server
  /// lists with possible spends of ours is shown as outgoing
  /// (`lws_sync::apply`, `feed::derive`), never as a payment. It has no path
  /// and no file key, and [`Self::store`] writes nothing for it.
  pub fn lws_view_only(address: &str, view_key: &str, network: i64) -> Result<Self> {
    let net = network_from(network)?;
    let parsed = MoneroAddress::from_str(net, address)
      .map_err(|e| Error::msg(format!("invalid address: {e}")))?;
    let view = Zeroizing::new(
      hex::decode(view_key)
        .ok()
        .and_then(|v| <[u8; 32]>::try_from(v).ok())
        .ok_or_else(|| Error::msg("invalid view key"))?,
    );
    let spend_public = crate::keys::dpoint(&parsed.spend()).compress().to_bytes();
    let keys = AccountKeys::view_only(spend_public, view, net)?;
    // Also refuses a subaddress or an integrated address: only the primary
    // address re-derives from its own keys.
    if keys.address(0, 0)?.to_string() != address {
      return Err(Error::msg("the view key does not belong to this primary address"));
    }
    let mut data = WalletData::new(
      network_to(net),
      Mode::Lws,
      None,
      Zeroizing::new(keys.secret_view_hex()),
      SeedRecord::None,
      None,
    );
    data.spend_public = Some(keys.public_spend_hex());
    Ok(Self {
      path: PathBuf::new(),
      keys,
      data,
      file_key: None,
      background_key: None,
      background_mode: false,
      daemon_height: 0,
      lws_logged_in: false,
      lws_fees: None,
      lws_feed: None,
      ca_pem: None,
      endpoint: None,
      conn: None,
      connected: false,
      pool: node::PoolView::default(),
    })
  }

  /// Held only in memory: no path and no file key ([`Self::lws_view_only`]).
  pub fn is_memory_only(&self) -> bool {
    self.path.as_os_str().is_empty() && self.file_key.is_none() && !self.keys.has_spend()
  }

  /// Create a wallet file from keys. Refuses to overwrite: wallet2's
  /// "file already exists", which MoneroWallet matches on.
  pub fn create(
    path: PathBuf,
    password: &str,
    keys: AccountKeys,
    mode: Mode,
    seed: SeedRecord,
    restore_height: Option<u64>,
  ) -> Result<Self> {
    if path.exists() {
      return Err(Error::msg(format!("file already exists: {}", path.display())));
    }
    let spend = keys.secret_spend_bytes().map(|s| Zeroizing::new(hex::encode(*s)));
    let view = Zeroizing::new(hex::encode(*keys.secret_view_bytes()));
    let data = WalletData::new(network_to(keys.network()), mode, spend, view, seed, restore_height);
    let wallet = Self::from_data(path, data, FileKey::new(password)?)?;
    wallet.store()?;
    Ok(wallet)
  }

  pub fn open(path: PathBuf, password: &str, network: i64, mode: Mode) -> Result<Self> {
    let (plaintext, file_key) = file::read(&path, password)?;
    let mut data: WalletData = serde_json::from_slice(&plaintext)?;
    if i64::from(data.network) != network {
      return Err(Error::msg("wallet file is for a different network"));
    }
    if data.mode != mode {
      // The same keys under the other mode: the cache is mode-specific.
      data.mode = mode;
      data.reset_scan();
    }
    let mut wallet = Self::from_data(path, data, file_key)?;
    wallet.merge_background_copy();
    Ok(wallet)
  }

  /// On opening the main wallet with its password: take what an unattended
  /// run scanned into the background copy (wallet2 replays its background
  /// cache in `load`). Best effort: an unreadable or stale copy is ignored
  /// and the wallet scans for itself.
  fn merge_background_copy(&mut self) {
    let Some(key) = &self.background_key else { return };
    let Ok(plaintext) = file::read_with_key(&background::copy_path(&self.path), key) else {
      return;
    };
    let Ok(copy) = serde_json::from_slice::<WalletData>(&plaintext) else { return };
    let _ = background::merge(&mut self.data, &copy, &self.keys);
  }

  /// The inputs to a transaction build, copied out of the lock.
  pub(crate) fn build_input(
    &self,
    destinations: &[(String, u64)],
    sweep: bool,
    fee_rate: FeeRate,
  ) -> Result<BuildInput> {
    let network = self.keys.network();
    let destinations = destinations
      .iter()
      .map(|(address, amount)| {
        MoneroAddress::from_str(network, address)
          .map(|a| (a, *amount))
          .map_err(|e| Error::msg(format!("invalid destination address: {e}")))
      })
      .collect::<Result<Vec<_>>>()?;
    // Against the node's height, not [`Self::chain_height`]: a node behind
    // the wallet knows nothing of the outputs above its tip, and could neither
    // pick their decoys nor accept their spend.
    let candidates: Vec<_> = self.data.unlocked(self.daemon_height).into_iter().cloned().collect();
    let rings = candidates
      .iter()
      .filter_map(|o| self.data.rings.get(&o.key_image).map(|r| (o.key_image.clone(), r.clone())))
      .collect();
    Ok(BuildInput {
      view_pair: self.keys.view_pair()?,
      spend: self.keys.spend_scalar()?,
      candidates,
      destinations,
      sweep,
      fee_rate,
      rings,
    })
  }

  /// wallet2-shaped transaction history. Node mode adds what the pool holds
  /// for the wallet, as pending, unless the wallet lists it already.
  pub fn history(&self, with_tx_keys: bool) -> Value {
    let chain_height = self.chain_height();
    let mut out = vec![];
    let pool = self
      .pool
      .txs()
      .filter(|tx| !self.data.txs.contains_key(&tx.hash) && !self.data.sent.contains_key(&tx.hash));
    for tx in self.data.txs.values().chain(pool) {
      let sent = self.data.sent.get(&tx.hash);
      let outgoing = tx.spent > 0;
      let (amount, destinations) = if outgoing {
        match sent {
          Some(s) => (s.amount, s.destinations.clone()),
          None => (tx.spent.saturating_sub(tx.received).saturating_sub(tx.fee), vec![]),
        }
      } else {
        (tx.received, vec![])
      };
      let height = tx.height.unwrap_or(0);
      out.push(json!({
        "direction": if outgoing { 1 } else { 0 },
        "hash": tx.hash,
        "amount": amount.to_string(),
        "fee": tx.fee.to_string(),
        // A light-wallet server gives a transaction in the pool no time; ours
        // keep the time they were sent.
        "timestamp": if tx.timestamp == 0 { sent.map_or(0, |s| s.sent_at) } else { tx.timestamp },
        "blockHeight": height,
        "confirmations": if tx.height.is_some() { chain_height.saturating_sub(height) } else { 0 },
        "subaddrAccount": tx.account,
        "subaddrIndex": if outgoing { "0".to_owned() } else {
          tx.subaddresses.iter().map(|i| i.to_string()).collect::<Vec<_>>().join(",")
        },
        "isPending": tx.height.is_none(),
        "isFailed": false,
        // Our own change output decrypts the dummy payment ID wallet2 adds to
        // two-output transactions; wallet2 shows none for a send.
        "paymentId": if outgoing { "" } else { tx.payment_id.as_str() },
        "txKey": if with_tx_keys { sent.map(|s| s.tx_key.to_string()).unwrap_or_default() } else { String::new() },
        "destinations": destinations.iter().map(|(a, v)| json!({"address": a, "amount": v.to_string()})).collect::<Vec<_>>(),
      }));
    }
    // Sent, not yet seen by the chain (or the server). A failed one paid no
    // fee.
    for sent in self.data.sent.values().filter(|s| !self.data.txs.contains_key(&s.hash)) {
      out.push(json!({
        "direction": 1,
        "hash": sent.hash,
        "amount": sent.amount.to_string(),
        "fee": if sent.failed { "0".to_owned() } else { sent.fee.to_string() },
        "timestamp": sent.sent_at,
        "blockHeight": 0,
        "confirmations": 0,
        "subaddrAccount": 0,
        "subaddrIndex": "0",
        "isPending": !sent.failed,
        "isFailed": sent.failed,
        "paymentId": "",
        "txKey": if with_tx_keys { sent.tx_key.to_string() } else { String::new() },
        "destinations": sent.destinations.iter().map(|(a, v)| json!({"address": a, "amount": v.to_string()})).collect::<Vec<_>>(),
      }));
    }
    Value::Array(out)
  }

  /// What [`Self::history`] shows, hashed from its inputs rather than built:
  /// the change check ([`WalletCell::notify_if_changed`]) runs after every feed
  /// message and sync, under the wallet's lock, and building the whole history
  /// as JSON each time costs in proportion to it. Covers every field that
  /// changes an entry: confirmations through the chain height, the pool
  /// entries, and sends the chain has not shown yet.
  pub fn history_fingerprint(&self, hasher: &mut impl Hasher) {
    self.chain_height().hash(hasher);
    for tx in self.data.txs.values().chain(self.pool.txs()) {
      (&tx.hash, tx.height, tx.timestamp, tx.received, tx.spent, tx.fee, tx.account).hash(hasher);
      tx.subaddresses.hash(hasher);
      tx.payment_id.hash(hasher);
    }
    for sent in self.data.sent.values() {
      (&sent.hash, sent.amount, sent.fee, sent.sent_at, sent.failed).hash(hasher);
    }
  }

  fn record_sent(&mut self, built: &BuiltTx) {
    let hash = hex::encode(built.hash);
    self.data.sent.insert(
      hash.clone(),
      SentTx {
        hash,
        tx_key: built.tx_key.clone(),
        destinations: built.destinations.clone(),
        amount: built.amount,
        fee: built.fee,
        change: built.change,
        sent_at: crate::state::now(),
        key_images: built.key_images.clone(),
        sent_height: self.daemon_height,
        failed: false,
      },
    );
  }
}

#[derive(Default)]
struct RefreshCtl {
  running: bool,
  interval_ms: u64,
  task: Option<tokio::task::JoinHandle<()>>,
}

/// An open wallet as the FFI layer holds it.
pub struct WalletCell {
  /// Itself, for the tasks it starts (the light-wallet feed), which must not
  /// keep it alive.
  me: Weak<WalletCell>,
  /// Its handle in the API's registry, for change messages; 0 until set.
  id: AtomicU64,
  /// A fingerprint of what the app shows from this wallet, as last told.
  shown: Mutex<Option<u64>>,
  state: Mutex<Option<Wallet>>,
  error: Mutex<String>,
  sync_lock: tokio::sync::Mutex<()>,
  refresh: Mutex<RefreshCtl>,
}

impl WalletCell {
  pub fn new(wallet: Result<Wallet>) -> Arc<Self> {
    let (state, error) = match wallet {
      Ok(w) => (Some(w), String::new()),
      Err(e) => (None, e.message),
    };
    Arc::new_cyclic(|me| Self {
      me: me.clone(),
      id: AtomicU64::new(0),
      shown: Mutex::new(None),
      state: Mutex::new(state),
      error: Mutex::new(error),
      sync_lock: tokio::sync::Mutex::new(()),
      refresh: Mutex::new(RefreshCtl { interval_ms: 10_000, ..Default::default() }),
    })
  }

  pub fn weak(&self) -> Weak<Self> {
    self.me.clone()
  }

  pub fn set_id(&self, id: u64) {
    self.id.store(id, Ordering::Relaxed);
  }

  /// Tell the app this wallet changed, if what it shows did: balances,
  /// heights, history (with confirmations), connection state and the error.
  /// Called at the end of every sync and after every push from the
  /// light-wallet feed, so the app reads the wallet when there is something
  /// new instead of on its next timer.
  pub fn notify_if_changed(&self) {
    let id = self.id.load(Ordering::Relaxed);
    if id == 0 {
      return;
    }
    let error = self.error();
    let Ok(fingerprint) = self.with(|w| {
      let mut hasher = std::collections::hash_map::DefaultHasher::new();
      (
        w.data.balance(),
        w.unlocked_balance(),
        w.data.synced_height,
        w.daemon_height,
        w.connected,
        w.synchronized(),
        &error,
      )
        .hash(&mut hasher);
      w.history_fingerprint(&mut hasher);
      Ok(hasher.finish())
    }) else {
      return;
    };
    let mut shown = self.shown.lock().unwrap_or_else(|p| p.into_inner());
    if *shown != Some(fingerprint) {
      *shown = Some(fingerprint);
      drop(shown);
      crate::notify::wallet_changed(id);
    }
  }

  /// Close: stop refreshing and drop the wallet itself, so its keys, seed and
  /// file keys are wiped now, whatever else still holds this cell (a built
  /// transaction does). Later calls answer "wallet is not open".
  pub fn close(&self) {
    self.pause_refresh();
    let wallet = self.state.lock().unwrap_or_else(|p| p.into_inner()).take();
    drop(wallet);
  }

  /// Run `f` on the wallet under its lock.
  pub fn with<R>(&self, f: impl FnOnce(&mut Wallet) -> Result<R>) -> Result<R> {
    let mut guard = self.state.lock().unwrap_or_else(|p| p.into_inner());
    let wallet = guard.as_mut().ok_or_else(|| Error::msg("wallet is not open"))?;
    f(wallet)
  }

  pub fn error(&self) -> String {
    self.error.lock().unwrap_or_else(|p| p.into_inner()).clone()
  }

  pub fn set_error(&self, message: impl Into<String>) {
    *self.error.lock().unwrap_or_else(|p| p.into_inner()) = message.into();
  }

  pub fn clear_error(&self) {
    self.set_error(String::new());
  }

  /// Record the outcome of an operation in the wallet's error string, as
  /// wallet2's status does, and pass it on.
  pub fn track<T>(&self, result: Result<T>) -> Result<T> {
    match &result {
      Ok(_) => self.clear_error(),
      Err(e) => self.set_error(e.message.clone()),
    }
    result
  }

  pub fn init(&self, address: &str, proxy: &str, light: bool) -> Result<()> {
    self.with(|w| {
      let expected = if light { Mode::Lws } else { Mode::Node };
      if w.mode() != expected {
        return Err(Error::msg("wallet was opened for the other connection mode"));
      }
      w.endpoint = Some((address.to_owned(), proxy.to_owned(), light));
      w.drop_connection();
      w.connected = false;
      Ok(())
    })
  }

  /// Build the client for the endpoint `init` set; for node mode this is
  /// monero-daemon-rpc's handshake.
  async fn connection(&self) -> Result<Connection> {
    let (existing, endpoint, ca) =
      self.with(|w| Ok((w.conn.clone(), w.endpoint.clone(), w.ca_pem.clone())))?;
    if let Some(conn) = existing {
      return Ok(conn);
    }
    let (address, proxy, light) = endpoint.ok_or_else(|| Error::msg("wallet has no server set"))?;
    let http = Http::new(&address, &proxy, ca.as_deref())?;
    let conn = if light {
      Connection::Lws(LwsClient::new(http))
    } else {
      let daemon = Daemon::new(http).await?;
      // A node on another network would look like a deep reorganization.
      let network = self.with(|w| Ok(w.keys.network()))?;
      node::check_network(&daemon, network).await?;
      Connection::Node(daemon)
    };
    self.with(|w| {
      w.conn = Some(conn.clone());
      Ok(())
    })?;
    Ok(conn)
  }

  pub async fn connect(&self) -> Result<()> {
    let conn = self.connection().await?;
    match &conn {
      Connection::Node(daemon) => {
        let tip = daemon.latest_block_number().await?;
        self.with(|w| {
          w.daemon_height = (tip as u64).saturating_add(1);
          w.connected = true;
          Ok(())
        })
      }
      Connection::Lws(_) => self.sync_once().await,
    }
  }

  pub async fn sync_once(&self) -> Result<()> {
    let _one = self.sync_lock.lock().await;
    let result = async {
      let conn = self.connection().await?;
      match &conn {
        Connection::Node(daemon) => node::sync(self, daemon).await,
        Connection::Lws(client) => lws_sync::sync(self, client).await,
      }
    }
    .await;
    let ok = result.is_ok();
    let _ = self.with(|w| {
      w.connected = ok;
      if !ok {
        // A dropped connection is rebuilt (and re-logged-in) next time.
        w.drop_connection();
      }
      Ok(())
    });
    let result = self.track(result);
    self.notify_if_changed();
    result
  }

  pub fn start_refresh(self: &Arc<Self>, runtime: &tokio::runtime::Runtime) {
    let mut ctl = self.refresh.lock().unwrap_or_else(|p| p.into_inner());
    ctl.running = true;
    if ctl.task.as_ref().is_some_and(|t| !t.is_finished()) {
      return;
    }
    let cell = Arc::downgrade(self);
    ctl.task = Some(runtime.spawn(async move {
      loop {
        let Some(this) = cell.upgrade() else { break };
        let (running, interval) = {
          let ctl = this.refresh.lock().unwrap_or_else(|p| p.into_inner());
          (ctl.running, ctl.interval_ms)
        };
        if !running {
          break;
        }
        let _ = this.sync_once().await;
        drop(this);
        tokio::time::sleep(Duration::from_millis(interval.max(1000))).await;
      }
    }));
  }

  /// Stop refreshing: the refresh loop, and the light-wallet feed (which the
  /// next sync opens again). MoneroWallet pauses before it checkpoints, and
  /// light-wallet mode refreshes with one-shot syncs, not the loop.
  pub fn pause_refresh(&self) {
    let mut ctl = self.refresh.lock().unwrap_or_else(|p| p.into_inner());
    ctl.running = false;
    if let Some(task) = ctl.task.take() {
      task.abort();
    }
    drop(ctl);
    let _ = self.with(|w| {
      w.lws_feed = None;
      Ok(())
    });
  }

  pub fn set_refresh_interval(&self, millis: u64) {
    self.refresh.lock().unwrap_or_else(|p| p.into_inner()).interval_ms = millis;
  }

  pub async fn fee_rate(&self, priority: u32) -> Result<FeeRate> {
    match self.connection().await? {
      Connection::Node(daemon) => send::node_fee_rate(&daemon, priority).await,
      Connection::Lws(client) => {
        let cached = self.with(|w| Ok(w.lws_fees.clone()))?;
        let (per_byte, mask, fees) = match cached {
          Some(f) => f,
          None => {
            let (address, view) = self.with(|w| {
              Ok((w.keys.address(0, 0)?.to_string(), Zeroizing::new(w.keys.secret_view_hex())))
            })?;
            let outs = client.api.unspent_outs(&address, &view).await?;
            let fees = (outs.per_byte_fee, outs.fee_mask, outs.fees);
            // Kept until the next block, which clears it.
            self.with(|w| {
              w.lws_fees = Some(fees.clone());
              Ok(())
            })?;
            fees
          }
        };
        send::lws_fee_rate(per_byte, mask, &fees, priority)
      }
    }
  }

  pub async fn estimate_fee(&self, destinations: Vec<(String, u64)>, priority: u32) -> Result<u64> {
    let rate = self.fee_rate(priority).await?;
    let input = self.with(|w| w.build_input(&destinations, false, rate))?;
    send::estimate(&input)
  }

  pub async fn build(
    &self,
    destinations: Vec<(String, u64)>,
    sweep: bool,
    priority: u32,
  ) -> Result<BuiltTx> {
    let rate = self.fee_rate(priority).await?;
    let input = self.with(|w| w.build_input(&destinations, sweep, rate))?;
    let mut new_rings = Vec::new();
    let built = match self.connection().await? {
      Connection::Node(daemon) => {
        let tip = daemon.latest_block_number().await?;
        send::build(input, Source::Node(&daemon), tip, &mut new_rings).await
      }
      Connection::Lws(client) => send::build(input, Source::Lws(&client), 0, &mut new_rings).await,
    };
    // Rings the node has seen are kept at once, whether or not the build
    // succeeded, so the next build of the same outputs asks for them again
    // rather than for new ones.
    if !new_rings.is_empty() {
      self.with(|w| {
        w.data.rings.extend(new_rings);
        // The rings are kept in memory either way; the next save writes them.
        let _ = w.store();
        Ok(())
      })?;
    }
    built
  }

  /// Publish, then remember it: its key, its destinations, and the outputs it
  /// spends (not spendable or counted again while it is pending). Saved at
  /// once, so a crash cannot lose the transaction key.
  ///
  /// Three outcomes, which `MoneroWallet` tells apart by their words: refused
  /// ("transaction rejected: …"; nothing recorded, nothing sent), never sent
  /// (the connection could not be made, [`ErrorKind::NotConnected`]: "could
  /// not connect …"; nothing recorded), and unknown (the request went out but
  /// no answer came back).
  /// An unknown one is recorded like a sent one, so its key survives and its
  /// inputs are not spent twice; if it never shows up, `settle_sent` gives up
  /// on it and frees them.
  pub async fn commit(&self, built: &BuiltTx) -> Result<()> {
    let unknown = match self.connection().await? {
      Connection::Node(daemon) => match daemon.publish_transaction(&built.tx).await {
        Ok(()) => None,
        Err(PublishTransactionError::TransactionRejected(reason)) => {
          return Err(Error::msg(format!("transaction rejected: {reason}")));
        }
        Err(PublishTransactionError::InterfaceError(e)) => Some(Error::from(e)),
      },
      Connection::Lws(client) => {
        match client.api.submit(&hex::encode(built.tx.serialize())).await {
          Ok(Submitted::Accepted) => None,
          Ok(Submitted::Rejected(reason)) => {
            return Err(Error::msg(format!("transaction rejected: {reason}")));
          }
          Ok(Submitted::Unknown(reason)) => Some(Error::msg(reason)),
          Err(e) => Some(Error::from(e)),
        }
      }
    };
    if let Some(error) = &unknown {
      if error.kind == ErrorKind::NotConnected {
        return Err(error.clone());
      }
    }
    self.with(|w| {
      w.record_sent(built);
      w.store()
    })?;
    match unknown {
      None => Ok(()),
      Some(error) => Err(Error::msg(format!(
        "the broadcast was not confirmed, so the transaction may or may not be in the network: \
         {}",
        unconfirmed_detail(&error.message)
      ))),
    }
  }
}

/// The transport's words, without any that `MoneroWallet` reads as a refusal
/// (a word like "rejected" from a proxy would turn "unknown" into "nothing
/// moved").
pub(crate) fn unconfirmed_detail(detail: &str) -> String {
  const REFUSAL_WORDS: [&str; 10] = [
    "double spend",
    "double-spend",
    "not possible",
    "too big",
    "too large",
    "ring size",
    "mixin",
    "overspend",
    "fee too low",
    "rejected",
  ];
  let lower = detail.to_lowercase();
  if REFUSAL_WORDS.iter().any(|w| lower.contains(w)) {
    "no answer from the server".to_owned()
  } else {
    detail.to_owned()
  }
}

impl Drop for WalletCell {
  fn drop(&mut self) {
    self.pause_refresh();
  }
}

#[cfg(test)]
#[path = "wallet_tests.rs"]
mod tests;
