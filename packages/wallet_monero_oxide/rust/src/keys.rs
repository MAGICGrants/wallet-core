//! Account keys, addresses, subaddress offsets and key images.
//!
//! Everything here goes through monero-oxide's types where it offers them
//! (`ViewPair` for addresses, `Point::biased_hash` for hash-to-point,
//! `Scalar::hash` for hash-to-scalar). The arithmetic monero-oxide keeps
//! internal (adding a key offset to the spend key, `x * Hp(P)`) is done on
//! curve25519-dalek values, converted at the edges through canonical byte
//! encodings rather than monero-oxide's `#[doc(hidden)]` conversions, which it
//! states are not part of its API commitment.

use core::ops::Deref as _;

use curve25519_dalek::{
  constants::ED25519_BASEPOINT_TABLE,
  edwards::{CompressedEdwardsY, EdwardsPoint},
  scalar::Scalar as DScalar,
};
use zeroize::{Zeroize, Zeroizing};

use monero_wallet::{
  address::{MoneroAddress, Network, SubaddressIndex},
  ed25519::{CompressedPoint, Point, Scalar},
  primitives::keccak256,
  ViewPair,
};

use crate::error::{Error, Result};

/// Canonical scalar bytes to a dalek scalar, rejecting unreduced encodings.
pub(crate) fn dscalar(bytes: [u8; 32]) -> Result<DScalar> {
  Option::<DScalar>::from(DScalar::from_canonical_bytes(bytes))
    .ok_or_else(|| Error::msg("unreduced scalar"))
}

/// A dalek scalar as monero-oxide's `Scalar`, via its canonical encoding.
pub(crate) fn mscalar(scalar: &DScalar) -> Scalar {
  let bytes = Zeroizing::new(scalar.to_bytes());
  Scalar::read(&mut bytes.as_slice()).expect("a reduced dalek scalar is canonical")
}

/// A dalek point as monero-oxide's `Point`.
pub(crate) fn mpoint(point: &EdwardsPoint) -> Point {
  CompressedPoint::from(point.compress().to_bytes())
    .decompress()
    .expect("a dalek point's own compression decompresses")
}

/// monero-oxide's `Point` as a dalek point.
pub(crate) fn dpoint(point: &Point) -> EdwardsPoint {
  CompressedEdwardsY(point.compress().to_bytes())
    .decompress()
    .expect("a valid point's compression decompresses")
}

/// Decompress 32 bytes as a point, the way monero-oxide does (canonical only).
pub(crate) fn decompress(bytes: [u8; 32]) -> Result<Point> {
  CompressedPoint::from(bytes).decompress().ok_or_else(|| Error::msg("invalid point"))
}

/// `Hs(data)`: Keccak-256, reduced mod l, as monero-oxide's `Scalar::hash`.
pub(crate) fn hash_to_dscalar(data: &[u8]) -> DScalar {
  dscalar(<[u8; 32]>::from(Scalar::hash(data))).expect("Scalar::hash yields a reduced scalar")
}

/// The network as monero-oxide names it, from monero_c's `NetworkType` number.
pub fn network_from(value: i64) -> Result<Network> {
  match value {
    0 => Ok(Network::Mainnet),
    1 => Ok(Network::Testnet),
    2 => Ok(Network::Stagenet),
    _ => Err(Error::msg(format!("unknown network type {value}"))),
  }
}

pub fn network_to(network: Network) -> u8 {
  match network {
    Network::Mainnet => 0,
    Network::Testnet => 1,
    Network::Stagenet => 2,
  }
}

/// The keys of one account: the private view key always, the private spend
/// key when the wallet can spend.
pub struct AccountKeys {
  spend: Option<Zeroizing<DScalar>>,
  view: Zeroizing<DScalar>,
  spend_public: EdwardsPoint,
  network: Network,
}

impl Drop for AccountKeys {
  fn drop(&mut self) {
    self.spend_public.zeroize();
  }
}

impl AccountKeys {
  /// From the private spend key, deriving the view key as wallet2 does for a
  /// deterministic wallet: `v = Hs(b)`.
  ///
  /// `spend` is reduced first, as wallet2's `generate(recovery_key, true)`
  /// reduces the key it is given (which matters for polyseed, whose 32 bytes
  /// are a PBKDF2 output rather than a scalar).
  pub fn from_spend_bytes(spend: Zeroizing<[u8; 32]>, network: Network) -> Result<Self> {
    let spend = Zeroizing::new(DScalar::from_bytes_mod_order(*spend));
    if *spend == DScalar::ZERO {
      return Err(Error::msg("invalid spend key"));
    }
    let view_seed = Zeroizing::new(keccak256([spend.to_bytes()]));
    let view = Zeroizing::new(DScalar::from_bytes_mod_order(*view_seed));
    let spend_public = spend.deref() * ED25519_BASEPOINT_TABLE;
    let keys = Self { spend: Some(spend), view, spend_public, network };
    // ViewPair rejects torsioned spend keys; a generated one never is, but the
    // check is cheap and keeps the invariant in one place.
    keys.view_pair()?;
    Ok(keys)
  }

  /// From stored secrets, checking they belong together.
  pub fn from_secrets(
    spend: Zeroizing<[u8; 32]>,
    view: Zeroizing<[u8; 32]>,
    network: Network,
  ) -> Result<Self> {
    let spend = Zeroizing::new(dscalar(*spend)?);
    let view = Zeroizing::new(dscalar(*view)?);
    let spend_public = spend.deref() * ED25519_BASEPOINT_TABLE;
    let keys = Self { spend: Some(spend), view, spend_public, network };
    keys.view_pair()?;
    Ok(keys)
  }

  /// A wallet without the private spend key: the background copy. It scans
  /// and derives addresses, and cannot sign or compute key images.
  pub fn view_only(
    spend_public: [u8; 32],
    view: Zeroizing<[u8; 32]>,
    network: Network,
  ) -> Result<Self> {
    let spend_public = dpoint(&decompress(spend_public)?);
    let view = Zeroizing::new(dscalar(*view)?);
    let keys = Self { spend: None, view, spend_public, network };
    keys.view_pair()?;
    Ok(keys)
  }

  pub fn has_spend(&self) -> bool {
    self.spend.is_some()
  }

  /// Wipe the private spend key from memory (wallet2's `forget_spend_key`).
  ///
  /// Dropped where it lies, which wipes it there. Not `take()`: that moves
  /// the key out and leaves its bytes in place, behind a `None`, for as long
  /// as the wallet stays open.
  pub fn forget_spend(&mut self) {
    self.spend = None;
  }

  pub fn network(&self) -> Network {
    self.network
  }

  pub fn view_pair(&self) -> Result<ViewPair> {
    ViewPair::new(mpoint(&self.spend_public), Zeroizing::new(mscalar(&self.view)))
      .map_err(|e| Error::msg(format!("invalid view pair: {e}")))
  }

  /// The private spend key as monero-oxide's `Scalar`, for signing.
  pub fn spend_scalar(&self) -> Result<Zeroizing<Scalar>> {
    let spend = self.spend.as_ref().ok_or_else(|| Error::msg("wallet has no spend key"))?;
    Ok(Zeroizing::new(mscalar(spend)))
  }

  pub fn secret_spend_hex(&self) -> Zeroizing<String> {
    Zeroizing::new(self.spend.as_ref().map(|s| hex::encode(s.to_bytes())).unwrap_or_default())
  }

  pub fn secret_view_hex(&self) -> String {
    hex::encode(self.view.to_bytes())
  }

  pub fn secret_spend_bytes(&self) -> Option<Zeroizing<[u8; 32]>> {
    self.spend.as_ref().map(|s| Zeroizing::new(s.to_bytes()))
  }

  pub fn secret_view_bytes(&self) -> Zeroizing<[u8; 32]> {
    Zeroizing::new(self.view.to_bytes())
  }

  pub fn public_spend_hex(&self) -> String {
    hex::encode(self.spend_public.compress().to_bytes())
  }

  pub fn public_view_hex(&self) -> String {
    hex::encode((self.view.deref() * ED25519_BASEPOINT_TABLE).compress().to_bytes())
  }

  /// The address at `(account, index)`; `(0, 0)` is the primary address.
  pub fn address(&self, account: u32, index: u32) -> Result<MoneroAddress> {
    let pair = self.view_pair()?;
    Ok(match SubaddressIndex::new(account, index) {
      None => pair.legacy_address(self.network),
      Some(sub) => pair.subaddress(self.network, sub).map_err(|e| Error::msg(e.to_string()))?,
    })
  }

  /// `m = Hs("SubAddr\0" || v || account || index)`, the scalar added to the
  /// spend key for a subaddress. Zero for the primary address.
  ///
  /// monero-oxide computes the same value in `ViewPair::subaddress_derivation`
  /// but keeps it crate-private; the light-wallet path needs it because the
  /// server, not a local scan, reports which subaddress received an output.
  /// `subaddress_offset_matches_monero_oxide` in the tests checks the two agree.
  pub fn subaddress_offset(&self, account: u32, index: u32) -> DScalar {
    if account == 0 && index == 0 {
      return DScalar::ZERO;
    }
    let mut data = Zeroizing::new(Vec::with_capacity(8 + 32 + 8));
    data.extend_from_slice(b"SubAddr\0");
    data.extend_from_slice(&self.view.to_bytes());
    data.extend_from_slice(&account.to_le_bytes());
    data.extend_from_slice(&index.to_le_bytes());
    hash_to_dscalar(&data)
  }

  /// The public spend key of the subaddress at `(account, index)`.
  pub fn subaddress_spend_public(&self, account: u32, index: u32) -> EdwardsPoint {
    self.spend_public + (&self.subaddress_offset(account, index) * ED25519_BASEPOINT_TABLE)
  }

  /// `Hs(8 v R || varint(o))`: the shared scalar for output `o` of a
  /// transaction whose public key is `R`.
  pub fn output_shared_scalar(&self, tx_public: &EdwardsPoint, output_index: u64) -> DScalar {
    Self::shared_scalar(&self.derivation(tx_public), output_index)
  }

  /// `8 v R`, which every output of a transaction shares.
  pub fn derivation(&self, tx_public: &EdwardsPoint) -> Zeroizing<[u8; 32]> {
    let ecdh = Zeroizing::new((self.view.deref() * tx_public).mul_by_cofactor());
    Zeroizing::new(ecdh.compress().to_bytes())
  }

  /// [`Self::output_shared_scalar`] from [`Self::derivation`].
  pub fn shared_scalar(derivation: &[u8; 32], output_index: u64) -> DScalar {
    let mut data = Zeroizing::new(Vec::with_capacity(32 + 10));
    data.extend_from_slice(derivation);
    write_varint(output_index, &mut data);
    hash_to_dscalar(&data)
  }

  /// These keys without the spend key.
  pub fn without_spend(&self) -> Result<Self> {
    Self::view_only(self.spend_public.compress().to_bytes(), self.secret_view_bytes(), self.network)
  }

  /// The key image of an output whose key is `output_key` and whose key offset
  /// (the scalar added to the spend key) is `key_offset`: `(b + k) Hp(P)`.
  ///
  /// Returns an error for a view-only wallet, and when `b + k` is not the
  /// discrete logarithm of `output_key` (the output is not ours, or the offset
  /// is wrong), so a wrong key image can never be computed silently.
  ///
  /// `b + k` opens the output, so it is as secret as the spend key; the
  /// multiplications leave it on the stack in other forms. Computed in a
  /// frame of its own, whose stack is then wiped: key images are computed
  /// during syncs, on whatever thread runs one.
  pub fn key_image(&self, output_key: &Point, key_offset: &DScalar) -> Result<[u8; 32]> {
    let image = self.key_image_unwiped(output_key, key_offset);
    zeroize::zeroize_stack::<{ 64 << 10 }>();
    image
  }

  #[inline(never)]
  fn key_image_unwiped(&self, output_key: &Point, key_offset: &DScalar) -> Result<[u8; 32]> {
    let spend = self.spend.as_ref().ok_or_else(|| Error::msg("wallet has no spend key"))?;
    let x = Zeroizing::new(spend.deref() + key_offset);
    let output_point = dpoint(output_key);
    if x.deref() * ED25519_BASEPOINT_TABLE != output_point {
      return Err(Error::msg("key offset does not open this output"));
    }
    let hp = dpoint(&Point::biased_hash(output_key.compress().to_bytes()));
    Ok((x.deref() * hp).compress().to_bytes())
  }
}

/// Monero's varint (LEB128).
pub(crate) fn write_varint(mut value: u64, out: &mut Vec<u8>) {
  while value >= 0x80 {
    out.push(u8::try_from(value & 0x7f).expect("masked to 7 bits") | 0x80);
    value >>= 7;
  }
  out.push(u8::try_from(value).expect("below 0x80"));
}

#[cfg(test)]
mod tests {
  use super::*;
  use rand_core::{OsRng, RngCore as _};

  fn random_keys() -> AccountKeys {
    let mut bytes = Zeroizing::new([0u8; 32]);
    OsRng.fill_bytes(bytes.as_mut());
    AccountKeys::from_spend_bytes(bytes, Network::Testnet).unwrap()
  }

  #[test]
  fn subaddress_offset_matches_monero_oxide() {
    let keys = random_keys();
    for (account, index) in [(0u32, 1u32), (0, 7), (1, 0), (3, 12)] {
      let ours = keys.subaddress_spend_public(account, index);
      let theirs = keys.address(account, index).unwrap().spend();
      assert_eq!(ours.compress().to_bytes(), theirs.compress().to_bytes());
    }
    assert_eq!(keys.subaddress_offset(0, 0), DScalar::ZERO);
  }

  #[test]
  fn key_image_rejects_wrong_offset() {
    let keys = random_keys();
    let offset = DScalar::from(5u64);
    let p = mpoint(&(&(keys.spend.as_ref().unwrap().deref() + offset) * ED25519_BASEPOINT_TABLE));
    assert!(keys.key_image(&p, &offset).is_ok());
    assert!(keys.key_image(&p, &DScalar::from(6u64)).is_err());
  }

  #[test]
  fn varint() {
    let mut v = vec![];
    write_varint(300, &mut v);
    assert_eq!(v, vec![0xac, 0x02]);
  }
}
