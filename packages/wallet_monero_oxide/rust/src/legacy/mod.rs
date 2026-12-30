//! Reading the wallet files the apps kept before this backend: wallet2's
//! (`<name>.keys` and its cache `<name>`, written by node mode) and LWSF's
//! (`<name>`, written by light-wallet mode).
//!
//! Such a file may hold the only copy of a seed, and always holds what a seed
//! cannot bring back: the keys and recipients of past sends, notes and
//! attributes. So this is a reader and nothing else. It takes bytes, never a
//! path, and never writes; what it cannot read exactly it refuses, saying
//! which kind of failure it is ([`Fail`]), so that the caller can leave the
//! file where it is.
//!
//! - Every length in a file is checked against the bytes left before it is
//!   used, nesting has a limit, and sums are checked: a damaged file is an
//!   error, never a panic, a hang or a large allocation.
//! - Neither the spend key, the seed, its passphrase, the password nor a key
//!   made from it is left behind: each is read from a wiped buffer into one
//!   sized once, on a thread whose stack is wiped (`secret.rs`). [`Legacy`]
//!   itself is returned by value, so callers should be on such a thread too.
//! - The private keys returned always match the wallet's address, and a stored
//!   Polyseed always produces the spend key. LWSF's file is authenticated as a
//!   whole. wallet2's are not, so its cache is used only as far as it can be
//!   checked: see [`Scan`] for what is proven and what is not.
//!
//! Both formats were written by C++ that defines them only in code: wallet2's
//! `wallet2.h` (`BEGIN_SERIALIZE_OBJECT`), with monero_c's Polyseed patch, and
//! LWSF's `backend.cpp` (`map_account`).

// Until the migration calls it.
mod lwsf;
#[cfg(test)]
pub mod tests;
mod wallet2;

use std::collections::BTreeMap;

use curve25519_dalek::{constants::ED25519_BASEPOINT_TABLE, scalar::Scalar as DScalar};
use zeroize::Zeroizing;

use crate::{
  kdf::pbkdf2_sha256,
  keys::{dscalar, network_from, AccountKeys},
  secret::on_clean_thread,
};

/// Why a file was not read. The migration acts on the kind, never on the text,
/// which is for logs and holds nothing from inside the file.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Fail {
  /// Certainly some other kind of file.
  NotThisFormat,
  /// It decrypts to nonsense, and neither format can say which of the two it
  /// is.
  WrongPasswordOrDamaged,
  /// The password is right, or was not needed to tell, and the contents are
  /// cut short, contradict themselves or do not belong to the keys.
  Damaged(String),
  /// Understood, and refused on purpose: a kind of wallet the apps never made,
  /// or a version newer (or much older) than any they shipped with.
  Unsupported(String),
}

pub type Result<T> = std::result::Result<T, Fail>;

fn damaged<T>(what: impl Into<String>) -> Result<T> {
  Err(Fail::Damaged(what.into()))
}

fn unsupported<T>(what: impl Into<String>) -> Result<T> {
  Err(Fail::Unsupported(what.into()))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Source {
  Wallet2,
  Lwsf,
}

/// One old wallet, as read. Hashes, keys and key images are raw bytes.
#[cfg_attr(test, derive(Clone, PartialEq))]
pub struct Legacy {
  pub source: Source,
  /// 0 mainnet, 1 testnet, 2 stagenet.
  pub network: u8,
  pub spend: Zeroizing<[u8; 32]>,
  pub view: Zeroizing<[u8; 32]>,
  pub spend_public: [u8; 32],
  /// The Polyseed the wallet was made from, in tevador's 32-byte storage form.
  /// Proven to produce `spend`, but for its checksum (the low 11 bits of the
  /// last two bytes), which follows from the rest.
  pub polyseed: Option<Zeroizing<[u8; 32]>>,
  /// The Polyseed alone does not give this wallet: a passphrase was set, or the
  /// phrase itself is an encrypted one. (`polyseed` is still proven, with the
  /// stored passphrase.) Of 25 words' passphrase neither format keeps a trace.
  pub polyseed_passphrase: bool,
  /// Of the 25 words or the Polyseed, as stored: for a Polyseed, the language's
  /// name in that language ("English", "español"). Empty if never set.
  pub language: String,
  /// The lowest height the file gives for the start of the scan. `None` or 0:
  /// not recorded.
  pub restore_height: Option<u64>,
  pub attributes: BTreeMap<String, String>,
  /// Transactions this wallet spent in, mined or not. Those found by a scan
  /// rather than sent from this file have no recipients or transaction keys.
  pub sends: Vec<Send>,
  /// Keys of transactions `sends` does not have: wallet2 forgets a send when a
  /// reorganization takes it off the chain, but not its key.
  pub other_tx_keys: Vec<([u8; 32], TxKeys)>,
  /// The highest subaddress of account 0 paid, spent from or handed out.
  pub highest_subaddress: u32,
  pub notes: BTreeMap<[u8; 32], String>,
  /// Payments to this wallet that were not mined yet when it was saved.
  pub pool: Vec<PoolPayment>,
  /// wallet2's scan, if there was a cache to read; LWSF leaves scanning to the
  /// server.
  ///
  /// `Err`, for either format: the keys above are good, and the rest of the
  /// file is not. If it could be read to its end all the same, everything but
  /// the outputs is here; otherwise all of it is empty.
  pub scan: Option<Result<Scan>>,
}

/// A transaction this wallet spent in.
#[cfg_attr(test, derive(Clone, PartialEq))]
pub struct Send {
  pub tx: [u8; 32],
  pub tx_keys: TxKeys,
  /// Address and amount. LWSF before October 2026 recorded a sweep's amount
  /// before settling its fee, so it can be off by the difference.
  pub destinations: Vec<(String, u64)>,
  pub fee: u64,
  /// What came back to this wallet; 0 if not recorded.
  pub change: u64,
  pub key_images: Vec<[u8; 32]>,
  /// Key image and ring, as absolute output indexes in ascending order. LWSF
  /// may drop them once the server lists the transaction.
  pub rings: Vec<([u8; 32], Vec<u64>)>,
  /// Unix seconds: of the block if mined, else when it was sent or first seen.
  pub timestamp: u64,
  /// The block it was mined in.
  pub mined: Option<u64>,
  /// Given up on by the old wallet, which counted its inputs as unspent.
  pub failed: bool,
  /// 8 or 32 bytes, or none.
  pub payment_id: Vec<u8>,
}

/// The keys that prove a payment, in the form their format has them.
#[cfg_attr(test, derive(Clone, PartialEq))]
pub enum TxKeys {
  /// wallet2: `r`, then one for each output if a subaddress needed them.
  /// Empty: not recorded.
  Shared(Vec<Zeroizing<[u8; 32]>>),
  /// LWSF: one for each of `destinations`, in their order.
  PerDestination(Vec<Zeroizing<[u8; 32]>>),
}

/// A payment to this wallet, seen in the pool.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PoolPayment {
  pub tx: [u8; 32],
  pub amount: u64,
  /// The output paid. wallet2 records only a sum for each subaddress.
  pub key: Option<[u8; 32]>,
  /// Unix seconds.
  pub seen: u64,
  pub account: u32,
  pub subaddress: u32,
}

/// What wallet2's own scan found, from its cache.
///
/// The cache is encrypted but not authenticated: a flipped bit on disk is a
/// flipped bit in the contents. What makes it usable is checked, output by
/// output, against the keys:
///
/// - each output's key is this wallet's, at the subaddress stored, given its
///   transaction's public key (which yields `key_offset`);
/// - each key image is recomputed from the spend key and equals the stored one;
/// - amounts that are public (coinbase, and before RingCT) are the
///   transaction's own;
/// - masks are the ones Monero has derived from the output's shared secret
///   since March 2019. An older RingCT output's was chosen by the sender.
///
/// The rest is proven by nothing, only compared with what else the cache says
/// of it: a hidden amount, with the payments, change and spends wallet2 listed
/// beside it; whether an output is spent and at which height, with the sends; a
/// global index, with its neighbours' and, once spent, its ring. Taken as
/// stored: `frozen`, times, fees, payment IDs, unlock times (part of a
/// transaction whose hash cannot be recomputed from what is kept), and the block
/// hashes. `next_height` is only known to be past every transaction and not far
/// past the first output; if it is wrong, so are the heights of `recent`, which
/// is what to compare with the chain before going on from it. A wrong amount or
/// global index can lose nothing, since it makes no valid transaction.
#[cfg_attr(test, derive(Clone, PartialEq))]
pub struct Scan {
  /// The next block to scan: the number of blocks wallet2 had processed.
  pub next_height: u64,
  /// Height and hash of the newest blocks, oldest first.
  pub recent: Vec<(u64, [u8; 32])>,
  /// As stored, all of them.
  pub outputs: Vec<Output>,
  /// Mined transactions, by hash.
  pub txs: Vec<ChainTx>,
}

/// An output this wallet owns or owned.
#[cfg_attr(test, derive(Clone, PartialEq))]
pub struct Output {
  pub tx: [u8; 32],
  pub index: u64,
  /// Among RingCT outputs, or, if not `ringct`, among outputs of its amount.
  pub global_index: u64,
  pub amount: u64,
  pub height: u64,
  pub coinbase: bool,
  pub ringct: bool,
  pub unlock_time: u64,
  pub account: u32,
  pub subaddress: u32,
  pub key: [u8; 32],
  /// What is added to the spend key to spend it.
  pub key_offset: Zeroizing<[u8; 32]>,
  /// The commitment's mask; 1 where the amount is public.
  pub mask: Zeroizing<[u8; 32]>,
  pub key_image: [u8; 32],
  /// The height it was spent at; 0: by one of the sends under way. (wallet2 may
  /// also have left such an output unspent: go by those sends' key images.)
  pub spent: Option<u64>,
  #[allow(dead_code)] // No released app froze one or could undo it: read, and not acted on.
  pub frozen: bool,
  /// Of the payment it came in: 8 or 32 bytes, or none.
  pub payment_id: Vec<u8>,
}

/// A mined transaction that paid this wallet or spent from it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ChainTx {
  pub tx: [u8; 32],
  pub height: u64,
  /// Unix seconds.
  pub timestamp: u64,
  pub fee: u64,
}

/// Read a wallet2 wallet: its keys file and, if there is one, its cache.
///
/// An error is about the keys file. A cache that is damaged, unknown or
/// another wallet's is not one: the keys come back with it in
/// [`Legacy::scan`].
pub fn read_wallet2(keys_file: &[u8], cache: Option<&[u8]>, password: &str) -> Result<Legacy> {
  on_clean_thread(|| wallet2::read(keys_file, cache, password))
}

/// Read an LWSF wallet file. (LWSF saves through `<name>.new` and prefers it if
/// it is there; which file to read is the caller's to choose.)
pub fn read_lwsf(file: &[u8], password: &str) -> Result<Legacy> {
  on_clean_thread(|| lwsf::read(file, password))
}

/// What is left of a file, or of a part of one.
#[derive(Clone)]
struct Reader<'a> {
  rest: &'a [u8],
}

impl<'a> Reader<'a> {
  fn new(rest: &'a [u8]) -> Self {
    Self { rest }
  }

  fn take(&mut self, len: usize) -> Result<&'a [u8]> {
    if len > self.rest.len() {
      return damaged("cut short");
    }
    let (taken, rest) = self.rest.split_at(len);
    self.rest = rest;
    Ok(taken)
  }

  fn array<const N: usize>(&mut self) -> Result<[u8; N]> {
    Ok(self.take(N)?.try_into().expect("N bytes"))
  }

  /// 32 secret bytes, straight into wiped memory.
  fn secret(&mut self) -> Result<Zeroizing<[u8; 32]>> {
    let mut out = Zeroizing::new([0; 32]);
    out.copy_from_slice(self.take(32)?);
    Ok(out)
  }

  fn u8(&mut self) -> Result<u8> {
    Ok(self.array::<1>()?[0])
  }

  /// `len`, if that many items of at least `per_item` bytes fit in what is
  /// left.
  fn fits(&self, len: u64, per_item: usize) -> Result<usize> {
    match usize::try_from(len) {
      Ok(len) if len <= self.rest.len() / per_item.max(1) => Ok(len),
      _ => damaged(format!("a length of {len} with {} bytes left", self.rest.len())),
    }
  }

  fn finish(&self, what: &str) -> Result<()> {
    if self.rest.is_empty() {
      Ok(())
    } else {
      damaged(format!("{} bytes after {what}", self.rest.len()))
    }
  }
}

/// `bytes` as text. Both apps wrote only UTF-8.
fn text(bytes: &[u8]) -> Result<&str> {
  std::str::from_utf8(bytes).or_else(|_| damaged("text that is not UTF-8"))
}

/// A payment ID as [`Send`] and [`Output`] have it, from the 8 or 32 bytes
/// stored: a short one may be stored in 32 bytes, and none as zeros.
fn payment_id(stored: &[u8]) -> Vec<u8> {
  let is_zero = |bytes: &[u8]| bytes.iter().all(|b| *b == 0);
  if is_zero(stored) {
    vec![]
  } else if stored.len() == 32 && is_zero(&stored[8..]) {
    stored[..8].to_vec()
  } else {
    stored.to_vec()
  }
}

/// The offsets of an input's ring as absolute output indexes. Each is stored as
/// its distance from the one before.
fn absolute(offsets: Vec<u64>) -> Result<Vec<u64>> {
  let mut at = 0u64;
  let step = |offset| {
    at = at.checked_add(offset).ok_or_else(|| Fail::Damaged("a ring past 64 bits".to_owned()))?;
    Ok(at)
  };
  offsets.into_iter().map(step).collect()
}

/// CryptoNight v0, which both formats' libraries hash passwords and seed
/// passphrases with. Its 2 MiB of working memory is not wiped by the crate, but
/// is by our allocator when it is freed; what it leaves on the stack, by the
/// caller's clean thread.
fn cryptonight(data: &[u8]) -> Zeroizing<[u8; 32]> {
  Zeroizing::new(cuprate_cryptonight::cryptonight_hash_v0(data))
}

/// The keys as this backend holds them, if they are those of the address with
/// `spend_public` and `view_public`.
fn account(
  network: u8,
  spend: &Zeroizing<[u8; 32]>,
  view: &Zeroizing<[u8; 32]>,
  spend_public: &[u8; 32],
  view_public: &[u8; 32],
) -> Result<AccountKeys> {
  let matches = |secret: &Zeroizing<[u8; 32]>, public: &[u8; 32]| {
    dscalar(**secret).is_ok_and(|secret| {
      let secret = Zeroizing::new(secret);
      (&*secret * ED25519_BASEPOINT_TABLE).compress().to_bytes() == *public
    })
  };
  if !matches(spend, spend_public) || !matches(view, view_public) {
    return damaged("the private keys are not the address's");
  }
  let network =
    network_from(network.into()).or_else(|_| unsupported(format!("network {network}")))?;
  AccountKeys::from_secrets(spend.clone(), view.clone(), network)
    .or_else(|_| damaged("unusable keys"))
}

/// Check that `stored`, a Polyseed in its storage form, is where the private
/// key `spend` comes from. Returns whether it takes more than the phrase to get
/// there ([`Legacy::polyseed_passphrase`]).
///
/// The `polyseed` crate has no reader for this form, and drops the bit that
/// marks an encrypted phrase, which goes into the key; so the key is derived
/// here, as tevador's `polyseed_load` and `polyseed_keygen` do.
fn check_polyseed(stored: &[u8; 32], passphrase: &[u8], spend: &[u8; 32]) -> Result<bool> {
  /// Set in an encrypted phrase; the other four features are not in use.
  const ENCRYPTED: u16 = 1 << 4;
  let (header, rest) = stored.split_at(8);
  let extra = u16::from_le_bytes([rest[0], rest[1]]);
  let (birthday, features) = (extra & 0x3ff, extra >> 10);
  // 150 bits of secret in 19 bytes, a byte of ones, and the checksum's 11 bits
  // under a fixed 0x7000.
  let secret = &rest[2..21];
  let well_formed = header == b"POLYSEED".as_slice()
    && features & !ENCRYPTED == 0
    && secret[18] & 0xc0 == 0
    && rest[21] == 0xff
    && rest[23] & 0xf8 == 0x70;
  if !well_formed {
    return damaged("not a stored Polyseed");
  }

  let mut padded = Zeroizing::new([0; 32]);
  padded[..19].copy_from_slice(secret);
  let mut salt = [0; 32];
  salt[..12].copy_from_slice(b"POLYSEED key");
  salt[13..16].fill(0xff);
  // 16 .. 20 is the coin: Monero's is 0.
  salt[20..22].copy_from_slice(&birthday.to_le_bytes());
  salt[24..26].copy_from_slice(&features.to_le_bytes());
  let mut key = Zeroizing::new([0; 32]);
  pbkdf2_sha256(padded.as_slice(), &salt, 10_000, key.as_mut_slice());

  let mut key = Zeroizing::new(DScalar::from_bytes_mod_order(*key));
  if !passphrase.is_empty() {
    // cryptonote::decrypt_key
    *key -= DScalar::from_bytes_mod_order(*cryptonight(passphrase));
  }
  if *Zeroizing::new(key.to_bytes()) != *spend {
    return damaged("the stored Polyseed is not the spend key's");
  }
  Ok(!passphrase.is_empty() || features == ENCRYPTED)
}
