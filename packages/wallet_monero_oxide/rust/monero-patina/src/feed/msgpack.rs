//! The feed in msgpack (`lws.feed.v0.msgpack`), read and written by hand, as
//! monero-oxide reads epee: the part of msgpack the feed uses, read from a
//! byte slice, allocating only for what is kept.
//!
//! - Messages are read straight into the types the JSON is read into, with
//!   the same fields, defaults and required fields. A 32-byte blob (a key,
//!   hash, mask or key image) and a payment ID (8 or 32 bytes) become
//!   lowercase hex, as JSON sends them.
//! - Where a field is expected, only the type monero-lws writes for it is
//!   taken: an unsigned integer in any width msgpack has (a signed one too,
//!   unless negative), a str, a bin of the right size, a bool, an array or a
//!   map. `nil`, floats, `ext`, str that is not UTF-8, a repeated field and
//!   anything after the message are refused. Unknown fields are skipped, as
//!   in JSON, whatever they hold.
//! - Every length is checked against the bytes left before it is used, so
//!   nothing is allocated for what a message only claims to hold: an array of
//!   transactions, outputs or spends must fit at the fewest bytes each can be
//!   written in (lwsf's reader bounds arrays the same way). Arrays and maps
//!   nest at most [`MAX_DEPTH`] deep, skipped ones included.
//!
//! Malformed input is an error, never a panic.

use zeroize::Zeroizing;

use super::{Blocks, Mempool, Notice, OutputId, Receive, Spend, Tx, TxSync};
use crate::AddressMeta;

/// How deeply arrays and maps may nest (lwsf's limit, and epee's).
const MAX_DEPTH: usize = 100;

/// The fewest bytes a transaction can be written in: a map of its hash
/// alone (`81 a4 "hash" c4 20 <32 bytes>`).
const TX_MIN: usize = 1 + 5 + 34;
/// A receive: amount, index (fixints), public_key and tx_pub_key.
const RECEIVE_MIN: usize = 1 + (7 + 1) + (6 + 1) + 2 * (11 + 34);
/// A spend: its key image.
const SPEND_MIN: usize = 1 + 10 + 34;

/// A key, hash, mask or key image.
const KEY: &[usize] = &[32];
/// A short (encrypted) or long payment ID.
const PAYMENT_ID: &[usize] = &[8, 32];

pub(super) type Result<T> = core::result::Result<T, String>;

// ----- Reading -----

/// One value's head: a scalar whole, or a container's length (its items
/// follow).
enum Head<'a> {
  Nil,
  Bool(bool),
  Uint(u64),
  Negative,
  Float,
  Str(&'a str),
  Bin(&'a [u8]),
  Ext,
  Array(usize),
  Map(usize),
}

impl Head<'_> {
  fn name(&self) -> &'static str {
    match self {
      Head::Nil => "nil",
      Head::Bool(_) => "a bool",
      Head::Uint(_) => "an unsigned integer",
      Head::Negative => "a negative integer",
      Head::Float => "a float",
      Head::Str(_) => "a str",
      Head::Bin(_) => "a bin",
      Head::Ext => "an ext",
      Head::Array(_) => "an array",
      Head::Map(_) => "a map",
    }
  }
}

fn expected(what: &str, found: &Head<'_>) -> String {
  format!("expected {what}, found {}", found.name())
}

/// 1, 2, 4, 8 or 16 bytes: msgpack's widths, by a tag's place in its run.
fn width(place: u8) -> usize {
  1 << place
}

/// What is left of a message, and how deep in it the reader is.
pub(super) struct Reader<'a> {
  rest: &'a [u8],
  depth: usize,
}

impl<'a> Reader<'a> {
  fn take(&mut self, len: usize) -> Result<&'a [u8]> {
    if len > self.rest.len() {
      return Err("cut short".to_owned());
    }
    let (taken, rest) = self.rest.split_at(len);
    self.rest = rest;
    Ok(taken)
  }

  /// A big-endian unsigned integer of `len` bytes, at most 8.
  fn be(&mut self, len: usize) -> Result<u64> {
    Ok(self.take(len)?.iter().fold(0, |n, &byte| (n << 8) | u64::from(byte)))
  }

  /// `len`, if that many items of at least `per_item` bytes fit in what is
  /// left.
  fn fits(&self, len: usize, per_item: usize) -> Result<usize> {
    if len > self.rest.len() / per_item.max(1) {
      return Err(format!("a length of {len} with {} bytes left", self.rest.len()));
    }
    Ok(len)
  }

  /// A length of `width` bytes, as [`Reader::fits`].
  fn len(&mut self, width: usize, per_item: usize) -> Result<usize> {
    let len = usize::try_from(self.be(width)?).map_err(|_| "a length over usize".to_owned())?;
    self.fits(len, per_item)
  }

  fn utf8(&mut self, len: usize) -> Result<&'a str> {
    core::str::from_utf8(self.take(len)?).map_err(|_| "a str that is not UTF-8".to_owned())
  }

  /// Every format msgpack has, by its first byte.
  fn head(&mut self) -> Result<Head<'a>> {
    let tag = self.take(1)?[0];
    Ok(match tag {
      0x00..=0x7f => Head::Uint(u64::from(tag)),
      0x80..=0x8f => Head::Map(self.fits(usize::from(tag & 0x0f), 2)?),
      0x90..=0x9f => Head::Array(self.fits(usize::from(tag & 0x0f), 1)?),
      0xa0..=0xbf => Head::Str(self.utf8(usize::from(tag & 0x1f))?),
      0xc0 => Head::Nil,
      0xc1 => return Err("0xc1, which msgpack never uses".to_owned()),
      0xc2 => Head::Bool(false),
      0xc3 => Head::Bool(true),
      0xc4..=0xc6 => {
        let len = self.len(width(tag - 0xc4), 1)?;
        Head::Bin(self.take(len)?)
      }
      0xc7..=0xc9 => {
        let len = self.len(width(tag - 0xc7), 1)?;
        self.take(1 + len)?;
        Head::Ext
      }
      0xca | 0xcb => {
        self.take(width(tag - 0xca + 2))?;
        Head::Float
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
        self.take(1 + width(tag - 0xd4))?;
        Head::Ext
      }
      0xd9..=0xdb => {
        let len = self.len(width(tag - 0xd9), 1)?;
        Head::Str(self.utf8(len)?)
      }
      0xdc | 0xdd => Head::Array(self.len(width(tag - 0xdc + 1), 1)?),
      0xde | 0xdf => Head::Map(self.len(width(tag - 0xde + 1), 2)?),
      0xe0..=0xff => Head::Negative,
    })
  }

  /// One level deeper for `inside`, if the limit allows.
  fn nested<T>(&mut self, inside: impl FnOnce(&mut Self) -> Result<T>) -> Result<T> {
    if self.depth == MAX_DEPTH {
      return Err("nested too deeply".to_owned());
    }
    self.depth += 1;
    let read = inside(self);
    self.depth -= 1;
    read
  }

  fn uint(&mut self) -> Result<u64> {
    match self.head()? {
      Head::Uint(n) => Ok(n),
      other => Err(expected("an unsigned integer", &other)),
    }
  }

  /// An unsigned integer that fits `T`.
  fn small<T: TryFrom<u64>>(&mut self) -> Result<T> {
    T::try_from(self.uint()?).map_err(|_| "out of range".to_owned())
  }

  fn bool(&mut self) -> Result<bool> {
    match self.head()? {
      Head::Bool(b) => Ok(b),
      other => Err(expected("a bool", &other)),
    }
  }

  fn str(&mut self) -> Result<&'a str> {
    match self.head()? {
      Head::Str(s) => Ok(s),
      other => Err(expected("a str", &other)),
    }
  }

  /// A bin of one of `sizes`, as lowercase hex.
  fn blob(&mut self, sizes: &[usize]) -> Result<String> {
    let bytes = match self.head()? {
      Head::Bin(bytes) => bytes,
      other => return Err(expected("a bin", &other)),
    };
    if !sizes.contains(&bytes.len()) {
      return Err(format!("a bin of {} bytes", bytes.len()));
    }
    const DIGITS: &[u8; 16] = b"0123456789abcdef";
    let digits =
      bytes.iter().flat_map(|b| [DIGITS[usize::from(b >> 4)], DIGITS[usize::from(b & 0xf)]]);
    Ok(digits.map(char::from).collect())
  }

  /// A map with str keys, each entry read by `field` (which skips those it
  /// does not know).
  fn map(&mut self, mut field: impl FnMut(&mut Self, &'a str) -> Result<()>) -> Result<()> {
    let len = match self.head()? {
      Head::Map(len) => len,
      other => return Err(expected("a map", &other)),
    };
    self.nested(|r| {
      for _ in 0..len {
        let key = r.str()?;
        // The key says where in an error, unless it is too long to be ours.
        let at = if key.len() <= 32 { key } else { "(a long key)" };
        field(r, key).map_err(|e| format!("{at}: {e}"))?;
      }
      Ok(())
    })
  }

  /// An array, each item read by `item` and at least `min` bytes long.
  fn array<T>(
    &mut self,
    min: usize,
    mut item: impl FnMut(&mut Self) -> Result<T>,
  ) -> Result<Vec<T>> {
    let len = match self.head()? {
      Head::Array(len) => self.fits(len, min)?,
      other => return Err(expected("an array", &other)),
    };
    let mut items = Vec::with_capacity(len);
    self.nested(|r| {
      for _ in 0..len {
        items.push(item(r)?);
      }
      Ok(())
    })?;
    Ok(items)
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
}

// ----- The feed's messages -----

/// A message's payload.
pub(super) trait Payload: Sized {
  fn read(r: &mut Reader<'_>) -> Result<Self>;
}

/// Read a message's payload: one map, and nothing after it.
pub(super) fn payload<T: Payload>(bytes: &[u8]) -> Result<T> {
  let mut r = Reader { rest: bytes, depth: 0 };
  let read = T::read(&mut r)?;
  if !r.rest.is_empty() {
    return Err(format!("{} bytes after the message", r.rest.len()));
  }
  Ok(read)
}

/// Fill `slot`, unless an earlier entry did: a repeated field is refused, as
/// serde refuses one in JSON.
fn once<T>(slot: &mut Option<T>, value: T) -> Result<()> {
  match slot.replace(value) {
    Some(_) => Err("repeated".to_owned()),
    None => Ok(()),
  }
}

fn required<T>(slot: Option<T>, key: &str) -> Result<T> {
  slot.ok_or_else(|| format!("missing {key}"))
}

impl Payload for TxSync {
  fn read(r: &mut Reader<'_>) -> Result<Self> {
    let (mut scanned, mut start, mut chain, mut txs) = (None, None, None, None);
    r.map(|r, key| match key {
      "scanned_block_height" => once(&mut scanned, r.uint()?),
      "start_height" => once(&mut start, r.uint()?),
      "blockchain_height" => once(&mut chain, r.uint()?),
      "transactions" => once(&mut txs, r.array(TX_MIN, tx)?),
      _ => r.skip(),
    })?;
    Ok(TxSync {
      scanned_block_height: required(scanned, "scanned_block_height")?,
      start_height: start,
      blockchain_height: required(chain, "blockchain_height")?,
      transactions: txs.unwrap_or_default(),
    })
  }
}

impl Payload for Blocks {
  fn read(r: &mut Reader<'_>) -> Result<Self> {
    let (mut end, mut chain, mut txs) = (None, None, None);
    r.map(|r, key| match key {
      "scan_end" => once(&mut end, r.uint()?),
      "blockchain_height" => once(&mut chain, r.uint()?),
      "transactions" => once(&mut txs, r.array(TX_MIN, tx)?),
      _ => r.skip(),
    })?;
    Ok(Blocks {
      scan_end: required(end, "scan_end")?,
      blockchain_height: required(chain, "blockchain_height")?,
      transactions: txs.unwrap_or_default(),
    })
  }
}

impl Payload for Mempool {
  fn read(r: &mut Reader<'_>) -> Result<Self> {
    let (mut hash, mut fee, mut unlock_time, mut payment_id) = (None, None, None, None);
    let mut output = ReceiveFields::default();
    r.map(|r, key| match key {
      "hash" => once(&mut hash, r.blob(KEY)?),
      "fee" => once(&mut fee, r.uint()?),
      "unlock_time" => once(&mut unlock_time, r.uint()?),
      "payment_id" => once(&mut payment_id, r.blob(PAYMENT_ID)?),
      _ => output.read(r, key),
    })?;
    Ok(Mempool {
      hash: required(hash, "hash")?,
      fee: fee.unwrap_or(0),
      unlock_time: unlock_time.unwrap_or(0),
      payment_id,
      output: output.finish()?,
    })
  }
}

impl Payload for Notice {
  fn read(r: &mut Reader<'_>) -> Result<Self> {
    let (mut msg, mut code, mut height) = (None, None, None);
    r.map(|r, key| match key {
      "msg" => once(&mut msg, r.str()?.to_owned()),
      "code" => once(&mut code, r.small()?),
      "height" => once(&mut height, r.uint()?),
      _ => r.skip(),
    })?;
    Ok(Notice { msg: msg.unwrap_or_default(), code: code.unwrap_or(0), height })
  }
}

fn tx(r: &mut Reader<'_>) -> Result<Tx> {
  let (mut hash, mut timestamp, mut fee, mut unlock_time) = (None, None, None, None);
  let (mut height, mut payment_id, mut coinbase, mut mempool) = (None, None, None, None);
  let (mut spends, mut receives) = (None, None);
  r.map(|r, key| match key {
    "hash" => once(&mut hash, r.blob(KEY)?),
    "timestamp" => once(&mut timestamp, r.uint()?),
    "fee" => once(&mut fee, r.uint()?),
    "unlock_time" => once(&mut unlock_time, r.uint()?),
    "height" => once(&mut height, r.uint()?),
    "payment_id" => once(&mut payment_id, r.blob(PAYMENT_ID)?),
    "coinbase" => once(&mut coinbase, r.bool()?),
    "mempool" => once(&mut mempool, r.bool()?),
    "spends" => once(&mut spends, r.array(SPEND_MIN, spend)?),
    "receives" => once(&mut receives, r.array(RECEIVE_MIN, receive)?),
    _ => r.skip(),
  })?;
  Ok(Tx {
    hash: required(hash, "hash")?,
    timestamp: timestamp.unwrap_or(0),
    fee: fee.unwrap_or(0),
    unlock_time: unlock_time.unwrap_or(0),
    height,
    payment_id,
    coinbase: coinbase.unwrap_or(false),
    mempool: mempool.unwrap_or(false),
    spends: spends.unwrap_or_default(),
    receives: receives.unwrap_or_default(),
  })
}

fn spend(r: &mut Reader<'_>) -> Result<Spend> {
  let mut key_image = None;
  r.map(|r, key| match key {
    "key_image" => once(&mut key_image, r.blob(KEY)?),
    _ => r.skip(),
  })?;
  Ok(Spend { key_image: required(key_image, "key_image")? })
}

fn receive(r: &mut Reader<'_>) -> Result<Receive> {
  let mut fields = ReceiveFields::default();
  r.map(|r, key| fields.read(r, key))?;
  fields.finish()
}

/// A receive's fields, for [`Receive`] and the flat [`Mempool`].
#[derive(Default)]
struct ReceiveFields {
  amount: Option<u64>,
  public_key: Option<String>,
  index: Option<u64>,
  id: Option<OutputId>,
  tx_pub_key: Option<String>,
  rct: Option<String>,
  recipient: Option<AddressMeta>,
}

impl ReceiveFields {
  /// Read `key`'s value, skipping it if it is not a receive's.
  fn read(&mut self, r: &mut Reader<'_>, key: &str) -> Result<()> {
    match key {
      "amount" => once(&mut self.amount, r.uint()?),
      "public_key" => once(&mut self.public_key, r.blob(KEY)?),
      "index" => once(&mut self.index, r.uint()?),
      "id" => once(&mut self.id, output_id(r)?),
      "tx_pub_key" => once(&mut self.tx_pub_key, r.blob(KEY)?),
      "rct" => once(&mut self.rct, r.blob(KEY)?),
      "recipient" => once(&mut self.recipient, address_meta(r)?),
      _ => r.skip(),
    }
  }

  fn finish(self) -> Result<Receive> {
    Ok(Receive {
      amount: required(self.amount, "amount")?,
      public_key: required(self.public_key, "public_key")?,
      index: required(self.index, "index")?,
      id: self.id,
      tx_pub_key: required(self.tx_pub_key, "tx_pub_key")?,
      rct: self.rct,
      recipient: self.recipient,
    })
  }
}

/// `{"legacy": {"amount", "index"}}` or `{"unified": index}`: one entry.
fn output_id(r: &mut Reader<'_>) -> Result<OutputId> {
  let mut id = None;
  r.map(|r, key| {
    let read = match key {
      "legacy" => {
        let (mut amount, mut index) = (None, None);
        r.map(|r, key| match key {
          "amount" => once(&mut amount, r.uint()?),
          "index" => once(&mut index, r.uint()?),
          _ => r.skip(),
        })?;
        OutputId::Legacy { amount: required(amount, "amount")?, index: required(index, "index")? }
      }
      "unified" => OutputId::Unified(r.uint()?),
      _ => return Err("neither legacy nor unified".to_owned()),
    };
    once(&mut id, read).map_err(|_| "a second kind of output ID".to_owned())
  })?;
  id.ok_or_else(|| "an empty output ID".to_owned())
}

fn address_meta(r: &mut Reader<'_>) -> Result<AddressMeta> {
  let (mut maj_i, mut min_i) = (None, None);
  r.map(|r, key| match key {
    "maj_i" => once(&mut maj_i, r.small()?),
    "min_i" => once(&mut min_i, r.small()?),
    _ => r.skip(),
  })?;
  Ok(AddressMeta { maj_i: maj_i.unwrap_or(0), min_i: min_i.unwrap_or(0) })
}

// ----- Writing the login -----

/// The login: `login:`, then the JSON login's map with the view key as its
/// 32 bytes (a bin, as monero-lws reads a key and lwsf writes one). `None`
/// for a view key that is not 64 hex digits, or an address over 255 bytes.
pub(super) fn login(address: &str, view_key: &str) -> Option<Zeroizing<Vec<u8>>> {
  let key = unhex32(view_key)?;
  // Sized for all of it: growing would leave copies of the key behind.
  let mut out = Zeroizing::new(Vec::with_capacity(128 + address.len()));
  out.extend_from_slice(b"login:\x83");
  write_str(&mut out, "account")?;
  out.push(0x82);
  write_str(&mut out, "address")?;
  write_str(&mut out, address)?;
  write_str(&mut out, "view_key")?;
  out.extend_from_slice(&[0xc4, 32]);
  out.extend_from_slice(&key[..]);
  write_str(&mut out, "tx_sync")?;
  out.push(0xc3);
  write_str(&mut out, "receives_only")?;
  out.push(0xc2);
  Some(out)
}

/// Append `s` as a fixstr or str8: `None` if it is over 255 bytes.
fn write_str(out: &mut Vec<u8>, s: &str) -> Option<()> {
  let len = u8::try_from(s.len()).ok()?;
  if len < 32 {
    out.push(0xa0 | len);
  } else {
    out.extend_from_slice(&[0xd9, len]);
  }
  out.extend_from_slice(s.as_bytes());
  Some(())
}

fn unhex32(hex: &str) -> Option<Zeroizing<[u8; 32]>> {
  let digit = |c: u8| char::from(c).to_digit(16).and_then(|d| u8::try_from(d).ok());
  let hex = hex.as_bytes();
  if hex.len() != 64 {
    return None;
  }
  let mut out = Zeroizing::new([0; 32]);
  for (byte, pair) in out.iter_mut().zip(hex.chunks_exact(2)) {
    *byte = (digit(pair[0])? << 4) | digit(pair[1])?;
  }
  Some(out)
}

#[cfg(test)]
mod tests {
  use super::*;

  fn reader(bytes: &[u8]) -> Reader<'_> {
    Reader { rest: bytes, depth: 0 }
  }

  /// Read all of `bytes` with `read`.
  fn all<'a, T>(bytes: &'a [u8], read: impl FnOnce(&mut Reader<'a>) -> Result<T>) -> Result<T> {
    let mut r = reader(bytes);
    let value = read(&mut r)?;
    assert!(r.rest.is_empty(), "left over: {:02x?}", r.rest);
    Ok(value)
  }

  #[test]
  fn integers_are_taken_in_every_width_and_never_negative() {
    let uint = |bytes: &[u8]| all(bytes, Reader::uint);
    let cases: &[(&[u8], u64)] = &[
      (&[0x00][..], 0),
      (&[0x7f], 127),
      (&[0xcc, 0x05], 5),
      (&[0xcd, 0x00, 0x05], 5),
      (&[0xce, 0x00, 0x00, 0x00, 0x05], 5),
      (&[0xcf, 0, 0, 0, 0, 0, 0, 0, 0x05], 5),
      (&[0xcf, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff], u64::MAX),
      // Signed formats, not negative.
      (&[0xd0, 0x7f], 127),
      (&[0xd1, 0x00, 0x05], 5),
      (&[0xd2, 0x7f, 0xff, 0xff, 0xff], 0x7fff_ffff),
      (&[0xd3, 0x7f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff], i64::MAX as u64),
    ];
    for &(bytes, n) in cases {
      assert_eq!(uint(bytes), Ok(n), "{bytes:02x?}");
    }
    for bytes in [
      &[0xff][..],
      &[0xe0],
      &[0xd0, 0x80],
      &[0xd1, 0xff, 0xff],
      &[0xd2, 0x80, 0, 0, 0],
      &[0xd3, 0x80, 0, 0, 0, 0, 0, 0, 0],
    ] {
      assert_eq!(
        uint(bytes).unwrap_err(),
        "expected an unsigned integer, found a negative integer"
      );
    }
    // Not integers at all.
    for bytes in
      [&[0xc0][..], &[0xc3], &[0xca, 0, 0, 0, 0], &[0xa1, b'5'], &[0xc4, 1, 5], &[0xd4, 0, 0]]
    {
      assert!(uint(bytes).unwrap_err().starts_with("expected an unsigned integer"), "{bytes:02x?}");
    }
    assert_eq!(all(&[0xcd, 0x01, 0x00], Reader::small::<u8>).unwrap_err(), "out of range");
    assert_eq!(all(&[0xcd, 0xff, 0xff], Reader::small::<u16>), Ok(u16::MAX));
  }

  #[test]
  fn every_format_is_skipped_and_cut_short_anywhere_is_an_error() {
    let every: &[&[u8]] = &[
      &[0xc0],
      &[0xc2],
      &[0x05],
      &[0xe5],
      &[0xcc, 1],
      &[0xcd, 1, 2],
      &[0xce, 1, 2, 3, 4],
      &[0xcf, 1, 2, 3, 4, 5, 6, 7, 8],
      &[0xd0, 1],
      &[0xd1, 1, 2],
      &[0xd2, 1, 2, 3, 4],
      &[0xd3, 1, 2, 3, 4, 5, 6, 7, 8],
      &[0xca, 1, 2, 3, 4],
      &[0xcb, 1, 2, 3, 4, 5, 6, 7, 8],
      &[0xa2, b'h', b'i'],
      &[0xd9, 2, b'h', b'i'],
      &[0xda, 0, 2, b'h', b'i'],
      &[0xdb, 0, 0, 0, 2, b'h', b'i'],
      &[0xc4, 2, 1, 2],
      &[0xc5, 0, 2, 1, 2],
      &[0xc6, 0, 0, 0, 2, 1, 2],
      &[0xd4, 7, 1],
      &[0xd5, 7, 1, 2],
      &[0xd6, 7, 1, 2, 3, 4],
      &[0xd7, 7, 1, 2, 3, 4, 5, 6, 7, 8],
      &[0xd8, 7, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16],
      &[0xc7, 2, 7, 1, 2],
      &[0xc8, 0, 2, 7, 1, 2],
      &[0xc9, 0, 0, 0, 2, 7, 1, 2],
      &[0x92, 0x01, 0xa1, b'x'],
      &[0xdc, 0, 2, 0x01, 0x02],
      &[0xdd, 0, 0, 0, 2, 0x01, 0x02],
      &[0x81, 0x01, 0x91, 0xc0],
      &[0xde, 0, 1, 0xa1, b'k', 0x01],
      &[0xdf, 0, 0, 0, 1, 0xa1, b'k', 0x01],
    ];
    for bytes in every {
      all(bytes, Reader::skip).unwrap_or_else(|e| panic!("{bytes:02x?}: {e}"));
      for cut in 0..bytes.len() {
        assert!(reader(&bytes[..cut]).skip().is_err(), "{bytes:02x?} cut at {cut}");
      }
    }
    assert_eq!(reader(&[0xc1]).skip().unwrap_err(), "0xc1, which msgpack never uses");
    assert_eq!(reader(&[0xa2, 0xff, 0xfe]).skip().unwrap_err(), "a str that is not UTF-8");
  }

  #[test]
  fn a_length_longer_than_what_is_left_is_refused_before_anything_is_read() {
    for bytes in [
      &[0xdd, 0xff, 0xff, 0xff, 0xff][..],
      &[0xdf, 0xff, 0xff, 0xff, 0xff],
      &[0xc6, 0xff, 0xff, 0xff, 0xff],
      &[0xdb, 0xff, 0xff, 0xff, 0xff],
      &[0xc9, 0xff, 0xff, 0xff, 0xff, 0x01],
      // A map of 2 entries needs at least 4 bytes.
      &[0x82, 0x01, 0x01, 0x01],
    ] {
      assert!(reader(bytes).skip().unwrap_err().starts_with("a length of"), "{bytes:02x?}");
    }
    // An array checked at its items' smallest size: 2 items of 3 bytes.
    let item = |r: &mut Reader<'_>| r.skip();
    assert!(all(&[0x92, 0xa2, b'a', b'b', 0xa2, b'c', b'd'], |r| r.array(3, item)).is_ok());
    let short = reader(&[0x92, 0xa2, b'a', b'b', 0xa2, b'c']).array(3, item).unwrap_err();
    assert_eq!(short, "a length of 2 with 5 bytes left");
  }

  #[test]
  fn nesting_is_bounded_when_skipping_too() {
    let nested = |depth: usize| [vec![0x91; depth], vec![0x00]].concat();
    assert!(all(&nested(MAX_DEPTH), Reader::skip).is_ok());
    assert_eq!(reader(&nested(MAX_DEPTH + 1)).skip().unwrap_err(), "nested too deeply");
    // Within a map read by field, the map is a level of its own.
    let mut in_map = vec![0x81, 0xa1, b'k'];
    in_map.extend(nested(MAX_DEPTH));
    let error = reader(&in_map).map(|r, _| r.skip()).unwrap_err();
    assert_eq!(error, "k: nested too deeply");
    // Deep maps as much as arrays: 50 000 levels never reach the stack.
    let deep = [[0x81, 0x00].repeat(50_000), vec![0x00]].concat();
    assert_eq!(reader(&deep).skip().unwrap_err(), "nested too deeply");
  }

  #[test]
  fn an_error_names_its_key_unless_the_key_is_too_long_to_be_ours() {
    let never = "0xc1, which msgpack never uses";
    let short = [&[0x81, 0xa1, b'k'][..], &[0xc1]].concat();
    assert_eq!(reader(&short).map(|r, _| r.skip()).unwrap_err(), format!("k: {never}"));
    let long = [&[0x81, 0xd9, 100][..], &[b'k'; 100], &[0xc1]].concat();
    assert_eq!(reader(&long).map(|r, _| r.skip()).unwrap_err(), format!("(a long key): {never}"));
  }

  #[test]
  fn blobs_are_hex_of_their_exact_size() {
    let mut key = vec![0xc4, 32];
    key.extend(0..32);
    let hex = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f";
    assert_eq!(all(&key, |r| r.blob(KEY)).unwrap(), hex);
    // Any bin width.
    let wide = [&[0xc6, 0, 0, 0, 32][..], &key[2..]].concat();
    assert_eq!(all(&wide, |r| r.blob(KEY)).unwrap(), hex);
    assert_eq!(reader(&key[..33]).blob(KEY).unwrap_err(), "a length of 32 with 31 bytes left");
    let short = [&[0xc4, 31][..], &key[2..33]].concat();
    assert_eq!(reader(&short).blob(KEY).unwrap_err(), "a bin of 31 bytes");
    assert_eq!(
      all(&[0xc4, 8, 1, 2, 3, 4, 5, 6, 7, 8], |r| r.blob(PAYMENT_ID)).unwrap(),
      "0102030405060708"
    );
    // The hex as a str is not a bin.
    let as_str = [&[0xd9, 64][..], hex.as_bytes()].concat();
    assert_eq!(reader(&as_str).blob(KEY).unwrap_err(), "expected a bin, found a str");
  }

  #[test]
  fn the_login_is_a_map_with_the_view_key_as_its_bytes() {
    let address = "4".repeat(95);
    let view_key = "0f".repeat(32);
    let login = login(&address, &view_key).unwrap();
    let mut expected = b"login:\x83\xa7account\x82\xa7address\xd9\x5f".to_vec();
    expected.extend(address.as_bytes());
    expected.extend(b"\xa8view_key\xc4\x20");
    expected.extend([0x0f; 32]);
    expected.extend(b"\xa7tx_sync\xc3\xadreceives_only\xc2");
    assert_eq!(*login, expected);
    assert!(login.len() <= 128 + address.len(), "never grown");

    assert!(super::login(&address, &"0f".repeat(31)).is_none());
    assert!(super::login(&address, &format!("{}zz", "0f".repeat(31))).is_none());
    assert!(super::login(&"4".repeat(256), &view_key).is_none());
    let short = super::login("addr", &"AB".repeat(32)).unwrap();
    assert!(
      short.starts_with(b"login:\x83\xa7account\x82\xa7address\xa4addr\xa8view_key\xc4\x20\xab")
    );
  }
}
