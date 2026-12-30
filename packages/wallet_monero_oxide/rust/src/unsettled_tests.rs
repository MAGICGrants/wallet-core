//! Sends whose end is not known: when one is given up on, and that a payment
//! made after a refused one, or one given up on, can never be mined beside it.

use super::*;
use crate::{
  send::{self, BuildInput, BuiltTx},
  error::ErrorKind,
  state::{ChainTx, POOL_LIFETIME_SECS},
};

const DAY: u64 = 24 * 60 * 60;

// ----- A light-wallet server -----

/// Lists what monero-lws would: an account's outputs and transactions in the
/// blocks from its start to where its scan is, the chain's height whatever that
/// scan has done, and the pool only if it follows one.
#[derive(Default)]
struct Lws {
  start: u64,
  scanned: u64,
  chain: u64,
  lists_pool: bool,
  /// (mined at, `get_unspent_outs` entry)
  outs: Vec<(u64, serde_json::Value)>,
  /// (mined at, or none in the pool; `get_address_txs` entry)
  txs: Vec<(Option<u64>, serde_json::Value)>,
  /// What to answer the next broadcasts: `None` loses the reply, a reason
  /// refuses. Taken once there are no more.
  replies: VecDeque<Option<&'static str>>,
  /// Run when a build asks for decoys, the last thing it waits for.
  at_decoys: Option<Box<dyn Fn() + Send>>,
}

type SharedLws = Arc<Mutex<Lws>>;

fn random_point() -> String {
  hex::encode((&random_scalar() * ED25519_BASEPOINT_TABLE).compress().to_bytes())
}

fn lws(server: SharedLws) -> Handler {
  Arc::new(move |route, body| {
    let mut s = server.lock().unwrap();
    let seen = |height: u64| (s.start..=s.scanned).contains(&height);
    let at = |entry: &serde_json::Value, height: Option<u64>| {
      let mut entry = entry.clone();
      entry["height"] = serde_json::json!(height);
      entry["mempool"] = serde_json::json!(height.is_none());
      entry["timestamp"] = serde_json::json!("2026-12-01T10:00:00Z");
      entry
    };
    match route {
      "login" => json(serde_json::json!({"new_address": false})),
      "import_wallet_request" => json(serde_json::json!({"request_fulfilled": false})),
      "get_address_txs" => {
        let listed = s.txs.iter().filter(|(height, _)| height.map_or(s.lists_pool, seen));
        json(serde_json::json!({
          "scanned_block_height": s.scanned, "start_height": s.start, "blockchain_height": s.chain,
          "transactions": listed.map(|(height, tx)| at(tx, *height)).collect::<Vec<_>>(),
        }))
      }
      "get_unspent_outs" => {
        let listed = s.outs.iter().filter(|(height, _)| seen(*height));
        json(serde_json::json!({
          "per_byte_fee": 20_000, "fee_mask": 10_000,
          "outputs": listed.map(|(height, out)| at(out, Some(*height))).collect::<Vec<_>>(),
        }))
      }
      "get_random_outs" => {
        if let Some(run) = s.at_decoys.take() {
          run();
        }
        let asked: serde_json::Value = serde_json::from_slice(body).unwrap();
        let ring = |_| {
          let decoy = |i: u64| {
            serde_json::json!({
              "global_index": (10_000 + i).to_string(),
              "public_key": random_point(), "rct": random_point(),
            })
          };
          serde_json::json!({"amount": "0", "outputs": (0..16).map(decoy).collect::<Vec<_>>()})
        };
        let rings: Vec<_> = asked["amounts"].as_array().unwrap().iter().map(ring).collect();
        json(serde_json::json!({ "amount_outs": rings }))
      }
      "submit_raw_tx" => match s.replies.pop_front() {
        None => json(serde_json::json!({"status": "OK"})),
        Some(None) => (0, vec![]),
        Some(Some(reason)) => {
          let answer = serde_json::json!({"status": "Failed", "reason": reason});
          (422, answer.to_string().into_bytes())
        }
      },
      // One without the feed.
      _ => (404, vec![]),
    }
  })
}

/// An output to subaddress `(0, minor)` of `keys`, as `get_unspent_outs` lists
/// it, and its key image.
fn output_of(
  keys: &AccountKeys,
  tx: &str,
  amount: u64,
  index: u64,
  minor: u32,
) -> (serde_json::Value, String) {
  let r = &random_scalar() * ED25519_BASEPOINT_TABLE;
  let shared = keys.output_shared_scalar(&r, 0);
  let key = &shared * ED25519_BASEPOINT_TABLE + keys.subaddress_spend_public(0, minor);
  let mut mask = b"commitment_mask".to_vec();
  mask.extend_from_slice(&shared.to_bytes());
  let commitment = Commitment::new(mscalar(&hash_to_dscalar(&mask)), amount).commit();
  let offset = shared + keys.subaddress_offset(0, minor);
  let image = keys.key_image(&mpoint(&key), &offset).unwrap();
  let out = serde_json::json!({
    "amount": amount.to_string(),
    "public_key": hex::encode(key.compress().to_bytes()),
    "index": 0,
    "global_index": index.to_string(),
    "rct": hex::encode(commitment.compress().to_bytes()),
    "tx_hash": tx,
    "tx_pub_key": hex::encode(r.compress().to_bytes()),
    "recipient": {"maj_i": 0, "min_i": minor},
  });
  (out, hex::encode(image))
}

/// A server with the account from block 1000, in step with the chain at 1999.
fn a_server() -> SharedLws {
  let server = Lws { start: 1000, scanned: 1999, chain: 1999, lists_pool: true, ..Lws::default() };
  Arc::new(Mutex::new(server))
}

/// Another with the same account and chain as `server`, honest about them.
fn another(server: &SharedLws) -> SharedLws {
  let s = server.lock().unwrap();
  let (outs, txs) = (s.outs.clone(), s.txs.clone());
  let (start, scanned, chain) = (s.start, s.scanned, s.chain);
  let other = Lws { start, scanned, chain, lists_pool: true, outs, txs, ..Lws::default() };
  Arc::new(Mutex::new(other))
}

struct Light {
  cell: Arc<WalletCell>,
  path: PathBuf,
  server: SharedLws,
  /// The key images of the 5 XMR and the 4 XMR output.
  first: String,
  second: String,
}

impl Drop for Light {
  fn drop(&mut self) {
    crate::test_support::remove_wallet(&self.path);
  }
}

/// A light wallet with 5 XMR mined at 1500, to subaddress `minor`, and 4 XMR
/// mined at 1600.
async fn light_paid_at(minor: u32) -> Light {
  let server = a_server();
  let port = serve(lws(server.clone())).await;
  let mut w = wallet(port, Some(1000));
  let path = temp_path("oxide-unsettled-test");
  w.path = path.clone();
  w.data.mode = Mode::Lws;
  let public = w.keys.public_spend_hex();
  w.files = Some(crate::files::create(&path, "pw", &w.data, &public, false).unwrap());
  let mut images = vec![];
  for (tx, amount, height, minor) in [("a1", 5 * XMR, 1500, minor), ("a2", 4 * XMR, 1600, 0)] {
    let tx = tx.repeat(32);
    let (out, image) = output_of(&w.keys, &tx, amount, height, minor);
    let mut s = server.lock().unwrap();
    s.outs.push((height, out));
    s.txs.push((Some(height), serde_json::json!({"hash": tx, "spent_outputs": []})));
    images.push(image);
  }
  w.endpoint = Some((format!("http://127.0.0.1:{port}"), String::new(), true));
  let cell = WalletCell::new(Ok(w));
  cell.sync_once().await.unwrap();
  let [first, second] = images.try_into().unwrap();
  Light { cell, path, server, first, second }
}

async fn light() -> Light {
  light_paid_at(0).await
}

impl Light {
  /// A payment of `amount` to somebody, or of everything.
  async fn build(&self, amount: u64, sweep: bool) -> BuiltTx {
    let to = random_keys(Network::Testnet).address(0, 0).unwrap().to_string();
    self.cell.build(vec![(to, amount)], sweep, 1).await.unwrap()
  }

  /// A payment of 1 XMR that the server refuses.
  async fn refused(&self) -> BuiltTx {
    let built = self.build(XMR, false).await;
    self.server.lock().unwrap().replies = [Some("fee too low")].into();
    assert_eq!(self.cell.commit(&built).await, Outcome::Refused("fee too low".to_owned()));
    built
  }

  async fn sync(&self) {
    self.cell.sync_once().await.unwrap();
  }

  async fn move_to(&self, server: &SharedLws) {
    let port = serve(lws(server.clone())).await;
    self.cell.init(&format!("http://127.0.0.1:{port}"), "", true).unwrap();
    // One whose account began later leaves the rest to its operator.
    let _ = self.cell.sync_once().await;
  }

  /// The server's chain, and its scan of the account, `blocks` and `scans` on.
  fn later(&self, blocks: u64, scans: u64) {
    let mut s = self.server.lock().unwrap();
    s.chain += blocks;
    s.scanned += scans;
  }

  /// A server with every block of this one's and without its first output.
  fn another_without_the_first(&self) -> SharedLws {
    let other = another(&self.server);
    {
      let mut s = other.lock().unwrap();
      s.outs.remove(0);
      s.txs.remove(0);
    }
    other
  }

  /// `built` as the server would list it.
  fn list(&self, built: &BuiltTx, height: Option<u64>) {
    let mut s = self.server.lock().unwrap();
    let spent = s.outs[0].1.clone();
    let tx = serde_json::json!({
      "hash": hex::encode(built.hash),
      "spent_outputs": [{
        "amount": spent["amount"], "key_image": self.first, "tx_pub_key": spent["tx_pub_key"],
        "out_index": 0, "sender": spent["recipient"],
      }],
    });
    s.txs.push((height, tx));
  }

  fn balances(&self) -> (u64, u64) {
    self.cell.with(|w| Ok((w.data.balance(), w.unlocked_balance()))).unwrap()
  }

  /// How many sends a new one has to spend an output of.
  fn ties(&self) -> usize {
    let now = crate::state::now();
    self.cell.with(|w| Ok(w.data.unsettled(now, w.daemon_height).len())).unwrap()
  }
}

fn change(cell: &WalletCell, how: impl FnOnce(&mut Wallet)) {
  let done = |w: &mut Wallet| {
    how(w);
    Ok(())
  };
  cell.with(done).unwrap();
}

/// The send `built`, as if it had gone out this much earlier.
fn age(cell: &WalletCell, built: &BuiltTx, secs: u64) {
  let earlier = |w: &mut Wallet| {
    let sent = w.data.sent.get_mut(&hex::encode(built.hash)).unwrap();
    sent.sent_at -= secs;
    sent.taken_at = sent.taken_at.map(|at| at - secs);
  };
  change(cell, earlier);
}

fn images(built: &BuiltTx) -> Vec<&String> {
  built.key_images.iter().collect()
}

fn row(cell: &WalletCell, built: &BuiltTx) -> Option<serde_json::Value> {
  entry(cell, &hex::encode(built.hash))
}

fn failed(cell: &WalletCell, built: &BuiltTx) -> bool {
  row(cell, built).unwrap()["isFailed"] == true
}

// ----- When a send is given up on -----

/// Each server here is honest, and each payment paid or about to be.
#[tokio::test]
async fn a_payment_a_light_wallet_server_cannot_show_yet_is_not_given_up_on() {
  for (what, lists_pool, scans, mined_at, aged) in [
    ("in step, and mined", true, 15, Some(2_001), 4 * DAY),
    ("its scan waits for another account's", true, 0, Some(2_001), 4 * DAY),
    ("its scan is behind, though past the send", true, 11, Some(2_012), 4 * DAY),
    ("it follows no pool", false, 30, None, DAY),
  ] {
    let light = light().await;
    light.server.lock().unwrap().lists_pool = lists_pool;
    let built = light.build(XMR, false).await;
    assert_eq!(light.cell.commit(&built).await, Outcome::Taken);
    light.list(&built, mined_at);
    light.later(30, scans);
    age(&light.cell, &built, aged);
    light.sync().await;
    assert!(!failed(&light.cell, &built), "{what}");
  }
}

#[tokio::test]
async fn one_that_has_left_every_pool_is_given_up_on() {
  let light = light().await;
  let built = light.build(XMR, false).await;
  assert_eq!(light.cell.commit(&built).await, Outcome::Taken);
  light.later(30, 30);
  age(&light.cell, &built, POOL_LIFETIME_SECS - 60);
  light.sync().await;
  assert!(!failed(&light.cell, &built));
  assert_eq!(light.balances().1, 4 * XMR, "what it spends is kept for it");
  age(&light.cell, &built, 60);
  light.sync().await;
  assert!(failed(&light.cell, &built));
  assert_eq!(light.balances(), (9 * XMR, 9 * XMR));
}

/// The new server's account began after the payment, or after what it spent.
#[tokio::test]
async fn a_server_that_cannot_know_a_payment_does_not_undo_it() {
  let light = light().await;
  let built = light.build(XMR, false).await;
  assert_eq!(light.cell.commit(&built).await, Outcome::Taken);
  let new = another(&light.server);
  {
    let mut s = new.lock().unwrap();
    (s.start, s.scanned, s.chain) = (2_100, 2_200, 2_200);
  }
  age(&light.cell, &built, 4 * DAY);
  light.move_to(&new).await;
  assert!(!failed(&light.cell, &built));

  // Seen mined before, on a server that has been over its block: confirmed.
  let hash = hex::encode(built.hash);
  change(&light.cell, |w| w.data.sent.get_mut(&hash).unwrap().mined_at = Some(2_150));
  let _ = light.cell.sync_once().await;
  let shown = row(&light.cell, &built).unwrap();
  let what = ["isFailed", "isPending", "direction", "amount", "blockHeight", "confirmations"];
  assert_eq!(
    what.map(|key| shown[key].clone()),
    [
      serde_json::json!(false),
      serde_json::json!(false),
      serde_json::json!(1),
      serde_json::json!(XMR.to_string()),
      serde_json::json!(2_150),
      serde_json::json!(51),
    ]
  );
}

/// A height far above the chain's, or a clock that was ahead: another server, or
/// the clock put right, brings the end of the wait back into reach.
#[tokio::test]
async fn a_send_made_under_a_false_height_or_time_is_given_up_on_all_the_same() {
  for (claimed, clock_ahead) in [(1 << 40, 0), (1_999, 400 * DAY)] {
    let light = light().await;
    light.server.lock().unwrap().chain = claimed;
    light.sync().await;
    let built = light.build(XMR, false).await;
    assert_eq!(light.cell.commit(&built).await, Outcome::Taken);
    let hash = hex::encode(built.hash);
    change(&light.cell, |w| w.data.sent.get_mut(&hash).unwrap().sent_at += clock_ahead);

    let honest = another(&light.server);
    honest.lock().unwrap().chain = 1_999;
    light.move_to(&honest).await;
    let recorded = |w: &mut Wallet| {
      let sent = &w.data.sent[&hash];
      Ok((sent.sent_height, sent.sent_at <= crate::state::now()))
    };
    assert_eq!(light.cell.with(recorded).unwrap(), (2_000, true));
    age(&light.cell, &built, 4 * DAY);
    light.sync().await;
    assert!(!failed(&light.cell, &built), "counted from the height that is known now");
    {
      let mut s = honest.lock().unwrap();
      (s.chain, s.scanned) = (2_009, 2_009);
    }
    light.sync().await;
    assert!(failed(&light.cell, &built));
  }
}

/// A node behind the wallet is no measure of when the wallet sent something.
#[test]
fn a_chain_that_ends_before_the_wallet_does_not_change_a_sends_height() {
  let mut w = wallet(1, Some(1000));
  w.data.synced_height = 2_000;
  let sent = SentTx { hash: "5e".repeat(32), sent_height: 1_995, ..Default::default() };
  w.data.sent.insert(sent.hash.clone(), sent);
  w.data.settle_sent(crate::state::now(), 1_500, None);
  assert_eq!(w.data.sent[&"5e".repeat(32)].sent_height, 1_995);
}

// ----- Paying again -----

/// What the server says next of what the refused payment spends.
#[derive(Clone, Copy, Debug)]
enum Then {
  StillThere,
  Gone,
  ReceivedJustNow,
}

#[tokio::test]
async fn a_payment_after_a_refused_one_can_not_be_mined_beside_it() {
  for then in [Then::StillThere, Then::Gone, Then::ReceivedJustNow] {
    let light = light().await;
    let one = light.refused().await;
    assert_eq!(images(&one), [&light.first]);
    // For the user, nothing has changed.
    assert_eq!(light.balances(), (9 * XMR, 9 * XMR), "{then:?}");
    assert!(row(&light.cell, &one).is_none());

    light.later(2, 2);
    {
      let mut s = light.server.lock().unwrap();
      match then {
        Then::StillThere => {}
        Then::Gone => {
          s.outs.remove(0);
        }
        Then::ReceivedJustNow => (s.outs[0].0, s.txs[0].0) = (2_000, Some(2_000)),
      }
    }
    light.sync().await;
    // One the wallet could not send by itself takes one that it could with it.
    let spent = match then {
      Then::StillThere => vec![&light.first],
      Then::Gone | Then::ReceivedJustNow => vec![&light.first, &light.second],
    };
    let two = light.build(XMR, false).await;
    assert_eq!(images(&two), spent, "{then:?}");
    let all = light.build(0, true).await;
    assert!(all.key_images.contains(&light.first), "{then:?}: everything");

    // Nor after the app was closed and opened.
    light.cell.with(|w| w.store()).unwrap();
    let (data, ..) = crate::files::open(&light.path, "pw", Mode::Lws).unwrap();
    change(&light.cell, |w| w.data.sent = data.sent.clone());
    let three = light.build(XMR, false).await;
    assert_eq!(images(&three), spent, "{then:?}: after a restart");

    // Once one that spends it is out, the refused one can not be mined beside
    // that either, and what is paid next is another payment.
    assert_eq!(light.cell.commit(&three).await, Outcome::Taken);
    assert_eq!(light.ties(), 0, "{then:?}");
    if spent.len() == 1 {
      assert_eq!(images(&light.build(XMR, false).await), [&light.second]);
    }
  }
}

/// Many refusals, with the server's list changing in between.
#[tokio::test]
async fn each_payment_shares_an_output_with_every_refused_one() {
  let light = light().await;
  let mut earlier: Vec<BuiltTx> = vec![];
  for round in 0..12u64 {
    light.later(3, 3);
    {
      let mut s = light.server.lock().unwrap();
      let (which, now) = ((round % 2) as usize, s.chain);
      s.outs[which].0 = if round % 3 == 0 { now } else { 1_500 };
      s.txs[which].0 = Some(1_500);
    }
    light.sync().await;
    let amount = if round % 4 == 1 { 6 * XMR } else { XMR };
    let to = random_keys(Network::Testnet).address(0, 0).unwrap().to_string();
    // It can be more than there is while one of the two is locked.
    let built = light.cell.build(vec![(to, amount)], round % 5 == 4, 1).await;
    let Ok(next) = built else { continue };
    for one in &earlier {
      assert!(one.key_images.iter().any(|i| next.key_images.contains(i)), "round {round}");
    }
    light.server.lock().unwrap().replies = [Some("no")].into();
    assert!(matches!(light.cell.commit(&next).await, Outcome::Refused(_)));
    earlier.push(next);
  }
  assert!(earlier.len() > 6);
}

/// One built while the first was on its way, from what that left.
#[tokio::test]
async fn a_payment_built_before_another_was_refused_has_to_be_built_again() {
  let light = light().await;
  let one = light.build(XMR, false).await;
  change(&light.cell, |w| w.data.outputs[0].burnt = true);
  let two = light.build(XMR, false).await;
  assert_eq!(images(&two), [&light.second]);
  light.server.lock().unwrap().replies = [Some("fee too low")].into();
  assert!(matches!(light.cell.commit(&one).await, Outcome::Refused(_)));
  assert!(matches!(light.cell.commit(&two).await, Outcome::NotSent(_)));
  assert_eq!(light.cell.with(|w| Ok(w.data.sent.len())).unwrap(), 1);
  light.sync().await;
  let again = light.build(XMR, false).await;
  assert_eq!(again.key_images, one.key_images);
  assert_eq!(light.cell.commit(&again).await, Outcome::Taken);
}

/// The fee shown before a payment is that of the payment that is built.
#[tokio::test]
async fn the_estimate_counts_what_has_to_be_spent() {
  let light = light().await;
  light.refused().await;
  light.server.lock().unwrap().outs.remove(0);
  light.sync().await;
  let to = random_keys(Network::Testnet).address(0, 0).unwrap().to_string();
  for amount in [XMR, 6 * XMR] {
    let estimate = light.cell.estimate_fee(vec![(to.clone(), amount)], 1).await.unwrap();
    let built = light.build(amount, false).await;
    assert_eq!(images(&built), [&light.first, &light.second]);
    let (more, less) = (estimate.max(built.fee), estimate.min(built.fee));
    // The rings weigh a little more or less than the ones it is counted with.
    assert!(more - less < estimate / 20, "{estimate} and {}", built.fee);
  }
}

#[tokio::test]
async fn a_refused_payment_that_turns_up_is_a_send_like_any_other() {
  for (what, height) in [("in the pool", None), ("in a block", Some(2_001))] {
    let light = light().await;
    let built = light.refused().await;
    light.list(&built, height);
    light.later(3, 3);
    light.sync().await;
    let shown = row(&light.cell, &built).expect(what);
    assert_eq!(
      (&shown["isFailed"], &shown["isPending"]),
      (&false.into(), &height.is_none().into())
    );
    assert_eq!(shown["amount"], XMR.to_string(), "{what}");
    assert_eq!(shown["destinations"][0]["address"], built.destinations[0].0, "{what}");
    let hash = hex::encode(built.hash);
    let sent = light.cell.with(|w| Ok(w.data.sent[&hash].clone())).unwrap();
    assert_eq!((&sent.tx_key, sent.refused, light.ties()), (&built.tx_key, false, 0), "{what}");
    assert_eq!(light.balances().1, 4 * XMR, "{what}");
  }
}

/// It is out, and the user, who was told that it was refused, is about to pay
/// again: they hear of it first, once, and not of what only shows a fee.
#[tokio::test]
async fn a_refused_payment_that_turned_up_is_told_of_before_the_next_is_built() {
  for height in [None, Some(2_001)] {
    let light = light().await;
    let one = light.refused().await;
    light.list(&one, height);
    light.later(2, 2);
    light.sync().await;
    let to = random_keys(Network::Testnet).address(0, 0).unwrap().to_string();
    let next = || light.cell.build(vec![(to.clone(), XMR)], false, 1);
    let told_first =
      |built: Result<BuiltTx>| built.err().map(|e| e.kind) == Some(ErrorKind::RefusedWentOut);
    // As often as it is asked, and after a restart, until they were told.
    assert!(told_first(next().await) && told_first(next().await), "{height:?}");
    light.cell.with(|w| w.store()).unwrap();
    let (data, ..) = crate::files::open(&light.path, "pw", Mode::Lws).unwrap();
    change(&light.cell, |w| w.data.sent = data.sent.clone());
    light.sync().await;
    assert!(told_first(next().await), "{height:?}: after a restart");
    assert!(light.cell.estimate_fee(vec![(to.clone(), XMR)], 1).await.is_ok());

    light.cell.with(|w| w.told_of_refused()).unwrap();
    assert_eq!(images(&next().await.unwrap()), [&light.second], "{height:?}: another payment");
    light.sync().await;
    assert!(next().await.is_ok(), "{height:?}: once");
    let (data, ..) = crate::files::open(&light.path, "pw", Mode::Lws).unwrap();
    assert!(data.sent.values().all(|sent| !sent.untold));
  }
}

/// So it is not told of if the user sent that one again and heard how it went.
#[tokio::test]
async fn a_refused_payment_that_turned_up_and_is_sent_again_is_not_told_of() {
  let light = light().await;
  let one = light.refused().await;
  light.list(&one, None);
  light.sync().await;
  assert_eq!(light.cell.commit(&one).await, Outcome::Taken);
  assert_eq!(images(&light.build(XMR, false).await), [&light.second]);
}

/// A server that says "refused" of what it, or a sync, has shown to be there.
#[tokio::test]
async fn a_refusal_of_a_send_that_a_sync_has_found_is_none() {
  let light = light().await;
  let one = light.build(XMR, false).await;
  light.list(&one, None);
  light.server.lock().unwrap().replies = [Some("fee too low")].into();
  light.sync().await;
  assert_eq!(light.cell.commit(&one).await, Outcome::Taken);
  light.sync().await;
  assert!(!failed(&light.cell, &one));
  assert_eq!(images(&light.build(XMR, false).await), [&light.second], "another payment");

  // In node mode, with the pool listed while the answer is on its way.
  let chain = Arc::new(Mutex::new(Chain {
    broadcast_refusal: Some(Some("double spend".to_owned())),
    ..Default::default()
  }));
  let port = serve(daemon(chain.clone())).await;
  let (w, path) = saving_wallet(port);
  let cell = WalletCell::new(Ok(w));
  let built = built();
  let (syncing, pool) = (cell.clone(), [hex::encode(built.hash)].into());
  chain.lock().unwrap().on_broadcast = Some(Box::new(move || {
    change(&syncing, |w| w.data.settle_sent(crate::state::now(), 2_000, Some(&pool)));
  }));
  assert_eq!(cell.commit(&built).await, Outcome::Taken);
  crate::test_support::remove_wallet(&path);
}

/// Node mode finds it in the pool or a block itself.
#[tokio::test]
async fn in_node_mode_a_refused_payment_that_turned_up_is_told_of_too() {
  let chain = Arc::new(Mutex::new(Chain { tip: 1999, ..Default::default() }));
  let (cell, hash) = wallet_with_unmined_send(&chain).await;
  change(&cell, |w| {
    let now = crate::state::now();
    w.data.sent.get_mut(&hash).unwrap().sent_at = now;
    assert!(w.data.refuse(&hash, now));
  });
  let untold = || cell.with(|w| Ok(w.data.sent[&hash].untold)).unwrap();
  cell.sync_once().await.unwrap();
  assert!(!untold());
  chain.lock().unwrap().pool = vec![hash.clone()];
  cell.sync_once().await.unwrap();
  assert!(untold());
  // Gone from the pool again, and given up on: there is nothing to tell.
  change(&cell, |w| {
    let sent = w.data.sent.get_mut(&hash).unwrap();
    (sent.sent_at, sent.taken_at) = (0, None);
  });
  chain.lock().unwrap().pool.clear();
  cell.sync_once().await.unwrap();
  assert!(!untold() && cell.with(|w| Ok(w.data.sent[&hash].failed)).unwrap());
}

/// Refused while the wallet was locked, and in a block by the unlock.
#[tokio::test(flavor = "multi_thread")]
async fn a_payment_refused_during_a_lock_that_turned_up_by_the_unlock_is_told_of_too() {
  let chain = Arc::new(Mutex::new(Chain {
    broadcast_refusal: Some(Some("double spend".to_owned())),
    ..Default::default()
  }));
  let port = serve(daemon(chain.clone())).await;
  let (w, path) = saving_wallet_with_copy(port);
  let cell = WalletCell::new(Ok(w));
  let locker = cell.clone();
  chain.lock().unwrap().on_broadcast = Some(Box::new(move || {
    locker.with(|w| w.start_background_mode()).unwrap();
  }));
  let tx = built_with_secrets();
  let hash = hex::encode(tx.hash);
  assert!(matches!(cell.commit(&tx).await, Outcome::Refused(_)));
  // The background copy scans the block that it is in.
  change(&cell, |w| {
    let at = w.data.synced_height;
    let listed =
      ChainTx { hash: hash.clone(), height: Some(at), spent: 1, received: 1, ..Default::default() };
    w.data.txs.insert(hash.clone(), listed);
    w.data.synced_height = at + 1;
    w.data.node.next_height = Some(at + 1);
    w.data.node.recent.push_back((at, "ab".repeat(32), None));
  });
  cell.with(|w| w.stop_background_mode("test password")).unwrap();
  change(&cell, |w| w.settle_sent(w.data.synced_height, Some(&BTreeSet::new())));
  let state = |w: &mut Wallet| Ok((w.data.txs.contains_key(&hash), w.data.sent[&hash].untold));
  let state = cell.with(state).unwrap();
  remove_with_copy(&path);
  assert_eq!(state, (true, true));
}

/// Each is told of once, however often a server lists it and leaves it out.
#[tokio::test]
async fn a_payment_that_was_told_of_does_not_stop_the_next_again() {
  let light = light().await;
  let one = light.refused().await;
  let to = random_keys(Network::Testnet).address(0, 0).unwrap().to_string();
  let mut stopped = 0;
  for _ in 0..6 {
    light.list(&one, None);
    light.sync().await;
    if light.cell.build(vec![(to.clone(), XMR)], false, 1).await.is_err() {
      stopped += 1;
      light.cell.with(|w| w.told_of_refused()).unwrap();
    }
    light.server.lock().unwrap().txs.pop();
    light.sync().await;
  }
  assert_eq!(stopped, 1);
}

#[tokio::test]
async fn being_told_of_one_does_not_untie_another() {
  let light = light().await;
  let one = light.build(XMR, false).await;
  assert_eq!(light.cell.commit(&one).await, Outcome::Taken);
  let two = light.refused().await;
  assert_eq!(images(&two), [&light.second]);
  let hash = hex::encode(one.hash);
  change(&light.cell, |w| {
    w.data.sent.get_mut(&hash).unwrap().untold = true;
    w.told_of_refused().unwrap();
  });
  assert_eq!(light.ties(), 1);
  assert_eq!(images(&light.build(XMR, false).await), [&light.second]);
}

#[tokio::test]
async fn nothing_is_tied_to_a_refused_payment_that_can_no_longer_be_mined() {
  // Another device spent it, and that is in a block.
  let one = light().await;
  let built = one.refused().await;
  assert_eq!(one.ties(), 1);
  let elsewhere = BuiltTx { hash: [0x77; 32], ..one.build(XMR, false).await };
  one.list(&elsewhere, Some(2_001));
  one.later(3, 3);
  one.sync().await;
  assert_eq!(one.ties(), 0);
  assert!(row(&one.cell, &built).is_none());
  assert_eq!(images(&one.build(XMR, false).await), [&one.second]);

  // No pool has it any more.
  let one = light().await;
  let built = one.refused().await;
  age(&one.cell, &built, POOL_LIFETIME_SECS - 60);
  assert_eq!(one.ties(), 1);
  age(&one.cell, &built, 60);
  assert_eq!(one.ties(), 0);
}

/// Another server knows the wallet's outputs up to the chain's end, and not the
/// one that the first server gave: there is none.
#[tokio::test]
async fn an_output_only_one_server_knew_does_not_keep_the_wallet_from_paying() {
  for minor in [0, 7] {
    for waiting in [false, true] {
      let light = light_paid_at(minor).await;
      let built = if waiting {
        let built = light.build(XMR, false).await;
        assert_eq!(light.cell.commit(&built).await, Outcome::Taken);
        age(&light.cell, &built, 4 * DAY);
        built
      } else {
        light.refused().await
      };
      let what = format!("subaddress {minor}, waiting {waiting}");
      let stands =
        |light: &Light| if waiting { !failed(&light.cell, &built) } else { light.ties() == 1 };
      // The same server saying so means nothing.
      light.server.lock().unwrap().outs.remove(0);
      light.sync().await;
      assert!(stands(&light), "{what}");

      // Nor does one whose account began later, or that is behind.
      let new = another(&light.server);
      new.lock().unwrap().start = 1_550;
      light.move_to(&new).await;
      assert!(stands(&light), "{what}: a later start");
      let new = another(&light.server);
      new.lock().unwrap().chain = 2_100;
      light.move_to(&new).await;
      assert!(stands(&light), "{what}: behind");

      // One that has the whole of it. Of an output to a subaddress it says
      // something only if it scans those.
      let new = another(&light.server);
      light.move_to(&new).await;
      assert_eq!(stands(&light), minor > 0, "{what}: the whole");
      if minor > 0 {
        let (out, _) =
          light.cell.with(|w| Ok(output_of(&w.keys, &"a3".repeat(32), 1, 9, 8))).unwrap();
        let tx = serde_json::json!({"hash": "a3".repeat(32), "spent_outputs": []});
        {
          let mut s = new.lock().unwrap();
          s.outs.push((1_400, out));
          s.txs.push((Some(1_400), tx));
        }
        light.sync().await;
        assert!(!stands(&light), "{what}: it scans them");
      }
      assert_eq!(images(&light.build(XMR, false).await), [&light.second], "{what}");
    }
  }
}

/// One that a server took is waited for as long as any other, whatever the next
/// server knows.
#[tokio::test]
async fn a_payment_just_taken_does_not_fail_because_the_next_server_lacks_its_output() {
  let light = light().await;
  let one = light.build(XMR, false).await;
  assert_eq!(light.cell.commit(&one).await, Outcome::Taken);
  light.move_to(&light.another_without_the_first()).await;
  assert!(!failed(&light.cell, &one));
  age(&light.cell, &one, POOL_LIFETIME_SECS);
  light.sync().await;
  assert!(failed(&light.cell, &one));
}

/// The next server is honest, and still scanning when the user tries to pay, or
/// does not look where the first one said that the output was. The payments that
/// this one refuses for it do not bring it back.
#[tokio::test]
async fn an_output_that_never_was_is_let_go_of_though_the_user_keeps_trying() {
  for (what, height, minor, scanned, most) in [
    ("scanning", 1_500, 0, 1_700, 0),
    ("before its account's start", 950, 0, 1_999, 3),
    ("a subaddress", 1_500, 7, 1_999, 3),
  ] {
    let light = light_paid_at(minor).await;
    {
      let mut s = light.server.lock().unwrap();
      s.start = 900;
      (s.outs[0].0, s.txs[0].0) = (height, Some(height));
    }
    light.sync().await;
    light.refused().await;
    let honest = light.another_without_the_first();
    {
      let mut s = honest.lock().unwrap();
      (s.start, s.scanned) = (1_000, scanned);
    }
    light.move_to(&honest).await;
    let try_to_pay = || async {
      let next = light.build(XMR, false).await;
      if !next.key_images.contains(&light.first) {
        return true;
      }
      honest.lock().unwrap().replies = [Some("invalid input")].into();
      assert!(matches!(light.cell.commit(&next).await, Outcome::Refused(_)));
      false
    };
    assert!(!try_to_pay().await, "{what}");
    honest.lock().unwrap().scanned = 1_999;
    light.sync().await;
    // Once a day from here on.
    let mut days = 0;
    while !try_to_pay().await {
      days += 1;
      assert!(days <= most, "{what}: still not after {days} days");
      change(&light.cell, |w| w.data.sent.values_mut().for_each(|sent| sent.sent_at -= DAY));
      light.sync().await;
    }
    assert_eq!(days, most, "{what}");
  }
}

/// The same with one that the first server took: nothing of it stays in the
/// balance.
/// Nor does a larger output that arrives every day keep it for longer.
#[tokio::test]
async fn larger_receipts_do_not_prolong_the_tie() {
  let light = light_paid_at(7).await;
  light.refused().await;
  let honest = light.another_without_the_first();
  light.move_to(&honest).await;
  let mut days = 0;
  loop {
    let next = light.build(XMR, false).await;
    if !next.key_images.contains(&light.first) {
      break;
    }
    assert!(days < 3, "still tied after {days} days");
    honest.lock().unwrap().replies = [Some("invalid input")].into();
    assert!(matches!(light.cell.commit(&next).await, Outcome::Refused(_)));
    change(&light.cell, |w| w.data.sent.values_mut().for_each(|sent| sent.sent_at -= DAY));
    days += 1;
    let tx = format!("{:02x}", 0xb0 + days).repeat(32);
    let out = light.cell.with(|w| Ok(output_of(&w.keys, &tx, (10 + days) * XMR, 5_000 + days, 0)));
    let listed = serde_json::json!({"hash": tx, "spent_outputs": []});
    {
      let mut server = honest.lock().unwrap();
      server.outs.push((1_700 + days, out.unwrap().0));
      server.txs.push((Some(1_700 + days), listed));
    }
    light.sync().await;
  }
}

#[tokio::test]
async fn the_change_of_an_output_that_never_was_is_not_counted() {
  for (what, height, minor) in [("before its start", 950, 0), ("a subaddress", 1_500, 7)] {
    let light = light_paid_at(minor).await;
    {
      let mut s = light.server.lock().unwrap();
      s.start = 900;
      (s.outs[0].0, s.txs[0].0) = (height, Some(height));
    }
    light.sync().await;
    let one = light.build(XMR, false).await;
    assert_eq!(light.cell.commit(&one).await, Outcome::Taken);
    assert_eq!(light.balances().0, 9 * XMR - XMR - one.fee);
    let honest = light.another_without_the_first();
    honest.lock().unwrap().start = 1_000;
    light.move_to(&honest).await;
    assert_eq!(light.balances(), (4 * XMR, 4 * XMR), "{what}");
  }
}

/// That it was mined is one server's word too.
#[tokio::test]
async fn a_confirmation_does_not_outlive_the_server_that_gave_it() {
  let light = light().await;
  let one = light.build(XMR, false).await;
  assert_eq!(light.cell.commit(&one).await, Outcome::Taken);
  light.list(&one, Some(2_001));
  light.later(30, 30);
  light.sync().await;
  let inputs = |light: &Light| {
    let hash = hex::encode(one.hash);
    light.cell.with(|w| Ok(w.data.sent[&hash].inputs.len())).unwrap()
  };
  assert_eq!(inputs(&light), 1, "kept, though it is deep");

  // One with every block that knows neither the payment nor what it spends.
  let honest = light.another_without_the_first();
  honest.lock().unwrap().txs.pop();
  light.move_to(&honest).await;
  assert!(!failed(&light.cell, &one), "it went out a moment ago");
  age(&light.cell, &one, 4 * DAY);
  light.sync().await;
  assert!(failed(&light.cell, &one));
}

/// One that confirmed long ago stays as it is at the next server, whether or not
/// that has the wallet's whole history.
#[tokio::test]
async fn an_old_confirmed_send_survives_a_change_of_server() {
  let light = light().await;
  let one = light.build(XMR, false).await;
  assert_eq!(light.cell.commit(&one).await, Outcome::Taken);
  light.list(&one, Some(2_001));
  light.later(500, 500);
  light.sync().await;
  age(&light.cell, &one, 90 * DAY);
  for start in [1_000, 1_550, 2_100] {
    let next = another(&light.server);
    next.lock().unwrap().start = start;
    light.move_to(&next).await;
    // One whose account began after it shows nothing from before that.
    let shown = row(&light.cell, &one);
    assert_eq!(shown.is_some(), start < 2_001, "{start}");
    if let Some(shown) = shown {
      assert_eq!((&shown["isFailed"], &shown["isPending"]), (&false.into(), &false.into()));
    }
  }
}

/// A second server that lists it settles it.
#[tokio::test]
async fn what_a_confirmed_send_spent_is_kept_until_a_second_server_lists_it() {
  let light = light().await;
  let one = light.build(XMR, false).await;
  assert_eq!(light.cell.commit(&one).await, Outcome::Taken);
  light.list(&one, Some(2_001));
  light.later(30, 30);
  light.sync().await;
  light.move_to(&another(&light.server)).await;
  let hash = hex::encode(one.hash);
  let kept = |w: &mut Wallet| Ok((w.data.sent[&hash].inputs.len(), w.data.sent[&hash].mined_at));
  assert_eq!(light.cell.with(kept).unwrap(), (0, Some(2_001)));
}

/// A server that leaves out what it had confirmed takes back its word, and the
/// wait starts from there: the payment is not at once as good as never sent.
#[tokio::test]
async fn a_confirmation_that_is_taken_back_starts_the_wait_again() {
  let light = light().await;
  let one = light.build(XMR, false).await;
  assert_eq!(light.cell.commit(&one).await, Outcome::Taken);
  light.list(&one, Some(2_001));
  light.later(2_000, 2_000);
  light.sync().await;
  age(&light.cell, &one, 400 * DAY);
  light.server.lock().unwrap().txs.pop();
  light.sync().await;
  light.sync().await;
  let shown = row(&light.cell, &one).unwrap();
  assert_eq!((&shown["isFailed"], &shown["isPending"]), (&false.into(), &true.into()));
  assert_eq!(images(&light.build(XMR, false).await), [&light.second], "its input is kept for it");
  age(&light.cell, &one, 4 * DAY);
  light.sync().await;
  assert!(failed(&light.cell, &one));
}

/// A device that starts with its clock years behind, until that is put right.
#[tokio::test]
async fn a_clock_that_was_behind_for_a_moment_changes_nothing() {
  let waiting = light().await;
  let one = waiting.build(XMR, false).await;
  assert_eq!(waiting.cell.commit(&one).await, Outcome::Taken);
  waiting.server.lock().unwrap().lists_pool = false;
  waiting.later(12, 12);
  change(&waiting.cell, |w| w.data.settle_sent(1_000, 2_012, None));
  waiting.sync().await;
  assert!(!failed(&waiting.cell, &one), "it went out a moment ago");

  // Nor one that was years ahead, once it is right again.
  for clock in [1_000, crate::state::now() + 4_000 * DAY] {
    let light = light().await;
    light.refused().await;
    change(&light.cell, |w| w.data.settle_sent(clock, 2_000, None));
    assert_eq!(light.ties(), 1, "{clock}");
  }
}

/// The two modes have a scan each, and the record in common.
#[tokio::test]
async fn a_change_of_mode_keeps_the_tie() {
  let light = light().await;
  light.refused().await;
  light.cell.with(|w| w.store()).unwrap();
  light.cell.close();
  let (data, ..) = crate::files::open(&light.path, "pw", Mode::Node).unwrap();
  assert!(data.outputs.is_empty());
  let ties = data.unsettled(crate::state::now(), 2_000);
  assert_eq!(ties.iter().flatten().map(|o| &o.key_image).collect::<Vec<_>>(), [&light.first]);
}

/// The confirmation is still open after a failure, and the user sends again.
#[tokio::test]
async fn sending_the_same_transaction_again_ends_as_it_ends() {
  let refused = || Outcome::Refused("fee too low".to_owned());
  let state = |light: &Light, built: &BuiltTx| {
    let hash = hex::encode(built.hash);
    light.cell.with(|w| Ok(w.data.sent.get(&hash).map(|s| (s.refused, s.unanswered())))).unwrap()
  };

  // Refused, and refused again: that is all there is to say.
  let one = light().await;
  let built = one.refused().await;
  one.server.lock().unwrap().replies = [Some("fee too low")].into();
  assert_eq!(one.cell.commit(&built).await, refused());
  assert_eq!((state(&one, &built), one.ties()), (Some((true, false)), 1));

  // Refused, and then without a connection: the refusal stands.
  let port = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
  one.cell.init(&format!("http://127.0.0.1:{port}"), "", true).unwrap();
  assert!(matches!(one.cell.commit(&built).await, Outcome::NotSent(_)));
  assert_eq!((state(&one, &built), one.ties()), (Some((true, false)), 1));

  // Refused, and then no answer: it may be out, and waits as any that may.
  let one = light().await;
  let built = one.refused().await;
  one.server.lock().unwrap().replies = [None, None].into();
  assert_eq!(one.cell.commit(&built).await, Outcome::Unknown);
  assert_eq!((state(&one, &built), one.ties()), (Some((false, true)), 0));
  assert_eq!(one.balances().1, 4 * XMR);

  // No answer first: a refusal, or no connection, settles nothing after that.
  one.server.lock().unwrap().replies = [Some("double spend"), Some("double spend")].into();
  assert_eq!(one.cell.commit(&built).await, Outcome::Unknown);
  assert_eq!(state(&one, &built), Some((false, true)));
  assert_eq!(one.cell.commit(&built).await, Outcome::Taken);
  assert_eq!(state(&one, &built), Some((false, false)));
}

/// Made again from its phrase over itself, the wallet still knows.
#[tokio::test]
async fn a_wallet_made_again_over_itself_keeps_the_tie() {
  let light = light().await;
  let built = light.refused().await;
  let fresh = light.cell.with(|w| {
    let spend = w.data.spend.clone();
    let view = w.data.view.clone();
    let mut fresh = WalletData::new(1, Mode::Lws, spend, view, SeedRecord::None, Some(1000));
    fresh.root = w.data.root.clone();
    Ok((fresh, w.keys.public_spend_hex()))
  });
  let (fresh, public) = fresh.unwrap();
  let again = crate::files::with_records_there(&light.path, fresh, &public).unwrap();
  let ties = again.unsettled(crate::state::now(), 2_000);
  assert_eq!(ties.iter().flatten().map(|o| &o.key_image).collect::<Vec<_>>(), [&light.first]);
  assert!(again.sent[&hex::encode(built.hash)].refused);
}

/// Node mode gives up after minutes, and the network can still have it: the next
/// payment asks for the same outputs again, in the ring that was chosen then.
#[tokio::test]
async fn in_node_mode_the_next_payment_spends_what_one_given_up_on_did() {
  let chain = Arc::new(Mutex::new(Chain { tip: 1999, ..Default::default() }));
  let (cell, hash) = wallet_with_unmined_send(&chain).await;
  let image = cell.with(|w| Ok(w.data.sent[&hash].key_images[0].clone())).unwrap();
  let ring: Vec<u64> = (3_999_990..4_000_006).collect();
  change(&cell, |w| {
    w.data.rings.insert(image.clone(), ring.clone());
    // A moment ago, as far as the network's pools go.
    w.data.sent.get_mut(&hash).unwrap().sent_at = crate::state::now() - 1_000;
  });
  cell.sync_once().await.unwrap();
  assert!(cell.with(|w| Ok(w.data.sent[&hash].failed)).unwrap());

  // Even if the node has since said that the output came later than that.
  let input = |w: &mut Wallet| {
    w.data.outputs[0].unlock_height = 9_000;
    let to = w.keys.address(0, 3)?.to_string();
    w.build_input(&[(to, XMR)], false, FeeRate::new(20_000, 10_000).unwrap())
  };
  let input = cell.with(input).unwrap();
  assert_eq!(input.candidates.len(), 1);
  let (chosen, _) = send::select(&input).unwrap();
  let other = &input.candidates[0].key_image;
  assert_eq!(chosen.iter().map(|o| &o.key_image).collect::<Vec<_>>(), [&image, other]);
  assert_eq!(input.rings[&image], ring);
}

// ----- Which outputs that takes -----

fn input_with(w: &mut Wallet, unsettled: Vec<Vec<OwnedOutput>>, sweep: bool) -> BuildInput {
  w.daemon_height = 2_000;
  let to = w.keys.address(0, 3).unwrap().to_string();
  let rate = FeeRate::new(20_000, 10_000).unwrap();
  let mut input = w.build_input(&[(to, XMR)], sweep, rate).unwrap();
  input.unsettled = unsettled;
  input
}

#[test]
fn as_few_outputs_as_will_do_settle_the_earlier_sends() {
  let mut w = wallet(1, Some(1000));
  synced(&mut w, 1999);
  let coin = |amount: u64| owned(&w.keys, &"cc".repeat(32), amount * XMR, 1_500, amount);
  let (a, b, c) = (coin(3), coin(7), coin(9));
  let amounts =
    |outputs: &[OwnedOutput]| outputs.iter().map(|o| o.amount / XMR).collect::<Vec<_>>();
  let mut chosen = |unsettled: Vec<Vec<OwnedOutput>>, sweep: bool| {
    amounts(&send::select(&input_with(&mut w, unsettled, sweep)).unwrap().0)
  };
  // The wallet itself has 5 and 2. The larger goes with one that it could not
  // send by itself.
  assert_eq!(chosen(vec![], false), [5]);
  assert_eq!(chosen(vec![vec![a.clone()]], false), [3, 5]);
  assert_eq!(chosen(vec![vec![a.clone(), b.clone()]], false), [7, 5]);
  // One that both spent settles both.
  let both = vec![vec![a.clone(), b.clone()], vec![c.clone(), a.clone()]];
  assert_eq!(chosen(both.clone(), false), [3, 5]);
  assert_eq!(chosen(vec![vec![b.clone()], vec![c.clone()]], false), [9, 7, 5]);
  assert_eq!(chosen(both, true), [3, 5, 2]);

  // One the wallet can send anyway goes before one it can not.
  let own = w.data.outputs[1].clone();
  let input = input_with(&mut w, vec![vec![own, c.clone()]], false);
  assert_eq!(amounts(&send::select(&input).unwrap().0), [2]);
  // Even one that settles more of them.
  let own = w.data.outputs[1].clone();
  let input = input_with(&mut w, vec![vec![own, c.clone()], vec![c.clone()]], false);
  assert_eq!(amounts(&send::select(&input).unwrap().0), [2, 9]);

  // It is spent even if it is worth less than that costs, and with nothing else
  // there to pay with.
  let dust = OwnedOutput { amount: 1, ..a };
  let input = input_with(&mut w, vec![vec![dust.clone()]], true);
  let chosen: Vec<u64> = send::select(&input).unwrap().0.iter().map(|o| o.amount).collect();
  assert_eq!(chosen, [1, 5 * XMR, 2 * XMR]);
  w.data.outputs.clear();
  let input = input_with(&mut w, vec![vec![b]], false);
  assert_eq!(amounts(&send::select(&input).unwrap().0), [7]);
  let input = input_with(&mut w, vec![vec![dust]], false);
  assert!(send::select(&input).is_err());
}

/// What the wallet's own list has of such an output is used where it can be sent
/// from there, or where another of the same key is worth more.
#[test]
fn a_kept_output_gives_way_to_a_better_one_of_its_key() {
  let mut w = wallet(1, Some(1000));
  synced(&mut w, 1999);
  let kept = w.data.outputs[0].clone();
  let sent = SentTx {
    hash: "5e".repeat(32),
    key_images: vec![kept.key_image.clone()],
    inputs: vec![kept.as_input()],
    sent_at: crate::state::now(),
    failed: true,
    refused: true,
    given_up_at: Some(crate::state::now()),
    ..Default::default()
  };
  w.data.sent.insert(sent.hash.clone(), sent);
  let mut used = |change: &dyn Fn(&mut OwnedOutput)| {
    w.data.outputs[0] = kept.clone();
    change(&mut w.data.outputs[0]);
    let ties = w.data.unsettled(crate::state::now(), 2_000);
    (ties[0][0].global_index, ties[0][0].amount)
  };
  // Moved by a reorganization.
  assert_eq!(used(&|o| o.global_index = 77), (77, kept.amount));
  // Said to be locked, and somewhere else.
  assert_eq!(
    used(&|o| (o.global_index, o.unlock_height) = (77, 3_000)),
    (kept.global_index, kept.amount)
  );
  // The same key again, for more: spending the kept one would lose that.
  assert_eq!(
    used(&|o| (o.global_index, o.unlock_height, o.amount) = (77, 3_000, 9 * XMR)),
    (77, 9 * XMR)
  );
}

/// One from before outputs were kept with a send, or from an earlier app, gets
/// them from what the scan has, while it waits.
#[test]
fn a_record_without_its_outputs_gets_them() {
  let mut w = wallet(1, Some(1000));
  synced(&mut w, 1999);
  let hash = "5e".repeat(32);
  let sent = SentTx {
    hash: hash.clone(),
    key_images: vec![w.data.outputs[1].key_image.clone()],
    sent_at: crate::state::now(),
    sent_height: 1_999,
    ..Default::default()
  };
  w.data.sent.insert(hash.clone(), sent);
  w.data.settle_sent(crate::state::now(), 2_000, Some(&BTreeSet::new()));
  assert_eq!(w.data.sent[&hash].inputs[0].global_index, w.data.outputs[1].global_index);
  // And lets go of them once it is deep enough.
  let listed = |height| ChainTx { hash: hash.clone(), height: Some(height), ..Default::default() };
  for (height, kept) in [(1_991, 1), (1_990, 0)] {
    w.data.txs.insert(hash.clone(), listed(height));
    w.settle_sent(2_000, Some(&BTreeSet::new()));
    assert_eq!(w.data.sent[&hash].inputs.len(), kept, "mined at {height}");
  }
}

// ----- A lock during a build -----

#[tokio::test]
async fn a_payment_the_lock_came_before_is_not_signed() {
  let light = light().await;
  let cell = Arc::clone(&light.cell);
  light.server.lock().unwrap().at_decoys = Some(Box::new(move || {
    cell
      .with(|w| {
        w.keys.forget_spend();
        Ok(())
      })
      .unwrap();
  }));
  let to = random_keys(Network::Testnet).address(0, 0).unwrap().to_string();
  let error = light.cell.build(vec![(to, XMR)], false, 1).await.err().expect("not signed");
  assert_eq!(error.message, "wallet has no spend key");
}
