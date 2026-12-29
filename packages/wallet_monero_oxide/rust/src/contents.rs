//! What a wallet's files hold: [`WalletData`] as CBOR (RFC 8949), one item per
//! file, with small integers for map keys and byte strings for hashes and keys.
//!
//! Two rules decide what goes where:
//!
//! - **What a scan can find again is apart from what it cannot.** Outputs,
//!   spends, the history and the scan's position are in a scan file, one for
//!   each mode; losing it costs a scan and nothing else. Transaction keys,
//!   recipients, rings and the like are in the records. So nothing that goes
//!   wrong with a scan ever has to touch them.
//! - **Facts are stored, not conclusions.** Which output of a key counts, what
//!   is unspent, what a transaction received: all of it is worked out again
//!   from the outputs and spends on every open, so a rule that is corrected
//!   later also corrects the wallets there are.
//!
//! ```text
//! keys     0 network
//!          1 {0 private spend key, 1 private view key, 2 public spend key}
//!          2 seed {0 => 0}                keys only
//!                 {0 => 1, 1 => text}     Polyseed: the phrase
//!                 {0 => 2, 2 => text}     25 words: their language
//!                 {0 => 3, 1 => 32 bytes} BIP39: the root the app derived; it keeps the phrase
//!          3 {? 0 restore height, ? 1 when it was made, if it was made here}
//!          4 {0 where from: 0 made here, 1 restored, 2 wallet2, 3 LWSF,
//!             ? 1 [* [name, size, BLAKE2b-256]] the earlier app's files read}
//!
//! records  0 how often saved
//!          1 {* hash => send}
//!          2 {* hash => note}
//!          3 {0 highest subaddress handed out, ? 2 restore height}
//!          4 {* key image => [+ ring member]}
//!          6 {* attribute => value}
//!          9 {0 the earlier app's total or null, 1 accepted (0 or 1), 2 app version,
//!             3 [* file not used], 4 when, 5 held in other accounts,
//!             6 [* [transaction, height]] of that total}
//! send     0 [0, [+ key]] r and any additional keys, or [1, [+ key]] one per destination
//!          1 [* [address, amount]]   2 fee   3 change   4 [* key image]   5 when
//!          6 chain height or null   ? 8 the signed transaction, until it is settled
//!          ? 9 payment ID   ? 10 when it was given up on
//!          ? 11 amount, where the destinations do not add up to it
//!          ? 12 height it was seen mined at, 0 if not known
//!          ? 13 when a server last said it had it (with 8 and without 13: none has)
//!          ? 14 1, if it was given up on because the server refused it
//!          ? 15 [* output] what it spends, until it is settled
//!          ? 16 the server it was handed to: BLAKE2b-256 of its address
//!          ? 17 1, if the user was told it was refused, and not yet that it went out
//!
//! scan     0 mode: 0 node, 1 light-wallet server   1 network
//!          2 private view key   3 public spend key
//!          4 {0 next block or null, 1 [* [height, hash, first RingCT index or null]],
//!             2 where it started or null, 3 next RingCT index or null,
//!             4 highest subaddress covered, before the lookahead, ? 5 server's chain height}
//!          5 [* output]   6 [* transaction]   7 [* spend]
//!          ? 8 a background copy: {? 0 height, ? 1 hash of the block it was copied at,
//!               ? 2 lowest height it scanned again from}
//! output   0 transaction   1 index in it   2 global index or null   3 amount   4 height
//!          5 from a miner transaction (0 or 1)   6 [account, subaddress]   7 one-time key
//!          8 key offset   9 commitment mask   10 key image or null
//!          ? 11 kind: 1 version 1, 2 time-locked   ? 12 time lock   ? 13 payment ID
//! transaction  0 hash   1 height   2 time   3 fee
//! spend    0 key image   1 transaction or null   2 height or null
//!          3 [* global index of ours in its ring]   ? 4 time   ? 5 fee
//! ```
//!
//! Numbers left out (5, 7 and 8 of the records, 7 of a send) are kept for
//! later. Numbers are never used again for something else. An entry this
//! version does not know is kept when the keys or the records are saved
//! ([`Unknown`]); a scan file may drop it. Contents that do not parse are a
//! damaged file.

use std::collections::{BTreeMap, BTreeSet};

use minicbor::{data::Type, Decoder, Encoder};
use zeroize::Zeroizing;

use crate::{
  error::{Error, Result},
  feed::unlock_height,
  file::Fail,
  seed,
  state::{
    count_outputs, ChainTx, LegacyFile, LwsInfo, Migration, Mode, NodeScan, Origin, OutputKind,
    OwnedOutput, SeedRecord, SentTx, SpendCandidate, SpentBy, Unknown, WalletData,
  },
};

type Enc = Encoder<Vec<u8>>;
type Read<T> = core::result::Result<T, Fail>;

/// What the keys of the records and scan files are derived from: something the
/// seed alone gives, so that typing the seed also brings back the records.
///
/// A Polyseed's own secret, or for a BIP39 wallet what the app derived from
/// the phrase, rather than the spend key they lead to: a spend key's public
/// half is in every address, so whoever could work back from that would have
/// it. 25 words are the spend key, and there is nothing better to take.
pub fn root(data: &WalletData) -> Result<Zeroizing<[u8; 32]>> {
  match &data.seed {
    SeedRecord::Polyseed { phrase } => Ok(seed::decode_polyseed(phrase, "")?.entropy().clone()),
    SeedRecord::Bip39 { root } => Ok(root.clone()),
    SeedRecord::Legacy { .. } | SeedRecord::None => {
      let spend = data.spend.as_ref().ok_or_else(|| Error::msg("the wallet has no spend key"))?;
      let mut out = Zeroizing::new([0u8; 32]);
      hex::decode_to_slice(spend.as_str(), out.as_mut())
        .map_err(|_| Error::msg("corrupt spend key"))?;
      Ok(out)
    }
  }
}

// ----- Writing -----

/// The encoder writes to memory, which does not fail.
const WRITES: &str = "writing to memory";

/// Hex as the bytes it stands for.
fn put_hex(e: &mut Enc, hex: &str) -> Result<()> {
  let mut bytes = Zeroizing::new(vec![0u8; hex.len() / 2]);
  hex::decode_to_slice(hex, &mut bytes).map_err(|_| Error::msg("corrupt wallet data"))?;
  e.bytes(&bytes).expect(WRITES);
  Ok(())
}

/// The same for 32 bytes, or null for none.
fn put_hash(e: &mut Enc, hex: &str) -> Result<()> {
  match hex.len() {
    64 => put_hex(e, hex),
    0 => {
      e.null().expect(WRITES);
      Ok(())
    }
    _ => Err(Error::msg("corrupt wallet data")),
  }
}

fn put_or_null(e: &mut Enc, value: Option<u64>) {
  match value {
    Some(n) => e.u64(n),
    None => e.null(),
  }
  .expect(WRITES);
}

fn key(e: &mut Enc, key: u64) -> &mut Enc {
  e.u64(key).expect(WRITES)
}

fn map(e: &mut Enc, entries: usize) {
  e.map(entries as u64).expect(WRITES);
}

fn array(e: &mut Enc, items: usize) {
  e.array(items as u64).expect(WRITES);
}

fn put_unknown(e: &mut Enc, unknown: &Unknown) {
  for (number, value) in unknown {
    key(e, *number);
    e.writer_mut().extend_from_slice(value);
  }
}

fn done(e: Enc) -> Zeroizing<Vec<u8>> {
  Zeroizing::new(e.into_writer())
}

fn encoder(capacity: usize) -> Enc {
  Encoder::new(Vec::with_capacity(capacity))
}

pub fn encode_keys(data: &WalletData, public_spend: &str) -> Result<Zeroizing<Vec<u8>>> {
  let spend = data.spend.as_ref().ok_or_else(|| Error::msg("the wallet has no spend key"))?;
  let e = &mut encoder(1024);
  map(e, 5 + data.unknown_keys.len());
  key(e, 0).u8(data.network).expect(WRITES);
  key(e, 1);
  map(e, 3);
  for (i, hex) in [spend.as_str(), data.view.as_str(), public_spend].into_iter().enumerate() {
    key(e, i as u64);
    put_hex(e, hex)?;
  }
  key(e, 2);
  match &data.seed {
    SeedRecord::None => {
      map(e, 1);
      key(e, 0).u8(0).expect(WRITES);
    }
    SeedRecord::Polyseed { phrase } => {
      map(e, 2);
      key(e, 0).u8(1).expect(WRITES);
      key(e, 1).str(phrase).expect(WRITES);
    }
    SeedRecord::Legacy { language } => {
      map(e, 2);
      key(e, 0).u8(2).expect(WRITES);
      key(e, 2).str(language).expect(WRITES);
    }
    SeedRecord::Bip39 { root } => {
      map(e, 2);
      key(e, 0).u8(3).expect(WRITES);
      key(e, 1).bytes(root.as_ref()).expect(WRITES);
    }
  }
  key(e, 3);
  let start = if data.created_at.is_some() { None } else { data.restore_height };
  map(e, usize::from(start.is_some()) + usize::from(data.created_at.is_some()));
  for (number, value) in [(0, start), (1, data.created_at)] {
    if let Some(value) = value {
      key(e, number).u64(value).expect(WRITES);
    }
  }
  key(e, 4);
  map(e, 1 + usize::from(!data.legacy_files.is_empty()));
  let origin = match data.origin {
    Origin::Created => 0,
    Origin::Restored => 1,
    Origin::Wallet2 => 2,
    Origin::Lwsf => 3,
  };
  key(e, 0).u8(origin).expect(WRITES);
  if !data.legacy_files.is_empty() {
    key(e, 1);
    array(e, data.legacy_files.len());
    for file in &data.legacy_files {
      array(e, 3);
      e.str(&file.name)
        .and_then(|e| e.u64(file.size))
        .and_then(|e| e.bytes(&file.hash))
        .expect(WRITES);
    }
  }
  put_unknown(e, &data.unknown_keys);
  Ok(done(core::mem::replace(e, encoder(0))))
}

fn put_send(e: &mut Enc, sent: &SentTx) -> Result<()> {
  let paid = crate::state::saturating_sum(sent.destinations.iter().map(|(_, amount)| *amount));
  let optional = usize::from(!sent.payment_id.is_empty())
    + usize::from(sent.given_up_at.is_some())
    + usize::from(sent.mined_at.is_some())
    + usize::from(paid != sent.amount)
    + usize::from(!sent.signed.is_empty())
    + usize::from(sent.taken_at.is_some())
    + usize::from(sent.refused)
    + usize::from(!sent.inputs.is_empty())
    + usize::from(sent.server.is_some())
    + usize::from(sent.untold);
  map(e, 7 + optional + sent.unknown.len());
  key(e, 0);
  array(e, 2);
  e.u8(u8::from(sent.key_per_destination)).expect(WRITES);
  let keys = sent.tx_key.as_bytes().chunks(64);
  array(e, keys.len());
  for one in keys {
    let one = core::str::from_utf8(one).map_err(|_| Error::msg("corrupt transaction key"))?;
    if one.len() != 64 {
      return Err(Error::msg("corrupt transaction key"));
    }
    put_hex(e, one)?;
  }
  key(e, 1);
  array(e, sent.destinations.len());
  for (address, amount) in &sent.destinations {
    array(e, 2);
    e.str(address).and_then(|e| e.u64(*amount)).expect(WRITES);
  }
  key(e, 2).u64(sent.fee).expect(WRITES);
  key(e, 3).u64(sent.change).expect(WRITES);
  key(e, 4);
  array(e, sent.key_images.len());
  for image in &sent.key_images {
    put_hash(e, image)?;
  }
  key(e, 5).u64(sent.sent_at).expect(WRITES);
  key(e, 6);
  put_or_null(e, (sent.sent_height > 0).then_some(sent.sent_height));
  if !sent.signed.is_empty() {
    key(e, 8).bytes(&sent.signed).expect(WRITES);
  }
  if !sent.payment_id.is_empty() {
    key(e, 9);
    put_hex(e, &sent.payment_id)?;
  }
  if let Some(at) = sent.given_up_at {
    key(e, 10).u64(at).expect(WRITES);
  }
  if paid != sent.amount {
    key(e, 11).u64(sent.amount).expect(WRITES);
  }
  if let Some(height) = sent.mined_at {
    key(e, 12).u64(height).expect(WRITES);
  }
  if let Some(at) = sent.taken_at {
    key(e, 13).u64(at).expect(WRITES);
  }
  if sent.refused {
    key(e, 14).u8(1).expect(WRITES);
  }
  if !sent.inputs.is_empty() {
    key(e, 15);
    array(e, sent.inputs.len());
    for input in &sent.inputs {
      put_output(e, input, false, "")?;
    }
  }
  if let Some(server) = &sent.server {
    key(e, 16).bytes(server).expect(WRITES);
  }
  if sent.untold {
    key(e, 17).u8(1).expect(WRITES);
  }
  put_unknown(e, &sent.unknown);
  Ok(())
}

/// An output, of a miner's transaction or not, with its payment ID.
fn put_output(e: &mut Enc, output: &OwnedOutput, coinbase: bool, payment_id: &str) -> Result<()> {
  let time_locked = output.kind == OutputKind::TimeLocked;
  map(
    e,
    11 + usize::from(!output.kind.is_sendable())
      + usize::from(time_locked)
      + usize::from(!payment_id.is_empty()),
  );
  key(e, 0);
  put_hash(e, &output.tx)?;
  key(e, 1).u64(output.index_in_tx).expect(WRITES);
  key(e, 2);
  put_or_null(e, (output.kind != OutputKind::Old).then_some(output.global_index));
  key(e, 3).u64(output.amount).expect(WRITES);
  key(e, 4);
  put_or_null(e, output.height);
  key(e, 5).u8(u8::from(coinbase)).expect(WRITES);
  key(e, 6);
  array(e, 2);
  e.u32(output.account).and_then(|e| e.u32(output.subaddress)).expect(WRITES);
  key(e, 7);
  put_hash(e, &output.output_key)?;
  key(e, 8);
  put_hash(e, &output.key_offset)?;
  key(e, 9);
  put_hash(e, &output.mask)?;
  key(e, 10);
  put_hash(e, &output.key_image)?;
  if !output.kind.is_sendable() {
    key(e, 11).u8(if time_locked { 2 } else { 1 }).expect(WRITES);
  }
  if time_locked {
    key(e, 12).u64(output.time_lock).expect(WRITES);
  }
  if !payment_id.is_empty() {
    key(e, 13);
    put_hex(e, payment_id)?;
  }
  Ok(())
}

/// The records, but for how often they were saved: what [`with_saves`] puts in
/// front changes with every save, and this only with what they hold.
pub fn encode_records(data: &WalletData) -> Result<Zeroizing<Vec<u8>>> {
  let e = &mut encoder(512 * data.sent.len() + 256 * data.rings.len() + 1024);
  key(e, 1);
  map(e, data.sent.len());
  for (hash, sent) in &data.sent {
    put_hash(e, hash)?;
    put_send(e, sent)?;
  }
  key(e, 2);
  map(e, data.notes.len());
  for (hash, note) in &data.notes {
    put_hash(e, hash)?;
    e.str(note).expect(WRITES);
  }
  key(e, 3);
  // A wallet made here and not scanned by a node yet starts from when it was
  // made. Where a light-wallet server happens to start its account is that
  // server's, and is not kept: a node would begin there, past payments that
  // came before the account.
  let height = data
    .restore_height
    .filter(|_| !(data.mode == Mode::Lws && data.created_at.is_some()))
    .filter(|_| !data.is_background);
  map(e, 1 + usize::from(height.is_some()));
  key(e, 0).u32(data.max_subaddress).expect(WRITES);
  if let Some(height) = height {
    key(e, 2).u64(height).expect(WRITES);
  }
  key(e, 4);
  map(e, data.rings.len());
  for (image, ring) in &data.rings {
    put_hash(e, image)?;
    array(e, ring.len());
    for member in ring {
      e.u64(*member).expect(WRITES);
    }
  }
  key(e, 6);
  map(e, data.attributes.len());
  for (name, value) in &data.attributes {
    e.str(name).and_then(|e| e.str(value)).expect(WRITES);
  }
  if let Some(migration) = &data.migration {
    key(e, 9);
    map(e, 7);
    key(e, 0);
    put_or_null(e, migration.old_total);
    key(e, 1).u8(u8::from(migration.accepted)).expect(WRITES);
    key(e, 2).str(&migration.app_version).expect(WRITES);
    key(e, 3);
    array(e, migration.unused_files.len());
    for name in &migration.unused_files {
      e.str(name).expect(WRITES);
    }
    key(e, 4).u64(migration.time).expect(WRITES);
    key(e, 5).u64(migration.other_accounts).expect(WRITES);
    key(e, 6);
    array(e, migration.old_txs.len());
    for (hash, height) in &migration.old_txs {
      array(e, 2);
      put_hash(e, hash)?;
      e.u64(*height).expect(WRITES);
    }
  }
  put_unknown(e, &data.unknown_records);
  Ok(done(core::mem::replace(e, encoder(0))))
}

/// The records file's whole contents.
pub fn with_saves(data: &WalletData, saves: u64, records: &[u8]) -> Zeroizing<Vec<u8>> {
  let entries = 6 + usize::from(data.migration.is_some()) + data.unknown_records.len();
  let e = &mut encoder(records.len() + 32);
  map(e, entries);
  key(e, 0).u64(saves).expect(WRITES);
  e.writer_mut().extend_from_slice(records);
  done(core::mem::replace(e, encoder(0)))
}

/// A scan file's contents in two parts: everything but its position, and the
/// position. Put together by [`joined`]; apart, they tell a save that has
/// something new from one that only got further.
pub fn encode_scan(data: &WalletData, public_spend: &str) -> Result<(Vec<u8>, Vec<u8>)> {
  let e = &mut encoder(320 * data.outputs.len() + 64 * data.txs.len() + 1024);
  key(e, 0).u8(if data.mode == Mode::Node { 0 } else { 1 }).expect(WRITES);
  key(e, 1).u8(data.network).expect(WRITES);
  key(e, 2);
  put_hex(e, &data.view)?;
  key(e, 3);
  put_hex(e, public_spend)?;

  key(e, 5);
  array(e, data.outputs.len());
  for output in &data.outputs {
    let tx = data.txs.get(&output.tx);
    let payment_id = tx.map_or("", |t| t.payment_id.as_str());
    put_output(e, output, tx.is_some_and(|t| t.coinbase), payment_id)?;
  }

  // One in the pool is not kept: the next refresh lists it again, or it is a
  // send of ours, which the records have.
  let mined = || data.txs.values().filter(|tx| tx.height.is_some());
  key(e, 6);
  array(e, mined().count());
  for tx in mined() {
    map(e, 4);
    key(e, 0);
    put_hash(e, &tx.hash)?;
    key(e, 1);
    put_or_null(e, tx.height);
    key(e, 2).u64(tx.timestamp).expect(WRITES);
    key(e, 3).u64(tx.fee).expect(WRITES);
  }

  // Spends seen of our key images, once each; and, by a wallet that cannot
  // compute those of the outputs it finds, every one a ring of which holds
  // such an output.
  let mut spent: BTreeMap<&str, (&SpentBy, Vec<u64>)> = BTreeMap::new();
  for output in data.outputs.iter().filter(|o| !o.key_image.is_empty()) {
    if let Some(by) = output.spent.as_ref().filter(|by| by.height.is_some()) {
      spent.entry(&output.key_image).or_insert((by, vec![])).1.push(output.global_index);
    }
  }
  let possible =
    || data.outputs.iter().flat_map(|o| o.spend_candidates.iter().map(|c| (c, o.global_index)));
  key(e, 7);
  array(e, spent.len() + possible().count());
  for (image, (by, ours)) in &spent {
    map(e, 4);
    key(e, 0);
    put_hash(e, image)?;
    key(e, 1);
    put_hash(e, &by.tx)?;
    key(e, 2);
    put_or_null(e, by.height);
    key(e, 3);
    array(e, ours.len());
    for index in ours {
      e.u64(*index).expect(WRITES);
    }
  }
  for (spend, ours) in possible() {
    map(e, 6);
    key(e, 0);
    put_hash(e, &spend.key_image)?;
    key(e, 1);
    put_hash(e, &spend.tx)?;
    key(e, 2).u64(spend.height).expect(WRITES);
    key(e, 3);
    array(e, 1);
    e.u64(ours).expect(WRITES);
    key(e, 4).u64(spend.timestamp).expect(WRITES);
    key(e, 5).u64(spend.fee).expect(WRITES);
  }

  if data.is_background {
    key(e, 8);
    let again = data.background_rescanned_from;
    map(e, 2 * usize::from(data.background_base.is_some()) + usize::from(again.is_some()));
    if let Some((height, hash)) = &data.background_base {
      key(e, 0).u64(*height).expect(WRITES);
      key(e, 1);
      put_hash(e, hash)?;
    }
    if let Some(from) = again {
      key(e, 2).u64(from).expect(WRITES);
    }
  }
  let body = core::mem::replace(e, encoder(0)).into_writer();

  let e = &mut encoder(48 * data.node.recent.len() + 64);
  key(e, 4);
  let node = data.mode == Mode::Node;
  map(e, 5 + usize::from(!node));
  key(e, 0);
  put_or_null(
    e,
    if node { data.node.next_height } else { data.has_scanned().then_some(data.synced_height) },
  );
  key(e, 1);
  array(e, data.node.recent.len());
  for (height, hash, first) in &data.node.recent {
    array(e, 3);
    e.u64(*height).expect(WRITES);
    put_hash(e, hash)?;
    put_or_null(e, *first);
  }
  key(e, 2);
  put_or_null(e, if node { data.restore_height } else { data.lws.start_height });
  key(e, 3);
  put_or_null(e, data.node.next_ringct_index);
  key(e, 4).u32(data.max_subaddress).expect(WRITES);
  if !node {
    key(e, 5).u64(data.lws.blockchain_height).expect(WRITES);
  }
  Ok((body, core::mem::replace(e, encoder(0)).into_writer()))
}

/// The scan file's whole contents, from the two parts of [`encode_scan`].
pub fn joined(data: &WalletData, body: &[u8], position: &[u8]) -> Vec<u8> {
  let e = &mut encoder(body.len() + position.len() + 1);
  map(e, 8 + usize::from(data.is_background));
  e.writer_mut().extend_from_slice(body);
  e.writer_mut().extend_from_slice(position);
  core::mem::replace(e, encoder(0)).into_writer()
}

// ----- Reading -----

const BAD: Fail = Fail::Damaged("contents");

type Dec<'b> = Decoder<'b>;

fn bad<T>(_: T) -> Fail {
  BAD
}

/// Read a map with integer keys. `each` reads the value of a key it knows and
/// says so; any other is skipped, and its bytes given back.
fn entries<'b>(
  d: &mut Dec<'b>,
  mut each: impl FnMut(u64, &mut Dec<'b>) -> Read<bool>,
) -> Read<Unknown> {
  let mut unknown = vec![];
  let mut seen = BTreeSet::new();
  for _ in 0..d.map().map_err(bad)?.ok_or(BAD)? {
    let number = d.u64().map_err(bad)?;
    if !seen.insert(number) {
      return Err(BAD);
    }
    if !each(number, d)? {
      let from = d.position();
      d.skip().map_err(bad)?;
      unknown.push((number, d.input()[from..d.position()].to_vec()));
    }
  }
  Ok(unknown)
}

fn items<'b>(d: &mut Dec<'b>, mut each: impl FnMut(&mut Dec<'b>) -> Read<()>) -> Read<()> {
  for _ in 0..d.array().map_err(bad)?.ok_or(BAD)? {
    each(d)?;
  }
  Ok(())
}

/// A map with something other than numbers for keys.
fn pairs<'b>(d: &mut Dec<'b>, mut each: impl FnMut(&mut Dec<'b>) -> Read<()>) -> Read<()> {
  for _ in 0..d.map().map_err(bad)?.ok_or(BAD)? {
    each(d)?;
  }
  Ok(())
}

fn tuple(d: &mut Dec, len: u64) -> Read<()> {
  if d.array().map_err(bad)? == Some(len) {
    Ok(())
  } else {
    Err(BAD)
  }
}

fn n(d: &mut Dec) -> Read<u64> {
  d.u64().map_err(bad)
}

fn text(d: &mut Dec) -> Read<String> {
  d.str().map(str::to_owned).map_err(bad)
}

fn is_null(d: &mut Dec) -> Read<bool> {
  if d.datatype().map_err(bad)? != Type::Null {
    return Ok(false);
  }
  d.null().map_err(bad)?;
  Ok(true)
}

fn or_null(d: &mut Dec) -> Read<Option<u64>> {
  if is_null(d)? {
    Ok(None)
  } else {
    n(d).map(Some)
  }
}

/// 32 bytes, as hex.
fn hash(d: &mut Dec) -> Read<String> {
  let bytes = d.bytes().map_err(bad)?;
  if bytes.len() == 32 {
    Ok(hex::encode(bytes))
  } else {
    Err(BAD)
  }
}

fn hash_or_null(d: &mut Dec) -> Read<String> {
  if is_null(d)? {
    Ok(String::new())
  } else {
    hash(d)
  }
}

fn secret(d: &mut Dec) -> Read<Zeroizing<String>> {
  hash(d).map(Zeroizing::new)
}

fn short_hex(d: &mut Dec) -> Read<String> {
  d.bytes().map(hex::encode).map_err(bad)
}

fn flag(d: &mut Dec) -> Read<bool> {
  match n(d)? {
    0 => Ok(false),
    1 => Ok(true),
    _ => Err(BAD),
  }
}

/// Read one whole item, with nothing after it.
fn whole<'b, T>(plain: &'b [u8], read: impl FnOnce(&mut Dec<'b>) -> Read<T>) -> Read<T> {
  let d = &mut Decoder::new(plain);
  let out = read(d)?;
  if d.position() == plain.len() {
    Ok(out)
  } else {
    Err(BAD)
  }
}

/// The wallet a keys file holds, with nothing scanned and no records.
pub fn decode_keys(plain: &[u8], mode: Mode) -> Read<WalletData> {
  let (mut network, mut spend, mut view, mut public) = (None, None, None, None);
  let (mut start, mut created_at) = (None, None);
  let mut seed = None;
  let (mut origin, mut legacy_files) = (Origin::Created, vec![]);
  let unknown = whole(plain, |d| {
    entries(d, |number, d| {
      match number {
        0 => network = Some(u8::try_from(n(d)?).map_err(bad)?),
        1 => {
          entries(d, |number, d| {
            match number {
              0 => spend = Some(secret(d)?),
              1 => view = Some(secret(d)?),
              2 => public = Some(hash(d)?),
              _ => return Ok(false),
            }
            Ok(true)
          })?;
        }
        2 => seed = Some(decode_seed(d)?),
        3 => {
          entries(d, |number, d| {
            match number {
              0 => start = Some(n(d)?),
              1 => created_at = Some(n(d)?),
              _ => return Ok(false),
            }
            Ok(true)
          })?;
        }
        4 => {
          entries(d, |number, d| {
            match number {
              0 => {
                origin = match n(d)? {
                  0 => Origin::Created,
                  2 => Origin::Wallet2,
                  3 => Origin::Lwsf,
                  // 1, and whatever a newer app adds.
                  _ => Origin::Restored,
                }
              }
              1 => items(d, |d| {
                tuple(d, 3)?;
                let (name, size) = (text(d)?, n(d)?);
                let hash = d.bytes().map_err(bad)?.try_into().map_err(bad)?;
                legacy_files.push(LegacyFile { name, size, hash });
                Ok(())
              })?,
              _ => return Ok(false),
            }
            Ok(true)
          })?;
        }
        _ => return Ok(false),
      }
      Ok(true)
    })
  })?;
  let (Some(network), Some(spend), Some(view), Some(public), Some(seed)) =
    (network, spend, view, public, seed)
  else {
    return Err(BAD);
  };
  let mut data = WalletData::new(network, mode, Some(spend), view, seed, start);
  data.created_at = created_at;
  data.spend_public = Some(public);
  (data.origin, data.legacy_files) = (origin, legacy_files);
  data.unknown_keys = unknown;
  Ok(data)
}

fn decode_seed(d: &mut Dec) -> Read<SeedRecord> {
  let (mut kind, mut phrase, mut language, mut root) = (None, None, None, None);
  entries(d, |number, d| {
    match (number, d.datatype().map_err(bad)?) {
      (0, _) => kind = Some(n(d)?),
      (1, Type::String) => phrase = Some(Zeroizing::new(text(d)?)),
      (1, _) => {
        let bytes: [u8; 32] = d.bytes().map_err(bad)?.try_into().map_err(bad)?;
        root = Some(Zeroizing::new(bytes));
      }
      (2, _) => language = Some(text(d)?),
      _ => return Ok(false),
    }
    Ok(true)
  })?;
  match (kind, phrase, language, root) {
    (Some(0), ..) => Ok(SeedRecord::None),
    (Some(1), Some(phrase), ..) => Ok(SeedRecord::Polyseed { phrase }),
    (Some(2), _, Some(language), _) => Ok(SeedRecord::Legacy { language }),
    (Some(3), .., Some(root)) => Ok(SeedRecord::Bip39 { root }),
    _ => Err(BAD),
  }
}

fn decode_send(d: &mut Dec, hash_: String) -> Read<SentTx> {
  let mut sent = SentTx { hash: hash_, ..Default::default() };
  let mut amount = None;
  sent.unknown = entries(d, |number, d| {
    match number {
      0 => {
        tuple(d, 2)?;
        sent.key_per_destination = flag(d)?;
        items(d, |d| {
          sent.tx_key.push_str(&secret(d)?);
          Ok(())
        })?;
      }
      1 => items(d, |d| {
        tuple(d, 2)?;
        sent.destinations.push((text(d)?, n(d)?));
        Ok(())
      })?,
      2 => sent.fee = n(d)?,
      3 => sent.change = n(d)?,
      4 => items(d, |d| {
        sent.key_images.push(hash(d)?);
        Ok(())
      })?,
      5 => sent.sent_at = n(d)?,
      6 => sent.sent_height = or_null(d)?.unwrap_or(0),
      8 => sent.signed = d.bytes().map_err(bad)?.to_vec(),
      9 => sent.payment_id = short_hex(d)?,
      10 => sent.given_up_at = Some(n(d)?),
      11 => amount = Some(n(d)?),
      12 => sent.mined_at = Some(n(d)?),
      13 => sent.taken_at = Some(n(d)?),
      14 => sent.refused = flag(d)?,
      15 => items(d, |d| {
        sent.inputs.push(decode_output(d)?.0);
        Ok(())
      })?,
      16 => sent.server = Some(d.bytes().map_err(bad)?.try_into().map_err(bad)?),
      17 => sent.untold = flag(d)?,
      _ => return Ok(false),
    }
    Ok(true)
  })?;
  sent.failed = sent.given_up_at.is_some();
  // A version that knows no refusals can have found it after all.
  sent.refused &= sent.failed;
  let paid = || crate::state::saturating_sum(sent.destinations.iter().map(|(_, a)| *a));
  sent.amount = amount.unwrap_or_else(paid);
  Ok(sent)
}

/// Add what a records file holds to `data`. How often it was saved.
pub fn decode_records(plain: &[u8], data: &mut WalletData) -> Read<u64> {
  let mut saves = 0;
  let unknown = whole(plain, |d| {
    entries(d, |number, d| {
      match number {
        0 => saves = n(d)?,
        1 => pairs(d, |d| {
          let id = hash(d)?;
          let sent = decode_send(d, id.clone())?;
          data.sent.insert(id, sent);
          Ok(())
        })?,
        2 => pairs(d, |d| {
          let id = hash(d)?;
          data.notes.insert(id, text(d)?);
          Ok(())
        })?,
        3 => {
          entries(d, |number, d| {
            match number {
              0 => data.max_subaddress = u32::try_from(n(d)?).map_err(bad)?,
              2 => data.restore_height = Some(n(d)?),
              _ => return Ok(false),
            }
            Ok(true)
          })?;
        }
        4 => pairs(d, |d| {
          let image = hash(d)?;
          let mut ring = vec![];
          items(d, |d| {
            ring.push(n(d)?);
            Ok(())
          })?;
          data.rings.insert(image, ring);
          Ok(())
        })?,
        6 => pairs(d, |d| {
          let name = text(d)?;
          data.attributes.insert(name, text(d)?);
          Ok(())
        })?,
        9 => {
          let mut migration = Migration::default();
          entries(d, |number, d| {
            match number {
              0 => migration.old_total = or_null(d)?,
              1 => migration.accepted = flag(d)?,
              2 => migration.app_version = text(d)?,
              3 => items(d, |d| {
                migration.unused_files.push(text(d)?);
                Ok(())
              })?,
              4 => migration.time = n(d)?,
              5 => migration.other_accounts = n(d)?,
              6 => items(d, |d| {
                tuple(d, 2)?;
                migration.old_txs.push((hash(d)?, n(d)?));
                Ok(())
              })?,
              _ => return Ok(false),
            }
            Ok(true)
          })?;
          data.migration = Some(migration);
        }
        _ => return Ok(false),
      }
      Ok(true)
    })
  })?;
  data.unknown_records = unknown;
  // Where the scan starts, unless there is one that got further.
  data.restart_scan();
  Ok(saves)
}

#[derive(Default)]
struct ScanFile {
  mode: Option<u64>,
  network: Option<u64>,
  view: Zeroizing<String>,
  public: String,
  next: Option<u64>,
  start: Option<u64>,
  node: NodeScan,
  covered: u32,
  chain_height: u64,
  outputs: Vec<(OwnedOutput, bool, String)>,
  txs: Vec<ChainTx>,
  spends: Vec<(SpendCandidate, Option<u64>, Vec<u64>)>,
  background: bool,
  base: (Option<u64>, Option<String>),
  rescanned_from: Option<u64>,
}

fn decode_output(d: &mut Dec) -> Read<(OwnedOutput, bool, String)> {
  let (mut coinbase, mut payment_id, mut kind) = (false, String::new(), 0);
  let mut index = None;
  let mut o = OwnedOutput {
    tx: String::new(),
    index_in_tx: 0,
    global_index: 0,
    amount: 0,
    height: None,
    unlock_height: 0,
    account: 0,
    subaddress: 0,
    output_key: String::new(),
    key_offset: Zeroizing::default(),
    mask: Zeroizing::default(),
    key_image: String::new(),
    kind: OutputKind::RingCt,
    time_lock: 0,
    spent: None,
    burnt: false,
    spend_candidates: vec![],
  };
  entries(d, |number, d| {
    match number {
      0 => o.tx = hash(d)?,
      1 => o.index_in_tx = n(d)?,
      2 => index = or_null(d)?,
      3 => o.amount = n(d)?,
      4 => o.height = or_null(d)?,
      5 => coinbase = flag(d)?,
      6 => {
        tuple(d, 2)?;
        o.account = u32::try_from(n(d)?).map_err(bad)?;
        o.subaddress = u32::try_from(n(d)?).map_err(bad)?;
      }
      7 => o.output_key = hash(d)?,
      8 => o.key_offset = secret(d)?,
      9 => o.mask = Zeroizing::new(hash_or_null(d)?),
      10 => o.key_image = hash_or_null(d)?,
      11 => kind = n(d)?,
      12 => o.time_lock = n(d)?,
      13 => payment_id = short_hex(d)?,
      _ => return Ok(false),
    }
    Ok(true)
  })?;
  o.kind = match kind {
    0 => OutputKind::RingCt,
    1 => OutputKind::Old,
    2 => OutputKind::TimeLocked,
    // A kind a newer app found: this one cannot treat it right, and can scan
    // again.
    _ => return Err(BAD),
  };
  if o.tx.is_empty() || o.output_key.is_empty() || o.key_offset.is_empty() {
    return Err(BAD);
  }
  if o.kind.is_sendable() && (index.is_none() || o.mask.is_empty()) {
    return Err(BAD);
  }
  o.global_index = index.unwrap_or(0);
  let unlock_time = if o.kind == OutputKind::TimeLocked { o.time_lock } else { 0 };
  o.unlock_height = o.height.map_or(u64::MAX, |h| unlock_height(h, coinbase, unlock_time));
  Ok((o, coinbase, payment_id))
}

/// Add what a scan file holds to `data`, if it is `data`'s: this wallet's
/// keys, network and mode. On an error `data` has nothing of it.
pub fn decode_scan(plain: &[u8], data: &mut WalletData, public_spend: &str) -> Read<()> {
  let mut f = ScanFile::default();
  read_scan(plain, &mut f)?;
  let mode = if data.mode == Mode::Node { 0 } else { 1 };
  if f.mode != Some(mode)
    || f.network != Some(u64::from(data.network))
    || f.view != data.view
    || f.public != public_spend
  {
    return Err(Fail::Damaged("another wallet's scan"));
  }
  settle_scan(data, f);
  Ok(())
}

/// The wallet a background copy holds: no spend key, no records.
pub fn decode_background(plain: &[u8]) -> Read<WalletData> {
  let mut f = ScanFile::default();
  read_scan(plain, &mut f)?;
  if !f.background || f.mode != Some(0) || f.view.is_empty() || f.public.is_empty() {
    return Err(Fail::Damaged("not a background copy"));
  }
  let network = f.network.and_then(|n| u8::try_from(n).ok()).ok_or(BAD)?;
  let mut data =
    WalletData::new(network, Mode::Node, None, f.view.clone(), SeedRecord::None, f.start);
  data.created_at = None;
  data.spend_public = Some(f.public.clone());
  data.is_background = true;
  settle_scan(&mut data, f);
  Ok(data)
}

fn read_scan(plain: &[u8], f: &mut ScanFile) -> Read<()> {
  whole(plain, |d| {
    entries(d, |number, d| {
      match number {
        0 => f.mode = Some(n(d)?),
        1 => f.network = Some(n(d)?),
        2 => f.view = secret(d)?,
        3 => f.public = hash(d)?,
        4 => {
          entries(d, |number, d| {
            match number {
              0 => f.next = or_null(d)?,
              1 => items(d, |d| {
                tuple(d, 3)?;
                f.node.recent.push_back((n(d)?, hash(d)?, or_null(d)?));
                Ok(())
              })?,
              2 => f.start = or_null(d)?,
              3 => f.node.next_ringct_index = or_null(d)?,
              4 => f.covered = u32::try_from(n(d)?).map_err(bad)?,
              5 => f.chain_height = n(d)?,
              _ => return Ok(false),
            }
            Ok(true)
          })?;
        }
        5 => items(d, |d| {
          f.outputs.push(decode_output(d)?);
          Ok(())
        })?,
        6 => items(d, |d| {
          let mut tx = ChainTx::default();
          entries(d, |number, d| {
            match number {
              0 => tx.hash = hash(d)?,
              1 => tx.height = or_null(d)?,
              2 => tx.timestamp = n(d)?,
              3 => tx.fee = n(d)?,
              _ => return Ok(false),
            }
            Ok(true)
          })?;
          if tx.hash.is_empty() {
            return Err(BAD);
          }
          f.txs.push(tx);
          Ok(())
        })?,
        7 => items(d, |d| {
          let mut spend = SpendCandidate {
            key_image: String::new(),
            tx: String::new(),
            height: 0,
            timestamp: 0,
            fee: 0,
          };
          let (mut height, mut ours) = (None, vec![]);
          entries(d, |number, d| {
            match number {
              0 => spend.key_image = hash(d)?,
              1 => spend.tx = hash_or_null(d)?,
              2 => height = or_null(d)?,
              3 => items(d, |d| {
                ours.push(n(d)?);
                Ok(())
              })?,
              4 => spend.timestamp = n(d)?,
              5 => spend.fee = n(d)?,
              _ => return Ok(false),
            }
            Ok(true)
          })?;
          if spend.key_image.is_empty() {
            return Err(BAD);
          }
          f.spends.push((spend, height, ours));
          Ok(())
        })?,
        8 => {
          f.background = true;
          entries(d, |number, d| {
            match number {
              0 => f.base.0 = Some(n(d)?),
              1 => f.base.1 = Some(hash(d)?),
              2 => f.rescanned_from = Some(n(d)?),
              _ => return Ok(false),
            }
            Ok(true)
          })?;
        }
        _ => return Ok(false),
      }
      Ok(true)
    })
  })?;
  Ok(())
}

/// Work out what the file leaves out: which output of each key counts, what is
/// spent, and what each transaction received and spent.
fn settle_scan(data: &mut WalletData, f: ScanFile) {
  let mut coinbase = Vec::with_capacity(f.outputs.len());
  let mut payment_ids = Vec::with_capacity(f.outputs.len());
  data.outputs = Vec::with_capacity(f.outputs.len());
  for (output, from_miner, payment_id) in f.outputs {
    data.outputs.push(output);
    coinbase.push(from_miner);
    payment_ids.push(payment_id);
  }

  let mut by_index: BTreeMap<u64, Vec<usize>> = BTreeMap::new();
  let mut by_image: BTreeMap<String, usize> = BTreeMap::new();
  for (i, output) in data.outputs.iter().enumerate() {
    by_index.entry(output.global_index).or_default().push(i);
    if !output.key_image.is_empty() {
      by_image.entry(output.key_image.clone()).or_insert(i);
    }
  }
  for (spend, height, ours) in f.spends {
    let listed = || ours.iter().filter_map(|index| by_index.get(index)).flatten().copied();
    match by_image.get(&spend.key_image) {
      // Ours for certain. All of a key share its image, and those its ring
      // named are the ones it can have been.
      Some(first) => {
        let by = SpentBy { tx: spend.tx, height };
        let named: Vec<usize> =
          listed().filter(|i| data.outputs[*i].key_image == spend.key_image).collect();
        for i in if named.is_empty() { vec![*first] } else { named } {
          data.outputs[i].spent = Some(by.clone());
        }
      }
      // Perhaps ours: whose key image it is takes the spend key to tell.
      None => {
        let unknown: Vec<usize> =
          listed().filter(|i| data.outputs[*i].key_image.is_empty()).collect();
        for i in unknown {
          let spend = SpendCandidate { height: height.unwrap_or(0), ..spend.clone() };
          data.outputs[i].spend_candidates.push(spend);
        }
      }
    }
  }

  data.txs = f.txs.into_iter().map(|tx| (tx.hash.clone(), tx)).collect();
  work_out(data, &coinbase, payment_ids);

  data.max_subaddress = data.max_subaddress.max(f.covered);
  data.background_rescanned_from = f.rescanned_from;
  data.background_base = f.base.0.zip(f.base.1);
  match data.mode {
    Mode::Node => {
      data.node = NodeScan { next_height: f.next, ..f.node };
      data.synced_height = f.next.unwrap_or(0);
    }
    Mode::Lws => {
      data.lws = LwsInfo {
        start_height: f.start,
        scanned_height: f.next.unwrap_or(0).saturating_sub(1),
        blockchain_height: f.chain_height,
      };
      data.synced_height = f.next.unwrap_or(0);
      if data.restore_height.is_none() {
        data.restore_height = f.start;
      }
    }
  }
}

/// Work out what each transaction received and spent, from the outputs and
/// spends in `data` and the transactions' own facts (height, time, fee). For
/// each output, whether it is a miner transaction's and its payment ID.
pub fn work_out(data: &mut WalletData, coinbase: &[bool], mut payment_ids: Vec<String>) {
  let credits = count_outputs(&mut data.outputs, &data.sent);
  for (i, output) in data.outputs.iter().enumerate() {
    if !output.kind.is_sendable() {
      continue;
    }
    let credit = credits.get(&i).copied().unwrap_or(output.amount);
    let entry =
      |hash: &str, height| ChainTx { hash: hash.to_owned(), height, ..Default::default() };
    let tx = data.txs.entry(output.tx.clone()).or_insert_with(|| entry(&output.tx, output.height));
    tx.received = tx.received.saturating_add(credit);
    tx.coinbase |= coinbase[i];
    if credit > 0 || !output.burnt {
      tx.account = output.account;
      tx.subaddresses.insert(output.subaddress);
    }
    if tx.payment_id.is_empty() {
      tx.payment_id = core::mem::take(&mut payment_ids[i]);
    }
    if let Some(by) = output.spent.as_ref().filter(|by| !output.burnt && !by.tx.is_empty()) {
      let tx = data.txs.entry(by.tx.clone()).or_insert_with(|| entry(&by.tx, by.height));
      tx.spent = tx.spent.saturating_add(output.amount);
    }
  }
}
