//! wallet2's two files.
//!
//! ```text
//! both files: iv [8] | varint length | ChaCha20 ciphertext
//! ```
//!
//! **`<name>.keys`**, under CryptoNight(password): a JSON object whose strings
//! hold raw bytes, so not quite JSON. `key_data` is an epee portable storage
//! object with the keys, whose secrets are covered a second time by a ChaCha20
//! stream under CryptoNight(key ‖ `'k'`).
//!
//! **`<name>`**, the cache, under Keccak(key ‖ `0x8d`): the text `monero wallet
//! cache`, a version, and wallet2's fields in Monero's binary archive. Version
//! 0 is wallet2 0.17 to 0.18.1.0, 1 is up to 0.18.3.4, and 2, with background
//! sync, is everything since: all the apps ever wrote. The Boost archive of
//! 0.16 and before is refused.
//!
//! Nothing is authenticated, so a wrong password shows only as nonsense, and
//! damage only where it can be checked ([`super::Scan`]).

use std::collections::{BTreeMap, BTreeSet, HashMap};

use chacha20::{
  cipher::{KeyIvInit as _, StreamCipher as _},
  ChaCha20Legacy,
};
use curve25519_dalek::scalar::Scalar as DScalar;
use zeroize::Zeroizing;

use monero_wallet::{
  address::{AddressType, MoneroAddress, Network},
  primitives::keccak256,
};

use super::{
  absolute, account, check_polyseed, cryptonight, damaged, payment_id, text, unsupported, ChainTx,
  Fail, Legacy, Output, PoolPayment, Reader, Result, Scan, Send, Source, TxKeys,
};
use crate::{
  keys::{decompress, dpoint, hash_to_dscalar, network_from, AccountKeys},
  state::RECENT_BLOCKS,
};

type Hash = [u8; 32];

pub(super) fn read(keys_file: &[u8], cache: Option<&[u8]>, password: &str) -> Result<Legacy> {
  let keys = Keys::read(keys_file, password)?;
  let (account, mut out) = keys.check()?;
  if let Some(cache) = cache {
    let scan = decrypt_cache(cache, &keys).and_then(|plain| {
      let cache = Cache::read(&plain, &keys)?;
      let scan = scan(&cache, &account, &keys);
      cache.add_to(&mut out);
      scan
    });
    out.scan = Some(scan);
  }
  Ok(out)
}

// ----- The keys file -----

pub(super) struct Keys {
  network: u8,
  spend: Zeroizing<[u8; 32]>,
  view: Zeroizing<[u8; 32]>,
  spend_public: [u8; 32],
  view_public: [u8; 32],
  polyseed: Option<Zeroizing<[u8; 32]>>,
  passphrase: Zeroizing<Vec<u8>>,
  language: String,
  restore_height: Option<u64>,
  /// What the password hashes to: the key to this file, and through one more
  /// hash to the cache.
  file_key: Zeroizing<[u8; 32]>,
}

impl Keys {
  pub(super) fn read(file: &[u8], password: &str) -> Result<Self> {
    if file.starts_with(super::lwsf::MAGIC) || file.starts_with(b"MOXWALLT") {
      return Err(Fail::NotThisFormat);
    }
    let sealed = Sealed::read(file)?;
    let file_key = cryptonight(password.as_bytes());
    let plain = sealed.open(&file_key);
    // `key_data` comes first in every release, so this much says that the
    // password was right.
    if !plain.starts_with(br#"{"key_data":""#) {
      return Err(Fail::WrongPasswordOrDamaged);
    }
    let fields = Json::read(&plain)?;

    for (field, what) in [
      ("multisig", "a multisig wallet"),
      ("watch_only", "a view-only wallet"),
      ("key_on_device", "a hardware wallet"),
    ] {
      if fields.number(field)?.unwrap_or(0) != 0 {
        return unsupported(what);
      }
    }
    let network = match fields.number("nettype")? {
      Some(network @ 0..=2) => u8::try_from(network).expect("at most 2"),
      Some(network) => return unsupported(format!("network {network}")),
      None => return damaged("no network"),
    };

    let key_data = fields.string("key_data")?.unwrap_or_default();
    let mut secrets = KeyData::read(&key_data)?;
    match fields.number("encrypted_secret_keys")?.unwrap_or(0) {
      // wallet2 before 0.13.
      0 => {}
      1 => secrets.uncover(&file_key),
      n => return unsupported(format!("secret key encryption {n}")),
    }
    let KeyData { spend_public, view_public, spend, view, polyseed, passphrase, .. } = secrets;

    // Every keys file monero_c writes has the Polyseed's place, filled with
    // zeros when there is none, and says which. Either will do: what matters is
    // that it gives the spend key.
    let polyseed = match fields.number("polyseed")?.unwrap_or(0) {
      0 => polyseed.filter(|stored| stored.starts_with(b"POLYSEED")),
      _ => Some(polyseed.ok_or_else(|| Fail::Damaged("no Polyseed".to_owned()))?),
    };
    let language = fields.string("seed_language")?.unwrap_or_default();
    Ok(Self {
      network,
      spend,
      view,
      spend_public,
      view_public,
      polyseed,
      passphrase,
      language: text(&language)?.to_owned(),
      restore_height: fields.number("refresh_height")?,
      file_key,
    })
  }

  /// The keys in use, and the wallet with nothing in it yet, if the keys belong
  /// together.
  pub(super) fn check(&self) -> Result<(AccountKeys, Legacy)> {
    let account =
      account(self.network, &self.spend, &self.view, &self.spend_public, &self.view_public)?;
    let polyseed_passphrase = match &self.polyseed {
      Some(stored) => check_polyseed(stored, &self.passphrase, &self.spend)?,
      None => false,
    };
    let empty = Legacy {
      source: Source::Wallet2,
      network: self.network,
      spend: self.spend.clone(),
      view: self.view.clone(),
      spend_public: self.spend_public,
      polyseed: self.polyseed.clone(),
      polyseed_passphrase,
      language: self.language.clone(),
      restore_height: self.restore_height,
      attributes: BTreeMap::new(),
      sends: vec![],
      other_tx_keys: vec![],
      highest_subaddress: 0,
      notes: BTreeMap::new(),
      pool: vec![],
      scan: None,
    };
    Ok((account, empty))
  }
}

/// Either file, still encrypted.
struct Sealed<'a> {
  iv: [u8; 8],
  contents: &'a [u8],
}

impl<'a> Sealed<'a> {
  fn read(file: &'a [u8]) -> Result<Self> {
    let mut r = Reader::new(file);
    let sealed = Self { iv: r.array()?, contents: r.bytes()? };
    r.finish("the contents")?;
    Ok(sealed)
  }

  fn open(&self, key: &Zeroizing<[u8; 32]>) -> Zeroizing<Vec<u8>> {
    let mut plain = Zeroizing::new(self.contents.to_vec());
    ChaCha20Legacy::new((&**key).into(), &self.iv.into()).apply_keystream(&mut plain);
    plain
  }
}

/// The keys file's outer object, as rapidjson writes it: no spaces, numbers and
/// strings only, and in a string any byte from `0x20` up as it is.
struct Json<'a> {
  fields: Vec<(&'a [u8], JsonValue<'a>)>,
}

enum JsonValue<'a> {
  /// Between its quotes, still escaped.
  String(&'a [u8]),
  Number(&'a [u8]),
}

impl<'a> Json<'a> {
  fn read(json: &'a [u8]) -> Result<Self> {
    fn expect(r: &mut Reader<'_>, byte: u8) -> Result<()> {
      if r.u8()? == byte {
        Ok(())
      } else {
        damaged("not the JSON wallet2 writes")
      }
    }
    fn string<'a>(r: &mut Reader<'a>) -> Result<&'a [u8]> {
      expect(r, b'"')?;
      let mut len = 0;
      loop {
        match r.rest.get(len) {
          Some(b'"') => break,
          // Whatever is escaped, it is not the end.
          Some(b'\\') => len += 2,
          Some(_) => len += 1,
          None => return damaged("cut short"),
        }
      }
      let string = r.take(len)?;
      expect(r, b'"')?;
      Ok(string)
    }

    let mut r = Reader::new(json);
    let mut fields: Vec<(&[u8], JsonValue<'_>)> = vec![];
    expect(&mut r, b'{')?;
    loop {
      let name = string(&mut r)?;
      expect(&mut r, b':')?;
      let value = if r.rest.first() == Some(&b'"') {
        JsonValue::String(string(&mut r)?)
      } else {
        let len = r.rest.iter().take_while(|b| !matches!(b, b',' | b'}')).count();
        JsonValue::Number(r.take(len)?)
      };
      if fields.iter().any(|(other, _)| *other == name) {
        return damaged("a field twice");
      }
      fields.push((name, value));
      match r.u8()? {
        b',' => {}
        b'}' => break,
        _ => return damaged("not the JSON wallet2 writes"),
      }
    }
    r.finish("the JSON")?;
    Ok(Self { fields })
  }

  fn get(&self, name: &str) -> Option<&JsonValue<'a>> {
    self.fields.iter().find_map(|(n, value)| (*n == name.as_bytes()).then_some(value))
  }

  fn number(&self, name: &str) -> Result<Option<u64>> {
    match self.get(name) {
      None => Ok(None),
      Some(JsonValue::Number(digits)) => match text(digits)?.parse() {
        Ok(number) => Ok(Some(number)),
        Err(_) => damaged(format!("{name} is not a whole number")),
      },
      Some(JsonValue::String(_)) => damaged(format!("{name} is a string")),
    }
  }

  fn string(&self, name: &str) -> Result<Option<Zeroizing<Vec<u8>>>> {
    match self.get(name) {
      None => Ok(None),
      Some(JsonValue::String(escaped)) => unescape(escaped).map(Some),
      Some(JsonValue::Number(_)) => damaged(format!("{name} is a number")),
    }
  }
}

/// A JSON string's bytes. No longer than `escaped`, so never moved as it grows.
fn unescape(escaped: &[u8]) -> Result<Zeroizing<Vec<u8>>> {
  let mut out = Zeroizing::new(Vec::with_capacity(escaped.len()));
  let mut r = Reader::new(escaped);
  while !r.rest.is_empty() {
    let byte = match r.u8()? {
      b'\\' => match r.u8()? {
        byte @ (b'"' | b'\\' | b'/') => byte,
        b'b' => 0x08,
        b'f' => 0x0c,
        b'n' => b'\n',
        b'r' => b'\r',
        b't' => b'\t',
        // Written for control characters only, as four hex digits.
        b'u' => {
          let mut byte = [0; 2];
          match hex::decode_to_slice(r.take(4)?, &mut byte) {
            Ok(()) if byte[0] == 0 && byte[1] < 0x80 => byte[1],
            _ => return damaged("an escape wallet2 does not write"),
          }
        }
        _ => return damaged("an escape wallet2 does not write"),
      },
      byte => byte,
    };
    out.push(byte);
  }
  Ok(out)
}

/// `cryptonote::account_base`, from its epee portable storage form: a tree of
/// named values, of which it uses strings (raw bytes), integers and objects. No
/// name is used twice in it, so where in the tree one is does not matter.
struct KeyData {
  spend_public: [u8; 32],
  view_public: [u8; 32],
  spend: Zeroizing<[u8; 32]>,
  view: Zeroizing<[u8; 32]>,
  polyseed: Option<Zeroizing<[u8; 32]>>,
  passphrase: Zeroizing<Vec<u8>>,
  iv: [u8; 8],
}

impl KeyData {
  fn read(bytes: &[u8]) -> Result<Self> {
    // Two signature words and version 1.
    const HEADER: &[u8] = &[0x01, 0x11, 0x01, 0x01, 0x01, 0x01, 0x02, 0x01, 0x01];
    let mut r = Reader::new(bytes);
    if r.take(HEADER.len())? != HEADER {
      return damaged("not an epee object");
    }
    let mut strings = BTreeMap::new();
    epee_object(&mut r, 0, &mut strings)?;
    r.finish("the account")?;

    fn fixed<const N: usize>(name: &str, value: Option<&&[u8]>) -> Result<[u8; N]> {
      match value.map(|value| <[u8; N]>::try_from(*value)) {
        Some(Ok(value)) => Ok(value),
        _ => damaged(format!("no usable {name}")),
      }
    }
    let public = |name| fixed(name, strings.get(name.as_bytes()));
    let secret = |name: &str| match strings.get(name.as_bytes()) {
      Some(value) if value.len() == 32 => Reader::new(value).secret(),
      _ => damaged(format!("no usable {name}")),
    };
    Ok(Self {
      spend_public: public("m_spend_public_key")?,
      view_public: public("m_view_public_key")?,
      spend: secret("m_spend_secret_key")?,
      view: secret("m_view_secret_key")?,
      polyseed: match strings.contains_key(b"m_polyseed".as_slice()) {
        true => Some(secret("m_polyseed")?),
        false => None,
      },
      passphrase: Zeroizing::new(
        strings.get(b"m_passphrase".as_slice()).map(|p| p.to_vec()).unwrap_or_default(),
      ),
      // Left out when it is zero.
      iv: match strings.get(b"m_encryption_iv".as_slice()) {
        None => [0; 8],
        iv => fixed("m_encryption_iv", iv)?,
      },
    })
  }

  /// `account_keys::decrypt`: one stream over the secrets, in this order.
  fn uncover(&mut self, file_key: &Zeroizing<[u8; 32]>) {
    let mut data = Zeroizing::new([0; 33]);
    data[..32].copy_from_slice(file_key.as_slice());
    data[32] = b'k';
    let key = cryptonight(data.as_slice());
    let mut stream = ChaCha20Legacy::new((&*key).into(), &self.iv.into());
    stream.apply_keystream(self.spend.as_mut_slice());
    stream.apply_keystream(self.view.as_mut_slice());
    if let Some(polyseed) = &mut self.polyseed {
      stream.apply_keystream(polyseed.as_mut_slice());
    }
    stream.apply_keystream(&mut self.passphrase);
  }
}

/// Collect an epee object's strings, and those of the objects in it, by name.
fn epee_object<'a>(
  r: &mut Reader<'a>,
  depth: usize,
  strings: &mut BTreeMap<&'a [u8], &'a [u8]>,
) -> Result<()> {
  /// The account nests three deep.
  const MAX_DEPTH: usize = 8;
  /// Its two low bits say how many bytes it has.
  fn length(r: &mut Reader<'_>) -> Result<u64> {
    let first = r.u8()?;
    let mut bytes = [0; 8];
    bytes[0] = first;
    let more = (1 << (first & 3)) - 1;
    bytes[1..=more].copy_from_slice(r.take(more)?);
    Ok(u64::from_le_bytes(bytes) >> 2)
  }

  let skip = |r: &mut Reader<'_>, len| r.take(len).map(|_| ());

  if depth == MAX_DEPTH {
    return damaged("nested too deeply");
  }
  let entries = length(r)?;
  // A name's length, a type and a value.
  for _ in 0..r.fits(entries, 3)? {
    let name = r.u8()?;
    let name = r.take(name.into())?;
    match r.u8()? {
      1 | 5 | 9 => skip(r, 8)?,
      2 | 6 => skip(r, 4)?,
      3 | 7 => skip(r, 2)?,
      4 | 8 | 11 => skip(r, 1)?,
      10 => {
        let len = length(r)?;
        let len = r.fits(len, 1)?;
        if strings.insert(name, r.take(len)?).is_some() {
          return damaged("a name twice");
        }
      }
      12 => epee_object(r, depth + 1, strings)?,
      kind => return damaged(format!("epee type {kind}")),
    }
  }
  Ok(())
}

// ----- The cache -----

/// Monero's binary archive (`serialization/`).
impl<'a> Reader<'a> {
  fn u32(&mut self) -> Result<u32> {
    Ok(u32::from_le_bytes(self.array()?))
  }

  fn u64(&mut self) -> Result<u64> {
    Ok(u64::from_le_bytes(self.array()?))
  }

  fn flag(&mut self) -> Result<bool> {
    match self.u8()? {
      0 => Ok(false),
      1 => Ok(true),
      byte => damaged(format!("a flag of {byte}")),
    }
  }

  /// LEB128, in the fewest bytes, as `tools::read_varint` insists.
  fn varint(&mut self) -> Result<u64> {
    let mut out = 0u64;
    for shift in (0..64).step_by(7) {
      let byte = self.u8()?;
      let bits = u64::from(byte & 0x7f);
      if (bits << shift) >> shift != bits || (byte == 0 && shift > 0) {
        break;
      }
      out |= bits << shift;
      if byte & 0x80 == 0 {
        return Ok(out);
      }
    }
    damaged("not a varint")
  }

  fn varint32(&mut self) -> Result<u32> {
    u32::try_from(self.varint()?).or_else(|_| damaged("over 32 bits"))
  }

  fn bytes(&mut self) -> Result<&'a [u8]> {
    let len = self.varint()?;
    let len = self.fits(len, 1)?;
    self.take(len)
  }

  /// A container's items, each at least `min` bytes long.
  fn list<T>(
    &mut self,
    min: usize,
    mut item: impl FnMut(&mut Self) -> Result<T>,
  ) -> Result<Vec<T>> {
    let len = self.varint()?;
    let len = self.fits(len, min)?;
    // An item can take more memory than bytes in the file; all of these are in
    // the file, or the first missing one ends it.
    let mut items = Vec::with_capacity(len.min(self.rest.len() / size_of::<T>().max(1)));
    for _ in 0..len {
      items.push(item(self)?);
    }
    Ok(items)
  }

  /// A pair: a container of two.
  fn pair<A, B>(
    &mut self,
    first: impl FnOnce(&mut Self) -> Result<A>,
    second: impl FnOnce(&mut Self) -> Result<B>,
  ) -> Result<(A, B)> {
    match self.varint()? {
      2 => Ok((first(self)?, second(self)?)),
      _ => damaged("not a pair"),
    }
  }

  /// A map's pairs, by a 32-byte key, in the order stored. `min` is the value's.
  fn pairs<T>(
    &mut self,
    min: usize,
    mut value: impl FnMut(&mut Self) -> Result<T>,
  ) -> Result<Vec<(Hash, T)>> {
    self.list(1 + 32 + min, |r| r.pair(Self::array, &mut value))
  }

  /// A map, which has no key twice.
  fn map<T>(
    &mut self,
    min: usize,
    value: impl FnMut(&mut Self) -> Result<T>,
  ) -> Result<BTreeMap<Hash, T>> {
    let pairs = self.pairs(min, value)?;
    let len = pairs.len();
    let map = pairs.into_iter().collect::<BTreeMap<_, _>>();
    if map.len() != len {
      return damaged("a key twice");
    }
    Ok(map)
  }

  fn string(&mut self) -> Result<String> {
    Ok(text(self.bytes()?)?.to_owned())
  }

  /// The version each of wallet2's structures starts with.
  fn version(&mut self, what: &str, newest: u64) -> Result<u64> {
    match self.varint()? {
      version if version <= newest => Ok(version),
      version => unsupported(format!("{what} version {version}")),
    }
  }
}

/// `cryptonote::transaction_prefix`, as far as it matters here.
pub(super) struct Prefix<'a> {
  version: u64,
  unlock_time: u64,
  coinbase: bool,
  /// Key image and ring of each input.
  pub(super) inputs: Vec<(Hash, Vec<u64>)>,
  /// Amount (0: hidden) and key of each output.
  outputs: Vec<(u64, Hash)>,
  extra: &'a [u8],
}

impl<'a> Prefix<'a> {
  /// The fewest bytes one takes: with no inputs or outputs, as wallet2 stores
  /// one it never had.
  const MIN: usize = 5;

  pub(super) fn read(r: &mut Reader<'a>) -> Result<Self> {
    let version = r.varint()?;
    if !matches!(version, 1 | 2) {
      return damaged(format!("transaction version {version}"));
    }
    let unlock_time = r.varint()?;
    let mut coinbase = false;
    let inputs = r.list(2, |r| match r.u8()? {
      0xff => {
        coinbase = true;
        r.varint()?;
        Ok(None)
      }
      2 => {
        r.varint()?;
        let ring = r.list(1, Reader::varint)?;
        Ok(Some((r.array()?, absolute(ring)?)))
      }
      kind => damaged(format!("input type {kind}")),
    })?;
    if coinbase && inputs.len() != 1 {
      return damaged("a coinbase transaction with other inputs");
    }
    let outputs = r.list(1 + 1 + 32, |r| {
      let amount = r.varint()?;
      let kind = r.u8()?;
      let key = match kind {
        2 | 3 => r.array()?,
        _ => return damaged(format!("output type {kind}")),
      };
      if kind == 3 {
        r.u8()?; // view tag
      }
      Ok((amount, key))
    })?;
    let extra = r.bytes()?;
    let inputs = inputs.into_iter().flatten().collect();
    Ok(Self { version, unlock_time, coinbase, inputs, outputs, extra })
  }

  /// The public keys output `index` may have been made with: the
  /// transaction's (there can be several), and its own if it has one.
  fn public_keys(&self, index: usize) -> Vec<Hash> {
    let (mut keys, mut own) = (vec![], vec![]);
    let mut r = Reader::new(self.extra);
    // As wallet2, use what comes before anything unreadable: a sender can put
    // whatever it likes here.
    let mut field = || -> Result<bool> {
      match r.u8()? {
        1 => keys.push(r.array()?),
        4 => own.extend(r.list(32, Reader::array)?.get(index)),
        // A nonce, a merge-mining tag, and an unofficial one.
        2 | 3 | 0xde => {
          r.bytes()?;
        }
        // Padding, which is last, or unknown.
        _ => return Ok(false),
      }
      Ok(true)
    };
    while field().unwrap_or(false) {}
    keys.append(&mut own);
    keys
  }
}

/// `wallet2::transfer_details`: an output.
struct Transfer<'a> {
  height: u64,
  tx: Prefix<'a>,
  hash: Hash,
  index: u64,
  global_index: u64,
  spent: Option<u64>,
  frozen: bool,
  key_image: Hash,
  mask: Zeroizing<[u8; 32]>,
  amount: u64,
  ringct: bool,
  account: u32,
  subaddress: u32,
}

impl<'a> Transfer<'a> {
  const MIN: usize = 8 + Prefix::MIN + 32 + 2 * 8 + 2 + 8 + 2 * 32 + 8 + 3 + 8 + 2 * 4 + 1 + 3;

  fn read(r: &mut Reader<'a>) -> Result<Self> {
    let height = r.u64()?;
    let tx = Prefix::read(r)?;
    let hash = r.array()?;
    let (index, global_index) = (r.u64()?, r.u64()?);
    let (spent, frozen) = (r.flag()?, r.flag()?);
    let spent_height = r.u64()?;
    let (key_image, mask, amount) = (r.array()?, r.secret()?, r.u64()?);
    let (ringct, key_image_known) = (r.flag()?, r.flag()?);
    r.flag()?; // key image asked for (view-only wallets)
    r.u64()?; // which of the transaction's public keys
    let (account, subaddress) = (r.u32()?, r.u32()?);
    let key_image_partial = r.flag()?;
    let multisig = (r.varint()?, r.varint()?);
    if key_image_partial || multisig != (0, 0) {
      return unsupported("a multisig output");
    }
    if !key_image_known {
      return unsupported("an output without its key image");
    }
    r.list(1 + 1 + 32, |r| r.pair(Reader::varint, |r| r.take(32)))?; // uses in others' rings
    Ok(Self {
      height,
      tx,
      hash,
      index,
      global_index,
      spent: spent.then_some(spent_height),
      frozen,
      key_image,
      mask,
      amount,
      ringct,
      account,
      subaddress,
    })
  }
}

/// `wallet2::payment_details`: what one transaction paid to one subaddress.
/// Change is not listed.
struct Payment {
  tx: Hash,
  amount: u64,
  fee: u64,
  height: u64,
  timestamp: u64,
  account: u32,
  subaddress: u32,
}

impl Payment {
  const MIN: usize = 1 + 32 + 6 + 1 + 2 * 4;

  fn read(r: &mut Reader<'_>) -> Result<Self> {
    r.version("payment", 0)?;
    let tx = r.array()?;
    let amount = r.varint()?;
    r.list(1, Reader::varint)?; // the amount of each output
    let (fee, height) = (r.varint()?, r.varint()?);
    r.varint()?; // unlock time
    let timestamp = r.varint()?;
    r.flag()?; // coinbase
    let (account, subaddress) = (r.u32()?, r.u32()?);
    Ok(Self { tx, amount, fee, height, timestamp, account, subaddress })
  }

  fn pool_payment(&self) -> PoolPayment {
    PoolPayment {
      tx: self.tx,
      amount: self.amount,
      key: None,
      seen: self.timestamp,
      account: self.account,
      subaddress: self.subaddress,
    }
  }
}

/// `wallet2::confirmed_transfer_details` and `unconfirmed_transfer_details`.
struct Spend {
  amount_in: u64,
  /// To everyone, change included.
  amount_out: u64,
  /// `None`: not known.
  change: Option<u64>,
  destinations: Vec<Destination>,
  payment_id: Hash,
  timestamp: u64,
  mined: Option<u64>,
  failed: bool,
  account: u32,
  key_images: Vec<Hash>,
  rings: Vec<(Hash, Vec<u64>)>,
}

/// `cryptonote::tx_destination_entry`.
struct Destination {
  address: String,
  amount: u64,
  spend_public: Hash,
}

impl Spend {
  const MIN: usize = 1 + 4 + 1 + 32 + 2 + 1 + 1 + 1;

  fn read(r: &mut Reader<'_>, mined: bool, network: Network) -> Result<Self> {
    let version = r.version("send", 1)?;
    let inputs = if !mined || version >= 1 { Prefix::read(r)?.inputs } else { vec![] };
    let (amount_in, amount_out, change) = (r.varint()?, r.varint()?, r.varint()?);
    // Of the block, or the time it was sent, which `timestamp` repeats.
    let height_or_time = r.varint()?;
    let destinations = r.list(1 + 1 + 64 + 2, Unaddressed::read)?;
    let payment_id = r.array()?;
    let state = if !mined && version >= 1 { r.varint()? } else { 0 };
    if state > 2 {
      return damaged(format!("a send in state {state}"));
    }
    let timestamp = r.varint()?;
    if mined {
      r.varint()?; // unlock time
    }
    let account = r.varint32()?;
    r.list(1, Reader::varint)?; // subaddresses spent from
    let rings = r.list(1 + 32 + 1, |r| {
      let (image, ring) = r.pair(Reader::array, |r| r.list(1, Reader::varint))?;
      Ok((image, absolute(ring)?))
    })?;
    // A send found by scanning has no transaction, only the rings; one from
    // before wallet2 kept rings has only the transaction.
    let mut key_images = inputs.into_iter().map(|(image, _)| image).collect::<Vec<_>>();
    if key_images.is_empty() {
      key_images = rings.iter().map(|(image, _)| *image).collect();
    }
    Ok(Self {
      amount_in,
      amount_out,
      change: (change != u64::MAX).then_some(change),
      destinations: destinations
        .into_iter()
        .map(|d| d.address(network, &payment_id))
        .collect::<Result<_>>()?,
      payment_id,
      timestamp,
      mined: mined.then_some(height_or_time),
      failed: state == 2,
      account,
      key_images,
      rings,
    })
  }

  fn fee(&self) -> u64 {
    // Both are 0 if wallet2 was told not to keep them.
    self.amount_in.saturating_sub(self.amount_out)
  }

  fn into_send(self, tx: Hash, tx_keys: Option<TxKeys>) -> Send {
    Send {
      tx,
      tx_keys: tx_keys.unwrap_or(TxKeys::Shared(vec![])),
      fee: self.fee(),
      destinations: self.destinations.into_iter().map(|d| (d.address, d.amount)).collect(),
      change: self.change.unwrap_or(0),
      key_images: self.key_images,
      rings: self.rings,
      timestamp: self.timestamp,
      mined: self.mined,
      failed: self.failed,
      payment_id: payment_id(&self.payment_id),
    }
  }
}

/// A destination as stored. Its text is there only if the sender gave wallet2
/// one, which some callers do not; else it is made from the keys.
struct Unaddressed<'a> {
  original: &'a [u8],
  amount: u64,
  spend_public: Hash,
  view_public: Hash,
  subaddress: bool,
  integrated: bool,
}

impl<'a> Unaddressed<'a> {
  fn read(r: &mut Reader<'a>) -> Result<Self> {
    Ok(Self {
      original: r.bytes()?,
      amount: r.varint()?,
      spend_public: r.array()?,
      view_public: r.array()?,
      subaddress: r.flag()?,
      integrated: r.flag()?,
    })
  }

  /// `tx_destination_entry::address`.
  fn address(self, network: Network, payment_id: &Hash) -> Result<Destination> {
    let address = if self.original.is_empty() {
      let kind = match (self.integrated, self.subaddress) {
        (true, _) => AddressType::LegacyIntegrated(payment_id[..8].try_into().expect("8 bytes")),
        (false, true) => AddressType::Subaddress,
        (false, false) => AddressType::Legacy,
      };
      let unusable = || Fail::Damaged("a recipient's address".to_owned());
      let key = |key| decompress(key).map_err(|_| unusable());
      MoneroAddress::new(network, kind, key(self.spend_public)?, key(self.view_public)?)
        .map_err(|_| unusable())?
        .to_string()
    } else {
      text(self.original)?.to_owned()
    };
    Ok(Destination { address, amount: self.amount, spend_public: self.spend_public })
  }
}

/// wallet2's own fields, in the cache's order.
pub(super) struct Cache<'a> {
  /// The first block whose hash is kept.
  first_block: u64,
  next_height: u64,
  genesis: Hash,
  recent: Vec<(u64, Hash)>,
  transfers: Vec<Transfer<'a>>,
  /// Key image to its place in `transfers`.
  key_images: BTreeMap<Hash, u64>,
  unmined: BTreeMap<Hash, Spend>,
  /// By payment ID.
  payments: Vec<(Hash, Payment)>,
  tx_keys: BTreeMap<Hash, Zeroizing<[u8; 32]>>,
  mined: BTreeMap<Hash, Spend>,
  notes: BTreeMap<Hash, String>,
  /// By payment ID.
  pool: Vec<(Hash, Payment)>,
  /// Public spend key to index, for every subaddress the wallet looks for.
  subaddresses: HashMap<Hash, (u32, u32)>,
  /// How many subaddresses of account 0 have a label, if an empty one: those
  /// handed out or paid.
  labelled: usize,
  additional_tx_keys: BTreeMap<Hash, Vec<Zeroizing<[u8; 32]>>>,
  attributes: BTreeMap<String, String>,
  /// Transactions a background sync found, not yet worked into the rest.
  unmerged: bool,
}

/// Decrypt the cache with a key made from the keys file's.
pub(super) fn decrypt_cache(file: &[u8], keys: &Keys) -> Result<Zeroizing<Vec<u8>>> {
  let mut data = Zeroizing::new([0; 33]);
  data[..32].copy_from_slice(keys.file_key.as_slice());
  data[32] = 0x8d;
  Ok(Sealed::read(file)?.open(&Zeroizing::new(keccak256([data.as_slice()]))))
}

impl<'a> Cache<'a> {
  pub(super) fn read(plain: &'a [u8], keys: &Keys) -> Result<Self> {
    let network = network_from(keys.network.into()).or_else(|_| damaged("no network"))?;
    let Some(plain) = plain.strip_prefix(b"monero wallet cache") else {
      if plain.starts_with(b"\x01\x16serialization::archive") {
        return unsupported("a cache in wallet2's old (Boost) format");
      }
      return Err(Fail::WrongPasswordOrDamaged);
    };
    let r = &mut Reader::new(plain);
    let version = r.version("cache", 2)?;

    r.version("block list", 0)?;
    let first_block = r.varint()?;
    let genesis = r.array()?;
    let count = r.varint()?;
    let count = r.fits(count, 32)?;
    let blocks = r.take(count * 32)?;
    let next_height = u64::try_from(count)
      .ok()
      .and_then(|count| first_block.checked_add(count))
      .ok_or_else(|| Fail::Damaged("a height past 64 bits".to_owned()))?;
    // wallet2 may keep every block since the first payment.
    let recent = (0..next_height)
      .rev()
      .zip(blocks.rchunks_exact(32).take(RECENT_BLOCKS))
      .map(|(height, hash)| (height, hash.try_into().expect("32 bytes")))
      .collect::<Vec<_>>();

    let transfers = r.list(Transfer::MIN, Transfer::read)?;
    if (r.array()?, r.array()?) != (keys.spend_public, keys.view_public) {
      return damaged("the cache is another wallet's");
    }
    let key_images = r.map(1, Reader::varint)?;
    let unmined = r.map(Spend::MIN, |r| Spend::read(r, false, network))?;
    let payments = r.pairs(Payment::MIN, Payment::read)?;
    let tx_keys = r.map(32, Reader::secret)?;
    let mined = r.map(Spend::MIN, |r| Spend::read(r, true, network))?;
    let notes = r.map(1, Reader::string)?;
    let pool = r.pairs(1 + Payment::MIN + 1, |r| {
      r.version("pool payment", 0)?;
      let payment = Payment::read(r)?;
      r.flag()?; // a double spend was seen
      Ok(payment)
    })?;
    r.pairs(1, Reader::varint)?; // output keys to outputs
    r.list(1 + 64 + 8 + 1 + 2, |r| {
      // The address book, which the apps never had.
      r.version("address book", 0)?;
      r.take(64 + 8)?;
      r.bytes()?;
      r.flag()?;
      r.flag()
    })?;
    // Pool transactions already looked at.
    for _ in 0..2 {
      r.list(32, |r| r.take(32))?;
    }
    let subaddresses = r.pairs(8, |r| Ok((r.u32()?, r.u32()?)))?.into_iter().collect();
    let labels = r.list(1, |r| Ok(r.list(1, Reader::bytes)?.len()))?;
    let additional_tx_keys = r.map(1, |r| r.list(32, Reader::secret))?;
    let attributes = r.list(3, |r| r.pair(Reader::string, Reader::string))?;
    // Account tags: a description of each, and each account's.
    r.pair(|r| r.list(3, |r| r.pair(Reader::bytes, Reader::bytes)), |r| r.list(1, Reader::bytes))?;
    r.flag()?; // rings copied to the ring database
    r.u64()?; // the last block's reward
    r.pairs(1, Reader::bytes)?; // hardware wallet data
    r.u64()?; // hardware wallet's last sync
    r.pairs(32, |r| r.take(32))?; // key images of a cold wallet
    r.take(32)?; // a key to pay RPC servers with
    if version >= 1 {
      r.flag()?; // has ever refreshed from a node
    }
    let mut unmerged = false;
    if version >= 2 {
      r.version("background sync", 0)?;
      r.flag()?;
      r.u64()?;
      // Not read further: they hold whole transactions, and are there only if a
      // wallet that syncs in the background under its own password was cut
      // short. The apps' do so under another password, in a file of their own.
      unmerged = r.varint()? != 0;
      if !unmerged {
        r.u64()?;
        for _ in 0..3 {
          r.varint()?;
        }
      }
    }
    if !unmerged {
      r.finish("the cache")?;
    }

    let count = attributes.len();
    let attributes = attributes.into_iter().collect::<BTreeMap<_, _>>();
    if attributes.len() != count {
      return damaged("an attribute twice");
    }
    Ok(Self {
      first_block,
      next_height,
      genesis,
      recent: recent.into_iter().rev().collect(),
      transfers,
      key_images,
      unmined,
      payments,
      tx_keys,
      mined,
      notes,
      pool,
      subaddresses,
      labelled: labels.first().copied().unwrap_or(0),
      additional_tx_keys,
      attributes,
      unmerged,
    })
  }

  fn highest_subaddress(&self) -> u32 {
    let paid = self.payments.iter().chain(&self.pool).map(|(_, p)| (p.account, p.subaddress));
    let owned = self.transfers.iter().map(|t| (t.account, t.subaddress));
    let highest = paid.chain(owned).filter(|(account, _)| *account == 0).map(|(_, i)| i).max();
    let labelled = u32::try_from(self.labelled.saturating_sub(1)).unwrap_or(u32::MAX);
    highest.unwrap_or(0).max(labelled)
  }

  /// Everything but the scan.
  pub(super) fn add_to(self, out: &mut Legacy) {
    out.highest_subaddress = self.highest_subaddress();
    out.pool = self.pool.iter().map(|(_, seen)| seen.pool_payment()).collect();

    let mut additional = self.additional_tx_keys;
    let mut keys = BTreeMap::new();
    for (tx, key) in self.tx_keys {
      let additional = additional.remove(&tx).unwrap_or_default();
      // wallet2 reads a key of zeros as none.
      if *key != [0; 32] {
        let mut all = Vec::with_capacity(1 + additional.len());
        all.push(key);
        all.extend(additional);
        keys.insert(tx, TxKeys::Shared(all));
      }
    }
    // wallet2 moves a send from one list to the other; if both had it, the
    // block says more.
    let mut unmined = self.unmined;
    unmined.retain(|tx, _| !self.mined.contains_key(tx));
    for (tx, spend) in self.mined.into_iter().chain(unmined) {
      let tx_keys = keys.remove(&tx);
      out.sends.push(spend.into_send(tx, tx_keys));
    }
    out.other_tx_keys = keys.into_iter().collect();
    out.attributes = self.attributes;
    out.notes = self.notes;
  }
}

/// The hash of each network's first block.
const GENESIS: [&str; 3] = [
  "418015bb9ae982a1975da7d79277c2705727a56894ba0fb246adaabb1f4632e3",
  "48ca7cd3c8de5b6a4d53d2861fbdaedca141553559f9be9520068053cda8430b",
  "76ee3cc98646292206cd3e86f74d88b4dcc1d937088645e9b0cbca84b7ce74eb",
];

/// The first block on each network whose hidden amounts must all have masks
/// derived from the output's shared secret (hard fork 11).
const DERIVED_MASKS: [u64; 3] = [1_788_720, 1_155_038, 269_720];

/// The scan, if everything that can be checked holds ([`Scan`]).
pub(super) fn scan(cache: &Cache<'_>, account: &AccountKeys, keys: &Keys) -> Result<Scan> {
  if cache.unmerged {
    return unsupported("a background sync not worked in");
  }
  if hex::encode(cache.genesis) != GENESIS[usize::from(keys.network)] {
    return damaged("the cache is another network's");
  }
  if cache
    .key_images
    .values()
    .any(|at| usize::try_from(*at).map_or(true, |at| at >= cache.transfers.len()))
  {
    return damaged("a key image of no output");
  }
  let txs = mined_transactions(cache)?;
  check_amounts(cache)?;
  check_spent(cache)?;
  check_global_indexes(cache)?;

  // One row for each subaddress a transaction paid, so one payment ID.
  let ids = cache
    .payments
    .iter()
    .map(|(id, p)| ((p.tx, p.account, p.subaddress), id))
    .collect::<HashMap<_, _>>();
  let mut outputs = Vec::with_capacity(cache.transfers.len());
  for (at, transfer) in cache.transfers.iter().enumerate() {
    if cache.key_images.get(&transfer.key_image).map(|i| usize::try_from(*i)) != Some(Ok(at)) {
      return damaged("an output's key image is not listed as its");
    }
    let id = ids.get(&(transfer.hash, transfer.account, transfer.subaddress));
    outputs.push(output(transfer, account, keys, id.map_or(&[], |id| id.as_slice()))?);
  }
  Ok(Scan { next_height: cache.next_height, recent: cache.recent.clone(), outputs, txs })
}

/// An output, once proven to be this wallet's.
fn output(
  transfer: &Transfer<'_>,
  account: &AccountKeys,
  keys: &Keys,
  id: &[u8],
) -> Result<Output> {
  let tx = &transfer.tx;
  let found = usize::try_from(transfer.index)
    .ok()
    .and_then(|index| Some((tx.outputs.get(index)?, tx.public_keys(index))));
  let Some(((public_amount, key), public_keys)) = found else {
    return damaged("an output its transaction does not have");
  };
  let point = decompress(*key).or_else(|_| damaged("an output key that is not a point"))?;

  let subaddress = Zeroizing::new(account.subaddress_offset(transfer.account, transfer.subaddress));
  let opened = public_keys.into_iter().find_map(|public| {
    let public = dpoint(&decompress(public).ok()?);
    let shared = Zeroizing::new(account.output_shared_scalar(&public, transfer.index));
    let offset = Zeroizing::new(*shared + *subaddress);
    let key_image = account.key_image(&point, &offset).ok()?;
    Some((shared, offset, key_image))
  });
  let Some((shared, offset, key_image)) = opened else {
    return damaged("an output that is not this wallet's");
  };
  if key_image != transfer.key_image {
    return damaged("a wrong key image");
  }

  // Hidden amounts are written as 0; a public one has a mask of 1.
  let hidden = *public_amount == 0;
  let one = *transfer.mask == DScalar::ONE.to_bytes();
  if !hidden && (*public_amount != transfer.amount || !one) {
    return damaged("a public amount that is not the transaction's");
  }
  if transfer.ringct != (hidden || (tx.coinbase && tx.version == 2)) {
    return damaged("an output of the wrong kind");
  }
  if hidden && transfer.height >= DERIVED_MASKS[usize::from(keys.network)] {
    let mut data = Zeroizing::new([0; 15 + 32]);
    data[..15].copy_from_slice(b"commitment_mask");
    data[15..].copy_from_slice(Zeroizing::new(shared.to_bytes()).as_slice());
    let mask = Zeroizing::new(hash_to_dscalar(data.as_slice()));
    if *Zeroizing::new(mask.to_bytes()) != *transfer.mask {
      return damaged("a wrong mask");
    }
  }

  Ok(Output {
    tx: transfer.hash,
    index: transfer.index,
    global_index: transfer.global_index,
    amount: transfer.amount,
    height: transfer.height,
    coinbase: tx.coinbase,
    ringct: transfer.ringct,
    unlock_time: tx.unlock_time,
    account: transfer.account,
    subaddress: transfer.subaddress,
    key: *key,
    key_offset: Zeroizing::new(offset.to_bytes()),
    mask: transfer.mask.clone(),
    key_image,
    spent: transfer.spent,
    frozen: transfer.frozen,
    payment_id: payment_id(id),
  })
}

/// Every mined transaction the payments and sends name. Where several rows, or
/// an output, name the same one, they agree on its block.
fn mined_transactions(cache: &Cache<'_>) -> Result<Vec<ChainTx>> {
  let paid = cache.payments.iter().map(|(_, p)| (p.tx, p.height, p.timestamp, p.fee));
  let sent = cache.mined.iter().map(|(tx, s)| (*tx, s.mined.unwrap_or(0), s.timestamp, s.fee()));
  let mut txs = BTreeMap::new();
  for (tx, height, timestamp, fee) in paid.chain(sent) {
    let first = txs.entry(tx).or_insert(ChainTx { tx, height, timestamp, fee });
    if (first.height, first.timestamp) != (height, timestamp) {
      return damaged("a transaction in two blocks");
    }
    if height >= cache.next_height {
      return damaged("a transaction in a block not scanned");
    }
  }
  for transfer in &cache.transfers {
    // wallet2 drops the hashes before its first output's block, never later
    // ones; so a first block that is too high shows here.
    if transfer.height < cache.first_block {
      return damaged("an output from before the first block");
    }
    match txs.get(&transfer.hash) {
      Some(tx) if tx.height == transfer.height => {}
      Some(_) => return damaged("an output in another block than its payment"),
      None => return damaged("an output of an unknown transaction"),
    }
  }
  Ok(txs.into_values().collect())
}

/// Whether the outputs of each transaction come to what wallet2 listed as paid
/// by it, plus, for one of ours, the change; and whether each of ours spent
/// what its inputs are worth.
fn check_amounts(cache: &Cache<'_>) -> Result<()> {
  // A sum of 64-bit amounts, fewer than 2^64 of them, fits.
  let mut owned = BTreeMap::<Hash, i128>::new();
  for transfer in &cache.transfers {
    *owned.entry(transfer.hash).or_default() += i128::from(transfer.amount);
  }
  for (_, payment) in &cache.payments {
    *owned.entry(payment.tx).or_default() -= i128::from(payment.amount);
  }
  for (tx, spend) in &cache.mined {
    let left = owned.entry(*tx).or_default();
    let change = i128::from(spend.change.unwrap_or(0));
    // What we sent to ourselves within the account is not listed as paid. It
    // may be counted in the change already.
    let to_self = spend
      .destinations
      .iter()
      .filter(|d| cache.subaddresses.get(&d.spend_public).is_some_and(|i| i.0 == spend.account))
      .map(|d| i128::from(d.amount))
      .sum::<i128>();
    *left -= if *left == change { change } else { change + to_self };
  }
  // wallet2 can list part of one transaction's amount under another. Then what
  // is missing in one place is in the other.
  if owned.values().sum::<i128>() != 0 {
    return damaged("amounts that do not add up");
  }

  let amounts = cache.transfers.iter().map(|t| (t.key_image, t.amount)).collect::<HashMap<_, _>>();
  for spend in cache.mined.values() {
    let inputs = spend.key_images.iter().filter_map(|image| amounts.get(image));
    if inputs.map(|amount| u128::from(*amount)).sum::<u128>() != u128::from(spend.amount_in) {
      return damaged("a send that does not add up");
    }
  }
  Ok(())
}

/// Whether the outputs recorded as spent are the ones the sends spent: the
/// mined ones, at their heights, and those under way, at height 0.
fn check_spent(cache: &Cache<'_>) -> Result<()> {
  let mut spent = BTreeMap::new();
  for spend in cache.mined.values() {
    for image in &spend.key_images {
      if spent.insert(image, (spend.mined, None)).is_some() {
        return damaged("an output spent twice");
      }
    }
    for (image, ring) in &spend.rings {
      match spent.get_mut(image) {
        Some((_, known)) => *known = Some(ring),
        None => return damaged("a ring of no input"),
      }
    }
  }
  let under_way = cache.unmined.values().filter(|spend| !spend.failed);
  let under_way = under_way.flat_map(|spend| &spend.key_images).collect::<BTreeSet<_>>();
  for transfer in &cache.transfers {
    match spent.get(&transfer.key_image) {
      Some((height, ring)) => {
        if transfer.spent != *height {
          return damaged("an output spent in another block than its transaction");
        }
        if ring.is_some_and(|ring| !ring.contains(&transfer.global_index)) {
          return damaged("an output that is not in its own ring");
        }
      }
      // Older releases also said 0 for a spend another copy of the wallet had
      // under way, without listing it. That is refused with the rest: only a
      // new scan can tell what became of it.
      None => match transfer.spent {
        None => {}
        Some(0) if under_way.contains(&transfer.key_image) => {}
        Some(_) => return damaged("an output spent by no transaction"),
      },
    }
  }
  Ok(())
}

/// Whether the RingCT outputs are numbered as a chain numbers them: upwards from
/// block to block, and one after another within a transaction.
fn check_global_indexes(cache: &Cache<'_>) -> Result<()> {
  let mut ringct = cache.transfers.iter().filter(|t| t.ringct).collect::<Vec<_>>();
  ringct.sort_by_key(|t| (t.height, t.global_index));
  let ordered = ringct.windows(2).all(|pair| {
    let (a, b) = (pair[0], pair[1]);
    a.global_index < b.global_index
      && (a.hash != b.hash || b.index.checked_sub(a.index) == Some(b.global_index - a.global_index))
  });
  // The same output twice would pass as neither.
  let distinct = cache.transfers.iter().map(|t| (t.hash, t.index)).collect::<BTreeSet<_>>();
  if !ordered || distinct.len() != cache.transfers.len() {
    return damaged("global indexes out of order");
  }
  Ok(())
}
