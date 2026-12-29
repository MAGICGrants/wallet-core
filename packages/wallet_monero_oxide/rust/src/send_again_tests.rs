//! A send whose answer was lost: handed over again, as the same transaction and
//! no other, with its inputs kept from any other send until it is settled.

use super::*;
use crate::{
  send::tests::{signed_offline, signed_offline_twice},
  state::UNLISTED_AFTER_SECS,
};

type Shared = Arc<Mutex<Chain>>;

/// A wallet with files, synced to the node's tip, whose node gives
/// `replies` to the first broadcasts: `None` loses the reply, `""` takes it,
/// anything else refuses.
async fn wallet_and_node(replies: &[Option<&str>]) -> (Shared, Arc<WalletCell>, PathBuf) {
  let chain = Arc::new(Mutex::new(Chain {
    tip: 1999,
    broadcast_replies: replies.iter().map(|r| r.map(str::to_owned)).collect(),
    ..Default::default()
  }));
  let port = serve(daemon(chain.clone())).await;
  let (mut w, path) = saving_wallet(port);
  synced(&mut w, 1999);
  w.store().unwrap();
  (chain, WalletCell::new(Ok(w)), path)
}

/// How many times something went out, and that it was always `built`.
fn times_out(chain: &Shared, built: &crate::send::BuiltTx) -> usize {
  let hex = hex::encode(built.tx.serialize());
  let chain = chain.lock().unwrap();
  for body in &chain.broadcast_bodies {
    let body: serde_json::Value = serde_json::from_slice(body).unwrap();
    assert_eq!(body["tx_as_hex"].as_str().unwrap(), hex, "another transaction went out");
  }
  chain.broadcast_bodies.len()
}

/// The record of `built`: whether it is there unanswered, and how many inputs
/// are kept from other sends.
fn record(cell: &WalletCell, built: &crate::send::BuiltTx) -> (Option<bool>, usize) {
  let hash = hex::encode(built.hash);
  cell
    .with(|w| {
      Ok((w.data.sent.get(&hash).map(|s| s.unanswered()), w.data.pending_key_images().len()))
    })
    .unwrap()
}

/// `sent_at` and `taken_at`, this long ago.
fn age(cell: &WalletCell, built: &crate::send::BuiltTx, secs: u64) {
  let hash = hex::encode(built.hash);
  let then = crate::state::now() - secs;
  cell
    .with(|w| {
      let sent = w.data.sent.get_mut(&hash).unwrap();
      sent.sent_at = then;
      sent.taken_at = sent.taken_at.map(|_| then);
      Ok(())
    })
    .unwrap();
}

#[tokio::test]
async fn a_lost_reply_is_tried_once_more_without_a_word() {
  let (chain, cell, path) = wallet_and_node(&[None, Some("")]).await;
  let built = signed_offline();
  assert_eq!(cell.commit(&built).await, Outcome::Taken);
  assert_eq!((times_out(&chain, &built), record(&cell, &built)), (2, (Some(false), 1)));
  crate::test_support::remove_wallet(&path);
}

#[tokio::test]
async fn a_second_failure_is_told_and_there_is_no_third_attempt() {
  let (chain, cell, path) = wallet_and_node(&[None, None, Some("")]).await;
  let built = signed_offline();
  assert_eq!(cell.commit(&built).await, Outcome::Unknown);
  assert_eq!((times_out(&chain, &built), record(&cell, &built)), (2, (Some(true), 1)));
  crate::test_support::remove_wallet(&path);
}

/// The first attempt may have arrived. A server that refuses the second (or
/// says it does) does not make the inputs free to pay with again.
#[tokio::test]
async fn a_refusal_of_the_second_attempt_settles_nothing() {
  for reason in ["double spend", "rejected", "fee too low"] {
    let (chain, cell, path) = wallet_and_node(&[None, Some(reason)]).await;
    let built = signed_offline();
    assert_eq!(cell.commit(&built).await, Outcome::Unknown, "{reason}");
    assert_eq!((times_out(&chain, &built), record(&cell, &built)), (2, (Some(true), 1)));
    crate::test_support::remove_wallet(&path);
  }
}

/// Nor does there being no connection for it.
#[tokio::test]
async fn no_connection_for_the_second_attempt_is_not_never_sent() {
  let (chain, cell, path) = wallet_and_node(&[None]).await;
  let gone = cell.clone();
  chain.lock().unwrap().on_broadcast = Some(Box::new(move || {
    // A port nothing listens on.
    let port = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
    gone.init(&format!("http://127.0.0.1:{port}"), "", false).unwrap();
  }));
  let built = signed_offline();
  assert_eq!(cell.commit(&built).await, Outcome::Unknown);
  assert_eq!((times_out(&chain, &built), record(&cell, &built)), (1, (Some(true), 1)));
  crate::test_support::remove_wallet(&path);
}

#[tokio::test]
async fn without_a_connection_at_all_nothing_was_sent_and_nothing_is_kept() {
  let port = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
  let (w, path) = saving_wallet(port);
  let cell = WalletCell::new(Ok(w));
  let built = signed_offline();
  assert!(matches!(cell.commit(&built).await, Outcome::NotSent(_)));
  assert_eq!(record(&cell, &built), (None, 0));
  crate::test_support::remove_wallet(&path);
}

/// A server that keeps the connection open and never answers.
#[tokio::test]
async fn a_silent_server_does_not_hold_the_user() {
  let chain = Arc::new(Mutex::new(Chain::default()));
  let answers = daemon(chain.clone());
  let port = serve(Arc::new(move |route: &str, body: &[u8]| {
    let answer = answers(route, body);
    if route == "send_raw_transaction" {
      (crate::test_support::SILENT, vec![])
    } else {
      answer
    }
  }))
  .await;
  let (w, path) = saving_wallet(port);
  let cell = WalletCell::new(Ok(w));
  let built = signed_offline();
  assert_eq!(cell.commit(&built).await, Outcome::Unknown);
  assert_eq!((times_out(&chain, &built), record(&cell, &built)), (2, (Some(true), 1)));
  crate::test_support::remove_wallet(&path);
}

/// Days later, from the wallet file: the bytes that were signed then.
#[tokio::test]
async fn what_is_sent_again_is_what_was_signed_then() {
  let (chain, cell, path) = wallet_and_node(&[None, None, None, Some("")]).await;
  let built = signed_offline();
  let hash = hex::encode(built.hash);
  assert_eq!(cell.commit(&built).await, Outcome::Unknown);

  // The app closes and opens again.
  let (data, ..) = crate::files::open(&path, "test password", Mode::Node).unwrap();
  assert!(data.sent[&hash].unanswered());
  cell
    .with(|w| {
      w.data.sent = data.sent.clone();
      Ok(())
    })
    .unwrap();

  // The silent second attempt is part of this too.
  assert_eq!(cell.resend(&hash).await.unwrap(), Outcome::Taken);
  assert_eq!((times_out(&chain, &built), record(&cell, &built)), (4, (Some(false), 1)));
  let (data, ..) = crate::files::open(&path, "test password", Mode::Node).unwrap();
  assert!(data.sent[&hash].taken_at.is_some() && !data.sent[&hash].signed.is_empty());
  crate::test_support::remove_wallet(&path);
}

#[tokio::test]
async fn a_server_that_refuses_it_again_frees_nothing() {
  let (chain, cell, path) =
    wallet_and_node(&[None, None, Some("double spend"), Some("rejected")]).await;
  let built = signed_offline();
  assert_eq!(cell.commit(&built).await, Outcome::Unknown);
  let again = cell.resend(&hex::encode(built.hash)).await.unwrap();
  assert_eq!(again, Outcome::Unknown);
  assert_eq!((times_out(&chain, &built), record(&cell, &built)), (4, (Some(true), 1)));
  crate::test_support::remove_wallet(&path);
}

/// Only the recorded transaction goes out: not one that is not the send's, and
/// none for a send that is over.
#[tokio::test]
async fn nothing_else_can_be_sent_again() {
  let (chain, cell, path) = wallet_and_node(&[None, None]).await;
  let ([built, same_coin], other) = (signed_offline_twice(), signed_offline());
  assert_eq!(built.key_images, same_coin.key_images);
  let hash = hex::encode(built.hash);
  assert_eq!(cell.commit(&built).await, Outcome::Unknown);
  let whole = cell.with(|w| Ok(w.data.sent[&hash].clone())).unwrap();

  type Change = Box<dyn Fn(&mut SentTx)>;
  let (another, of_the_same_coin) = (other.tx.serialize(), same_coin.tx.serialize());
  let changes: Vec<(&str, Change)> = vec![
    ("another transaction", Box::new(move |s| s.signed = another.clone())),
    ("another that spends the same", Box::new(move |s| s.signed = of_the_same_coin.clone())),
    ("one cut short", Box::new(|s| s.signed.truncate(s.signed.len() - 1))),
    ("one with more after it", Box::new(|s| s.signed.push(0))),
    ("one that spends something else", Box::new(|s| s.key_images = vec!["ee".repeat(32)])),
    ("none", Box::new(|s| s.signed.clear())),
    ("a send that was mined", Box::new(|s| s.mined_at = Some(1_900))),
    ("a send given up on, with its inputs free again", Box::new(|s| s.failed = true)),
    ("a send just taken", Box::new(|s| s.taken_at = Some(crate::state::now()))),
  ];
  for (what, change) in changes {
    let mut sent = whole.clone();
    change(&mut sent);
    cell.with(|w| Ok(w.data.sent.insert(hash.clone(), sent))).unwrap();
    assert!(cell.resend(&hash).await.is_err(), "{what}");
  }
  assert!(cell.resend(&hex::encode(other.hash)).await.is_err(), "a send not in the wallet");
  assert_eq!(times_out(&chain, &built), 2, "none of them went out");
  crate::test_support::remove_wallet(&path);
}

/// It is offered only when the node has it nowhere. The node is asked for its
/// whole pool, never for this one, which would tell it whose it is.
#[tokio::test]
async fn it_is_offered_only_while_the_node_lacks_it() {
  let (chain, cell, path) = wallet_and_node(&[None, None]).await;
  let built = signed_offline();
  let hash = hex::encode(built.hash);
  assert!(!cell.lacks(&hash).await.unwrap(), "there is no such send");
  assert_eq!(cell.commit(&built).await, Outcome::Unknown);

  assert!(cell.lacks(&hash).await.unwrap());
  chain.lock().unwrap().pool = vec!["11".repeat(32), hash.clone()];
  assert!(!cell.lacks(&hash).await.unwrap(), "waiting in its pool");
  // A block the wallet has not scanned may hold it.
  chain.lock().unwrap().pool.clear();
  chain.lock().unwrap().tip = 2000;
  assert!(!cell.lacks(&hash).await.unwrap(), "perhaps mined");
  chain.lock().unwrap().tip = 1999;
  assert!(cell.lacks(&hash).await.unwrap());

  assert!(chain.lock().unwrap().tx_requests.is_empty(), "asked about by its hash");
  crate::test_support::remove_wallet(&path);
}

/// A node that just took one may keep it out of its list while it passes it on
/// privately.
#[tokio::test]
async fn one_that_was_taken_is_offered_only_after_a_while() {
  let (_chain, cell, path) = wallet_and_node(&[]).await;
  let built = signed_offline();
  let hash = hex::encode(built.hash);
  assert_eq!(cell.commit(&built).await, Outcome::Taken);
  assert!(!cell.lacks(&hash).await.unwrap());
  age(&cell, &built, UNLISTED_AFTER_SECS + 1);
  assert!(cell.lacks(&hash).await.unwrap(), "it dropped out of the node's pool");
  crate::test_support::remove_wallet(&path);
}

/// It is kept until it is deep enough that no reorganization takes it out of
/// its block, and then no longer.
#[tokio::test]
async fn it_is_kept_until_it_is_settled() {
  let (_chain, cell, path) = wallet_and_node(&[]).await;
  let built = signed_offline();
  let hash = hex::encode(built.hash);
  // The scan has what it spends, so a block without it means that it is not there.
  cell
    .with(|w| {
      w.data.outputs = built.inputs.clone();
      Ok(())
    })
    .unwrap();
  assert_eq!(cell.commit(&built).await, Outcome::Taken);
  let after = |chain_height: u64, mined: Option<u64>| {
    cell
      .with(|w| {
        w.data.txs.clear();
        if let Some(height) = mined {
          let tx = crate::state::ChainTx {
            hash: hash.clone(),
            height: Some(height),
            ..Default::default()
          };
          w.data.txs.insert(hash.clone(), tx);
        }
        w.data.synced_height = chain_height;
        w.data.settle_sent(crate::state::now(), chain_height, Some(&BTreeSet::new()));
        Ok(!w.data.sent[&hash].signed.is_empty())
      })
      .unwrap()
  };
  assert!(after(2_009, Some(2_000)), "nine deep");
  // Out of its block again, and in no pool: it can be sent again.
  assert!(after(2_009, None));
  age(&cell, &built, UNLISTED_AFTER_SECS + 1);
  let again = cell.with(|w| Ok(w.data.resendable(&hash, crate::state::now()).is_some()));
  assert!(again.unwrap());
  assert!(!after(2_020, Some(2_010)), "ten deep");
  crate::test_support::remove_wallet(&path);
}

/// Locked while the retry is on its way: the main wallet hears of it at unlock,
/// and the background copy never holds the signed transaction.
#[tokio::test(flavor = "multi_thread")]
async fn a_retry_taken_while_the_wallet_is_locked_is_known_at_unlock() {
  let chain = Arc::new(Mutex::new(Chain {
    broadcast_replies: [None, Some(String::new())].into(),
    ..Default::default()
  }));
  let port = serve(daemon(chain.clone())).await;
  let (w, path) = saving_wallet_with_copy(port);
  let key = w.background_key().unwrap();
  let cell = WalletCell::new(Ok(w));
  let locker = cell.clone();
  chain.lock().unwrap().on_broadcast = Some(Box::new(move || {
    locker.with(|w| w.start_background_mode()).unwrap();
  }));
  let built = signed_offline();
  assert_eq!(cell.commit(&built).await, Outcome::Taken);
  let signed = built.tx.serialize();
  let in_copy = copy_contents(&path, &key);
  assert!(!in_copy.windows(64).any(|w| w == &signed[..64]));
  assert!(cell.resend(&hex::encode(built.hash)).await.is_err(), "nothing goes out while locked");

  cell.with(|w| w.stop_background_mode("test password")).unwrap();
  assert_eq!((times_out(&chain, &built), record(&cell, &built)), (2, (Some(false), 1)));
  remove_with_copy(&path);
}

/// A light-wallet server: monero-lws answers a repeat its node already had with
/// "Not relayed".
#[tokio::test]
async fn a_light_wallet_server_that_had_it_already_took_it() {
  let asked = Arc::new(Mutex::new((0, vec![], (1_000, 1_000))));
  let state = asked.clone();
  let port = serve(Arc::new(move |route: &str, _: &[u8]| {
    let mut s = state.lock().unwrap();
    let (submitted, listed, (scanned, tip)): &mut (usize, Vec<String>, (u64, u64)) = &mut s;
    match route {
      "submit_raw_tx" => {
        *submitted += 1;
        if *submitted == 1 {
          return (0, vec![]);
        }
        json(serde_json::json!({"status": "OK", "reason": "Not relayed", "not_relayed": true}))
      }
      "get_address_txs" => json(serde_json::json!({
        "scanned_block_height": scanned, "start_height": 0, "blockchain_height": tip,
        "transactions": listed.iter().map(|hash| serde_json::json!({
          "hash": hash, "mempool": true, "spent_outputs": [], "receives": [],
        })).collect::<Vec<_>>(),
      })),
      _ => (404, vec![]),
    }
  }))
  .await;
  let (mut w, path) = saving_wallet(port);
  w.endpoint.as_mut().unwrap().2 = true;
  let cell = WalletCell::new(Ok(w));
  let built = signed_offline();
  let hash = hex::encode(built.hash);
  assert_eq!(cell.commit(&built).await, Outcome::Taken);
  assert_eq!((asked.lock().unwrap().0, record(&cell, &built)), (2, (Some(false), 1)));

  // And what it lists decides whether to offer it again.
  age(&cell, &built, UNLISTED_AFTER_SECS + 1);
  assert!(cell.lacks(&hash).await.unwrap());
  asked.lock().unwrap().1 = vec![hash.to_uppercase()];
  assert!(!cell.lacks(&hash).await.unwrap(), "listed as waiting");
  asked.lock().unwrap().1.clear();
  asked.lock().unwrap().2 = (999, 1_000);
  assert!(!cell.lacks(&hash).await.unwrap(), "it has a block to scan yet");
  crate::test_support::remove_wallet(&path);
}

/// The history says when nobody is known to have it, until somebody has.
#[tokio::test]
async fn the_history_tells_an_unanswered_send_from_a_pending_one() {
  let (chain, cell, path) = wallet_and_node(&[None, None]).await;
  let built = signed_offline();
  let hash = hex::encode(built.hash);
  let shown = |cell: &WalletCell| {
    cell
      .with(|w| {
        let all = w.history(false);
        let entry = all.as_array().unwrap().iter().find(|t| t["hash"] == json_str(&hash)).cloned();
        Ok(entry.map(|t| (t["isPending"].clone(), t["isUnanswered"].clone())))
      })
      .unwrap()
      .unwrap()
  };
  assert_eq!(cell.commit(&built).await, Outcome::Unknown);
  assert_eq!(shown(&cell), (true.into(), true.into()));
  // The first attempt had arrived: the next sync finds it in the pool. A send
  // from before the signed transaction was kept is never called unanswered.
  let pool = [hash.clone()].into();
  cell
    .with(|w| {
      w.data.settle_sent(crate::state::now(), 2_000, Some(&pool));
      Ok(())
    })
    .unwrap();
  assert_eq!(shown(&cell), (true.into(), false.into()));
  drop(chain);
  crate::test_support::remove_wallet(&path);
}

fn json_str(s: &str) -> serde_json::Value {
  serde_json::Value::String(s.to_owned())
}
