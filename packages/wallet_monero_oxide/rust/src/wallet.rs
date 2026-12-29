//! One open wallet: keys, persisted state, the connection, and the refresh
//! loop.
//!
//! Locking: the wallet's state sits behind a plain mutex that is only ever
//! held for local work (never across a network round trip). A sync fetches
//! and scans outside it and applies the result under it, so balance and
//! history reads never wait on the network. A second, async mutex makes sure
//! only one sync runs at a time.

use std::{
  collections::BTreeSet,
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
use monero_wallet::{
  address::{MoneroAddress, Network},
  interface::prelude::*,
  send::Change,
  transaction::{Input, NotPruned, Transaction},
};

use crate::{
  background,
  error::{Error, ErrorKind, Result},
  file::{hash, Key, Lock},
  files::{self, Files, Note, Save},
  http::Http,
  keys::{network_from, network_to, AccountKeys},
  lws_sync::{self, LwsClient},
  seed,
  node::{self, Daemon},
  send::{self, BuildInput, BuiltTx, Source},
  state::{Mode, OwnedOutput, SeedRecord, SentTx, WalletData, MAX_SUBADDRESS},
};

#[derive(Clone)]
pub enum Connection {
  Node(Daemon),
  Lws(LwsClient),
}

pub struct Wallet {
  /// The app's directory and name for the wallet, which its files' names are
  /// made from ([`files`]).
  pub path: PathBuf,
  pub keys: AccountKeys,
  pub data: WalletData,
  /// The main wallet's files. `None` while it is in background mode: their
  /// keys leave memory with the spend key, as in wallet2. `None` too for a
  /// background copy opened on its own.
  pub files: Option<Files>,
  /// The background copy's key, where that is all there is: in background
  /// mode, and for the copy opened on its own.
  pub copy_key: Option<Key>,
  /// What opening it had to say about its files.
  pub notes: Vec<Note>,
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
  /// Refreshing was paused and nothing synced since: the app is about to be
  /// left alone, or to close the wallet.
  pub paused: bool,
  /// Node mode: what the pool holds for this wallet, kept in memory only.
  pub pool: node::PoolView,
  /// Node mode: the scanner, with the wallet's subaddresses registered, kept
  /// in memory from one sync to the next. Registering one derives its key,
  /// and a wallet can have thousands: doing it again at every sync was most
  /// of the work of a sync that found nothing new. `None` until the first
  /// scan, and while a scan has it ([`Self::take_scanner`]). It holds the view
  /// key and no other secret, so background mode carries on with it.
  ///
  /// Boxed, so that a `None` has no unused bytes to bring along
  /// ([`Self::assemble`]), and handing it to a scan moves only a pointer.
  pub scanner: Option<Box<node::SubaddressScanner>>,
  /// This wallet's hold on its files, so that no other copy of the app opens
  /// it meanwhile; released when the wallet is dropped.
  pub _lock: Lock,
  /// Counts the times what was being asked of the network stopped being
  /// wanted: the server, proxy or CA bundle changed, or refreshing was paused.
  /// Work begun under an earlier count is dropped and leaves nothing behind
  /// ([`Session`]). A channel, so that work waiting on the network hears of it
  /// at once; closing the wallet closes it, which stops that work too.
  pub network: tokio::sync::watch::Sender<u64>,
  /// What a send or a build still under way when background mode began has
  /// to do to the main wallet, which is not in memory again until background
  /// mode ends ([`Self::stop_background_mode`]). Memory only: never written to
  /// the background copy.
  pub for_main: ForMain,
}

/// How long the files of an earlier app are kept after they were taken over.
const LEGACY_KEPT_SECS: u64 = 30 * 24 * 60 * 60;

fn no_files() -> Error {
  Error::msg("the wallet is locked")
}

/// Where and how to make a wallet.
pub struct NewWallet {
  pub path: PathBuf,
  pub password: Zeroizing<String>,
  pub network: Network,
  pub mode: Mode,
  /// Replace the wallet that is there: only when the user typed a phrase to
  /// do that.
  pub replace: bool,
}

/// Put a send's transaction key into the history entry just added for it.
/// Moved in rather than written in the `json!` above, which serializes a copy
/// of what it is given and drops the original unwiped.
fn set_tx_key(history: &mut [Value], sent: &SentTx) {
  if let Some(entry) = history.last_mut() {
    entry["txKey"] = Value::String(sent.tx_key.as_str().to_owned());
  }
}

/// See [`Wallet::for_main`].
#[derive(Default)]
pub struct ForMain {
  /// Rings a build asked the node for (they name the real input, so the
  /// background copy holds none).
  rings: Vec<(String, Vec<u64>)>,
  /// Sends recorded before they were published, then never sent.
  unsent: Vec<String>,
  /// Sends a server refused, and when.
  refused: Vec<(String, u64)>,
  /// Sends a server took, and when.
  taken: Vec<(String, u64)>,
}

impl Wallet {
  pub fn mode(&self) -> Mode {
    self.data.mode
  }

  /// Restore from a 25-word seed, keeping its language for [`Self::legacy_seed`].
  /// With `bip39_root`, the words are ones the app made of a BIP39 phrase, and
  /// that is what it derived for the files ([`SeedRecord::Bip39`]).
  pub fn restore_legacy(
    new: NewWallet,
    mnemonic: &str,
    offset: &str,
    restore_height: u64,
    bip39_root: Option<Zeroizing<[u8; 32]>>,
  ) -> Result<Box<Self>> {
    let (spend, language) = seed::decode_legacy(mnemonic, offset)?;
    let keys = AccountKeys::from_spend_bytes(spend, new.network)?;
    let seed = match bip39_root {
      Some(root) => SeedRecord::Bip39 { root },
      None => SeedRecord::Legacy { language: seed::legacy_language_name(language).to_owned() },
    };
    Self::create(new, keys, seed, Some(restore_height))
  }

  /// Restore from (or, with `restore_height` `None`, create from) a Polyseed.
  /// A new wallet has no history before it was made: node mode's first sync
  /// starts where the chain was then ([`node::new_wallet_start`]).
  pub fn restore_polyseed(
    new: NewWallet,
    mnemonic: &str,
    offset: &str,
    restore_height: Option<u64>,
  ) -> Result<Box<Self>> {
    let decoded = seed::decode_polyseed(mnemonic, offset)?;
    let keys = AccountKeys::from_spend_bytes(decoded.key(), new.network)?;
    let seed = SeedRecord::Polyseed { phrase: seed::polyseed_phrase(&decoded) };
    Self::create(new, keys, seed, restore_height)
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

  /// The address at `(account, index)`, to be paid to. An account-0 subaddress
  /// widens the scan to cover it, used before or not, up to [`MAX_SUBADDRESS`].
  pub fn address(&mut self, account: u32, index: u32) -> Result<String> {
    if account == 0 && index > MAX_SUBADDRESS {
      return Err(Error::msg(format!("subaddress index above {MAX_SUBADDRESS}")));
    }
    let address = self.keys.address(account, index)?.to_string();
    if account == 0 {
      self.data.max_subaddress = self.data.max_subaddress.max(index);
    }
    Ok(address)
  }

  /// The address at `(account, index)` that a listed payment came to. That does
  /// not widen the scan, unless a scan would have found the payment.
  pub fn paid_address(&mut self, account: u32, index: u32) -> Result<String> {
    if account == 0 && index <= node::window_for(self.data.max_subaddress) {
      return self.address(account, index);
    }
    Ok(self.keys.address(account, index)?.to_string())
  }

  /// The wallet's scanner, to scan with outside the lock: the one kept from
  /// the last scan, or else a new one. Whoever takes it puts it back in
  /// [`Self::scanner`]. A scan stopped partway (by a pause or a change of
  /// server) does not, and the next one starts from a new scanner.
  pub fn take_scanner(&mut self) -> Result<Box<node::SubaddressScanner>> {
    match self.scanner.take() {
      Some(scanner) => Ok(scanner),
      None => Ok(Box::new(node::SubaddressScanner::new(&self.keys)?)),
    }
  }

  /// Seal the keys file under a new password. The other files are not sealed
  /// with it.
  pub fn set_password(&mut self, password: &str) -> Result<()> {
    let files = self.files.as_ref().ok_or_else(no_files)?;
    files.set_password(&self.data, &self.keys.public_spend_hex(), password)
  }

  /// Trust only `pem`'s certificates from the next connection on. The same
  /// bundle again (the app sets it before every connect) only forgets the
  /// connection, as `init` with the same settings does.
  pub fn set_ca_bundle(&mut self, pem: Vec<u8>) {
    if self.ca_pem.as_deref() == Some(pem.as_slice()) {
      self.drop_connection();
      return;
    }
    self.ca_pem = Some(pem);
    self.supersede();
  }

  /// Forget the connection: the next sync makes a new one (and logs in to a
  /// light-wallet server again). Closes the light-wallet feed. For a
  /// connection that failed; one whose settings changed is [`Self::supersede`]d.
  pub fn drop_connection(&mut self) {
    self.conn = None;
    self.lws_logged_in = false;
    self.lws_feed = None;
  }

  /// The settings a connection is made from changed (another server, a proxy
  /// such as Tor's turned on or off, another CA bundle): forget the
  /// connection, and stop everything begun under the old settings. A sync
  /// under way, a connection or a feed still being opened, a fee or decoy
  /// request: each holds its own copy of the old client, so dropping the
  /// wallet's is not enough. Without this they carried on over the old route,
  /// and one that finished later put the old connection or feed back.
  pub fn supersede(&mut self) {
    self.drop_connection();
    // The old server's fees, cached until its next block, are not the new
    // one's: a send asks the server it goes to.
    self.lws_fees = None;
    self.stop_network_work();
  }

  /// Stop everything under way on the network and close the feed, keeping
  /// the connection for the next sync: a pause.
  pub fn stop_network_work(&mut self) {
    self.lws_feed = None;
    self.network.send_modify(|count| *count += 1);
  }

  fn network_count(&self) -> u64 {
    *self.network.borrow()
  }

  /// Save what changed ([`Files::save`]), the background copy with it when
  /// that is set up. In background mode only the copy is written.
  pub fn store(&mut self) -> Result<()> {
    self.save(Save::Everything)
  }

  /// [`Self::store`], leaving a scan that only got further for later: for the
  /// app's timers, which would otherwise write it with every block.
  pub fn store_routine(&mut self) -> Result<()> {
    self.save(if self.synchronized() { Save::Routine } else { Save::Behind })
  }

  fn save(&mut self, how: Save) -> Result<()> {
    // A memory-only view-only session ([`Self::lws_view_only`]) has no file.
    if self.is_memory_only() {
      return Ok(());
    }
    if let Some(key) = &self.copy_key {
      return if self.background_mode {
        files::save_from_main(&self.path, key, &self.data)
      } else {
        files::save_unattended(&self.path, key, &self.data)
      };
    }
    let public = self.keys.public_spend_hex();
    self.files.as_mut().ok_or_else(no_files)?.save(&self.data, &public, how)
  }

  /// Whether this is the background copy opened on its own, by an unattended
  /// run.
  pub fn is_unattended_copy(&self) -> bool {
    self.data.is_background && !self.background_mode
  }

  /// wallet2's `BackgroundSyncType`: 2 (custom password) when this main
  /// wallet has a background copy, 0 otherwise.
  pub fn background_sync_type(&self) -> u8 {
    if self.background_mode || self.files.as_ref().is_some_and(|f| f.background.is_some()) {
      2
    } else {
      0
    }
  }

  /// `setupBackgroundSync`. `kind` 0 removes the copy; 2 writes a fresh one
  /// and returns its key, which the app keeps where an unattended run can read
  /// it. Like wallet2's, it is not idempotent: setting up again replaces the
  /// copy, under another key. The wallet password is checked first.
  pub fn setup_background_sync(
    &mut self,
    kind: u8,
    wallet_password: &str,
  ) -> Result<Option<Zeroizing<String>>> {
    if self.data.is_background || self.background_mode {
      return Err(Error::msg("background sync cannot be configured from a background wallet"));
    }
    let on = match kind {
      0 => false,
      2 => true,
      _ => return Err(Error::msg("only a background copy of its own key is supported")),
    };
    if !files::password_opens(&self.path, wallet_password)? {
      return Err(Error::msg("invalid password"));
    }
    let public = self.keys.public_spend_hex();
    self.files.as_mut().ok_or_else(no_files)?.set_background(&self.data, &public, on)?;
    Ok(self.background_key())
  }

  /// The background copy's key, when there is a copy.
  pub fn background_key(&self) -> Option<Zeroizing<String>> {
    let key = self.files.as_ref()?.background.as_ref()?;
    Some(Zeroizing::new(hex::encode(key.secret())))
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
    let key = self.files.as_ref().and_then(|f| f.background.clone());
    let Some(key) = key.filter(|_| self.mode() == Mode::Node) else {
      return Err(Error::msg("background sync is not set up"));
    };
    self.store()?;
    self.data = self.data.background_projection(&self.keys.public_spend_hex());
    self.keys.forget_spend();
    self.files = None;
    self.copy_key = Some(key);
    self.pool = node::PoolView::default();
    self.background_mode = true;
    Ok(())
  }

  /// `stopBackgroundSync`: open the main wallet's files again with `password`,
  /// and merge what was scanned meanwhile. A copy that cannot be merged is
  /// left out, as on open: the main wallet scans those blocks itself. A wrong
  /// password, an unreadable main file, or a disk that takes no save keeps the
  /// wallet in background mode, without the spend key.
  pub fn stop_background_mode(&mut self, password: &str) -> Result<()> {
    if !self.background_mode {
      return Ok(());
    }
    let (mut main, files, _) = files::open(&self.path, password, Mode::Node)?;
    let keys = Self::keys_of(&main)?;
    let _ = background::merge(&mut main, &self.data, &keys);
    let held = &self.for_main;
    main.rings.extend(held.rings.iter().cloned());
    for hash in &held.unsent {
      main.sent.remove(hash);
    }
    for (hash, at) in &held.refused {
      if !main.refuse(hash, *at) {
        // Found meanwhile, and the user was told that it was refused.
        main.sent.entry(hash.clone()).and_modify(|sent| sent.untold = true);
      }
    }
    for (hash, at) in &held.taken {
      if let Some(sent) = main.sent.get_mut(hash) {
        sent.taken_at = Some(*at);
      }
    }
    let copy = core::mem::replace(&mut self.data, main);
    let view_only = core::mem::replace(&mut self.keys, keys);
    self.files = Some(files);
    let copy_key = self.copy_key.take();
    self.background_mode = false;
    if let Err(e) = self.store() {
      // The app takes a failure for "still in background mode", with no key to
      // take away at the next lock. So that is what it is.
      self.data = copy;
      self.keys = view_only;
      self.files = None;
      self.copy_key = copy_key;
      self.background_mode = true;
      return Err(e);
    }
    self.for_main = ForMain::default();
    Ok(())
  }

  /// As a build does that had a ring chosen once background mode began.
  #[cfg(test)]
  pub(crate) fn keep_ring_for_main(&mut self, image: &str, ring: Vec<u64>) {
    self.for_main.rings.push((image.to_owned(), ring));
  }

  /// The app or the user is content with what was taken over from an earlier
  /// app's files.
  pub fn accept_migration(&mut self) -> Result<()> {
    if let Some(migration) = &mut self.data.migration {
      migration.accepted = true;
      migration.old_txs.clear();
    }
    self.store()
  }

  /// Delete the earlier app's files, once there is no more use for them: what
  /// was taken over is accepted, [`LEGACY_KEPT_SECS`] have passed, and a later
  /// version of the app than the one that did it is running, so this one is
  /// not the last that could be gone back from. `at_once` passes over the last
  /// two, for when the files must not outlast something: the typed password
  /// that opens them, once security keys guard the wallet. Whether they went.
  pub fn tidy_legacy(&mut self, app_version: &str, now: u64, at_once: bool) -> Result<bool> {
    let Some(migration) = &self.data.migration else { return Ok(false) };
    let too_soon =
      now < migration.time.saturating_add(LEGACY_KEPT_SECS) || app_version == migration.app_version;
    if !migration.accepted || (too_soon && !at_once) || self.background_mode {
      return Ok(false);
    }
    if !files::delete_legacy(&self.path, &self.data.legacy_files, &migration.unused_files)? {
      return Ok(false);
    }
    self.data.migration = None;
    self.store()?;
    Ok(true)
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

  /// The server in use, as a send it is handed to remembers it: a hash of its
  /// address and kind. `None` before one is set.
  fn server(&self) -> Option<[u8; 32]> {
    let (address, _, light) = self.endpoint.as_ref()?;
    let address = address.trim_end_matches('/').to_ascii_lowercase();
    Some(hash(format!("{} {address}", if *light { "lws" } else { "node" }).as_bytes()))
  }

  /// Settle the wallet's sends after what the server in use has just answered
  /// ([`WalletData::settle_sent`]).
  pub fn settle_sent(&mut self, chain_height: u64, pool: Option<&BTreeSet<String>>) {
    let now = crate::state::now();
    let server = self.server();
    if let Some(server) = &server {
      self.data.give_up_on_unknown_inputs(server, now, chain_height);
    }
    self.data.settle_sent(now, chain_height, pool);
    self.data.let_go_of_inputs(server.as_ref(), chain_height);
  }

  /// The user was told of the refused sends that went out after all: others are
  /// built again.
  pub fn told_of_refused(&mut self) -> Result<()> {
    self.data.sent.values_mut().for_each(|sent| sent.untold = false);
    self.store()
  }

  /// The keys a stored wallet holds: both secrets, or for the background
  /// copy the view key and the public spend key.
  fn keys_of(data: &WalletData) -> Result<AccountKeys> {
    let network = network_from(i64::from(data.network))?;
    // Decoded straight into wiped memory: `hex::decode` would leave the key
    // in a temporary `Vec`.
    let hex32 = |value: &str, what: &str| -> Result<Zeroizing<[u8; 32]>> {
      let mut out = Zeroizing::new([0u8; 32]);
      hex::decode_to_slice(value, out.as_mut())
        .map_err(|_| Error::msg(format!("schema: corrupt {what}")))?;
      Ok(out)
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

  fn from_files(path: PathBuf, data: WalletData, files: Files, lock: Lock) -> Result<Box<Self>> {
    let keys = Self::keys_of(&data)?;
    let mut wallet = Self::assemble(path, keys, data, lock);
    wallet.files = Some(files);
    Ok(wallet)
  }

  /// A wallet with `keys` and `data` and nothing else yet (no file keys, no
  /// connection), on the heap, where it stays until it is closed.
  ///
  /// Moving a struct copies all its bytes, those a field set to `None` leaves
  /// unused included, and those hold whatever was last at that place on the
  /// stack: in the calls that make a wallet, that can be the spend key. (Half
  /// of it was found so, in a wallet in background mode, whose spend key had
  /// been forgotten.) So the stack the wallet is put together on is wiped
  /// first, its heap block starts as zeros, and it never moves again: only
  /// the `Box` does. Closing it frees that block, which the allocator wipes
  /// whole ([`secret::ZeroOnFree`]).
  fn assemble(path: PathBuf, keys: AccountKeys, data: WalletData, lock: Lock) -> Box<Self> {
    // Below this frame: where the calls that made `keys` and `data` left
    // their copies, and where the wallet is put together next.
    zeroize::zeroize_stack::<{ 64 << 10 }>();
    Self::assemble_on_wiped_stack(path, keys, data, lock)
  }

  #[inline(never)]
  fn assemble_on_wiped_stack(
    path: PathBuf,
    keys: AccountKeys,
    data: WalletData,
    lock: Lock,
  ) -> Box<Self> {
    // `Box::new_zeroed`, from Rust 1.92.
    Box::write(
      Box::new(core::mem::MaybeUninit::zeroed()),
      Self {
        path,
        keys,
        data,
        files: None,
        copy_key: None,
        notes: vec![],
        background_mode: false,
        daemon_height: 0,
        lws_logged_in: false,
        lws_fees: None,
        lws_feed: None,
        ca_pem: None,
        endpoint: None,
        conn: None,
        connected: false,
        paused: false,
        pool: node::PoolView::default(),
        scanner: None,
        _lock: lock,
        network: tokio::sync::watch::Sender::new(0),
        for_main: ForMain::default(),
      },
    )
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
  pub fn lws_view_only(address: &str, view_key: &str, network: i64) -> Result<Box<Self>> {
    let net = network_from(network)?;
    let parsed = MoneroAddress::from_str(net, address)
      .map_err(|e| Error::msg(format!("invalid address: {e}")))?;
    let mut view = Zeroizing::new([0u8; 32]);
    hex::decode_to_slice(view_key, view.as_mut()).map_err(|_| Error::msg("invalid view key"))?;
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
    Ok(Self::assemble(PathBuf::new(), keys, data, Lock::none()))
  }

  /// Held only in memory: no path and no files ([`Self::lws_view_only`]).
  pub fn is_memory_only(&self) -> bool {
    self.path.as_os_str().is_empty() && self.files.is_none() && !self.keys.has_spend()
  }

  /// Make a wallet from keys. One already there is refused
  /// ([`ErrorKind::Exists`]), unless it is to be replaced.
  pub fn create(
    new: NewWallet,
    keys: AccountKeys,
    seed: SeedRecord,
    restore_height: Option<u64>,
  ) -> Result<Box<Self>> {
    let lock = Lock::acquire(&files::lock_path(&new.path))?;
    let spend = keys.secret_spend_bytes().map(|s| Zeroizing::new(hex::encode(*s)));
    let view = Zeroizing::new(hex::encode(*keys.secret_view_bytes()));
    let network = network_to(keys.network());
    let data = WalletData::new(network, new.mode, spend, view, seed, restore_height);
    let data = files::with_records_there(&new.path, data)?;
    let files =
      files::create(&new.path, &new.password, &data, &keys.public_spend_hex(), new.replace)?;
    Self::from_files(new.path, data, files, lock)
  }

  /// Open the wallet at `path`, and hold it ([`Lock`]) until it is dropped.
  /// The lock comes first: a wallet another copy of the app has open is refused
  /// as that, whatever the password.
  pub fn open(path: PathBuf, password: &str, network: i64, mode: Mode) -> Result<Box<Self>> {
    let lock = Lock::acquire(&files::lock_path(&path))?;
    let (data, files, notes) = files::open(&path, password, mode)?;
    if i64::from(data.network) != network {
      return Err(Error::msg("the wallet is for a different network"));
    }
    let mut wallet = Self::from_files(path, data, files, lock)?;
    wallet.notes = notes;
    if mode == Mode::Lws && wallet.data.lws.blockchain_height == 0 {
      wallet.notes.push(Note::NeverSynced);
    }
    wallet.merge_background_copy();
    Ok(wallet)
  }

  /// Open the background copy of the wallet at `path`, for an unattended run,
  /// by the key [`Self::setup_background_sync`] gave the app.
  pub fn open_background(path: PathBuf, key: &str, network: i64) -> Result<Box<Self>> {
    let mut secret = Zeroizing::new([0u8; 32]);
    hex::decode_to_slice(key, secret.as_mut()).map_err(|_| Error::msg("invalid key"))?;
    let lock = Lock::acquire(&files::background_lock_path(&path))?;
    let (data, key) = files::open_background(&path, &secret)?;
    if i64::from(data.network) != network {
      return Err(Error::msg("the wallet is for a different network"));
    }
    let keys = Self::keys_of(&data)?;
    let mut wallet = Self::assemble(path, keys, data, lock);
    wallet.copy_key = Some(key);
    Ok(wallet)
  }

  /// On opening the main wallet with its password: take what an unattended
  /// run scanned into the background copy (wallet2 replays its background
  /// cache in `load`). Best effort: an unreadable or stale copy is ignored
  /// and the wallet scans for itself.
  fn merge_background_copy(&mut self) {
    let Some(copy) = self.files.as_ref().and_then(files::read_background) else { return };
    let _ = background::merge(&mut self.data, &copy, &self.keys);
  }

  /// The inputs to a transaction build, copied out of the lock.
  pub(crate) fn build_input(
    &self,
    destinations: &[(String, u64)],
    sweep: bool,
    fee_rate: FeeRate,
  ) -> Result<BuildInput> {
    if !self.keys.has_spend() {
      return Err(Error::msg("wallet has no spend key"));
    }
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
    let unsettled = self.data.unsettled(crate::state::now(), self.daemon_height);
    let rings = candidates
      .iter()
      .chain(unsettled.iter().flatten())
      .filter_map(|o| self.data.rings.get(&o.key_image).map(|r| (o.key_image.clone(), r.clone())))
      .collect();
    Ok(BuildInput {
      change: Change::new(self.keys.view_pair()?, None).map_err(|e| Error::msg(e.to_string()))?,
      candidates,
      unsettled,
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
        // What the chain shows, where no record says: a send this wallet did
        // not make can still have one, with its key or no more than its inputs.
        let left = || tx.spent.saturating_sub(tx.received).saturating_sub(tx.fee);
        let to = sent.map(|s| s.destinations.clone()).unwrap_or_default();
        (sent.and_then(SentTx::paid).unwrap_or_else(left), to)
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
        "txKey": "",
        "destinations": destinations.iter().map(|(a, v)| json!({"address": a, "amount": v.to_string()})).collect::<Vec<_>>(),
      }));
      if let Some(sent) = sent.filter(|_| with_tx_keys) {
        set_tx_key(&mut out, sent);
      }
    }
    // Sent, not yet seen by the chain (or the server). A failed one paid no
    // fee, and a refused one is not shown.
    // One seen mined before is shown once the scan gets there: as the scan lists
    // it, or as it was seen then by a server that cannot tell that it is ours.
    let waiting = |s: &SentTx| s.mined_at.is_none() && !self.data.txs.contains_key(&s.hash);
    let unlisted =
      |s: &&SentTx| waiting(s) && !s.refused || self.data.mined_unlisted(s) && s.paid().is_some();
    for sent in self.data.sent.values().filter(unlisted) {
      let height = sent.mined_at.unwrap_or(0);
      out.push(json!({
        "direction": 1,
        "hash": sent.hash,
        "amount": sent.amount.to_string(),
        "fee": if sent.failed { "0".to_owned() } else { sent.fee.to_string() },
        "timestamp": sent.sent_at,
        "blockHeight": height,
        "confirmations": if height > 0 { chain_height.saturating_sub(height) } else { 0 },
        "subaddrAccount": 0,
        "subaddrIndex": "0",
        "isPending": !sent.failed && height == 0,
        "isFailed": sent.failed,
        "isUnanswered": sent.unanswered(),
        "paymentId": "",
        "txKey": "",
        "destinations": sent.destinations.iter().map(|(a, v)| json!({"address": a, "amount": v.to_string()})).collect::<Vec<_>>(),
      }));
      if with_tx_keys {
        set_tx_key(&mut out, sent);
      }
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
      (sent.unanswered(), sent.refused, sent.mined_at).hash(hasher);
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
        signed: built.tx.serialize(),
        inputs: built.inputs.clone(),
        server: self.server(),
        ..Default::default()
      },
    );
  }
}

/// One piece of work on the network (a sync, a connection being made, a
/// transaction being built), begun under the wallet's settings as they were
/// at that moment.
///
/// When the server, the proxy (Tor turned on or off) or the CA bundle
/// changes, or refreshing is paused, that work must stop and must leave
/// nothing behind. Two things see to it, and both are needed:
///
/// - [`Self::run`] drops the work the moment the change is made, at whatever
///   request it is waiting on: nothing more goes out over the old route.
/// - [`Self::with`], through which the work reads and changes the wallet,
///   refuses once the change is made. Work that was not waiting on anything
///   at that instant (an answer had just arrived) cannot then record a
///   connection, a login or a feed for settings that are gone, nor apply the
///   old server's answer.
///
/// Closing the wallet stops the work in the same way.
pub struct Session<'a> {
  cell: &'a WalletCell,
  count: u64,
  changes: tokio::sync::watch::Receiver<u64>,
}

impl Session<'_> {
  /// Run `f` on the wallet under its lock, as [`WalletCell::with`], unless
  /// the settings changed since the session began.
  pub fn with<R>(&self, f: impl FnOnce(&mut Wallet) -> Result<R>) -> Result<R> {
    self.cell.with(|w| {
      if w.network_count() != self.count {
        return Err(Error::superseded());
      }
      f(w)
    })
  }

  /// Run `work` to its end, or drop it as soon as the settings change.
  pub async fn run<T>(&self, work: impl core::future::Future<Output = Result<T>>) -> Result<T> {
    let mut changes = self.changes.clone();
    tokio::select! {
      biased;
      // Also when the wallet is closed, which closes the channel.
      _ = changes.wait_for(|count| *count != self.count) => Err(Error::superseded()),
      result = work => result,
    }
  }

  /// The wallet itself, for what must happen whether or not the settings
  /// changed (undoing something the session began).
  pub fn cell(&self) -> &WalletCell {
    self.cell
  }

  pub fn weak(&self) -> Weak<WalletCell> {
    self.cell.weak()
  }

  pub fn notify_if_changed(&self) {
    self.cell.notify_if_changed();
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
  /// Boxed where it was made, and never moved ([`Wallet::assemble`]).
  state: Mutex<Option<Box<Wallet>>>,
  error: Mutex<String>,
  /// Why it did not open, as the word the app acts on; empty if it did.
  kind: &'static str,
  sync_lock: tokio::sync::Mutex<()>,
  refresh: Mutex<RefreshCtl>,
}

/// Whether a refresh that ended in `result` left the server connected. A rescan
/// its operator has yet to approve is an answer: the wallet has the rest.
pub fn up(result: &Result<()>) -> bool {
  result.as_ref().map_or_else(|e| e.kind == ErrorKind::AwaitingApproval, |()| true)
}

impl WalletCell {
  pub fn new(wallet: Result<impl Into<Box<Wallet>>>) -> Arc<Self> {
    let (state, error, kind) = match wallet {
      Ok(w) => (Some(w.into()), String::new(), ""),
      Err(e) => (None, e.message, e.kind.word()),
    };
    Arc::new_cyclic(|me| Self {
      me: me.clone(),
      id: AtomicU64::new(0),
      shown: Mutex::new(None),
      state: Mutex::new(state),
      error: Mutex::new(error),
      kind,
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
  ///
  /// Dropped where it lies, which wipes its keys there, and its heap block
  /// freed, which wipes the rest ([`Wallet::assemble`]).
  pub fn close(&self) {
    self.pause_refresh();
    *self.state.lock().unwrap_or_else(|p| p.into_inner()) = None;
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

  pub fn error_kind(&self) -> &'static str {
    self.kind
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
      // Dropped because the settings changed under it: no word on the wallet
      // as it is now, so the error shown stays as it was.
      Err(e) if e.kind == ErrorKind::Superseded => {}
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
      let endpoint = Some((address.to_owned(), proxy.to_owned(), light));
      if w.endpoint == endpoint {
        // The same settings again: the app reconnects this way after a
        // failure, every few seconds while a node is unreachable. Only the
        // connection is made again; work under way is on the route the user
        // chose and carries on. Stopping it each time could keep a long
        // catch-up from ever finishing.
        w.drop_connection();
      } else {
        w.endpoint = endpoint;
        w.supersede();
      }
      w.connected = false;
      Ok(())
    })
  }

  /// Begin something that uses the network, under the settings as they are
  /// now.
  pub fn session(&self) -> Result<Session<'_>> {
    self.with(|w| {
      Ok(Session { cell: self, count: w.network_count(), changes: w.network.subscribe() })
    })
  }

  /// Build the client for the endpoint `init` set; for node mode this is
  /// monero-daemon-rpc's handshake. Kept for the next call only if the
  /// settings are still those it was built from.
  async fn connection(&self, session: &Session<'_>) -> Result<Connection> {
    let (existing, endpoint, ca) =
      session.with(|w| Ok((w.conn.clone(), w.endpoint.clone(), w.ca_pem.clone())))?;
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
      let network = session.with(|w| Ok(w.keys.network()))?;
      node::check_network(&daemon, network).await?;
      Connection::Node(daemon)
    };
    session.with(|w| {
      w.conn = Some(conn.clone());
      Ok(())
    })?;
    Ok(conn)
  }

  pub async fn connect(&self) -> Result<()> {
    let session = self.session()?;
    let light = session
      .run(async {
        match self.connection(&session).await? {
          Connection::Node(daemon) => {
            let tip = daemon.latest_block_number().await?;
            session.with(|w| {
              w.daemon_height = (tip as u64).saturating_add(1);
              w.connected = true;
              Ok(false)
            })
          }
          Connection::Lws(_) => Ok(true),
        }
      })
      .await?;
    if light {
      self.sync_once().await
    } else {
      Ok(())
    }
  }

  /// The app's request to save. While it refreshes, a scan that only got
  /// further can wait for a later one; after a pause there may be none.
  pub fn checkpoint(&self) -> Result<()> {
    self.with(|w| if w.paused { w.store() } else { w.store_routine() })
  }

  pub async fn sync_once(&self) -> Result<()> {
    // Begun before it waits for its turn, so that a pause ends this one too.
    let session = self.session()?;
    let _one = session.run(async { Ok(self.sync_lock.lock().await) }).await?;
    session.with(|w| {
      w.paused = false;
      Ok(())
    })?;
    let result = session
      .run(async {
        match self.connection(&session).await? {
          Connection::Node(daemon) => node::sync(&session, &daemon).await,
          Connection::Lws(client) => lws_sync::sync(&session, &client).await,
        }
      })
      .await;
    // A pass the settings changed under (or a pause stopped) says nothing of
    // the connection there is now: the state and the error shown are left to
    // the pass that follows.
    if result.as_ref().is_err_and(|e| e.kind == ErrorKind::Superseded) {
      return result;
    }
    let ok = up(&result);
    let _ = session.with(|w| {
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

  /// Stop refreshing: the refresh loop, any sync under way, and the
  /// light-wallet feed, open or still opening (the next sync opens it again).
  /// MoneroWallet pauses before it checkpoints, and light-wallet mode
  /// refreshes with one-shot syncs, not the loop.
  pub fn pause_refresh(&self) {
    let mut ctl = self.refresh.lock().unwrap_or_else(|p| p.into_inner());
    ctl.running = false;
    if let Some(task) = ctl.task.take() {
      task.abort();
    }
    drop(ctl);
    // The loop is one of the things that sync; a one-shot sync, or a feed it
    // is still opening, stops here too.
    let _ = self.with(|w| {
      w.stop_network_work();
      w.paused = true;
      Ok(())
    });
  }

  pub fn set_refresh_interval(&self, millis: u64) {
    self.refresh.lock().unwrap_or_else(|p| p.into_inner()).interval_ms = millis;
  }

  pub async fn fee_rate(&self, priority: u32) -> Result<FeeRate> {
    let session = self.session()?;
    session.run(self.fee_rate_in(&session, priority)).await
  }

  async fn fee_rate_in(&self, session: &Session<'_>, priority: u32) -> Result<FeeRate> {
    match self.connection(session).await? {
      Connection::Node(daemon) => send::node_fee_rate(&daemon, priority).await,
      Connection::Lws(client) => {
        let cached = session.with(|w| Ok(w.lws_fees.clone()))?;
        let (per_byte, mask, fees) = match cached {
          Some(f) => f,
          None => {
            let (address, view) = session.with(|w| {
              Ok((w.keys.address(0, 0)?.to_string(), Zeroizing::new(w.keys.secret_view_hex())))
            })?;
            let outs = client.api.unspent_outs(&address, &view).await?;
            let fees = (outs.per_byte_fee, outs.fee_mask, outs.fees);
            // Kept until the next block, which clears it.
            session.with(|w| {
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

  /// A payment, built and signed. Not while a send that the user knows as refused
  /// has gone out after all ([`SentTx::untold`]), which is an error of its own
  /// kind until they are told ([`Wallet::told_of_refused`]): the next payment is
  /// then most likely the same one again, and spends other outputs.
  pub async fn build(
    &self,
    destinations: Vec<(String, u64)>,
    sweep: bool,
    priority: u32,
  ) -> Result<BuiltTx> {
    // One session for the whole build: a change of server or proxy partway
    // stops it, rather than leaving the rest of its requests on the old route.
    let session = self.session()?;
    let mut new_rings = Vec::new();
    let built = session
      .run(async {
        let rate = self.fee_rate_in(&session, priority).await?;
        let input = session.with(|w| {
          if w.data.sent.values().any(|sent| sent.untold) {
            let what = "a payment that the server had refused went out after all";
            return Err(Error::new(ErrorKind::RefusedWentOut, what));
          }
          w.build_input(&destinations, sweep, rate)
        })?;
        let key = || session.with(|w| w.keys.spend_scalar());
        match self.connection(&session).await? {
          Connection::Node(daemon) => {
            let tip = daemon.latest_block_number().await?;
            send::build(input, key, Source::Node(&daemon), tip, &mut new_rings).await
          }
          Connection::Lws(client) => {
            send::build(input, key, Source::Lws(&client), 0, &mut new_rings).await
          }
        }
      })
      .await;
    // Rings the node has seen are kept at once, whether or not the build
    // succeeded, so the next build of the same outputs asks for them again
    // rather than for new ones. If background mode began meanwhile, they wait
    // in memory for the main wallet: a ring names the real input, and the
    // background copy holds none.
    if !new_rings.is_empty() {
      self.with(|w| {
        if w.background_mode {
          w.for_main.rings.extend(new_rings);
          return Ok(());
        }
        w.data.rings.extend(new_rings);
        // The rings are kept in memory either way; the next save writes them.
        let _ = w.store();
        Ok(())
      })?;
    }
    built
  }

  /// Remember a send, then publish it: its key, its destinations, the signed
  /// transaction, and the outputs it spends (not spendable or counted again
  /// while it is pending).
  ///
  /// The record is saved in the main wallet file *before* the transaction
  /// goes out. The broadcast can take as long as the network does, and the
  /// app may lock the wallet (background mode, which takes the main wallet
  /// out of memory) or close it meanwhile; neither waits for the send. A
  /// record kept only for after the broadcast was then written into the
  /// background copy, transaction key and recipient included, and lost from
  /// the wallet at unlock, or, with the wallet closed, written nowhere at all.
  /// Saved first, it is in the main file whatever happens next, and the copy
  /// gets only what it gets of every send (no key, no recipient).
  ///
  /// How it ended is an [`Outcome`], after [`SEND_ATTEMPTS`]. One that never
  /// went out is forgotten again. A refused one is kept out of sight, with its
  /// inputs free: a server's refusal is its word, and no proof that the payment
  /// is not in the network, so the next send has to spend one of them
  /// ([`WalletData::unsettled`]). If the wallet is locked by then, the main
  /// wallet hears of either at unlock; if it is closed, the main file keeps the
  /// send as unanswered, and `settle_sent` gives it up and frees its inputs, as
  /// it does for any send the chain never shows. An unknown one stays recorded,
  /// so its key survives, its inputs are not spent twice, and it can be sent
  /// again ([`Self::resend`]).
  ///
  /// The same transaction can be committed again after it failed. If it was
  /// refused then, that still stands, and this attempt ends as it ends.
  /// Otherwise it may have gone out before, as in [`Self::resend`].
  pub async fn commit(&self, built: &BuiltTx) -> Outcome {
    let hash = hex::encode(built.hash);
    let before = self.with(|w| Ok(w.data.sent.get(&hash).map(|sent| sent.refused)));
    let (refused, went_out) = match before {
      Ok(Some(refused)) => (refused, !refused),
      Ok(None) | Err(_) => (false, false),
    };
    let mut recorded = false;
    let outcome = self
      .publish(&built.tx, went_out, || {
        if recorded {
          return Ok(());
        }
        self.with(|w| {
          if w.background_mode || !w.keys.has_spend() {
            return Err(Error::msg("the wallet is locked"));
          }
          let before = w.data.sent.get(&hash).cloned();
          if before.as_ref().is_none_or(|sent| sent.failed) {
            // One that was built before an earlier send failed knows nothing of
            // it, and could be mined beside it.
            let unsettled = w.data.unsettled(crate::state::now(), w.daemon_height);
            let spent = |inputs: &Vec<OwnedOutput>| {
              inputs.iter().any(|input| built.key_images.contains(&input.key_image))
            };
            if !unsettled.iter().all(spent) {
              return Err(Error::msg("an earlier send failed since this one was built"));
            }
            w.record_sent(built);
          } else if let Some(sent) = w.data.sent.get_mut(&hash) {
            // How this ends is told in place of the refusal.
            sent.untold = false;
          }
          if let Err(e) = w.store() {
            match before {
              Some(sent) => w.data.sent.insert(hash.clone(), sent),
              None => w.data.sent.remove(&hash),
            };
            return Err(Error::msg(format!("the send could not be saved first: {}", e.message)));
          }
          Ok(())
        })?;
        recorded = true;
        Ok(())
      })
      .await;
    let standing = match outcome {
      Outcome::Refused(_) => recorded,
      Outcome::NotSent(_) => recorded && refused,
      Outcome::Taken | Outcome::Unknown => false,
    };
    // Found by a sync before the answer came: the server has it, whatever that
    // answer says.
    let outcome = if standing && !self.note_refused(&hash) { Outcome::Taken } else { outcome };
    match outcome {
      Outcome::Taken => self.note_taken(&hash),
      Outcome::NotSent(_) if recorded && !refused => self.forget_unsent(&hash),
      Outcome::Refused(_) | Outcome::NotSent(_) | Outcome::Unknown => {}
    }
    outcome
  }

  /// Hand a recorded send to the server again: the transaction that was signed
  /// then, byte for byte. It spends what it spent, so however often it goes
  /// out it is paid once.
  ///
  /// It ends in [`Outcome::Taken`] or [`Outcome::Unknown`], whatever else the
  /// server says: it went out before, so that this server refuses it, or
  /// cannot be reached, does not make its inputs free to spend.
  pub async fn resend(&self, hash: &str) -> Result<Outcome> {
    let tx = self.with(|w| {
      let sent = w.data.resendable(hash, crate::state::now());
      sent.ok_or_else(|| Error::msg("not a send to send again")).and_then(signed_tx)
    })?;
    let outcome = self.publish(&tx, true, || Ok(())).await;
    if outcome == Outcome::Taken {
      self.note_taken(hash);
      self.notify_if_changed();
    }
    Ok(outcome)
  }

  /// Whether the server says it does not have the send `hash`, neither waiting
  /// nor mined, so that there is a point in [`Self::resend`]. False while it
  /// cannot tell (it has blocks that were not scanned yet) and for one that
  /// cannot be sent again.
  ///
  /// Nothing rests on the answer but whether to offer it. A server that lies
  /// can have the same transaction sent once more, or not. It is asked for all
  /// it has, not for this one, so a node learns nothing of whose it is.
  pub async fn lacks(&self, hash: &str) -> Result<bool> {
    let session = self.session()?;
    let waiting = |w: &mut Wallet| Ok(w.data.resendable(hash, crate::state::now()).is_some());
    session
      .run(async {
        if !session.with(waiting)? {
          return Ok(false);
        }
        match self.connection(&session).await? {
          Connection::Node(daemon) => {
            if node::pool_hashes(&daemon).await?.contains(hash) {
              return Ok(false);
            }
            // After the pool: one mined in between has left it for a block
            // that this height counts, and the scan shows.
            let blocks = (daemon.latest_block_number().await? as u64).saturating_add(1);
            session.with(|w| Ok(w.data.synced_height >= blocks && waiting(w)?))
          }
          Connection::Lws(client) => {
            let (address, view_key) = session.with(|w| {
              Ok((w.keys.address(0, 0)?.to_string(), Zeroizing::new(w.keys.secret_view_hex())))
            })?;
            let listed = client.api.address_txs(&address, &view_key).await?;
            Ok(
              listed.scanned_block_height >= listed.blockchain_height
                && !listed.transactions.iter().any(|tx| tx.hash.eq_ignore_ascii_case(hash))
                && session.with(waiting)?,
            )
          }
        }
      })
      .await
  }

  /// Hand `tx` to the server, and once more if that did not work: a network
  /// that changed or a circuit that broke is most often back in a moment.
  /// `before_it_goes` runs once there is a connection to send it on.
  ///
  /// `went_out`: it may have reached the network before. From the first
  /// attempt whose answer was lost, it may have too. Only a server that takes
  /// it settles that. That a later attempt was refused, or never left, says
  /// nothing of the earlier one.
  async fn publish(
    &self,
    tx: &Transaction,
    mut went_out: bool,
    mut before_it_goes: impl FnMut() -> Result<()>,
  ) -> Outcome {
    let mut last = Outcome::Unknown;
    for attempt in 0..SEND_ATTEMPTS {
      if attempt > 0 {
        tokio::time::sleep(SEND_AGAIN_AFTER).await;
      }
      last = match self.connection_to_send().await {
        Ok(conn) => {
          if let Err(e) = before_it_goes() {
            return if went_out { Outcome::Unknown } else { Outcome::NotSent(e.message) };
          }
          // A server that holds the connection open and says nothing.
          let answer = tokio::time::timeout(SEND_TIMEOUT, submit(conn, tx, went_out));
          answer.await.unwrap_or(Outcome::Unknown)
        }
        Err(e) => Outcome::NotSent(e.message),
      };
      match last {
        Outcome::Taken => return last,
        Outcome::Refused(_) if !went_out => return last,
        Outcome::Unknown => went_out = true,
        Outcome::Refused(_) | Outcome::NotSent(_) => {}
      }
    }
    if went_out {
      Outcome::Unknown
    } else {
      last
    }
  }

  /// The connection to send over, under the settings as they are now: one that
  /// a change of server or proxy overtook while it was being made is made
  /// again. The request itself, once sent, is left to finish.
  async fn connection_to_send(&self) -> Result<Connection> {
    let mut attempts = 0;
    loop {
      let session = self.session()?;
      // Dropped at once if the settings change, so no more of a handshake
      // goes over the route the user just left.
      match session.run(self.connection(&session)).await {
        Err(e) if e.kind == ErrorKind::Superseded && attempts < 3 => attempts += 1,
        conn => return conn,
      }
    }
  }

  /// A server has the send `hash`, by its word.
  fn note_taken(&self, hash: &str) {
    let at = crate::state::now();
    let _ = self.with(|w| {
      if w.background_mode {
        // The main wallet's own record hears of it when it is back in memory.
        w.for_main.taken.push((hash.to_owned(), at));
      } else if let Some(sent) = w.data.sent.get_mut(hash) {
        sent.taken_at = Some(at);
        // It is in memory either way; the next save writes it.
        let _ = w.store();
      }
      Ok(())
    });
  }

  /// A server refused the send `hash` ([`Self::commit`]). False if the wallet
  /// knows better ([`WalletData::refuse`]).
  fn note_refused(&self, hash: &str) -> bool {
    let at = crate::state::now();
    let noted = self.with(|w| {
      if !w.data.refuse(hash, at) {
        return Ok(false);
      }
      if w.background_mode {
        // The main wallet's own record hears of it when it is back in memory.
        w.for_main.refused.push((hash.to_owned(), at));
      } else {
        // Until it is saved, the file has it as unanswered.
        let _ = w.store();
      }
      Ok(true)
    });
    noted.unwrap_or(true)
  }

  /// Forget the record of a send that never went out ([`Self::commit`]).
  fn forget_unsent(&self, hash: &str) {
    let _ = self.with(|w| {
      w.data.sent.remove(hash);
      if w.background_mode {
        // The main wallet's own record goes when it is back in memory.
        w.for_main.unsent.push(hash.to_owned());
      } else {
        let _ = w.store();
      }
      Ok(())
    });
  }
}

/// How often a send is handed over before the user hears that it did not work.
const SEND_ATTEMPTS: usize = 2;
/// How long to leave the network to recover in between.
const SEND_AGAIN_AFTER: Duration = Duration::from_millis(if cfg!(test) { 20 } else { 2_000 });
/// How long a server has to answer. The user watches this.
const SEND_TIMEOUT: Duration = Duration::from_secs(if cfg!(test) { 1 } else { 60 });

/// How handing a send to a server ended. A value of its own all the way to the
/// app, and never read out of an error's words: a lost answer whose error said
/// "no route to host" was shown as never sent, and one that is never sent is
/// paid again.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Outcome {
  /// The server has it, by its word.
  Taken,
  /// The server refused the only attempt, and says why. The next send spends one
  /// of its inputs, so paying again pays once, whatever the server did with it.
  Refused(String),
  /// Nothing went out: there was no connection, or the wallet was locked or
  /// closed, or could not be saved.
  NotSent(String),
  /// It went out and no answer came back: it may be in the network or not.
  Unknown,
}

impl Outcome {
  /// The word the Dart layer acts on.
  pub fn word(&self) -> &'static str {
    match self {
      Outcome::Taken => "taken",
      Outcome::Refused(_) => "refused",
      Outcome::NotSent(_) => "not_sent",
      Outcome::Unknown => "unknown",
    }
  }

  /// For the log, and a refusal's reason for the user.
  pub fn message(&self) -> &str {
    match self {
      Outcome::Taken => "",
      Outcome::Refused(reason) | Outcome::NotSent(reason) => reason,
      Outcome::Unknown => {
        "the broadcast was not confirmed, so the transaction may or may not be in the network"
      }
    }
  }
}

/// One attempt. `went_out`: an earlier one may have arrived.
async fn submit(conn: Connection, tx: &Transaction, went_out: bool) -> Outcome {
  // An error is the transport's. All it can say for certain is that there was
  // no connection to send it on.
  let failed = |e: Error| {
    if e.kind == ErrorKind::NotConnected {
      Outcome::NotSent(e.message)
    } else {
      Outcome::Unknown
    }
  };
  match conn {
    Connection::Node(daemon) => match daemon.publish_transaction(tx).await {
      Ok(()) => Outcome::Taken,
      Err(PublishTransactionError::TransactionRejected(reason)) => Outcome::Refused(reason),
      Err(PublishTransactionError::InterfaceError(e)) => failed(Error::from(e)),
    },
    Connection::Lws(client) => match client.api.submit(&hex::encode(tx.serialize())).await {
      Ok(Submitted::Accepted) => Outcome::Taken,
      Ok(Submitted::Held) if went_out => Outcome::Taken,
      Ok(Submitted::Rejected(reason)) => Outcome::Refused(reason),
      Ok(Submitted::Held | Submitted::Unknown(_)) => Outcome::Unknown,
      Err(e) => failed(Error::from(e)),
    },
  }
}

/// The transaction recorded for `sent`, if it is that one: with its hash, and
/// spending what it was recorded as spending.
fn signed_tx(sent: &SentTx) -> Result<Transaction> {
  let not_it = || Error::msg("the recorded transaction is not the one that was sent");
  let mut rest = sent.signed.as_slice();
  let tx = Transaction::<NotPruned>::read(&mut rest).map_err(|_| not_it())?;
  let spends: Vec<String> = tx
    .prefix()
    .inputs
    .iter()
    .filter_map(|input| match input {
      Input::ToKey { key_image, .. } => Some(hex::encode(key_image.to_bytes())),
      Input::Gen(_) => None,
    })
    .collect();
  let same = |a: &[String], b: &[String]| {
    a.iter().collect::<BTreeSet<_>>() == b.iter().collect::<BTreeSet<_>>()
  };
  if rest.is_empty() && hex::encode(tx.hash()) == sent.hash && same(&spends, &sent.key_images) {
    Ok(tx)
  } else {
    Err(not_it())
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
