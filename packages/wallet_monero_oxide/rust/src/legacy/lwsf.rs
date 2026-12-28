//! LWSF's one file.
//!
//! ```text
//! "lwsf-wallet-1.0" | msgpack { cipher, pwhasher, salt, nonce, epayload, iterations, memory }
//! ```
//!
//! `epayload` is ChaCha20-Poly1305 (IETF) under Argon2id(password), over a
//! msgpack map: the keys, the Polyseed, and every transaction the server listed
//! or the wallet sent. The whole is authenticated, so what decrypts is what was
//! written; the checks here are against a layout this does not know.
//!
//! The layout has not changed since before the first release that wrote one:
//! `poly` came in July 2025, and fields equal to their default are left out.
//! Unknown fields are skipped, as LWSF does.

use std::collections::BTreeMap;

use argon2::{Algorithm, Argon2, Block, Params, Version};
use chacha20poly1305::{
  aead::{Aead as _, KeyInit as _},
  ChaCha20Poly1305, Nonce,
};
use zeroize::Zeroizing;

use super::{
  account, check_polyseed, damaged, payment_id, text, unsupported, wallet2::Prefix, Fail, Legacy,
  PoolPayment, Reader, Result, Send, Source, TxKeys,
};

type Hash = [u8; 32];
type Secret = Zeroizing<[u8; 32]>;
/// In its storage form, and the passphrase.
type StoredPolyseed = (Secret, Zeroizing<Vec<u8>>);
/// Address and amount, and in the same order the keys.
type Transfers = (Vec<(String, u64)>, Vec<Secret>);

pub(super) const MAGIC: &[u8] = b"lwsf-wallet-1.0";

pub(super) fn read(file: &[u8], password: &str) -> Result<Legacy> {
  open(&decrypt(file, password)?)
}

/// The wallet in a decrypted file.
pub(super) fn open(plain: &[u8]) -> Result<Legacy> {
  let stored = Account::read(plain)?;
  account(stored.network, &stored.spend, &stored.view, &stored.spend_public, &stored.view_public)?;
  let polyseed_passphrase = match &stored.polyseed {
    Some((seed, passphrase)) => check_polyseed(seed, passphrase, &stored.spend)?,
    None => false,
  };

  let mut out = Legacy {
    source: Source::Lwsf,
    network: stored.network,
    spend: stored.spend,
    view: stored.view,
    spend_public: stored.spend_public,
    polyseed: stored.polyseed.map(|(seed, _)| seed),
    polyseed_passphrase,
    language: stored.language,
    restore_height: stored.restore_height,
    attributes: BTreeMap::new(),
    sends: vec![],
    other_tx_keys: vec![],
    highest_subaddress: 0,
    notes: BTreeMap::new(),
    pool: vec![],
    scan: None,
  };
  // The keys are good; do not lose them to anything in the rest.
  match History::read(stored.rest) {
    Ok(history) => {
      out.attributes = history.attributes;
      out.sends = history.sends;
      out.highest_subaddress = history.highest_subaddress;
      out.notes = history.notes;
      out.pool = history.pool;
    }
    Err(fail) => out.scan = Some(Err(fail)),
  }
  Ok(out)
}

/// The file's contents, decrypted.
fn decrypt(file: &[u8], password: &str) -> Result<Zeroizing<Vec<u8>>> {
  /// The only memory size LWSF has ever used, 7 MiB. Not taken from the file: a
  /// flipped bit there could ask for gigabytes.
  const MEMORY: u64 = 7 << 20;
  /// The fewest passes LWSF makes (the apps never asked for more), and more
  /// than any caller would wait for.
  const PASSES: std::ops::RangeInclusive<u64> = 5..=64;

  let Some(sealed) = file.strip_prefix(MAGIC) else {
    return if MAGIC.starts_with(file) { damaged("cut short") } else { Err(Fail::NotThisFormat) };
  };
  let mut r = Msgpack::new(sealed);
  let (mut cipher, mut hasher, mut salt, mut nonce) = (None, None, None, None);
  let (mut contents, mut iterations, mut memory) = (None, None, None);
  r.map(|r, key| match key {
    b"cipher" => once(&mut cipher, r.str()?),
    b"pwhasher" => once(&mut hasher, r.str()?),
    b"salt" => once(&mut salt, r.bin()?),
    b"nonce" => once(&mut nonce, r.bin()?),
    b"epayload" => once(&mut contents, r.bin()?),
    b"iterations" => once(&mut iterations, r.uint()?),
    b"memory" => once(&mut memory, r.uint()?),
    _ => r.skip(),
  })?;
  r.finish()?;
  if required(cipher, "cipher")? != b"chacha20-poly1305_ietf"
    || required(hasher, "pwhasher")? != b"argon2id"
  {
    return unsupported("another cipher or password hash");
  }
  let iterations = required(iterations, "iterations")?;
  if required(memory, "memory")? != MEMORY || !PASSES.contains(&iterations) {
    return unsupported("other password hash settings");
  }
  let salt = required(salt, "salt")?;
  let Ok(nonce) = <[u8; 12]>::try_from(required(nonce, "nonce")?) else {
    return damaged("the nonce's length");
  };
  if salt.len() != 16 {
    return damaged("the salt's length");
  }

  // As `file::FileKey::derive`, for the same reason: the hash's memory is ours,
  // so that it is wiped.
  let passes = u32::try_from(iterations).expect("at most 64");
  let argon = |e: argon2::Error| Fail::Unsupported(format!("argon2: {e}"));
  let params = Params::new((MEMORY >> 10) as u32, passes, 1, Some(32)).map_err(argon)?;
  let mut memory = Zeroizing::new(vec![Block::default(); params.block_count()]);
  let mut key = Zeroizing::new([0u8; 32]);
  Argon2::new(Algorithm::Argon2id, Version::V0x13, params)
    .hash_password_into_with_memory(password.as_bytes(), salt, key.as_mut(), &mut *memory)
    .map_err(argon)?;
  ChaCha20Poly1305::new((&*key).into())
    .decrypt(&Nonce::from(nonce), required(contents, "epayload")?)
    .map(Zeroizing::new)
    .map_err(|_| Fail::WrongPasswordOrDamaged)
}

// ----- msgpack -----

/// How deeply arrays and maps may nest. LWSF's file has eight levels.
const MAX_DEPTH: usize = 32;

/// One value's head: a scalar whole, or a container's length (its items
/// follow).
enum Head<'a> {
  Bool(bool),
  Uint(u64),
  Negative,
  Str(&'a [u8]),
  Bin(&'a [u8]),
  Array(usize),
  Map(usize),
  /// `nil`, floats and extensions, which LWSF does not write here.
  Other,
}

/// The part of msgpack LWSF writes, in the widths msgpack allows. After
/// monero-patina's reader for the feed, which this backend uses on LWSF's own
/// protocol; here secrets are read too, so nothing becomes text on the way.
struct Msgpack<'a> {
  r: Reader<'a>,
  depth: usize,
}

impl<'a> Msgpack<'a> {
  fn new(bytes: &'a [u8]) -> Self {
    Self { r: Reader::new(bytes), depth: 0 }
  }

  /// A big-endian unsigned integer of `len` bytes, at most 8.
  fn be(&mut self, len: usize) -> Result<u64> {
    Ok(self.r.take(len)?.iter().fold(0, |n, &byte| (n << 8) | u64::from(byte)))
  }

  /// A length of `width` bytes, for items of at least `per_item`.
  fn len(&mut self, width: usize, per_item: usize) -> Result<usize> {
    let len = self.be(width)?;
    self.r.fits(len, per_item)
  }

  /// Every format msgpack has, by its first byte.
  fn head(&mut self) -> Result<Head<'a>> {
    // 1, 2, 4, 8 or 16 bytes, by a tag's place in its run.
    let width = |place: u8| 1usize << place;
    let tag = self.r.u8()?;
    Ok(match tag {
      0x00..=0x7f => Head::Uint(tag.into()),
      0x80..=0x8f => Head::Map(self.r.fits((tag & 0x0f).into(), 2)?),
      0x90..=0x9f => Head::Array(self.r.fits((tag & 0x0f).into(), 1)?),
      0xa0..=0xbf => Head::Str(self.r.take((tag & 0x1f).into())?),
      0xc0 => Head::Other,
      0xc1 => return damaged("not msgpack"),
      0xc2 | 0xc3 => Head::Bool(tag == 0xc3),
      0xc4..=0xc6 => {
        let len = self.len(width(tag - 0xc4), 1)?;
        Head::Bin(self.r.take(len)?)
      }
      0xc7..=0xc9 => {
        let len = self.len(width(tag - 0xc7), 1)?;
        self.r.take(1)?;
        self.r.take(len)?;
        Head::Other
      }
      0xca | 0xcb => {
        self.r.take(width(tag - 0xca + 2))?;
        Head::Other
      }
      0xcc..=0xcf => Head::Uint(self.be(width(tag - 0xcc))?),
      0xd0..=0xd3 => {
        let len = width(tag - 0xd0);
        let n = self.be(len)?;
        if n >> (len * 8 - 1) == 1 {
          Head::Negative
        } else {
          Head::Uint(n)
        }
      }
      0xd4..=0xd8 => {
        self.r.take(1 + width(tag - 0xd4))?;
        Head::Other
      }
      0xd9..=0xdb => {
        let len = self.len(width(tag - 0xd9), 1)?;
        Head::Str(self.r.take(len)?)
      }
      0xdc | 0xdd => Head::Array(self.len(width(tag - 0xdc + 1), 1)?),
      0xde | 0xdf => Head::Map(self.len(width(tag - 0xde + 1), 2)?),
      0xe0..=0xff => Head::Negative,
    })
  }

  /// One level deeper for `inside`, if the limit allows.
  fn nested<T>(&mut self, inside: impl FnOnce(&mut Self) -> Result<T>) -> Result<T> {
    if self.depth == MAX_DEPTH {
      return damaged("nested too deeply");
    }
    self.depth += 1;
    let read = inside(self);
    self.depth -= 1;
    read
  }

  fn uint(&mut self) -> Result<u64> {
    match self.head()? {
      Head::Uint(n) => Ok(n),
      _ => damaged("not an unsigned integer"),
    }
  }

  fn uint32(&mut self) -> Result<u32> {
    u32::try_from(self.uint()?).or_else(|_| damaged("over 32 bits"))
  }

  fn bool(&mut self) -> Result<bool> {
    match self.head()? {
      Head::Bool(b) => Ok(b),
      _ => damaged("not a bool"),
    }
  }

  fn str(&mut self) -> Result<&'a [u8]> {
    match self.head()? {
      Head::Str(s) => Ok(s),
      _ => damaged("not a str"),
    }
  }

  fn string(&mut self) -> Result<String> {
    Ok(text(self.str()?)?.to_owned())
  }

  fn bin(&mut self) -> Result<&'a [u8]> {
    match self.head()? {
      Head::Bin(bytes) => Ok(bytes),
      _ => damaged("not a bin"),
    }
  }

  fn hash(&mut self) -> Result<Hash> {
    self.bin()?.try_into().or_else(|_| damaged("not 32 bytes"))
  }

  /// 32 secret bytes, straight into wiped memory.
  fn secret(&mut self) -> Result<Secret> {
    let mut r = Reader::new(self.bin()?);
    let secret = r.secret()?;
    r.finish("a key")?;
    Ok(secret)
  }

  /// A map with str keys, each entry read by `field` (which skips those it does
  /// not know).
  fn map(&mut self, mut field: impl FnMut(&mut Self, &'a [u8]) -> Result<()>) -> Result<()> {
    let Head::Map(len) = self.head()? else { return damaged("not a map") };
    self.nested(|r| {
      (0..len).try_for_each(|_| {
        let key = r.str()?;
        field(r, key)
      })
    })
  }

  /// An array, each item read by `item`.
  fn array(&mut self, mut item: impl FnMut(&mut Self) -> Result<()>) -> Result<()> {
    let Head::Array(len) = self.head()? else { return damaged("not an array") };
    self.nested(|r| (0..len).try_for_each(|_| item(r)))
  }

  /// A container of pairs, which LWSF writes as an array of maps with `first`
  /// and `second`.
  fn pairs<A, B>(
    &mut self,
    mut first: impl FnMut(&mut Self) -> Result<A>,
    mut second: impl FnMut(&mut Self) -> Result<B>,
    mut each: impl FnMut(A, B) -> Result<()>,
  ) -> Result<()> {
    self.array(|r| {
      let (mut a, mut b) = (None, None);
      r.map(|r, key| match key {
        b"first" => once(&mut a, first(r)?),
        b"second" => once(&mut b, second(r)?),
        _ => r.skip(),
      })?;
      each(required(a, "first")?, required(b, "second")?)
    })
  }

  /// Any one value, whatever it holds.
  fn skip(&mut self) -> Result<()> {
    match self.head()? {
      Head::Array(len) => self.nested(|r| (0..len).try_for_each(|_| r.skip())),
      Head::Map(len) => {
        self.nested(|r| (0..len).try_for_each(|_| r.skip().and_then(|()| r.skip())))
      }
      _ => Ok(()),
    }
  }

  /// Any one value, to be read later: its bytes, and as deep as it is here.
  fn defer(&mut self) -> Result<Msgpack<'a>> {
    let value = Msgpack { r: self.r.clone(), depth: self.depth };
    self.skip()?;
    Ok(value)
  }

  fn finish(&self) -> Result<()> {
    self.r.finish("the last value")
  }
}

/// Fill `slot`, unless an earlier entry did.
fn once<T>(slot: &mut Option<T>, value: T) -> Result<()> {
  match slot.replace(value) {
    Some(_) => damaged("a field twice"),
    None => Ok(()),
  }
}

fn required<T>(slot: Option<T>, field: &str) -> Result<T> {
  slot.ok_or_else(|| Fail::Damaged(format!("no {field}")))
}

// ----- The account -----

/// What the wallet cannot be opened without, and the rest unread.
struct Account<'a> {
  network: u8,
  spend: Secret,
  spend_public: Hash,
  view: Secret,
  view_public: Hash,
  polyseed: Option<StoredPolyseed>,
  language: String,
  restore_height: Option<u64>,
  rest: Rest<'a>,
}

/// Each absent if there was nothing in it.
#[derive(Default)]
struct Rest<'a> {
  subaccounts: Option<Msgpack<'a>>,
  transactions: Option<Msgpack<'a>>,
  attributes: Option<Msgpack<'a>>,
}

impl<'a> Account<'a> {
  fn read(plain: &'a [u8]) -> Result<Self> {
    let mut r = Msgpack::new(plain);
    let (mut spend, mut view, mut polyseed, mut language) = (None, None, None, None);
    let (mut network, mut start, mut requested) = (None, None, None);
    let mut rest = Rest::default();
    r.map(|r, key| match key {
      b"language" => once(&mut language, r.string()?),
      b"poly" => once(&mut polyseed, stored_polyseed(r)?),
      b"subaccounts" => once(&mut rest.subaccounts, r.defer()?),
      b"txes" => once(&mut rest.transactions, r.defer()?),
      b"attributes" => once(&mut rest.attributes, r.defer()?),
      b"restore_height" => once(&mut start, r.uint()?),
      b"requested_start" => once(&mut requested, r.uint()?),
      b"type" => once(&mut network, r.uint()?),
      b"view" => once(&mut view, keypair(r)?),
      b"spend" => once(&mut spend, keypair(r)?),
      _ => r.skip(),
    })?;
    r.finish()?;

    // Left out for mainnet.
    let network = match network.unwrap_or(0) {
      network @ 0..=2 => u8::try_from(network).expect("at most 2"),
      network => return unsupported(format!("network {network}")),
    };
    // Where the server started, 0 until it was first asked; and the height the
    // user gave, which the server may not have agreed to yet.
    let start = start.filter(|height| *height != 0);
    let requested = requested.filter(|height| *height != u64::MAX);
    let restore_height = match (start, requested) {
      (Some(start), Some(requested)) => Some(start.min(requested)),
      (start, requested) => start.or(requested),
    };
    let (spend, spend_public) = required(spend, "spend")?;
    let (view, view_public) = required(view, "view")?;
    Ok(Self {
      network,
      spend,
      spend_public,
      view,
      view_public,
      polyseed,
      language: language.unwrap_or_default(),
      restore_height,
      rest,
    })
  }
}

fn keypair(r: &mut Msgpack<'_>) -> Result<(Secret, Hash)> {
  let (mut secret, mut public) = (None, None);
  r.map(|r, key| match key {
    b"sec" => once(&mut secret, r.secret()?),
    b"pub" => once(&mut public, r.hash()?),
    _ => r.skip(),
  })?;
  Ok((required(secret, "sec")?, required(public, "pub")?))
}

fn stored_polyseed(r: &mut Msgpack<'_>) -> Result<StoredPolyseed> {
  let (mut seed, mut passphrase) = (None, None);
  r.map(|r, key| match key {
    b"seed" => once(&mut seed, r.secret()?),
    b"passphrase" => once(&mut passphrase, Zeroizing::new(r.str()?.to_vec())),
    _ => r.skip(),
  })?;
  Ok((required(seed, "seed")?, required(passphrase, "passphrase")?))
}

/// Everything but the keys.
#[derive(Default)]
struct History {
  attributes: BTreeMap<String, String>,
  sends: Vec<Send>,
  highest_subaddress: u32,
  notes: BTreeMap<Hash, String>,
  pool: Vec<PoolPayment>,
}

impl History {
  fn read(rest: Rest<'_>) -> Result<Self> {
    let mut out = Self::default();
    if let Some(mut r) = rest.attributes {
      r.pairs(Msgpack::string, Msgpack::string, |name, value| {
        match out.attributes.insert(name, value) {
          Some(_) => damaged("an attribute twice"),
          None => Ok(()),
        }
      })?;
    }
    if let Some(mut r) = rest.subaccounts {
      let mut account = 0;
      r.array(|r| {
        let last = last_subaddress(r)?;
        if account == 0 {
          out.highest_subaddress = last;
        }
        account += 1;
        Ok(())
      })?;
    }
    if let Some(mut r) = rest.transactions {
      r.array(|r| {
        let tx = Transaction::read(r)?;
        out.add(tx)
      })?;
    }
    Ok(out)
  }

  fn add(&mut self, tx: Transaction) -> Result<()> {
    let indexes = tx.receives.iter().map(|(_, r)| (r.account, r.subaddress)).chain(tx.senders);
    for (account, subaddress) in indexes {
      if account == 0 {
        self.highest_subaddress = self.highest_subaddress.max(subaddress);
      }
    }
    if !tx.note.is_empty() && self.notes.insert(tx.hash, tx.note).is_some() {
      return damaged("a transaction twice");
    }

    let sent = !tx.destinations.is_empty() || !tx.key_images.is_empty();
    if sent {
      let received = tx.receives.iter().try_fold(0u64, |sum, (_, r)| sum.checked_add(r.amount));
      self.sends.push(Send {
        tx: tx.hash,
        tx_keys: TxKeys::PerDestination(tx.tx_keys),
        destinations: tx.destinations,
        fee: tx.fee,
        change: required(received, "change within 64 bits")?,
        key_images: tx.key_images,
        rings: tx.rings,
        timestamp: tx.timestamp,
        mined: tx.height,
        failed: tx.failed,
        payment_id: tx.payment_id,
      });
    } else if tx.height.is_none() && !tx.failed {
      self.pool.extend(tx.receives.into_iter().map(|(key, receive)| PoolPayment {
        tx: tx.hash,
        amount: receive.amount,
        key: Some(key),
        seen: tx.timestamp,
        account: receive.account,
        subaddress: receive.subaddress,
      }));
    }
    Ok(())
  }
}

/// `backend::sub_account`: the highest subaddress handed out, paid or named.
fn last_subaddress(r: &mut Msgpack<'_>) -> Result<u32> {
  let mut last = None;
  let mut named = 0;
  r.map(|r, key| match key {
    // Left out when it is 0.
    b"last" => once(&mut last, r.uint32()?),
    b"detail" => r.pairs(Msgpack::uint32, Msgpack::skip, |index, ()| {
      named = named.max(index);
      Ok(())
    }),
    _ => r.skip(),
  })?;
  Ok(last.unwrap_or(0).max(named))
}

/// `backend::transaction`: one the server listed, the wallet sent, or both.
struct Transaction {
  hash: Hash,
  height: Option<u64>,
  timestamp: u64,
  fee: u64,
  note: String,
  payment_id: Vec<u8>,
  failed: bool,
  /// By output key.
  receives: Vec<(Hash, Receive)>,
  /// The subaddresses spent from.
  senders: Vec<(u32, u32)>,
  key_images: Vec<Hash>,
  rings: Vec<(Hash, Vec<u64>)>,
  destinations: Vec<(String, u64)>,
  tx_keys: Vec<Secret>,
}

/// `backend::transfer_in`.
struct Receive {
  amount: u64,
  account: u32,
  subaddress: u32,
}

impl Transaction {
  fn read(r: &mut Msgpack<'_>) -> Result<Self> {
    let (mut hash, mut height, mut timestamp, mut fee) = (None, None, None, None);
    let (mut note, mut id, mut failed, mut raw) = (None, None, None, None);
    let (mut receives, mut spends, mut transfers) = (None, None, None);
    r.map(|r, key| match key {
      b"id" => once(&mut hash, r.hash()?),
      // Left out until it is mined.
      b"height" => once(&mut height, r.uint()?),
      b"timestamp" => once(&mut timestamp, seconds(r)?),
      b"fee" => once(&mut fee, r.uint()?),
      b"description" => once(&mut note, r.string()?),
      // One of three, by its length; without one, an empty map.
      b"payment_id0" => {
        once(&mut id, vec![])?;
        r.skip()
      }
      b"payment_id8" | b"payment_id32" => {
        let stored = r.bin()?;
        if stored.len() != if key == b"payment_id8" { 8 } else { 32 } {
          return damaged("a payment ID's length");
        }
        once(&mut id, payment_id(stored))
      }
      b"failed" => once(&mut failed, r.bool()?),
      b"raw_bytes" => once(&mut raw, r.bin()?),
      // The three containers are left out when empty.
      b"receives" => once(&mut receives, receives_of(r)?),
      b"spends" => once(&mut spends, spends_of(r)?),
      b"transfers" => once(&mut transfers, r.defer()?),
      _ => r.skip(),
    })?;

    let spends = spends.unwrap_or_default();
    let mut key_images = spends.iter().map(|(image, _)| *image).collect::<Vec<_>>();
    let mut rings = vec![];
    // The transaction itself, if this wallet made it and the server has not
    // listed it since.
    if let Some(raw) = raw.filter(|raw| !raw.is_empty()) {
      rings = Prefix::read(&mut Reader::new(raw))?.inputs;
      key_images = rings.iter().map(|(image, _)| *image).collect();
    }
    let (destinations, tx_keys) = match transfers {
      Some(transfers) => transfers_of(transfers)?,
      None => (vec![], vec![]),
    };
    Ok(Self {
      hash: required(hash, "id")?,
      height,
      timestamp: timestamp.unwrap_or(0),
      fee: fee.unwrap_or(0),
      note: note.unwrap_or_default(),
      payment_id: id.unwrap_or_default(),
      failed: failed.unwrap_or(false),
      receives: receives.unwrap_or_default(),
      senders: spends.into_iter().map(|(_, sender)| sender).collect(),
      key_images,
      rings,
      destinations,
      tx_keys,
    })
  }
}

/// A time in Unix seconds. LWSF stores its C++ library's clock as it is, in
/// that library's unit: microseconds on Android, iOS and macOS, nanoseconds on
/// Linux and in the Windows build. The two cannot be confused: this century's
/// microseconds are the 1970s' nanoseconds.
fn seconds(r: &mut Msgpack<'_>) -> Result<u64> {
  /// 1973 in nanoseconds; 5138 in microseconds.
  const NANOSECONDS_FROM: u64 = 100_000_000_000_000_000;
  Ok(match r.head()? {
    Head::Uint(ticks) if ticks >= NANOSECONDS_FROM => ticks / 1_000_000_000,
    Head::Uint(ticks) => ticks / 1_000_000,
    // Before 1970: no time anyone set.
    Head::Negative => 0,
    _ => return damaged("not a time"),
  })
}

/// `rpc::address_meta`: account and subaddress.
fn index(r: &mut Msgpack<'_>) -> Result<(u32, u32)> {
  let (mut account, mut subaddress) = (None, None);
  r.map(|r, key| match key {
    b"maj_i" => once(&mut account, r.uint32()?),
    b"min_i" => once(&mut subaddress, r.uint32()?),
    _ => r.skip(),
  })?;
  Ok((account.unwrap_or(0), subaddress.unwrap_or(0)))
}

fn receives_of(r: &mut Msgpack<'_>) -> Result<Vec<(Hash, Receive)>> {
  let receive = |r: &mut Msgpack<'_>| {
    let (mut amount, mut recipient) = (None, None);
    r.map(|r, key| match key {
      b"amount" => once(&mut amount, r.uint()?),
      b"recipient" => once(&mut recipient, index(r)?),
      _ => r.skip(),
    })?;
    let (account, subaddress) = required(recipient, "recipient")?;
    Ok(Receive { amount: required(amount, "amount")?, account, subaddress })
  };
  let mut out = vec![];
  r.pairs(Msgpack::hash, receive, |key, receive| {
    out.push((key, receive));
    Ok(())
  })?;
  Ok(out)
}

/// Key images, and the subaddress each one's output was at.
fn spends_of(r: &mut Msgpack<'_>) -> Result<Vec<(Hash, (u32, u32))>> {
  let sender = |r: &mut Msgpack<'_>| {
    let mut sender = None;
    r.map(|r, key| match key {
      b"sender" => once(&mut sender, index(r)?),
      _ => r.skip(),
    })?;
    required(sender, "sender")
  };
  let mut out = vec![];
  r.pairs(Msgpack::hash, sender, |image, sender| {
    out.push((image, sender));
    Ok(())
  })?;
  Ok(out)
}

/// Whom a send paid, and the key to prove each payment with.
fn transfers_of(mut r: Msgpack<'_>) -> Result<Transfers> {
  // Counted first, so that the keys are never moved by a growing list.
  let mut count = 0usize;
  Msgpack { r: r.r.clone(), depth: r.depth }.array(|r| {
    count += 1;
    r.skip()
  })?;
  let (mut destinations, mut keys) = (vec![], Vec::with_capacity(count));
  r.array(|r| {
    let (mut address, mut amount, mut secret) = (None, None, None);
    r.map(|r, key| match key {
      b"address" => once(&mut address, r.string()?),
      b"amount" => once(&mut amount, r.uint()?),
      b"secret" => once(&mut secret, r.secret()?),
      _ => r.skip(),
    })?;
    destinations.push((required(address, "address")?, required(amount, "amount")?));
    keys.push(required(secret, "secret")?);
    Ok(())
  })?;
  Ok((destinations, keys))
}
