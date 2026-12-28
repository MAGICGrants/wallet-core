//! Taking over a wallet from the files earlier versions of the app left
//! (wallet2's, LWSF's), once, into this one's.
//!
//! Those files are read ([`crate::legacy`]) and never written to: cut short at
//! any point, the next start finds them as they were, or a whole new wallet
//! ([`files::create`]).
//!
//! Nothing is taken on trust that can be checked. Every source must be of the
//! same keys; one that is not, or does not open, is left alone and named, and
//! never stands in the way of the wallet that does open. What a scan can find
//! again is taken from wallet2's cache only if it adds up, since nothing in
//! that file shows damage; otherwise the scan starts again.

use std::{
  collections::BTreeMap,
  path::{Path, PathBuf},
};

use serde_json::Value;
use zeroize::Zeroizing;

use crate::{
  contents::work_out,
  error::{Error, ErrorKind, Result},
  feed::unlock_height,
  file::{beside, read, Fail, Lock},
  files::{self, fingerprint},
  keys::{network_from, AccountKeys},
  legacy::{self, Legacy, Source, TxKeys},
  seed,
  state::{
    now, ChainTx, LegacyFile, Migration, Mode, Origin, OutputKind, OwnedOutput, SeedRecord, SentTx,
    SpentBy, WalletData, MAX_SUBADDRESS,
  },
};

/// The seed the app keeps in a file of its own.
pub struct StoredSeed {
  pub kind: StoredKind,
  /// Of BIP39 wallets, the 25 words the app made from it.
  pub phrase: Zeroizing<String>,
  pub bip39_root: Option<Zeroizing<[u8; 32]>>,
  /// The restore height it was stored with. 0 is meant: from the start.
  pub restore_height: Option<u64>,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum StoredKind {
  Polyseed,
  Legacy,
  Bip39,
}

/// A payment as the app's own cache has it.
pub struct KnownSend {
  pub hash: String,
  pub tx_key: Zeroizing<String>,
  pub destinations: Vec<(String, u64)>,
  pub fee: u64,
  pub timestamp: u64,
}

/// What the app knows of the wallet from its settings and its own cache.
#[derive(Default)]
pub struct Known {
  pub restore_height: Option<u64>,
  pub highest_subaddress: Option<u64>,
  pub old_total: Option<u64>,
  /// The transactions that total was of: hash, and height (0 while pending).
  pub old_txs: Vec<(String, u64)>,
  pub sends: Vec<KnownSend>,
  pub app_version: String,
}

pub struct Request {
  pub path: PathBuf,
  pub password: Zeroizing<String>,
  pub network: i64,
  /// The mode the app was in: its file is the wallet, if it opens.
  pub mode: Mode,
  pub seed: Option<StoredSeed>,
  pub known: Known,
}

/// What came of it.
#[derive(Debug, PartialEq, Eq)]
pub struct Report {
  pub old_total: Option<u64>,
  /// `None` where the wallet has yet to scan.
  pub new_total: Option<u64>,
  /// Whether they agree; `None` where that cannot be told yet.
  pub matched: Option<bool>,
  /// The earlier app's scan was taken over.
  pub scan_used: bool,
  pub not_sent: u64,
  pub other_accounts: u64,
  pub unused_files: Vec<String>,
}

/// An earlier app's wallet, as one of its files or pairs of files has it.
struct Found {
  legacy: Legacy,
  files: Vec<LegacyFile>,
}

/// The files of one mode: what was read, and those there that were not used.
struct Mode_ {
  found: Option<Found>,
  unused: Vec<String>,
}

fn name_of(path: &Path) -> String {
  path.file_name().unwrap_or_default().to_string_lossy().into_owned()
}

/// `path`'s bytes, or `None` if it is not there. A file that is there and
/// cannot be read stops the migration: another day it can.
fn bytes_of(path: &Path) -> Result<Option<Zeroizing<Vec<u8>>>> {
  match read(path) {
    Ok(bytes) => Ok(Some(Zeroizing::new(bytes))),
    Err(Fail::Missing) => Ok(None),
    Err(e) => Err(e.into()),
  }
}

/// wallet2's wallet: the keys file, and the cache where it can be used. A save
/// of either cut short leaves a `.new` beside it, which is taken only if the
/// file itself will not do.
fn read_node(base: &Path, password: &str, network: u8) -> Result<Mode_> {
  let mut unused = vec![];
  let mut found: Option<Found> = None;
  for name in ["_node.keys", "_node.keys.new"] {
    let path = beside(base, name);
    let Some(keys) = bytes_of(&path)? else { continue };
    if found.is_some() {
      continue;
    }
    // The keys alone first: a cache that is no use must not cost them.
    match legacy::read_wallet2(&keys, None, password) {
      Ok(legacy) if legacy.network == network => {
        found = Some(Found { legacy, files: vec![fingerprint(&path, &keys)] });
        for name in ["_node", "_node.new"] {
          let path = beside(base, name);
          let Some(cache) = bytes_of(&path)? else { continue };
          let Ok(with) = legacy::read_wallet2(&keys, Some(&cache), password) else { continue };
          let usable = matches!(with.scan, Some(Ok(_)));
          let found = found.as_mut().expect("just set");
          found.files.push(fingerprint(&path, &cache));
          // Its transaction keys and recipients come along even where its scan
          // does not add up.
          if usable || !matches!(found.legacy.scan, Some(Ok(_))) && has_more(&with, &found.legacy) {
            found.legacy = with;
          }
          if usable {
            break;
          }
        }
      }
      Ok(_) | Err(_) => unused.push(name_of(&path)),
    }
  }
  let cache = beside(base, "_node");
  if found.is_none() && cache.is_file() {
    unused.push(name_of(&cache));
  }
  Ok(Mode_ { found, unused })
}

fn has_more(a: &Legacy, b: &Legacy) -> bool {
  a.sends.len() > b.sends.len() || a.attributes.len() > b.attributes.len()
}

/// LWSF's wallet. LWSF takes `.new`, a save it had not renamed yet, before the
/// file itself if it decrypts, and so does this.
fn read_lws(base: &Path, password: &str, network: u8) -> Result<Mode_> {
  let mut unused = vec![];
  let mut found: Option<Found> = None;
  for name in [".new", "", ".new.unopened"] {
    let path = beside(base, name);
    let Some(bytes) = bytes_of(&path)? else { continue };
    match legacy::read_lwsf(&bytes, password) {
      Ok(legacy) if legacy.network == network => {
        let file = fingerprint(&path, &bytes);
        match &mut found {
          // An older save of the same wallet: read, and nothing in it is new.
          Some(first) if first.legacy.spend_public == legacy.spend_public => first.files.push(file),
          Some(_) => unused.push(name_of(&path)),
          None => found = Some(Found { legacy, files: vec![file] }),
        }
      }
      Ok(_) | Err(_) => unused.push(name_of(&path)),
    }
  }
  // A save cut short beside a wallet that opened is only that.
  if found.is_some() {
    unused.retain(|name| !name.ends_with(".new") && !name.ends_with(".new.unopened"));
  }
  Ok(Mode_ { found, unused })
}

/// The keys the stored seed gives, and how the wallet records it.
fn stored_keys(seed: &StoredSeed, network: i64) -> Result<(AccountKeys, SeedRecord)> {
  let network = network_from(network)?;
  match seed.kind {
    StoredKind::Polyseed => {
      let decoded = seed::decode_polyseed(&seed.phrase, "")?;
      let record = SeedRecord::Polyseed { phrase: seed::polyseed_phrase(&decoded) };
      Ok((AccountKeys::from_spend_bytes(decoded.key(), network)?, record))
    }
    StoredKind::Legacy | StoredKind::Bip39 => {
      let (spend, language) = seed::decode_legacy(&seed.phrase, "")?;
      let record = match (&seed.bip39_root, seed.kind) {
        (Some(root), StoredKind::Bip39) => SeedRecord::Bip39 { root: root.clone() },
        (None, StoredKind::Bip39) => return Err(Error::msg("a BIP39 seed without its root")),
        _ => SeedRecord::Legacy { language: seed::legacy_language_name(language).to_owned() },
      };
      Ok((AccountKeys::from_spend_bytes(spend, network)?, record))
    }
  }
}

/// How the wallet records the seed an earlier app's file has.
fn seed_in(legacy: &Legacy) -> SeedRecord {
  // One with a passphrase cannot be told from its words alone, and no released
  // app made one: the spend key stands, as 25 words.
  if let Some(stored) = legacy.polyseed.as_ref().filter(|_| !legacy.polyseed_passphrase) {
    if let Some(phrase) = seed::polyseed_from_storage(stored, &legacy.language) {
      return SeedRecord::Polyseed { phrase };
    }
    return SeedRecord::Legacy { language: String::new() };
  }
  SeedRecord::Legacy { language: seed::english_name(&legacy.language).to_owned() }
}

fn is_hash(text: &str) -> bool {
  text.len() == 64 && text.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

fn hexed(bytes: &[u8]) -> String {
  hex::encode(bytes)
}

fn sent_from(send: &legacy::Send) -> SentTx {
  let (keys, per_destination) = match &send.tx_keys {
    TxKeys::Shared(keys) => (keys, false),
    TxKeys::PerDestination(keys) => (keys, true),
  };
  let mut tx_key = Zeroizing::new(String::with_capacity(64 * keys.len()));
  for key in keys {
    tx_key.push_str(&Zeroizing::new(hexed(key.as_ref())));
  }
  let hash = hexed(&send.tx);
  SentTx {
    hash,
    tx_key,
    key_per_destination: per_destination,
    amount: crate::state::saturating_sum(send.destinations.iter().map(|(_, amount)| *amount)),
    destinations: send.destinations.clone(),
    fee: send.fee,
    change: send.change,
    sent_at: send.timestamp,
    key_images: send.key_images.iter().map(|image| hexed(image)).collect(),
    sent_height: 0,
    mined_at: send.mined,
    failed: send.failed,
    given_up_at: send.failed.then(now),
    payment_id: hexed(&send.payment_id),
    signed: vec![],
    taken_at: None,
    unknown: vec![],
  }
}

/// Two records of one send as one: what the first lacks, from the second.
fn fill(sent: &mut SentTx, from: SentTx) {
  if sent.tx_key.is_empty() {
    (sent.tx_key, sent.key_per_destination) = (from.tx_key, from.key_per_destination);
  }
  if sent.destinations.is_empty() {
    (sent.destinations, sent.amount) = (from.destinations, from.amount);
  }
  if sent.key_images.is_empty() {
    sent.key_images = from.key_images;
  }
  if sent.fee == 0 {
    sent.fee = from.fee;
  }
  if sent.sent_at == 0 {
    sent.sent_at = from.sent_at;
  }
  // Seen mined by either.
  if sent.mined_at.is_none_or(|height| height == 0) && from.mined_at.is_some() {
    sent.mined_at = from.mined_at;
  }
  if sent.failed && (!from.failed || sent.mined_at.is_some()) {
    (sent.failed, sent.given_up_at) = (false, None);
  }
}

/// `a` with what `b` has beside it, as JSON objects within objects; as it is
/// where it is no object. What both have, `a`'s stands.
fn merged(a: &str, b: &str) -> String {
  fn into(a: &mut Value, b: Value) {
    if let (Value::Object(a), Value::Object(b)) = (a, b) {
      for (key, value) in b {
        match a.get_mut(&key) {
          Some(there) => into(there, value),
          None => {
            a.insert(key, value);
          }
        }
      }
    }
  }
  match (serde_json::from_str::<Value>(a), serde_json::from_str::<Value>(b)) {
    (Ok(mut a @ Value::Object(_)), Ok(b @ Value::Object(_))) => {
      into(&mut a, b);
      a.to_string()
    }
    _ => a.to_owned(),
  }
}

/// Take over the wallet at `request.path`. Nothing is left open. An error
/// leaves everything as it was.
pub fn migrate(request: &Request) -> Result<Report> {
  let base = &request.path;
  let _copy = Lock::acquire(&files::background_lock_path(base))?;
  let _lock = Lock::acquire(&files::lock_path(base))?;
  if files::probe(base)? == files::Found::Current {
    return Err(Error::new(ErrorKind::Exists, "this wallet was taken over already"));
  }
  let network = crate::keys::network_to(network_from(request.network)?);

  // The wallet is the one the app had open, if its file opens; else the other
  // mode's.
  let node = read_node(base, &request.password, network)?;
  let lws = read_lws(base, &request.password, network)?;
  let mut unused: Vec<String> = [node.unused, lws.unused].concat();
  let (first, second) = match request.mode {
    Mode::Node => (node.found, lws.found),
    Mode::Lws => (lws.found, node.found),
  };
  let (main, mut other) = match first {
    Some(first) => (Some(first), second),
    None => (second, None),
  };
  if let (Some(main), Some(second)) = (&main, &other) {
    if main.legacy.spend_public != second.legacy.spend_public {
      unused.extend(second.files.iter().map(|file| file.name.clone()));
      other = None;
    }
  }

  let stored = match request.seed.as_ref().map(|seed| stored_keys(seed, request.network)) {
    None => None,
    Some(Ok(stored)) => Some(stored),
    // A phrase that cannot be read says nothing against files that open with
    // the wallet's password: they have the keys.
    Some(Err(_)) if main.is_some() => None,
    Some(Err(e)) => return Err(e),
  };
  let (keys, seed) = match (&main, stored) {
    (Some(main), stored) => {
      let keys = AccountKeys::from_secrets(
        main.legacy.spend.clone(),
        main.legacy.view.clone(),
        network_from(request.network)?,
      )?;
      match stored {
        Some((of_seed, _)) if of_seed.public_spend_hex() != keys.public_spend_hex() => {
          return Err(Error::new(
            ErrorKind::Mismatch,
            "the stored recovery phrase is not this wallet's",
          ));
        }
        Some((_, record)) => (keys, record),
        None => (keys, seed_in(&main.legacy)),
      }
    }
    (None, Some((keys, record))) => (keys, record),
    (None, None) => {
      return Err(Error::new(
        ErrorKind::LegacyUnreadable,
        "none of the wallet's files opened with this password",
      ));
    }
  };

  let sources: Vec<&Found> = main.iter().chain(&other).collect();
  let known = &request.known;
  // The app's cache is an aid. A row of it that makes no sense is passed over.
  let old_txs: Vec<_> = known.old_txs.iter().filter(|(hash, _)| is_hash(hash)).cloned().collect();
  // wallet2 can have recorded its own guess, and later than the one asked for;
  // the lowest there is misses nothing. 0 mostly means that none was recorded,
  // and counts only from the seed's own file, or where there is no other.
  let asked = request.seed.as_ref().and_then(|seed| seed.restore_height);
  let recorded = sources.iter().filter_map(|f| f.legacy.restore_height).chain(known.restore_height);
  let restore_height = recorded.filter(|height| *height > 0).chain(asked).min().unwrap_or(0);

  let public = keys.public_spend_hex();
  let spend = keys.secret_spend_bytes().map(|s| Zeroizing::new(hex::encode(*s)));
  let view = Zeroizing::new(keys.secret_view_hex());
  let mut data = WalletData::new(network, Mode::Node, spend, view, seed, Some(restore_height));
  data.spend_public = Some(public.clone());
  data.origin = match main.as_ref().map(|f| f.legacy.source) {
    Some(Source::Wallet2) => Origin::Wallet2,
    Some(Source::Lwsf) => Origin::Lwsf,
    None => Origin::Restored,
  };
  data.legacy_files = sources.iter().flat_map(|f| f.files.iter().cloned()).collect();
  for found in &sources {
    add_records(&mut data, &found.legacy);
  }
  add_known(&mut data, known);
  // LWSF has the largest number for the time of a send not mined yet. It would
  // never be old enough to give up.
  let today = now();
  for sent in data.sent.values_mut().filter(|sent| sent.sent_at > today + 24 * 60 * 60) {
    sent.sent_at = if sent.mined_at.is_some() { 0 } else { today };
  }

  let mut other_accounts = 0;
  let mut scan_used = false;
  data.migration = Some(Migration {
    old_total: known.old_total,
    old_txs,
    accepted: false,
    app_version: known.app_version.clone(),
    time: now(),
    unused_files: unused.clone(),
    other_accounts: 0,
  });
  let scan = sources.iter().find_map(|f| match &f.legacy.scan {
    Some(Ok(scan)) => Some(scan),
    _ => None,
  });
  if let Some(scan) = scan {
    let mut with = data.clone();
    other_accounts = add_scan(&mut with, scan);
    // Nothing in wallet2's cache shows damage, so a total that is not what the
    // earlier app showed is reason enough to scan again.
    if with.matches_old_total() != Some(false) {
      (data, scan_used) = (with, true);
    }
  }
  data.migration.as_mut().expect("set above").other_accounts = other_accounts;

  files::create(base, &request.password, &data, &public, false)?;
  let total = data.balance().saturating_add(data.not_sent());
  Ok(Report {
    old_total: known.old_total,
    new_total: scan_used.then_some(total),
    matched: if scan_used { data.matches_old_total() } else { None },
    scan_used,
    not_sent: data.not_sent(),
    other_accounts,
    unused_files: unused,
  })
}

/// What no scan finds again, from one earlier file. What `data` has already
/// stands.
fn add_records(data: &mut WalletData, legacy: &Legacy) {
  for send in &legacy.sends {
    let sent = sent_from(send);
    match data.sent.get_mut(&sent.hash) {
      Some(there) => fill(there, sent),
      None => {
        data.sent.insert(sent.hash.clone(), sent);
      }
    }
    for (image, ring) in &send.rings {
      let mut ring = ring.clone();
      ring.sort_unstable();
      data.rings.entry(hexed(image)).or_insert(ring);
    }
  }
  // Keys of sends it has no other record of.
  for (tx, tx_keys) in &legacy.other_tx_keys {
    let sent = sent_from(&legacy::Send {
      tx: *tx,
      tx_keys: match tx_keys {
        TxKeys::Shared(keys) => TxKeys::Shared(keys.clone()),
        TxKeys::PerDestination(keys) => TxKeys::PerDestination(keys.clone()),
      },
      destinations: vec![],
      fee: 0,
      change: 0,
      key_images: vec![],
      rings: vec![],
      timestamp: 0,
      // Not one to wait for, or to show before a scan finds it.
      mined: Some(0),
      failed: false,
      payment_id: vec![],
    });
    match data.sent.get_mut(&sent.hash) {
      Some(there) => fill(there, sent),
      None => {
        data.sent.insert(sent.hash.clone(), sent);
      }
    }
  }
  for (name, value) in &legacy.attributes {
    match data.attributes.get_mut(name) {
      Some(there) => *there = merged(there, value),
      None => {
        data.attributes.insert(name.clone(), value.clone());
      }
    }
  }
  for (tx, note) in &legacy.notes {
    data.notes.entry(hexed(tx)).or_insert_with(|| note.clone());
  }
  data.max_subaddress = data.max_subaddress.max(legacy.highest_subaddress.min(MAX_SUBADDRESS));
}

/// The same from what the app itself kept.
fn add_known(data: &mut WalletData, known: &Known) {
  let heights: BTreeMap<&str, u64> =
    known.old_txs.iter().map(|(hash, height)| (hash.as_str(), *height)).collect();
  for send in known.sends.iter().filter(|send| is_hash(&send.hash)) {
    let whole = !send.tx_key.is_empty()
      && send.tx_key.len() % 64 == 0
      && send.tx_key.bytes().all(|b| b.is_ascii_hexdigit());
    let mined_at = heights.get(send.hash.as_str()).copied().filter(|height| *height > 0);
    let sent = SentTx {
      hash: send.hash.clone(),
      tx_key: if whole { send.tx_key.clone() } else { Zeroizing::default() },
      destinations: send.destinations.clone(),
      amount: crate::state::saturating_sum(send.destinations.iter().map(|(_, amount)| *amount)),
      fee: send.fee,
      sent_at: send.timestamp,
      mined_at,
      ..Default::default()
    };
    match data.sent.get_mut(&sent.hash) {
      Some(there) => fill(there, sent),
      None => {
        data.sent.insert(sent.hash.clone(), sent);
      }
    }
  }
  let highest = known.highest_subaddress.and_then(|n| u32::try_from(n).ok()).unwrap_or(0);
  data.max_subaddress = data.max_subaddress.max(highest.min(MAX_SUBADDRESS));
}

/// wallet2's scan. What it holds in accounts other than the first is not taken
/// over, and returned.
fn add_scan(data: &mut WalletData, scan: &legacy::Scan) -> u64 {
  let mut other_accounts = 0u64;
  let (mut coinbase, mut payment_ids) = (vec![], vec![]);
  // Which of our sends spent an output, by its key image.
  let spender: BTreeMap<String, String> = data
    .sent
    .values()
    .filter(|sent| !sent.failed)
    .flat_map(|sent| sent.key_images.iter().map(|image| (image.clone(), sent.hash.clone())))
    .collect();
  let mined: BTreeMap<String, u64> = scan.txs.iter().map(|tx| (hexed(&tx.tx), tx.height)).collect();
  for output in &scan.outputs {
    if output.account != 0 {
      if output.spent.is_none() {
        other_accounts = other_accounts.saturating_add(output.amount);
      }
      continue;
    }
    let locked = !output.coinbase && output.unlock_time != 0;
    let kind = match (output.ringct, locked) {
      (false, _) => OutputKind::Old,
      (true, true) => OutputKind::TimeLocked,
      (true, false) => OutputKind::RingCt,
    };
    let key_image = hexed(&output.key_image);
    let by = spender.get(&key_image).cloned().unwrap_or_default();
    // wallet2 marks what a send of its own spends at once, with no height
    // until that is mined; the send's own record says as much here.
    let height = output.spent.filter(|h| *h > 0).or_else(|| mined.get(&by).copied());
    let waiting = height.is_none() && !by.is_empty();
    data.outputs.push(OwnedOutput {
      tx: hexed(&output.tx),
      index_in_tx: output.index,
      global_index: if kind == OutputKind::Old { 0 } else { output.global_index },
      amount: output.amount,
      height: Some(output.height),
      unlock_height: unlock_height(output.height, output.coinbase, output.unlock_time),
      account: 0,
      subaddress: output.subaddress,
      output_key: hexed(&output.key),
      key_offset: Zeroizing::new(hexed(output.key_offset.as_ref())),
      mask: if kind == OutputKind::Old {
        Zeroizing::default()
      } else {
        Zeroizing::new(hexed(output.mask.as_ref()))
      },
      key_image,
      kind,
      time_lock: if kind == OutputKind::TimeLocked { output.unlock_time } else { 0 },
      spent: output
        .spent
        .filter(|_| !waiting)
        .map(|at| SpentBy { tx: by, height: Some(height.unwrap_or(at)) }),
      burnt: false,
      spend_candidates: vec![],
    });
    coinbase.push(output.coinbase);
    payment_ids.push(hexed(&output.payment_id));
  }
  for tx in &scan.txs {
    let hash = hexed(&tx.tx);
    let (height, timestamp, fee) = (Some(tx.height), tx.timestamp, tx.fee);
    data.txs.insert(hash.clone(), ChainTx { hash, height, timestamp, fee, ..Default::default() });
  }
  work_out(data, &coinbase, payment_ids);
  // Rows of nothing of ours: another account's, or an output not sent.
  data.txs.retain(|_, tx| tx.received > 0 || tx.spent > 0);

  data.node.recent =
    scan.recent.iter().map(|(height, hash)| (*height, hexed(hash), None)).collect();
  while data.node.recent.len() > crate::state::RECENT_BLOCKS {
    data.node.recent.pop_front();
  }
  data.node.next_height = Some(scan.next_height);
  data.synced_height = scan.next_height;
  other_accounts
}

#[cfg(test)]
#[path = "migrate_tests.rs"]
mod tests;
