//! The encrypted wallet file.
//!
//! ```text
//! magic "MOXWALLT" | version u8 | m_cost u32 | t_cost u32 | p_cost u32 | salt [16] | nonce [24] | ciphertext
//! ```
//!
//! The password goes through Argon2id; the contents (the JSON of
//! `state::WalletData`) are sealed with XChaCha20-Poly1305, with the whole
//! header as associated data, so a changed parameter or salt fails to open
//! rather than opening under weaker settings. A fresh nonce is drawn for every
//! save. Writes go to a temporary file that is synced and renamed over the
//! wallet, so a save cut short leaves the previous file intact.
//!
//! An open wallet holds a lock on `<file>.lock` ([`Lock`]), as wallet2 locks
//! its keys file: a second copy of the app is refused the wallet, rather than
//! each saving over what the other recorded. A background copy has one more
//! writer, the main wallet beside it, which saves through a temporary file of
//! its own name ([`write_from_main`]), so no two writers share one.
//!
//! The derived key is kept (zeroized on drop) so routine saves do not rerun
//! Argon2; changing the password draws a new salt.

use std::{
  fs,
  io::Write as _,
  path::{Path, PathBuf},
};

use argon2::{Algorithm, Argon2, Block, Params, Version};
use chacha20poly1305::{
  aead::{Aead as _, KeyInit as _, Payload},
  XChaCha20Poly1305, XNonce,
};
use rand_core::{OsRng, RngCore as _};
use serde::{Deserialize, Serialize};
use zeroize::Zeroizing;

use crate::error::{Error, ErrorKind, Result};

const MAGIC: &[u8; 8] = b"MOXWALLT";
const VERSION: u8 = 1;
const HEADER_LEN: usize = 8 + 1 + 12 + 16 + 24;

// Argon2id, 32 MiB, 3 passes: a little under a second on a phone.
const M_COST: u32 = 32 * 1024;
const T_COST: u32 = 3;
const P_COST: u32 = 1;

pub struct FileKey {
  m_cost: u32,
  t_cost: u32,
  p_cost: u32,
  salt: [u8; 16],
  key: Zeroizing<[u8; 32]>,
}

impl FileKey {
  /// Argon2id over `password`. Its working memory is ours and wiped before
  /// it is freed: `hash_password_into` frees its own unwiped, and the last
  /// block left in it is what the key is computed from.
  fn derive(password: &str, m_cost: u32, t_cost: u32, p_cost: u32, salt: [u8; 16]) -> Result<Self> {
    let params = Params::new(m_cost, t_cost, p_cost, Some(32))
      .map_err(|e| Error::msg(format!("argon2 parameters: {e}")))?;
    let mut memory = Zeroizing::new(vec![Block::default(); params.block_count()]);
    let mut key = Zeroizing::new([0u8; 32]);
    Argon2::new(Algorithm::Argon2id, Version::V0x13, params)
      .hash_password_into_with_memory(password.as_bytes(), &salt, key.as_mut(), &mut *memory)
      .map_err(|e| Error::msg(format!("argon2: {e}")))?;
    Ok(Self { m_cost, t_cost, p_cost, salt, key })
  }

  /// A key for a new file (or a new password): fresh salt, current parameters.
  pub fn new(password: &str) -> Result<Self> {
    let mut salt = [0u8; 16];
    OsRng.fill_bytes(&mut salt);
    Self::derive(password, M_COST, T_COST, P_COST, salt)
  }

  /// Whether `password` is the one this key was derived from (re-derived with
  /// the same salt and parameters, compared in constant time).
  pub fn verify(&self, password: &str) -> Result<bool> {
    use subtle::ConstantTimeEq as _;
    let again = Self::derive(password, self.m_cost, self.t_cost, self.p_cost, self.salt)?;
    Ok(bool::from(again.key.as_slice().ct_eq(self.key.as_slice())))
  }

  pub fn to_record(&self) -> FileKeyRecord {
    FileKeyRecord {
      m_cost: self.m_cost,
      t_cost: self.t_cost,
      p_cost: self.p_cost,
      salt: hex::encode(self.salt),
      key: Zeroizing::new(hex::encode(*self.key)),
    }
  }

  /// Decoded straight into wiped memory: `hex::decode` would leave the key
  /// in a temporary `Vec`.
  pub fn from_record(record: &FileKeyRecord) -> Result<Self> {
    let mut salt = [0u8; 16];
    hex::decode_to_slice(&record.salt, &mut salt)
      .map_err(|_| Error::msg("schema: corrupt background key salt"))?;
    let mut key = Zeroizing::new([0u8; 32]);
    hex::decode_to_slice(record.key.as_str(), key.as_mut())
      .map_err(|_| Error::msg("schema: corrupt background key"))?;
    Ok(Self { m_cost: record.m_cost, t_cost: record.t_cost, p_cost: record.p_cost, salt, key })
  }

  fn header(&self, nonce: &[u8; 24]) -> Vec<u8> {
    let mut header = Vec::with_capacity(HEADER_LEN);
    header.extend_from_slice(MAGIC);
    header.push(VERSION);
    header.extend_from_slice(&self.m_cost.to_le_bytes());
    header.extend_from_slice(&self.t_cost.to_le_bytes());
    header.extend_from_slice(&self.p_cost.to_le_bytes());
    header.extend_from_slice(&self.salt);
    header.extend_from_slice(nonce);
    header
  }
}

/// Whether `path` holds a wallet file of this format.
pub fn exists(path: &Path) -> bool {
  let Ok(mut file) = fs::File::open(path) else { return false };
  let mut magic = [0u8; 8];
  std::io::Read::read_exact(&mut file, &mut magic).is_ok() && &magic == MAGIC
}

struct Header {
  m_cost: u32,
  t_cost: u32,
  p_cost: u32,
  salt: [u8; 16],
  nonce: [u8; 24],
}

fn parse(path: &Path) -> Result<(Vec<u8>, Header)> {
  let bytes = fs::read(path)
    .map_err(|e| Error::msg(format!("unable to open wallet file {}: {e}", path.display())))?;
  if bytes.len() < HEADER_LEN + 16 || &bytes[..8] != MAGIC {
    return Err(Error::msg("unable to open wallet file: not a monero-oxide wallet file"));
  }
  if bytes[8] != VERSION {
    return Err(Error::msg(format!("unable to open wallet file: unknown version {}", bytes[8])));
  }
  let u32_at = |at: usize| u32::from_le_bytes(bytes[at..at + 4].try_into().expect("4 bytes"));
  let (m_cost, t_cost, p_cost) = (u32_at(9), u32_at(13), u32_at(17));
  // Refuse parameters a damaged or hostile file could use to exhaust memory.
  if m_cost > 1024 * 1024 || t_cost > 64 || p_cost > 16 {
    return Err(Error::msg("unable to open wallet file: implausible key-derivation parameters"));
  }
  let salt: [u8; 16] = bytes[21..37].try_into().expect("16 bytes");
  let nonce: [u8; 24] = bytes[37..61].try_into().expect("24 bytes");
  Ok((bytes, Header { m_cost, t_cost, p_cost, salt, nonce }))
}

fn decrypt(bytes: &[u8], header: &Header, key: &FileKey) -> Result<Zeroizing<Vec<u8>>> {
  let cipher = XChaCha20Poly1305::new(key.key.as_ref().into());
  cipher
    .decrypt(
      XNonce::from_slice(&header.nonce),
      Payload { msg: &bytes[HEADER_LEN..], aad: &bytes[..HEADER_LEN] },
    )
    .map(Zeroizing::new)
    .map_err(|_| Error::msg("failed to decrypt wallet file (wrong password or damaged file)"))
}

/// Open and decrypt `path`. A wrong password and a damaged file both fail to
/// decrypt and are reported alike ("failed to decrypt"), as no format can
/// tell them apart.
pub fn read(path: &Path, password: &str) -> Result<(Zeroizing<Vec<u8>>, FileKey)> {
  let (bytes, header) = parse(path)?;
  let key = FileKey::derive(password, header.m_cost, header.t_cost, header.p_cost, header.salt)?;
  Ok((decrypt(&bytes, &header, &key)?, key))
}

/// Open `path` with a key already derived (the main wallet reading its
/// background copy, whose password it never holds). The file must have been
/// written under this key's salt and parameters.
pub fn read_with_key(path: &Path, key: &FileKey) -> Result<Zeroizing<Vec<u8>>> {
  let (bytes, header) = parse(path)?;
  if (header.m_cost, header.t_cost, header.p_cost, header.salt)
    != (key.m_cost, key.t_cost, key.p_cost, key.salt)
  {
    return Err(Error::msg("wallet file was written under another key"));
  }
  decrypt(&bytes, &header, key)
}

/// A [`FileKey`] as stored inside another encrypted file: the main wallet
/// keeps its background copy's key this way, as wallet2 keeps the background
/// cache key in the main keys file.
#[derive(Clone, Serialize, Deserialize)]
pub struct FileKeyRecord {
  m_cost: u32,
  t_cost: u32,
  p_cost: u32,
  salt: String,
  key: Zeroizing<String>,
}

/// The temporary file a save is written to before it replaces `path`: this
/// name for the wallet that has `path` open (it holds the file's [`Lock`], so
/// it is the only one).
const TEMP: &str = ".oxide-tmp";
/// And this one for the main wallet's saves of its background copy, which an
/// unattended run may have open, and be saving, at the same moment. Each
/// writer renames a whole file into place, so the copy is always one or the
/// other's, never a mix of both.
const TEMP_FROM_MAIN: &str = ".oxide-tmp-main";
const LOCK: &str = ".lock";

fn beside(path: &Path, suffix: &str) -> PathBuf {
  let mut name = path.file_name().map(|n| n.to_os_string()).unwrap_or_default();
  name.push(suffix);
  path.with_file_name(name)
}

/// Delete the wallet file at `path` and any save of it cut short; a file that
/// is not there is no error.
pub fn remove(path: &Path) -> Result<()> {
  for file in [path.to_path_buf(), beside(path, TEMP), beside(path, TEMP_FROM_MAIN)] {
    match fs::remove_file(&file) {
      Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e.into()),
      _ => {}
    }
  }
  Ok(())
}

/// Encrypt `plaintext` under `key` and replace `path` with it atomically. For
/// the wallet that has `path` open.
pub fn write(path: &Path, key: &FileKey, plaintext: &[u8]) -> Result<()> {
  write_through(path, TEMP, key, plaintext)
}

/// As [`write`], for the main wallet saving its background copy at `path`.
pub fn write_from_main(path: &Path, key: &FileKey, plaintext: &[u8]) -> Result<()> {
  write_through(path, TEMP_FROM_MAIN, key, plaintext)
}

fn write_through(path: &Path, temp: &str, key: &FileKey, plaintext: &[u8]) -> Result<()> {
  let mut nonce = [0u8; 24];
  OsRng.fill_bytes(&mut nonce);
  let header = key.header(&nonce);
  let cipher = XChaCha20Poly1305::new(key.key.as_ref().into());
  let ciphertext = cipher
    .encrypt(XNonce::from_slice(&nonce), Payload { msg: plaintext, aad: &header })
    .map_err(|_| Error::msg("failed to encrypt wallet file"))?;

  let temp = beside(path, temp);
  {
    let mut file = fs::File::create(&temp)?;
    file.write_all(&header)?;
    file.write_all(&ciphertext)?;
    file.sync_all()?;
  }
  fs::rename(&temp, path)?;
  if let Some(parent) = path.parent() {
    if let Ok(dir) = fs::File::open(parent) {
      let _ = dir.sync_all();
    }
  }
  Ok(())
}

/// What an open is refused with while another holds the wallet's [`Lock`].
/// Worded so that nothing in `MoneroWallet` reads it as a damaged file (which
/// it deletes and rebuilds from the seed): none of "decrypt", "schema" or
/// "unable to open wallet file".
pub const ALREADY_OPEN: &str = "the wallet is already open in another copy of the app";

/// An open wallet's hold on its file: an exclusive lock on `<file>.lock`,
/// taken when the wallet is opened or created and released when it is
/// dropped (or its process ends). Another process asking for it is refused
/// with [`ALREADY_OPEN`], as wallet2 refuses a keys file "opened by another
/// wallet program". Without it, two copies of the app each save their whole
/// state over the other's, and a send one recorded is gone from the file.
///
/// The lock is on a file of its own because the wallet file is replaced by
/// every save (a lock on it would go with the old file), and so that Windows,
/// where a lock stops other handles reading, never has one on the wallet.
/// That file is empty and is left in place: deleting a lock file while
/// someone may be about to lock it lets two hold "the" lock.
///
/// Where the file system has no locks at all (some network mounts), the
/// wallet opens without one, as it always did before there was a lock.
pub struct Lock {
  // Held for its lock; never read or written.
  _file: Option<fs::File>,
}

impl Lock {
  pub fn acquire(path: &Path) -> Result<Self> {
    let name = || path.file_name().unwrap_or_default().to_string_lossy().into_owned();
    let file = fs::OpenOptions::new()
      .create(true)
      .truncate(false)
      .write(true)
      .open(beside(path, LOCK))
      .map_err(|e| Error::msg(format!("could not lock the wallet {}: {e}", name())))?;
    match file.try_lock() {
      Ok(()) => Ok(Self { _file: Some(file) }),
      Err(fs::TryLockError::WouldBlock) => {
        Err(Error::new(ErrorKind::AlreadyOpen, format!("{ALREADY_OPEN}: {}", name())))
      }
      Err(fs::TryLockError::Error(e)) if e.kind() == std::io::ErrorKind::Unsupported => {
        Ok(Self::none())
      }
      Err(fs::TryLockError::Error(e)) => {
        Err(Error::msg(format!("could not lock the wallet {}: {e}", name())))
      }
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

  #[test]
  fn round_trip_and_wrong_password() {
    let dir = std::env::temp_dir().join(format!("moxwallet-test-{}", std::process::id()));
    fs::create_dir_all(&dir).unwrap();
    let path = dir.join("w");
    let key = FileKey::new("pw").unwrap();
    write(&path, &key, b"hello").unwrap();
    assert!(exists(&path));
    let (plain, _) = read(&path, "pw").unwrap();
    assert_eq!(plain.as_slice(), b"hello");
    let err = read(&path, "nope").err().unwrap();
    assert!(err.message.contains("decrypt"));

    // The record round-trips, reads the file without the password, and
    // verifies the password.
    let again = FileKey::from_record(&key.to_record()).unwrap();
    assert_eq!(read_with_key(&path, &again).unwrap().as_slice(), b"hello");
    assert!(again.verify("pw").unwrap());
    assert!(!again.verify("other").unwrap());
    assert!(read_with_key(&path, &FileKey::new("pw").unwrap()).is_err());
    fs::remove_dir_all(&dir).unwrap();
  }
}
