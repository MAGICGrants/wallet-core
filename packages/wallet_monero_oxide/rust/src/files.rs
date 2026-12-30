//! A wallet's files: where they are, and what opening, saving, creating and
//! deleting them does.
//!
//! ```text
//! <base>.mox/             keys              the spend and view key, and the seed
//!                         records           what no scan finds again
//!                         records.prev      the records before the last save
//!                         scan-node         what a node scan found
//!                         scan-lws          what a light-wallet server reported
//!                         scan-background   a view-only copy, for unattended runs
//! <base>.mox.lock         held while the wallet is open, made or deleted
//! <base>.mox.new/         one being made; nothing until it is renamed
//! <base>.mox.replaced/    the one it replaces, until it is in place
//! <base>.mox.aside-<n>/   one the user set aside
//! ```
//!
//! Both modes share the keys and the records, and each has a scan of its own,
//! so a switch loses nothing and a switch back does not start again.
//!
//! What this keeps to:
//!
//! - **Nothing is deleted because it did not open.** A scan file is the one
//!   exception: a scan makes it again. Damaged records are kept under another
//!   name.
//! - **A wallet is made whole or not at all**: under another name, read back,
//!   then renamed.
//! - **Files of earlier apps are never written to.** Only [`delete`] and
//!   [`delete_legacy`] remove them.

use std::{
  fs,
  path::{Path, PathBuf},
  time::{Duration, Instant},
};

use zeroize::Zeroizing;

use crate::{
  contents::{
    decode_background, decode_keys, decode_records, decode_scan, encode_keys, encode_records,
    encode_scan, joined, root, with_saves,
  },
  error::{Error, ErrorKind, Result},
  file::{
    self, beside, hash, io_error, open as unseal, read, rename, seal, step, sync_dir, Fail, Key,
    Kind, With, PREVIOUS,
  },
  state::{LegacyFile, Mode, WalletData},
};

const KEYS: &str = "keys";
const RECORDS: &str = "records";
const BACKGROUND: &str = "scan-background";

/// The temporary files saves go through: the wallet's own, and its saves of
/// the background copy, which an unattended run may have open, and be saving,
/// at the same moment. Each writer renames a whole file into place, so the
/// copy is always one or the other's, never a mix of both.
const TEMP: &str = ".tmp";
const TEMP_FROM_MAIN: &str = ".tmp-main";

/// A scan that only got further is saved this often, and no more: what a crash
/// costs is scanning that much again.
const POSITION_EVERY: Duration = Duration::from_secs(5 * 60);
/// The same while it is catching up.
const POSITION_EVERY_BEHIND: Duration = Duration::from_secs(60);

pub fn directory(base: &Path) -> PathBuf {
  beside(base, ".mox")
}
fn staging(base: &Path) -> PathBuf {
  beside(base, ".mox.new")
}
fn replaced(base: &Path) -> PathBuf {
  beside(base, ".mox.replaced")
}
pub fn lock_path(base: &Path) -> PathBuf {
  beside(base, ".mox.lock")
}
pub fn background_path(base: &Path) -> PathBuf {
  directory(base).join(BACKGROUND)
}
/// The lock of a wallet's background copy, which is open on its own.
pub fn background_lock_path(base: &Path) -> PathBuf {
  beside(base, ".mox.background.lock")
}

fn scan_name(mode: Mode) -> &'static str {
  match mode {
    Mode::Node => "scan-node",
    Mode::Lws => "scan-lws",
  }
}

// ----- What is there -----

/// The files earlier apps kept a wallet in, for the name `base`: any of them
/// means there is one.
const LEGACY: [&str; 7] =
  ["", ".new", ".new.unopened", "_node", "_node.new", "_node.keys", "_node.keys.new"];
/// Files that went with those and are not a wallet by themselves.
const LEGACY_BESIDE: [&str; 10] = [
  ".address.txt",
  ".lock",
  "_node.address.txt",
  "_node.lock",
  "_node.unportable",
  "_node.background",
  "_node.background.new",
  "_node.background.keys",
  "_node.background.keys.new",
  "_node.background.address.txt",
];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Found {
  Nothing,
  Current,
  /// An earlier app's files.
  Legacy,
}

/// Whether there is a wallet at `base`. By name alone, changing nothing: a
/// file that cannot be read is still a wallet. An error is not an answer, and
/// must not be taken for "nothing".
pub fn probe(base: &Path) -> Result<Found> {
  let there = |path: PathBuf| path.try_exists().map_err(|e| Error::from(Fail::Io(e.to_string())));
  if there(directory(base))? || there(replaced(base))? {
    return Ok(Found::Current);
  }
  for name in LEGACY {
    if there(beside(base, name))? {
      return Ok(Found::Legacy);
    }
  }
  Ok(Found::Nothing)
}

/// The names of the earlier app's files there are, those not a wallet by
/// themselves included.
pub fn legacy_files(base: &Path) -> Vec<PathBuf> {
  LEGACY
    .iter()
    .chain(&LEGACY_BESIDE)
    .map(|name| beside(base, name))
    .filter(|path| path.is_file())
    .collect()
}

/// `path` as it is now, to tell later whether it changed.
pub fn fingerprint(path: &Path, contents: &[u8]) -> LegacyFile {
  LegacyFile {
    name: path.file_name().unwrap_or_default().to_string_lossy().into_owned(),
    size: contents.len() as u64,
    hash: hash(contents),
  }
}

// ----- An open wallet's files -----

/// What an open that worked has to say about the files.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Note {
  /// The records were damaged, and the ones before the last save were used.
  RecordsPrevious,
  /// Neither could be used: the wallet has none of its transaction keys and
  /// recipients. What was there is kept beside it.
  RecordsLost,
  /// The scan was damaged or missing, and starts again.
  ScanLost,
  /// A light wallet no server has answered yet: its figures are not known.
  NeverSynced,
}

impl Note {
  pub fn word(self) -> &'static str {
    match self {
      Note::RecordsPrevious => "records_previous",
      Note::RecordsLost => "records_lost",
      Note::ScanLost => "scan_lost",
      Note::NeverSynced => "never_synced",
    }
  }
}

/// The keys an open wallet's files are sealed with, and what each file held
/// when last written, so that a save writes only what changed.
pub struct Files {
  dir: PathBuf,
  records: Key,
  scan: Key,
  mode: Mode,
  /// With background sync set up: the copy's key.
  pub background: Option<Key>,
  saves: u64,
  last_records: [u8; 32],
  last_body: [u8; 32],
  last_position: [u8; 32],
  position_saved: Option<Instant>,
}

/// How much a save has to write.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Save {
  /// A scan that only got further can wait ([`POSITION_EVERY`]).
  Routine,
  /// The same, for a scan still catching up ([`POSITION_EVERY_BEHIND`]).
  Behind,
  /// All that changed: closing, or about to be left alone.
  Everything,
}

impl Files {
  fn new(dir: PathBuf, mode: Mode, records: Key, scan: Key) -> Self {
    Self {
      dir,
      records,
      scan,
      mode,
      background: None,
      saves: 0,
      last_records: [0; 32],
      last_body: [0; 32],
      last_position: [0; 32],
      position_saved: None,
    }
  }

  fn put(&self, name: &str, temp: &str, kind: Kind, key: &Key, plain: &[u8]) -> Result<()> {
    let sealed = seal(kind, key, plain)?;
    file::save(&self.dir.join(name), temp, &sealed, kind == Kind::Records).map_err(io_error)
  }

  /// Write each file whose contents changed since it was last written.
  pub fn save(&mut self, data: &WalletData, public_spend: &str, how: Save) -> Result<()> {
    let records = encode_records(data, public_spend)?;
    let now = hash(&records);
    if now != self.last_records {
      let plain = with_saves(data, self.saves + 1, &records);
      self.put(RECORDS, TEMP, Kind::Records, &self.records, &plain)?;
      self.saves += 1;
      self.last_records = now;
    }

    let (body, position) = encode_scan(data, public_spend)?;
    let (now, at) = (hash(&body), hash(&position));
    let wait = match how {
      Save::Routine => POSITION_EVERY,
      Save::Behind => POSITION_EVERY_BEHIND,
      Save::Everything => Duration::ZERO,
    };
    let due = at != self.last_position && self.position_saved.is_none_or(|t| t.elapsed() >= wait);
    if now != self.last_body || due {
      self.put(
        scan_name(self.mode),
        TEMP,
        Kind::Scan,
        &self.scan,
        &joined(data, &body, &position),
      )?;
      self.save_background(data, public_spend)?;
      (self.last_body, self.last_position) = (now, at);
      self.position_saved = Some(Instant::now());
    }
    Ok(())
  }

  fn save_background(&self, data: &WalletData, public_spend: &str) -> Result<()> {
    let Some(key) = &self.background else { return Ok(()) };
    save_background_copy(&self.dir, TEMP_FROM_MAIN, key, &data.background_projection(public_spend))
  }

  /// Set up the background copy under a new key, or remove it.
  pub fn set_background(&mut self, data: &WalletData, public_spend: &str, on: bool) -> Result<()> {
    if on {
      self.background = Some(Key::derived_new(Kind::Scan, &*root(data)?));
      return self.save_background(data, public_spend);
    }
    self.background = None;
    let copy = self.dir.join(BACKGROUND);
    for path in [beside(&copy, TEMP), beside(&copy, TEMP_FROM_MAIN), copy] {
      remove_file(&path)?;
    }
    Ok(())
  }

  /// Seal the keys file under a new password. The others stay as they are.
  pub fn set_password(&self, data: &WalletData, public_spend: &str, password: &str) -> Result<()> {
    write_keys(&self.dir, data, public_spend, password)
  }
}

/// Write the background copy `copy` in the wallet directory `dir`. An
/// unattended run writes it through a temporary file of its own ([`TEMP`]).
fn save_background_copy(dir: &Path, temp: &str, key: &Key, copy: &WalletData) -> Result<()> {
  let public = copy.spend_public.as_deref().unwrap_or_default();
  let (body, position) = encode_scan(copy, public)?;
  let sealed = seal(Kind::Scan, key, &joined(copy, &body, &position))?;
  file::save(&dir.join(BACKGROUND), temp, &sealed, false).map_err(io_error)
}

/// An unattended run saving the copy it has open.
pub fn save_unattended(base: &Path, key: &Key, copy: &WalletData) -> Result<()> {
  save_background_copy(&directory(base), TEMP, key, copy)
}

/// The main wallet saving into its copy, while that is all it has in memory.
pub fn save_from_main(base: &Path, key: &Key, copy: &WalletData) -> Result<()> {
  save_background_copy(&directory(base), TEMP_FROM_MAIN, key, copy)
}

/// The background copy, by its own key.
pub fn open_background(base: &Path, key: &[u8; 32]) -> Result<(WalletData, Key)> {
  let bytes = read(&background_path(base))?;
  let (plain, key) = unseal(Kind::Scan, &With::Key(key), &bytes)?;
  Ok((decode_background(&plain)?, key))
}

fn remove_file(path: &Path) -> Result<()> {
  match fs::remove_file(path) {
    Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(io_error(e)),
    _ => Ok(()),
  }
}

fn remove_dir(path: &Path) -> Result<()> {
  match fs::remove_dir_all(path) {
    Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(io_error(e)),
    _ => Ok(()),
  }
}

fn write_keys(dir: &Path, data: &WalletData, public_spend: &str, password: &str) -> Result<()> {
  let sealed = seal(Kind::Keys, &Key::from_password(password)?, &encode_keys(data, public_spend)?)?;
  file::save(&dir.join(KEYS), TEMP, &sealed, false).map_err(io_error)
}

fn unseal_keys(dir: &Path, password: &str) -> Result<Zeroizing<Vec<u8>>> {
  let bytes = read(&dir.join(KEYS))?;
  Ok(unseal(Kind::Keys, &With::Password(password), &bytes)?.0)
}

/// Whether `password` opens the wallet; an error if its files cannot tell.
pub fn password_opens(base: &Path, password: &str) -> Result<bool> {
  match unseal_keys(&directory(base), password) {
    Ok(_) => Ok(true),
    Err(e) if e.kind == ErrorKind::WrongPassword => Ok(false),
    Err(e) => Err(e),
  }
}

// ----- Opening -----

/// Open the wallet at `base` for `mode`. Under its lock ([`lock_path`]).
pub fn open(base: &Path, password: &str, mode: Mode) -> Result<(WalletData, Files, Vec<Note>)> {
  settle_replacement(base)?;
  open_directory(&directory(base), password, mode)
}

fn open_directory(
  dir: &Path,
  password: &str,
  mode: Mode,
) -> Result<(WalletData, Files, Vec<Note>)> {
  let mut data = decode_keys(&unseal_keys(dir, password)?, mode)?;
  let public = data.spend_public.clone().unwrap_or_default();
  let root = root(&data)?;
  let mut notes = vec![];

  let from = |name: &str, data: &WalletData| -> core::result::Result<_, Fail> {
    let (plain, key) = unseal(Kind::Records, &With::Root(&root), &read(&dir.join(name))?)?;
    let mut with = data.clone();
    let saves = decode_records(&plain, &mut with, &public)?;
    Ok((with, key, saves))
  };
  let previous = format!("{RECORDS}{PREVIOUS}");
  let (with, records, saves) = match from(RECORDS, &data) {
    Ok(read) => read,
    // Only for damage. One a newer app wrote, or that cannot be read just now,
    // is not passed over for an older one.
    Err(Fail::Damaged(_) | Fail::Missing) => match from(&previous, &data) {
      Ok(read) => {
        notes.push(Note::RecordsPrevious);
        keep_damaged(dir, RECORDS)?;
        read
      }
      Err(Fail::Damaged(_) | Fail::Missing) => {
        // The keys are here, and with them the funds. Going on without the
        // records beats refusing a wallet that can still be used.
        notes.push(Note::RecordsLost);
        keep_damaged(dir, RECORDS)?;
        keep_damaged(dir, &previous)?;
        (data.clone(), Key::derived_new(Kind::Records, &root), 0)
      }
      Err(e) => return Err(e.into()),
    },
    Err(e) => return Err(e.into()),
  };
  data = with;

  let name = scan_name(mode);
  let scan = read(&dir.join(name)).and_then(|bytes| {
    let (plain, key) = unseal(Kind::Scan, &With::Root(&root), &bytes)?;
    decode_scan(&plain, &mut data, &public)?;
    Ok(key)
  });
  let scanned = scan.is_ok();
  let mut files = Files::new(
    dir.to_path_buf(),
    mode,
    records,
    match scan {
      Ok(key) => key,
      // Never scanned in this mode, or made again by scanning.
      Err(e @ (Fail::Missing | Fail::Damaged(_))) => {
        if e != Fail::Missing {
          notes.push(Note::ScanLost);
        }
        data.reset_scan();
        Key::derived_new(Kind::Scan, &root)
      }
      Err(e) => return Err(e.into()),
    },
  );
  files.saves = saves;
  if !notes.contains(&Note::RecordsPrevious) && !notes.contains(&Note::RecordsLost) {
    files.last_records = hash(&encode_records(&data, &public)?);
  }
  // What the file holds, for the next save to compare with. One that was
  // missing or damaged is written by the next save whatever the scan has found
  // by then.
  if scanned {
    let (body, position) = encode_scan(&data, &public)?;
    (files.last_body, files.last_position) = (hash(&body), hash(&position));
    files.position_saved = Some(Instant::now());
  }

  if mode == Mode::Node {
    // By the copy's own salt. One that does not open is set up again by the
    // app, which asks whether there is a copy.
    files.background = read(&dir.join(BACKGROUND))
      .and_then(|bytes| unseal(Kind::Scan, &With::Root(&root), &bytes))
      .ok()
      .map(|(_, key)| key);
  }
  Ok((data, files, notes))
}

/// What the background copy holds, for the main wallet to merge.
pub fn read_background(files: &Files) -> Option<WalletData> {
  let key = files.background.as_ref()?;
  let bytes = read(&files.dir.join(BACKGROUND)).ok()?;
  let (plain, _) = unseal(Kind::Scan, &With::Key(key.secret()), &bytes).ok()?;
  decode_background(&plain).ok()
}

/// Rename a damaged file out of the way of the next save, which would
/// otherwise replace it (and keep it, damaged, as the previous one).
fn keep_damaged(dir: &Path, name: &str) -> Result<()> {
  let path = dir.join(name);
  if !path.exists() {
    return Ok(());
  }
  let mut to = dir.join(format!("{name}.damaged-{}", crate::state::now()));
  let mut n = 1;
  while to.exists() {
    n += 1;
    to = dir.join(format!("{name}.damaged-{}-{n}", crate::state::now()));
  }
  rename(&path, &to).map_err(io_error)
}

/// `data`, of a wallet about to be made at `base`, with the records of a wallet
/// from the same seed that is there or was set aside: what was sent and to
/// whom, and the notes, which no scan finds again. A Polyseed or a BIP39 phrase
/// gives the key they are under, so they open though the keys file no longer
/// does, and only the same wallet's are taken. 25 words do not give it: such a
/// wallet begins without them.
pub fn with_records_there(base: &Path, data: WalletData, public_spend: &str) -> Result<WalletData> {
  let root = root(&data)?;
  let mut aside = set_aside_dirs(base)?;
  // The newest first.
  aside.sort_by_key(|dir| core::cmp::Reverse(dir.metadata().and_then(|m| m.modified()).ok()));
  for dir in [directory(base), replaced(base)].iter().chain(&aside) {
    for name in [RECORDS.to_owned(), format!("{RECORDS}{PREVIOUS}")] {
      let Ok(bytes) = read(&dir.join(name)) else { continue };
      let Ok((plain, _)) = unseal(Kind::Records, &With::Root(&root), &bytes) else { continue };
      let mut with = data.clone();
      if decode_records(&plain, &mut with, public_spend).is_err() {
        continue;
      }
      // Neither may leave out what the other knows of.
      with.max_subaddress = with.max_subaddress.max(data.max_subaddress);
      with.restore_height = match (with.restore_height, data.restore_height) {
        (Some(a), Some(b)) => Some(a.min(b)),
        (a, b) => a.or(b),
      };
      return Ok(with);
    }
  }
  Ok(data)
}

// ----- Creating -----

/// Make the wallet `data` at `base`, under its lock: every file written under
/// another name and read back, then one rename. Before it there is no new
/// wallet; after it there is a whole one.
///
/// One already there is refused, unless it is to be replaced: it is then set
/// aside once the new one is in place ([`settle_replacement`]), as whatever is
/// wrong with it, it may hold what the new one does not.
pub fn create(
  base: &Path,
  password: &str,
  data: &WalletData,
  public_spend: &str,
  replace: bool,
) -> Result<Files> {
  settle_replacement(base)?;
  let (dir, new, old) = (directory(base), staging(base), replaced(base));
  if dir.exists() && !replace {
    return Err(Error::new(ErrorKind::Exists, "there is a wallet here already"));
  }
  remove_dir(&new)?;
  fs::create_dir(&new).map_err(io_error)?;
  step("staged").map_err(io_error)?;
  write_keys(&new, data, public_spend, password)?;
  step("keys written").map_err(io_error)?;
  let root = root(data)?;
  let (records, scan) =
    (Key::derived_new(Kind::Records, &root), Key::derived_new(Kind::Scan, &root));
  let mut files = Files::new(new.clone(), data.mode, records, scan);
  files.save(data, public_spend, Save::Everything)?;
  step("written").map_err(io_error)?;

  // What is on the disk, read as an open would.
  let (again, _, notes) = open_directory(&new, password, data.mode)?;
  if !notes.is_empty()
    || encode_keys(&again, public_spend)? != encode_keys(data, public_spend)?
    || encode_records(&again, public_spend)? != encode_records(data, public_spend)?
    || encode_scan(&again, public_spend)? != encode_scan(data, public_spend)?
  {
    return Err(Error::new(ErrorKind::Io, "the wallet's files read back differently"));
  }
  sync_dir(&new);

  if dir.exists() {
    rename(&dir, &old).map_err(io_error)?;
    step("old set aside").map_err(io_error)?;
  }
  rename(&new, &dir).map_err(io_error)?;
  step("in place").map_err(io_error)?;
  if let Some(parent) = base.parent() {
    sync_dir(parent);
  }
  if old.exists() {
    rename(&old, &aside_name(base)).map_err(io_error)?;
  }
  files.dir = dir;
  Ok(files)
}

/// A replacement cut short: before the new wallet was in place, the old one
/// goes back; after, it is set aside.
fn settle_replacement(base: &Path) -> Result<()> {
  let (dir, old) = (directory(base), replaced(base));
  if !old.exists() {
    return Ok(());
  }
  let to = if dir.exists() { aside_name(base) } else { dir };
  rename(&old, &to).map_err(io_error)
}

// ----- Removing -----

/// Delete the wallet at `base`, under its lock, with every file an earlier app
/// left. Those go first: cut short after them, what is left is a wallet that
/// still opens; the other way round, the next start would find the old files
/// and take the wallet over again.
pub fn delete(base: &Path) -> Result<()> {
  for path in legacy_files(base) {
    remove_file(&path)?;
    step("one earlier file").map_err(io_error)?;
  }
  remove_dir(&staging(base))?;
  remove_dir(&replaced(base))?;
  step("leftovers").map_err(io_error)?;
  for aside in set_aside_dirs(base)? {
    remove_dir(&aside)?;
  }
  // Renamed first, so that a delete cut short does not leave half a wallet
  // under the name of a whole one.
  let dir = directory(base);
  if dir.exists() {
    rename(&dir, &staging(base)).map_err(io_error)?;
    step("no longer a wallet").map_err(io_error)?;
  }
  remove_dir(&staging(base))?;
  if let Some(parent) = base.parent() {
    sync_dir(parent);
  }
  Ok(())
}

fn set_aside_dirs(base: &Path) -> Result<Vec<PathBuf>> {
  let prefix = beside(base, ".mox.aside-");
  let prefix = prefix.file_name().unwrap_or_default().to_string_lossy().into_owned();
  let Some(parent) = base.parent() else { return Ok(vec![]) };
  let mut found = vec![];
  for entry in fs::read_dir(parent).map_err(io_error)? {
    let entry = entry.map_err(io_error)?;
    if entry.file_name().to_string_lossy().starts_with(&prefix) {
      found.push(entry.path());
    }
  }
  Ok(found)
}

/// Put the wallet at `base` out of the way of a new one, under its lock,
/// deleting nothing.
pub fn set_aside(base: &Path) -> Result<()> {
  settle_replacement(base)?;
  let dir = directory(base);
  if !dir.exists() {
    return Ok(());
  }
  rename(&dir, &aside_name(base)).map_err(io_error)
}

/// A name nothing has, for a folder set aside now.
fn aside_name(base: &Path) -> PathBuf {
  let time = crate::state::now();
  let mut to = beside(base, &format!(".mox.aside-{time}"));
  let mut n = 1;
  while to.exists() {
    n += 1;
    to = beside(base, &format!(".mox.aside-{time}-{n}"));
  }
  to
}

/// Delete the earlier app's files this wallet was read from, if each is still
/// as it was then: one that changed since holds something this wallet has not
/// seen (the earlier app was used again), and then none goes. Whether they
/// went. `unused` ones are left where they are.
pub fn delete_legacy(base: &Path, read_then: &[LegacyFile], unused: &[String]) -> Result<bool> {
  for then in read_then {
    let path = base.with_file_name(&then.name);
    match read(&path) {
      Ok(bytes) if fingerprint(&path, &bytes) == *then => {}
      Err(Fail::Missing) => {}
      Ok(_) => return Ok(false),
      Err(e) => return Err(e.into()),
    }
  }
  for path in legacy_files(base) {
    let name = path.file_name().unwrap_or_default().to_string_lossy().into_owned();
    if !unused.contains(&name) {
      remove_file(&path)?;
    }
  }
  Ok(true)
}

#[cfg(test)]
#[path = "files_tests.rs"]
mod tests;
