//! Wallet files in both formats, written here from random keys and read back.
//! The writers follow the C++ that defines the formats, not the readers: each
//! writes every field, with the ones the readers skip filled in too.

use std::{
  collections::BTreeMap,
  time::{Duration, Instant},
};

use chacha20::{
  cipher::{KeyIvInit as _, StreamCipher as _},
  ChaCha20Legacy,
};
use curve25519_dalek::{
  constants::{ED25519_BASEPOINT_POINT, ED25519_BASEPOINT_TABLE},
  scalar::Scalar as DScalar,
};
use rand_core::{OsRng, RngCore as _};
use zeroize::Zeroizing;

use monero_wallet::{
  address::{AddressType, MoneroAddress, Network},
  primitives::keccak256,
};
use polyseed::{Language, Polyseed};

use super::*;
use crate::{
  keys::{hash_to_dscalar, mpoint, write_varint},
  seed::polyseed_key_64,
};

type Hash = [u8; 32];

pub const PASSWORD: &str = "correct horse é";
/// Mainnet's first block.
const MAINNET: &str = "418015bb9ae982a1975da7d79277c2705727a56894ba0fb246adaabb1f4632e3";
/// A mainnet height past the last hard fork.
const HEIGHT: u64 = 3_000_000;

fn random<const N: usize>() -> [u8; N] {
  let mut out = [0; N];
  OsRng.fill_bytes(&mut out);
  out
}

fn below(n: usize) -> usize {
  usize::try_from(OsRng.next_u64() % u64::try_from(n).unwrap()).unwrap()
}

fn scalar() -> DScalar {
  DScalar::from_bytes_mod_order(random())
}

fn public(secret: &DScalar) -> Hash {
  (secret * ED25519_BASEPOINT_TABLE).compress().to_bytes()
}

fn secret(scalar: &DScalar) -> Zeroizing<Hash> {
  Zeroizing::new(scalar.to_bytes())
}

/// A Polyseed as tevador's `polyseed_store` writes it.
fn stored(seed: &Polyseed, features: u16) -> Zeroizing<Hash> {
  let birthday = u16::try_from((seed.birthday() - 1_635_768_000) / 2_629_746).unwrap();
  let mut out = Zeroizing::new([0; 32]);
  out[..8].copy_from_slice(b"POLYSEED");
  out[8..10].copy_from_slice(&((features << 10) | birthday).to_le_bytes());
  out[10..29].copy_from_slice(&seed.entropy()[..19]);
  out[29] = 0xff;
  // Any checksum: it is not checked.
  out[30..].copy_from_slice(&(0x7000u16 | 0x123).to_le_bytes());
  out
}

/// A wallet with nothing in it, made from a new Polyseed.
fn empty(source: Source) -> (Legacy, AccountKeys) {
  let seed = Polyseed::new(&mut OsRng, Language::Spanish);
  let spend = Zeroizing::new(polyseed_key_64(&seed)[..32].try_into().unwrap());
  let account = AccountKeys::from_spend_bytes(spend, Network::Mainnet).unwrap();
  let wallet = Legacy {
    source,
    network: 0,
    spend: account.secret_spend_bytes().unwrap(),
    view: account.secret_view_bytes(),
    spend_public: hex::decode(account.public_spend_hex()).unwrap().try_into().unwrap(),
    polyseed: Some(stored(&seed, 0)),
    polyseed_passphrase: false,
    language: "español".to_owned(),
    restore_height: Some(HEIGHT - 5_000),
    attributes: [("a \"quoted\" name", "value ✓"), ("empty", "")]
      .map(|(k, v)| (k.to_owned(), v.to_owned()))
      .into(),
    sends: vec![],
    other_tx_keys: vec![],
    highest_subaddress: 0,
    notes: [(random(), "paid back".to_owned()), (random(), "Aléx\n".to_owned())].into(),
    pool: vec![],
    scan: None,
  };
  (wallet, account)
}

// ----- wallet2's formats -----

/// Monero's binary archive.
#[derive(Default)]
struct Archive(Vec<u8>);

impl Archive {
  fn raw(&mut self, bytes: &[u8]) -> &mut Self {
    self.0.extend_from_slice(bytes);
    self
  }
  fn var(&mut self, n: u64) -> &mut Self {
    write_varint(n, &mut self.0);
    self
  }
  fn count(&mut self, n: usize) -> &mut Self {
    self.var(n.try_into().unwrap())
  }
  fn u32(&mut self, n: u32) -> &mut Self {
    self.raw(&n.to_le_bytes())
  }
  fn u64(&mut self, n: u64) -> &mut Self {
    self.raw(&n.to_le_bytes())
  }
  fn flag(&mut self, b: bool) -> &mut Self {
    self.raw(&[b.into()])
  }
  fn bytes(&mut self, bytes: &[u8]) -> &mut Self {
    self.count(bytes.len()).raw(bytes)
  }
  fn list<T>(
    &mut self,
    items: impl IntoIterator<Item = T>,
    mut item: impl FnMut(&mut Self, T),
  ) -> &mut Self {
    let items = items.into_iter().collect::<Vec<_>>();
    self.count(items.len());
    items.into_iter().for_each(|i| item(self, i));
    self
  }
  /// A map with 32-byte keys.
  fn map<'a, T: 'a>(
    &mut self,
    items: impl IntoIterator<Item = (&'a Hash, T)>,
    mut value: impl FnMut(&mut Self, T),
  ) -> &mut Self {
    self.list(items, |a, (key, v)| value(a.var(2).raw(key), v))
  }
}

fn relative(ring: &[u64]) -> Vec<u64> {
  let before = std::iter::once(0).chain(ring.iter().copied());
  ring.iter().zip(before).map(|(at, before)| at - before).collect()
}

/// Either file's encryption.
fn seal(plain: &[u8], key: &Hash) -> Vec<u8> {
  let iv = random::<8>();
  let mut sealed = plain.to_vec();
  ChaCha20Legacy::new(key.into(), &iv.into()).apply_keystream(&mut sealed);
  let mut out = Archive(iv.to_vec());
  out.bytes(&sealed);
  out.0
}

/// What the keys file has besides the wallet.
pub struct KeysFile<'a> {
  view_public: Hash,
  passphrase: &'a [u8],
  /// Fields to change, or to add.
  json: &'a [(&'a str, &'a str)],
  /// Whether the secrets are encrypted a second time.
  covered: bool,
}

impl KeysFile<'_> {
  fn of(account: &AccountKeys) -> Self {
    let view_public = hex::decode(account.public_view_hex()).unwrap().try_into().unwrap();
    Self { view_public, passphrase: b"", json: &[], covered: true }
  }

  /// The JSON inside.
  fn plain(&self, wallet: &Legacy) -> Vec<u8> {
    fn string(out: &mut Vec<u8>, name: &str, value: &[u8]) {
      out.push(name.len().try_into().unwrap());
      out.extend_from_slice(name.as_bytes());
      out.push(10);
      // In the narrowest of epee's lengths that will do.
      if value.len() < 64 {
        out.push(u8::try_from(value.len()).unwrap() << 2);
      } else {
        out.extend_from_slice(&((u16::try_from(value.len()).unwrap() << 2) | 1).to_le_bytes());
      }
      out.extend_from_slice(value);
    }
    fn object(out: &mut Vec<u8>, name: &str, entries: u8) {
      out.push(name.len().try_into().unwrap());
      out.extend_from_slice(name.as_bytes());
      out.extend_from_slice(&[12, entries << 2]);
    }

    let iv = random::<8>();
    let polyseed = wallet.polyseed.as_ref().map_or([0; 32], |p| **p);
    let mut secrets = [&*wallet.spend, &*wallet.view, &polyseed].map(|s| s.to_vec()).concat();
    secrets.extend_from_slice(self.passphrase);
    if self.covered {
      let outer = cryptonight(PASSWORD.as_bytes());
      let key = cryptonight(&[outer.as_slice(), b"k"].concat());
      ChaCha20Legacy::new((&*key).into(), &iv.into()).apply_keystream(&mut secrets);
    }

    let mut data = vec![0x01, 0x11, 0x01, 0x01, 0x01, 0x01, 0x02, 0x01, 0x01, 2 << 2];
    object(&mut data, "m_keys", 6);
    object(&mut data, "m_account_address", 2);
    string(&mut data, "m_spend_public_key", &wallet.spend_public);
    string(&mut data, "m_view_public_key", &self.view_public);
    string(&mut data, "m_spend_secret_key", &secrets[..32]);
    string(&mut data, "m_view_secret_key", &secrets[32..64]);
    string(&mut data, "m_encryption_iv", &iv);
    string(&mut data, "m_polyseed", &secrets[64..96]);
    string(&mut data, "m_passphrase", &secrets[96..]);
    data.push(20);
    data.extend_from_slice(b"m_creation_timestamp\x05");
    data.extend_from_slice(&1_700_000_000u64.to_le_bytes());

    // As rapidjson writes a string: control characters, quotes and
    // backslashes escaped, everything else as it is.
    let quote = |bytes: &[u8]| {
      let mut out = vec![b'"'];
      for byte in bytes {
        match byte {
          b'"' | b'\\' => out.extend_from_slice(&[b'\\', *byte]),
          b'\n' => out.extend_from_slice(b"\\n"),
          b'\r' => out.extend_from_slice(b"\\r"),
          b'\t' => out.extend_from_slice(b"\\t"),
          0x08 => out.extend_from_slice(b"\\b"),
          0x0c => out.extend_from_slice(b"\\f"),
          0..=0x1f => out.extend_from_slice(format!("\\u{byte:04X}").as_bytes()),
          _ => out.push(*byte),
        }
      }
      out.push(b'"');
      out
    };
    let height = wallet.restore_height.unwrap_or(0).to_string();
    let network = wallet.network.to_string();
    let mut fields =
      vec![("key_data", quote(&data)), ("seed_language", quote(wallet.language.as_bytes()))];
    for (name, value) in [
      ("key_on_device", "0"),
      ("watch_only", "0"),
      ("multisig", "0"),
      ("multisig_threshold", "0"),
      ("refresh_height", height.as_str()),
      ("nettype", network.as_str()),
      ("encrypted_secret_keys", if self.covered { "1" } else { "0" }),
      ("device_name", "\"\""),
      ("auto_mine_for_rpc_payment", "-1.0"),
      ("polyseed", if wallet.polyseed.is_some() { "1" } else { "0" }),
    ] {
      fields.push((name, value.as_bytes().to_vec()));
    }
    fields.push(("custom_background_key", quote(&random::<32>())));
    for (name, value) in self.json {
      fields.retain(|(n, _)| n != name);
      fields.push((name, value.as_bytes().to_vec()));
    }
    let fields =
      fields.into_iter().map(|(name, value)| [&quote(name.as_bytes()), &b":"[..], &value].concat());
    [b"{", fields.collect::<Vec<_>>().join(&b","[..]).as_slice(), b"}"].concat()
  }

  pub fn file(&self, wallet: &Legacy) -> Vec<u8> {
    seal(&self.plain(wallet), &cryptonight(PASSWORD.as_bytes()))
  }
}

/// What a cache has besides the wallet: for each transaction, the public keys
/// it was made with.
pub struct CacheFile {
  view_public: Hash,
  version: u64,
  public_keys: BTreeMap<Hash, (Hash, Vec<Hash>)>,
}

impl CacheFile {
  /// The transaction of an output or a send, with random outputs in the places
  /// that are not ours.
  fn prefix(&self, a: &mut Archive, wallet: &Legacy, tx: &Hash) {
    let ours = outputs(wallet).filter(|o| o.tx == *tx).collect::<Vec<_>>();
    let send = wallet.sends.iter().find(|s| s.tx == *tx);
    let coinbase = ours.iter().any(|o| o.coinbase);
    let version = if ours.iter().any(|o| !o.ringct) { 1 } else { 2 };
    a.var(version).var(ours.first().map_or(0, |o| o.unlock_time));
    if coinbase {
      a.var(1).raw(&[0xff]).var(ours[0].height);
    } else {
      let rings = send.map(|s| s.rings.clone()).unwrap_or(vec![(random(), vec![5, 9])]);
      a.list(rings, |a, (image, ring)| {
        a.raw(&[2])
          .var(0)
          .list(relative(&ring), |a, at| {
            a.var(at);
          })
          .raw(&image);
      });
    }
    let last = ours.iter().map(|o| o.index).max().unwrap_or(0) + 1;
    a.list((0..=last).collect::<Vec<_>>(), |a, index| {
      let output = ours.iter().find(|o| o.index == index);
      let public_amount = output.filter(|o| o.coinbase || !o.ringct).map_or(0, |o| o.amount);
      a.var(public_amount).raw(&[if index % 2 == 0 { 3 } else { 2 }]);
      a.raw(&output.map_or_else(|| public(&scalar()), |o| o.key));
      if index % 2 == 0 {
        a.raw(&[7]);
      }
    });
    let (main, own) = &self.public_keys[tx];
    let mut extra = Archive::default();
    extra.raw(&[1]).raw(main).raw(&[2]).bytes(&[1, 1, 2, 3, 4, 5, 6, 7, 8]);
    if !own.is_empty() {
      extra.raw(&[4]).list(own, |a, key| {
        a.raw(key);
      });
    }
    extra.raw(&[0, 0, 0]);
    a.bytes(&extra.0);
  }

  fn plain(&self, wallet: &Legacy) -> Vec<u8> {
    let scan = wallet.scan.as_ref().unwrap().as_ref().ok().unwrap();
    let mut a = Archive(b"monero wallet cache".to_vec());
    a.var(self.version);

    a.var(0).var(scan.recent[0].0);
    a.raw(&hex::decode(MAINNET).unwrap());
    a.list(&scan.recent, |a, (_, hash)| {
      a.raw(hash);
    });

    a.list(&scan.outputs, |a, o| {
      a.u64(o.height);
      self.prefix(a, wallet, &o.tx);
      a.raw(&o.tx).u64(o.index).u64(o.global_index);
      a.flag(o.spent.is_some()).flag(o.frozen).u64(o.spent.unwrap_or(0));
      a.raw(&o.key_image).raw(&*o.mask).u64(o.amount);
      a.flag(o.ringct).flag(true).flag(false).u64(0).u32(o.account).u32(o.subaddress);
      a.flag(false).var(0).var(0);
      a.list([(HEIGHT, random::<32>())], |a, (height, tx)| {
        a.var(2).var(height).raw(&tx);
      });
    });
    a.raw(&wallet.spend_public).raw(&self.view_public);
    a.map(scan.outputs.iter().map(|o| &o.key_image).zip(0..), |a, i| {
      a.var(i);
    });

    let (mined, unmined): (Vec<_>, Vec<_>) = wallet.sends.iter().partition(|s| s.mined.is_some());
    let send = |a: &mut Archive, s: &Send| {
      a.var(1);
      if s.destinations.is_empty() {
        // Found by a scan: an empty transaction.
        a.var(1).var(0).var(0).var(0).var(0);
      } else {
        self.prefix(a, wallet, &s.tx);
      }
      let spent = outputs(wallet).filter(|o| s.key_images.contains(&o.key_image));
      let amount_in = spent.map(|o| o.amount).sum::<u64>();
      a.var(amount_in)
        .var(amount_in.saturating_sub(s.fee))
        .var(s.change)
        .var(s.mined.unwrap_or(s.timestamp));
      a.list(&s.destinations, |a, (address, amount)| {
        let address = MoneroAddress::from_str(Network::Mainnet, address).unwrap();
        // Every other one without its text, to be made again from the keys.
        let text = if amount % 2 == 0 { address.to_string() } else { String::new() };
        a.bytes(text.as_bytes()).var(*amount);
        a.raw(&address.spend().compress().to_bytes()).raw(&address.view().compress().to_bytes());
        a.flag(address.is_subaddress()).flag(address.payment_id().is_some());
      });
      let mut id = [0; 32];
      id[..s.payment_id.len()].copy_from_slice(&s.payment_id);
      a.raw(&id);
      if s.mined.is_none() {
        a.var(if s.failed { 2 } else { 1 });
      }
      a.var(s.timestamp);
      if s.mined.is_some() {
        a.var(0);
      }
      a.var(0).list([0, 3], |a, i| {
        a.var(i);
      });
      a.list(&s.rings, |a, (image, ring)| {
        a.var(2).raw(image).list(relative(ring), |a, at| {
          a.var(at);
        });
      });
    };
    a.map(unmined.iter().map(|s| (&s.tx, *s)), send);

    // One row for each subaddress paid, but for change.
    let mut rows = BTreeMap::<(Hash, u32, u32), (Vec<u8>, u64)>::new();
    for o in &scan.outputs {
      if !wallet.sends.iter().any(|s| s.tx == o.tx) {
        let row = rows.entry((o.tx, o.account, o.subaddress)).or_default();
        row.0.clone_from(&o.payment_id);
        row.1 += o.amount;
      }
    }
    let payment = |a: &mut Archive, tx: &ChainTx, amount: u64, account: u32, subaddress: u32| {
      a.var(0).raw(&tx.tx).var(amount).list([amount], |a, n| {
        a.var(n);
      });
      a.var(tx.fee).var(tx.height).var(0).var(tx.timestamp).flag(false);
      a.u32(account).u32(subaddress);
    };
    a.list(rows, |a, ((tx, account, subaddress), (id, amount))| {
      let mut key = [0; 32];
      key[..id.len()].copy_from_slice(&id);
      let tx = scan.txs.iter().find(|t| t.tx == tx).unwrap();
      payment(a.var(2).raw(&key), tx, amount, account, subaddress);
    });

    let shared = wallet.sends.iter().map(|s| (&s.tx, &s.tx_keys));
    let shared = shared.chain(wallet.other_tx_keys.iter().map(|(tx, keys)| (tx, keys)));
    let shared = shared
      .filter_map(|(tx, keys)| match keys {
        TxKeys::Shared(keys) => Some((tx, keys.split_first()?)),
        TxKeys::PerDestination(_) => unreachable!(),
      })
      .collect::<Vec<_>>();
    a.map(shared.iter().map(|(tx, (r, _))| (*tx, *r)), |a, r| {
      a.raw(&**r);
    });
    a.map(mined.iter().map(|s| (&s.tx, *s)), send);
    a.map(&wallet.notes, |a, note| {
      a.bytes(note.as_bytes());
    });
    a.list(&wallet.pool, |a, p| {
      a.var(2).raw(&[0; 32]).var(0);
      let tx = ChainTx { tx: p.tx, height: 0, timestamp: p.seen, fee: 1 };
      payment(a, &tx, p.amount, p.account, p.subaddress);
      a.flag(false);
    });
    a.map(scan.outputs.iter().map(|o| &o.key).zip(0..), |a, i| {
      a.var(i);
    });
    a.list([0], |a, _| {
      a.var(0).raw(&random::<64>()).raw(&[0; 8]).bytes(b"a contact").flag(true).flag(false);
    });
    a.list([random::<32>()], |a, tx| {
      a.raw(&tx);
    })
    .var(0);

    // Subaddresses, a few past the last label; then the labels.
    let account = wallet_account(wallet);
    let known = (0..2)
      .flat_map(|major| (0..10).map(move |minor| (major, minor)))
      .map(|(major, minor)| {
        (account.subaddress_spend_public(major, minor).compress().to_bytes(), (major, minor))
      })
      .collect::<Vec<_>>();
    a.map(known.iter().map(|(key, i)| (key, i)), |a, (major, minor)| {
      a.u32(*major).u32(*minor);
    });
    a.list([wallet.highest_subaddress + 1, 1], |a, labels| {
      a.list(vec!["Primary account"; usize::try_from(labels).unwrap()], |a, l| {
        a.bytes(l.as_bytes());
      });
    });
    a.map(shared.iter().map(|(tx, (_, more))| (*tx, *more)), |a, more| {
      a.list(more, |a, key| {
        a.raw(&**key);
      });
    });
    a.list(&wallet.attributes, |a, (name, value)| {
      a.var(2).bytes(name.as_bytes()).bytes(value.as_bytes());
    });
    a.var(2).var(1).var(2).bytes(b"tag").bytes(b"its description").var(1).bytes(b"tag");
    a.flag(true).u64(600_000_000_000);
    a.map([(&random(), 0)], |a, _| {
      a.bytes(b"device");
    });
    a.u64(0)
      .map([(&random(), 0)], |a, _| {
        a.raw(&random::<32>());
      })
      .raw(&random::<32>());
    if self.version >= 1 {
      a.flag(true);
    }
    if self.version >= 2 {
      a.var(0).flag(false).u64(0).var(0).u64(HEIGHT).var(50).var(200).var(1);
    }
    a.0
  }

  pub fn file(&self, wallet: &Legacy) -> Vec<u8> {
    let key = cryptonight(PASSWORD.as_bytes());
    seal(&self.plain(wallet), &keccak256([key.as_slice(), &[0x8d]]))
  }
}

fn outputs(wallet: &Legacy) -> impl Iterator<Item = &Output> {
  wallet.scan.iter().flatten().flat_map(|scan| &scan.outputs)
}

fn wallet_account(wallet: &Legacy) -> AccountKeys {
  AccountKeys::from_secrets(wallet.spend.clone(), wallet.view.clone(), Network::Mainnet).unwrap()
}

fn address(kind: AddressType) -> String {
  let key = || mpoint(&(&scalar() * ED25519_BASEPOINT_TABLE));
  MoneroAddress::new(Network::Mainnet, kind, key(), key()).unwrap().to_string()
}

/// Builds a wallet2 wallet, transaction by transaction, in the chain's order.
struct Builder {
  account: AccountKeys,
  file: CacheFile,
  scan: Scan,
  global_index: u64,
}

/// An output to make: its index, account, subaddress and amount.
type Pays = (u64, u32, u32, u64);

enum Kind {
  Ordinary,
  /// With a public key for each output.
  Additional,
  Coinbase,
  /// Before RingCT.
  Public,
}

impl Builder {
  fn new(account: AccountKeys, version: u64, tip: u64) -> Self {
    let view_public = hex::decode(account.public_view_hex()).unwrap().try_into().unwrap();
    Self {
      account,
      file: CacheFile { view_public, version, public_keys: BTreeMap::new() },
      scan: Scan {
        next_height: tip,
        // From the block before the first output on, as wallet2 keeps them.
        recent: (tip - 101..tip).map(|height| (height, random())).collect(),
        outputs: vec![],
        txs: vec![],
      },
      global_index: 1_000,
    }
  }

  fn tx(&mut self, height: u64, kind: &Kind, pays: &[Pays]) -> Hash {
    let tx = random();
    self.global_index += 1_000;
    let last = pays.iter().map(|p| p.0).max().unwrap_or(0) + 1;
    let base = |(_, account, subaddress, _): Pays| match (account, subaddress) {
      (0, 0) => ED25519_BASEPOINT_POINT,
      _ => self.account.subaddress_spend_public(account, subaddress),
    };
    let r = scalar();
    // One key does for one subaddress, or for any number of main addresses.
    let main = pays.first().map_or(ED25519_BASEPOINT_TABLE * &r, |p| base(*p) * r);
    let own = (0..=last)
      .map(|index| match pays.iter().find(|p| p.0 == index) {
        Some(p) => base(*p) * scalar(),
        None => ED25519_BASEPOINT_TABLE * &scalar(),
      })
      .collect::<Vec<_>>();
    for &(index, account, subaddress, amount) in pays {
      let additional = matches!(kind, Kind::Additional);
      let from = if additional { own[usize::try_from(index).unwrap()] } else { main };
      let shared = self.account.output_shared_scalar(&from, index);
      let offset = shared + self.account.subaddress_offset(account, subaddress);
      let key = mpoint(
        &(&shared * ED25519_BASEPOINT_TABLE
          + self.account.subaddress_spend_public(account, subaddress)),
      );
      let derived = [b"commitment_mask".as_slice(), &shared.to_bytes()].concat();
      let mask = match kind {
        Kind::Coinbase | Kind::Public => DScalar::ONE,
        _ if height < 1_788_720 => scalar(),
        _ => hash_to_dscalar(&derived),
      };
      self.scan.outputs.push(Output {
        tx,
        index,
        global_index: self.global_index + index,
        amount,
        height,
        coinbase: matches!(kind, Kind::Coinbase),
        ringct: !matches!(kind, Kind::Public),
        unlock_time: if matches!(kind, Kind::Coinbase) { height + 60 } else { 0 },
        account,
        subaddress,
        key: key.compress().to_bytes(),
        key_offset: secret(&offset),
        mask: secret(&mask),
        key_image: self.account.key_image(&key, &offset).unwrap(),
        spent: None,
        frozen: false,
        payment_id: vec![],
      });
    }
    let own = if matches!(kind, Kind::Additional) { own } else { vec![] };
    let own = own.iter().map(|p| p.compress().to_bytes()).collect();
    self.file.public_keys.insert(tx, (main.compress().to_bytes(), own));
    let fee = if matches!(kind, Kind::Coinbase) { 0 } else { 30_000_000 };
    self.scan.txs.push(ChainTx { tx, height, timestamp: 1_700_000_000 + height, fee });
    tx
  }

  /// A send of the output at `place` to `destinations`, mined with its change
  /// or not.
  fn send(&mut self, place: usize, destinations: Vec<(String, u64)>, mined: Option<u64>) -> Send {
    let (fee, input) = (30_000_000, self.scan.outputs[place].clone());
    let change = input.amount - fee - destinations.iter().map(|d| d.1).sum::<u64>();
    let tx = match mined {
      Some(height) => self.tx(height, &Kind::Ordinary, &[(1, 0, 0, change)]),
      None => {
        let tx = random();
        self.file.public_keys.insert(tx, (public(&scalar()), vec![]));
        tx
      }
    };
    self.scan.outputs[place].spent = Some(mined.unwrap_or(0));
    let at = input.global_index;
    Send {
      tx,
      tx_keys: TxKeys::Shared(vec![]),
      destinations,
      fee,
      change,
      key_images: vec![input.key_image],
      rings: vec![(input.key_image, vec![at - 700, at - 3, at, at + 1])],
      timestamp: mined.map_or(1_800_000_000, |height| 1_700_000_000 + height),
      mined,
      failed: false,
      payment_id: vec![],
    }
  }

  fn finish(mut self, mut wallet: Legacy) -> (Legacy, CacheFile) {
    self.scan.txs.sort_by_key(|t| t.tx);
    // Mined first, and in each part by hash.
    wallet.sends.sort_by_key(|s| (s.mined.is_none(), s.tx));
    wallet.other_tx_keys.sort_by_key(|k| k.0);
    wallet.scan = Some(Ok(self.scan));
    (wallet, self.file)
  }
}

/// A wallet with one of everything a cache can hold.
pub fn wallet2_wallet(version: u64) -> (Legacy, KeysFile<'static>, CacheFile) {
  let (mut wallet, account) = empty(Source::Wallet2);
  let keys_file = KeysFile::of(&account);
  let mut b = Builder::new(account, version, HEIGHT + 100);
  let key = || secret(&scalar());

  b.tx(HEIGHT, &Kind::Ordinary, &[(3, 0, 1, 7_000_000_000_001)]);
  // Found by a scan: no keys, and no telling whom it paid.
  let mut found = b.send(0, vec![], Some(HEIGHT + 20));
  found.change -= 1_000_000;
  b.scan.outputs[1].amount = found.change;
  b.scan.outputs[1].frozen = true;
  wallet.sends.push(found);

  b.tx(HEIGHT + 21, &Kind::Ordinary, &[(1, 0, 0, 2_000_000_000_000)]);
  b.scan.outputs[2].payment_id = random::<8>().to_vec();
  b.tx(
    HEIGHT + 22,
    &Kind::Additional,
    &[(0, 0, 3, 3_000_000_000_007), (2, 0, 0, 250_000_000_000), (3, 1, 1, 9)],
  );
  b.scan.outputs[4].payment_id = random::<32>().to_vec();
  b.tx(HEIGHT + 23, &Kind::Coinbase, &[(0, 0, 0, 600_000_000_000)]);

  let id = random::<8>();
  let mut sent = b.send(
    2,
    vec![
      (address(AddressType::Legacy), 100_000_000_001),
      (address(AddressType::Subaddress), 50_000_000_000),
      (address(AddressType::Subaddress), 50_000_000_003),
      (address(AddressType::LegacyIntegrated(id)), 1_000_000_005),
    ],
    Some(HEIGHT + 50),
  );
  sent.payment_id = id.to_vec();
  sent.tx_keys = TxKeys::Shared(vec![key(), key(), key(), key(), key(), key()]);
  wallet.notes.insert(sent.tx, "rent".to_owned());
  wallet.sends.push(sent);
  let mut pending = b.send(3, vec![(address(AddressType::Legacy), 9_999)], None);
  pending.tx_keys = TxKeys::Shared(vec![key()]);
  wallet.sends.push(pending);
  let mut failed = b.send(4, vec![(address(AddressType::Subaddress), 1_000)], None);
  failed.failed = true;
  b.scan.outputs[4].spent = None;
  wallet.sends.push(failed);

  wallet.other_tx_keys.push((random(), TxKeys::Shared(vec![key(), key()])));
  let pool = PoolPayment {
    tx: random(),
    amount: 77,
    key: None,
    seen: 1_800_000_001,
    account: 0,
    subaddress: 4,
  };
  wallet.pool.push(pool);
  wallet.highest_subaddress = 5;
  let (wallet, file) = b.finish(wallet);
  (wallet, keys_file, file)
}

/// Both files read back, with the cache's contents put through `damage`.
fn reread(
  wallet: &Legacy,
  keys_file: &KeysFile<'_>,
  file: &CacheFile,
  damage: impl FnOnce(&mut Vec<u8>),
) -> Legacy {
  let mut plain = file.plain(wallet);
  damage(&mut plain);
  let key = keccak256([cryptonight(PASSWORD.as_bytes()).as_slice(), &[0x8d]]);
  let read = read_wallet2(&keys_file.file(wallet), Some(&seal(&plain, &key)), PASSWORD);
  read.unwrap_or_else(|e| panic!("{e:?}"))
}

fn scan_failure(wallet: &Legacy) -> &Fail {
  wallet.scan.as_ref().unwrap().as_ref().err().expect("a scan that is refused")
}

/// Fails with what differs rather than the whole wallets, keys and all.
fn assert_same(read: &Legacy, written: &Legacy) {
  if let Some(Err(fail)) = &read.scan {
    panic!("{fail:?}");
  }
  let scans = (&read.scan, &written.scan);
  if let (Some(Ok(a)), Some(Ok(b))) = scans {
    assert_eq!((a.next_height, &a.recent, &a.txs), (b.next_height, &b.recent, &b.txs));
    assert_eq!(a.outputs.len(), b.outputs.len());
    for (place, (a, b)) in a.outputs.iter().zip(&b.outputs).enumerate() {
      assert!(a == b, "output {place}");
    }
  }
  assert_eq!(read.sends.len(), written.sends.len());
  for (place, (a, b)) in read.sends.iter().zip(&written.sends).enumerate() {
    assert_eq!(a.destinations, b.destinations);
    assert_eq!((a.fee, a.change, a.timestamp, a.mined), (b.fee, b.change, b.timestamp, b.mined));
    assert_eq!((&a.key_images, &a.rings), (&b.key_images, &b.rings));
    assert!(a == b, "send {place}");
  }
  assert_eq!((&read.attributes, &read.notes), (&written.attributes, &written.notes));
  assert_eq!((&read.pool, read.highest_subaddress), (&written.pool, written.highest_subaddress));
  assert_eq!((&read.language, read.restore_height), (&written.language, written.restore_height));
  assert!(read == written, "keys");
}

#[test]
fn cryptonight_matches_moneros_vectors() {
  // tests/hash/tests-slow.txt
  for (input, hash) in [
    ("de omnibus dubitandum", "2f8e3df40bd11f9ac90c743ca8e32bb391da4fb98612aa3b6cdc639ee00b31f5"),
    (
      "abundans cautela non nocet",
      "722fa8ccd594d40e4a41f3822734304c8d5eff7e1b528408e2229da38ba553c4",
    ),
    ("caveat emptor", "bbec2cacf69866a8e740380fe7b818fc78f8571221742d729d9d02d7f8989b87"),
    ("ex nihilo nihil fit", "b1257de4efc5ce28c6b40ceb1c6c8f812a64634eb3e81c5220bee9b2b76a6f05"),
  ] {
    assert_eq!(hex::encode(*cryptonight(input.as_bytes())), hash);
  }
}

#[test]
fn a_wallet2_wallet_reads_back_whole() {
  for version in 0..=2 {
    let (wallet, keys_file, file) = wallet2_wallet(version);
    let read = read_wallet2(&keys_file.file(&wallet), Some(&file.file(&wallet)), PASSWORD);
    assert_same(&read.unwrap_or_else(|e| panic!("{e:?}")), &wallet);
  }
}

/// From before RingCT was required, and before masks were derived.
#[test]
fn old_outputs_are_read() {
  let (mut wallet, account) = empty(Source::Wallet2);
  let keys_file = KeysFile::of(&account);
  let mut b = Builder::new(account, 2, 1_300_100);
  b.tx(1_300_000, &Kind::Public, &[(0, 0, 0, 5_000_000_000_000)]);
  b.tx(1_300_001, &Kind::Ordinary, &[(1, 0, 0, 7)]);
  let sent = b.send(0, vec![(address(AddressType::Legacy), 2)], Some(1_300_050));
  wallet.sends.push(sent);
  let (wallet, file) = b.finish(wallet);
  assert_same(&reread(&wallet, &keys_file, &file, |_| {}), &wallet);
  let mut wrong = wallet.clone();
  let Some(Ok(scan)) = &mut wrong.scan else { unreachable!() };
  scan.outputs[0].mask = secret(&scalar());
  let read = reread(&wrong, &keys_file, &file, |_| {});
  let public = "a public amount that is not the transaction's";
  assert_eq!(scan_failure(&read), &Fail::Damaged(public.to_owned()));
}

#[test]
fn only_the_newest_block_hashes_are_kept() {
  let (mut wallet, keys_file, file) = wallet2_wallet(2);
  let Some(Ok(scan)) = &mut wallet.scan else { unreachable!() };
  scan.recent = (HEIGHT - 200..HEIGHT + 100).map(|height| (height, random())).collect();
  let written = scan.recent.split_off(300 - crate::state::RECENT_BLOCKS);
  scan.recent.extend_from_slice(&written);
  let read = reread(&wallet, &keys_file, &file, |_| {});
  assert_eq!(read.scan.unwrap().ok().unwrap().recent, written);
}

#[test]
fn a_wallet2_wallet_reads_without_its_cache() {
  let (mut wallet, account) = empty(Source::Wallet2);
  let keys_file = KeysFile::of(&account);
  wallet.attributes.clear();
  wallet.notes.clear();
  let read = |wallet: &Legacy, keys_file: &KeysFile<'_>| {
    read_wallet2(&keys_file.file(wallet), None, PASSWORD).unwrap_or_else(|e| panic!("{e:?}"))
  };
  assert_same(&read(&wallet, &keys_file), &wallet);
  // Of 25 words; with the secrets encrypted once only; with no height.
  wallet.polyseed = None;
  assert_same(&read(&wallet, &keys_file), &wallet);
  assert_same(&read(&wallet, &KeysFile { covered: false, ..keys_file }), &wallet);
  wallet.restore_height = Some(0);
  assert_same(&read(&wallet, &KeysFile::of(&account)), &wallet);
}

#[test]
fn a_cache_that_cannot_be_used_leaves_the_keys() {
  let (wallet, keys_file, file) = wallet2_wallet(2);
  let keys = keys_file.file(&wallet);
  let read = |cache: &[u8]| {
    let read = read_wallet2(&keys, Some(cache), PASSWORD).unwrap_or_else(|e| panic!("{e:?}"));
    assert!(read.spend == wallet.spend && read.polyseed == wallet.polyseed);
    assert!(read.sends.is_empty() && read.notes.is_empty());
    let fail = scan_failure(&read).clone();
    fail
  };
  let key = keccak256([cryptonight(PASSWORD.as_bytes()).as_slice(), &[0x8d]]);
  assert!(matches!(read(b""), Fail::Damaged(_)));
  assert_eq!(read(&seal(&random::<500>(), &key)), Fail::WrongPasswordOrDamaged);
  let boost = b"\x01\x16serialization::archive\x0c\x04";
  assert!(matches!(read(&seal(boost, &key)), Fail::Unsupported(_)));
  let newer = CacheFile { version: 3, ..file };
  assert!(matches!(read(&newer.file(&wallet)), Fail::Unsupported(_)));
  let (other, _, other_file) = wallet2_wallet(2);
  assert_eq!(
    read(&other_file.file(&other)),
    Fail::Damaged("the cache is another wallet's".to_owned())
  );
}

#[test]
fn a_wrong_password_is_told_from_the_wrong_kind_of_file() {
  let (wallet, account) = empty(Source::Wallet2);
  let keys = KeysFile::of(&account).file(&wallet);
  let light = lwsf_file(&lwsf_wallet());
  assert_eq!(read_wallet2(&keys, None, "").err(), Some(Fail::WrongPasswordOrDamaged));
  assert_eq!(read_lwsf(&light, "").err(), Some(Fail::WrongPasswordOrDamaged));
  assert_eq!(read_wallet2(&light, None, PASSWORD).err(), Some(Fail::NotThisFormat));
  assert_eq!(read_lwsf(&keys, PASSWORD).err(), Some(Fail::NotThisFormat));
  assert_eq!(read_wallet2(b"MOXWALLT...", None, PASSWORD).err(), Some(Fail::NotThisFormat));
}

#[test]
fn wallets_the_apps_never_made_are_refused() {
  let (wallet, account) = empty(Source::Wallet2);
  for (field, value) in [
    ("multisig", "1"),
    ("watch_only", "1"),
    ("key_on_device", "2"),
    ("nettype", "3"),
    ("encrypted_secret_keys", "2"),
  ] {
    let keys = KeysFile { json: &[(field, value)], ..KeysFile::of(&account) }.file(&wallet);
    let read = read_wallet2(&keys, None, PASSWORD);
    assert!(matches!(read.err(), Some(Fail::Unsupported(_))), "{field}");
  }
}

#[test]
fn a_polyseed_must_give_the_spend_key() {
  let (mut wallet, account) = empty(Source::Wallet2);
  wallet.attributes.clear();
  wallet.notes.clear();
  let read = |wallet: &Legacy, passphrase: &[u8]| {
    read_wallet2(
      &KeysFile { passphrase, ..KeysFile::of(&wallet_account(wallet)) }.file(wallet),
      None,
      PASSWORD,
    )
  };
  // Another seed's; this one's, with a passphrase that was not used.
  let other = Legacy { polyseed: empty(Source::Wallet2).0.polyseed, ..wallet.clone() };
  assert!(matches!(read(&other, b"").err(), Some(Fail::Damaged(_))));
  assert!(matches!(read(&wallet, b"offset").err(), Some(Fail::Damaged(_))));
  // The flag alone wrong: the seed is there, and is the wallet's.
  let keys = KeysFile { json: &[("polyseed", "0")], ..KeysFile::of(&account) }.file(&wallet);
  assert_same(&read_wallet2(&keys, None, PASSWORD).ok().unwrap(), &wallet);

  // A wallet made with a passphrase, and one from an encrypted phrase: whole,
  // and marked.
  let seed = Polyseed::new(&mut OsRng, Language::English);
  let spend = DScalar::from_bytes_mod_order(*seed.key())
    - DScalar::from_bytes_mod_order(*cryptonight(b"offset"));
  let with = |spend: DScalar, polyseed: Zeroizing<Hash>| {
    let account = AccountKeys::from_spend_bytes(secret(&spend), Network::Mainnet).unwrap();
    Legacy {
      spend: account.secret_spend_bytes().unwrap(),
      view: account.secret_view_bytes(),
      spend_public: public(&spend),
      polyseed: Some(polyseed),
      polyseed_passphrase: true,
      ..wallet.clone()
    }
  };
  let offset = with(spend, stored(&seed, 0));
  assert_same(&read(&offset, b"offset").unwrap_or_else(|e| panic!("{e:?}")), &offset);
  assert!(matches!(read(&offset, b"Offset").err(), Some(Fail::Damaged(_))));

  let mut salt = *b"POLYSEED key\0\xff\xff\xff\0\0\0\0\0\0\0\0\x10\0\0\0\0\0\0\0";
  salt[20..22].copy_from_slice(
    &u16::try_from((seed.birthday() - 1_635_768_000) / 2_629_746).unwrap().to_le_bytes(),
  );
  let mut key = [0; 32];
  crate::kdf::pbkdf2_sha256(seed.entropy().as_slice(), &salt, 10_000, &mut key);
  let encrypted = with(DScalar::from_bytes_mod_order(key), stored(&seed, 16));
  assert_same(&read(&encrypted, b"").unwrap_or_else(|e| panic!("{e:?}")), &encrypted);
}

#[test]
fn private_keys_must_be_the_addresss() {
  let (wallet, account) = empty(Source::Wallet2);
  let wrong = |wallet: &Legacy, view_public: Hash| {
    let keys = KeysFile { view_public, ..KeysFile::of(&account) }.file(wallet);
    assert!(matches!(read_wallet2(&keys, None, PASSWORD).err(), Some(Fail::Damaged(_))));
  };
  wrong(&wallet, public(&scalar()));
  let view_public = KeysFile::of(&account).view_public;
  wrong(&Legacy { spend_public: public(&scalar()), ..wallet.clone() }, view_public);
  wrong(&Legacy { spend: secret(&scalar()), polyseed: None, ..wallet.clone() }, view_public);
  // Not reduced: the same key to a library that reduces it, and no key.
  let mut spend = wallet.spend.clone();
  spend[31] |= 0xf0;
  wrong(&Legacy { spend, polyseed: None, ..wallet }, view_public);
}

/// Change one thing about what the cache says, and the scan is refused, while
/// the sends and notes, which it does not touch, are read.
#[test]
fn a_scan_that_contradicts_itself_or_the_keys_is_refused() {
  let (wallet, keys_file, file) = wallet2_wallet(2);
  type Change = fn(&mut Scan);
  let changes: &[(&str, Change)] = &[
    ("a hidden amount", |s| s.outputs[4].amount += 1),
    ("a coinbase amount", |s| s.outputs[6].amount -= 1),
    ("a spent output's amount", |s| s.outputs[0].amount ^= 1 << 40),
    ("a key image", |s| s.outputs[3].key_image = random()),
    ("a subaddress", |s| s.outputs[3].subaddress = 2),
    ("an account", |s| s.outputs[5].account = 0),
    ("an output key", |s| s.outputs[3].key = public(&scalar())),
    ("an index", |s| s.outputs[3].index = 1),
    ("a mask", |s| s.outputs[4].mask = secret(&scalar())),
    ("a public amount's mask", |s| s.outputs[6].mask = secret(&scalar())),
    ("a height", |s| s.outputs[4].height += 1),
    ("a list of blocks that starts too late", |s| s.recent[0].0 += 2),
    ("a height not scanned", |s| s.recent.truncate(20)),
    ("spent, by nothing", |s| s.outputs[4].spent = Some(HEIGHT + 50)),
    ("spent, by a send given up on", |s| s.outputs[4].spent = Some(0)),
    ("spent, by no send at all", |s| s.outputs[5].spent = Some(0)),
    ("not spent, by something", |s| s.outputs[2].spent = None),
    ("spent elsewhere", |s| s.outputs[2].spent = Some(HEIGHT + 51)),
    ("a global index", |s| s.outputs[4].global_index += 1),
    ("a global index out of order", |s| s.outputs[6].global_index = 1),
    ("a global index not in its ring", |s| s.outputs[2].global_index += 2),
    ("a hidden amount made public", |s| s.outputs[4].ringct = false),
  ];
  for (what, change) in changes {
    let mut changed = wallet.clone();
    let Some(Ok(scan)) = &mut changed.scan else { unreachable!() };
    change(scan);
    // Its transactions as they were, and only the outputs changed; what the
    // sends and payments say is written from the wallet as it was.
    let plain = splice_outputs(&file, &wallet, &changed);
    let read = reread(&wallet, &keys_file, &file, |cache| *cache = plain);
    assert!(matches!(read.scan, Some(Err(_))), "{what}");
    assert!(matches!(scan_failure(&read), Fail::Damaged(_)), "{what}: {:?}", scan_failure(&read));
    assert!(read.sends.len() == 4 && read.notes == wallet.notes, "{what}");
    assert!(read.spend == wallet.spend, "{what}");
  }
}

/// The cache of `wallet`, with the block and output lists of `changed`.
fn splice_outputs(file: &CacheFile, wallet: &Legacy, changed: &Legacy) -> Vec<u8> {
  let (old, new) = (file.plain(wallet), file.plain(changed));
  // The lists end where the wallet's address begins.
  let end = |plain: &[u8]| {
    let owner = [wallet.spend_public, file.view_public].concat();
    plain.windows(64).position(|w| w == owner).unwrap()
  };
  [&new[..end(&new)], &old[end(&old)..]].concat()
}

#[test]
fn a_cache_of_another_network_is_refused() {
  let (wallet, keys_file, file) = wallet2_wallet(2);
  let read = reread(&wallet, &keys_file, &file, |plain| {
    let genesis = hex::decode(MAINNET).unwrap();
    let at = plain.windows(32).position(|w| w == genesis).unwrap();
    plain[at] ^= 1;
  });
  assert_eq!(scan_failure(&read), &Fail::Damaged("the cache is another network's".to_owned()));
}

#[test]
fn a_background_sync_not_worked_in_is_refused() {
  let (wallet, keys_file, file) = wallet2_wallet(2);
  let read = reread(&wallet, &keys_file, &file, |plain| {
    // The last fields: how many such transactions, a height, two lookaheads and
    // a type.
    let at = plain.len() - (1 + 8 + 1 + 2 + 1);
    assert_eq!(plain[at], 0);
    plain[at] = 1;
  });
  assert!(matches!(scan_failure(&read), Fail::Unsupported(_)));
  assert_eq!(read.sends.len(), 4);
}

// ----- LWSF's format -----

/// msgpack, in the widths LWSF writes.
#[derive(Default)]
struct Packed(Vec<u8>);

impl Packed {
  fn head(&mut self, len: usize, fixed: Option<(u8, usize)>, tags: [Option<u8>; 3]) -> &mut Self {
    match fixed {
      Some((tag, most)) if len <= most => self.0.push(tag | u8::try_from(len).unwrap()),
      _ => match (tags, len) {
        ([Some(tag), ..], 0..=0xff) => self.0.extend([tag, u8::try_from(len).unwrap()]),
        ([_, Some(tag), _], 0..=0xffff) => {
          self.0.push(tag);
          self.0.extend(u16::try_from(len).unwrap().to_be_bytes());
        }
        ([_, _, Some(tag)], _) => {
          self.0.push(tag);
          self.0.extend(u32::try_from(len).unwrap().to_be_bytes());
        }
        _ => unreachable!(),
      },
    }
    self
  }
  fn str(&mut self, text: &str) -> &mut Self {
    self.head(text.len(), Some((0xa0, 31)), [Some(0xd9), Some(0xda), Some(0xdb)]);
    self.0.extend(text.as_bytes());
    self
  }
  fn bin(&mut self, bytes: &[u8]) -> &mut Self {
    self.head(bytes.len(), None, [Some(0xc4), Some(0xc5), Some(0xc6)]);
    self.0.extend(bytes);
    self
  }
  fn array(&mut self, len: usize) -> &mut Self {
    self.head(len, Some((0x90, 15)), [None, Some(0xdc), Some(0xdd)])
  }
  fn map(&mut self, len: usize) -> &mut Self {
    self.head(len, Some((0x80, 15)), [None, Some(0xde), Some(0xdf)])
  }
  fn uint(&mut self, n: u64) -> &mut Self {
    let bytes = n.to_be_bytes();
    let (tag, len) = match n {
      0..=0xff => (0xcc, 1),
      0x100..=0xffff => (0xcd, 2),
      0x1_0000..=0xffff_ffff => (0xce, 4),
      _ => (0xcf, 8),
    };
    self.0.push(tag);
    self.0.extend(&bytes[8 - len..]);
    self
  }
  fn bool(&mut self, b: bool) -> &mut Self {
    self.0.push(if b { 0xc3 } else { 0xc2 });
    self
  }
}

/// A map whose number of fields is known only once they are written.
#[derive(Default)]
struct Fields(usize, Packed);

impl Fields {
  fn field(&mut self, name: &str) -> &mut Packed {
    self.0 += 1;
    self.1.str(name)
  }
  fn into(self, out: &mut Packed) {
    out.map(self.0).0.extend(self.1 .0);
  }
}

/// `backend::transaction`, whichever of its parts are given.
struct Listed<'a> {
  tx: Hash,
  height: Option<u64>,
  timestamp: u64,
  fee: u64,
  payment_id: &'a [u8],
  failed: bool,
  /// Key, amount and subaddress.
  receives: Vec<(Hash, u64, (u32, u32))>,
  send: Option<&'a Send>,
}

impl Listed<'_> {
  fn write(&self, out: &mut Packed, note: &str, ticks: u64) {
    let index = |out: &mut Packed, (account, subaddress): (u32, u32)| {
      out.map(2).str("maj_i").uint(account.into()).str("min_i").uint(subaddress.into());
    };
    let mut f = Fields::default();
    let mut raw = Archive::default();
    if let Some(send) = self.send.filter(|s| !s.rings.is_empty()) {
      raw.var(2).var(0).list(&send.rings, |a, (image, ring)| {
        a.raw(&[2])
          .var(0)
          .list(relative(ring), |a, at| {
            a.var(at);
          })
          .raw(image);
      });
      raw.list([0, 0], |a, _| {
        a.var(0).raw(&[3]).raw(&public(&scalar())).raw(&[9]);
      });
      raw.bytes(&[1; 33]).raw(&random::<700>());
    }
    f.field("raw_bytes").bin(&raw.0);
    if let Some(send) = self.send {
      f.field("spends").array(send.key_images.len());
      for image in &send.key_images {
        f.1.map(2).str("first").bin(image).str("second").map(4).str("amount").uint(5);
        index(f.1.str("sender"), (0, 1));
        f.1.str("tx_pub").bin(&random::<32>()).str("output_pub").bin(&random::<32>());
      }
    }
    if !self.receives.is_empty() {
      f.field("receives").array(self.receives.len());
      for (key, amount, at) in &self.receives {
        f.1.map(2).str("first").bin(key).str("second").map(6);
        f.1.str("global_index").uint(u64::MAX).str("amount").uint(*amount);
        index(f.1.str("recipient"), *at);
        f.1.str("index").uint(1).str("rct_mask").bin(&random::<32>());
        f.1.str("tx_pub").bin(&random::<32>());
      }
    }
    if let Some(send) = self.send.filter(|s| !s.destinations.is_empty()) {
      let TxKeys::PerDestination(keys) = &send.tx_keys else { unreachable!() };
      f.field("transfers").array(keys.len());
      for ((address, amount), key) in send.destinations.iter().zip(keys) {
        f.1.map(3).str("address").str(address).str("amount").uint(*amount);
        f.1.str("secret").bin(&**key);
      }
    }
    f.field("description").str(note);
    // A clock is finer than a second.
    f.field("timestamp").uint(self.timestamp * ticks + ticks / 3);
    f.field("amount").uint(1);
    f.field("fee").uint(self.fee);
    if let Some(height) = self.height {
      f.field("height").uint(height);
    }
    f.field("unlock_time").uint(0);
    f.field("direction").uint(self.send.is_some().into());
    match self.payment_id.len() {
      0 => {
        f.field("payment_id0").map(0);
      }
      len => {
        f.field(&format!("payment_id{len}")).bin(self.payment_id);
      }
    }
    f.field("id").bin(&self.tx);
    f.field("prefix").bin(&random::<32>());
    f.field("coinbase").bool(false);
    if self.failed {
      f.field("failed").bool(true);
    }
    f.into(out);
  }
}

/// An LWSF wallet with one of everything.
pub fn lwsf_wallet() -> Legacy {
  let (mut wallet, _) = empty(Source::Lwsf);
  let send = |mined: Option<u64>, destinations: Vec<(String, u64)>, rings: bool| {
    let images = [random(), random()];
    let ring = |image| (image, vec![5, 1 << 40, (1 << 40) + 1]);
    Send {
      tx: random(),
      tx_keys: TxKeys::PerDestination(destinations.iter().map(|_| secret(&scalar())).collect()),
      destinations,
      fee: 13_409_100_000,
      change: 586_590_900_000,
      key_images: images.to_vec(),
      rings: if rings { images.map(ring).to_vec() } else { vec![] },
      timestamp: 1_797_895_144,
      mined,
      failed: false,
      payment_id: vec![],
    }
  };
  let to = |kind, amount| (address(kind), amount);
  wallet.sends = vec![
    send(Some(HEIGHT), vec![to(AddressType::Legacy, 7), to(AddressType::Subaddress, 8)], false),
    send(None, vec![to(AddressType::Subaddress, 1 << 50)], true),
    Send { failed: true, ..send(None, vec![to(AddressType::Legacy, 9)], true) },
    // Sent by another copy of the wallet.
    Send { change: 0, payment_id: random::<8>().to_vec(), ..send(Some(HEIGHT), vec![], false) },
  ];
  let seen = PoolPayment {
    tx: random(),
    amount: 5,
    key: Some(random()),
    seen: 1_797_895_132,
    account: 0,
    subaddress: 9,
  };
  let second = PoolPayment { key: Some(random()), account: 3, subaddress: 11, ..seen.clone() };
  wallet.pool = vec![seen, second];
  // The other note is on a payment received, which is otherwise not returned.
  wallet.notes = [(wallet.sends[0].tx, "paid back"), (random(), "from Aléx, invoice 7")]
    .map(|(tx, note)| (tx, note.to_owned()))
    .into();
  wallet.highest_subaddress = 12;
  wallet
}

/// The msgpack inside. `ticks` is how many of the C++ library's a second has.
fn lwsf_plain(wallet: &Legacy, ticks: u64, passphrase: &str) -> Vec<u8> {
  let mut txs = vec![];
  for send in &wallet.sends {
    let change = (random(), send.change, (0, 0));
    txs.push(Listed {
      tx: send.tx,
      height: send.mined,
      timestamp: send.timestamp,
      fee: send.fee,
      payment_id: &send.payment_id,
      failed: send.failed,
      receives: if send.change == 0 { vec![] } else { vec![change] },
      send: Some(send),
    });
  }
  let received = |tx, height, timestamp, receives| Listed {
    tx,
    height,
    timestamp,
    fee: 1,
    // An ID of zeros is how a sender hides that there is none.
    payment_id: &[0; 8],
    failed: false,
    receives,
    send: None,
  };
  if let Some(seen) = wallet.pool.first() {
    let paid = |p: &PoolPayment| (p.key.unwrap(), p.amount, (p.account, p.subaddress));
    txs.push(received(seen.tx, None, seen.seen, wallet.pool.iter().map(paid).collect()));
  }
  for tx in wallet.notes.keys().filter(|tx| !wallet.sends.iter().any(|s| s.tx == **tx)) {
    let paid = (random(), 1, (0, wallet.highest_subaddress));
    txs.push(received(*tx, Some(HEIGHT - 9), 1_797_895_000, vec![paid]));
  }

  let account = wallet_account(wallet);
  let mut f = Fields::default();
  f.field("language").str(&wallet.language);
  if let Some(polyseed) = &wallet.polyseed {
    f.field("poly").map(2).str("seed").bin(&**polyseed).str("passphrase").str(passphrase);
  }
  let book = f.field("addressbook").array(1).map(3).str("address").str("4...");
  book.str("payment_id").str("").str("description").str("a contact");
  // The highest subaddress is in the transactions, past what was handed out.
  let accounts = f.field("subaccounts").array(2).map(2).str("detail").array(2);
  for (index, label) in [(0, "Primary account"), (2, "rent")] {
    accounts.map(2).str("first").uint(index).str("second").map(1).str("label").str(label);
  }
  accounts.str("last").uint(3).map(1).str("last").uint(1_000);
  f.field("txes").array(txs.len());
  for tx in &txs {
    let note = wallet.notes.get(&tx.tx).map_or("", String::as_str);
    tx.write(&mut f.1, note, ticks);
  }
  f.field("attributes").array(wallet.attributes.len());
  for (name, value) in &wallet.attributes {
    f.1.map(2).str("first").str(name).str("second").str(value);
  }
  f.field("scan_height").uint(HEIGHT);
  f.field("restore_height").uint(HEIGHT - 1);
  f.field("requested_start").uint(wallet.restore_height.unwrap());
  f.field("lookahead").map(2).str("major").uint(1).str("minor").uint(200);
  if wallet.network != 0 {
    f.field("type").uint(wallet.network.into());
  }
  let view_public = hex::decode(account.public_view_hex()).unwrap();
  f.field("view").map(2).str("sec").bin(&*wallet.view).str("pub").bin(&view_public);
  f.field("spend").map(2).str("sec").bin(&*wallet.spend).str("pub").bin(&wallet.spend_public);
  f.field("generated_locally").bool(false);
  let mut out = Packed::default();
  f.into(&mut out);
  out.0
}

/// `plain`, encrypted as LWSF does, with `settings` for the password's hash.
fn lwsf_seal(plain: &[u8], (passes, memory): (u32, u32)) -> Vec<u8> {
  use chacha20poly1305::{aead::Aead as _, ChaCha20Poly1305, KeyInit as _, Nonce};
  let (salt, nonce) = (random::<16>(), random::<12>());
  let params = argon2::Params::new(memory / 1024, passes, 1, Some(32)).unwrap();
  let mut key = [0; 32];
  argon2::Argon2::new(argon2::Algorithm::Argon2id, argon2::Version::V0x13, params)
    .hash_password_into(PASSWORD.as_bytes(), &salt, &mut key)
    .unwrap();
  let sealed = ChaCha20Poly1305::new(&key.into()).encrypt(&Nonce::from(nonce), plain).unwrap();
  let mut out = Packed(b"lwsf-wallet-1.0".to_vec());
  out.map(7).str("cipher").str("chacha20-poly1305_ietf").str("pwhasher").str("argon2id");
  out.str("salt").bin(&salt).str("nonce").bin(&nonce).str("epayload").bin(&sealed);
  out.str("iterations").uint(passes.into()).str("memory").uint(memory.into());
  out.0
}

const LWSF_SETTINGS: (u32, u32) = (5, 7 << 20);

pub fn lwsf_file(wallet: &Legacy) -> Vec<u8> {
  lwsf_seal(&lwsf_plain(wallet, 1_000_000, ""), LWSF_SETTINGS)
}

#[test]
fn an_lwsf_wallet_reads_back_whole() {
  let mut wallet = lwsf_wallet();
  let read = read_lwsf(&lwsf_file(&wallet), PASSWORD);
  assert_same(&read.unwrap_or_else(|e| panic!("{e:?}")), &wallet);
  // Saved on Linux or Windows, whose clocks count in nanoseconds; and by a
  // release before Polyseeds.
  wallet.polyseed = None;
  let read = lwsf::open(&lwsf_plain(&wallet, 1_000_000_000, ""));
  assert_same(&read.unwrap_or_else(|e| panic!("{e:?}")), &wallet);
}

#[test]
fn an_lwsf_wallet_with_a_passphrase_is_marked() {
  let wallet = lwsf_wallet();
  let plain = lwsf_plain(&wallet, 1_000_000, "offset");
  assert!(matches!(lwsf::open(&plain).err(), Some(Fail::Damaged(_))));

  let seed = Polyseed::new(&mut OsRng, Language::English);
  let spend = DScalar::from_bytes_mod_order(*seed.key())
    - DScalar::from_bytes_mod_order(*cryptonight(b"offset"));
  let account = AccountKeys::from_spend_bytes(secret(&spend), Network::Mainnet).unwrap();
  let wallet = Legacy {
    spend: account.secret_spend_bytes().unwrap(),
    view: account.secret_view_bytes(),
    spend_public: public(&spend),
    polyseed: Some(stored(&seed, 0)),
    polyseed_passphrase: true,
    ..wallet
  };
  let read = lwsf::open(&lwsf_plain(&wallet, 1_000_000, "offset"));
  assert_same(&read.unwrap_or_else(|e| panic!("{e:?}")), &wallet);
}

#[test]
fn an_lwsf_history_that_cannot_be_read_leaves_the_keys() {
  let wallet = lwsf_wallet();
  let mut plain = lwsf_plain(&wallet, 1_000_000, "");
  // Rename a field every transaction has.
  let at = plain.windows(3).position(|w| w == b"\xa2id").unwrap();
  plain[at + 1] = b'x';
  let read = lwsf::open(&plain).unwrap_or_else(|e| panic!("{e:?}"));
  assert_eq!(scan_failure(&read), &Fail::Damaged("no id".to_owned()));
  assert!(read.spend == wallet.spend && read.polyseed == wallet.polyseed);
  assert!(read.sends.is_empty() && read.attributes.is_empty());
}

#[test]
fn unknown_lwsf_settings_are_refused() {
  let plain = lwsf_plain(&lwsf_wallet(), 1_000_000, "");
  for settings in [(4, 7 << 20), (65, 7 << 20), (5, 8 << 20), (5, 1 << 20)] {
    let read = read_lwsf(&lwsf_seal(&plain, settings), PASSWORD);
    assert!(matches!(read.err(), Some(Fail::Unsupported(_))), "{settings:?}");
  }
  let read = read_lwsf(&lwsf_seal(&plain, (6, 7 << 20)), PASSWORD);
  assert!(read.is_ok());
}

// ----- Damage -----

/// For about `seconds`, what `attempt` makes of random damage.
fn for_a_while(seconds: u64, mut attempt: impl FnMut()) -> usize {
  let end = Instant::now() + Duration::from_secs(seconds);
  let mut attempts = 0;
  while Instant::now() < end {
    attempt();
    attempts += 1;
  }
  attempts
}

/// Flip a bit, or a few, or cut it short, or overwrite a stretch.
fn damage(bytes: &mut Vec<u8>) {
  match below(8) {
    0 => bytes.truncate(below(bytes.len())),
    1 => {
      let (from, len) = (below(bytes.len()), below(16));
      let value = if below(2) == 0 { 0xff } else { OsRng.next_u32().to_le_bytes()[0] };
      bytes.iter_mut().skip(from).take(len).for_each(|b| *b = value);
    }
    n => {
      for _ in 0..=n % 3 {
        let at = below(bytes.len());
        bytes[at] ^= 1 << below(8);
      }
    }
  }
}

#[test]
fn a_file_cut_short_anywhere_is_refused() {
  let (wallet, keys_file, file) = wallet2_wallet(2);
  let keys = keys_file.file(&wallet);
  for len in 0..keys.len() {
    let read = read_wallet2(&keys[..len], None, PASSWORD);
    assert!(matches!(read.err(), Some(Fail::Damaged(_))), "keys file, {len} bytes");
  }
  let light = lwsf_file(&lwsf_wallet());
  for len in 0..light.len() {
    let read = read_lwsf(&light[..len], PASSWORD);
    assert!(matches!(read.err(), Some(Fail::Damaged(_))), "LWSF file, {len} bytes");
  }
  // Inside the encryption too, where a writer would have had to stop.
  let keys = wallet2::Keys::read(&keys, PASSWORD).ok().unwrap();
  let plain = file.plain(&wallet);
  for len in 0..plain.len() {
    let read = wallet2::Cache::read(&plain[..len], &keys);
    let refused = matches!(read.err(), Some(Fail::Damaged(_) | Fail::WrongPasswordOrDamaged));
    assert!(refused, "cache, {len} bytes");
  }
  let plain = lwsf_plain(&lwsf_wallet(), 1_000_000, "");
  for len in 0..plain.len() {
    assert!(matches!(lwsf::open(&plain[..len]).err(), Some(Fail::Damaged(_))), "LWSF, {len} bytes");
  }
}

#[test]
fn a_damaged_cache_never_gives_a_wrong_key() {
  let (wallet, keys_file, file) = wallet2_wallet(2);
  let keys = wallet2::Keys::read(&keys_file.file(&wallet), PASSWORD).ok().unwrap();
  let (account, _) = keys.check().ok().unwrap();
  let good = outputs(&wallet).map(|o| ((o.tx, o.index), o)).collect::<BTreeMap<_, _>>();
  let plain = file.plain(&wallet);
  let mut refused = 0;
  let attempts = for_a_while(3, || {
    let mut bad = plain.clone();
    damage(&mut bad);
    let Ok(cache) = wallet2::Cache::read(&bad, &keys) else { return refused += 1 };
    let Ok(scan) = wallet2::scan(&cache, &account, &keys) else { return refused += 1 };
    for o in &scan.outputs {
      // A transaction's hash is taken as stored; its outputs are not.
      let Some(good) = good.get(&(o.tx, o.index)) else { continue };
      assert_eq!((o.key, o.key_image), (good.key, good.key_image));
      assert!(o.key_offset == good.key_offset);
      if o.ringct && o.height >= 1_788_720 {
        assert!(o.mask == good.mask);
      }
      if o.coinbase {
        assert_eq!(o.amount, good.amount);
      }
    }
  });
  println!("{refused} of {attempts} damaged caches refused");
  assert!(refused > 0);
}

#[test]
fn a_damaged_keys_file_never_gives_wrong_keys() {
  let (wallet, account) = empty(Source::Wallet2);
  let keys_file = KeysFile::of(&account);
  let plain = keys_file.plain(&wallet);
  let key = cryptonight(PASSWORD.as_bytes());
  let mut opened = 0;
  let attempts = for_a_while(3, || {
    let mut bad = plain.clone();
    damage(&mut bad);
    if let Ok(read) = read_wallet2(&seal(&bad, &key), None, PASSWORD) {
      opened += 1;
      assert!((&read.spend, &read.view) == (&wallet.spend, &wallet.view));
      assert_eq!(read.spend_public, wallet.spend_public);
      // All of it but the checksum.
      if let Some(polyseed) = &read.polyseed {
        assert!(polyseed[..30] == wallet.polyseed.as_ref().unwrap()[..30]);
      }
    }
  });
  println!("{opened} of {attempts} damaged keys files opened");
}

#[test]
fn a_damaged_lwsf_file_never_gives_wrong_keys() {
  let wallet = lwsf_wallet();
  let file = lwsf_file(&wallet);
  for_a_while(1, || {
    let mut bad = file.clone();
    damage(&mut bad);
    if let Ok(read) = read_lwsf(&bad, PASSWORD) {
      // Only if the damage was none.
      assert!(read == wallet);
    }
  });
  // Past the authentication, for the reader's sake.
  let plain = lwsf_plain(&wallet, 1_000_000, "");
  for_a_while(2, || {
    let mut bad = plain.clone();
    damage(&mut bad);
    if let Ok(read) = lwsf::open(&bad) {
      assert!((&read.spend, &read.view) == (&wallet.spend, &wallet.view));
    }
  });
}

#[test]
fn claimed_lengths_and_depths_are_not_believed() {
  let (wallet, keys_file, file) = wallet2_wallet(2);
  let keys = wallet2::Keys::read(&keys_file.file(&wallet), PASSWORD).ok().unwrap();
  // The block list's length, then the output list's.
  let start = file.plain(&wallet)[..19 + 1 + 1 + 4 + 32].to_vec();
  for lengths in [&[u64::MAX][..], &[1 << 62], &[0, u64::MAX], &[0, 1 << 32]] {
    let mut plain = Archive(start.clone());
    lengths.iter().for_each(|n| {
      plain.var(*n);
    });
    plain.raw(&[0; 500]);
    let read = wallet2::Cache::read(&plain.0, &keys);
    assert!(matches!(read.err(), Some(Fail::Damaged(_))));
  }

  // msgpack: arrays in arrays, and four billion of something.
  let deep = [&[0x81, 0xa1, b'x'][..], &[0x91; 100_000]].concat();
  assert_eq!(lwsf::open(&deep).err(), Some(Fail::Damaged("nested too deeply".to_owned())));
  for tag in [0xc6, 0xdb, 0xdd, 0xdf] {
    let long = [0x81, 0xa1, b'x', tag, 0xff, 0xff, 0xff, 0xff, 0];
    assert!(matches!(lwsf::open(&long).err(), Some(Fail::Damaged(_))));
  }
  // epee: an object in an object, and so on.
  let header = b"\x01\x11\x01\x01\x01\x01\x02\x01\x01".as_slice();
  let deep = [header, &b"\x04\x01x\x0c".repeat(10_000)].concat();
  let quoted = deep.iter().map(|b| format!("\\u{b:04x}")).collect::<String>();
  let json = format!(r#"{{"key_data":"{quoted}","nettype":0}}"#);
  let read = read_wallet2(&seal(json.as_bytes(), &cryptonight(b"")), None, "");
  assert_eq!(read.err(), Some(Fail::Damaged("nested too deeply".to_owned())));
}

#[test]
fn numbers_past_64_bits_are_refused() {
  assert!(matches!(absolute(vec![u64::MAX, 1]), Err(Fail::Damaged(_))));
  assert_eq!(absolute(vec![5, 0, 3]), Ok(vec![5, 5, 8]));
}
