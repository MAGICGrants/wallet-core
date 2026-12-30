//! Building and signing transactions with monero-oxide's `SignableTransaction`.
//!
//! monero-wallet leaves coin selection and the other "non-transaction-level
//! policies" to the wallet; this module is that policy, and nothing more.
//! What it keeps from monero-oxide:
//!
//! - CLSAG with Bulletproofs+ (`RctType::ClsagBulletproofPlus`), ring size 16,
//!   change to the wallet's own primary address through `Change::new` (so the
//!   transaction is shaped as wallet2 would shape it), payments shuffled by
//!   monero-wallet itself.
//! - A fresh random `outgoing_view_key` per transaction, never reused across
//!   transactions (its documentation warns that reuse across incompatible
//!   transactions can reuse ephemeral secrets).
//! - Fee rates sanity-bounded by `ProvidesFeeRates`'s `max_per_weight`, and
//!   the rounding (mask) the fee is rounded up to bounded by Monero's own
//!   ([`MAX_FEE_MASK`]), which monero-oxide leaves unchecked. A signed
//!   transaction's fee is checked against the rate once more before use.
//! - Node mode: decoys selected by `OutputWithDecoys::new`, from the
//!   `WalletOutput` the scan produced. The ring chosen is kept, and a later
//!   build spending the same output asks the node for the same ring again
//!   (`stored_ring`), as wallet2's ring database does.
//! - The transaction key reported to the user is the one the
//!   `SignableTransaction` signs with (`transaction_keys`, read before
//!   signing), as monero-wallet documents for payment proofs, and checked
//!   against the published transaction.
//!
//! Light-wallet mode cannot use `OutputWithDecoys::new` (there is no
//! `ProvidesDecoys` for a light-wallet server, and no `WalletOutput` without a
//! local scan). It builds the same `OutputWithDecoys` through monero-wallet's
//! public deserializer from values `lws_sync.rs` has already checked, then reads
//! every field back through the public getters to confirm the layout.

use std::collections::BTreeMap;

use curve25519_dalek::{constants::ED25519_BASEPOINT_TABLE, scalar::Scalar as DScalar};
use rand_core::{OsRng, RngCore as _};
use subtle::ConstantTimeEq as _;
use zeroize::Zeroizing;

use monero_patina::RandomOutsForAmount;
use monero_wallet::{
  address::MoneroAddress,
  ed25519::{Commitment, Point, Scalar},
  extra::Extra,
  interface::prelude::*,
  ringct::{clsag::Decoys, RctType},
  send::{Change, SendError, SignableTransaction},
  transaction::Transaction,
  OutputWithDecoys, WalletOutput,
};

use crate::{
  error::{Error, Result},
  keys::{decompress, dscalar, mpoint, mscalar},
  lws_sync::LwsClient,
  node::Daemon,
  state::OwnedOutput,
};

pub const RING_LEN: u8 = 16;
/// A ceiling on the fee per weight unit any server may set (about 0.015 XMR
/// for a two-input, two-output transaction). Today's highest priority is well
/// under half of it.
pub const MAX_FEE_PER_WEIGHT: u64 = 10_000_000;
/// Monero's fee rounding: fees are multiples of 10^4 piconero
/// (`FEE_QUANTIZATION_DECIMALS` of 8). A server or node asking to round to
/// more could raise the fee far past [`MAX_FEE_PER_WEIGHT`], as the fee is
/// rounded up to a multiple of its mask.
pub const MAX_FEE_MASK: u64 = 10_000;

fn check_fee_mask(mask: u64) -> Result<()> {
  if mask > MAX_FEE_MASK {
    return Err(Error::msg("server fee rounding (mask) exceeds Monero's"));
  }
  Ok(())
}

/// A rate's mask. monero-oxide keeps it private, so it is read from the
/// rate's own serialization (`per_weight || mask`, little-endian), and the
/// reading is checked by building the same rate again.
fn fee_mask(rate: &FeeRate) -> Result<u64> {
  let bytes = rate.serialize();
  let mask = bytes
    .get(8..16)
    .and_then(|b| <[u8; 8]>::try_from(b).ok())
    .map(u64::from_le_bytes)
    .ok_or_else(|| Error::msg("unexpected fee rate layout"))?;
  match FeeRate::new(rate.per_weight(), mask) {
    Some(same) if same.serialize() == bytes => Ok(mask),
    _ => Err(Error::msg("unexpected fee rate layout")),
  }
}

/// The fee a signed transaction pays, if the rate allows it: no more than the
/// rate times the transaction's weight, plus one step of Monero's rounding.
fn checked_fee(rate: &FeeRate, tx: &Transaction) -> Result<u64> {
  let fee = match tx {
    Transaction::V2 { proofs: Some(proofs), .. } => proofs.base.fee,
    _ => return Err(Error::msg("signed transaction has no RingCT proofs")),
  };
  let allowed = u128::from(rate.per_weight()) * tx.weight() as u128 + u128::from(MAX_FEE_MASK);
  if u128::from(fee) > allowed {
    return Err(Error::msg("the fee is more than the fee rate allows"));
  }
  Ok(fee)
}
/// The most inputs one transaction takes. A payment (or a sweep) that needs
/// more is refused: wallet2 would split it into several transactions, which
/// this backend does not do.
const MAX_INPUTS: usize = 60;

fn too_many_inputs() -> Error {
  Error::msg(format!(
    "too many inputs: this payment needs more than {MAX_INPUTS} of the wallet's outputs, \
     more than one transaction can spend; send a smaller amount"
  ))
}

pub enum Source<'a> {
  Node(&'a Daemon),
  Lws(&'a LwsClient),
}

pub struct BuiltTx {
  pub tx: Transaction,
  pub hash: [u8; 32],
  pub amount: u64,
  pub fee: u64,
  pub change: u64,
  pub destinations: Vec<(String, u64)>,
  pub key_images: Vec<String>,
  /// The outputs it spends, for the record of the send.
  pub inputs: Vec<OwnedOutput>,
  pub tx_key: Zeroizing<String>,
}

/// Everything a build needs from the wallet, copied out of the lock. Not the
/// spend key, which [`build`] asks for once it has something to sign.
pub struct BuildInput {
  /// Where change goes: the wallet's own primary address.
  pub change: Change,
  pub candidates: Vec<OwnedOutput>,
  /// What each earlier send spends whose end is not known: one output of each
  /// has to be spent, a candidate or not (`WalletData::unsettled`).
  pub unsettled: Vec<Vec<OwnedOutput>>,
  pub destinations: Vec<(MoneroAddress, u64)>,
  pub sweep: bool,
  pub fee_rate: FeeRate,
  /// Node mode: the rings already used for candidates, by key image.
  pub rings: BTreeMap<String, Vec<u64>>,
}

pub fn lws_fee_rate(
  per_byte_fee: u64,
  fee_mask: u64,
  fees: &[u64],
  priority: u32,
) -> Result<FeeRate> {
  // The same index monero-daemon-rpc uses for `get_fee_estimate`'s `fees`.
  let per_weight = if fees.is_empty() {
    const MULTIPLIERS: [u64; 4] = [1, 5, 25, 1000];
    let idx = if priority == 0 { 1 } else { priority as usize - 1 };
    per_byte_fee
      .checked_mul(*MULTIPLIERS.get(idx).ok_or_else(|| Error::msg("invalid fee priority"))?)
      .ok_or_else(|| Error::msg("invalid fee"))?
  } else {
    let idx = if priority >= 4 { 3 } else { priority.saturating_sub(1) as usize };
    *fees.get(idx).ok_or_else(|| Error::msg("invalid fee priority"))?
  };
  if per_weight > MAX_FEE_PER_WEIGHT {
    return Err(Error::msg("server fee rate exceeds the sanity limit"));
  }
  check_fee_mask(fee_mask)?;
  FeeRate::new(per_weight, fee_mask).ok_or_else(|| Error::msg("invalid fee rate from server"))
}

pub async fn node_fee_rate(daemon: &Daemon, priority: u32) -> Result<FeeRate> {
  let rate = daemon
    .fee_rate(FeePriority::Custom { priority }, MAX_FEE_PER_WEIGHT)
    .await
    .map_err(|e| Error::msg(format!("fee rate: {e}")))?;
  check_fee_mask(fee_mask(&rate)?)?;
  Ok(rate)
}

fn point_hex(hex_str: &str) -> Result<Point> {
  let bytes: [u8; 32] = hex::decode(hex_str)
    .ok()
    .and_then(|v| v.try_into().ok())
    .ok_or_else(|| Error::msg("invalid point hex"))?;
  decompress(bytes)
}

fn scalar_hex(hex_str: &str) -> Result<DScalar> {
  let bytes = Zeroizing::new(
    hex::decode(hex_str)
      .ok()
      .and_then(|v| <[u8; 32]>::try_from(v).ok())
      .ok_or_else(|| Error::msg("invalid scalar hex"))?,
  );
  dscalar(*bytes)
}

/// monero-wallet's `OutputWithDecoys` serialization: `OutputData` (key,
/// key offset, commitment mask, amount) then `Decoys`.
fn output_with_decoys(output: &OwnedOutput, decoys: &Decoys) -> Result<OutputWithDecoys> {
  let key = point_hex(&output.output_key)?;
  let offset = scalar_hex(&output.key_offset)?;
  let mask = scalar_hex(&output.mask)?;
  let mut bytes = Zeroizing::new(Vec::with_capacity(32 * 3 + 8 + 64 * RING_LEN as usize));
  bytes.extend_from_slice(&key.compress().to_bytes());
  bytes.extend_from_slice(&offset.to_bytes());
  bytes.extend_from_slice(&mask.to_bytes());
  bytes.extend_from_slice(&output.amount.to_le_bytes());
  decoys.write(&mut *bytes as &mut Vec<u8>).map_err(|e| Error::msg(e.to_string()))?;
  let owd = OutputWithDecoys::read(&mut bytes.as_slice())
    .map_err(|e| Error::msg(format!("output with decoys: {e}")))?;
  // Read every field back through the public API: a layout change upstream
  // fails here rather than signing something else.
  let commitment = Commitment::new(mscalar(&mask), output.amount);
  if owd.key() != key
    || <[u8; 32]>::from(owd.key_offset()) != offset.to_bytes()
    || !bool::from(owd.commitment().ct_eq(&commitment))
    || !bool::from(owd.decoys().ct_eq(decoys))
  {
    return Err(Error::msg("OutputWithDecoys did not round-trip"));
  }
  Ok(owd)
}

/// A usable ring member: a valid, torsion-free point that is not the
/// identity, and a valid, torsion-free commitment (monero-oxide's checks on
/// the decoys it selects).
fn usable_member(key: &Point, commitment: &Point) -> bool {
  use curve25519_dalek::traits::IsIdentity as _;
  let (k, c) = (crate::keys::dpoint(key), crate::keys::dpoint(commitment));
  k.is_torsion_free() && c.is_torsion_free() && !k.is_identity()
}

/// `Decoys` from a full ring of `(global index, [key, commitment])`, the real
/// output's at `real_index` among them.
fn decoys_from(mut ring: Vec<(u64, [Point; 2])>, real_index: u64) -> Result<Decoys> {
  ring.sort_by_key(|(index, _)| *index);
  if ring.len() != RING_LEN as usize || ring.windows(2).any(|w| w[0].0 == w[1].0) {
    return Err(Error::msg("invalid ring"));
  }
  let signer = ring
    .iter()
    .position(|(index, _)| *index == real_index)
    .ok_or_else(|| Error::msg("ring does not hold the real output"))?;
  let mut offsets = Vec::with_capacity(ring.len());
  offsets.push(ring[0].0);
  for i in 1..ring.len() {
    offsets.push(ring[i].0 - ring[i - 1].0);
  }
  Decoys::new(
    offsets,
    u8::try_from(signer).expect("ring of 16"),
    ring.into_iter().map(|(_, p)| p).collect(),
  )
  .ok_or_else(|| Error::msg("invalid ring"))
}

/// The ring for a light-wallet input: the real output and `RING_LEN - 1` of
/// the server's candidates, checked, sorted by global index.
///
/// More candidates are asked for than needed (one may be the real output, or
/// unusable), and the ones used are picked at random: monero-lws sends each
/// ring's picks sorted by index, so taking the first would always drop the
/// newest and skew rings towards older decoys.
fn lws_ring(output: &OwnedOutput, candidates: &RandomOutsForAmount) -> Result<Decoys> {
  let real_key = point_hex(&output.output_key)?;
  let real_commitment =
    Commitment::new(mscalar(&scalar_hex(&output.mask)?), output.amount).commit();

  let mut usable: Vec<(u64, [Point; 2])> = Vec::with_capacity(candidates.outputs.len());
  for candidate in &candidates.outputs {
    if candidate.global_index == output.global_index
      || usable.iter().any(|(index, _)| *index == candidate.global_index)
    {
      continue;
    }
    let Ok(key) = point_hex(&candidate.public_key) else { continue };
    let Some(commitment) = hex::decode(&candidate.rct)
      .ok()
      .filter(|b| b.len() >= 32)
      .and_then(|b| <[u8; 32]>::try_from(&b[..32]).ok())
      .and_then(|b| decompress(b).ok())
    else {
      continue;
    };
    if !usable_member(&key, &commitment) {
      continue;
    }
    usable.push((candidate.global_index, [key, commitment]));
  }
  let decoys = RING_LEN as usize - 1;
  if usable.len() < decoys {
    return Err(Error::msg("light-wallet server returned too few usable decoys"));
  }
  // A uniformly random `decoys` of them (a partial Fisher-Yates shuffle).
  for i in 0..decoys {
    let remaining = (usable.len() - i) as u64;
    let j = i + (OsRng.next_u64() % remaining) as usize;
    usable.swap(i, j);
  }
  usable.truncate(decoys);
  usable.push((output.global_index, [real_key, real_commitment]));
  decoys_from(usable, output.global_index)
}

/// Node mode: rebuild an input from the ring an earlier build chose for it,
/// asking the node for exactly the same outputs again. `Ok(None)` when the
/// stored ring no longer fits the output (a reorganization moved it), so a
/// new one is chosen. The node's view of the real output must match ours,
/// and every decoy must still be usable, as when it was chosen.
async fn stored_ring(
  daemon: &Daemon,
  output: &OwnedOutput,
  members: &[u64],
) -> Result<Option<OutputWithDecoys>> {
  if members.len() != RING_LEN as usize
    || members.windows(2).any(|w| w[0] >= w[1])
    || members.binary_search(&output.global_index).is_err()
  {
    return Ok(None);
  }
  let real_key = point_hex(&output.output_key)?;
  let real_commitment =
    Commitment::new(mscalar(&scalar_hex(&output.mask)?), output.amount).commit();
  let points = daemon
    .unlocked_ringct_outputs(members, EvaluateUnlocked::Normal)
    .await
    .map_err(|e| Error::msg(e.to_string()))?;
  if points.len() != members.len() {
    return Err(Error::msg("node returned the wrong number of ring members"));
  }
  let mut ring = Vec::with_capacity(members.len());
  for (index, point) in members.iter().zip(points) {
    let Some([key, commitment]) = point else {
      return Err(Error::msg("node says a member of this output's ring is not spendable"));
    };
    if *index == output.global_index {
      if key != real_key || commitment != real_commitment {
        return Err(Error::msg("node presented different view of output we're trying to spend"));
      }
    } else if !usable_member(&key, &commitment) {
      return Err(Error::msg("node returned an unusable ring member"));
    }
    ring.push((*index, [key, commitment]));
  }
  Ok(Some(output_with_decoys(output, &decoys_from(ring, output.global_index)?)?))
}

/// `output` as monero-oxide's own type, which its decoy selection takes. Made
/// from the wallet's record each time: the library's encoding of it is private
/// to the library, so none of it is kept in the wallet's files.
///
/// Its metadata (time lock, subaddress, payment ID, extra data) plays no part
/// in spending it and is left empty.
fn wallet_output(output: &OwnedOutput) -> Result<WalletOutput> {
  let field = |hex: &str| -> Result<Zeroizing<[u8; 32]>> {
    let mut part = Zeroizing::new([0u8; 32]);
    hex::decode_to_slice(hex, part.as_mut()).map_err(|_| Error::msg("corrupt output"))?;
    Ok(part)
  };
  let mut bytes = Zeroizing::new(Vec::with_capacity(160));
  bytes.extend_from_slice(field(&output.tx)?.as_ref());
  bytes.extend_from_slice(&output.index_in_tx.to_le_bytes());
  bytes.extend_from_slice(&output.global_index.to_le_bytes());
  for hex in [&output.output_key, &*output.key_offset, &*output.mask] {
    bytes.extend_from_slice(field(hex)?.as_ref());
  }
  bytes.extend_from_slice(&output.amount.to_le_bytes());
  // No time lock, subaddress, payment ID or extra data.
  bytes.extend_from_slice(&[0, 0, 0, 0]);
  let mut left = bytes.as_slice();
  let read = WalletOutput::read(&mut left).map_err(|e| Error::msg(e.to_string()))?;
  if !left.is_empty() {
    return Err(Error::msg("monero-oxide reads an output differently than this wallet writes one"));
  }
  Ok(read)
}

/// A ring of random points, for weighing a transaction before decoys exist.
/// Only its size matters; the offsets are typical of today's chain so the
/// varints weigh what real ones would.
fn placeholder_ring(output: &OwnedOutput) -> Result<Decoys> {
  let real_key = point_hex(&output.output_key)?;
  let real_commitment =
    Commitment::new(mscalar(&scalar_hex(&output.mask)?), output.amount).commit();
  let mut ring = Vec::with_capacity(RING_LEN as usize);
  for _ in 0..RING_LEN - 1 {
    let random = || {
      let mut wide = Zeroizing::new([0u8; 64]);
      OsRng.fill_bytes(wide.as_mut());
      mpoint(&(&DScalar::from_bytes_mod_order_wide(&wide) * ED25519_BASEPOINT_TABLE))
    };
    ring.push([random(), random()]);
  }
  ring.push([real_key, real_commitment]);
  let mut offsets = vec![100_000_000u64];
  offsets.extend(core::iter::repeat_n(40_000u64, usize::from(RING_LEN) - 1));
  Decoys::new(offsets, RING_LEN - 1, ring).ok_or_else(|| Error::msg("invalid placeholder ring"))
}

fn signable(
  inputs: Vec<OutputWithDecoys>,
  input: &BuildInput,
  payments: Vec<(MoneroAddress, u64)>,
  outgoing_view_key: Zeroizing<[u8; 32]>,
) -> core::result::Result<SignableTransaction, SendError> {
  SignableTransaction::new(
    RctType::ClsagBulletproofPlus,
    outgoing_view_key,
    inputs,
    payments,
    input.change.clone(),
    vec![],
    input.fee_rate,
  )
}

fn fresh_outgoing_view_key() -> Zeroizing<[u8; 32]> {
  let mut key = Zeroizing::new([0u8; 32]);
  OsRng.fill_bytes(key.as_mut());
  key
}

fn total(outputs: &[OwnedOutput]) -> u64 {
  crate::state::saturating_sum(outputs.iter().map(|o| o.amount))
}

/// The fee a transaction spending `inputs` to `payments` (plus change) needs,
/// computed by monero-wallet itself over placeholder rings.
fn necessary_fee(
  input: &BuildInput,
  inputs: &[OwnedOutput],
  payments: &[(MoneroAddress, u64)],
) -> Result<u64> {
  let owds = inputs
    .iter()
    .map(|o| output_with_decoys(o, &placeholder_ring(o)?))
    .collect::<Result<Vec<_>>>()?;
  // Weigh with zero-amount payments, so that only the fee itself can be more
  // than the inputs hold; the error then says what it is.
  let zero: Vec<_> = payments.iter().map(|(a, _)| (*a, 0)).collect();
  match signable(owds, input, zero, fresh_outgoing_view_key()) {
    Ok(tx) => Ok(tx.necessary_fee()),
    Err(SendError::NotEnoughFunds { necessary_fee: Some(fee), .. }) => Ok(fee),
    Err(e) => Err(e.into()),
  }
}

/// One output of each unsettled earlier send. One the wallet could send anyway
/// comes first, as another may not be on the chain; then the one that settles the
/// most of them; then the largest.
fn must_spend(input: &BuildInput) -> Vec<OwnedOutput> {
  let same = |a: &OwnedOutput, b: &OwnedOutput| a.key_image == b.key_image;
  let mut left: Vec<&Vec<OwnedOutput>> = input.unsettled.iter().collect();
  let mut chosen = vec![];
  loop {
    let rank = |output: &&OwnedOutput| {
      let settles = left.iter().filter(|inputs| inputs.iter().any(|i| same(i, output))).count();
      (input.candidates.iter().any(|c| same(c, output)), settles, output.amount)
    };
    let Some(best) = left.iter().copied().flatten().max_by_key(rank).cloned() else {
      return chosen;
    };
    left.retain(|inputs| !inputs.iter().any(|i| same(i, &best)));
    chosen.push(best);
  }
}

/// The outputs a send may use, in the order it takes them: first those it
/// [`must_spend`], and how many they are; then the candidates worth more than
/// the fee for spending them, largest first. Any other would cost money to
/// spend, so even a sweep leaves it, as wallet2 does
/// (`ignore-fractional-outputs`).
///
/// If the wallet could send none of those it must spend by itself, the largest
/// candidate goes with them. There may be no such output on the chain, and then
/// this send is refused too: the ones after it can settle it with the output
/// that there is.
fn worth_spending(input: &BuildInput) -> Result<(Vec<OwnedOutput>, usize)> {
  let mut outputs = must_spend(input);
  let must = outputs.len();
  let taken = |o: &&OwnedOutput| outputs.iter().any(|m| m.key_image == o.key_image);
  let mut others: Vec<_> = input.candidates.iter().filter(|o| !taken(o)).cloned().collect();
  others.sort_by_key(|o| core::cmp::Reverse(o.amount));
  outputs.extend(others);
  // One alone has nothing to be left out of: it covers the fee or it does not.
  if outputs.len() > 1 {
    let fee_for = |n: usize| necessary_fee(input, &outputs[..n], &input.destinations);
    let fee_per_input = fee_for(2)?.saturating_sub(fee_for(1)?);
    let mut others = outputs.split_off(must);
    others.retain(|o| o.amount > fee_per_input);
    outputs.extend(others);
    if outputs.is_empty() {
      return Err(Error::msg("not enough money to pay the fee"));
    }
  }
  let is_candidate = |o: &OwnedOutput| input.candidates.iter().any(|c| c.key_image == o.key_image);
  let alone = must > 0 && !outputs[..must].iter().any(is_candidate);
  let with_one = if alone { (must + 1).min(outputs.len()) } else { must };
  Ok((outputs, with_one))
}

/// Coin selection: what has to be spent, then largest first, adding inputs until
/// they cover the amount and the fee that many inputs needs. A sweep takes every
/// output worth spending ([`worth_spending`]). Either is refused when it needs
/// more than [`MAX_INPUTS`].
pub fn select(input: &BuildInput) -> Result<(Vec<OwnedOutput>, u64)> {
  if input.candidates.is_empty() && input.unsettled.is_empty() {
    return Err(Error::msg("not enough money: no unlocked outputs"));
  }
  let (candidates, must) = worth_spending(input)?;
  if input.sweep {
    if candidates.len() > MAX_INPUTS {
      return Err(too_many_inputs());
    }
    let fee = necessary_fee(input, &candidates, &input.destinations)?;
    if total(&candidates) <= fee {
      return Err(Error::msg("not enough money to pay the fee"));
    }
    return Ok((candidates, fee));
  }
  let wanted = input
    .destinations
    .iter()
    .try_fold(0u64, |sum, (_, a)| sum.checked_add(*a))
    .ok_or_else(|| Error::msg("the amounts add up to more than any wallet holds"))?;
  for n in must.max(1)..=candidates.len().min(MAX_INPUTS) {
    let chosen = &candidates[..n];
    if total(chosen) < wanted {
      continue;
    }
    let fee = necessary_fee(input, chosen, &input.destinations)?;
    if total(chosen) >= wanted.saturating_add(fee) {
      return Ok((chosen.to_vec(), fee));
    }
  }
  // The largest allowed inputs fall short, though the rest might not.
  if candidates.len() > MAX_INPUTS && total(&candidates) > wanted {
    return Err(too_many_inputs());
  }
  Err(Error::msg("not enough money to cover the amount and the fee"))
}

/// The transaction secret key(s), as the `SignableTransaction` reported them
/// before signing (`transaction_keys`), checked against the transaction's own
/// public key.
///
/// The check mirrors monero-wallet's `transaction_keys_pub`: with no
/// additional keys, a payment to a subaddress (which then must be the only
/// payment besides change) makes the public key `r B` of that subaddress;
/// otherwise it is `r G`.
fn tx_key(
  (r, additional_keys): (Zeroizing<Scalar>, Vec<Zeroizing<Scalar>>),
  payments: &[(MoneroAddress, u64)],
  tx: &Transaction,
) -> Result<Zeroizing<String>> {
  let extra =
    Extra::read(&mut tx.prefix().extra.as_slice()).map_err(|e| Error::msg(e.to_string()))?;
  let (keys, additional) =
    extra.keys().ok_or_else(|| Error::msg("transaction has no public key"))?;
  let r_scalar = Zeroizing::new(dscalar(<[u8; 32]>::from(*r))?);
  let generator = match payments.iter().find(|(address, _)| address.is_subaddress()) {
    Some((address, _)) if additional.is_none() => crate::keys::dpoint(&address.spend()),
    _ => curve25519_dalek::constants::ED25519_BASEPOINT_POINT,
  };
  if keys.first() != Some(&mpoint(&(*r_scalar * generator))) {
    return Err(Error::msg("derived transaction key does not match the transaction"));
  }
  if additional_keys.len() != additional.map_or(0, |a| a.len()) {
    return Err(Error::msg("derived transaction keys do not match the transaction"));
  }
  // Sized once: growing it would leave partial copies behind.
  let mut out = Zeroizing::new(String::with_capacity(64 * (1 + additional_keys.len())));
  for k in core::iter::once(&r).chain(&additional_keys) {
    let bytes = Zeroizing::new(<[u8; 32]>::from(**k));
    let mut hex = Zeroizing::new([0u8; 64]);
    hex::encode_to_slice(bytes.as_ref(), hex.as_mut()).expect("64 bytes for 32");
    out.push_str(core::str::from_utf8(hex.as_ref()).expect("hex is ASCII"));
  }
  Ok(out)
}

/// Build and sign. Decoys come from `source`; `tip` is the chain's latest
/// block number (node mode's decoy selection is as of it).
///
/// Node mode: every ring chosen for an output that had none is added to
/// `new_rings` (by key image) as soon as the node has been asked for it, so
/// the wallet keeps it (`WalletData::rings`) whether or not the build then
/// succeeds.
///
/// `spend_key` is asked for only to sign, when the server has given everything:
/// that can take minutes, and a wallet locked meanwhile refuses it.
pub async fn build(
  input: BuildInput,
  spend_key: impl Fn() -> Result<Zeroizing<Scalar>>,
  source: Source<'_>,
  tip: usize,
  new_rings: &mut Vec<(String, Vec<u64>)>,
) -> Result<BuiltTx> {
  let (mut chosen, _estimate) = select(&input)?;
  let (spendable, _) = worth_spending(&input)?;
  // Rings in use: the wallet's, then any chosen here, so a retry that adds an
  // input keeps the rings of the inputs it already had.
  let mut rings = input.rings.clone();
  loop {
    let mut owds = Vec::with_capacity(chosen.len());
    match source {
      Source::Node(daemon) => {
        for output in &chosen {
          if let Some(members) = rings.get(&output.key_image) {
            if let Some(owd) = stored_ring(daemon, output, members).await? {
              owds.push(owd);
              continue;
            }
          }
          let owd =
            OutputWithDecoys::new(&mut OsRng, daemon, RING_LEN, tip, wallet_output(output)?)
              .await?;
          let members = owd.decoys().positions();
          rings.insert(output.key_image.clone(), members.clone());
          new_rings.retain(|(ki, _)| *ki != output.key_image);
          new_rings.push((output.key_image.clone(), members));
          owds.push(owd);
        }
      }
      Source::Lws(client) => {
        let rings = client.api.random_outs(chosen.len(), u32::from(RING_LEN)).await?;
        for (output, candidates) in chosen.iter().zip(&rings) {
          owds.push(output_with_decoys(output, &lws_ring(output, candidates)?)?);
        }
      }
    }

    let in_amount = total(&chosen);
    let payments = if input.sweep {
      let (address, _) = *input.destinations.first().ok_or_else(|| Error::msg("no destination"))?;
      let probe = signable(owds.clone(), &input, vec![(address, 0)], fresh_outgoing_view_key())?;
      let fee = probe.necessary_fee();
      let amount = in_amount
        .checked_sub(fee)
        .filter(|a| *a > 0)
        .ok_or_else(|| Error::msg("not enough money to pay the fee"))?;
      vec![(address, amount)]
    } else {
      input.destinations.clone()
    };

    match signable(owds.clone(), &input, payments.clone(), fresh_outgoing_view_key()) {
      Ok(stx) => {
        let tx_keys = stx.transaction_keys();
        let tx = stx.sign(&mut OsRng, &spend_key()?)?;
        let fee = checked_fee(&input.fee_rate, &tx)?;
        let amount: u64 = payments.iter().map(|(_, a)| *a).sum();
        let tx_key = tx_key(tx_keys, &payments, &tx)?;
        return Ok(BuiltTx {
          hash: tx.hash(),
          amount,
          fee,
          change: in_amount - amount - fee,
          destinations: payments.iter().map(|(a, v)| (a.to_string(), *v)).collect(),
          key_images: chosen.iter().map(|o| o.key_image.clone()).collect(),
          inputs: chosen.iter().map(OwnedOutput::as_input).collect(),
          tx,
          tx_key,
        });
      }
      // The estimate was for placeholder rings; real offsets can weigh a
      // little more. Take one more input and try again.
      Err(SendError::NotEnoughFunds { .. })
        if !input.sweep && chosen.len() < spendable.len().min(MAX_INPUTS) =>
      {
        chosen = spendable[..chosen.len() + 1].to_vec();
      }
      Err(e) => return Err(e.into()),
    }
  }
}

/// The fee a payment would need now, without fetching decoys.
pub fn estimate(input: &BuildInput) -> Result<u64> {
  select(input).map(|(_, fee)| fee)
}

#[cfg(test)]
pub(crate) mod tests {
  use super::*;
  use crate::keys::AccountKeys;
  use monero_wallet::address::Network;

  /// An output of `keys` with a random key offset, as a light-wallet server
  /// would report it after `lws_sync.rs` checked it.
  fn owned(keys: &AccountKeys, amount: u64, global_index: u64) -> OwnedOutput {
    let mut wide = [0u8; 64];
    OsRng.fill_bytes(&mut wide);
    let offset = DScalar::from_bytes_mod_order_wide(&wide);
    OsRng.fill_bytes(&mut wide);
    let mask = DScalar::from_bytes_mod_order_wide(&wide);
    let spend = dscalar(*keys.secret_spend_bytes().unwrap()).unwrap();
    let key = mpoint(&(&(spend + offset) * ED25519_BASEPOINT_TABLE));
    let image = keys.key_image(&key, &offset).unwrap();
    OwnedOutput {
      tx: "00".repeat(32),
      index_in_tx: 0,
      global_index,
      amount,
      height: Some(100),
      unlock_height: 110,
      account: 0,
      subaddress: 0,
      output_key: hex::encode(key.compress().to_bytes()),
      key_offset: Zeroizing::new(hex::encode(offset.to_bytes())),
      mask: Zeroizing::new(hex::encode(mask.to_bytes())),
      key_image: hex::encode(image),
      kind: Default::default(),
      time_lock: 0,
      spent: None,
      burnt: false,
      spend_candidates: vec![],
    }
  }

  fn input(
    keys: &AccountKeys,
    candidates: Vec<OwnedOutput>,
    amount: u64,
    sweep: bool,
  ) -> BuildInput {
    let to = keys.address(0, 3).unwrap();
    BuildInput {
      change: Change::new(keys.view_pair().unwrap(), None).unwrap(),
      candidates,
      unsettled: vec![],
      destinations: vec![(to, amount)],
      sweep,
      fee_rate: FeeRate::new(20_000, 10_000).unwrap(),
      rings: BTreeMap::new(),
    }
  }

  #[test]
  fn light_wallet_rings_take_the_servers_decoys_at_random() {
    // monero-lws sends each ring's candidates sorted by index; taking them in
    // order would always drop the newest.
    let keys = keys();
    let out = owned(&keys, 5_000_000_000, 4_000_000);
    let point = || {
      let mut wide = [0u8; 64];
      OsRng.fill_bytes(&mut wide);
      hex::encode(
        (&DScalar::from_bytes_mod_order_wide(&wide) * ED25519_BASEPOINT_TABLE)
          .compress()
          .to_bytes(),
      )
    };
    let candidates = RandomOutsForAmount {
      outputs: (0..u64::from(RING_LEN))
        .map(|i| monero_patina::RandomOut {
          global_index: 3_000_000 + i * 1_000,
          public_key: point(),
          rct: point(),
        })
        .collect(),
    };
    let newest = 3_000_000 + (u64::from(RING_LEN) - 1) * 1_000;
    let rounds = 400;
    let mut with_newest = 0;
    for _ in 0..rounds {
      let ring = lws_ring(&out, &candidates).unwrap();
      let positions = ring.positions();
      assert_eq!(positions.len(), RING_LEN as usize);
      assert!(positions.contains(&out.global_index));
      with_newest += usize::from(positions.contains(&newest));
    }
    // 15 of 16 on average; never would be the bias.
    assert!(with_newest > rounds * 3 / 4 && with_newest < rounds, "{with_newest} of {rounds}");
  }

  fn keys() -> AccountKeys {
    let mut b = Zeroizing::new([0u8; 32]);
    OsRng.fill_bytes(b.as_mut());
    AccountKeys::from_spend_bytes(b, Network::Testnet).unwrap()
  }

  #[test]
  fn output_with_decoys_round_trips_through_monero_wallet() {
    let keys = keys();
    let out = owned(&keys, 5_000_000_000, 4_000_000);
    let ring = placeholder_ring(&out).unwrap();
    let owd = output_with_decoys(&out, &ring).unwrap();
    assert_eq!(hex::encode(owd.key().compress().to_bytes()), out.output_key);
    assert_eq!(owd.commitment().amount, out.amount);
  }

  #[test]
  fn selection_and_fee_come_from_monero_wallet() {
    let keys = keys();
    let outs = vec![
      owned(&keys, 3_000_000_000, 10),
      owned(&keys, 2_000_000_000, 20),
      owned(&keys, 1_000_000, 30),
    ];
    // Needs the two largest.
    let (chosen, fee) = select(&input(&keys, outs.clone(), 4_000_000_000, false)).unwrap();
    assert_eq!(chosen.len(), 2);
    assert!(fee > 0 && fee < 100_000_000, "fee {fee}");
    // More than there is.
    assert!(select(&input(&keys, outs.clone(), 6_000_000_000, false)).is_err());
    // A sweep takes everything worth its fee.
    let mut outs = outs;
    outs[2].amount = 100_000_000;
    let (all, sweep_fee) = select(&input(&keys, outs, 0, true)).unwrap();
    assert_eq!(all.len(), 3);
    assert!(sweep_fee > fee);
  }

  #[test]
  fn outputs_worth_less_than_their_own_fee_are_left_out() {
    let keys = keys();
    let fee_for = |n: u64| {
      let outs = (0..n).map(|i| owned(&keys, 3_000_000_000, 10 + i)).collect();
      select(&input(&keys, outs, 0, true)).unwrap().1
    };
    let fee_per_input = fee_for(2) - fee_for(1);
    let with = |amount: u64| {
      let outs = vec![owned(&keys, amount, 10), owned(&keys, 3_000_000_000, 20)];
      let (chosen, fee) = select(&input(&keys, outs, 0, true)).unwrap();
      (chosen.len(), fee)
    };
    // It would lower what a sweep sends, or add nothing.
    assert_eq!(with(1), (1, fee_for(1)));
    assert_eq!(with(fee_per_input), (1, fee_for(1)));
    assert_eq!(with(fee_per_input + 1), (2, fee_for(2)));

    // Nothing but such outputs pays for no send.
    let small = || (0..3).map(|i| owned(&keys, 1_000, 10 + i)).collect::<Vec<_>>();
    for sweep in [true, false] {
      let err = select(&input(&keys, small(), 0, sweep)).err().unwrap();
      assert!(err.message.contains("not enough money"), "{}", err.message);
    }
    // Several that each cover their own fee, but not a transaction's alone.
    let several = || (0..20).map(|i| owned(&keys, 2 * fee_per_input, 10 + i)).collect::<Vec<_>>();
    assert!(2 * fee_per_input < fee_for(1));
    assert_eq!(select(&input(&keys, several(), 0, true)).unwrap().0.len(), 20);
    assert!(select(&input(&keys, several(), 1, false)).unwrap().0.len() > 1);
    // Outputs left out do not count towards the limit on inputs.
    let mut outs: Vec<_> =
      (0..MAX_INPUTS as u64).map(|i| owned(&keys, 100_000_000, 10 + i)).collect();
    outs.extend(small());
    assert_eq!(select(&input(&keys, outs, 0, true)).unwrap().0.len(), MAX_INPUTS);
  }

  #[test]
  fn a_send_needing_more_than_the_input_limit_is_refused() {
    let keys = keys();
    let outs: Vec<OwnedOutput> =
      (0..MAX_INPUTS as u64 + 5).map(|i| owned(&keys, 100_000_000, 10 + i)).collect();
    let too_many = |result: Result<(Vec<OwnedOutput>, u64)>| {
      result.err().is_some_and(|e| e.message.contains("too many inputs"))
    };
    // A sweep of every output.
    assert!(too_many(select(&input(&keys, outs.clone(), 0, true))));
    // A payment the largest 60 cannot cover, though all of them can.
    assert!(too_many(select(&input(&keys, outs.clone(), 62 * 100_000_000, false))));
    // More than all of them hold is plain "not enough money".
    let err = select(&input(&keys, outs.clone(), 66 * 100_000_000, false)).err().unwrap();
    assert!(err.message.contains("not enough money"), "{}", err.message);
    // At the limit, a sweep goes through.
    let (all, _) = select(&input(&keys, outs[..MAX_INPUTS].to_vec(), 0, true)).unwrap();
    assert_eq!(all.len(), MAX_INPUTS);
  }

  /// A payment signed offline over a placeholder ring: genuine in everything
  /// but its decoys, and never published.
  pub(crate) fn signed_offline() -> BuiltTx {
    let [one, _] = signed_offline_twice();
    one
  }

  /// Two different payments that spend the same output.
  pub(crate) fn signed_offline_twice() -> [BuiltTx; 2] {
    let keys = keys();
    let out = owned(&keys, 5_000_000_000, 4_000_000);
    [1_000_000_000, 2_000_000_000].map(|amount| {
      let owd = output_with_decoys(&out, &placeholder_ring(&out).unwrap()).unwrap();
      let build = input(&keys, vec![out.clone()], amount, false);
      let stx =
        signable(vec![owd], &build, build.destinations.clone(), fresh_outgoing_view_key()).unwrap();
      let tx = stx.sign(&mut OsRng, &keys.spend_scalar().unwrap()).unwrap();
      BuiltTx {
        hash: tx.hash(),
        tx,
        amount,
        fee: 1,
        change: 0,
        destinations: vec![("RECIPIENT".to_owned(), amount)],
        key_images: vec![out.key_image.clone()],
        inputs: vec![out.clone()],
        tx_key: Zeroizing::new("ab".repeat(32)),
      }
    })
  }

  /// Sign offline over placeholder rings (never published) and check the
  /// transaction key derivation against both public-key rules.
  #[test]
  fn tx_key_matches_for_standard_and_subaddress_payments() {
    let keys = keys();
    for to in [keys.address(0, 0).unwrap(), keys.address(0, 5).unwrap()] {
      let out = owned(&keys, 5_000_000_000, 4_000_000);
      let owd = output_with_decoys(&out, &placeholder_ring(&out).unwrap()).unwrap();
      let mut build = input(&keys, vec![out], 1_000_000_000, false);
      build.destinations = vec![(to, 1_000_000_000)];
      let stx =
        signable(vec![owd], &build, build.destinations.clone(), fresh_outgoing_view_key()).unwrap();
      let tx_keys = stx.transaction_keys();
      let tx = stx.sign(&mut OsRng, &keys.spend_scalar().unwrap()).unwrap();
      let key = tx_key(tx_keys, &build.destinations, &tx).unwrap();
      assert_eq!(key.len(), 64);
    }
  }

  #[test]
  fn fee_rate_bounds() {
    assert!(lws_fee_rate(20_000, 10_000, &[], 0).is_ok());
    assert!(lws_fee_rate(20_000, 10_000, &[20_000, 80_000, 320_000, 4_000_000], 4).is_ok());
    assert!(lws_fee_rate(20_000, 10_000, &[MAX_FEE_PER_WEIGHT + 1; 4], 1).is_err());
    // Rounding to more than Monero's 10^4 is refused; to less is fine.
    assert!(lws_fee_rate(20_000, 1, &[], 0).is_ok());
    assert!(lws_fee_rate(20_000, 1_000_000_000_000, &[], 0).is_err());
  }

  #[test]
  fn a_rates_mask_is_read_back_exactly() {
    for mask in [1, 10_000, 1_000_000_000_000] {
      assert_eq!(fee_mask(&FeeRate::new(20_000, mask).unwrap()).unwrap(), mask);
    }
  }

  /// Signed offline over placeholder rings (never published): Monero's
  /// rounding passes the check, a far coarser one fails it.
  #[test]
  fn a_signed_fee_above_the_rate_is_refused() {
    let keys = keys();
    let sign = |mask: u64| {
      let out = owned(&keys, 5_000_000_000_000, 4_000_000);
      let owd = output_with_decoys(&out, &placeholder_ring(&out).unwrap()).unwrap();
      let mut build = input(&keys, vec![out], 1_000_000_000, false);
      build.fee_rate = FeeRate::new(20_000, mask).unwrap();
      let tx = signable(vec![owd], &build, build.destinations.clone(), fresh_outgoing_view_key())
        .unwrap()
        .sign(&mut OsRng, &keys.spend_scalar().unwrap())
        .unwrap();
      (checked_fee(&build.fee_rate, &tx), 20_000u128 * tx.weight() as u128)
    };
    let (fee, at_rate) = sign(10_000);
    let fee = u128::from(fee.unwrap());
    assert!(fee >= at_rate && fee <= at_rate + u128::from(MAX_FEE_MASK), "{fee} vs {at_rate}");
    // A mask of 10^12 rounds the fee up to a whole XMR.
    assert!(sign(1_000_000_000_000).0.is_err());
  }
}
