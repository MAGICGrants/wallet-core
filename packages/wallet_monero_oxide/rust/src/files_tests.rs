//! What the wallet's files promise: every part goes in and comes out, each kind
//! of damage has one consequence and loses no more than it must, and work cut
//! short at any step leaves a whole wallet.

use curve25519_dalek::constants::ED25519_BASEPOINT_TABLE;
use monero_wallet::address::Network;

use super::*;
use crate::{
  file::cut,
  keys::{dscalar, mpoint, AccountKeys},
  state::{
    ChainTx, Migration, NewSeed, Origin, OutputKind, OwnedOutput, SeedRecord, SentTx,
    SpendCandidate, SpentBy,
  },
  test_support::{random_keys, random_scalar, remove_wallet, temp_path},
};

const PASSWORD: &str = "pw";

fn hex_of(byte: u8) -> String {
  hex::encode([byte; 32])
}

fn output(keys: &AccountKeys, tx: &str, global_index: u64, amount: u64) -> OwnedOutput {
  let offset = random_scalar();
  let spend = dscalar(*keys.secret_spend_bytes().unwrap()).unwrap();
  let key = mpoint(&(&(spend + offset) * ED25519_BASEPOINT_TABLE));
  let height = 1_000 + global_index;
  OwnedOutput {
    tx: tx.to_owned(),
    index_in_tx: 1,
    global_index,
    amount,
    height: Some(height),
    unlock_height: height + 10,
    account: 0,
    subaddress: 3,
    output_key: hex::encode(key.compress().to_bytes()),
    key_offset: Zeroizing::new(hex::encode(offset.to_bytes())),
    mask: Zeroizing::new(hex::encode(random_scalar().to_bytes())),
    key_image: hex::encode(keys.key_image(&key, &offset).unwrap()),
    kind: OutputKind::RingCt,
    time_lock: 0,
    spent: None,
    burnt: false,
    spend_candidates: vec![],
  }
}

/// A wallet with something in every part of every file.
fn full(mode: Mode) -> (WalletData, AccountKeys) {
  let keys = random_keys(Network::Testnet);
  let spend = keys.secret_spend_bytes().map(|s| Zeroizing::new(hex::encode(*s)));
  let view = Zeroizing::new(keys.secret_view_hex());
  let seed = SeedRecord::Legacy { language: "Português".into() };
  let mut data = WalletData::new(1, mode, spend, view, seed, Some(900));
  data.spend_public = Some(keys.public_spend_hex());
  data.root = Some(std::sync::Arc::new(file::random_root()));

  let received = |amount, coinbase| ChainTx {
    height: Some(1_000),
    timestamp: 77,
    received: amount,
    subaddresses: [3].into(),
    coinbase,
    ..Default::default()
  };
  let mut add = |byte: u8, tx: ChainTx| {
    data.txs.insert(hex_of(byte), ChainTx { hash: hex_of(byte), ..tx });
  };
  add(0xa1, ChainTx { payment_id: "0102030405060708".into(), ..received(50, false) });
  add(0xa2, received(70, true));
  add(
    0xb1,
    ChainTx { height: Some(1_050), timestamp: 88, spent: 50, fee: 2, ..Default::default() },
  );
  let spent = output(&keys, &hex_of(0xa1), 1, 50);
  data.outputs = vec![
    OwnedOutput { spent: Some(SpentBy { tx: hex_of(0xb1), height: Some(1_050) }), ..spent },
    OwnedOutput { unlock_height: 1_062, ..output(&keys, &hex_of(0xa2), 2, 70) },
    OwnedOutput {
      kind: OutputKind::Old,
      global_index: 0,
      mask: Zeroizing::default(),
      ..output(&keys, &hex_of(0xa3), 3, 9)
    },
    OwnedOutput {
      kind: OutputKind::TimeLocked,
      time_lock: 5_000,
      ..output(&keys, &hex_of(0xa4), 4, 11)
    },
  ];
  let sent = SentTx {
    hash: hex_of(0xb1),
    tx_key: Zeroizing::new([hex_of(0x71), hex_of(0x72)].concat()),
    destinations: vec![("PAYEE".into(), 40)],
    amount: 40,
    fee: 2,
    change: 8,
    sent_at: 1_234,
    key_images: vec![data.outputs[0].key_image.clone()],
    sent_height: 1_049,
    payment_id: "ff".repeat(8),
    ..Default::default()
  };
  let sent = SentTx { untold: true, ..sent };
  let given_up = SentTx {
    hash: hex_of(0xb2),
    tx_key: Zeroizing::new(hex_of(0x73)),
    destinations: vec![],
    amount: 5,
    failed: true,
    given_up_at: Some(99),
    refused: true,
    untold: false,
    inputs: vec![output(&keys, &hex_of(0xa5), 5, 13), output(&keys, &hex_of(0xa6), 6, 14)],
    server: Some([0x5e; 32]),
    key_per_destination: true,
    key_images: vec![hex_of(0x33)],
    ..sent.clone()
  };
  data.sent = [sent, given_up].map(|s| (s.hash.clone(), s)).into();
  data.rings.insert(data.outputs[0].key_image.clone(), (1..17).collect());
  data.attributes.insert("magic.keptPayments".into(), "[]".into());
  data.notes.insert(hex_of(0xa1), "rent".into());
  data.max_subaddress = 12;
  data.origin = Origin::Wallet2;
  data.legacy_files = vec![LegacyFile { name: "mywallet_node".into(), size: 3, hash: [4; 32] }];
  data.migration = Some(Migration {
    old_total: Some(140),
    old_txs: vec![(hex_of(0xa1), 1_000), (hex_of(0xb1), 0)],
    accepted: false,
    app_version: "2.4.0".into(),
    time: 1_000_000,
    unused_files: vec!["mywallet".into()],
    other_accounts: 6,
  });
  match mode {
    Mode::Node => {
      data.node.recent = [(1_098, hex_of(1), None), (1_099, hex_of(2), Some(400))].into();
      data.node.next_height = Some(1_100);
      data.node.next_ringct_index = Some(420);
      data.synced_height = 1_100;
    }
    Mode::Lws => {
      data.lws.start_height = Some(950);
      data.lws.scanned_height = 1_099;
      data.lws.blockchain_height = 1_101;
      data.synced_height = 1_100;
    }
  }
  (data, keys)
}

fn make(mode: Mode) -> (PathBuf, WalletData, AccountKeys) {
  let base = temp_path("oxide-files-test");
  let (data, keys) = full(mode);
  create(&base, PASSWORD, &data, &keys.public_spend_hex(), false).unwrap();
  (base, data, keys)
}

fn contents(data: &WalletData) -> (Vec<u8>, Vec<u8>, (Vec<u8>, Vec<u8>)) {
  let public = data.spend_public.as_deref().unwrap();
  (
    encode_keys(data, public).unwrap().to_vec(),
    encode_records(data, public).unwrap().to_vec(),
    encode_scan(data, public).unwrap(),
  )
}

fn change_a_byte(path: &Path) {
  let mut bytes = fs::read(path).unwrap();
  let at = bytes.len() / 2;
  bytes[at] ^= 1;
  fs::write(path, bytes).unwrap();
}

#[test]
fn everything_goes_in_and_comes_out() {
  for mode in [Mode::Node, Mode::Lws] {
    let (base, data, _) = make(mode);
    let (again, files, notes) = open(&base, PASSWORD, mode).unwrap();
    assert_eq!(contents(&again), contents(&data));
    assert_eq!((notes, files.saves), (vec![], 1));
    // And what is worked out from it is as it was.
    assert_eq!((again.balance(), again.not_sent()), (70, 20));
    assert_eq!((again.synced_height, again.max_subaddress), (1_100, 12));
    for (hash, tx) in &data.txs {
      let back = &again.txs[hash];
      assert_eq!(
        (back.received, back.spent, back.fee, back.height, back.timestamp, back.coinbase),
        (tx.received, tx.spent, tx.fee, tx.height, tx.timestamp, tx.coinbase)
      );
      assert_eq!((&back.payment_id, &back.subaddresses), (&tx.payment_id, &tx.subaddresses));
    }
    let locks = |d: &WalletData| d.outputs.iter().map(|o| o.unlock_height).collect::<Vec<_>>();
    assert_eq!(locks(&again)[..2], locks(&data)[..2]);
    assert!(again.sent[&hex_of(0xb2)].failed && !again.sent[&hex_of(0xb1)].failed);
    let (sent, back) = (&data.sent[&hex_of(0xb2)], &again.sent[&hex_of(0xb2)]);
    assert_eq!((back.refused, back.server), (true, sent.server));
    assert!(again.sent[&hex_of(0xb1)].untold && !back.untold);
    let kept = |s: &SentTx| -> Vec<_> {
      let field = |o: &OwnedOutput| (o.key_offset.clone(), o.mask.clone(), o.key_image.clone());
      s.inputs.iter().map(|o| (o.global_index, o.amount, o.height, field(o))).collect()
    };
    assert_eq!(kept(back), kept(sent));
    assert_eq!(again.migration, data.migration);
    assert_eq!(again.node.next_ringct_index, data.node.next_ringct_index);
    remove_wallet(&base);
  }
}

#[test]
fn each_mode_has_a_scan_of_its_own_and_shares_the_rest() {
  let (base, data, _) = make(Mode::Node);
  let (mut lws, mut files, notes) = open(&base, PASSWORD, Mode::Lws).unwrap();
  assert_eq!((notes, lws.outputs.len(), lws.txs.len()), (vec![], 0, 0));
  assert_eq!((lws.sent.len(), lws.max_subaddress, lws.restore_height), (2, 12, Some(900)));
  // A payment sent in one mode keeps its key in the other.
  lws.sent.get_mut(&hex_of(0xb1)).unwrap().fee = 3;
  files.save(&lws, data.spend_public.as_deref().unwrap(), Save::Everything).unwrap();
  let (node, ..) = open(&base, PASSWORD, Mode::Node).unwrap();
  assert_eq!((node.outputs.len(), node.sent[&hex_of(0xb1)].fee), (4, 3));
  remove_wallet(&base);
}

/// Without a password: what the names, sizes and headers tell, and no more.
/// And the scan, whose key an unattended run has, holds nothing that spends,
/// proves a payment or says whom it went to.
#[test]
fn a_scan_holds_no_spend_key_transaction_key_or_recipient() {
  for mode in [Mode::Node, Mode::Lws] {
    let (data, keys) = full(mode);
    let public = keys.public_spend_hex();
    let (body, position) = encode_scan(&data, &public).unwrap();
    let copy = data.background_projection(&public);
    let (copy_body, _) = encode_scan(&copy, &public).unwrap();
    for file in [body, position, copy_body] {
      let holds = |what: &[u8]| file.windows(what.len()).any(|w| w == what);
      assert!(!holds(keys.secret_spend_bytes().unwrap().as_ref()));
      assert!(!holds(&[0x71; 32]) && !holds(&[0x72; 32]) && !holds(b"PAYEE"));
    }
  }
}

#[test]
fn a_damaged_scan_is_made_again_and_nothing_else_is_lost() {
  for damage in [change_a_byte as fn(&Path), |path| fs::write(path, b"rubbish").unwrap()] {
    let (base, data, _) = make(Mode::Node);
    damage(&directory(&base).join("scan-node"));
    let (again, mut files, notes) = open(&base, PASSWORD, Mode::Node).unwrap();
    assert_eq!(notes, [Note::ScanLost]);
    assert_eq!(again.outputs.len(), 0);
    assert_eq!((again.node.next_height, again.synced_height), (Some(900), 900));
    assert_eq!(contents(&again).0, contents(&data).0);
    assert_eq!(contents(&again).1, contents(&data).1);
    // The next save makes it a wallet with nothing to say.
    files.save(&again, data.spend_public.as_deref().unwrap(), Save::Everything).unwrap();
    assert_eq!(open(&base, PASSWORD, Mode::Node).unwrap().2, []);
    remove_wallet(&base);
  }
}

#[test]
fn damaged_records_fall_back_to_the_ones_before_and_are_kept() {
  let (base, data, _) = make(Mode::Node);
  let public = data.spend_public.clone().unwrap();
  let dir = directory(&base);
  let (mut later, mut files, _) = open(&base, PASSWORD, Mode::Node).unwrap();
  later.notes.insert(hex_of(0xa2), "later".into());
  files.save(&later, &public, Save::Everything).unwrap();
  change_a_byte(&dir.join("records"));

  let (again, mut files, notes) = open(&base, PASSWORD, Mode::Node).unwrap();
  assert_eq!(notes, [Note::RecordsPrevious]);
  assert_eq!(contents(&again).1, contents(&data).1, "the save before the last");
  assert_eq!(again.outputs.len(), 4, "the scan is as it was");
  let kept = |dir: &Path| {
    fs::read_dir(dir)
      .unwrap()
      .filter(|e| e.as_ref().unwrap().file_name().to_string_lossy().contains(".damaged-"))
      .count()
  };
  assert_eq!(kept(&dir), 1);
  // Saved again, and both files are good.
  files.save(&again, &public, Save::Everything).unwrap();
  assert_eq!(open(&base, PASSWORD, Mode::Node).unwrap().2, []);
  remove_wallet(&base);
}

/// The keys are what the funds hang on, and they are fine: such a wallet opens.
#[test]
fn a_wallet_with_no_usable_records_still_opens() {
  let (base, data, _) = make(Mode::Node);
  let dir = directory(&base);
  // From its first moment a wallet has a copy to fall back to.
  change_a_byte(&dir.join("records"));
  assert_eq!(open(&base, PASSWORD, Mode::Node).unwrap().2, [Note::RecordsPrevious]);

  fs::write(dir.join("records"), b"").unwrap();
  change_a_byte(&dir.join("records.prev"));
  let (again, mut files, notes) = open(&base, PASSWORD, Mode::Node).unwrap();
  assert_eq!(notes, [Note::RecordsLost]);
  assert_eq!((again.sent.len(), again.outputs.len(), again.balance()), (0, 4, 70));
  files.save(&again, data.spend_public.as_deref().unwrap(), Save::Everything).unwrap();
  assert_eq!(open(&base, PASSWORD, Mode::Node).unwrap().2, []);
  remove_wallet(&base);
}

#[test]
fn what_a_newer_app_wrote_is_left_alone() {
  let (base, ..) = make(Mode::Node);
  let dir = directory(&base);
  for name in ["keys", "records", "scan-node"] {
    let good = fs::read(dir.join(name)).unwrap();
    let mut newer = good[..good.len() - 32].to_vec();
    newer[10] += 1;
    let sum = hash(&newer);
    newer.extend_from_slice(&sum);
    fs::write(dir.join(name), &newer).unwrap();
    let error = open(&base, PASSWORD, Mode::Node).err().unwrap();
    assert_eq!(error.kind, ErrorKind::Newer, "{name}");
    assert_eq!(fs::read(dir.join(name)).unwrap(), newer);
    fs::write(dir.join(name), good).unwrap();
  }
  assert_eq!(open(&base, PASSWORD, Mode::Node).unwrap().2, []);
  remove_wallet(&base);
}

#[test]
fn a_wrong_password_and_damaged_keys_are_told_apart_and_change_nothing() {
  let (base, ..) = make(Mode::Node);
  let path = directory(&base).join("keys");
  let kind = |password| open(&base, password, Mode::Node).err().map(|e| e.kind);
  assert_eq!(kind("not it"), Some(ErrorKind::WrongPassword));
  let good = fs::read(&path).unwrap();
  change_a_byte(&path);
  assert_eq!(kind(PASSWORD), Some(ErrorKind::Damaged));
  fs::remove_file(&path).unwrap();
  assert_eq!(kind(PASSWORD), Some(ErrorKind::Missing));
  fs::write(&path, good).unwrap();
  assert_eq!(kind(PASSWORD), None);
  remove_wallet(&base);
}

#[test]
fn a_new_password_rewrites_the_keys_file_alone() {
  let (base, data, _) = make(Mode::Node);
  let dir = directory(&base);
  let others = || ["records", "records.prev", "scan-node"].map(|n| fs::read(dir.join(n)).unwrap());
  let before = others();
  let (_, files, _) = open(&base, PASSWORD, Mode::Node).unwrap();
  files.set_password(&data, data.spend_public.as_deref().unwrap(), "new").unwrap();
  assert_eq!(others(), before);
  assert_eq!(
    (password_opens(&base, PASSWORD).unwrap(), password_opens(&base, "new").unwrap()),
    (false, true)
  );
  assert_eq!(contents(&open(&base, "new", Mode::Node).unwrap().0), contents(&data));
  remove_wallet(&base);
}

/// With the keys file gone, a Polyseed or a BIP39 phrase typed again opens the
/// records. 25 words do not, nor do they say what would.
#[test]
fn a_seed_that_gives_the_root_opens_the_records() {
  let polyseed = crate::seed::new_polyseed();
  let words = |given: &NewSeed| matches!(given.record, SeedRecord::Legacy { .. });
  let given: [&dyn Fn() -> NewSeed; 3] =
    [&|| NewSeed::polyseed(&polyseed), &|| NewSeed::bip39(Zeroizing::new([9; 32])), &|| {
      NewSeed::legacy("English")
    }];
  for seed in given {
    let base = temp_path("oxide-files-test");
    let (mut data, keys) = full(Mode::Node);
    let made = seed();
    (data.seed, data.root) = (made.record, Some(made.root));
    let public = keys.public_spend_hex();
    create(&base, PASSWORD, &data, &public, false).unwrap();
    fs::write(directory(&base).join("keys"), b"damaged").unwrap();

    // Only the spend key and the seed, as a restore has them.
    let typed = seed();
    let gives_none = words(&typed);
    let mut fresh =
      WalletData::new(1, Mode::Node, data.spend.clone(), data.view.clone(), typed.record, Some(0));
    fresh.root = Some(typed.root);
    let again = with_records_there(&base, fresh, &public).unwrap();
    assert_eq!(again.sent.len(), if gives_none { 0 } else { 2 });
    // Neither the spend key nor the view key is a way in.
    for key in [data.spend.as_ref().unwrap(), &data.view] {
      let mut root = Zeroizing::new([0; 32]);
      hex::decode_to_slice(key.as_str(), root.as_mut()).unwrap();
      let bytes = fs::read(directory(&base).join("records")).unwrap();
      assert!(unseal(Kind::Records, &With::Root(&root), &bytes).is_err());
    }
    remove_wallet(&base);
  }
}

/// One BIP39 phrase could give two wallets, and both the same root.
#[test]
fn records_of_another_wallet_with_the_same_root_are_not_taken() {
  let (base, data, _) = make(Mode::Node);
  let (mut other, keys) = full(Mode::Node);
  (other.root, other.sent) = (data.root.clone(), Default::default());
  let public = keys.public_spend_hex();
  assert!(with_records_there(&base, other.clone(), &public).unwrap().sent.is_empty());

  // Nor when they are put where the wallet's own were.
  let records = fs::read(directory(&base).join("records")).unwrap();
  let theirs = temp_path("oxide-files-test");
  create(&theirs, PASSWORD, &other, &public, false).unwrap();
  fs::write(directory(&theirs).join("records"), &records).unwrap();
  let _ = fs::remove_file(directory(&theirs).join("records.prev"));
  let (opened, _, notes) = open(&theirs, PASSWORD, Mode::Node).unwrap();
  assert!(opened.sent.is_empty() && notes.contains(&Note::RecordsLost));
  remove_wallet(&base);
  remove_wallet(&theirs);
}

#[test]
fn entries_a_newer_app_added_survive_a_save() {
  let (mut data, _) = full(Mode::Node);
  // 99 => "later", in the keys, the records and one send.
  let later = vec![(99, vec![0x65, b'l', b'a', b't', b'e', b'r'])];
  data.unknown_keys = later.clone();
  data.unknown_records = later.clone();
  data.sent.get_mut(&hex_of(0xb1)).unwrap().unknown = later.clone();
  let base = temp_path("oxide-files-test");
  let public = data.spend_public.clone().unwrap();
  create(&base, PASSWORD, &data, &public, false).unwrap();
  let (mut again, mut files, _) = open(&base, PASSWORD, Mode::Node).unwrap();
  again.max_subaddress = 13;
  files.save(&again, &public, Save::Everything).unwrap();
  files.set_password(&again, &public, "new").unwrap();
  let (last, ..) = open(&base, "new", Mode::Node).unwrap();
  assert_eq!(last.unknown_keys, later);
  assert_eq!(last.unknown_records, later);
  assert_eq!(last.sent[&hex_of(0xb1)].unknown, later);
  remove_wallet(&base);
}

/// An earlier version does not know that a send was refused: it keeps the word
/// for it ([`Unknown`]), and what it makes of the send meanwhile stands.
#[test]
fn a_refused_send_an_earlier_version_found_mined_is_no_longer_refused() {
  let (mut data, _) = full(Mode::Node);
  let sent = data.sent.get_mut(&hex_of(0xb2)).unwrap();
  (sent.given_up_at, sent.mined_at) = (None, Some(1_060));
  let mut again = data.clone();
  let public = data.spend_public.clone().unwrap();
  let records = encode_records(&data, &public).unwrap();
  decode_records(&with_saves(&data, 1, &records), &mut again, &public).unwrap();
  let back = &again.sent[&hex_of(0xb2)];
  assert_eq!((back.refused, back.failed, back.mined_at), (false, false, Some(1_060)));
}

#[test]
fn a_save_writes_what_changed_and_leaves_mere_progress_for_later() {
  let (base, ..) = make(Mode::Node);
  let dir = directory(&base);
  let (mut data, mut files, _) = open(&base, PASSWORD, Mode::Node).unwrap();
  let public = data.spend_public.clone().unwrap();
  let on_disk = || ["records", "scan-node"].map(|n| fs::read(dir.join(n)).unwrap());
  let start = on_disk();
  files.save(&data, &public, Save::Everything).unwrap();
  assert_eq!(on_disk(), start, "nothing changed");

  (data.node.next_height, data.synced_height) = (Some(1_101), 1_101);
  files.save(&data, &public, Save::Routine).unwrap();
  files.save(&data, &public, Save::Behind).unwrap();
  assert_eq!(on_disk(), start, "one block further");
  files.save(&data, &public, Save::Everything).unwrap();
  let further = on_disk();
  assert_eq!(further[0], start[0]);
  assert_ne!(further[1], start[1]);

  // Something found is written at once, and a note does not touch the scan.
  data.outputs[1].spent = Some(SpentBy { tx: hex_of(0xb3), height: Some(1_100) });
  files.save(&data, &public, Save::Routine).unwrap();
  let found = on_disk();
  assert_ne!(found[1], further[1]);
  data.notes.insert(hex_of(0xa2), "n".into());
  files.save(&data, &public, Save::Routine).unwrap();
  let noted = on_disk();
  assert_ne!(noted[0], found[0]);
  assert_eq!(noted[1], found[1]);
  assert_eq!(open(&base, PASSWORD, Mode::Node).unwrap().0.synced_height, 1_101);
  remove_wallet(&base);
}

/// Do `work` on a wallet made by `setup`, cut short one step later each time,
/// checking what is left after each. How many steps there were.
fn at_every_step(
  setup: impl Fn(&Path),
  work: impl Fn(&Path) -> Result<()>,
  check: impl Fn(&Path, usize, bool),
) -> usize {
  let mut steps = 0;
  loop {
    let base = temp_path("oxide-files-cut");
    setup(&base);
    let (result, finished) = cut::after(steps, || work(&base));
    assert_eq!(result.is_ok(), finished, "step {steps}: {result:?}");
    check(&base, steps, finished);
    remove_wallet(&base);
    if finished {
      return steps;
    }
    steps += 1;
  }
}

#[test]
fn a_wallet_is_made_whole_or_not_at_all() {
  let (data, _) = full(Mode::Node);
  let public = data.spend_public.clone().unwrap();
  let make = |base: &Path| create(base, PASSWORD, &data, &public, false).map(|_| ());
  let earlier = |base: &Path| fs::write(beside(base, "_node.keys"), b"an earlier app's").unwrap();
  let steps = at_every_step(earlier, make, |base, step, _| {
    // The earlier app's file is as it was, whatever happened.
    assert_eq!(fs::read(beside(base, "_node.keys")).unwrap(), b"an earlier app's");
    match probe(base).unwrap() {
      Found::Legacy => {
        assert!(!directory(base).exists(), "step {step}");
        // And the next try is not in the way of what was left.
        make(base).unwrap();
      }
      Found::Current => {}
      Found::Nothing => panic!("step {step}: the user would be told there is no wallet"),
    }
    let (again, _, notes) = open(base, PASSWORD, Mode::Node).unwrap();
    assert_eq!((contents(&again), notes), (contents(&data), vec![]), "step {step}");
  });
  assert!(steps > 10, "{steps}");

  // One that is there is not made again.
  let base = temp_path("oxide-files-test");
  make(&base).unwrap();
  assert_eq!(make(&base).unwrap_err().kind, ErrorKind::Exists);
  remove_wallet(&base);
}

#[test]
fn a_replacement_cut_short_leaves_the_old_wallet_or_the_new() {
  let ((old, _), (new, _)) = (full(Mode::Node), full(Mode::Node));
  let make = |base: &Path, data: &WalletData, password: &str, replace| {
    create(base, password, data, data.spend_public.as_deref().unwrap(), replace).map(|_| ())
  };
  let mut seen = std::cell::Cell::new((0, 0));
  at_every_step(
    |base| make(base, &old, "old", false).unwrap(),
    |base| make(base, &new, "new", true),
    |base, step, finished| {
      assert_eq!(probe(base).unwrap(), Found::Current, "step {step}");
      let (as_old, as_new) = (open(base, "old", Mode::Node), open(base, "new", Mode::Node));
      let (mut olds, mut news) = seen.get();
      match (as_old, as_new) {
        (Ok((data, ..)), Err(_)) if !finished => {
          assert!(contents(&data) == contents(&old));
          olds += 1;
        }
        (Err(_), Ok((data, ..))) => {
          assert!(contents(&data) == contents(&new));
          news += 1;
        }
        _ => panic!("step {step}: neither, or the old one after all"),
      }
      seen.set((olds, news));
      assert!(!replaced(base).exists());
    },
  );
  let (olds, news) = *seen.get_mut();
  assert!(olds > 10 && news >= 1, "{olds} {news}");
}

#[test]
fn a_delete_cut_short_never_brings_the_earlier_files_back() {
  let (data, _) = full(Mode::Node);
  let public = data.spend_public.clone().unwrap();
  let legacy = ["", ".new", "_node", "_node.keys", "_node.address.txt", "_node.background.keys"];
  let setup = |base: &Path| {
    create(base, PASSWORD, &data, &public, false).unwrap();
    for name in legacy {
      fs::write(beside(base, name), b"earlier").unwrap();
    }
    fs::create_dir(beside(base, ".mox.aside-5")).unwrap();
  };
  let steps = at_every_step(setup, delete, |base, step, finished| {
    // The wallet still opens, or there is none; never only the earlier files.
    match probe(base).unwrap() {
      Found::Current => assert!(open(base, PASSWORD, Mode::Node).is_ok(), "step {step}"),
      Found::Legacy => panic!("step {step}"),
      Found::Nothing => {}
    }
    delete(base).unwrap();
    assert_eq!(probe(base).unwrap(), Found::Nothing);
    if finished {
      let name = base.file_name().unwrap().to_string_lossy().into_owned();
      let left = fs::read_dir(base.parent().unwrap())
        .unwrap()
        .filter(|e| e.as_ref().unwrap().file_name().to_string_lossy().starts_with(&name))
        .count();
      assert_eq!(left, 0);
    }
  });
  assert!(steps >= legacy.len() + 2, "{steps}");
}

#[test]
fn a_wallet_is_found_by_the_names_of_its_files() {
  for name in ["", ".new", ".new.unopened", "_node", "_node.keys", "_node.new", "_node.keys.new"] {
    let base = temp_path("oxide-files-test");
    assert_eq!(probe(&base).unwrap(), Found::Nothing);
    fs::write(beside(&base, name), b"").unwrap();
    assert_eq!(probe(&base).unwrap(), Found::Legacy, "{name}");
    remove_wallet(&base);
  }
  // What went with a wallet is none by itself, and nor is one half made.
  let base = temp_path("oxide-files-test");
  fs::write(beside(&base, "_node.background.keys"), b"").unwrap();
  fs::create_dir(staging(&base)).unwrap();
  assert_eq!(probe(&base).unwrap(), Found::Nothing);
  // The old one of a replacement cut short is.
  fs::create_dir(replaced(&base)).unwrap();
  assert_eq!(probe(&base).unwrap(), Found::Current);
  remove_wallet(&base);
}

#[test]
fn a_wallet_set_aside_is_out_of_the_way_and_whole() {
  let (base, data, _) = make(Mode::Node);
  set_aside(&base).unwrap();
  assert_eq!(probe(&base).unwrap(), Found::Nothing);
  let aside = set_aside_dirs(&base).unwrap();
  assert_eq!(aside.len(), 1);
  let (again, ..) = open_directory(&aside[0], PASSWORD, Mode::Node).unwrap();
  assert_eq!(contents(&again), contents(&data));
  // A second one does not take its place, and none is no error.
  create(&base, PASSWORD, &data, data.spend_public.as_deref().unwrap(), false).unwrap();
  set_aside(&base).unwrap();
  set_aside(&base).unwrap();
  assert_eq!(set_aside_dirs(&base).unwrap().len(), 2);
  remove_wallet(&base);
}

#[test]
fn earlier_files_go_only_as_they_were_when_read() {
  let (base, ..) = make(Mode::Node);
  let path = |name: &str| beside(&base, name);
  let named = |name: &str| path(name).file_name().unwrap().to_string_lossy().into_owned();
  let write = |name: &str, bytes: &[u8]| fs::write(path(name), bytes).unwrap();
  write("_node", b"cache");
  write("_node.keys", b"keys");
  write("_node.address.txt", b"address");
  write("", b"another wallet's");
  let read_then = [("_node", b"cache".as_slice()), ("_node.keys", b"keys")]
    .map(|(n, b)| fingerprint(&path(n), b));
  let unused = [named("")];

  // Used again by the earlier app since: it holds something not seen here.
  write("_node", b"cache, later");
  assert!(!delete_legacy(&base, &read_then, &unused).unwrap());
  assert!(path("_node").exists() && path("_node.keys").exists());
  write("_node", b"cache");
  assert!(delete_legacy(&base, &read_then, &unused).unwrap());
  assert!(!path("_node").exists() && !path("_node.keys").exists());
  assert!(!path("_node.address.txt").exists());
  assert!(path("").exists(), "one that was not used is left");
  remove_wallet(&base);
}

#[test]
fn the_background_copy_opens_with_its_own_key_alone() {
  let (base, data, keys) = make(Mode::Node);
  let public = keys.public_spend_hex();
  let (_, mut files, _) = open(&base, PASSWORD, Mode::Node).unwrap();
  files.set_background(&data, &public, true).unwrap();
  let key = *files.background.as_ref().unwrap().secret();
  let (copy, _) = open_background(&base, &key).unwrap();
  assert!(copy.is_background && copy.spend.is_none() && copy.sent.is_empty());
  assert_eq!((copy.outputs.len(), copy.balance()), (4, 70));
  assert_eq!(copy.max_subaddress, 12, "it covers what the wallet handed out");
  assert_eq!(copy.background_base, Some((1_099, hex_of(2))));
  let error = open_background(&base, &[7; 32]).err().unwrap();
  assert_eq!(error.kind, ErrorKind::Damaged);
  // The wallet finds it again by itself, and knows its key.
  let (_, files, _) = open(&base, PASSWORD, Mode::Node).unwrap();
  assert_eq!(files.background.as_ref().unwrap().secret(), &key);
  assert!(read_background(&files).is_some());

  // What it cannot tell yet comes back as it was.
  let mut seen = copy.clone();
  seen.outputs[1].key_image.clear();
  seen.outputs[1].spend_candidates.push(SpendCandidate {
    key_image: hex_of(0x44),
    tx: hex_of(0xb9),
    height: 1_120,
    timestamp: 5,
    fee: 6,
  });
  seen.background_rescanned_from = Some(1_090);
  save_unattended(&base, files.background.as_ref().unwrap(), &seen).unwrap();
  let (again, _) = open_background(&base, &key).unwrap();
  let candidate = &again.outputs[1].spend_candidates[0];
  assert_eq!((candidate.height, candidate.timestamp, candidate.fee), (1_120, 5, 6));
  assert_eq!((&candidate.tx, &candidate.key_image), (&hex_of(0xb9), &hex_of(0x44)));
  assert_eq!(again.background_rescanned_from, Some(1_090));
  remove_wallet(&base);
}

/// Contents that decrypt are ours or a newer app's, but a mistake there must
/// not take the app down.
#[test]
fn contents_that_make_no_sense_are_damage_and_never_a_panic() {
  use rand_core::{OsRng, RngCore as _};
  let (data, keys) = full(Mode::Node);
  let public = keys.public_spend_hex();
  let (keys_file, records, (body, position)) = contents(&data);
  let records = with_saves(&data, 1, &records).to_vec();
  let scan = joined(&data, &body, &position);
  let mut refused = 0;
  for i in 0..60_000 {
    let which = i % 3;
    let mut bytes = [&keys_file, &records, &scan][which].clone();
    let random = |below: usize| (OsRng.next_u32() as usize) % below;
    for _ in 0..=random(3) {
      let at = random(bytes.len());
      match random(3) {
        0 => bytes[at] ^= 1 << random(8),
        1 => bytes[at] = OsRng.next_u32() as u8,
        _ => bytes.truncate(at.max(1)),
      }
    }
    let mut into = data.clone();
    let result = match which {
      0 => decode_keys(&bytes, Mode::Node).map(|_| ()),
      1 => decode_records(&bytes, &mut into, &public).map(|_| ()),
      _ => decode_scan(&bytes, &mut into, &public),
    };
    match result {
      Ok(()) => {
        let _ = (into.balance(), into.not_sent());
      }
      Err(Fail::Damaged(_)) => refused += 1,
      Err(e) => panic!("{e:?}"),
    }
  }
  assert!(refused > 10_000, "{refused}");
}
