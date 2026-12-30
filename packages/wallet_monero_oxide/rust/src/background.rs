//! Background sync: the view-only copy, and merging what it saw back.
//!
//! The same shape as wallet2's custom-password background sync, which the app
//! is built around:
//!
//! - `setupBackgroundSync` writes `scan-background`, a copy holding the view
//!   key and the public spend key only, sealed with a key of its own, which the
//!   app keeps for unattended runs. The main wallet refreshes the copy with
//!   every save of its scan.
//! - An unattended run opens the copy, scans with the view key and saves it.
//! - In-process background mode turns the open main wallet into that copy in
//!   memory (spend key and seed wiped) and keeps scanning.
//! - The next open with the password, or leaving background mode, merges the
//!   copy back without rescanning.
//!
//! What the copy cannot know is which transactions spend an output it found
//! itself, as that takes the output's key image. It records every transaction
//! whose ring includes such an output ([`SpendCandidate`]), as a light-wallet
//! server does, and the merge keeps the ones whose key image the main wallet
//! computes to be that output's. Outputs the main wallet already knew carry
//! their key images into the copy, so the copy sees their spends directly.

use std::collections::{BTreeMap, HashMap};

use zeroize::Zeroizing;

use crate::{
  error::{Error, Result},
  keys::{decompress, dscalar, AccountKeys},
  state::{ChainTx, Mode, SpendCandidate, SpentBy, WalletData, MAX_SUBADDRESS},
};

fn key_image_of(keys: &AccountKeys, output_key: &str, key_offset: &str) -> Result<String> {
  let key = decompress(
    hex::decode(output_key)
      .ok()
      .and_then(|v| v.try_into().ok())
      .ok_or_else(|| Error::msg("corrupt output key"))?,
  )?;
  let mut offset_bytes = Zeroizing::new([0u8; 32]);
  hex::decode_to_slice(key_offset, offset_bytes.as_mut())
    .map_err(|_| Error::msg("corrupt key offset"))?;
  let offset = dscalar(*offset_bytes)?;
  Ok(hex::encode(keys.key_image(&key, &offset)?))
}

/// Merge `copy` into `main`, if the copy scanned further on the same chain.
/// `keys` must hold the spend key. Returns whether anything was merged; on an
/// error `main` is as it was.
///
/// Whoever holds the copy's key can write anything into it, so the copy
/// is checked to be this wallet's (view key, public spend key, network), key
/// images are computed here rather than taken from it, and its subaddress
/// count is bounded.
pub fn merge(main_out: &mut WalletData, copy: &WalletData, keys: &AccountKeys) -> Result<bool> {
  let main: &WalletData = main_out;
  if !keys.has_spend() {
    return Err(Error::msg("merging a background copy needs the spend key"));
  }
  if main.mode != Mode::Node || copy.mode != Mode::Node {
    return Ok(false);
  }
  if main.view.as_str() != copy.view.as_str()
    || main.network != copy.network
    || copy.spend_public.as_deref() != Some(keys.public_spend_hex().as_str())
  {
    return Err(Error::msg("background copy belongs to another wallet"));
  }
  // One that looked for fewer subaddresses than the main wallet has handed out
  // may have passed over payments to the rest, which taking over its position
  // would then hide.
  if !(main.max_subaddress..=MAX_SUBADDRESS).contains(&copy.max_subaddress) {
    return Ok(false);
  }
  if copy.synced_height <= main.synced_height {
    return Ok(false);
  }
  // The copy must have been written from the main wallet as it is now (its
  // newest block), so everything the main wallet holds is the copy's starting
  // point. A copy written earlier, or from another state, is not merged.
  let main_tip = main.node.recent.back().map(|(height, hash, _)| (*height, hash.clone()));
  if copy.background_base != main_tip {
    return Ok(false);
  }
  // A reorganization the copy went through that reached the main wallet's
  // blocks: those may be gone from the chain, and only the main wallet's own
  // reorganization handling removes them, however far the copy scanned on.
  // Comparing recent hashes alone would miss this.
  if let (Some(from), Some((base_height, _))) = (copy.background_rescanned_from, &main_tip) {
    if from <= *base_height {
      return Ok(false);
    }
  }
  // Same chain: where both remember a block, its hash must agree.
  let copy_blocks: HashMap<u64, &str> =
    copy.node.recent.iter().map(|(h, hash, _)| (*h, hash.as_str())).collect();
  if main
    .node
    .recent
    .iter()
    .any(|(h, hash, _)| copy_blocks.get(h).is_some_and(|other| *other != hash.as_str()))
  {
    return Ok(false);
  }

  // Into a copy of `main`, kept only if every step succeeds.
  let mut merged = main.clone();
  let main = &mut merged;
  let from = main.synced_height;

  // Transactions the copy recorded (receipts, and spends of outputs whose key
  // image it had), for blocks the main wallet had not scanned.
  for (hash, tx) in &copy.txs {
    if tx.height.is_none_or(|h| h >= from) {
      main.txs.entry(hash.clone()).or_insert_with(|| tx.clone());
    }
  }

  // The spends found below, by key image.
  let mut spends: BTreeMap<String, SpendCandidate> = BTreeMap::new();
  // By the output's identity (transaction and index), not its key: a burnt
  // duplicate shares the key of the output it repeats.
  let known: BTreeMap<(String, u64), usize> =
    main.outputs.iter().enumerate().map(|(i, o)| ((o.tx.clone(), o.index_in_tx), i)).collect();
  for output in &copy.outputs {
    match known.get(&(output.tx.clone(), output.index_in_tx)).copied() {
      // Already ours: take a spend the copy saw by its key image.
      Some(i) => {
        if main.outputs[i].spent.is_none() {
          main.outputs[i].spent.clone_from(&output.spent);
        }
      }
      // Found by the copy: compute its key image and settle its candidates.
      None => {
        let mut output = output.clone();
        output.key_image = key_image_of(keys, &output.output_key, &output.key_offset)?;
        let candidates: Vec<SpendCandidate> = core::mem::take(&mut output.spend_candidates);
        for candidate in candidates {
          if candidate.key_image != output.key_image || output.spent.is_some() {
            continue;
          }
          output.spent = Some(SpentBy { tx: candidate.tx.clone(), height: Some(candidate.height) });
          spends.entry(candidate.key_image.clone()).or_insert(candidate);
        }
        main.outputs.push(output);
      }
    }
  }

  // One output per key, whichever of the two wallets found each. Only then is
  // it known what a spend is worth: what the counted output of its key is.
  main.settle_burnt();
  for output in main.outputs.iter().filter(|o| !o.burnt) {
    let Some(spend) = spends.remove(&output.key_image) else { continue };
    let tx = main.txs.entry(spend.tx.clone()).or_insert_with(|| ChainTx {
      hash: spend.tx,
      height: Some(spend.height),
      timestamp: spend.timestamp,
      ..Default::default()
    });
    tx.spent = tx.spent.saturating_add(output.amount);
    tx.fee = spend.fee;
  }

  main.node = copy.node.clone();
  main.synced_height = copy.synced_height;
  main.max_subaddress = main.max_subaddress.max(copy.max_subaddress);
  if main.restore_height.is_none() {
    main.restore_height = copy.restore_height;
  }
  *main_out = merged;
  Ok(true)
}

#[cfg(test)]
mod tests {
  use super::*;
  use crate::state::{OwnedOutput, SeedRecord};
  use curve25519_dalek::{constants::ED25519_BASEPOINT_TABLE, scalar::Scalar as DScalar};
  use monero_wallet::address::Network;
  use rand_core::{OsRng, RngCore as _};

  fn keys() -> AccountKeys {
    let mut b = Zeroizing::new([0u8; 32]);
    OsRng.fill_bytes(b.as_mut());
    AccountKeys::from_spend_bytes(b, Network::Testnet).unwrap()
  }

  fn data(keys: &AccountKeys, synced: u64) -> WalletData {
    let mut d = WalletData::new(
      1,
      Mode::Node,
      keys.secret_spend_bytes().map(|s| Zeroizing::new(hex::encode(*s))),
      Zeroizing::new(keys.secret_view_hex()),
      SeedRecord::None,
      Some(100),
    );
    d.synced_height = synced;
    d.node.next_height = Some(synced);
    d
  }

  /// An output of `keys`, with its key image left empty as the copy has it.
  fn found(keys: &AccountKeys, global_index: u64, height: u64) -> OwnedOutput {
    let mut wide = [0u8; 64];
    OsRng.fill_bytes(&mut wide);
    let offset = DScalar::from_bytes_mod_order_wide(&wide);
    let spend = dscalar(*keys.secret_spend_bytes().unwrap()).unwrap();
    let key = (&(spend + offset) * ED25519_BASEPOINT_TABLE).compress().to_bytes();
    OwnedOutput {
      tx: hex::encode([global_index as u8; 32]),
      index_in_tx: 0,
      global_index,
      amount: 1_000,
      height: Some(height),
      unlock_height: height + 10,
      account: 0,
      subaddress: 0,
      output_key: hex::encode(key),
      key_offset: Zeroizing::new(hex::encode(offset.to_bytes())),
      mask: Zeroizing::new(hex::encode([1u8; 32])),
      key_image: String::new(),
      kind: Default::default(),
      time_lock: 0,
      spent: None,
      burnt: false,
      spend_candidates: vec![],
    }
  }

  #[test]
  fn the_copy_keeps_nothing_that_spends_proves_or_names_a_payee() {
    let keys = keys();
    let mut main = data(&keys, 150);
    main.seed = SeedRecord::Polyseed { phrase: Zeroizing::new("words".into()) };
    main.root = Some(std::sync::Arc::new(crate::file::random_root()));
    main.attributes.insert("label".into(), "rent".into());
    main.sent.insert(
      "5e".repeat(32),
      crate::state::SentTx {
        hash: "5e".repeat(32),
        tx_key: Zeroizing::new("11".repeat(32)),
        destinations: vec![(keys.address(0, 4).unwrap().to_string(), 7)],
        amount: 7,
        fee: 1,
        change: 2,
        sent_at: 0,
        key_images: vec!["ee".repeat(32)],
        sent_height: 140,
        ..Default::default()
      },
    );
    let copy = main.background_projection(&keys.public_spend_hex());
    let sent = &copy.sent[&"5e".repeat(32)];
    assert!(copy.spend.is_none() && copy.root.is_none());
    assert!(matches!(copy.seed, SeedRecord::None));
    assert!(copy.attributes.is_empty() && sent.tx_key.is_empty() && sent.destinations.is_empty());
    // What the balance and the settling of sends need stays.
    assert_eq!((sent.change, sent.key_images.len(), sent.sent_height), (2, 1, 140));
  }

  #[test]
  fn merge_confirms_only_the_real_spend() {
    let keys = keys();
    let mut main = data(&keys, 150);
    let mut copy = main.background_projection(&keys.public_spend_hex());
    assert!(copy.spend.is_none() && copy.is_background);
    copy.synced_height = 200;
    copy.node.next_height = Some(200);

    let mut spent_one = found(&keys, 7, 160);
    let real = key_image_of(&keys, &spent_one.output_key, &spent_one.key_offset).unwrap();
    let decoy = hex::encode([9u8; 32]);
    for (image, tx) in [(&decoy, "aa"), (&real, "bb")] {
      spent_one.spend_candidates.push(SpendCandidate {
        key_image: image.clone(),
        tx: tx.repeat(32),
        height: 180,
        timestamp: 1,
        fee: 5,
      });
    }
    let mut unspent_one = found(&keys, 8, 170);
    unspent_one.spend_candidates.push(SpendCandidate {
      key_image: decoy.clone(),
      tx: "cc".repeat(32),
      height: 185,
      timestamp: 1,
      fee: 5,
    });
    copy.outputs = vec![spent_one, unspent_one];

    assert!(merge(&mut main, &copy, &keys).unwrap());
    assert_eq!(main.synced_height, 200);
    assert_eq!(main.outputs.len(), 2);
    assert_eq!(main.outputs[0].spent.as_ref().unwrap().tx, "bb".repeat(32));
    assert!(main.outputs[1].spent.is_none());
    assert!(main.outputs.iter().all(|o| !o.key_image.is_empty() && o.spend_candidates.is_empty()));
    assert_eq!(main.txs.get(&"bb".repeat(32)).unwrap().spent, 1_000);
    assert!(!main.txs.contains_key(&"aa".repeat(32)));
    assert_eq!(main.balance(), 1_000);

    // A copy that is not ahead merges nothing.
    assert!(!merge(&mut main, &copy, &keys).unwrap());
  }

  #[test]
  fn merge_counts_one_output_per_key_and_finds_its_spend_through_either() {
    let keys = keys();
    for through_the_larger in [false, true] {
      let mut main = data(&keys, 150);
      let mut copy = main.background_projection(&keys.public_spend_hex());
      copy.synced_height = 200;
      copy.node.next_height = Some(200);
      // The copy cannot tell whether their key is spent: it counts the first.
      let mut small = found(&keys, 7, 160);
      let mut large = small.clone();
      (large.tx, large.global_index, large.amount) = ("0b".repeat(32), 8, 5_000);
      large.height = Some(161);
      large.burnt = true;
      let real = key_image_of(&keys, &small.output_key, &small.key_offset).unwrap();
      let in_ring = if through_the_larger { &mut large } else { &mut small };
      in_ring.spend_candidates.push(SpendCandidate {
        key_image: real,
        tx: "bb".repeat(32),
        height: 180,
        timestamp: 1,
        fee: 5,
      });
      copy.outputs = vec![small, large];

      assert!(merge(&mut main, &copy, &keys).unwrap());
      assert_eq!(main.outputs.iter().map(|o| o.burnt).collect::<Vec<_>>(), [true, false]);
      assert_eq!((main.balance(), main.unspent().len()), (0, 0));
      let spend = &main.txs[&"bb".repeat(32)];
      assert_eq!((spend.spent, spend.fee, spend.height), (5_000, 5, Some(180)));
    }
  }

  #[test]
  fn merge_refuses_another_wallet_and_a_forked_copy() {
    let keys_a = keys();
    let mut main = data(&keys_a, 150);
    main.node.recent.push_back((149, "11".repeat(32), None));

    let other = keys();
    let mut foreign = data(&other, 200).background_projection(&other.public_spend_hex());
    foreign.synced_height = 200;
    assert!(merge(&mut main, &foreign, &keys_a).is_err());

    let mut forked = main.background_projection(&keys_a.public_spend_hex());
    forked.synced_height = 200;
    forked.node.recent = [(149, "22".repeat(32), None)].into_iter().collect();
    assert!(!merge(&mut main, &forked, &keys_a).unwrap());
  }

  #[test]
  fn merge_takes_nothing_of_the_copy_it_can_check_for_itself() {
    let keys = keys();
    let mut main = data(&keys, 150);
    main.node.recent.push_back((149, "11".repeat(32), None));
    let ahead = || {
      let mut copy = main.background_projection(&keys.public_spend_hex());
      copy.synced_height = 200;
      copy.node.next_height = Some(200);
      copy
    };

    // Another wallet's public spend key with this one's view key.
    let other = super::tests::keys().public_spend_hex();
    let foreign = main.background_projection(&other);
    assert!(merge(&mut main.clone(), &foreign, &keys).is_err());

    // A subaddress count no wallet reaches is not merged.
    let mut sprawling = ahead();
    sprawling.max_subaddress = u32::MAX;
    let mut untouched = main.clone();
    assert!(!merge(&mut untouched, &sprawling, &keys).unwrap());
    assert_eq!(untouched.max_subaddress, main.max_subaddress);

    // A key image the copy names for an output it found is computed again.
    let mut forged = ahead();
    let mut output = found(&keys, 7, 160);
    let real = key_image_of(&keys, &output.output_key, &output.key_offset).unwrap();
    output.key_image = "ab".repeat(32);
    forged.outputs.push(output);
    let mut merged = main.clone();
    assert!(merge(&mut merged, &forged, &keys).unwrap());
    assert_eq!(merged.outputs.last().map(|o| o.key_image.clone()), Some(real));
  }

  #[test]
  fn a_merge_that_fails_partway_leaves_the_main_wallet_as_it_was() {
    let keys = keys();
    let mut main = data(&keys, 150);
    main.node.recent.push_back((149, "11".repeat(32), None));
    let mut copy = main.background_projection(&keys.public_spend_hex());
    copy.synced_height = 200;
    copy.node.next_height = Some(200);
    copy.txs.insert("aa".repeat(32), Default::default());
    copy.outputs.push(found(&keys, 7, 160));
    let mut broken = found(&keys, 8, 170);
    broken.output_key = "not a key".into();
    copy.outputs.push(broken);

    assert!(merge(&mut main, &copy, &keys).is_err());
    assert_eq!((main.synced_height, main.outputs.len(), main.txs.len()), (150, 0, 0));
  }

  #[test]
  fn merge_refuses_a_copy_that_rescanned_the_main_wallets_blocks() {
    let keys = keys();
    let mut main = data(&keys, 150);
    main.node.recent.push_back((149, "11".repeat(32), None));

    // Far enough ahead that no remembered block is in common with the main
    // wallet's: only the copy's own record shows the reorganization.
    let ahead = |rescanned_from: Option<u64>| {
      let mut copy = main.background_projection(&keys.public_spend_hex());
      copy.synced_height = 400;
      copy.node.next_height = Some(400);
      copy.node.recent = [(399, "33".repeat(32), None)].into_iter().collect();
      copy.background_rescanned_from = rescanned_from;
      copy
    };
    assert!(!merge(&mut main.clone(), &ahead(Some(140)), &keys).unwrap());
    assert!(!merge(&mut main.clone(), &ahead(Some(149)), &keys).unwrap());
    assert!(merge(&mut main.clone(), &ahead(Some(150)), &keys).unwrap());
    assert!(merge(&mut main.clone(), &ahead(None), &keys).unwrap());

    // A copy written from another state of the main wallet.
    let mut stale = ahead(None);
    stale.background_base = Some((120, "44".repeat(32)));
    assert!(!merge(&mut main, &stale, &keys).unwrap());
  }

  #[test]
  fn merge_matches_outputs_by_identity_not_by_key() {
    let keys = keys();
    let mut main = data(&keys, 150);
    // A payment, and a later burnt duplicate repeating its one-time key.
    let mut real = found(&keys, 7, 120);
    real.key_image = key_image_of(&keys, &real.output_key, &real.key_offset).unwrap();
    let mut dust = real.clone();
    dust.tx = "dd".repeat(32);
    dust.amount = 1;
    dust.burnt = true;
    main.outputs = vec![real.clone(), dust.clone()];

    let mut copy = main.background_projection(&keys.public_spend_hex());
    copy.synced_height = 200;
    copy.node.next_height = Some(200);
    copy.outputs[0].spent = Some(SpentBy { tx: "bb".repeat(32), height: Some(180) });

    assert!(merge(&mut main, &copy, &keys).unwrap());
    assert_eq!(main.outputs[0].spent.as_ref().map(|s| s.tx.clone()), Some("bb".repeat(32)));
    assert!(main.outputs[1].spent.is_none());
    assert_eq!(main.balance(), 0);
  }
}
