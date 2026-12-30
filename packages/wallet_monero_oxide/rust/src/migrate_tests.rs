//! Taking over wallets written the way wallet2 and LWSF write them
//! (`legacy::tests` writes them; none is anyone's).

use super::*;
use crate::{
  file::cut,
  files::Found as There,
  legacy::tests::{lwsf_file, lwsf_wallet, wallet2_wallet, PASSWORD},
  state::SeedRecord,
  test_support::{remove_wallet, temp_path},
  wallet::{NewWallet, Wallet},
};

struct Setup {
  base: PathBuf,
  node: Legacy,
  lws: Legacy,
}

impl Setup {
  /// The files of both modes, of two different wallets, or (`same`) one.
  fn new() -> Self {
    let base = temp_path("oxide-migrate-test");
    let (node, keys_file, cache_file) = wallet2_wallet(2);
    std::fs::write(beside(&base, "_node.keys"), keys_file.file(&node)).unwrap();
    std::fs::write(beside(&base, "_node"), cache_file.file(&node)).unwrap();
    let lws = lwsf_wallet();
    Self { base, node, lws }
  }

  fn with_lws(self) -> Self {
    std::fs::write(&self.base, lwsf_file(&self.lws)).unwrap();
    self
  }

  fn request(&self, mode: Mode) -> Request {
    Request {
      path: self.base.clone(),
      password: Zeroizing::new(PASSWORD.to_owned()),
      network: 0,
      mode,
      seed: None,
      known: Known { app_version: "2.4.0".into(), ..Default::default() },
    }
  }

  fn open(&self, mode: Mode) -> Box<Wallet> {
    Wallet::open(self.base.clone(), PASSWORD, 0, mode).unwrap()
  }

  /// Every earlier file there is, as it is now.
  fn earlier(&self) -> Vec<(PathBuf, Vec<u8>)> {
    files::legacy_files(&self.base)
      .into_iter()
      .map(|path| (path.clone(), std::fs::read(path).unwrap()))
      .collect()
  }

  fn name(&self, suffix: &str) -> String {
    name_of(&beside(&self.base, suffix))
  }
}

impl Drop for Setup {
  fn drop(&mut self) {
    remove_wallet(&self.base);
  }
}

fn address(wallet: &Wallet) -> String {
  wallet.keys.public_spend_hex()
}

/// What the earlier app would have shown for wallet2's file: account 0, with
/// the outputs this wallet does not send.
fn total(legacy: &Legacy) -> u64 {
  let Some(Ok(scan)) = &legacy.scan else { panic!("no scan") };
  let unspent = scan.outputs.iter().filter(|o| o.account == 0 && o.spent.is_none());
  let pending = legacy.sends.iter().filter(|s| s.mined.is_none() && !s.failed);
  unspent.map(|o| o.amount).sum::<u64>() + pending.map(|s| s.change).sum::<u64>()
}

#[test]
fn a_node_wallet_comes_over_whole_and_its_files_stay_as_they_were() {
  let s = Setup::new();
  let before = s.earlier();
  let report = migrate(&s.request(Mode::Node)).unwrap();
  assert_eq!(s.earlier(), before);
  let Some(Ok(scan)) = &s.node.scan else { panic!("no scan") };
  assert!(report.scan_used);
  assert_eq!(report.new_total, Some(total(&s.node)));
  assert_eq!((report.matched, report.unused_files.len()), (None, 0), "nothing to compare with");

  let w = s.open(Mode::Node);
  assert_eq!(address(&w), hex::encode(s.node.spend_public));
  assert_eq!(w.data.synced_height, scan.next_height);
  assert_eq!(w.data.balance() + w.data.not_sent(), total(&s.node));
  // Of account 0, every output; each kind as what it is.
  let mine: Vec<_> = scan.outputs.iter().filter(|o| o.account == 0).collect();
  assert_eq!(w.data.outputs.len(), mine.len());
  for (ours, theirs) in w.data.outputs.iter().zip(&mine) {
    assert_eq!(ours.key_image, hex::encode(theirs.key_image));
    assert_eq!((ours.amount, ours.height), (theirs.amount, Some(theirs.height)));
    assert_eq!(ours.kind == OutputKind::Old, !theirs.ringct);
  }
  let elsewhere = scan.outputs.iter().filter(|o| o.account != 0 && o.spent.is_none());
  let elsewhere: u64 = elsewhere.map(|o| o.amount).sum();
  assert!(elsewhere > 0 && report.other_accounts == elsewhere);

  // What no scan would find again.
  for send in &s.node.sends {
    let ours = &w.data.sent[&hex::encode(send.tx)];
    assert_eq!(ours.destinations, send.destinations);
    assert_eq!((ours.fee, ours.mined_at, ours.failed), (send.fee, send.mined, send.failed));
    let (TxKeys::Shared(keys) | TxKeys::PerDestination(keys)) = &send.tx_keys;
    let keys: String = keys.iter().map(|k| hex::encode(k.as_ref())).collect();
    assert_eq!(*ours.tx_key, keys);
    for (image, ring) in &send.rings {
      assert_eq!(w.data.rings[&hex::encode(image)].len(), ring.len());
    }
  }
  for (tx, note) in &s.node.notes {
    assert_eq!(&w.data.notes[&hex::encode(tx)], note);
  }
  assert_eq!(w.data.attributes, s.node.attributes);
  assert_eq!(w.data.max_subaddress, s.node.highest_subaddress);
  // The seed reads back in its own language.
  let phrase = w.polyseed("").unwrap();
  let seed = crate::seed::decode_polyseed(&phrase, "").unwrap();
  assert_eq!(seed.key().as_ref(), crate::seed::polyseed_key_64(&seed)[..32].as_ref());
  assert_eq!(
    AccountKeys::from_spend_bytes(seed.key(), w.keys.network()).unwrap().public_spend_hex(),
    address(&w)
  );
  // A payment from before is shown as made, not as failed or waiting.
  let history = w.history(false);
  let failed = history.as_array().unwrap().iter().filter(|t| t["isFailed"] == true).count();
  assert_eq!(failed, s.node.sends.iter().filter(|send| send.failed).count());
}

/// One that wallet2 found by scanning (each one from before a restore) has no
/// recipients in its files, so the record says nothing of the amount. Nor does
/// what the app hands over of it, which can be no more than its key.
#[test]
fn what_the_record_of_a_send_does_not_say_it_paid_the_chain_shows() {
  // What the app hands over: nothing, its key, or whom it paid as well.
  for (handed_over, said) in [(false, None), (true, None), (true, Some(77))] {
    let s = Setup::new();
    let without = |x: &&legacy::Send| x.mined.is_some() && x.destinations.is_empty();
    let hash = hex::encode(s.node.sends.iter().find(without).unwrap().tx);
    let mut request = s.request(Mode::Node);
    if handed_over {
      request.known.sends.push(KnownSend {
        hash: hash.clone(),
        tx_key: Zeroizing::new("5a".repeat(32)),
        destinations: said.map(|amount| ("PAYEE".into(), amount)).into_iter().collect(),
        fee: 0,
        timestamp: 6,
      });
    }
    assert!(migrate(&request).unwrap().scan_used);
    let w = s.open(Mode::Node);
    let tx = &w.data.txs[&hash];
    let left = tx.spent - tx.received - tx.fee;
    assert!(left > 0);
    let history = w.history(false);
    let shown = history.as_array().unwrap().iter().find(|t| t["hash"] == hash.as_str()).unwrap();
    assert_eq!(shown["amount"], said.unwrap_or(left).to_string(), "{said:?}");
  }
}

#[test]
fn a_light_wallet_comes_over_without_a_scan() {
  let s = Setup::new().with_lws();
  std::fs::remove_file(beside(&s.base, "_node.keys")).unwrap();
  std::fs::remove_file(beside(&s.base, "_node")).unwrap();
  let report = migrate(&s.request(Mode::Lws)).unwrap();
  assert_eq!((report.scan_used, report.new_total, report.matched), (false, None, None));
  let w = s.open(Mode::Lws);
  assert_eq!(address(&w), hex::encode(s.lws.spend_public));
  assert_eq!(
    (w.data.outputs.len(), w.data.sent.len()),
    (0, s.lws.sends.len() + s.lws.other_tx_keys.len())
  );
  assert_eq!(w.data.attributes, s.lws.attributes);
  // Nothing sent before shows as failed or waiting while the server is asked.
  let waiting = s.lws.sends.iter().filter(|send| send.mined.is_none()).count();
  assert_eq!(w.history(false).as_array().unwrap().len(), waiting);
}

/// Left by a wallet deleted or replaced in the other mode long ago, say.
#[test]
fn the_wallet_is_the_one_the_app_had_open_whatever_lies_beside_it() {
  for mode in [Mode::Node, Mode::Lws] {
    let s = Setup::new().with_lws();
    let report = migrate(&s.request(mode)).unwrap();
    let (wallet, unused) = match mode {
      Mode::Node => (&s.node, vec![s.name("")]),
      Mode::Lws => (&s.lws, vec![s.name("_node.keys"), s.name("_node")]),
    };
    let mut named = report.unused_files.clone();
    named.sort();
    let mut expected = unused;
    expected.sort();
    assert_eq!(named, expected);
    assert_eq!(address(&s.open(mode)), hex::encode(wallet.spend_public));
  }
}

#[test]
fn if_the_file_the_app_had_open_will_not_do_the_other_is_taken() {
  let s = Setup::new().with_lws();
  std::fs::write(&s.base, b"cut short").unwrap();
  let report = migrate(&s.request(Mode::Lws)).unwrap();
  assert_eq!(report.unused_files, [s.name("")]);
  let w = s.open(Mode::Lws);
  assert_eq!(address(&w), hex::encode(s.node.spend_public));
  assert_eq!(w.data.sent.len(), s.node.sends.len() + s.node.other_tx_keys.len());
}

fn seed_of(legacy: &Legacy, restore_height: Option<u64>) -> StoredSeed {
  let stored = legacy.polyseed.as_ref().unwrap();
  let phrase =
    seed::polyseed_phrase(&seed::polyseed_from_storage(stored, &legacy.language).unwrap());
  StoredSeed { kind: StoredKind::Polyseed, phrase, bip39_root: None, restore_height }
}

#[test]
fn refusing_changes_nothing() {
  let s = Setup::new();
  let before = s.earlier();
  let mut wrong = s.request(Mode::Node);
  wrong.password = Zeroizing::new("not it".into());
  assert_eq!(migrate(&wrong).unwrap_err().kind, ErrorKind::LegacyUnreadable);
  let mut another = s.request(Mode::Node);
  another.seed = Some(seed_of(&s.lws, None));
  assert_eq!(migrate(&another).unwrap_err().kind, ErrorKind::Mismatch);
  assert_eq!((files::probe(&s.base).unwrap(), s.earlier()), (There::Legacy, before));

  migrate(&s.request(Mode::Node)).unwrap();
  assert_eq!(migrate(&s.request(Mode::Node)).unwrap_err().kind, ErrorKind::Exists);
}

#[test]
fn with_no_file_that_opens_the_stored_seed_makes_the_wallet() {
  let s = Setup::new();
  let paid = &s.node.sends[1];
  let mut request = s.request(Mode::Node);
  std::fs::write(beside(&s.base, "_node.keys"), b"damaged").unwrap();
  request.seed = Some(seed_of(&s.node, Some(1_234)));
  let hash = hex::encode(paid.tx);
  request.known.old_txs = vec![(hash.clone(), paid.mined.unwrap()), ("no hash".into(), 1)];
  let send = |hash: &str| KnownSend {
    hash: hash.into(),
    tx_key: Zeroizing::new("5a".repeat(32)),
    destinations: paid.destinations.clone(),
    fee: 5,
    timestamp: 6,
  };
  request.known.sends = vec![send(&hash), send("no hash")];
  let report = migrate(&request).unwrap();
  assert_eq!(report.unused_files, [s.name("_node.keys"), s.name("_node")]);
  let w = s.open(Mode::Node);
  assert_eq!(address(&w), hex::encode(s.node.spend_public));
  assert_eq!((w.data.restore_height, w.data.sent.len()), (Some(1_234), 1));
  // What the app itself knew of its payments.
  let ours = &w.data.sent[&hash];
  assert_eq!((&ours.destinations, ours.mined_at), (&paid.destinations, paid.mined));
  assert_eq!(*ours.tx_key, "5a".repeat(32));
  assert_eq!(w.history(false).as_array().unwrap().len(), 0, "until the scan finds it");
}

/// The words are the app's to keep: the wallet records only what it derived.
#[test]
fn a_bip39_wallets_files_hang_on_the_root_the_app_gives() {
  let s = Setup::new();
  let words = {
    let spend = s.node.spend.clone();
    seed::legacy_phrase(spend, "English", "").unwrap()
  };
  let mut request = s.request(Mode::Node);
  let root = Zeroizing::new([7u8; 32]);
  request.seed = Some(StoredSeed {
    kind: StoredKind::Bip39,
    phrase: words,
    bip39_root: Some(root.clone()),
    restore_height: None,
  });
  migrate(&request).unwrap();
  let w = s.open(Mode::Node);
  assert!(matches!(&w.data.seed, SeedRecord::Bip39));
  assert_eq!(**crate::contents::root(&w.data).unwrap(), *root);
  assert!(w.polyseed("").unwrap().is_empty());
}

/// The earlier files say the same as the stored phrase, if that is gone.
#[test]
fn a_polyseed_wallets_files_hang_on_its_phrase() {
  let s = Setup::new();
  let stored = s.node.polyseed.as_ref().unwrap();
  let seed = seed::polyseed_from_storage(stored, &s.node.language).unwrap();
  for kept in [None, Some(seed_of(&s.node, None))] {
    let mut request = s.request(Mode::Node);
    request.seed = kept;
    migrate(&request).unwrap();
    let w = s.open(Mode::Node);
    assert_eq!(*crate::contents::root(&w.data).unwrap(), seed::polyseed_files_root(&seed));
    drop(w);
    std::fs::remove_dir_all(files::directory(&s.base)).unwrap();
  }
}

#[test]
fn a_25_word_wallets_files_hang_on_a_root_of_their_own() {
  let mut roots = vec![];
  let s = Setup::new();
  for _ in 0..2 {
    let mut request = s.request(Mode::Node);
    request.seed = Some(StoredSeed {
      kind: StoredKind::Legacy,
      phrase: seed::legacy_phrase(s.node.spend.clone(), "English", "").unwrap(),
      bip39_root: None,
      restore_height: None,
    });
    migrate(&request).unwrap();
    let w = s.open(Mode::Node);
    assert!(matches!(&w.data.seed, SeedRecord::Legacy { .. }));
    assert!(!w.data.sent.is_empty());
    roots.push(**crate::contents::root(&w.data).unwrap());
    drop(w);
    std::fs::remove_dir_all(files::directory(&s.base)).unwrap();
  }
  assert_ne!(roots[0], roots[1]);
  assert!(!roots.contains(&*s.node.spend) && !roots.contains(&*s.node.view));
}

#[test]
fn the_restore_height_is_the_lowest_recorded_and_zero_only_from_the_seed() {
  let recorded = |s: &Setup| s.node.restore_height.unwrap();
  for (settings, stored, expected) in [
    (None, None, None),
    (Some(0), None, None),
    (Some(77), None, Some(77)),
    (Some(77), Some(50), Some(50)),
    (Some(77), Some(0), Some(0)),
    (Some(u64::MAX), None, None),
  ] {
    let s = Setup::new();
    let mut request = s.request(Mode::Node);
    request.known.restore_height = settings;
    request.seed = stored.map(|height| seed_of(&s.node, Some(height)));
    migrate(&request).unwrap();
    let expected = expected.unwrap_or(recorded(&s));
    assert_eq!(s.open(Mode::Node).data.restore_height, Some(expected), "{settings:?} {stored:?}");
  }
}

#[test]
fn a_scan_is_taken_over_only_if_it_adds_up_to_what_was_shown() {
  let shown = |s: &Setup| {
    let Some(Ok(scan)) = &s.node.scan else { panic!("no scan") };
    scan.txs.iter().map(|tx| (hex::encode(tx.tx), tx.height)).collect::<Vec<_>>()
  };
  for (off_by, used) in [(0, true), (1, false)] {
    let s = Setup::new();
    let mut request = s.request(Mode::Node);
    request.known.old_total = Some(total(&s.node) + off_by);
    request.known.old_txs = shown(&s);
    let report = migrate(&request).unwrap();
    assert_eq!((report.scan_used, report.matched), (used, used.then_some(true)));
    let w = s.open(Mode::Node);
    assert_eq!(w.data.outputs.is_empty(), !used);
    // Either way, what a scan does not find is there.
    assert_eq!(w.data.sent.len(), s.node.sends.len() + s.node.other_tx_keys.len());
    assert_eq!(w.data.migration.as_ref().unwrap().old_total, request.known.old_total);
    if !used {
      assert_eq!(w.data.node.next_height, s.node.restore_height);
    }
  }
}

#[test]
fn a_damaged_cache_costs_a_scan_and_not_the_wallet() {
  let s = Setup::new();
  std::fs::write(beside(&s.base, "_node"), b"damaged").unwrap();
  let report = migrate(&s.request(Mode::Node)).unwrap();
  assert!(!report.scan_used);
  assert_eq!(address(&s.open(Mode::Node)), hex::encode(s.node.spend_public));
}

#[test]
fn cut_short_anywhere_there_is_the_earlier_wallet_or_a_whole_new_one() {
  let mut steps = 0;
  loop {
    let s = Setup::new();
    let before = s.earlier();
    let (result, finished) = cut::after(steps, || migrate(&s.request(Mode::Node)));
    assert_eq!(result.is_ok(), finished, "step {steps}");
    assert_eq!(s.earlier(), before, "step {steps}");
    if files::probe(&s.base).unwrap() == There::Legacy {
      migrate(&s.request(Mode::Node)).unwrap();
    }
    let w = s.open(Mode::Node);
    assert_eq!(w.data.balance() + w.data.not_sent(), total(&s.node), "step {steps}");
    assert!(w.notes.is_empty());
    if finished {
      break;
    }
    steps += 1;
  }
  assert!(steps > 8, "{steps}");
}

/// The apps stored the words as typed, in lower case, which wallet2 took.
#[test]
fn a_german_phrase_stored_in_lower_case_moves_over() {
  let s = Setup::new();
  let phrase = seed::legacy_phrase(s.node.spend.clone(), "German", "").unwrap();
  let stored = |phrase: String| StoredSeed {
    kind: StoredKind::Legacy,
    phrase: Zeroizing::new(phrase),
    bip39_root: None,
    restore_height: Some(5),
  };
  let mut request = s.request(Mode::Node);
  request.seed = Some(stored(phrase.to_lowercase()));
  migrate(&request).unwrap();
  let w = s.open(Mode::Node);
  assert_eq!(address(&w), hex::encode(s.node.spend_public));
  // Shown as the list spells it.
  assert_eq!(w.legacy_seed("").unwrap(), phrase);
}

/// Files that open with the wallet's password have its keys, whatever the
/// stored phrase is. With no such file it is all there is.
#[test]
fn a_stored_phrase_that_cannot_be_read_does_not_keep_files_that_open_from_moving() {
  let s = Setup::new();
  let mut request = s.request(Mode::Node);
  request.seed = Some(StoredSeed {
    kind: StoredKind::Legacy,
    phrase: Zeroizing::new(["no"; 25].join(" ")),
    bip39_root: None,
    restore_height: None,
  });
  std::fs::rename(beside(&s.base, "_node.keys"), beside(&s.base, "_kept")).unwrap();
  assert!(migrate(&request).is_err());
  std::fs::rename(beside(&s.base, "_kept"), beside(&s.base, "_node.keys")).unwrap();
  migrate(&request).unwrap();
  assert_eq!(address(&s.open(Mode::Node)), hex::encode(s.node.spend_public));
}

/// Rows an earlier version cached, among them the smallest and the largest
/// number for a time LWSF did not have.
#[test]
fn a_row_of_the_cache_that_makes_no_sense_costs_that_row() {
  let s = Setup::new();
  let send = |digits: &str, timestamp: Value| {
    serde_json::json!({
      "hash": digits.repeat(32), "tx_key": "", "destinations": [["4", "3"], ["4", null], 7],
      "fee": "1", "timestamp": timestamp,
    })
  };
  let sends = [
    send("c0", i64::MIN.into()),
    send("c1", i64::MAX.into()),
    send("c2", i64::MAX.into()),
    send("c3", 1_700_000_000.into()),
    send("c4", Value::Null),
    serde_json::json!({"hash": 5}),
    Value::Null,
  ];
  let request = serde_json::json!({"method": "wallet.migrate", "params": {
    "manager": 2, "path": s.base.to_str().unwrap(), "password": PASSWORD, "network": 0,
    "seed": null,
    "known": {
      "restore_height": -1, "highest_subaddress": -1, "old_total": "?", "app_version": "2.4.0",
      "old_txs": [["c2".repeat(32), 9], [5, 5], null], "sends": sends,
    },
  }});
  let answer = crate::api::handle(&request.to_string());
  assert!(answer.contains(r#""done":true"#), "{answer}");
  let w = s.open(Mode::Node);
  let time = |digits: &str| w.data.sent[&digits.repeat(32)].sent_at;
  assert_eq!((time("c0"), time("c2"), time("c3"), time("c4")), (0, 0, 1_700_000_000, 0));
  // Not mined, so given up in time: from now, not from the end of the world.
  assert!((now() - 60..=now()).contains(&time("c1")));
  assert_eq!(w.data.sent[&"c3".repeat(32)].destinations, [("4".to_owned(), 3)]);
}

/// The app makes a wallet whose keys file is damaged again from its stored
/// phrase. The records are under a key from that phrase, and still open.
#[test]
fn a_wallet_made_again_keeps_its_records_and_what_was_there() {
  for set_aside in [false, true] {
    let s = Setup::new();
    migrate(&s.request(Mode::Node)).unwrap();
    let mut w = s.open(Mode::Node);
    w.data.notes.insert("ab".repeat(32), "rent".into());
    w.store().unwrap();
    // Sends, notes, rings, attributes and the move from the earlier files.
    let records =
      |w: &Wallet| crate::contents::encode_records(&w.data, &w.keys.public_spend_hex()).unwrap();
    let before = records(&w);
    assert!(!w.data.sent.is_empty() && !w.data.rings.is_empty() && w.data.migration.is_some());
    drop(w);
    let dir = files::directory(&s.base);
    std::fs::write(dir.join("keys"), b"damaged").unwrap();
    if set_aside {
      files::set_aside(&s.base).unwrap();
    }
    let network = monero_wallet::address::Network::Mainnet;
    let new = |phrase: &str, replace: bool| {
      let new = crate::test_support::new_wallet(&s.base, PASSWORD, network, Mode::Node);
      Wallet::restore_polyseed(NewWallet { replace, ..new }, phrase, "", Some(9_000_000)).unwrap()
    };
    // Another wallet's phrase does not open them.
    let other = new(&seed::polyseed_phrase(&seed::new_polyseed()), true);
    assert_eq!((other.data.sent.len(), other.data.notes.len()), (0, 0));
    drop(other);

    let stored = s.node.polyseed.as_ref().unwrap();
    let seed = seed::polyseed_from_storage(stored, &s.node.language).unwrap();
    let w = new(&seed::polyseed_phrase(&seed), true);
    assert_eq!(address(&w), hex::encode(s.node.spend_public));
    assert!(records(&w) == before);
    drop(w);
    // Nothing that was there is deleted.
    let parent = s.base.parent().unwrap();
    let aside = format!("{}.mox.aside-", s.name(""));
    let names = std::fs::read_dir(parent).unwrap().map(|e| e.unwrap().file_name());
    assert_eq!(names.filter(|n| n.to_string_lossy().starts_with(&aside)).count(), 2);
    assert!(records(&s.open(Mode::Node)) == before);
    files::delete(&s.base).unwrap();
  }
}

/// Turning on security keys: no file the typed password opens may stay.
#[test]
fn the_earlier_files_can_go_at_once_but_only_once_accepted() {
  let s = Setup::new();
  migrate(&s.request(Mode::Node)).unwrap();
  let mut w = s.open(Mode::Node);
  assert!(!w.tidy_legacy("2.4.0", now(), true).unwrap());
  w.accept_migration().unwrap();
  assert!(!w.tidy_legacy("2.4.0", now(), false).unwrap());
  assert!(w.tidy_legacy("2.4.0", now(), true).unwrap());
  assert_eq!(s.earlier().len(), 0);
}

#[test]
fn the_earlier_files_go_when_there_is_no_more_use_for_them() {
  const DAY: u64 = 24 * 60 * 60;
  let s = Setup::new();
  migrate(&s.request(Mode::Node)).unwrap();
  let mut w = s.open(Mode::Node);
  let then = w.data.migration.as_ref().unwrap().time;
  let tidy = |w: &mut Wallet, version: &str, days: u64| {
    w.tidy_legacy(version, then + days * DAY, false).unwrap()
  };
  assert!(!tidy(&mut w, "2.5.0", 60), "not accepted");
  w.accept_migration().unwrap();
  assert!(!tidy(&mut w, "2.5.0", 29) && !tidy(&mut w, "2.4.0", 60));
  assert_eq!(s.earlier().len(), 2);
  assert!(tidy(&mut w, "2.5.0", 30));
  assert_eq!((s.earlier().len(), w.data.migration.is_none()), (0, true));
  assert!(!tidy(&mut w, "2.6.0", 90), "once");
  drop(w);
  assert_eq!(address(&s.open(Mode::Node)), hex::encode(s.node.spend_public));
}
