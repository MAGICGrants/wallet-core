//! The request dispatcher behind the C entry point.
//!
//! Requests are `{"method": ..., "params": {...}}` and answers `{"ok": value}`
//! or `{"err": message, "kind": word}` ([`ErrorKind::word`]). Methods mirror the `MoneroBackend` seam in
//! wallet_monero one to one, so `MoneroWallet` runs unchanged on top; `seed.*`
//! is wallet_domain's `MoneroSeedCodec`, which needs no wallet. Handles
//! are plain integers: 1 and 2 for the light-wallet and node "managers"
//! (kept only because the seam has them), and counters for wallets and
//! pending transactions.
//!
//! This module only converts between JSON and the wallet's own methods
//! (`wallet.rs`), and keeps the handle registry.

use std::{
  collections::HashMap,
  ffi::CString,
  path::{Path, PathBuf},
  sync::{
    atomic::{AtomicU64, Ordering},
    Arc, LazyLock, Mutex,
  },
};

use serde_json::{json, Value};
use zeroize::Zeroizing;

use monero_wallet::address::MoneroAddress;

use crate::{
  error::{Error, ErrorKind, Result},
  file::Lock,
  files::{self, Found},
  http,
  keys::network_from,
  migrate,
  secret::{self, Wiped},
  seed,
  send::BuiltTx,
  state::Mode,
  wallet::{NewWallet, Outcome, Wallet, WalletCell},
};

const MANAGER_LWS: u64 = 1;
const MANAGER_NODE: u64 = 2;

pub static RUNTIME: LazyLock<tokio::runtime::Runtime> = LazyLock::new(|| {
  tokio::runtime::Builder::new_multi_thread()
    .worker_threads(2)
    .thread_name("monero-oxide")
    .enable_all()
    .build()
    .expect("tokio runtime")
});

/// A built transaction, from `wallet.create_tx` until its wallet closes.
struct Pending {
  wallet: Arc<WalletCell>,
  built: Option<BuiltTx>,
  error: String,
  /// Why it was not built, as the word the app acts on; empty if it was.
  kind: &'static str,
  committed: bool,
  /// A commit is under way: the transaction may be going out. Closing the
  /// wallet leaves the handle registered until it ends, so the app can still
  /// read why (`tx.error`); the commit drops the
  /// transaction itself, with its key, once it is over.
  committing: bool,
}

#[derive(Default)]
struct Registry {
  wallets: HashMap<u64, Arc<WalletCell>>,
  pending: HashMap<u64, Arc<Mutex<Pending>>>,
}

static REGISTRY: LazyLock<Mutex<Registry>> = LazyLock::new(Default::default);
static NEXT_ID: AtomicU64 = AtomicU64::new(1000);

fn registry() -> std::sync::MutexGuard<'static, Registry> {
  REGISTRY.lock().unwrap_or_else(|p| p.into_inner())
}

// ----- Parameters -----

/// A JSON number or a numeric string (the Dart side sends amounts as
/// strings) as a `u64`.
fn json_u64(value: &Value) -> Option<u64> {
  match value {
    Value::String(s) => s.parse().ok(),
    Value::Number(n) => n.as_u64(),
    _ => None,
  }
}

fn invalid(key: &str) -> Error {
  Error::msg(format!("missing or invalid parameter {key}"))
}

fn p_str<'a>(params: &'a Value, key: &str) -> Result<&'a str> {
  params.get(key).and_then(Value::as_str).ok_or_else(|| invalid(key))
}

fn p_u64(params: &Value, key: &str) -> Result<u64> {
  params.get(key).and_then(json_u64).ok_or_else(|| invalid(key))
}

fn p_u32(params: &Value, key: &str) -> Result<u32> {
  u32::try_from(p_u64(params, key)?).map_err(|_| invalid(key))
}

fn p_i64(params: &Value, key: &str) -> Result<i64> {
  params.get(key).and_then(Value::as_i64).ok_or_else(|| invalid(key))
}

fn p_bool(params: &Value, key: &str) -> Result<bool> {
  params.get(key).and_then(Value::as_bool).ok_or_else(|| invalid(key))
}

fn p_secret(params: &Value, key: &str) -> Result<Zeroizing<String>> {
  p_str(params, key).map(|s| Zeroizing::new(s.to_owned()))
}

fn p_path(params: &Value) -> Result<PathBuf> {
  p_str(params, "path").map(PathBuf::from)
}

fn destinations(params: &Value) -> Result<Vec<(String, u64)>> {
  let addresses =
    params.get("destinations").and_then(Value::as_array).ok_or_else(|| invalid("destinations"))?;
  let amounts =
    params.get("amounts").and_then(Value::as_array).ok_or_else(|| invalid("amounts"))?;
  if addresses.len() != amounts.len() || addresses.is_empty() {
    return Err(Error::msg("destinations and amounts differ in length"));
  }
  addresses
    .iter()
    .zip(amounts)
    .map(|(a, v)| {
      Ok((
        a.as_str().ok_or_else(|| Error::msg("destination is not a string"))?.to_owned(),
        json_u64(v).ok_or_else(|| Error::msg("amount is not an integer"))?,
      ))
    })
    .collect()
}

// ----- Handles -----

fn wallet(params: &Value) -> Result<Arc<WalletCell>> {
  let id = p_u64(params, "wallet")?;
  registry().wallets.get(&id).cloned().ok_or_else(|| Error::msg("unknown wallet handle"))
}

fn mode_of(params: &Value) -> Result<Mode> {
  match p_u64(params, "manager")? {
    MANAGER_LWS => Ok(Mode::Lws),
    MANAGER_NODE => Ok(Mode::Node),
    _ => Err(Error::msg("unknown manager handle")),
  }
}

/// Register an opened or created wallet, always returning a handle; a failure
/// is left in the handle's error string, as wallet2's manager does.
fn register(result: Result<Box<Wallet>>) -> Value {
  let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
  let cell = WalletCell::new(result);
  cell.set_id(id);
  registry().wallets.insert(id, cell);
  json!(id)
}

/// Open or create the wallet at `path` with `make`, which takes its lock
/// ([`Lock`]). Another process holding it is refused. A
/// wallet this process itself still has open at `path` is closed first, not
/// saved, and `make` tried once more: on Android the app's isolate can be
/// destroyed with its wallet open while the process lives on, and what it
/// left would otherwise keep the app out of its own wallet until the process
/// ended. `MoneroWallet` closes those it knows of the same way
/// (`closeOrphanedMoneroWallets`); this covers the ones its list missed.
fn holding<T>(path: &Path, unattended: bool, make: impl Fn() -> Result<T>) -> Result<T> {
  match make() {
    Err(e) if e.kind == ErrorKind::AlreadyOpen && close_open_at(path, unattended) => make(),
    result => result,
  }
}

/// Close, without saving, every wallet this process has open at `path`, the
/// wallet itself or (`unattended`) its background copy opened on its own;
/// whether there was one.
fn close_open_at(path: &Path, unattended: bool) -> bool {
  let open: Vec<(u64, Arc<WalletCell>)> =
    registry().wallets.iter().map(|(id, cell)| (*id, cell.clone())).collect();
  let mut closed = false;
  for (id, cell) in open {
    let same = |w: &mut Wallet| Ok(w.path == path && w.is_unattended_copy() == unattended);
    if cell.with(same).unwrap_or(false) {
      closed |= close(id, false);
    }
  }
  closed
}

/// Close a wallet handle: save if asked, drop the transactions built from it
/// (they hold the cell and their transaction keys), then the wallet itself,
/// so nothing secret outlives the close. Whether the save succeeded.
///
/// A transaction being committed is not waited for: its record was saved
/// before it went out ([`WalletCell::commit`]). Its handle stays until the
/// commit ends, so the app learns how it ended rather than "unknown
/// transaction handle"; the commit then drops what it built.
fn close(id: u64, store: bool) -> bool {
  let Some(cell) = registry().wallets.remove(&id) else { return false };
  cell.pause_refresh();
  let stored = !store || cell.with(|w| w.store()).is_ok();
  registry().pending.retain(|_, p| {
    let p = p.lock().unwrap_or_else(|p| p.into_inner());
    p.committing || !Arc::ptr_eq(&p.wallet, &cell)
  });
  cell.close();
  stored
}

/// Register what `wallet.create_tx` built from `w` under a new transaction
/// handle. A wallet closed while it was being built has already dropped its
/// transactions; this one, signed and holding its key, is not kept either:
/// the handle says so in its error. Checked under the registry's lock, which
/// `close` takes to unregister the wallet before it drops them.
pub(crate) fn file_built(w: Arc<WalletCell>, built: Result<BuiltTx>) -> u64 {
  let (built, error, kind) = match built {
    Ok(b) => (Some(b), String::new(), ""),
    Err(e) => (None, e.message, e.kind.word()),
  };
  let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
  let mut registry = registry();
  let open = registry.wallets.values().any(|cell| Arc::ptr_eq(cell, &w));
  let (built, error) =
    if open { (built, error) } else { (None, "the wallet was closed".to_owned()) };
  let pending = Pending { wallet: w, built, error, kind, committed: false, committing: false };
  registry.pending.insert(id, Arc::new(Mutex::new(pending)));
  id
}

fn pending(params: &Value) -> Result<Arc<Mutex<Pending>>> {
  let id = p_u64(params, "tx")?;
  registry().pending.get(&id).cloned().ok_or_else(|| Error::msg("unknown transaction handle"))
}

fn with_pending<T>(params: &Value, f: impl FnOnce(&Pending) -> T) -> Result<T> {
  let pending = pending(params)?;
  let guard = pending.lock().unwrap_or_else(|p| p.into_inner());
  Ok(f(&guard))
}

// ----- Dispatch -----

pub fn dispatch(method: &str, params: &Value) -> Result<Value> {
  match method.split_once('.') {
    Some(("manager" | "address", _)) => manager_call(method, params),
    Some(("wallet", name)) => wallet_call(method, name, params),
    Some(("tx", name)) => tx_call(method, name, params),
    Some(("seed", _)) => seed_call(method, params),
    _ => Err(unknown_method(method)),
  }
}

fn unknown_method(method: &str) -> Error {
  Error::msg(format!("unknown method {method}"))
}

/// A phrase or a key as an answer: moved in, to be wiped with it.
fn phrase(mut phrase: Zeroizing<String>) -> Value {
  Value::String(core::mem::take(&mut *phrase))
}

fn seed_call(method: &str, params: &Value) -> Result<Value> {
  match method {
    "seed.new_polyseed" => Ok(phrase(seed::polyseed_phrase(&seed::new_polyseed()))),
    // Null for a phrase that is not a Polyseed: an answer, not an error.
    "seed.decode_polyseed" => Ok(match seed::decode_polyseed(p_str(params, "phrase")?, "") {
      Ok(seed) => {
        json!({ "phrase": phrase(seed::polyseed_phrase(&seed)), "birthday": seed.birthday() })
      }
      Err(_) => Value::Null,
    }),
    // For the app to ask before it changes anything on the disk.
    "seed.is_legacy" => Ok(json!(seed::decode_legacy(p_str(params, "phrase")?, "").is_ok())),
    "seed.legacy_phrase" => {
      let mut spend = Zeroizing::new([0; 32]);
      hex::decode_to_slice(p_str(params, "spend_key")?, spend.as_mut_slice())
        .map_err(|_| invalid("spend_key"))?;
      seed::legacy_phrase(spend, "English", "").map(phrase)
    }
    _ => Err(unknown_method(method)),
  }
}

fn manager_call(method: &str, params: &Value) -> Result<Value> {
  match method {
    "manager.get" => match p_str(params, "kind")? {
      "node" => Ok(json!(MANAGER_NODE)),
      "lws" => Ok(json!(MANAGER_LWS)),
      kind => Err(Error::msg(format!("unknown manager kind {kind}"))),
    },
    "manager.wallet_probe" => Ok(json!(match files::probe(&p_path(params)?)? {
      Found::Nothing => "none",
      Found::Current => "current",
      Found::Legacy => "legacy",
    })),
    "manager.delete_wallet" => held(&p_path(params)?, files::delete),
    "manager.set_aside" => held(&p_path(params)?, files::set_aside),
    // Errors belong to wallet handles (`wallet.error`); a manager has none.
    "manager.error" => Ok(json!("")),
    "manager.height" => {
      let wallets: Vec<_> = registry().wallets.values().cloned().collect();
      let heights = wallets.iter().filter_map(|w| w.with(|w| Ok(w.daemon_height)).ok());
      Ok(json!(heights.max().unwrap_or(0)))
    }
    "address.valid" => {
      let network = network_from(p_i64(params, "network")?)?;
      Ok(json!(MoneroAddress::from_str(network, p_str(params, "address")?).is_ok()))
    }
    _ => Err(unknown_method(method)),
  }
}

/// Do `work` to the files of the wallet at `path`, holding it: a wallet this
/// process has open there is closed first, not saved, and one another process
/// has open is refused.
fn held(path: &Path, work: impl Fn(&Path) -> Result<()>) -> Result<Value> {
  close_open_at(path, false);
  close_open_at(path, true);
  let _copy = Lock::acquire(&files::background_lock_path(path))?;
  let _lock = Lock::acquire(&files::lock_path(path))?;
  work(path).map(|()| Value::Null)
}

/// An amount as the Dart side reads them, or null.
fn amount(value: Option<u64>) -> Value {
  value.map_or(Value::Null, |n| json!(n.to_string()))
}

/// What `key` holds, read with `read`; `None` for null or nothing.
fn optional<'a, T>(
  params: &'a Value,
  key: &str,
  read: impl FnOnce(&'a Value) -> Option<T>,
) -> Result<Option<T>> {
  match params.get(key).filter(|value| !value.is_null()) {
    Some(value) => read(value).map(Some).ok_or_else(|| invalid(key)),
    None => Ok(None),
  }
}

/// The list `key` holds; an empty one for null or nothing.
fn rows<'a>(params: &'a Value, key: &str) -> Result<&'a [Value]> {
  match params.get(key) {
    None | Some(Value::Null) => Ok(&[]),
    Some(Value::Array(items)) => Ok(items),
    Some(_) => Err(invalid(key)),
  }
}

/// `wallet.migrate`'s parameters.
fn migration_request(params: &Value) -> Result<migrate::Request> {
  let seed = match params.get("seed").filter(|seed| !seed.is_null()) {
    None => None,
    Some(seed) => Some(migrate::StoredSeed {
      kind: match p_str(seed, "kind")? {
        "polyseed" => migrate::StoredKind::Polyseed,
        "legacy" => migrate::StoredKind::Legacy,
        "bip39" => migrate::StoredKind::Bip39,
        _ => return Err(invalid("kind")),
      },
      phrase: p_secret(seed, "phrase")?,
      bip39_root: p_bytes32(seed, "bip39_root")?,
      restore_height: optional(seed, "restore_height", json_u64)?,
    }),
  };
  let known = params.get("known").ok_or_else(|| invalid("known"))?;
  // The app's cache, written by any earlier version: an aid, of which a row or
  // a figure that makes no sense is passed over rather than keep the wallet
  // from moving.
  let old_txs = rows(known, "old_txs")?.iter().filter_map(|row| {
    let hash = row.get(0).and_then(Value::as_str)?;
    // A pending one has no height, or a negative one.
    Some((hash.to_owned(), row.get(1).and_then(json_u64).unwrap_or(0)))
  });
  let sends = rows(known, "sends")?.iter().filter_map(|send| {
    let number = |key: &str| send.get(key).and_then(json_u64).unwrap_or(0);
    let destinations = rows(send, "destinations").ok()?.iter().filter_map(|row| {
      let address = row.get(0).and_then(Value::as_str)?;
      Some((address.to_owned(), row.get(1).and_then(json_u64)?))
    });
    Some(migrate::KnownSend {
      hash: p_str(send, "hash").ok()?.to_owned(),
      tx_key: p_secret(send, "tx_key").unwrap_or_default(),
      destinations: destinations.collect(),
      fee: number("fee"),
      timestamp: number("timestamp"),
    })
  });
  Ok(migrate::Request {
    path: p_path(params)?,
    password: p_secret(params, "password")?,
    network: p_i64(params, "network")?,
    mode: mode_of(params)?,
    seed,
    known: migrate::Known {
      restore_height: known.get("restore_height").and_then(json_u64),
      highest_subaddress: known.get("highest_subaddress").and_then(json_u64),
      old_total: known.get("old_total").and_then(json_u64),
      old_txs: old_txs.collect(),
      sends: sends.collect(),
      app_version: p_str(known, "app_version")?.to_owned(),
    },
  })
}

fn new_wallet(params: &Value) -> Result<NewWallet> {
  Ok(NewWallet {
    path: p_path(params)?,
    password: p_secret(params, "password")?,
    network: network_from(p_i64(params, "network")?)?,
    mode: mode_of(params)?,
    replace: p_bool(params, "replace")?,
  })
}

/// 32 bytes in hex, or `None` for null or nothing.
fn p_bytes32(params: &Value, key: &str) -> Result<Option<Zeroizing<[u8; 32]>>> {
  let Some(text) = params.get(key).filter(|v| !v.is_null()) else { return Ok(None) };
  let mut out = Zeroizing::new([0u8; 32]);
  hex::decode_to_slice(text.as_str().ok_or_else(|| invalid(key))?, out.as_mut())
    .map_err(|_| invalid(key))?;
  Ok(Some(out))
}

fn wallet_call(method: &str, name: &str, params: &Value) -> Result<Value> {
  match name {
    "open" => {
      let (path, mode) = (p_path(params)?, mode_of(params)?);
      Ok(register(holding(&path, false, || {
        Wallet::open(path.clone(), &p_secret(params, "password")?, p_i64(params, "network")?, mode)
      })))
    }
    "open_lws_view_only" => Ok(register(Wallet::lws_view_only(
      p_str(params, "address")?,
      &p_secret(params, "view_key")?,
      p_i64(params, "network")?,
    ))),
    "open_background" => {
      let path = p_path(params)?;
      Ok(register(holding(&path, true, || {
        let key = p_secret(params, "key")?;
        Wallet::open_background(path.clone(), &key, p_i64(params, "network")?)
      })))
    }
    "restore_legacy" => Ok(register(holding(&p_path(params)?, false, || {
      Wallet::restore_legacy(
        new_wallet(params)?,
        &p_secret(params, "mnemonic")?,
        &p_secret(params, "offset")?,
        p_u64(params, "restore_height")?,
        p_bytes32(params, "bip39_root")?,
      )
    }))),
    "restore_polyseed" => Ok(register(holding(&p_path(params)?, false, || {
      let restore =
        if p_bool(params, "new_wallet")? { None } else { Some(p_u64(params, "restore_height")?) };
      Wallet::restore_polyseed(
        new_wallet(params)?,
        &p_secret(params, "mnemonic")?,
        &p_secret(params, "offset")?,
        restore,
      )
    }))),
    "close" => Ok(json!(close(p_u64(params, "wallet")?, p_bool(params, "store")?))),
    "migrate" => {
      let request = migration_request(params)?;
      close_open_at(&request.path, false);
      close_open_at(&request.path, true);
      let report = migrate::migrate(&request)?;
      Ok(json!({
        // Dart takes a report without it for a wallet that has not moved.
        "done": true,
        "old_total": amount(report.old_total),
        "new_total": amount(report.new_total),
        "matched": report.matched,
        "scan_used": report.scan_used,
        "not_sent": report.not_sent.to_string(),
        "other_accounts": report.other_accounts.to_string(),
        "unused_files": report.unused_files,
      }))
    }
    "setup_background_sync"
    | "background_sync_type"
    | "background_key"
    | "is_background_wallet"
    | "start_background_sync"
    | "stop_background_sync" => background_call(method, name, params),
    "create_tx" => {
      let w = wallet(params)?;
      let dest = destinations(params)?;
      let sweep = p_bool(params, "sweep_all")?;
      let priority = p_u32(params, "priority")?;
      let built = RUNTIME.block_on(w.build(dest, sweep, priority));
      Ok(json!(file_built(w, built)))
    }
    _ => wallet_method(method, name, params),
  }
}

/// Methods on one open wallet.
fn wallet_method(method: &str, name: &str, params: &Value) -> Result<Value> {
  // Looked up per method, so an unknown method is reported as one.
  let w = || wallet(params);
  match name {
    "error" => Ok(json!(w()?.error())),
    "error_kind" => Ok(json!(w()?.error_kind())),
    "migration" => w()?.with(|w| {
      let Some(m) = &w.data.migration else { return Ok(Value::Null) };
      Ok(json!({
        "old_total": amount(m.old_total),
        "matched": w.data.matches_old_total(),
        "accepted": m.accepted,
        "time": m.time,
        "unused_files": m.unused_files,
        "not_sent": w.data.not_sent().to_string(),
        "other_accounts": m.other_accounts.to_string(),
      }))
    }),
    "accept_migration" => {
      let w = w()?;
      w.track(w.with(|w| w.accept_migration())).map(|()| Value::Null)
    }
    "tidy_legacy" => {
      let (version, at_once) = (p_str(params, "app_version")?, p_bool(params, "now")?);
      w()?.with(|w| Ok(json!(w.tidy_legacy(version, crate::state::now(), at_once)?)))
    }
    "open_notes" => {
      w()?.with(|w| Ok(json!(w.notes.iter().map(|note| note.word()).collect::<Vec<_>>())))
    }
    "status" => Ok(json!(if w()?.error().is_empty() { 0 } else { 1 })),
    "init" => {
      let w = w()?;
      let r = w.init(
        p_str(params, "daemon_address")?,
        p_str(params, "proxy_address")?,
        p_bool(params, "light_wallet")?,
      );
      w.track(r).map(|_| json!(null))
    }
    "connect" => {
      let w = w()?;
      let r = RUNTIME.block_on(w.connect());
      Ok(json!(crate::wallet::up(&w.track(r))))
    }
    "connected" => w()?.with(|w| Ok(json!(if w.connected { 1 } else { 0 }))),
    "synchronized" => w()?.with(|w| Ok(json!(w.synchronized()))),
    "height" => w()?.with(|w| Ok(json!(w.data.synced_height))),
    "daemon_height" => w()?.with(|w| Ok(json!(w.daemon_height))),
    "stats" => w()?.with(|w| {
      Ok(json!({
        "synchronized": w.synchronized(),
        "height": w.data.synced_height,
        "balance": w.data.balance().to_string(),
        "unlocked": w.unlocked_balance().to_string(),
        "not_sent": w.data.not_sent().to_string(),
      }))
    }),
    "balance" => w()?.with(|w| Ok(json!(w.data.balance().to_string()))),
    "unlocked_balance" => w()?.with(|w| Ok(json!(w.unlocked_balance().to_string()))),
    "refresh" => Ok(json!(crate::wallet::up(&RUNTIME.block_on(w()?.sync_once())))),
    "start_refresh" => {
      w()?.start_refresh(&RUNTIME);
      Ok(json!(null))
    }
    "pause_refresh" => {
      w()?.pause_refresh();
      Ok(json!(null))
    }
    "set_refresh_interval" => {
      w()?.set_refresh_interval(p_u64(params, "millis")?);
      Ok(json!(null))
    }
    "store" => {
      let w = w()?;
      Ok(json!(w.track(w.checkpoint()).is_ok()))
    }
    "set_password" => {
      let (w, password) = (w()?, p_secret(params, "password")?);
      Ok(json!(w.track(w.with(|w| w.set_password(&password))).is_ok()))
    }
    "cache_attribute" => {
      let key = p_str(params, "key")?;
      w()?.with(|w| Ok(json!(w.data.attributes.get(key).cloned().unwrap_or_default())))
    }
    "set_cache_attribute" => {
      let (key, value) = (p_str(params, "key")?.to_owned(), p_str(params, "value")?.to_owned());
      w()?.with(|w| {
        w.data.attributes.insert(key, value);
        Ok(json!(true))
      })
    }
    "address" => {
      let (account, index) = (p_u32(params, "account")?, p_u32(params, "index")?);
      w()?.with(|w| Ok(json!(w.address(account, index)?)))
    }
    "paid_address" => {
      let (account, index) = (p_u32(params, "account")?, p_u32(params, "index")?);
      w()?.with(|w| Ok(json!(w.paid_address(account, index)?)))
    }
    "seed" => {
      let offset = p_secret(params, "offset")?;
      w()?.with(|w| Ok(Value::String(core::mem::take(&mut *w.legacy_seed(&offset)?))))
    }
    "polyseed" => {
      let passphrase = p_secret(params, "passphrase")?;
      w()?.with(|w| Ok(Value::String(core::mem::take(&mut *w.polyseed(&passphrase)?))))
    }
    // Moved into the answer, not copied (`json!` serializes a copy and drops
    // the original unwiped); the answer is wiped once written.
    "secret_view_key" => w()?.with(|w| Ok(Value::String(w.keys.secret_view_hex()))),
    "secret_spend_key" => {
      w()?.with(|w| Ok(Value::String(core::mem::take(&mut *w.keys.secret_spend_hex()))))
    }
    "public_view_key" => w()?.with(|w| Ok(json!(w.keys.public_view_hex()))),
    "public_spend_key" => w()?.with(|w| Ok(json!(w.keys.public_spend_hex()))),
    "restore_height" => w()?.with(|w| Ok(json!(w.data.restore_height.unwrap_or(0)))),
    "set_restore_height" => {
      let height = p_u64(params, "height")?;
      w()?.with(|w| {
        w.data.set_restore_height(height);
        Ok(json!(null))
      })
    }
    "set_ca_file" => match http::read_ca_bundle(p_str(params, "path")?)? {
      Some(pem) => w()?.with(|w| {
        w.set_ca_bundle(pem);
        Ok(json!(true))
      }),
      None => Ok(json!(false)),
    },
    "estimate_fee" => {
      let dest = destinations(params)?;
      let priority = p_u32(params, "priority")?;
      // An error carries its reason to the Dart side, which treats the fee
      // as unavailable.
      Ok(json!(RUNTIME.block_on(w()?.estimate_fee(dest, priority))?.to_string()))
    }
    "history" => {
      let with_keys = p_bool(params, "with_tx_keys")?;
      w()?.with(|w| Ok(w.history(with_keys)))
    }
    "told_of_refused" => w()?.with(|w| w.told_of_refused()).map(|()| Value::Null),
    "lacks" => Ok(json!(RUNTIME.block_on(w()?.lacks(p_str(params, "txid")?))?)),
    "resend" => Ok(json!(RUNTIME.block_on(w()?.resend(p_str(params, "txid")?))?.word())),
    "tx_key" => {
      let txid = p_str(params, "txid")?;
      w()?.with(|w| {
        Ok(Value::String(
          w.data.sent.get(txid).map(|s| s.tx_key.as_str().to_owned()).unwrap_or_default(),
        ))
      })
    }
    _ => Err(unknown_method(method)),
  }
}

/// Background sync (node mode; see background.rs).
fn background_call(method: &str, name: &str, params: &Value) -> Result<Value> {
  let w = || wallet(params);
  match name {
    "setup_background_sync" => {
      let kind = u8::try_from(p_u64(params, "type")?)
        .map_err(|_| Error::msg("invalid background sync type"))?;
      let wallet_password = p_secret(params, "wallet_password")?;
      let w = w()?;
      let key = w.track(w.with(|w| w.setup_background_sync(kind, &wallet_password)))?;
      Ok(key.map_or(Value::Null, phrase))
    }
    "background_key" => w()?.with(|w| Ok(w.background_key().map_or(Value::Null, phrase))),
    "background_sync_type" => w()?.with(|w| Ok(json!(w.background_sync_type()))),
    "is_background_wallet" => w()?.with(|w| Ok(json!(w.data.is_background))),
    "start_background_sync" => {
      let w = w()?;
      Ok(json!(w.track(w.with(|w| w.start_background_mode())).is_ok()))
    }
    "stop_background_sync" => {
      let (w, password) = (w()?, p_secret(params, "password")?);
      Ok(json!(w.track(w.with(|w| w.stop_background_mode(&password))).is_ok()))
    }
    _ => Err(unknown_method(method)),
  }
}

/// Transactions built by `wallet.create_tx`.
fn tx_call(method: &str, name: &str, params: &Value) -> Result<Value> {
  match name {
    "amount" => {
      with_pending(params, |p| json!(p.built.as_ref().map_or(0, |b| b.amount).to_string()))
    }
    "fee" => with_pending(params, |p| json!(p.built.as_ref().map_or(0, |b| b.fee).to_string())),
    "error" => with_pending(params, |p| json!(p.error)),
    "error_kind" => with_pending(params, |p| json!(p.kind)),
    "ids" => with_pending(params, |p| {
      json!(p.built.as_ref().map(|b| vec![hex::encode(b.hash)]).unwrap_or_default())
    }),
    "commit" => commit(params),
    _ => Err(unknown_method(method)),
  }
}

/// Publish a built transaction, and answer how it ended (the word of an
/// [`Outcome`]). A second commit after a success is a no-op; after a failure
/// the transaction stays built, for a retry, and its error stays until one
/// succeeds.
///
/// The handle is marked as committing in the same step that finds it (under
/// the registry's lock, which `close` holds while it drops transactions), so
/// a close can never drop it from under a commit.
fn commit(params: &Value) -> Result<Value> {
  let id = p_u64(params, "tx")?;
  let (pending, cell, built) = {
    let registry = registry();
    let pending =
      registry.pending.get(&id).cloned().ok_or_else(|| Error::msg("unknown transaction handle"))?;
    let mut guard = pending.lock().unwrap_or_else(|p| p.into_inner());
    if guard.committed {
      return Ok(json!(Outcome::Taken.word()));
    }
    // This call sends nothing; what became of the transaction is not known
    // here. Already going out from another call:
    if guard.committing {
      return Ok(json!(Outcome::Unknown.word()));
    }
    // Dropped with its wallet, after an earlier commit:
    let Some(built) = guard.built.take() else { return Ok(json!(Outcome::Unknown.word())) };
    guard.committing = true;
    let cell = guard.wallet.clone();
    drop(guard);
    (pending, cell, built)
  };
  let outcome = RUNTIME.block_on(cell.commit(&built));
  // A wallet closed meanwhile: the handle stays, so the app can still read
  // how this ended, but the transaction, with its key, goes now.
  let closed = !registry().wallets.values().any(|w| Arc::ptr_eq(w, &cell));
  let mut guard = pending.lock().unwrap_or_else(|p| p.into_inner());
  guard.committing = false;
  guard.built = if closed { None } else { Some(built) };
  guard.committed = outcome == Outcome::Taken;
  guard.error = match &outcome {
    Outcome::Refused(reason) => format!("transaction rejected: {reason}"),
    outcome => outcome.message().to_owned(),
  };
  Ok(json!(outcome.word()))
}

/// The methods that handle the spend key, a seed, a password or a file key,
/// or put a wallet together ([`Wallet::assemble`]). Each runs on a thread of its
/// own, whose stack is wiped before it exits ([`secret::on_clean_thread`]).
fn handles_secrets(method: &str) -> bool {
  matches!(
    method,
    "seed.new_polyseed"
      | "seed.decode_polyseed"
      | "seed.is_legacy"
      | "seed.legacy_phrase"
      | "wallet.open"
      | "wallet.open_background"
      | "wallet.migrate"
      | "wallet.open_lws_view_only"
      | "wallet.background_key"
      | "wallet.restore_legacy"
      | "wallet.restore_polyseed"
      | "wallet.set_password"
      | "wallet.seed"
      | "wallet.polyseed"
      | "wallet.secret_spend_key"
      | "wallet.estimate_fee"
      | "wallet.create_tx"
      | "wallet.setup_background_sync"
      | "wallet.start_background_sync"
      | "wallet.stop_background_sync"
  )
}

/// A request in, an answer out, both JSON; the answer as a C string.
///
/// Nothing here copies a password, seed or key it does not wipe: the
/// parameters are taken out of the request, not cloned, and both are wiped
/// once answered ([`Wiped`]); the answer is built by moving values in, and
/// written once into a buffer of its exact size, NUL included
/// ([`secret::to_json`]), which `moxw_free` wipes.
pub fn handle_c(request: &str) -> CString {
  let mut parsed = Wiped::default();
  let method = (|| {
    parsed.0 = serde_json::from_str(request)?;
    let method = parsed.0.get("method").and_then(Value::as_str);
    Ok(method.ok_or_else(|| Error::msg("missing method"))?.to_owned())
  })();
  let method = match method {
    Ok(method) => method,
    Err(e) => return answer(Err(e)),
  };
  let params = Wiped(parsed.0.get_mut("params").map(Value::take).unwrap_or(Value::Null));
  if handles_secrets(&method) {
    secret::on_clean_thread(|| answer(dispatch(&method, &params.0)))
  } else {
    answer(dispatch(&method, &params.0))
  }
}

/// `{"ok": value}` or `{"err": message}`, as a C string.
fn answer(result: Result<Value>) -> CString {
  let mut map = serde_json::Map::new();
  match result {
    Ok(value) => map.insert("ok".to_owned(), value),
    Err(e) => {
      map.insert("kind".to_owned(), json!(e.kind.word()));
      map.insert("err".to_owned(), Value::String(e.message))
    }
  };
  let answer = Wiped(Value::Object(map));
  // A `Value` always serializes; the JSON encoder escapes NUL, so the only
  // one is the last.
  let mut json = secret::to_json(&answer.0, 1).expect("a JSON value serializes");
  json.push(0);
  CString::from_vec_with_nul(core::mem::take(&mut *json))
    .unwrap_or_else(|_| CString::new(r#"{"err":"answer contained NUL"}"#).expect("no NUL"))
}

/// [`handle_c`], for Rust callers (tests and tools).
pub fn handle(request: &str) -> String {
  handle_c(request).into_string().expect("JSON is UTF-8")
}

/// Register a wallet and a transaction built from it, as `wallet.open` and
/// `wallet.create_tx` would: `(wallet handle, transaction handle)`.
#[cfg(test)]
pub(crate) fn register_built(cell: Arc<WalletCell>, built: BuiltTx) -> (u64, u64) {
  let wallet = NEXT_ID.fetch_add(1, Ordering::Relaxed);
  let tx = NEXT_ID.fetch_add(1, Ordering::Relaxed);
  let mut registry = registry();
  registry.wallets.insert(wallet, cell.clone());
  let pending = Pending {
    wallet: cell,
    built: Some(built),
    error: String::new(),
    kind: "",
    committed: false,
    committing: false,
  };
  registry.pending.insert(tx, Arc::new(Mutex::new(pending)));
  (wallet, tx)
}

#[cfg(test)]
mod tests {
  use super::*;

  /// Every method the Dart backend calls, read from its source.
  fn dart_methods() -> Vec<String> {
    let source = concat!(
      include_str!("../../lib/src/oxide_monero_backend.dart"),
      include_str!("../../lib/src/oxide_seed_codec.dart")
    );
    let mut methods: Vec<String> = source
      .split('\'')
      .filter(|s| {
        s.split_once('.').is_some_and(|(group, name)| {
          matches!(group, "manager" | "address" | "wallet" | "tx" | "seed")
            && !name.is_empty()
            && name.chars().all(|c| c.is_ascii_lowercase() || c == '_')
        })
      })
      .map(str::to_owned)
      .collect();
    methods.sort();
    methods.dedup();
    methods
  }

  #[test]
  fn every_method_the_dart_side_calls_exists() {
    let methods = dart_methods();
    assert!(methods.len() > 40, "{methods:?}");
    for method in methods {
      // Empty parameters: whatever fails, it must not be the method.
      if let Err(e) = dispatch(&method, &json!({})) {
        assert!(!e.message.starts_with("unknown method"), "{method}: {}", e.message);
      }
    }
    assert!(dispatch("wallet.nonsense", &json!({}))
      .is_err_and(|e| e.message.starts_with("unknown method")));
  }

  /// How far the Dart side hands out subaddresses, and follows payments to
  /// them, is as far as they are named and scanned for here.
  #[test]
  fn the_dart_side_knows_the_same_subaddress_limits() {
    let source = include_str!("../../../wallet_monero/lib/src/consts.dart");
    let last = crate::state::MAX_SUBADDRESS;
    assert!(source.contains(&format!("maxSubaddressIndex = {last};")));
    let lookahead = crate::node::window_for(0);
    assert!(source.contains(&format!("subaddressLookahead = {lookahead};")));
  }

  fn node_wallet(path: &Path) -> NewWallet {
    use monero_wallet::address::Network;
    crate::test_support::new_wallet(path, "pw", Network::Testnet, Mode::Node)
  }

  fn call(method: &str, params: Value) -> Value {
    let answer: Value =
      serde_json::from_str(&handle(&json!({"method": method, "params": params}).to_string()))
        .unwrap();
    answer.get("ok").cloned().unwrap_or_else(|| panic!("{method}: {answer}"))
  }

  /// A 25-word seed restored the way the Dart side asks, then read back: the
  /// parameter names, handles, and the seed's language all survive the trip.
  #[test]
  fn a_restored_seed_reads_back_in_its_own_language() {
    use monero_seed::{Language, Seed};
    let phrase = Seed::new(&mut rand_core::OsRng, Language::Spanish).to_string();
    let path = crate::test_support::temp_path("oxide-api-test");
    let manager = call("manager.get", json!({"kind": "node"}));
    let wallet = call(
      "wallet.restore_legacy",
      json!({
        "manager": manager, "mnemonic": phrase.as_str(), "offset": "", "restore_height": 1000,
        "password": "pw", "path": path.to_str().unwrap(), "network": 1, "replace": false,
      }),
    );
    assert_eq!(call("wallet.error", json!({"wallet": wallet})), json!(""));
    assert_eq!(call("wallet.seed", json!({"wallet": wallet, "offset": ""})), json!(*phrase));
    assert_eq!(call("wallet.restore_height", json!({"wallet": wallet})), json!(1000));
    let address = call("wallet.address", json!({"wallet": wallet, "account": 0, "index": 7}));
    assert!(address.as_str().is_some_and(|a| a.starts_with('B')), "{address}");
    // An index beyond u32 is refused, not truncated.
    let too_big = handle(
      &json!({"method": "wallet.address", "params": {"wallet": wallet, "account": 0, "index": 1u64 << 32}})
        .to_string(),
    );
    assert!(too_big.contains("invalid parameter index"), "{too_big}");
    assert_eq!(call("wallet.close", json!({"wallet": wallet, "store": false})), json!(true));
    crate::test_support::remove_wallet(&path);
  }

  /// The names the Dart backend reads out of `variable`, from its source.
  fn dart_reads(variable: &str) -> Vec<&'static str> {
    let source = include_str!("../../lib/src/oxide_monero_backend.dart");
    let start = format!("{variable}['");
    source
      .match_indices(&start)
      .map(|(at, _)| source[at + start.len()..].split_once("']").unwrap().0)
      .collect()
  }

  /// An earlier version's wallet moved over the way the Dart side asks. Dart
  /// takes a report that lacks a word for a wallet that has not moved, so all
  /// it reads must be there.
  #[test]
  fn a_wallet_moves_over_as_the_dart_side_asks() {
    use crate::legacy::tests::{wallet2_wallet, PASSWORD};
    let path = crate::test_support::temp_path("oxide-api-test");
    let (old, keys_file, cache_file) = wallet2_wallet(2);
    std::fs::write(crate::file::beside(&path, "_node.keys"), keys_file.file(&old)).unwrap();
    std::fs::write(crate::file::beside(&path, "_node"), cache_file.file(&old)).unwrap();
    let path_text = path.to_str().unwrap();
    let probe = || call("manager.wallet_probe", json!({"path": path_text}));
    assert_eq!(probe(), json!("legacy"));

    let manager = call("manager.get", json!({"kind": "node"}));
    let request = |password: &str| {
      json!({
        "manager": manager, "path": path_text, "password": password, "network": 0, "seed": null,
        "known": {
          "restore_height": 5, "highest_subaddress": null, "old_total": "7",
          "old_txs": [["ab".repeat(32), 9], ["cd".repeat(32), null]],
          "sends": [{
            "hash": "cd".repeat(32), "tx_key": "", "destinations": [["4", "3"]], "fee": "1",
            "timestamp": 1_700_000_000,
          }],
          "app_version": "2.4.0",
        },
      })
    };
    let wrong = json!({"method": "wallet.migrate", "params": request("not it")});
    let wrong: Value = serde_json::from_str(&handle(&wrong.to_string())).unwrap();
    assert_eq!(wrong["kind"], json!("legacy_unreadable"));
    assert_eq!(probe(), json!("legacy"));

    let report = call("wallet.migrate", request(PASSWORD));
    let words = dart_reads("report");
    assert!(words.len() >= 8, "{words:?}");
    for word in words.iter().filter(|word| !matches!(**word, "kind" | "error")) {
      assert!(report.get(word).is_some(), "{word}: {report}");
    }
    assert_eq!(report["done"], json!(true));
    assert_eq!(probe(), json!("current"));

    let wallet = call(
      "wallet.open",
      json!({"manager": manager, "password": PASSWORD, "path": path_text, "network": 0}),
    );
    assert_eq!(call("wallet.error_kind", json!({"wallet": wallet})), json!(""));
    let state = call("wallet.migration", json!({"wallet": wallet}));
    let words = dart_reads("state");
    assert!(words.len() >= 7, "{words:?}");
    for word in words {
      assert!(state.get(word).is_some(), "{word}: {state}");
    }
    call("wallet.close", json!({"wallet": wallet, "store": false}));
    crate::test_support::remove_wallet(&path);
  }

  /// A transaction whose build ends after its wallet closed is not kept: it
  /// is signed and holds its key, and the close has already dropped the
  /// wallet's transactions. It used to be filed anyway and kept until exit.
  #[test]
  fn a_transaction_built_after_its_wallet_closed_is_not_kept() {
    use monero_wallet::transaction::{Timelock, Transaction, TransactionPrefix};
    let keys = crate::test_support::random_keys(monero_wallet::address::Network::Testnet);
    let path = crate::test_support::temp_path("oxide-api-test");
    let w =
      Wallet::create(node_wallet(&path), keys, crate::state::SeedRecord::None, Some(1)).unwrap();
    let cell = WalletCell::new(Ok(w));
    let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
    registry().wallets.insert(id, cell.clone());
    let built = || BuiltTx {
      tx: Transaction::V2 {
        prefix: TransactionPrefix {
          additional_timelock: Timelock::None,
          inputs: vec![],
          outputs: vec![],
          extra: vec![],
        },
        proofs: None,
      },
      hash: [0x5e; 32],
      amount: 1,
      fee: 1,
      change: 0,
      destinations: vec![],
      key_images: vec![],
      inputs: vec![],
      tx_key: Zeroizing::new("ab".repeat(32)),
    };
    let ids = |tx: u64| dispatch("tx.ids", &json!({"tx": tx})).unwrap();

    // One that was not built says why, in the word that the Dart side acts on.
    let word = ErrorKind::RefusedWentOut.word();
    let stopped = file_built(cell.clone(), Err(Error::new(ErrorKind::RefusedWentOut, "why")));
    assert_eq!(dispatch("tx.error_kind", &json!({"tx": stopped})).unwrap(), json!(word));
    assert!(include_str!("../../lib/src/oxide_monero_backend.dart").contains(&format!("'{word}'")));

    // While the wallet is open, kept.
    let kept = file_built(cell.clone(), Ok(built()));
    assert_eq!(ids(kept), json!([hex::encode([0x5e; 32])]));
    assert_eq!(dispatch("tx.error_kind", &json!({"tx": kept})).unwrap(), json!(""));
    assert!(close(id, false));
    // Built from it, finished after the close: not kept, and said why.
    let late = file_built(cell, Ok(built()));
    crate::test_support::remove_wallet(&path);
    assert_eq!(ids(late), json!([]));
    assert_eq!(dispatch("tx.error", &json!({"tx": late})).unwrap(), json!("the wallet was closed"));
    assert!(dispatch("tx.ids", &json!({"tx": kept})).is_err(), "the close dropped the earlier one");
  }

  /// A wallet this process still has open (an isolate was destroyed without
  /// closing it) does not keep the app out: opening it again closes the
  /// earlier handle and takes the file. Only another process is refused.
  #[test]
  fn opening_a_wallet_this_process_left_open_takes_it_over() {
    let path = crate::test_support::temp_path("oxide-api-test");
    let manager = call("manager.get", json!({"kind": "node"}));
    let open = || {
      call(
        "wallet.open",
        json!({
          "manager": manager, "password": "pw", "path": path.to_str().unwrap(), "network": 1,
        }),
      )
    };
    let keys = crate::test_support::random_keys(monero_wallet::address::Network::Testnet);
    drop(
      Wallet::create(node_wallet(&path), keys, crate::state::SeedRecord::None, Some(1)).unwrap(),
    );
    let left_open = open();
    assert_eq!(call("wallet.error", json!({"wallet": left_open})), json!(""));

    let again = open();
    assert_eq!(call("wallet.error", json!({"wallet": again})), json!(""));
    let stale =
      handle(&json!({"method": "wallet.height", "params": {"wallet": left_open}}).to_string());
    assert!(stale.contains("unknown wallet handle"), "{stale}");
    // Held by a wallet outside this process's handles (as another copy of the
    // app would hold it): refused, and nothing here is closed for it.
    assert_eq!(call("wallet.close", json!({"wallet": again, "store": false})), json!(true));
    let elsewhere = Wallet::open(path.clone(), "pw", 1, Mode::Node).unwrap();
    let refused = open();
    let error = call("wallet.error", json!({"wallet": refused}));
    assert!(error.as_str().is_some_and(|e| e.starts_with(crate::file::ALREADY_OPEN)), "{error}");
    drop(elsewhere);
    call("wallet.close", json!({"wallet": refused, "store": false}));
    crate::test_support::remove_wallet(&path);
  }
}
