//! One sealed file of a wallet, and the lock an open wallet holds.
//!
//! ```text
//!  0  magic "MOXWALLT"
//!  8  container version u8 | kind u8 | contents version: major u8, minor u8
//! 12  Argon2id memory (KiB), passes, lanes: u32 each, zero unless a keys file
//! 24  salt [16]
//! 40  nonce [24]
//! 64  contents, sealed with XChaCha20-Poly1305, the 64 bytes above as associated data
//! end-32  BLAKE2b-256 of everything before it
//! ```
//!
//! What the files hold is `contents.rs`, and which there are, `files.rs`.
//!
//! The checksum has no key and protects nothing. It is there to tell a damaged
//! file from a wrong password, which the cipher alone cannot: an app that takes
//! one for the other throws away a good wallet, or keeps asking for a password
//! that was right. [`open`] makes its checks in one fixed order, so each
//! [`Fail`] means one thing, and what is done about it is decided from that
//! and never from an error's text.
//!
//! The keys file is sealed with a key from the wallet password (Argon2id). The
//! others' keys come from the root it holds ([`Key::derived`]), so a new
//! password rewrites the one small file.

use std::{
  fs,
  io::Write as _,
  path::{Path, PathBuf},
};

use argon2::{Algorithm, Argon2, Block, Params, Version};
use blake2::{
  digest::{consts::U32, Digest as _, KeyInit as _, Mac as _},
  Blake2b, Blake2bMac,
};
use chacha20poly1305::{
  aead::{Aead as _, Payload},
  XChaCha20Poly1305, XNonce,
};
use rand_core::{OsRng, RngCore as _};
use zeroize::Zeroizing;

use crate::error::{Error, ErrorKind, Result};

const MAGIC: &[u8; 8] = b"MOXWALLT";
/// 1 was the proof of concept's single file, which was never released.
const CONTAINER: u8 = 2;
const HEADER_LEN: usize = 64;
const TAG_LEN: usize = 16;
const SUM_LEN: usize = 32;

// Argon2id, 32 MiB, 3 passes: a little under a second on a phone.
const M_COST: u32 = 32 * 1024;
const T_COST: u32 = 3;
const P_COST: u32 = 1;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
#[repr(u8)]
pub enum Kind {
  Keys = 1,
  Records = 2,
  Scan = 3,
}

impl Kind {
  /// The version of the contents this build writes: (major, minor). A new
  /// major one is for contents an older app must not touch; a new minor one
  /// only adds entries, which an older app keeps.
  const fn version(self) -> (u8, u8) {
    match self {
      Kind::Keys | Kind::Scan => (1, 0),
      // 1: a send's signed transaction, and when a server had it.
      Kind::Records => (1, 1),
    }
  }
}

/// Why a file did not open.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Fail {
  Missing,
  /// The system would not give the bytes: try again later, change nothing.
  Io(String),
  /// Written by a newer version of the app: say so, change nothing.
  Newer,
  /// Not such a file, cut short, changed, or another wallet's. Never a
  /// password problem.
  Damaged(&'static str),
  /// Intact, and this is not its password. The keys file only.
  WrongPassword,
}

impl From<Fail> for Error {
  fn from(fail: Fail) -> Self {
    let (kind, message) = match fail {
      Fail::Missing => (ErrorKind::Missing, "there is no wallet file".to_owned()),
      Fail::Io(e) => (ErrorKind::Io, format!("the wallet's files could not be read: {e}")),
      Fail::Newer => {
        (ErrorKind::Newer, "the wallet was saved by a newer version of the app".to_owned())
      }
      Fail::Damaged(what) => (ErrorKind::Damaged, format!("a wallet file is damaged ({what})")),
      Fail::WrongPassword => (ErrorKind::WrongPassword, "invalid password".to_owned()),
    };
    Error::new(kind, message)
  }
}

/// A failed read or write, as an error whose kind says that nothing is known
/// to be wrong with the wallet itself.
pub fn io_error(e: std::io::Error) -> Error {
  Error::new(ErrorKind::Io, format!("the wallet's files could not be written: {e}"))
}

/// What a file is sealed with: a key, and the header fields it is found by.
#[derive(Clone)]
pub struct Key {
  salt: [u8; 16],
  /// Argon2id's memory, passes and lanes; zeros for a derived key.
  cost: (u32, u32, u32),
  key: Zeroizing<[u8; 32]>,
}

/// Argon2id over `password`. Its working memory is ours and wiped before it
/// is freed: `hash_password_into` frees its own unwiped, and the last block
/// left in it is what the key is computed from.
fn stretch(
  password: &str,
  salt: &[u8; 16],
  (m, t, p): (u32, u32, u32),
) -> Option<Zeroizing<[u8; 32]>> {
  let params = Params::new(m, t, p, Some(32)).ok()?;
  let mut memory = Zeroizing::new(vec![Block::default(); params.block_count()]);
  let mut key = Zeroizing::new([0u8; 32]);
  Argon2::new(Algorithm::Argon2id, Version::V0x13, params)
    .hash_password_into_with_memory(password.as_bytes(), salt, key.as_mut(), &mut *memory)
    .ok()?;
  Some(key)
}

fn random<const N: usize>() -> [u8; N] {
  let mut bytes = [0u8; N];
  OsRng.fill_bytes(&mut bytes);
  bytes
}

/// A root for the files of a wallet whose seed gives none (`contents::root`).
pub fn random_root() -> Zeroizing<[u8; 32]> {
  let mut root = Zeroizing::new([0u8; 32]);
  OsRng.fill_bytes(root.as_mut());
  root
}

impl Key {
  /// For a keys file: a fresh salt, so a new key each time.
  pub fn from_password(password: &str) -> Result<Self> {
    let (salt, cost) = (random(), (M_COST, T_COST, P_COST));
    let key = stretch(password, &salt, cost).ok_or_else(|| Error::msg("argon2 parameters"))?;
    Ok(Self { salt, cost, key })
  }

  /// For the other files, from the wallet's root (`contents::root`) and the
  /// file's salt. One way: a key handed to an unattended run tells nothing of
  /// the root or of another file's key.
  pub fn derived(kind: Kind, root: &[u8; 32], salt: [u8; 16]) -> Self {
    let mut mac = Blake2bMac::<U32>::new_from_slice(root).expect("a 32-byte key");
    mac.update(b"moxwallt file key");
    mac.update(&[kind as u8]);
    mac.update(&salt);
    let mut key = Zeroizing::new([0u8; 32]);
    key.copy_from_slice(&mac.finalize().into_bytes());
    Self { salt, cost: (0, 0, 0), key }
  }

  /// [`Self::derived`] for a file that is not there yet.
  pub fn derived_new(kind: Kind, root: &[u8; 32]) -> Self {
    Self::derived(kind, root, random())
  }

  /// The key itself, for the keystore: an unattended run opens the background
  /// copy with it.
  pub fn secret(&self) -> &[u8; 32] {
    &self.key
  }
}

pub fn hash(bytes: &[u8]) -> [u8; 32] {
  Blake2b::<U32>::digest(bytes).into()
}

/// What to open a file with.
pub enum With<'a> {
  /// A keys file.
  Password(&'a str),
  /// Any other.
  Root(&'a [u8; 32]),
  /// One file's own key ([`Key::secret`]).
  Key(&'a [u8; 32]),
}

pub fn seal(kind: Kind, key: &Key, plain: &[u8]) -> Result<Vec<u8>> {
  let mut out = Vec::with_capacity(HEADER_LEN + plain.len() + TAG_LEN + SUM_LEN);
  let (major, minor) = kind.version();
  out.extend_from_slice(MAGIC);
  out.extend_from_slice(&[CONTAINER, kind as u8, major, minor]);
  for n in [key.cost.0, key.cost.1, key.cost.2] {
    out.extend_from_slice(&n.to_le_bytes());
  }
  out.extend_from_slice(&key.salt);
  let nonce: [u8; 24] = random();
  out.extend_from_slice(&nonce);
  let sealed = XChaCha20Poly1305::new((&*key.key).into())
    .encrypt(&XNonce::from(nonce), Payload { msg: plain, aad: &out })
    .map_err(|_| Error::msg("failed to encrypt a wallet file"))?;
  out.extend_from_slice(&sealed);
  let sum = hash(&out);
  out.extend_from_slice(&sum);
  Ok(out)
}

/// Open the bytes of a file of `kind`: its contents, and the key it is sealed
/// with.
pub fn open(
  kind: Kind,
  with: &With,
  file: &[u8],
) -> core::result::Result<(Zeroizing<Vec<u8>>, Key), Fail> {
  if !file.starts_with(MAGIC) {
    return Err(Fail::Damaged("not a wallet file"));
  }
  if file.len() < HEADER_LEN + TAG_LEN + SUM_LEN {
    return Err(Fail::Damaged("cut short"));
  }
  // Before the version, so that a changed byte there is not taken for a file
  // from a newer app.
  let (body, sum) = file.split_at(file.len() - SUM_LEN);
  if hash(body) != sum {
    return Err(Fail::Damaged("checksum"));
  }
  if body[8] < CONTAINER {
    return Err(Fail::Damaged("an unreleased format"));
  }
  if body[8] > CONTAINER || body[10] > kind.version().0 {
    return Err(Fail::Newer);
  }
  if body[9] != kind as u8 {
    return Err(Fail::Damaged("another kind of file"));
  }
  let u32_at = |at: usize| u32::from_le_bytes(body[at..at + 4].try_into().expect("4 bytes"));
  let cost = (u32_at(12), u32_at(16), u32_at(20));
  let salt: [u8; 16] = body[24..40].try_into().expect("16 bytes");
  let nonce: [u8; 24] = body[40..64].try_into().expect("24 bytes");
  let (key, refused) = match with {
    With::Password(password) => {
      // Refuse parameters a hostile file could use to exhaust memory.
      if cost.0 > 1024 * 1024 || cost.1 > 64 || cost.2 > 16 {
        return Err(Fail::Damaged("password cost"));
      }
      let key = stretch(password, &salt, cost).ok_or(Fail::Damaged("password cost"))?;
      (Key { salt, cost, key }, Fail::WrongPassword)
    }
    With::Root(root) => (Key::derived(kind, root, salt), Fail::Damaged("another wallet's file")),
    With::Key(key) => {
      (Key { salt, cost, key: Zeroizing::new(**key) }, Fail::Damaged("another key's file"))
    }
  };
  XChaCha20Poly1305::new((&*key.key).into())
    .decrypt(&XNonce::from(nonce), Payload { msg: &body[HEADER_LEN..], aad: &body[..HEADER_LEN] })
    .map(|plain| (Zeroizing::new(plain), key))
    .map_err(|_| refused)
}

pub fn read(path: &Path) -> core::result::Result<Vec<u8>, Fail> {
  fs::read(path).map_err(|e| match e.kind() {
    std::io::ErrorKind::NotFound => Fail::Missing,
    _ => Fail::Io(e.to_string()),
  })
}

/// `path` with `suffix` added to its last part.
pub fn beside(path: &Path, suffix: &str) -> PathBuf {
  let mut name = path.file_name().map(|n| n.to_os_string()).unwrap_or_default();
  name.push(suffix);
  path.with_file_name(name)
}

/// Make a rename in `dir` last through a power cut. Windows has no such call,
/// and some file systems refuse it; the rename itself has happened either way.
pub fn sync_dir(dir: &Path) {
  #[cfg(unix)]
  if let Ok(dir) = fs::File::open(dir) {
    let _ = dir.sync_all();
  }
  #[cfg(not(unix))]
  let _ = dir;
}

/// Rename, trying again for a moment on Windows, where a virus scanner or an
/// indexer that has the file open makes it fail.
pub fn rename(from: &Path, to: &Path) -> std::io::Result<()> {
  let mut result = fs::rename(from, to);
  if cfg!(windows) {
    for _ in 0..20 {
      if result.is_ok() {
        break;
      }
      std::thread::sleep(std::time::Duration::from_millis(50));
      result = fs::rename(from, to);
    }
  }
  result
}

/// The previous version of a file, which [`save`] keeps when asked to.
pub const PREVIOUS: &str = ".prev";

/// Replace `path` with `sealed`: written whole to a temporary file (`path`
/// with `temp` added), synced, and renamed over it, so a save cut short leaves
/// the file as it was. With `keep_previous`, what it replaces stays beside it
/// ([`PREVIOUS`]); there is never a moment with neither.
pub fn save(path: &Path, temp: &str, sealed: &[u8], keep_previous: bool) -> std::io::Result<()> {
  let temp = beside(path, temp);
  {
    let mut file = fs::File::create(&temp)?;
    file.write_all(sealed)?;
    file.sync_all()?;
  }
  step("written")?;
  if keep_previous {
    let kept = beside(path, ".prev.tmp");
    match fs::remove_file(&kept) {
      Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e),
      _ => {}
    }
    // A second name for the file about to be replaced, where the system allows
    // one (Android does not), else a copy. For the first save of all there is
    // none, and this one is written twice: under two names it would be one
    // file, and what damages one would damage both.
    if !path.exists() || fs::hard_link(path, &kept).is_err() {
      fs::copy(if path.exists() { path } else { &temp }, &kept)?;
      fs::OpenOptions::new().write(true).open(&kept)?.sync_all()?;
    }
    step("previous copied")?;
    rename(&kept, &beside(path, PREVIOUS))?;
    step("previous kept")?;
  }
  rename(&temp, path)?;
  step("replaced")?;
  if let Some(parent) = path.parent() {
    sync_dir(parent);
  }
  Ok(())
}

/// A point at which the tests cut a save short, as a crash would.
#[cfg(not(test))]
#[inline(always)]
pub fn step(_name: &'static str) -> std::io::Result<()> {
  Ok(())
}

#[cfg(test)]
pub use cut::step;

#[cfg(test)]
pub mod cut {
  //! Cutting work short after so many steps, on this thread.
  use std::cell::Cell;

  thread_local! {
    static LEFT: Cell<Option<usize>> = const { Cell::new(None) };
    static CUT: Cell<bool> = const { Cell::new(false) };
  }

  pub fn step(name: &'static str) -> std::io::Result<()> {
    match LEFT.get() {
      Some(0) => {
        CUT.set(true);
        Err(std::io::Error::other(format!("cut short: {name}")))
      }
      Some(n) => {
        LEFT.set(Some(n - 1));
        Ok(())
      }
      None => Ok(()),
    }
  }

  /// Run `work`, failing at its step number `steps` (from 0) and every one
  /// after. Whether it got past them all.
  pub fn after<T>(steps: usize, work: impl FnOnce() -> T) -> (T, bool) {
    CUT.set(false);
    LEFT.set(Some(steps));
    let result = work();
    LEFT.set(None);
    (result, !CUT.get())
  }
}

/// What an open is refused with while another holds the wallet's [`Lock`].
pub const ALREADY_OPEN: &str = "the wallet is already open in another copy of the app";

/// An open wallet's hold on its files: an exclusive lock on a file of its own,
/// taken before anything is read, created, migrated or deleted, and released
/// when it is dropped (or its process ends). Another process asking for it is
/// refused with [`ALREADY_OPEN`], as wallet2 refuses a keys file "opened by
/// another wallet program". Without it, two copies of the app each save their
/// whole state over the other's, and a send one recorded is gone.
///
/// The file is beside the wallet's directory, not in it: it covers the
/// directory being made and replaced, and Windows does not rename a directory
/// with an open file inside. It is empty and is left in place: deleting a
/// lock file while someone may be about to lock it lets two hold "the" lock.
///
/// Where the file system has no locks at all (some network mounts), the
/// wallet opens without one.
pub struct Lock {
  // Held for its lock; never read or written.
  _file: Option<fs::File>,
}

impl Lock {
  /// Lock the file at `path`, making it if need be.
  pub fn acquire(path: &Path) -> Result<Self> {
    let name = || path.file_name().unwrap_or_default().to_string_lossy().into_owned();
    let refused = |e| Error::new(ErrorKind::Io, format!("could not lock the wallet: {e}"));
    let file = fs::OpenOptions::new()
      .create(true)
      .truncate(false)
      .write(true)
      .open(path)
      .map_err(refused)?;
    match file.try_lock() {
      Ok(()) => Ok(Self { _file: Some(file) }),
      Err(fs::TryLockError::WouldBlock) => {
        Err(Error::new(ErrorKind::AlreadyOpen, format!("{ALREADY_OPEN}: {}", name())))
      }
      Err(fs::TryLockError::Error(e)) if e.kind() == std::io::ErrorKind::Unsupported => {
        Ok(Self::none())
      }
      Err(fs::TryLockError::Error(e)) => Err(refused(e)),
    }
  }

  /// For a wallet with no file (a view-only session held in memory).
  pub fn none() -> Self {
    Self { _file: None }
  }
}

#[cfg(test)]
mod tests {
  use super::*;
  use crate::test_support::temp_path;

  #[test]
  fn each_way_a_file_can_fail_has_its_own_answer() {
    let sealed = seal(Kind::Keys, &Key::from_password("pw").unwrap(), b"contents").unwrap();
    let with = |password: &str, file: &[u8]| {
      open(Kind::Keys, &With::Password(password), file).map(|(plain, _)| plain.to_vec())
    };
    assert_eq!(with("pw", &sealed).unwrap(), b"contents");
    assert_eq!(with("no", &sealed), Err(Fail::WrongPassword));
    assert_eq!(with("pw", b"something else entirely"), Err(Fail::Damaged("not a wallet file")));
    assert_eq!(with("pw", &sealed[..70]), Err(Fail::Damaged("cut short")));
    assert_eq!(with("pw", &sealed[..sealed.len() - 1]), Err(Fail::Damaged("checksum")));

    // Intact, from a later version: of the container, or of the contents.
    for at in [8, 10] {
      let mut newer = sealed[..sealed.len() - SUM_LEN].to_vec();
      newer[at] += 1;
      let sum = hash(&newer);
      newer.extend_from_slice(&sum);
      assert_eq!(with("pw", &newer), Err(Fail::Newer));
    }
    // A later minor version is read.
    let mut minor = sealed[..sealed.len() - SUM_LEN].to_vec();
    minor[11] += 1;
    let sum = hash(&minor);
    minor.extend_from_slice(&sum);
    // (Not opened here: the header is sealed with the contents, so only the
    // app that wrote it could have changed it.)
    assert_eq!(with("pw", &minor), Err(Fail::WrongPassword));

    // Whatever byte changes, it is damage: never a wrong password, never a
    // newer version, never contents.
    for at in 0..sealed.len() {
      let mut bad = sealed.clone();
      bad[at] ^= 1;
      assert!(matches!(with("pw", &bad), Err(Fail::Damaged(_))), "byte {at}");
    }
  }

  #[test]
  fn files_sealed_from_the_root_open_with_it_or_with_their_own_key() {
    let (root, other) = ([1; 32], [2; 32]);
    let key = Key::derived_new(Kind::Records, &root);
    let sealed = seal(Kind::Records, &key, b"r").unwrap();
    let with = |kind, with: With| open(kind, &with, &sealed).map(|(plain, _)| plain.to_vec());
    assert_eq!(with(Kind::Records, With::Root(&root)).unwrap(), b"r");
    assert_eq!(with(Kind::Records, With::Key(key.secret())).unwrap(), b"r");
    assert!(matches!(with(Kind::Records, With::Root(&other)), Err(Fail::Damaged(_))));
    assert!(matches!(with(Kind::Scan, With::Root(&root)), Err(Fail::Damaged(_))));
    // Another file of the same wallet has another key, and so does each kind.
    assert_ne!(Key::derived_new(Kind::Records, &root).secret(), key.secret());
    assert_ne!(Key::derived(Kind::Scan, &root, key.salt).secret(), key.secret());
  }

  #[test]
  fn a_save_cut_short_leaves_the_old_file_or_the_new_and_always_a_previous_one() {
    let dir = temp_path("oxide-file-test");
    fs::create_dir(&dir).unwrap();
    let path = dir.join("records");
    let mut steps = 0;
    loop {
      for name in ["records", "records.prev"] {
        fs::write(dir.join(name), b"old").unwrap();
      }
      let (result, finished) = cut::after(steps, || save(&path, ".tmp", b"new", true));
      let now = fs::read(&path).unwrap();
      let previous = fs::read(beside(&path, PREVIOUS)).unwrap();
      assert!(now == b"old" || now == b"new", "step {steps}");
      assert_eq!(previous, b"old", "step {steps}");
      assert_eq!(result.is_ok(), finished);
      // The next save is not in the way of what was left.
      save(&path, ".tmp", b"next", true).unwrap();
      assert_eq!(fs::read(&path).unwrap(), b"next");
      if finished {
        break;
      }
      steps += 1;
    }
    assert_eq!(steps, 4);

    // The first save of all leaves both.
    let first = dir.join("first");
    save(&first, ".tmp", b"one", true).unwrap();
    assert_eq!(fs::read(beside(&first, PREVIOUS)).unwrap(), b"one");
    fs::remove_dir_all(&dir).unwrap();
  }
}
