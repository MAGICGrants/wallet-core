//! The feed: what its messages make of the wallet, and the protocol against a
//! local server that answers as monero-lws does (`<type>:<payload>` messages
//! on the subprotocol it picks, REST on the same port).
//!
//! Every test runs twice (`in_both_formats!`, at the end): with msgpack, which
//! the server speaks as monero-lws does and the client asks for first, and
//! with JSON, which a server speaking only that leaves the client to fall back
//! to. Messages are written as JSON throughout; in msgpack they are converted
//! as lwsf's tests convert their fixtures.

use std::{
  cell::Cell,
  path::PathBuf,
  sync::{Arc, Mutex},
  time::Duration,
};

use curve25519_dalek::constants::ED25519_BASEPOINT_TABLE;
use futures_util::{SinkExt as _, StreamExt as _};
use serde_json::{json, Value};
use tokio::{
  io::{AsyncReadExt, AsyncWriteExt},
  net::{TcpListener, TcpStream},
  sync::{mpsc, oneshot},
};
use tokio_tungstenite::{
  accept_hdr_async,
  tungstenite::{
    handshake::server::{Request, Response},
    http::HeaderValue,
    Message,
  },
};

use monero_patina::feed::{Format, PROTOCOLS};
use monero_wallet::address::Network;

use super::*;
use crate::{
  state::{Mode, SeedRecord, SentTx, MAX_SUBADDRESS, POOL_LIFETIME_SECS},
  test_support::{random_keys, random_scalar, temp_path},
};

#[path = "../monero-patina/tests/support/msgpack.rs"]
mod msgpack_json;

thread_local! {
  /// The format this test reads its messages in, and its server speaks.
  static FORMAT: Cell<Format> = const { Cell::new(Format::Msgpack) };
}

/// A message written as JSON, read in this test's format.
fn parse(message: &str) -> std::result::Result<Event, monero_patina::Error> {
  let format = FORMAT.get();
  let message = match format {
    Format::Msgpack => msgpack_json::message(message),
    Format::Json => message.as_bytes().to_vec(),
  };
  monero_patina::feed::parse(format, &message)
}

// ----- Test data -----

/// An output paying `amount` to subaddress `(0, minor)` of `keys`, as the
/// feed lists it: the mask in the clear, and the global index once mined.
fn output_to(keys: &AccountKeys, amount: u64, minor: u32, global_index: Option<u64>) -> Value {
  let r = &random_scalar() * ED25519_BASEPOINT_TABLE;
  let shared = keys.output_shared_scalar(&r, 0);
  let key = (&shared * ED25519_BASEPOINT_TABLE) + keys.subaddress_spend_public(0, minor);
  let mut out = json!({
    "amount": amount,
    "public_key": hex::encode(key.compress().to_bytes()),
    "index": 0,
    "tx_pub_key": hex::encode(r.compress().to_bytes()),
    "rct": hex::encode(random_scalar().to_bytes()),
  });
  // monero-lws leaves out a default recipient and a pool output's id.
  if minor != 0 {
    out["recipient"] = json!({"maj_i": 0, "min_i": minor});
  }
  if let Some(index) = global_index {
    out["id"] = json!({"legacy": {"amount": 0, "index": index}});
  }
  out
}

fn key_image(keys: &AccountKeys, output: &Value) -> String {
  let meta =
    AddressMeta { maj_i: 0, min_i: output["recipient"]["min_i"].as_u64().unwrap_or(0) as u32 };
  let (.., image) = open_output(
    keys,
    output["tx_pub_key"].as_str().unwrap(),
    0,
    meta,
    Some(output["public_key"].as_str().unwrap()),
  )
  .unwrap();
  hex::encode(image.unwrap())
}

/// A mined transaction listing (`height` None: in the pool).
fn tx(hash: &str, height: Option<u64>, receives: Vec<Value>, spends: Vec<&str>) -> Value {
  let mut tx = json!({
    "hash": hash,
    "prefix_hash": "00".repeat(32),
    "timestamp": 1_795_629_600,
    "fee": 30_000,
    "unlock_time": 0,
    "mixin": 15,
  });
  match height {
    Some(h) => tx["height"] = json!(h),
    None => tx["mempool"] = json!(true),
  }
  if !receives.is_empty() {
    tx["receives"] = Value::Array(receives);
  }
  if !spends.is_empty() {
    tx["spends"] = spends
      .iter()
      .map(|ki| json!({"id": {"legacy": {"amount": 0, "index": 1}}, "key_image": ki}))
      .collect();
  }
  tx
}

fn tx_sync(start: u64, scanned: u64, transactions: Vec<Value>) -> String {
  let mut body = json!({
    "scanned_block_height": scanned,
    "start_height": start,
    "blockchain_height": scanned,
  });
  if !transactions.is_empty() {
    body["transactions"] = Value::Array(transactions);
  }
  format!("tx_sync:{body}")
}

fn blocks(scan_start: u64, scan_end: u64, transactions: Vec<Value>) -> String {
  let mut body =
    json!({"scan_start": scan_start, "scan_end": scan_end, "blockchain_height": scan_end});
  if !transactions.is_empty() {
    body["transactions"] = Value::Array(transactions);
  }
  format!("blocks:{body}")
}

/// A `mempool` message: the transaction's fields and the output's, flat.
fn mempool(hash: &str, output: &Value) -> String {
  let mut body = output.clone();
  body["hash"] = json!(hash);
  body["prefix_hash"] = json!("00".repeat(32));
  body["fee"] = json!(30_000);
  body["unlock_time"] = json!(0);
  body["mixin"] = json!(15);
  format!("mempool:{body}")
}

fn wallet() -> (Box<Wallet>, PathBuf) {
  let path = temp_path("oxide-feed-test");
  let keys = random_keys(Network::Mainnet);
  let w = Wallet::create(
    crate::test_support::new_wallet(&path, "pw", Network::Mainnet, Mode::Lws),
    keys,
    SeedRecord::None,
    Some(100),
  )
  .unwrap();
  (w, path)
}

fn events(texts: &[String]) -> Vec<Event> {
  texts.iter().map(|t| parse(t).unwrap()).collect()
}

/// Apply a history, then pushed messages, as a connection would.
fn feed(w: &mut Wallet, history: String, pushed: &[String]) {
  let Event::TxSync(sync) = parse(&history).unwrap() else { panic!("not a history") };
  let view = View::from_sync(&w.keys, sync);
  derive(w, &view, true);
  w.lws_feed = Some(Feed { view, generation: 7, task: None, awaiting_rescan: false });
  for event in events(pushed) {
    assert!(matches!(ingest(w, 7, event), Ok(Flow::Continue)));
  }
}

// ----- What the messages make of the wallet -----

fn the_history_gives_outputs_spends_and_history() {
  let (mut w, path) = wallet();
  crate::test_support::remove_wallet(&path);
  let paid = output_to(&w.keys, 5_000_000, 0, Some(40));
  let to_sub = output_to(&w.keys, 70_000, 3, Some(41));
  let mut forged = output_to(&w.keys, 9_000_000, 0, Some(42));
  forged["public_key"] = json!(hex::encode([0x58; 32]));
  let image = key_image(&w.keys, &paid);
  let unrelated = hex::encode([0x77; 32]);
  let history = tx_sync(
    100,
    1_000,
    vec![
      tx(&"aa".repeat(32), Some(900), vec![paid, forged], vec![]),
      tx(&"bb".repeat(32), Some(901), vec![to_sub], vec![]),
      // Spends our first output.
      tx(&"cc".repeat(32), Some(950), vec![], vec![&image]),
      // A ring that merely included one of our outputs.
      tx(&"dd".repeat(32), Some(951), vec![], vec![&unrelated]),
    ],
  );
  feed(&mut w, history, &[]);

  assert_eq!(w.data.outputs.len(), 2, "the forged output is dropped");
  assert_eq!(w.data.balance(), 70_000);
  let spent = w.data.outputs.iter().find(|o| o.amount == 5_000_000).unwrap();
  assert_eq!(spent.global_index, 40);
  assert_eq!(
    spent.spent.as_ref().map(|s| (s.tx.clone(), s.height)),
    Some(("cc".repeat(32), Some(950)))
  );
  assert_eq!(spent.unlock_height, 910);
  assert_eq!(
    w.data.txs.keys().cloned().collect::<Vec<_>>(),
    ["aa", "bb", "cc"].map(|h| h.repeat(32))
  );
  assert_eq!(w.data.txs[&"cc".repeat(32)].spent, 5_000_000);
  assert_eq!(w.data.txs[&"bb".repeat(32)].subaddresses, BTreeSet::from([3]));
  assert_eq!((w.data.synced_height, w.daemon_height), (1_001, 1_001));
  assert_eq!(w.data.lws.start_height, Some(100));
}

fn a_pool_payment_is_pending_until_a_block_brings_it_once() {
  let (mut w, path) = wallet();
  crate::test_support::remove_wallet(&path);
  let hash = "ee".repeat(32);
  let in_pool = output_to(&w.keys, 70_000, 2, None);
  let mut mined_output = in_pool.clone();
  mined_output["id"] = json!({"legacy": {"amount": 0, "index": 77}});
  feed(&mut w, tx_sync(100, 1_000, vec![]), &[mempool(&hash, &in_pool)]);

  assert!(w.data.outputs.is_empty());
  assert_eq!(w.data.balance(), 0);
  let history = w.history(false);
  assert_eq!(history[0]["isPending"], json!(true));
  assert_eq!(history[0]["amount"], json!("70000"));

  let block = blocks(1_000, 1_001, vec![tx(&hash, Some(1_001), vec![mined_output], vec![])]);
  // A late pool listing of the same payment changes nothing mined.
  let late = mempool(&hash, &in_pool);
  for event in events(&[block, late]) {
    assert!(matches!(ingest(&mut w, 7, event), Ok(Flow::Continue)));
  }
  assert_eq!(w.data.outputs.len(), 1);
  assert_eq!(w.data.outputs[0].global_index, 77);
  assert_eq!(w.data.outputs[0].height, Some(1_001));
  assert_eq!(w.data.balance(), 70_000);
  assert_eq!(w.data.txs[&hash].received, 70_000);
  assert_eq!(w.data.txs[&hash].height, Some(1_001));
  assert_eq!(w.data.synced_height, 1_002);
}

fn a_transaction_sent_twice_counts_once() {
  // The server subscribes before it reads the history, so the first blocks
  // can repeat it.
  let (mut w, path) = wallet();
  crate::test_support::remove_wallet(&path);
  let listing =
    tx(&"aa".repeat(32), Some(999), vec![output_to(&w.keys, 1_000, 0, Some(5))], vec![]);
  feed(&mut w, tx_sync(100, 1_000, vec![listing.clone()]), &[blocks(998, 999, vec![listing])]);
  assert_eq!(w.data.outputs.len(), 1);
  assert_eq!(w.data.balance(), 1_000);
  assert_eq!(w.data.synced_height, 1_001, "a repeat never moves the scan back");
}

fn a_send_pushed_only_as_its_change_is_still_a_send() {
  // A `mempool` message lists a send of ours by its change output alone: the
  // feed pushes no spends in the pool.
  let (mut w, path) = wallet();
  crate::test_support::remove_wallet(&path);
  let input = output_to(&w.keys, 5_000_000, 0, Some(40));
  let sent = "5e".repeat(32);
  w.data.sent.insert(
    sent.clone(),
    SentTx {
      hash: sent.clone(),
      tx_key: Zeroizing::new(String::new()),
      destinations: vec![("someone".to_owned(), 1_000_000)],
      amount: 1_000_000,
      fee: 30_000,
      change: 3_970_000,
      sent_at: crate::state::now(),
      key_images: vec![key_image(&w.keys, &input)],
      sent_height: 1_000,
      ..Default::default()
    },
  );
  let history = tx_sync(100, 1_000, vec![tx(&"aa".repeat(32), Some(900), vec![input], vec![])]);
  let change = mempool(&sent, &output_to(&w.keys, 3_970_000, 0, None));
  feed(&mut w, history, &[change]);

  let listed = &w.data.txs[&sent];
  assert_eq!((listed.height, listed.spent, listed.received), (None, 5_000_000, 3_970_000));
  assert_eq!(w.data.balance(), 3_970_000, "the change, once");
  let history = w.history(false);
  let entry = history.as_array().unwrap().iter().find(|t| t["hash"] == sent.as_str()).unwrap();
  assert_eq!((&entry["direction"], &entry["amount"]), (&json!(1), &json!("1000000")));
  assert_eq!(entry["isPending"], json!(true));
}

fn a_repeated_output_key_is_burnt_and_outputs_not_sent_are_kept_apart() {
  let (mut w, path) = wallet();
  crate::test_support::remove_wallet(&path);
  let original = output_to(&w.keys, 1_000_000, 0, Some(10));
  let mut repeat = original.clone();
  repeat["id"] = json!({"legacy": {"amount": 0, "index": 20}});
  let mut locked =
    tx(&"cc".repeat(32), Some(901), vec![output_to(&w.keys, 9_000, 0, Some(30))], vec![]);
  locked["unlock_time"] = json!(3_000_000);
  // Of a version 1 transaction: it counts among the outputs of its amount.
  let mut old = output_to(&w.keys, 7_000, 0, Some(4));
  old["id"] = json!({"legacy": {"amount": 7_000, "index": 4}});
  old.as_object_mut().unwrap().remove("rct");
  let old = tx(&"ee".repeat(32), Some(890), vec![old], vec![]);
  let mut miner =
    tx(&"dd".repeat(32), Some(902), vec![output_to(&w.keys, 600_000, 0, Some(31))], vec![]);
  miner["coinbase"] = json!(true);
  miner["unlock_time"] = json!(962);
  miner["receives"][0]["rct"] = json!(format!("01{}", "00".repeat(31)));
  feed(
    &mut w,
    tx_sync(
      100,
      1_000,
      vec![
        tx(&"bb".repeat(32), Some(950), vec![repeat], vec![]),
        tx(&"aa".repeat(32), Some(900), vec![original], vec![]),
        locked,
        old,
        miner,
      ],
    ),
    &[],
  );
  let burnt: Vec<_> = w.data.outputs.iter().map(|o| (o.global_index, o.burnt)).collect();
  assert_eq!(burnt, [(0, false), (10, false), (30, false), (31, false), (20, true)]);
  assert_eq!((w.data.balance(), w.data.not_sent()), (1_600_000, 16_000));
  // Shown apart, so not as payments; and never among what may be spent.
  for tx in ["cc", "ee"] {
    assert!(!w.data.txs.contains_key(&tx.repeat(32)));
  }
  let kinds: Vec<_> = w.data.outputs.iter().map(|o| (o.kind, o.time_lock)).collect();
  assert_eq!(kinds[0], (OutputKind::Old, 0));
  assert_eq!(kinds[2], (OutputKind::TimeLocked, 3_000_000));
  assert!(w.data.unlocked(u64::MAX).iter().all(|o| o.kind == OutputKind::RingCt));
  let miner_output = w.data.outputs.iter().find(|o| o.global_index == 31).unwrap();
  assert_eq!(miner_output.unlock_height, 962);
  assert_eq!(*miner_output.mask, hex::encode(DScalar::ONE.to_bytes()));
}

fn of_outputs_that_share_a_key_the_largest_counts() {
  let (mut w, path) = wallet();
  crate::test_support::remove_wallet(&path);
  let hash = |b: &str| b.repeat(32);
  let small = output_to(&w.keys, 1_000_000, 0, Some(10));
  let with = |amount: u64, index: Option<u64>| {
    let mut out = small.clone();
    out["amount"] = json!(amount);
    out.as_object_mut().unwrap().remove("id");
    if let Some(index) = index {
      out["id"] = json!({"legacy": {"amount": 0, "index": index}});
    }
    out
  };
  let first = tx(&hash("aa"), Some(900), vec![small.clone()], vec![]);
  let larger = tx(&hash("bb"), Some(950), vec![with(4_000_000, Some(20))], vec![]);
  feed(&mut w, tx_sync(100, 1_000, vec![larger.clone(), first.clone()]), &[]);
  let received = |w: &Wallet, b: &str| w.data.txs.get(&hash(b)).map(|t| t.received);
  let burnt: Vec<_> = w.data.outputs.iter().map(|o| (o.global_index, o.burnt)).collect();
  assert_eq!(burnt, [(10, true), (20, false)]);
  assert_eq!(w.data.balance(), 4_000_000);
  // The second is worth what it adds.
  assert_eq!((received(&w, "aa"), received(&w, "bb")), (Some(1_000_000), Some(3_000_000)));

  // While it is in the pool, too, where it is not in the balance.
  let pending = mempool(&hash("bb"), &with(4_000_000, None));
  feed(&mut w, tx_sync(100, 1_000, vec![first.clone()]), &[pending]);
  assert_eq!((w.data.balance(), received(&w, "bb")), (1_000_000, Some(3_000_000)));

  // Once the key is spent, a repeat adds nothing, in the pool or mined.
  let image = w.data.outputs[0].key_image.clone();
  let spend = tx(&hash("cc"), Some(940), vec![], vec![image.as_str()]);
  for repeat in [larger, tx(&hash("bb"), None, vec![with(4_000_000, None)], vec![])] {
    feed(&mut w, tx_sync(100, 1_000, vec![first.clone(), spend.clone(), repeat]), &[]);
    assert_eq!((w.data.balance(), received(&w, "bb")), (0, None));
    assert_eq!(w.data.txs[&hash("cc")].spent, 1_000_000);
  }
}

/// monero-lws names the last block both chains share, as monerod finds it in
/// the list monero-lws sends of the blocks it knows (`get_blocks` in its
/// `src/db/storage.cpp`): its last 10, blocks at doubling distances down to
/// the network's last checkpoint, that checkpoint, and the genesis block.
///
/// Only on regtest can that be height 0. Started as `--network main`, the last
/// checkpoint there is mainnet's, far above the chain, so the list is the last
/// 10 blocks and the genesis block, and a reorganization deeper than 10 blocks
/// leaves only the genesis block to match. Seen on monero-lws `develop`
/// `faef6bb` (2026-12-13), popping 10 blocks and mining 12: a warning at height
/// 0, then an error ending the stream (code 8, `missed_messages`: its next
/// update did not follow from 0). The wallet showed nothing until its next
/// refresh brought the history back. On a real network the warning names a
/// block near the fork, never one below the last checkpoint.
fn a_reorganization_drops_what_was_mined_above_its_height_and_streams_on() {
  let (mut w, path) = wallet();
  crate::test_support::remove_wallet(&path);
  let kept = output_to(&w.keys, 1_000, 0, Some(1));
  let orphaned = output_to(&w.keys, 2_000, 0, Some(2));
  let pool = output_to(&w.keys, 4_000, 0, None);
  let history = tx_sync(
    100,
    1_000,
    vec![
      tx(&"aa".repeat(32), Some(990), vec![kept], vec![]),
      tx(&"bb".repeat(32), Some(991), vec![orphaned.clone()], vec![]),
    ],
  );
  feed(&mut w, history, &[mempool(&"cc".repeat(32), &pool)]);
  assert_eq!(w.data.balance(), 3_000);

  // The last block both chains share is 990: 991 is gone.
  let reorg = r#"warning:{"msg":"Blockchain reorg","code":4,"counter":0,"height":990}"#;
  assert!(matches!(ingest(&mut w, 7, parse(reorg).unwrap()), Ok(Flow::Continue)));
  assert_eq!(w.data.balance(), 1_000);
  assert_eq!(w.data.synced_height, 991);
  assert!(!w.data.txs.contains_key(&"bb".repeat(32)));
  assert_eq!(w.data.txs[&"cc".repeat(32)].height, None, "the pool stays");

  // The new branch mines the same payment at 992, at another index.
  let mut remined = orphaned;
  remined["id"] = json!({"legacy": {"amount": 0, "index": 3}});
  let branch = blocks(990, 1_001, vec![tx(&"bb".repeat(32), Some(992), vec![remined], vec![])]);
  assert!(matches!(ingest(&mut w, 7, parse(&branch).unwrap()), Ok(Flow::Continue)));
  assert_eq!(w.data.balance(), 3_000);
  let output = w.data.outputs.iter().find(|o| o.amount == 2_000).unwrap();
  assert_eq!((output.height, output.global_index), (Some(992), 3));
}

/// The wallet hands out none past the last subaddress and could not name one.
/// One merely higher than this device knows of is money all the same: another
/// device with the same seed can have handed it out.
fn an_output_past_the_last_subaddress_is_left_out_and_none_stops_the_history() {
  let (mut w, path) = wallet();
  crate::test_support::remove_wallet(&path);
  let listed =
    [(1, 1_000), (2, 60_000), (4, MAX_SUBADDRESS), (8, MAX_SUBADDRESS + 1), (16, u32::MAX)];
  let paying = |mined: bool| {
    let mut txs = vec![];
    for (i, (amount, minor)) in (1u8..).zip(listed) {
      let global_index = mined.then_some(u64::from(i));
      let output = output_to(&w.keys, amount, minor, global_index);
      txs.push(tx(&hex::encode([i; 32]), mined.then_some(900), vec![output], vec![]));
    }
    txs
  };
  let (mined, waiting) = (paying(true), paying(false));
  for (txs, balance) in [(waiting, 0), (mined, 1 + 2 + 4)] {
    feed(&mut w, tx_sync(100, 1_000, txs), &[]);
    assert_eq!(w.data.balance(), balance);
    let history = w.history(false);
    let rows = history.as_array().unwrap();
    assert_eq!(rows.len(), 3);
    for row in rows {
      let index = row["subaddrIndex"].as_str().unwrap().parse().unwrap();
      assert!(w.paid_address(0, index).is_ok(), "{index}");
    }
  }
}

fn what_only_a_fresh_history_settles_asks_for_one() {
  let (mut w, path) = wallet();
  crate::test_support::remove_wallet(&path);
  let pool = mempool(&"ee".repeat(32), &output_to(&w.keys, 1_000, 0, None));
  feed(&mut w, tx_sync(100, 1_000, vec![]), &[pool]);
  let wants =
    |w: &Wallet| w.lws_feed.as_ref().unwrap().view.wants_resync(&w.data, crate::state::now());
  assert!(!wants(&w));
  for event in events(&[blocks(1_000, 1_009, vec![])]) {
    ingest(&mut w, 7, event).unwrap();
  }
  assert!(!wants(&w));
  for event in events(&[blocks(1_009, 1_010, vec![])]) {
    ingest(&mut w, 7, event).unwrap();
  }
  assert!(wants(&w), "listed in the pool for 10 blocks");

  // A send nothing lists, due to be given up on.
  let (mut w, path) = wallet();
  crate::test_support::remove_wallet(&path);
  let input = output_to(&w.keys, 5_000, 0, Some(1));
  let image = key_image(&w.keys, &input);
  let paid = tx(&"aa".repeat(32), Some(900), vec![input], vec![]);
  feed(&mut w, tx_sync(100, 1_000, vec![paid.clone()]), &[]);
  let hash = "5e".repeat(32);
  let long_ago = crate::state::now() - POOL_LIFETIME_SECS;
  let sent = SentTx {
    hash: hash.clone(),
    amount: 1,
    fee: 1,
    sent_at: long_ago,
    key_images: vec![image],
    sent_height: 991,
    ..Default::default()
  };
  let mut due = |change: &dyn Fn(&mut SentTx)| {
    let mut sent = sent.clone();
    change(&mut sent);
    w.data.sent.insert(hash.clone(), sent);
    wants(&w)
  };
  assert!(!due(&|sent| sent.sent_height = 992), "9 blocks since it was sent");
  assert!(!due(&|sent| sent.sent_at = long_ago + 60), "a pool can still have it");
  assert!(!due(&|sent| sent.key_images = vec!["22".repeat(32)]), "not known to this server");
  assert!(due(&|_| {}), "10 blocks, and long enough ago");
  // The fresh history settles it, so that it is not asked for again.
  feed(&mut w, tx_sync(100, 1_000, vec![paid.clone()]), &[]);
  assert!(w.data.sent[&hash].failed && !wants(&w));

  // Not while the server has blocks to scan that it could be in.
  w.data.sent.insert(hash.clone(), sent);
  let behind = tx_sync(100, 1_000, vec![paid])
    .replace(r#""blockchain_height":1000"#, r#""blockchain_height":1011"#);
  feed(&mut w, behind, &[]);
  assert!(!w.data.sent[&hash].failed && !wants(&w));
  w.data.sent.clear();
  let late = |w: &Wallet| w.lws_feed.as_ref().unwrap().view.starts_late(&w.data);
  assert!(!wants(&w) && !late(&w));
  w.data.restore_height = Some(50);
  assert!(late(&w), "a restore before the account's start");
}

fn messages_of_another_connection_or_type_are_not_applied() {
  let (mut w, path) = wallet();
  crate::test_support::remove_wallet(&path);
  feed(&mut w, tx_sync(100, 1_000, vec![]), &[]);
  let pushed = blocks(
    1_000,
    1_001,
    vec![tx(&"aa".repeat(32), Some(1_001), vec![output_to(&w.keys, 5, 0, Some(1))], vec![])],
  );
  assert!(matches!(ingest(&mut w, 8, parse(&pushed).unwrap()), Ok(Flow::Stop)));
  assert!(w.data.outputs.is_empty());
  assert!(matches!(parse("newthing:{}").unwrap(), Event::Other));
  assert!(parse("no type").is_err());
  let reorg = r#"warning:{"msg":"reorg","code":4,"counter":0,"height":990}"#;
  assert!(matches!(ingest(&mut w, 7, parse(reorg).unwrap()), Ok(Flow::Continue)));
  let reorg_without_height = r#"warning:{"msg":"reorg","code":4,"counter":0}"#;
  assert!(matches!(ingest(&mut w, 7, parse(reorg_without_height).unwrap()), Ok(Flow::Stop)));
  let other = r#"warning:{"msg":"daemon","code":5,"counter":1,"height":0}"#;
  assert!(matches!(ingest(&mut w, 7, parse(other).unwrap()), Ok(Flow::Continue)));
  let error = r#"error:{"msg":"Max queue for outgoing push messages was reached","code":8}"#;
  let error = ingest(&mut w, 7, parse(error).unwrap()).err().unwrap();
  assert!(error.message.contains("Max queue") && error.message.contains("code 8"));
  // The docs' spelling of the history's type.
  assert!(matches!(
    parse(&tx_sync(1, 1, vec![]).replacen("tx_sync", "tx-sync", 1)).unwrap(),
    Event::TxSync(_)
  ));
}

// ----- The protocol, against a local server -----

/// One `/feed` connection the server accepted.
struct Conn {
  /// The client's first message.
  login: String,
  send: mpsc::UnboundedSender<String>,
  /// Fires when the client closes or drops the connection.
  closed: oneshot::Receiver<()>,
}

impl Conn {
  fn push(&self, message: String) {
    self.send.send(message).unwrap();
  }

  async fn wait_closed(self) {
    tokio::time::timeout(Duration::from_secs(10), self.closed).await.unwrap().unwrap();
  }
}

type Rest = Arc<dyn Fn(&str, &[u8]) -> (u16, Vec<u8>) + Send + Sync>;

struct Server {
  port: u16,
  feeds: mpsc::UnboundedReceiver<Conn>,
  /// REST routes asked, and `/feed` upgrades attempted, in order.
  requests: Arc<Mutex<Vec<String>>>,
}

impl Server {
  async fn next_feed(&mut self) -> Conn {
    tokio::time::timeout(Duration::from_secs(10), self.feeds.recv()).await.unwrap().unwrap()
  }

  fn asked(&self, route: &str) -> usize {
    self.requests.lock().unwrap().iter().filter(|r| *r == route).count()
  }
}

fn find(hay: &[u8], needle: &[u8]) -> Option<usize> {
  hay.windows(needle.len()).position(|w| w == needle)
}

/// A server answering REST with `rest`, and `/feed` with the upgrade (or, with
/// `feed_status` not 101, that status), in this test's format: msgpack and
/// JSON, as monero-lws, or JSON only.
async fn server(rest: Rest, feed_status: u16) -> Server {
  const JSON_ONLY: &[&str] = &[Format::Json.protocol()];
  let speaks = match FORMAT.get() {
    Format::Msgpack => &PROTOCOLS[..],
    Format::Json => JSON_ONLY,
  };
  server_speaking(rest, feed_status, speaks).await
}

/// As [`server`], speaking the subprotocols `speaks`.
async fn server_speaking(rest: Rest, feed_status: u16, speaks: &'static [&'static str]) -> Server {
  let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
  let port = listener.local_addr().unwrap().port();
  let (feeds_tx, feeds) = mpsc::unbounded_channel();
  let requests = Arc::new(Mutex::new(Vec::new()));
  let log = requests.clone();
  tokio::spawn(async move {
    while let Ok((sock, _)) = listener.accept().await {
      let (rest, feeds_tx, log) = (rest.clone(), feeds_tx.clone(), log.clone());
      tokio::spawn(async move {
        // Look at the request line without taking it from the socket.
        let mut head = [0u8; 4096];
        let n = loop {
          let n = sock.peek(&mut head).await.unwrap_or(0);
          if n == 0 || find(&head[..n], b"\r\n\r\n").is_some() {
            break n;
          }
          tokio::time::sleep(Duration::from_millis(5)).await;
        };
        if head[..n].starts_with(b"GET /feed ") {
          log.lock().unwrap().push("feed".to_owned());
          feed_connection(sock, feed_status, speaks, feeds_tx).await;
        } else {
          rest_connection(sock, rest, log).await;
        }
      });
    }
  });
  Server { port, feeds, requests }
}

async fn feed_connection(
  mut sock: TcpStream,
  status: u16,
  speaks: &'static [&'static str],
  feeds: mpsc::UnboundedSender<Conn>,
) {
  if status != 101 {
    let mut buf = [0u8; 4096];
    let _ = sock.read(&mut buf).await;
    let _ =
      sock.write_all(format!("HTTP/1.1 {status} X\r\nContent-Length: 0\r\n\r\n").as_bytes()).await;
    return;
  }
  // As monero-lws's handshake: the first subprotocol the client offers that
  // the server speaks, echoed (a server speaking none names its own).
  let mut msgpack = false;
  #[allow(clippy::result_large_err)] // tungstenite's callback type
  let callback = |request: &Request, mut response: Response| {
    let offered = request.headers().get("Sec-WebSocket-Protocol").and_then(|v| v.to_str().ok());
    assert_eq!(offered, Some("lws.feed.v0.msgpack, lws.feed.v0.json"));
    let mut offered = offered.unwrap_or_default().split(',').map(str::trim);
    let picked = offered.find_map(|o| speaks.iter().find(|s| **s == o)).unwrap_or(&speaks[0]);
    msgpack = *picked == Format::Msgpack.protocol();
    response.headers_mut().insert("Sec-WebSocket-Protocol", HeaderValue::from_static(picked));
    Ok(response)
  };
  let Ok(mut ws) = accept_hdr_async(sock, callback).await else { return };
  // The login in the format agreed on; msgpack's read back as JSON.
  let login = match ws.next().await {
    Some(Ok(Message::Text(text))) => {
      assert!(!msgpack, "a JSON login on msgpack");
      text.to_string()
    }
    Some(Ok(Message::Binary(bytes))) => {
      assert!(msgpack, "a binary login on JSON");
      let login = bytes.strip_prefix(b"login:").expect("a login");
      format!("login:{}", msgpack_json::to_json(login))
    }
    _ => return,
  };
  let (send, mut outgoing) = mpsc::unbounded_channel::<String>();
  let (closed_tx, closed) = oneshot::channel();
  if feeds.send(Conn { login, send, closed }).is_err() {
    return;
  }
  loop {
    tokio::select! {
      message = outgoing.recv() => match message {
        Some(text) => {
          let message =
            if msgpack { Message::binary(msgpack_json::message(&text)) } else { Message::text(text) };
          if ws.send(message).await.is_err() {
            break;
          }
        }
        None => break,
      },
      incoming = ws.next() => match incoming {
        Some(Ok(Message::Close(_))) | Some(Err(_)) | None => break,
        // The client sends nothing after its login.
        Some(Ok(Message::Text(_) | Message::Binary(_))) => panic!("client spoke after its login"),
        Some(Ok(_)) => {}
      },
    }
  }
  let _ = closed_tx.send(());
}

/// HTTP/1.1 requests on one connection, each answered by `rest`.
async fn rest_connection(mut sock: TcpStream, rest: Rest, log: Arc<Mutex<Vec<String>>>) {
  let mut buf = Vec::new();
  let mut tmp = [0u8; 8192];
  loop {
    let head_end = loop {
      if let Some(p) = find(&buf, b"\r\n\r\n") {
        break p;
      }
      match sock.read(&mut tmp).await {
        Ok(0) | Err(_) => return,
        Ok(n) => buf.extend_from_slice(&tmp[..n]),
      }
    };
    let head = String::from_utf8_lossy(&buf[..head_end]).to_string();
    let route = head.split_whitespace().nth(1).unwrap_or("/").trim_start_matches('/').to_owned();
    let len = head
      .lines()
      .find_map(|l| {
        l.to_ascii_lowercase().strip_prefix("content-length:").map(|v| v.trim().parse().unwrap())
      })
      .unwrap_or(0usize);
    while buf.len() < head_end + 4 + len {
      match sock.read(&mut tmp).await {
        Ok(0) | Err(_) => return,
        Ok(n) => buf.extend_from_slice(&tmp[..n]),
      }
    }
    let body = buf[head_end + 4..head_end + 4 + len].to_vec();
    buf.drain(..head_end + 4 + len);
    log.lock().unwrap().push(route.clone());
    let (status, response) = rest(&route, &body);
    let header = format!("HTTP/1.1 {status} X\r\nContent-Length: {}\r\n\r\n", response.len());
    if sock.write_all(header.as_bytes()).await.is_err() || sock.write_all(&response).await.is_err()
    {
      return;
    }
  }
}

fn rest_ok() -> Rest {
  Arc::new(|route, _| match route {
    "login" => (200, br#"{"new_address":true}"#.to_vec()),
    "import_wallet_request" => (200, br#"{"request_fulfilled":true}"#.to_vec()),
    _ => (404, vec![]),
  })
}

/// An LWS wallet set to talk to `server`.
fn cell_for(server: &Server) -> (Arc<WalletCell>, PathBuf) {
  let (w, path) = wallet();
  let cell = WalletCell::new(Ok(w));
  cell.init(&format!("http://127.0.0.1:{}", server.port), "", true).unwrap();
  (cell, path)
}

/// Until `f` holds of the wallet, for at most a few seconds.
async fn until(cell: &WalletCell, f: impl Fn(&Wallet) -> bool) {
  for _ in 0..500 {
    if cell.with(|w| Ok(f(w))).unwrap() {
      return;
    }
    tokio::time::sleep(Duration::from_millis(10)).await;
  }
  panic!("the wallet never got there");
}

/// One refresh, answered with `history` by the next feed connection.
async fn refresh(
  cell: &Arc<WalletCell>,
  server: &mut Server,
  history: String,
) -> (Result<()>, Conn) {
  let task = tokio::spawn({
    let cell = cell.clone();
    async move { cell.sync_once().await }
  });
  let conn = server.next_feed().await;
  conn.push(history);
  (task.await.unwrap(), conn)
}

async fn the_feed_logs_in_brings_the_history_and_pushes_what_follows() {
  let mut server = server(rest_ok(), 101).await;
  let (cell, path) = cell_for(&server);
  let (address, view) =
    cell.with(|w| Ok((w.keys.address(0, 0)?.to_string(), w.keys.secret_view_hex()))).unwrap();
  let keys = cell
    .with(|w| {
      let spend = w.keys.secret_spend_bytes().unwrap();
      AccountKeys::from_secrets(spend, w.keys.secret_view_bytes(), Network::Mainnet)
    })
    .unwrap();

  let history = tx_sync(
    100,
    1_000,
    vec![tx(&"aa".repeat(32), Some(900), vec![output_to(&keys, 5_000, 0, Some(1))], vec![])],
  );
  let (synced, conn) = refresh(&cell, &mut server, history).await;
  synced.unwrap();
  // The account is created over REST first; the feed only logs in.
  assert_eq!(*server.requests.lock().unwrap(), ["login", "feed"]);
  let (kind, login) = conn.login.split_once(':').unwrap();
  let login: Value = serde_json::from_str(login).unwrap();
  assert_eq!(kind, "login");
  assert_eq!(
    login,
    json!({"account": {"address": address, "view_key": view}, "tx_sync": true, "receives_only": false})
  );
  assert_eq!(cell.with(|w| Ok((w.data.balance(), w.synchronized()))).unwrap(), (5_000, true));

  // Pushed, with no refresh asked for.
  let hash = "bb".repeat(32);
  let payment = output_to(&keys, 70_000, 1, None);
  conn.push(mempool(&hash, &payment));
  until(&cell, |w| w.data.txs.get(&hash).is_some_and(|t| t.height.is_none())).await;
  let mut mined = payment;
  mined["id"] = json!({"legacy": {"amount": 0, "index": 2}});
  conn.push(blocks(1_000, 1_001, vec![tx(&hash, Some(1_001), vec![mined], vec![])]));
  until(&cell, |w| w.data.balance() == 75_000 && w.daemon_height == 1_002).await;

  // A refresh with the stream open asks for nothing.
  cell.sync_once().await.unwrap();
  assert_eq!(server.asked("feed") + server.asked("get_address_txs"), 1);

  // Pausing closes it; the next refresh opens it again, history and all.
  cell.pause_refresh();
  conn.wait_closed().await;
  let (synced, _conn) = refresh(&cell, &mut server, tx_sync(100, 1_001, vec![])).await;
  synced.unwrap();
  assert_eq!(server.asked("feed"), 2);
  assert_eq!(server.asked("login"), 1, "still logged in");
  cell.close();
  crate::test_support::remove_wallet(&path);
}

/// Wallet handle `n`, which no other test uses: another in the other format,
/// whose run of the same test may be under way.
fn handle(n: u64) -> u64 {
  match FORMAT.get() {
    Format::Msgpack => n,
    Format::Json => n + 10_000,
  }
}

/// How many change messages the recorder holds for wallet `id`.
fn posted_for(id: u64) -> usize {
  let id = id as i64;
  crate::notify::tests::POSTED.lock().unwrap().iter().filter(|(_, w)| *w == id).count()
}

async fn a_push_tells_the_app_at_once_and_a_quiet_refresh_does_not() {
  crate::notify::tests::record_into_posted();
  let mut server = server(rest_ok(), 101).await;
  let (cell, path) = cell_for(&server);
  // A handle no other test uses; messages go to the shared recorder.
  let id = handle(900_001);
  cell.set_id(id);
  let keys = cell
    .with(|w| {
      let spend = w.keys.secret_spend_bytes().unwrap();
      AccountKeys::from_secrets(spend, w.keys.secret_view_bytes(), Network::Mainnet)
    })
    .unwrap();

  let history = tx_sync(
    100,
    1_000,
    vec![tx(&"aa".repeat(32), Some(900), vec![output_to(&keys, 5_000, 0, Some(1))], vec![])],
  );
  let (synced, conn) = refresh(&cell, &mut server, history).await;
  synced.unwrap();
  assert_eq!(posted_for(id), 1, "the first history is news");

  // Nothing new: a refresh with the stream open tells the app nothing.
  cell.sync_once().await.unwrap();
  assert_eq!(posted_for(id), 1);

  // A pushed pool payment is posted as soon as it is applied, no refresh asked.
  let hash = "bb".repeat(32);
  conn.push(mempool(&hash, &output_to(&keys, 70_000, 1, None)));
  until(&cell, |w| w.data.txs.contains_key(&hash)).await;
  for _ in 0..100 {
    if posted_for(id) == 2 {
      break;
    }
    tokio::time::sleep(Duration::from_millis(10)).await;
  }
  assert_eq!(posted_for(id), 2, "the push is news");

  cell.close();
  crate::test_support::remove_wallet(&path);
}

async fn a_view_only_session_follows_the_feed_from_the_address_and_view_key() {
  crate::notify::tests::record_into_posted();
  let mut server = server(rest_ok(), 101).await;
  // The full wallet, only to know its keys and make outputs to it.
  let keys = random_keys(Network::Mainnet);
  let address = keys.address(0, 0).unwrap().to_string();

  let cell = WalletCell::new(Wallet::lws_view_only(&address, &keys.secret_view_hex(), 0));
  let id = handle(900_002);
  cell.set_id(id);
  assert!(cell.with(|w| Ok(!w.keys.has_spend() && w.is_memory_only())).unwrap());
  cell.init(&format!("http://127.0.0.1:{}", server.port), "", true).unwrap();

  // A payment received, and a send of ours: it spends one of our outputs
  // (which a view-only wallet cannot confirm) and its change comes back.
  let paid = "aa".repeat(32);
  let ours = "cc".repeat(32);
  let history = tx_sync(
    100,
    1_000,
    vec![
      tx(&paid, Some(900), vec![output_to(&keys, 5_000_000, 0, Some(1))], vec![]),
      tx(&ours, Some(950), vec![output_to(&keys, 3_000_000, 0, Some(2))], vec![&"5e".repeat(32)]),
    ],
  );
  let (synced, conn) = refresh(&cell, &mut server, history).await;
  synced.unwrap();
  let direction = |hash: &str| {
    cell
      .with(|w| {
        let history = w.history(false);
        Ok(
          history
            .as_array()
            .unwrap()
            .iter()
            .find(|t| t["hash"] == hash)
            .map(|t| t["direction"].clone()),
        )
      })
      .unwrap()
  };
  assert_eq!(direction(&paid), Some(json!(0)), "a payment is incoming");
  assert_eq!(
    direction(&ours),
    Some(json!(1)),
    "possible spends of ours: never announced as a payment"
  );
  assert_eq!(
    cell.with(|w| Ok(w.data.outputs.len())).unwrap(),
    2,
    "outputs kept without key images"
  );
  assert_eq!(posted_for(id), 1);

  // Pushed: a pool payment, applied and posted with no refresh asked for.
  let pushed = "dd".repeat(32);
  conn.push(mempool(&pushed, &output_to(&keys, 70_000, 3, None)));
  until(&cell, |w| w.data.txs.contains_key(&pushed)).await;
  assert_eq!(direction(&pushed), Some(json!(0)));
  for _ in 0..100 {
    if posted_for(id) == 2 {
      break;
    }
    tokio::time::sleep(Duration::from_millis(10)).await;
  }
  assert_eq!(posted_for(id), 2);

  // Nothing to write, and nothing written.
  cell.with(|w| w.store()).unwrap();
  cell.close();
}

fn a_view_only_session_needs_the_primary_address_of_its_view_key() {
  let keys = random_keys(Network::Mainnet);
  let other = random_keys(Network::Mainnet);
  let primary = keys.address(0, 0).unwrap().to_string();
  let subaddress = keys.address(0, 1).unwrap().to_string();
  assert!(Wallet::lws_view_only(&primary, &other.secret_view_hex(), 0).is_err());
  assert!(Wallet::lws_view_only(&subaddress, &keys.secret_view_hex(), 0).is_err());
  assert!(Wallet::lws_view_only(&primary, "zz", 0).is_err());
  assert!(Wallet::lws_view_only(&primary, &keys.secret_view_hex(), 0).is_ok());
}

async fn a_server_without_the_feed_is_polled() {
  let rest: Rest = Arc::new(|route, _| {
    match route {
    "login" => (200, br#"{"new_address":true}"#.to_vec()),
    "get_address_txs" => (
      200,
      json!({"transactions": [], "scanned_block_height": 1_000, "start_height": 100, "blockchain_height": 1_000})
        .to_string()
        .into_bytes(),
    ),
    "get_unspent_outs" => (200, br#"{"per_byte_fee":20,"fee_mask":10000,"outputs":[]}"#.to_vec()),
    _ => (404, vec![]),
  }
  });
  let server = server(rest, 404).await;
  let (cell, path) = cell_for(&server);
  cell.sync_once().await.unwrap();
  cell.sync_once().await.unwrap();
  // Asked once per connection; polled at every refresh.
  assert_eq!(server.asked("feed"), 1);
  assert_eq!(server.asked("get_address_txs"), 2);
  assert_eq!(cell.with(|w| Ok(w.data.synced_height)).unwrap(), 1_001);
  cell.close();
  crate::test_support::remove_wallet(&path);
}

async fn a_reorganization_streams_on_and_an_error_ends_the_stream_until_the_next_refresh() {
  let mut server = server(rest_ok(), 101).await;
  let (cell, path) = cell_for(&server);
  let (synced, conn) = refresh(&cell, &mut server, tx_sync(100, 1_000, vec![])).await;
  synced.unwrap();

  // A reorganization keeps the stream: the new branch's blocks follow.
  conn.push(r#"warning:{"msg":"Blockchain reorg","code":4,"counter":0,"height":998}"#.to_owned());
  until(&cell, |w| w.data.synced_height == 999).await;
  conn.push(blocks(998, 1_002, vec![]));
  until(&cell, |w| w.data.synced_height == 1_003).await;
  cell.sync_once().await.unwrap();
  assert_eq!(server.asked("feed"), 1);
  assert!(cell.with(|w| Ok(w.connected)).unwrap());

  conn.push(
    r#"error:{"msg":"Max queue for outgoing push messages was reached","code":8}"#.to_owned(),
  );
  conn.wait_closed().await;
  until(&cell, |w| !w.connected).await;
  assert!(cell.error().contains("Max queue"), "{}", cell.error());
  let (synced, _conn) = refresh(&cell, &mut server, tx_sync(100, 1_000, vec![])).await;
  synced.unwrap();
  assert!(cell.with(|w| Ok(w.connected)).unwrap());
  assert_eq!(server.asked("feed"), 2);
  cell.close();
  crate::test_support::remove_wallet(&path);
}

async fn a_refused_login_fails_the_refresh() {
  let mut server = server(rest_ok(), 101).await;
  let (cell, path) = cell_for(&server);
  let (synced, conn) =
    refresh(&cell, &mut server, r#"error:{"msg":"Account not found","code":1}"#.to_owned()).await;
  conn.wait_closed().await;
  let error = synced.unwrap_err();
  assert!(error.message.contains("Account not found"), "{}", error.message);
  assert!(!cell.with(|w| Ok(w.connected)).unwrap());
  cell.close();
  crate::test_support::remove_wallet(&path);
}

/// A server that leaves rescans to its operator, who may take days: the wallet
/// shows and can spend what the server has, and asks again at each refresh.
async fn what_the_server_has_shows_while_a_rescan_waits_for_approval() {
  let approved = Arc::new(std::sync::atomic::AtomicBool::new(false));
  let rest: Rest = {
    let approved = approved.clone();
    Arc::new(move |route, _| match route {
      "login" => (200, br#"{"new_address":false}"#.to_vec()),
      "import_wallet_request" => {
        let fulfilled = approved.load(Ordering::Relaxed);
        (200, json!({ "request_fulfilled": fulfilled }).to_string().into_bytes())
      }
      _ => (404, vec![]),
    })
  };
  let mut server = server(rest, 101).await;
  let (cell, path) = cell_for(&server);
  let keys = cell.with(|w| {
    let spend = w.keys.secret_spend_bytes().unwrap();
    AccountKeys::from_secrets(spend, w.keys.secret_view_bytes(), Network::Mainnet)
  });
  let keys = keys.unwrap();
  let paid = |id: &str, height, amount, index| {
    tx(&id.repeat(32), Some(height), vec![output_to(&keys, amount, 0, Some(index))], vec![])
  };
  let late = tx_sync(500, 1_000, vec![paid("aa", 900, 5_000, 1)]);
  let (synced, conn) = refresh(&cell, &mut server, late).await;
  let state = || cell.with(|w| Ok((w.data.balance(), w.connected, w.synchronized()))).unwrap();
  assert_eq!(synced.as_ref().unwrap_err().message, "Import request awaiting approval");
  assert!(crate::wallet::up(&synced));
  assert_eq!((state(), cell.error()), ((5_000, true, true), synced.unwrap_err().message));

  // Still not: the same feed goes on, and only the request is made again.
  assert_eq!(cell.sync_once().await.unwrap_err().kind, crate::error::ErrorKind::AwaitingApproval);
  assert_eq!((server.asked("feed"), server.asked("import_wallet_request")), (1, 2));
  assert_eq!(state(), (5_000, true, true));

  approved.store(true, Ordering::Relaxed);
  let whole = tx_sync(100, 1_000, vec![paid("bb", 200, 70, 0), paid("aa", 900, 5_000, 1)]);
  let (synced, _second) = refresh(&cell, &mut server, whole).await;
  synced.unwrap();
  conn.wait_closed().await;
  assert_eq!((state(), cell.error()), ((5_070, true, true), String::new()));
  cell.sync_once().await.unwrap();
  assert_eq!((server.asked("feed"), server.asked("import_wallet_request")), (2, 3));
  cell.close();
  crate::test_support::remove_wallet(&path);
}

/// The same from a server that has no feed.
async fn what_a_polled_server_has_shows_while_a_rescan_waits_for_approval() {
  let rest: Rest = Arc::new(|route, _| {
    let answer = match route {
      "login" => json!({"new_address": false}),
      "import_wallet_request" => json!({"request_fulfilled": false}),
      "get_address_txs" => json!({
        "transactions": [], "scanned_block_height": 1_000, "start_height": 500,
        "blockchain_height": 1_000,
      }),
      "get_unspent_outs" => json!({"per_byte_fee": 20, "fee_mask": 10_000, "outputs": []}),
      _ => return (404, vec![]),
    };
    (200, answer.to_string().into_bytes())
  });
  let server = server(rest, 404).await;
  let (cell, path) = cell_for(&server);
  for _ in 0..2 {
    assert_eq!(cell.sync_once().await.unwrap_err().kind, crate::error::ErrorKind::AwaitingApproval);
    assert!(cell.with(|w| Ok(w.synchronized() && w.data.synced_height == 1_001)).unwrap());
  }
  cell.close();
  crate::test_support::remove_wallet(&path);
}

async fn a_restore_before_the_accounts_start_asks_for_a_rescan_then_reopens() {
  let mut server = server(rest_ok(), 101).await;
  let (cell, path) = cell_for(&server);
  let task = tokio::spawn({
    let cell = cell.clone();
    async move { cell.sync_once().await }
  });
  // The account starts at 500, after the wallet's restore height (100).
  let first = server.next_feed().await;
  first.push(tx_sync(500, 1_000, vec![]));
  first.wait_closed().await;
  let second = server.next_feed().await;
  second.push(tx_sync(100, 1_000, vec![]));
  task.await.unwrap().unwrap();
  assert_eq!(*server.requests.lock().unwrap(), ["login", "feed", "import_wallet_request", "feed"]);
  assert_eq!(cell.with(|w| Ok(w.data.lws.start_height)).unwrap(), Some(100));
  cell.close();
  crate::test_support::remove_wallet(&path);
}

/// The lookahead the server is asked for, at login and with a rescan: account
/// 0, 200 subaddresses beyond the highest handed out (lwsf's and wallet2's
/// minor lookahead). A smaller one loses payments to subaddresses an earlier
/// wallet on the same seed handed out further ahead, and on a rescan
/// monero-lws shrinks an account's lookahead to a smaller one asked for.
async fn login_and_rescan_ask_for_200_subaddresses_beyond_the_highest_handed_out() {
  let lookaheads = Arc::new(Mutex::new(Vec::new()));
  let seen = lookaheads.clone();
  let rest: Rest = Arc::new(move |route, body| {
    if matches!(route, "login" | "import_wallet_request") {
      let body: Value = serde_json::from_slice(body).unwrap();
      seen.lock().unwrap().push((route.to_owned(), body["lookahead"].clone()));
    }
    match route {
      "login" => (200, br#"{"new_address":true}"#.to_vec()),
      "import_wallet_request" => (200, br#"{"request_fulfilled":true}"#.to_vec()),
      _ => (404, vec![]),
    }
  });
  let mut server = server(rest, 101).await;
  let (cell, path) = cell_for(&server);
  cell
    .with(|w| {
      w.data.max_subaddress = 7;
      Ok(())
    })
    .unwrap();
  let task = tokio::spawn({
    let cell = cell.clone();
    async move { cell.sync_once().await }
  });
  // The account starts after the wallet's restore height, so a rescan is asked for.
  let first = server.next_feed().await;
  first.push(tx_sync(500, 1_000, vec![]));
  first.wait_closed().await;
  let second = server.next_feed().await;
  second.push(tx_sync(100, 1_000, vec![]));
  task.await.unwrap().unwrap();
  // None past the last subaddress there is.
  assert_eq!(crate::node::window_for(MAX_SUBADDRESS - 5), MAX_SUBADDRESS);
  let asked = json!({"maj_i": 1, "min_i": 207});
  assert_eq!(
    *lookaheads.lock().unwrap(),
    [("login".to_owned(), asked.clone()), ("import_wallet_request".to_owned(), asked)]
  );
  cell.close();
  crate::test_support::remove_wallet(&path);
}

async fn closing_the_wallet_closes_the_feed() {
  let mut server = server(rest_ok(), 101).await;
  let (cell, path) = cell_for(&server);
  let (synced, conn) = refresh(&cell, &mut server, tx_sync(100, 1_000, vec![])).await;
  synced.unwrap();
  cell.close();
  conn.wait_closed().await;
  crate::test_support::remove_wallet(&path);
}

// ----- A change of server, or a pause, while the feed is opening -----

/// The app applies a change of server or proxy with `init` at any moment. A
/// feed still opening then (the server has not yet sent the history) is not
/// kept. It used to be taken on once the history arrived: the old server's
/// stream, over the old route, stayed the wallet's, and every later refresh
/// logged in to the new server, found a feed open, and asked it for nothing.
async fn a_feed_still_opening_when_the_server_changes_is_not_kept() {
  let mut old = server(rest_ok(), 101).await;
  let mut new = server(rest_ok(), 101).await;
  let (cell, path) = cell_for(&old);
  let task = tokio::spawn({
    let cell = cell.clone();
    async move { cell.sync_once().await }
  });
  // The old server takes the upgrade and holds its history back.
  let opening = old.next_feed().await;
  cell.init(&format!("http://127.0.0.1:{}", new.port), "", true).unwrap();

  let stopped = task.await.unwrap().unwrap_err();
  assert_eq!(stopped.kind, crate::error::ErrorKind::Superseded);
  opening.wait_closed().await;
  assert!(cell.with(|w| Ok(w.lws_feed.is_none())).unwrap());
  assert_eq!(cell.error(), "");

  // The next refresh is the new server's: its login, its feed.
  let (synced, _stream) = refresh(&cell, &mut new, tx_sync(100, 1_000, vec![])).await;
  synced.unwrap();
  assert_eq!((new.asked("login"), new.asked("feed")), (1, 1));
  assert_eq!((old.asked("login"), old.asked("feed")), (1, 1));
  cell.close();
  crate::test_support::remove_wallet(&path);
}

/// `pause_refresh` closes the feed, and one still opening is one of them: it
/// used to be taken on when its history arrived, and ran on through the pause.
async fn a_pause_stops_a_feed_that_is_still_opening() {
  let mut server = server(rest_ok(), 101).await;
  let (cell, path) = cell_for(&server);
  let task = tokio::spawn({
    let cell = cell.clone();
    async move { cell.sync_once().await }
  });
  let opening = server.next_feed().await;
  cell.pause_refresh();

  assert_eq!(task.await.unwrap().unwrap_err().kind, crate::error::ErrorKind::Superseded);
  opening.wait_closed().await;
  assert!(cell.with(|w| Ok(w.lws_feed.is_none())).unwrap());

  // The connection is kept through a pause: the next refresh opens the feed
  // again without logging in again.
  let (synced, _stream) = refresh(&cell, &mut server, tx_sync(100, 1_000, vec![])).await;
  synced.unwrap();
  assert_eq!((server.asked("login"), server.asked("feed")), (1, 2));
  cell.close();
  crate::test_support::remove_wallet(&path);
}

/// A server whose upgrade names neither subprotocol has a feed this client
/// cannot read: the refresh fails, and the server is not polled instead.
#[tokio::test]
async fn an_upgrade_naming_neither_subprotocol_is_refused() {
  let server = server_speaking(rest_ok(), 101, &["lws.feed.v1.cbor"]).await;
  let (cell, path) = cell_for(&server);
  let error = cell.sync_once().await.unwrap_err();
  assert!(error.message.contains("agreed to none of"), "{}", error.message);
  assert_eq!((server.asked("feed"), server.asked("get_address_txs")), (1, 0));
  cell.close();
  crate::test_support::remove_wallet(&path);
}

// ----- Every test in both formats -----

/// The tests in `$tests` and `$async_tests`, in module `$module`, in `$format`.
macro_rules! tests_in {
  ($module:ident, $format:expr, [$($test:ident),* $(,)?], [$($async_test:ident),* $(,)?]) => {
    mod $module {
      use super::{Format, FORMAT};
      $(
        #[test]
        fn $test() {
          FORMAT.set($format);
          super::$test()
        }
      )*
      $(
        #[tokio::test]
        async fn $async_test() {
          FORMAT.set($format);
          super::$async_test().await
        }
      )*
    }
  };
}

/// Each test, against a server speaking msgpack as monero-lws does (the
/// client's first choice), and one speaking JSON only (the client falls back).
macro_rules! in_both_formats {
  ($tests:tt, $async_tests:tt) => {
    tests_in!(msgpack, Format::Msgpack, $tests, $async_tests);
    tests_in!(json, Format::Json, $tests, $async_tests);
  };
}

in_both_formats!(
  [
    the_history_gives_outputs_spends_and_history,
    a_pool_payment_is_pending_until_a_block_brings_it_once,
    a_transaction_sent_twice_counts_once,
    a_send_pushed_only_as_its_change_is_still_a_send,
    a_repeated_output_key_is_burnt_and_outputs_not_sent_are_kept_apart,
    of_outputs_that_share_a_key_the_largest_counts,
    a_reorganization_drops_what_was_mined_above_its_height_and_streams_on,
    an_output_past_the_last_subaddress_is_left_out_and_none_stops_the_history,
    what_only_a_fresh_history_settles_asks_for_one,
    messages_of_another_connection_or_type_are_not_applied,
    a_view_only_session_needs_the_primary_address_of_its_view_key,
  ],
  [
    the_feed_logs_in_brings_the_history_and_pushes_what_follows,
    a_push_tells_the_app_at_once_and_a_quiet_refresh_does_not,
    a_view_only_session_follows_the_feed_from_the_address_and_view_key,
    a_server_without_the_feed_is_polled,
    a_reorganization_streams_on_and_an_error_ends_the_stream_until_the_next_refresh,
    a_refused_login_fails_the_refresh,
    what_the_server_has_shows_while_a_rescan_waits_for_approval,
    what_a_polled_server_has_shows_while_a_rescan_waits_for_approval,
    a_restore_before_the_accounts_start_asks_for_a_rescan_then_reopens,
    login_and_rescan_ask_for_200_subaddresses_beyond_the_highest_handed_out,
    closing_the_wallet_closes_the_feed,
    a_feed_still_opening_when_the_server_changes_is_not_kept,
    a_pause_stops_a_feed_that_is_still_opening,
  ]
);
