//! Node mode against a mock daemon: nodes behind the wallet, a chain that
//! changes under it, another network, payments found by the scan, lost and
//! refused broadcasts, the settling of unmined sends, and the pool.

use super::*;
use std::{
  path::PathBuf,
  sync::{Arc, Mutex},
};

use curve25519_dalek::constants::ED25519_BASEPOINT_TABLE;

use monero_wallet::{
  ed25519::{Commitment, CompressedPoint},
  ringct::{EncryptedAmount, PrunedRctProofs, RctBase, RctType},
  transaction::Output,
};

use crate::{
  keys::{hash_to_dscalar, mpoint, mscalar, AccountKeys},
  state::{Mode, NewSeed, SeedRecord, SentTx, WalletData},
  test_support::{json, random_keys, random_scalar, serve, serve_counting, temp_path, Handler},
  wallet::{Outcome, Wallet, WalletCell},
};

// ----- Just enough epee for `get_blocks.bin` -----

fn varint(n: u64) -> Vec<u8> {
  if n < 1 << 6 {
    vec![(n << 2) as u8]
  } else if n < 1 << 14 {
    (((n << 2) | 1) as u16).to_le_bytes().to_vec()
  } else if n < 1 << 30 {
    (((n << 2) | 2) as u32).to_le_bytes().to_vec()
  } else {
    ((n << 2) | 3).to_le_bytes().to_vec()
  }
}
fn field(name: &str, kind: u8, value: Vec<u8>) -> Vec<u8> {
  let mut f = vec![name.len() as u8];
  f.extend_from_slice(name.as_bytes());
  f.push(kind);
  f.extend(value);
  f
}
fn object(fields: Vec<Vec<u8>>) -> Vec<u8> {
  let mut o = varint(fields.len() as u64);
  for f in fields {
    o.extend(f);
  }
  o
}
fn string(s: &[u8]) -> Vec<u8> {
  let mut v = varint(s.len() as u64);
  v.extend_from_slice(s);
  v
}
fn objects(items: Vec<Vec<u8>>) -> Vec<u8> {
  let mut v = varint(items.len() as u64);
  for i in items {
    v.extend(i);
  }
  v
}
fn u64s(items: &[u64]) -> Vec<u8> {
  let mut v = varint(items.len() as u64);
  for i in items {
    v.extend_from_slice(&i.to_le_bytes());
  }
  v
}
fn root(fields: Vec<Vec<u8>>) -> Vec<u8> {
  let mut r = b"\x01\x11\x01\x01\x01\x01\x02\x01".to_vec();
  r.push(1);
  r.extend(object(fields));
  r
}
const STRING: u8 = 10;
const OBJECT_ARRAY: u8 = 12 | 0x80;
const U64_ARRAY: u8 = 5 | 0x80;

/// A `get_blocks.bin` answer: miner-transaction-only blocks, each with the
/// first RingCT index it claims.
fn blocks_bin(blocks: &[(Block, u64)]) -> Vec<u8> {
  let entries = blocks
    .iter()
    .map(|(b, _)| object(vec![field("block", STRING, string(&b.serialize()))]))
    .collect();
  let indices = blocks
    .iter()
    .map(|(b, first)| {
      let n = b.miner_transaction().prefix().outputs.len() as u64;
      let idx: Vec<u64> = (0..n).map(|i| first + i).collect();
      object(vec![field(
        "indices",
        OBJECT_ARRAY,
        objects(vec![object(vec![field("indices", U64_ARRAY, u64s(&idx))])]),
      )])
    })
    .collect();
  root(vec![
    field("status", STRING, string(b"OK")),
    field("blocks", OBJECT_ARRAY, objects(entries)),
    field("output_indices", OBJECT_ARRAY, objects(indices)),
  ])
}

/// What a mock block's miner transaction pays: its public key `R` and the
/// output's one-time key.
type Payment = ([u8; 32], [u8; 32]);

/// The miner reward every mock block pays.
const REWARD: u64 = 600_000_000_000;

/// A payment to `keys`' subaddress `(0, index)` (0: the primary address):
/// `P = Hs(8 v R || 0) G + D`, for a random `R`.
fn payment_to(keys: &AccountKeys, index: u32) -> Payment {
  let r = &random_scalar() * ED25519_BASEPOINT_TABLE;
  let shared = keys.output_shared_scalar(&r, 0);
  let key = &shared * ED25519_BASEPOINT_TABLE + keys.subaddress_spend_public(0, index);
  (r.compress().to_bytes(), key.compress().to_bytes())
}

/// A block whose miner transaction pays one RingCT output: `payment`, or to
/// no one we know.
fn fake_block(height: usize, previous: [u8; 32], payment: Option<Payment>) -> Block {
  let g = curve25519_dalek::constants::ED25519_BASEPOINT_POINT.compress().to_bytes();
  let (tx_public, key) = payment.unwrap_or((g, g));
  let mut extra = vec![1u8];
  extra.extend_from_slice(&tx_public);
  let tx = Transaction::V2 {
    prefix: TransactionPrefix {
      additional_timelock: Timelock::Block(height + 60),
      inputs: vec![Input::Gen(height)],
      outputs: vec![Output {
        amount: Some(REWARD),
        key: CompressedPoint::from(key),
        view_tag: None,
      }],
      extra,
    },
    proofs: None,
  };
  Block::new(
    BlockHeader {
      hardfork_version: 16,
      hardfork_signal: 16,
      timestamp: 1_700_000_000 + height as u64,
      previous,
      nonce: 0,
    },
    tx,
    vec![],
  )
  .unwrap()
}

fn requested_start(body: &[u8]) -> u64 {
  u64::from_le_bytes(body[32..40].try_into().unwrap())
}

fn requested_count(body: &[u8]) -> u64 {
  u64::from_le_bytes(body[body.len() - 8..].try_into().unwrap())
}

fn json_rpc_method(body: &[u8]) -> (String, serde_json::Value) {
  let v: serde_json::Value = serde_json::from_slice(body).unwrap_or(serde_json::Value::Null);
  if v.is_array() {
    return ("batch".into(), v);
  }
  (v["method"].as_str().unwrap_or("").to_owned(), v["params"].clone())
}

/// The hash the mock reports for block `n` (and the wallet remembers).
fn h(n: u64) -> String {
  hex::encode(monero_wallet::primitives::keccak256([n.to_le_bytes()]))
}

/// The first RingCT index of block `n` on the mock's chain: one per block.
fn ringct_at(n: u64) -> u64 {
  1_000_000 + n
}

/// The hash of block `n` on the branch a reorganization switched to.
fn h_alt(n: u64) -> String {
  h(n + 1_000_000_000)
}

/// What the mock daemon does.
#[derive(Default)]
struct Chain {
  tip: u64,
  /// The node's chain differs from `h(n)` above this height (`h_alt`): a
  /// reorganization the wallet has not seen.
  reorg_above: Option<u64>,
  /// Called once, at the first block hash request: the wallet's state moving
  /// while a sync waits on the node.
  on_hash: Option<Box<dyn FnOnce() + Send>>,
  /// Added to every block's claimed first RingCT index.
  ringct_shift: u64,
  /// What the miner transaction of these blocks pays.
  payments: std::collections::BTreeMap<u64, Payment>,
  /// Block hash requests (other than the genesis block) fail.
  fail_hashes: bool,
  /// Block 0 is not testnet's genesis block.
  wrong_genesis: bool,
  /// The first block served builds on this, not on `h(start - 1)`.
  first_previous: Option<[u8; 32]>,
  /// `get_blocks.bin` start heights asked for.
  starts: Vec<u64>,
  /// The first request for the batch starting here loses its connection, as
  /// monerod drops one over its per-address limit.
  drop_once: Option<u64>,
  /// Called once, at the first `get_blocks.bin` request: the wallet's state
  /// moving while its blocks download.
  on_blocks: Option<Box<dyn FnOnce() + Send>>,
  /// Hashes of the blocks served, which replace `h(n)` from then on.
  served: std::collections::BTreeMap<u64, [u8; 32]>,
  /// `send_raw_transaction`: `None` loses the reply, `Some(reason)` refuses.
  broadcast_refusal: Option<Option<String>>,
  /// What the next broadcasts get instead, in turn: `None` loses the reply,
  /// `Some("")` takes it, `Some(reason)` refuses.
  broadcast_replies: std::collections::VecDeque<Option<String>>,
  broadcasts: usize,
  /// What each broadcast asked for.
  broadcast_bodies: Vec<Vec<u8>>,
  /// Called once, while the first broadcast is with the node (it has the
  /// transaction; its answer has not gone back): the app locking or closing
  /// the wallet meanwhile.
  on_broadcast: Option<Box<dyn FnOnce() + Send>>,
  /// `get_transaction_pool_hashes`.
  pool: Vec<String>,
  /// `get_transactions`: what it serves for each pool transaction, by hash.
  /// A hash not here is missing, as one that left the pool.
  pool_txs: std::collections::BTreeMap<String, serde_json::Value>,
  /// The hashes each `get_transactions` request asked for.
  tx_requests: Vec<Vec<String>>,
}

/// The hash block `n` builds on: the block served below it, else `h(n - 1)`.
/// Batches downloaded side by side can arrive out of order, so a gap above
/// the highest block served is filled first, as its batch would have been.
fn previous_of(c: &mut Chain, n: u64) -> [u8; 32] {
  let before = n - 1;
  if let Some(hash) = c.served.get(&before) {
    return *hash;
  }
  let Some((&last, &hash)) = c.served.range(..before).next_back() else {
    return hex::decode(h(before)).unwrap().try_into().unwrap();
  };
  let mut previous = hash;
  for m in last + 1..=before {
    previous = fake_block(m as usize, previous, c.payments.get(&m).copied()).hash();
    c.served.insert(m, previous);
  }
  previous
}

fn daemon(chain: Arc<Mutex<Chain>>) -> Handler {
  Arc::new(move |route, body| {
    let mut c = chain.lock().unwrap();
    match route {
      "get_height" => json(serde_json::json!({"height": c.tip + 1, "status": "OK"})),
      "json_rpc" => match json_rpc_method(body) {
        (m, _) if m == "batch" => json(serde_json::json!([])),
        (m, p) if m == "on_get_block_hash" => {
          let n = p[0].as_u64().unwrap();
          if n == 0 {
            let genesis = if c.wrong_genesis { h(0) } else { TESTNET_GENESIS.to_owned() };
            return json(serde_json::json!({"jsonrpc": "2.0", "id": 0, "result": genesis}));
          }
          if c.fail_hashes {
            return (500, vec![]);
          }
          if let Some(hook) = c.on_hash.take() {
            hook();
          }
          let hash = match (c.served.get(&n), c.reorg_above) {
            (Some(served), _) => hex::encode(served),
            (None, Some(fork)) if n > fork => h_alt(n),
            (None, _) => h(n),
          };
          json(serde_json::json!({"jsonrpc": "2.0", "id": 0, "result": hash}))
        }
        other => panic!("unexpected {other:?}"),
      },
      "get_blocks.bin" => {
        let start = requested_start(body) as usize;
        let count = requested_count(body) as usize;
        c.starts.push(start as u64);
        if let Some(hook) = c.on_blocks.take() {
          hook();
        }
        if c.drop_once == Some(start as u64) {
          c.drop_once = None;
          return (0, vec![]);
        }
        let mut previous = match c.first_previous.take() {
          Some(previous) => previous,
          None => previous_of(&mut c, start as u64),
        };
        let mut blocks = vec![];
        for n in start..start + count {
          let b = fake_block(n, previous, c.payments.get(&(n as u64)).copied());
          previous = b.hash();
          c.served.insert(n as u64, previous);
          blocks.push((b, ringct_at(n as u64) + c.ringct_shift));
        }
        (200, blocks_bin(&blocks))
      }
      "send_raw_transaction" => {
        c.broadcasts += 1;
        c.broadcast_bodies.push(body.to_vec());
        if let Some(hook) = c.on_broadcast.take() {
          hook();
        }
        // monerod's full answer; monero-daemon-rpc reads every field.
        let answer = |status: &str, reason: &str, double_spend: bool| {
          json(serde_json::json!({
            "status": status, "reason": reason, "double_spend": double_spend,
            "fee_too_low": false, "invalid_input": false, "invalid_output": false,
            "low_mixin": false, "not_relayed": false, "overspend": false, "too_big": false,
            "too_few_outputs": false,
          }))
        };
        let reply = match c.broadcast_replies.pop_front() {
          Some(reply) => reply,
          None => c.broadcast_refusal.clone().unwrap_or_else(|| Some(String::new())),
        };
        match reply.as_deref() {
          None => (0, vec![]),
          Some("") => answer("OK", "", false),
          Some(reason) => answer("Failed", reason, true),
        }
      }
      "get_transaction_pool_hashes" => {
        json(serde_json::json!({"status": "OK", "tx_hashes": c.pool.clone()}))
      }
      "get_transactions" => {
        let asked: Vec<String> = serde_json::from_slice::<serde_json::Value>(body).unwrap()
          ["txs_hashes"]
          .as_array()
          .unwrap()
          .iter()
          .map(|hash| hash.as_str().unwrap().to_owned())
          .collect();
        c.tx_requests.push(asked.clone());
        let (found, missed): (Vec<_>, Vec<_>) =
          asked.into_iter().partition(|hash| c.pool_txs.contains_key(hash));
        let txs: Vec<_> = found.iter().map(|hash| c.pool_txs[hash].clone()).collect();
        json(serde_json::json!({"status": "OK", "txs": txs, "missed_tx": missed}))
      }
      other => panic!("unexpected route {other}"),
    }
  })
}

// ----- Wallets -----

fn wallet(port: u16, restore: Option<u64>) -> Wallet {
  let keys = random_keys(Network::Testnet);
  let spend = keys.secret_spend_bytes().map(|s| Zeroizing::new(hex::encode(*s)));
  let view = Zeroizing::new(keys.secret_view_hex());
  let mut data = WalletData::new(1, Mode::Node, spend, view, SeedRecord::None, restore);
  data.root = Some(std::sync::Arc::new(crate::file::random_root()));
  Wallet {
    path: PathBuf::from("/nonexistent/node-test-wallet"),
    keys,
    data,
    files: None,
    copy_key: None,
    notes: vec![],
    background_mode: false,
    daemon_height: 0,
    lws_logged_in: false,
    lws_fees: None,
    lws_feed: None,
    ca_pem: None,
    endpoint: Some((format!("http://127.0.0.1:{port}"), String::new(), false)),
    conn: None,
    connected: false,
    paused: false,
    pool: Default::default(),
    scanner: None,
    _lock: crate::file::Lock::none(),
    network: tokio::sync::watch::Sender::new(0),
    for_main: Default::default(),
  }
}

/// An output whose key opens with the wallet's spend key.
fn owned(keys: &AccountKeys, tx: &str, amount: u64, height: u64, global_index: u64) -> OwnedOutput {
  let offset = random_scalar();
  let spend = dscalar(*keys.secret_spend_bytes().unwrap()).unwrap();
  let key = mpoint(&(&(spend + offset) * ED25519_BASEPOINT_TABLE));
  OwnedOutput {
    tx: tx.to_owned(),
    index_in_tx: 0,
    global_index,
    amount,
    height: Some(height),
    unlock_height: height + 10,
    account: 0,
    subaddress: 0,
    output_key: hex::encode(key.compress().to_bytes()),
    key_offset: Zeroizing::new(hex::encode(offset.to_bytes())),
    mask: Zeroizing::new(hex::encode(random_scalar().to_bytes())),
    key_image: hex::encode(keys.key_image(&key, &offset).unwrap()),
    kind: Default::default(),
    time_lock: 0,
    spent: None,
    burnt: false,
    spend_candidates: vec![],
  }
}

/// A wallet restored at 1000 that has scanned to `last`, remembering the
/// mock's hashes, with two outputs.
fn synced(w: &mut Wallet, last: u64) {
  w.data.node.recent.clear();
  for height in (last + 1 - RECENT_BLOCKS as u64)..=last {
    w.data.node.recent.push_back((height, h(height), Some(ringct_at(height))));
  }
  w.data.node.next_height = Some(last + 1);
  w.data.node.next_ringct_index = Some(ringct_at(last + 1));
  w.data.synced_height = last + 1;
  let a = owned(&w.keys, &"aa".repeat(32), 5_000_000_000_000, 1500, 4_000_000);
  let b = owned(&w.keys, &"bb".repeat(32), 2_000_000_000_000, 1900, 4_000_100);
  w.data.outputs = vec![a, b];
}

async fn synced_cell(chain: &Arc<Mutex<Chain>>) -> Arc<WalletCell> {
  let port = serve(daemon(chain.clone())).await;
  let mut w = wallet(port, Some(1000));
  synced(&mut w, 1999);
  WalletCell::new(Ok(w))
}

/// (restore height, next height, next RingCT index, newest block, outputs)
type Cursor = (Option<u64>, Option<u64>, Option<u64>, Option<u64>, usize);

fn cursor(cell: &WalletCell) -> Cursor {
  cell
    .with(|w| {
      Ok((
        w.data.restore_height,
        w.data.node.next_height,
        w.data.node.next_ringct_index,
        w.data.node.recent.back().map(|r| r.0),
        w.data.outputs.len(),
      ))
    })
    .unwrap()
}

const UNTOUCHED: Cursor = (Some(1000), Some(2000), Some(1_002_000), Some(1999), 2);

// ----- Tests -----

#[test]
fn genesis_hashes_are_monero_s() {
  // cryptonote_config.h: the genesis transaction and nonce of each network;
  // the block is version 1.0, time 0, no parent (generate_genesis_block).
  const MAIN_AND_TEST_TX: &str = "013c01ff0001ffffffffffff03029b2e4c0281c0b02e7c53291a94d1d0cbff8883f8024f5142ee494ffbbd08807121017767aafcde9be00dcfd098715ebcf7f410daebc582fda69d24a28e9d0bc890d1";
  const STAGE_TX: &str = "013c01ff0001ffffffffffff0302df5d56da0c7d643ddd1ce61901c7bdc5fb1738bfe39fbe69c28a3a7032729c0f2101168d0c4ca86fb55a4cf6a36d31431be1c53a3bd7411bb24e8832410289fa6f3b";
  for (tx, nonce, expected) in [
    (MAIN_AND_TEST_TX, 10_000, MAINNET_GENESIS),
    (MAIN_AND_TEST_TX, 10_001, TESTNET_GENESIS),
    (STAGE_TX, 10_002, STAGENET_GENESIS),
  ] {
    let bytes = hex::decode(tx).unwrap();
    let tx = Transaction::read(&mut bytes.as_slice()).unwrap();
    let header = BlockHeader {
      hardfork_version: 1,
      hardfork_signal: 0,
      timestamp: 0,
      previous: [0; 32],
      nonce,
    };
    let block = Block::new(header, tx, vec![]).unwrap();
    assert_eq!(hex::encode(block.hash()), expected);
  }
}

#[tokio::test]
async fn a_node_one_block_behind_changes_nothing() {
  let chain = Arc::new(Mutex::new(Chain { tip: 1998, ..Default::default() }));
  let cell = synced_cell(&chain).await;
  cell.sync_once().await.unwrap();
  assert_eq!(cursor(&cell), UNTOUCHED);
  assert!(chain.lock().unwrap().starts.is_empty());
}

#[tokio::test]
async fn a_node_far_behind_is_waited_for_then_followed() {
  let chain = Arc::new(Mutex::new(Chain { tip: 1699, ..Default::default() }));
  let cell = synced_cell(&chain).await;
  cell.sync_once().await.unwrap();
  assert_eq!(cursor(&cell), UNTOUCHED, "nothing in common to compare: wait");

  chain.lock().unwrap().tip = 2100;
  cell.sync_once().await.unwrap();
  let (restore, next, ringct, newest, outputs) = cursor(&cell);
  assert_eq!(
    (restore, next, ringct, newest, outputs),
    (Some(1000), Some(2101), Some(ringct_at(2101)), Some(2100), 2)
  );
  assert_eq!(chain.lock().unwrap().starts.first(), Some(&2000));
}

#[tokio::test]
async fn a_node_behind_the_wallet_does_not_lock_its_outputs() {
  // The wallet has scanned to 1999. Its outputs unlock at 1510 and 1910.
  let chain = Arc::new(Mutex::new(Chain { tip: 1699, ..Default::default() }));
  let cell = synced_cell(&chain).await;
  let figures = |cell: &WalletCell| {
    cell.with(|w| Ok((w.daemon_height, w.unlocked_balance(), w.data.balance()))).unwrap()
  };
  // Before any node has answered.
  assert_eq!(figures(&cell), (0, 7_000_000_000_000, 7_000_000_000_000));

  // A node still syncing, below the second output's unlock height.
  cell.sync_once().await.unwrap();
  assert_eq!(figures(&cell), (1700, 7_000_000_000_000, 7_000_000_000_000));
}

#[tokio::test]
async fn a_failed_call_while_behind_leaves_the_wallet_as_it_was() {
  let chain = Arc::new(Mutex::new(Chain { tip: 1899, fail_hashes: true, ..Default::default() }));
  let cell = synced_cell(&chain).await;
  assert!(cell.sync_once().await.is_err());
  assert_eq!(cursor(&cell), UNTOUCHED);

  {
    let mut c = chain.lock().unwrap();
    c.fail_hashes = false;
    c.tip = 2050;
  }
  cell.sync_once().await.unwrap();
  assert_eq!(cursor(&cell).1, Some(2051));
}

#[tokio::test]
async fn a_batch_that_does_not_build_on_the_wallet_is_refused() {
  let chain = Arc::new(Mutex::new(Chain {
    tip: 2000,
    first_previous: Some([0x77; 32]),
    ..Default::default()
  }));
  let cell = synced_cell(&chain).await;
  let error = cell.sync_once().await.unwrap_err().message;
  assert!(error.contains("chain changed"), "{error}");
  assert_eq!(cursor(&cell), UNTOUCHED);
}

#[tokio::test]
async fn a_first_batch_that_fails_its_check_downloads_nothing_else() {
  let chain = Arc::new(Mutex::new(Chain {
    tip: 2900,
    first_previous: Some([0x77; 32]),
    ..Default::default()
  }));
  let cell = synced_cell(&chain).await;
  let error = cell.sync_once().await.unwrap_err().message;
  assert!(error.contains("chain changed"), "{error}");
  assert_eq!(chain.lock().unwrap().starts, [2000]);
}

#[tokio::test]
async fn a_send_uses_only_what_the_node_unlocks() {
  // The node at 1699, below the second output's unlock height (1910).
  let chain = Arc::new(Mutex::new(Chain { tip: 1699, ..Default::default() }));
  let cell = synced_cell(&chain).await;
  cell.sync_once().await.unwrap();
  let (shown, spendable) = cell
    .with(|w| {
      let to = w.address(0, 0)?;
      let input = w.build_input(&[(to, 1)], false, FeeRate::new(20_000, 10_000).unwrap())?;
      Ok((w.unlocked_balance(), input.candidates.iter().map(|o| o.amount).collect::<Vec<_>>()))
    })
    .unwrap();
  assert_eq!(shown, 7_000_000_000_000);
  assert_eq!(spendable, [5_000_000_000_000]);
}

#[tokio::test]
async fn a_node_on_another_network_is_refused() {
  let chain = Arc::new(Mutex::new(Chain { tip: 2100, wrong_genesis: true, ..Default::default() }));
  let cell = synced_cell(&chain).await;
  let error = cell.sync_once().await.unwrap_err().message;
  assert!(error.contains("different network"), "{error}");
  assert_eq!(cursor(&cell), UNTOUCHED);
}

#[test]
fn the_subaddress_window_stops_at_the_limit() {
  assert_eq!(window_for(150), 150 + SUBADDRESS_LOOKAHEAD);
  // Nor beyond it: `address` names none past the limit.
  assert_eq!(window_for(MAX_SUBADDRESS - 1), MAX_SUBADDRESS);
  assert_eq!(window_for(u32::MAX), MAX_SUBADDRESS);
}

#[test]
fn a_burnt_duplicate_does_not_take_the_real_outputs_spend() {
  let mut w = wallet(1, Some(1000));
  w.data.node.next_height = Some(2000);
  let real = owned(&w.keys, &"aa".repeat(32), 5_000_000_000_000, 1500, 4_000_000);
  // The duplicate repeats the real output's key, so has its key image too.
  let mut dust = real.clone();
  dust.tx = "dd".repeat(32);
  dust.global_index = 4_000_500;
  dust.amount = 1;
  dust.burnt = true;
  let image: [u8; 32] = hex::decode(&real.key_image).unwrap().try_into().unwrap();
  w.data.outputs = vec![real, dust];

  let block = BlockScan {
    height: 2000,
    hash: [1; 32],
    timestamp: 0,
    ringct_before: None,
    ringct_after: None,
    miner_tx: [2; 32],
    outputs: vec![],
    old: vec![],
    spends: vec![([3; 32], 1_000, vec![(image, vec![4_000_000])])],
  };
  let mut index = ScanIndex::new(&w.data);
  apply_block(&mut w, &mut index, block).unwrap();

  assert_eq!(
    w.data.outputs[0].spent.as_ref().map(|s| s.tx.as_str()),
    Some(hex::encode([3; 32]).as_str())
  );
  assert!(w.data.outputs[1].spent.is_none());
  assert_eq!(w.data.balance(), 0);
  assert_eq!(w.data.txs[&hex::encode([3; 32])].spent, 5_000_000_000_000);
}

/// A wallet that can save, for broadcasts (a sent transaction is saved at
/// once).
fn saving_wallet(port: u16) -> (Wallet, PathBuf) {
  let mut w = wallet(port, Some(1000));
  let path = temp_path("oxide-node-test");
  w.path = path.clone();
  let public = w.keys.public_spend_hex();
  w.files = Some(crate::files::create(&path, "test password", &w.data, &public, false).unwrap());
  (w, path)
}

fn built() -> crate::send::BuiltTx {
  let tx: Transaction = fake_block(5, [0; 32], None).miner_transaction().clone();
  crate::send::BuiltTx {
    hash: tx.hash(),
    tx,
    amount: 1,
    fee: 1,
    change: 0,
    destinations: vec![],
    key_images: vec!["ee".repeat(32)],
    inputs: vec![],
    tx_key: Zeroizing::new("00".repeat(32)),
  }
}

#[tokio::test]
async fn a_lost_broadcast_reply_is_unknown_and_the_send_is_kept() {
  let chain = Arc::new(Mutex::new(Chain { broadcast_refusal: Some(None), ..Default::default() }));
  let port = serve(daemon(chain.clone())).await;
  let (w, path) = saving_wallet(port);
  let cell = WalletCell::new(Ok(w));

  let outcome = cell.commit(&built()).await;
  crate::test_support::remove_wallet(&path);

  assert_eq!(outcome, Outcome::Unknown);
  let (sent, pending) =
    cell.with(|w| Ok((w.data.sent.len(), w.data.pending_key_images().len()))).unwrap();
  assert_eq!((sent, pending), (1, 1), "recorded: its key kept, its inputs reserved");
}

#[tokio::test]
async fn a_refused_broadcast_is_a_rejection_and_is_kept_out_of_sight() {
  let chain = Arc::new(Mutex::new(Chain {
    broadcast_refusal: Some(Some("double spend".to_owned())),
    ..Default::default()
  }));
  let port = serve(daemon(chain.clone())).await;
  let (w, path) = saving_wallet(port);
  let cell = WalletCell::new(Ok(w));

  let outcome = cell.commit(&built()).await;
  crate::test_support::remove_wallet(&path);

  assert_eq!(outcome, Outcome::Refused("double spend".to_owned()));
  assert_eq!(chain.lock().unwrap().broadcasts, 1, "an answer: there is no trying again");
  let kept = |w: &mut Wallet| {
    let sent = w.data.sent.values().next().unwrap();
    let reserved = w.data.pending_key_images().len();
    Ok((sent.refused, reserved, w.history(false)))
  };
  assert_eq!(cell.with(kept).unwrap(), (true, 0, serde_json::json!([])));
}

#[tokio::test(flavor = "multi_thread")]
async fn a_built_transaction_commits_once_and_goes_with_its_wallet() {
  use crate::api::{dispatch, register_built};
  let chain = Arc::new(Mutex::new(Chain {
    broadcast_refusal: Some(Some("fee too low".to_owned())),
    ..Default::default()
  }));
  let port = serve(daemon(chain.clone())).await;
  let (w, path) = saving_wallet(port);
  let (wallet, tx) = register_built(WalletCell::new(Ok(w)), built());
  let call = move |method: &'static str| {
    let params = serde_json::json!({"wallet": wallet, "tx": tx, "store": false});
    tokio::task::spawn_blocking(move || dispatch(method, &params))
  };

  // Refused: an error, and the transaction stays built for a retry.
  assert_eq!(call("tx.commit").await.unwrap().unwrap(), serde_json::json!("refused"));
  assert_eq!(
    call("tx.error").await.unwrap().unwrap(),
    serde_json::json!("transaction rejected: fee too low")
  );

  // Accepted on the retry, which clears the error; a second commit sends nothing.
  chain.lock().unwrap().broadcast_refusal = None;
  assert_eq!(call("tx.commit").await.unwrap().unwrap(), serde_json::json!("taken"));
  assert_eq!(call("tx.error").await.unwrap().unwrap(), serde_json::json!(""));
  assert_eq!(call("tx.commit").await.unwrap().unwrap(), serde_json::json!("taken"));
  assert_eq!(chain.lock().unwrap().broadcasts, 2);

  // Closing the wallet drops what was built from it.
  assert_eq!(call("wallet.close").await.unwrap().unwrap(), serde_json::json!(true));
  let gone = call("tx.error").await.unwrap().unwrap_err().message;
  crate::test_support::remove_wallet(&path);
  assert_eq!(gone, "unknown transaction handle");
}

#[test]
fn only_a_connection_never_made_counts_as_never_sent() {
  use crate::error::ErrorKind;
  use monero_wallet::interface::InterfaceError;
  let kind = |message: &str| Error::from(InterfaceError::InterfaceError(message.into())).kind;
  assert_eq!(
    kind("could not connect: error sending request: tcp connect error"),
    ErrorKind::NotConnected
  );
  assert_eq!(
    kind("error sending request: connection closed before message completed"),
    ErrorKind::Other
  );
  // Whatever words the system has for it: these end a connection that was made
  // too, with the request long gone.
  for lost in ["No route to host", "Network is unreachable", "Connection refused"] {
    let message = format!("error sending request: client error (SendRequest): {lost} (os error 1)");
    assert_eq!(kind(&message), ErrorKind::Other, "{message}");
  }
}

/// A wallet synced to 1999 with one unmined send, sent long enough ago.
async fn wallet_with_unmined_send(chain: &Arc<Mutex<Chain>>) -> (Arc<WalletCell>, String) {
  let port = serve(daemon(chain.clone())).await;
  let mut w = wallet(port, Some(1000));
  synced(&mut w, 1999);
  let input = w.data.outputs[0].key_image.clone();
  let hash = "5e".repeat(32);
  w.data.sent.insert(
    hash.clone(),
    SentTx {
      hash: hash.clone(),
      tx_key: Zeroizing::new(String::new()),
      destinations: vec![],
      amount: 1_000_000_000_000,
      fee: 30_000_000,
      change: 3_999_970_000_000,
      sent_at: 0,
      key_images: vec![input],
      sent_height: 1990,
      ..Default::default()
    },
  );
  (WalletCell::new(Ok(w)), hash)
}

#[tokio::test]
async fn an_unmined_send_out_of_the_pool_is_given_up() {
  let chain = Arc::new(Mutex::new(Chain { tip: 1999, ..Default::default() }));
  let (cell, hash) = wallet_with_unmined_send(&chain).await;
  let before = cell.with(|w| Ok(w.data.balance())).unwrap();
  assert_eq!(before, 2_000_000_000_000 + 3_999_970_000_000, "its change counts while it waits");

  cell.sync_once().await.unwrap();
  let (failed, pending, balance) = cell
    .with(|w| Ok((w.data.sent[&hash].failed, w.data.pending_key_images().len(), w.data.balance())))
    .unwrap();
  assert!(failed);
  assert_eq!(pending, 0, "its input is spendable again");
  assert_eq!(balance, 7_000_000_000_000);
  let history = cell.with(|w| Ok(w.history(false))).unwrap();
  let entry = history.as_array().unwrap().iter().find(|t| t["hash"] == hash.as_str()).unwrap();
  assert_eq!((entry["isFailed"].as_bool(), entry["fee"].as_str()), (Some(true), Some("0")));

  // Seen in the pool again: pending again.
  chain.lock().unwrap().pool = vec![hash.clone()];
  cell.sync_once().await.unwrap();
  assert!(!cell.with(|w| Ok(w.data.sent[&hash].failed)).unwrap());
}

#[tokio::test]
async fn an_unmined_send_in_the_pool_stays_pending() {
  let chain = Arc::new(Mutex::new(Chain { tip: 1999, ..Default::default() }));
  let (cell, hash) = wallet_with_unmined_send(&chain).await;
  chain.lock().unwrap().pool = vec![hash.clone()];
  cell.sync_once().await.unwrap();
  let (failed, pending) =
    cell.with(|w| Ok((w.data.sent[&hash].failed, w.data.pending_key_images().len()))).unwrap();
  assert!(!failed);
  assert_eq!(pending, 1);
}

#[tokio::test]
async fn a_reorganization_is_rolled_back_to_the_fork_and_rescanned() {
  let chain =
    Arc::new(Mutex::new(Chain { tip: 2005, reorg_above: Some(1990), ..Default::default() }));
  let cell = synced_cell(&chain).await;
  // A payment and a spend in a block the reorganization removes.
  cell
    .with(|w| {
      let orphaned = owned(&w.keys, &"cc".repeat(32), 1_000_000_000_000, 1995, 4_000_200);
      w.data.outputs.push(orphaned);
      w.data.outputs[0].spent = Some(SpentBy { tx: "dd".repeat(32), height: Some(1995) });
      Ok(())
    })
    .unwrap();

  cell.sync_once().await.unwrap();

  assert_eq!(chain.lock().unwrap().starts, vec![1991], "rescanned from the block after the fork");
  let (restore, next, ringct, newest, outputs) = cursor(&cell);
  assert_eq!(
    (restore, next, ringct, newest, outputs),
    (Some(1000), Some(2006), Some(ringct_at(2006)), Some(2005), 2)
  );
  let (spent, kept_1990) = cell
    .with(|w| {
      let kept = w.data.node.recent.iter().find(|r| r.0 == 1990).map(|r| r.1.clone());
      Ok((w.data.outputs[0].spent.is_some(), kept))
    })
    .unwrap();
  assert!(!spent, "the orphaned spend is undone");
  assert_eq!(kept_1990, Some(h(1990)));
}

#[tokio::test]
async fn a_reorganization_found_while_the_wallet_moved_on_is_left_to_the_next_sync() {
  let chain =
    Arc::new(Mutex::new(Chain { tip: 2005, reorg_above: Some(1990), ..Default::default() }));
  let cell = synced_cell(&chain).await;
  let moved = cell.clone();
  // As a background copy merged while the sync waited on the node.
  chain.lock().unwrap().on_hash = Some(Box::new(move || {
    moved
      .with(|w| {
        w.data.node.recent.push_back((2000, h_alt(2000), Some(ringct_at(2000))));
        w.data.node.next_height = Some(2001);
        Ok(())
      })
      .unwrap();
  }));

  cell.sync_once().await.unwrap();

  let (_, next, _, newest, outputs) = cursor(&cell);
  assert_eq!((next, newest, outputs), (Some(2001), Some(2000), 2), "nothing rolled back");
  assert!(chain.lock().unwrap().starts.is_empty(), "nor scanned");
}

#[tokio::test]
async fn a_node_claiming_another_ringct_index_is_refused() {
  let chain = Arc::new(Mutex::new(Chain { tip: 2000, ringct_shift: 5, ..Default::default() }));
  let cell = synced_cell(&chain).await;
  let error = cell.sync_once().await.unwrap_err().message;
  assert!(error.contains("invalid node"), "{error}");
  assert_eq!(cursor(&cell), UNTOUCHED);
}

#[tokio::test]
async fn payments_are_found_and_move_the_subaddress_window_on() {
  let chain = Arc::new(Mutex::new(Chain { tip: 2002, ..Default::default() }));
  let port = serve(daemon(chain.clone())).await;
  let mut w = wallet(port, Some(1000));
  synced(&mut w, 1999);
  let first = payment_to(&w.keys, 150);
  // 300 is beyond the 200 scanned at first, but within 200 of 150.
  let second = payment_to(&w.keys, 300);
  chain.lock().unwrap().payments = [(2000, first), (2001, second), (2002, first)].into();
  let cell = WalletCell::new(Ok(w));

  cell.sync_once().await.unwrap();

  let (found, max_subaddress, balance) = cell
    .with(|w| {
      let found: Vec<_> = w.data.outputs[2..]
        .iter()
        .map(|o| (o.height, o.subaddress, o.amount, o.burnt, o.unlock_height))
        .collect();
      Ok((found, w.data.max_subaddress, w.data.balance()))
    })
    .unwrap();
  assert_eq!(
    found,
    vec![
      (Some(2000), 150, REWARD, false, 2060),
      (Some(2001), 300, REWARD, false, 2061),
      // The same one-time key again, for no more: the burning bug, not counted.
      (Some(2002), 150, REWARD, true, 2062),
    ]
  );
  assert_eq!(max_subaddress, 300);
  assert_eq!(balance, 7_000_000_000_000 + 2 * REWARD);
}

/// How far the scanner the wallet keeps between syncs reaches; `None` when it
/// keeps none.
fn kept_window(cell: &WalletCell) -> Option<u32> {
  cell.with(|w| Ok(w.scanner.as_ref().map(|s| s.window))).unwrap()
}

/// Widen the kept scanner to 250, past the 200 a new one would cover for these
/// wallets, so that the two can be told apart.
fn mark_scanner(cell: &WalletCell) {
  cell
    .with(|w| {
      w.scanner.as_mut().expect("a kept scanner").cover(50);
      Ok(())
    })
    .unwrap();
  assert_eq!(kept_window(cell), Some(250));
}

#[tokio::test]
async fn the_scanner_is_kept_from_one_sync_to_the_next() {
  let chain = Arc::new(Mutex::new(Chain { tip: 2000, ..Default::default() }));
  let cell = synced_cell(&chain).await;
  assert_eq!(kept_window(&cell), None);
  cell.sync_once().await.unwrap();
  assert_eq!(kept_window(&cell), Some(200));
  mark_scanner(&cell);

  // With nothing new, and with a new block.
  cell.sync_once().await.unwrap();
  assert_eq!(kept_window(&cell), Some(250));
  chain.lock().unwrap().tip = 2001;
  cell.sync_once().await.unwrap();
  assert_eq!(kept_window(&cell), Some(250));

  // A subaddress handed out since, beyond what it covered, is scanned for in
  // the next block...
  let mined = cell
    .with(|w| {
      w.address(0, 600)?;
      Ok(payment_to(&w.keys, 600))
    })
    .unwrap();
  {
    let mut chain = chain.lock().unwrap();
    chain.payments = [(2002, mined)].into();
    chain.tip = 2002;
  }
  cell.sync_once().await.unwrap();
  let found = cell.with(|w| Ok(w.data.outputs.last().map(|o| (o.height, o.subaddress)))).unwrap();
  assert_eq!(found, Some((Some(2002), 600)));
  assert_eq!(kept_window(&cell), Some(800));

  // ... and in the pool, with no new block.
  let pending = cell
    .with(|w| {
      w.address(0, 900)?;
      Ok(pool_tx(Some((&w.keys, 1000)), 1_500_000_000_000, &[], 0, None))
    })
    .unwrap();
  add_to_pool(&chain, &[&pending]);
  cell.sync_once().await.unwrap();
  let found = entry(&cell, &pending.hash).expect("the pool payment is listed");
  assert_eq!(found["subaddrIndex"], "1000");
  assert_eq!(kept_window(&cell), Some(1100));
}

#[tokio::test]
async fn a_sync_that_fails_keeps_the_scanner() {
  let chain = Arc::new(Mutex::new(Chain { tip: 2000, ..Default::default() }));
  let cell = synced_cell(&chain).await;
  cell.sync_once().await.unwrap();
  mark_scanner(&cell);

  // A batch that fails the scan's checks.
  {
    let mut chain = chain.lock().unwrap();
    chain.tip = 2001;
    chain.ringct_shift = 5;
  }
  assert!(cell.sync_once().await.is_err());
  assert_eq!(kept_window(&cell), Some(250));

  // A download that fails.
  {
    let mut chain = chain.lock().unwrap();
    chain.ringct_shift = 0;
    chain.drop_once = Some(2001);
  }
  assert!(cell.sync_once().await.is_err());
  assert_eq!(kept_window(&cell), Some(250));

  cell.sync_once().await.unwrap();
  assert_eq!(cursor(&cell).1, Some(2002));
  assert_eq!(kept_window(&cell), Some(250));
}

/// A pause or a change of server drops a sync where it is, and its scanner
/// with it if it was scanning. The next sync makes one that covers all the
/// wallet handed out.
#[tokio::test]
async fn a_scanner_lost_with_a_stopped_scan_is_made_again() {
  let chain = Arc::new(Mutex::new(Chain { tip: 2000, ..Default::default() }));
  let cell = synced_cell(&chain).await;
  cell.sync_once().await.unwrap();
  let payment = cell
    .with(|w| {
      w.address(0, 600)?;
      drop(w.take_scanner()?);
      Ok(payment_to(&w.keys, 750))
    })
    .unwrap();
  assert_eq!(kept_window(&cell), None);

  {
    let mut chain = chain.lock().unwrap();
    chain.payments = [(2001, payment)].into();
    chain.tip = 2001;
  }
  cell.sync_once().await.unwrap();

  let found = cell.with(|w| Ok(w.data.outputs.last().map(|o| (o.height, o.subaddress)))).unwrap();
  assert_eq!(found, Some((Some(2001), 750)));
  assert_eq!(kept_window(&cell), Some(950));
}

/// Blocks from `start` on, each paying the subaddress in `payments` (0: the
/// primary address) or no one we know, with RingCT outputs from `ringct` on.
fn scannable(
  keys: &AccountKeys,
  start: u64,
  ringct: u64,
  payments: &[Option<u32>],
) -> Vec<ScannableBlock> {
  let mut previous = [0; 32];
  let mut blocks = Vec::new();
  for (i, index) in payments.iter().enumerate() {
    let block = fake_block(start as usize + i, previous, index.map(|n| payment_to(keys, n)));
    previous = block.hash();
    blocks.push(ScannableBlock {
      block,
      transactions: vec![],
      output_index_for_first_ringct_output: Some(ringct + i as u64),
    });
  }
  blocks
}

#[test]
fn scanning_on_several_threads_finds_what_one_thread_finds() {
  let keys = random_keys(Network::Testnet);
  let mut payments = vec![None; 40];
  // 150 is in the first window (200) and widens it to 350.
  payments[3] = Some(150);
  // 450 is beyond 350 here, so a scan block by block misses it.
  payments[5] = Some(450);
  // 300 is within 350 and widens the window to 500, which takes in 450.
  payments[20] = Some(300);
  payments[30] = Some(450);
  payments[39] = Some(0);
  let blocks = scannable(&keys, 7000, 5000, &payments);

  for threads in [1, 2, 4, 16] {
    let mut scanner = SubaddressScanner::new(&keys).unwrap();
    let control = ScanControl::new(threads);
    let scans = scan_blocks(&mut scanner, 0, 7000, blocks.clone(), Some(5000), None, &control);
    let mut found = Vec::new();
    for scan in scans.unwrap() {
      for output in scan.outputs {
        found.push((scan.height, output.subaddress().map_or(0, |s| s.address())));
      }
    }
    assert_eq!(found, [(7003, 150), (7020, 300), (7030, 450), (7039, 0)], "{threads} threads");
    assert_eq!(scanner.window, window_for(450), "{threads} threads");
  }
}

#[test]
fn the_first_block_that_fails_to_scan_is_the_one_reported() {
  let keys = random_keys(Network::Testnet);
  let mut blocks = scannable(&keys, 7000, 5000, &[None; 30]);
  // monero-oxide refuses to scan blocks from a protocol it does not know.
  for i in [12, 25] {
    blocks[i].block.header.hardfork_version = 17;
  }
  let scanner = SubaddressScanner::new(&keys).unwrap();
  for threads in [1, 4] {
    let error = scan_outputs(&scanner, &blocks, 7000, &ScanControl::new(threads)).err().unwrap();
    assert!(error.to_string().contains("block 7012"), "{threads} threads: {error}");
  }
}

#[test]
fn a_stopped_sync_scans_no_further() {
  let keys = random_keys(Network::Testnet);
  let blocks = scannable(&keys, 7000, 5000, &[Some(0); 30]);
  let scanner = SubaddressScanner::new(&keys).unwrap();
  for threads in [1, 4] {
    let control = ScanControl::new(threads);
    drop(StopOnDrop(control.stop.clone()));
    let error = scan_outputs(&scanner, &blocks, 7000, &control).err().unwrap();
    assert!(error.to_string().contains("stopped"), "{threads} threads: {error}");
  }
}

#[tokio::test]
async fn batches_downloaded_side_by_side_are_scanned_in_order() {
  let chain = Arc::new(Mutex::new(Chain { tip: 2949, ..Default::default() }));
  let (port, connections) = serve_counting(daemon(chain.clone())).await;
  let mut w = wallet(port, Some(1000));
  synced(&mut w, 1999);
  // In the first batch, one in the middle, and the last block.
  let payments = [2050, 2555, 2949].map(|height| (height, payment_to(&w.keys, 0)));
  chain.lock().unwrap().payments = payments.into();
  let cell = WalletCell::new(Ok(w));

  cell.sync_once().await.unwrap();

  let (_, next, ringct, newest, _) = cursor(&cell);
  assert_eq!((next, ringct, newest), (Some(2950), Some(ringct_at(2950)), Some(2949)));
  let found = cell
    .with(|w| {
      Ok(w.data.outputs[2..].iter().map(|o| (o.height, o.global_index)).collect::<Vec<_>>())
    })
    .unwrap();
  // Each with the output index the wallet tracked itself.
  let expected = [2050, 2555, 2949].map(|h| (Some(h), ringct_at(h)));
  assert_eq!(found, expected);

  let mut starts = chain.lock().unwrap().starts.clone();
  assert_eq!(starts.first(), Some(&2000), "the first batch alone");
  starts.sort_unstable();
  assert_eq!(starts, (2000..2950).step_by(BATCH).collect::<Vec<u64>>());
  let opened = connections.load(std::sync::atomic::Ordering::SeqCst);
  assert!((2..=LOCAL_FETCHES + 1).contains(&opened), "{opened} connections");
}

#[tokio::test]
async fn a_catch_up_tells_the_app_of_each_batch_that_found_something() {
  crate::notify::tests::record_into_posted();
  let posted = |id: u64| {
    crate::notify::tests::POSTED.lock().unwrap().iter().filter(|(_, w)| *w == id as i64).count()
  };

  // Ten batches, two of them with a payment.
  let chain = Arc::new(Mutex::new(Chain { tip: 2949, ..Default::default() }));
  let port = serve(daemon(chain.clone())).await;
  let mut w = wallet(port, Some(1000));
  synced(&mut w, 1999);
  let payments = [2050, 2555].map(|height| (height, payment_to(&w.keys, 0)));
  chain.lock().unwrap().payments = payments.into();
  let cell = WalletCell::new(Ok(w));
  cell.set_id(900_101);
  cell.sync_once().await.unwrap();
  // One for each batch with a payment, as it is applied, and the end.
  assert_eq!(posted(900_101), 3);

  // The same catch-up with nothing in it: only the end.
  let quiet = synced_cell(&Arc::new(Mutex::new(Chain { tip: 2949, ..Default::default() }))).await;
  quiet.set_id(900_102);
  quiet.sync_once().await.unwrap();
  assert_eq!(posted(900_102), 1);
}

#[tokio::test]
async fn a_download_that_fails_beside_others_is_fetched_again_alone() {
  let chain =
    Arc::new(Mutex::new(Chain { tip: 2949, drop_once: Some(2300), ..Default::default() }));
  let cell = synced_cell(&chain).await;

  cell.sync_once().await.unwrap();

  assert_eq!(cursor(&cell), (Some(1000), Some(2950), Some(ringct_at(2950)), Some(2949), 2));
  let starts = chain.lock().unwrap().starts.clone();
  assert_eq!(starts.iter().filter(|s| **s == 2300).count(), 2, "{starts:?}");
}

#[tokio::test]
async fn a_first_download_that_fails_fails_the_sync() {
  let chain =
    Arc::new(Mutex::new(Chain { tip: 2949, drop_once: Some(2000), ..Default::default() }));
  let cell = synced_cell(&chain).await;
  assert!(cell.sync_once().await.is_err());
  assert_eq!(cursor(&cell), UNTOUCHED);
  assert_eq!(chain.lock().unwrap().starts, vec![2000], "nothing else downloaded");
}

#[tokio::test]
async fn a_wallet_that_moved_on_during_the_download_is_left_to_the_next_sync() {
  let chain = Arc::new(Mutex::new(Chain { tip: 2500, ..Default::default() }));
  let cell = synced_cell(&chain).await;
  let moved = cell.clone();
  // As a background copy merged while the blocks downloaded.
  chain.lock().unwrap().on_blocks = Some(Box::new(move || {
    moved
      .with(|w| {
        w.data.node.recent.push_back((2000, h(2000), Some(ringct_at(2000))));
        w.data.node.next_height = Some(2001);
        w.data.node.next_ringct_index = Some(ringct_at(2001));
        Ok(())
      })
      .unwrap();
  }));

  cell.sync_once().await.unwrap();

  let (_, next, _, newest, outputs) = cursor(&cell);
  assert_eq!((next, newest, outputs), (Some(2001), Some(2000), 2), "nothing applied");
}

#[test]
fn nodes_on_public_addresses_get_fewer_downloads_at_once() {
  for local in [
    "http://127.0.0.1:18081",
    "http://192.168.1.4:18081",
    "http://10.0.0.2:18081",
    "http://172.31.255.1:18081",
    "http://[::1]:18081",
    "http://[fe80::1]:18081",
    "http://localhost:18081",
    "http://node.local:18081",
    "http://abcdefghijklmnop.onion:18081",
    "http://example.b32.i2p",
  ] {
    assert_eq!(fetch_width(local), LOCAL_FETCHES, "{local}");
  }
  for public in [
    "https://node.example.com:18089",
    "http://172.32.0.1:18081",
    "http://100.64.0.1:18081",
    "http://8.8.8.8:18081",
    "http://[2001:db8::1]:18081",
    // monerod does not count IPv6 unique local addresses as private.
    "http://[fd00::1]:18081",
    "not a url",
  ] {
    assert_eq!(fetch_width(public), PUBLIC_FETCHES, "{public}");
  }
}

#[test]
fn a_background_copy_remembers_how_far_back_it_rescanned() {
  let mut w = wallet(1, Some(1000));
  synced(&mut w, 1999);
  w.data.is_background = true;
  rollback(&mut w, Some(1950));
  assert_eq!(w.data.background_rescanned_from, Some(1951));
  rollback(&mut w, Some(1940));
  assert_eq!(w.data.background_rescanned_from, Some(1941));
  rollback(&mut w, None);
  assert_eq!(w.data.background_rescanned_from, Some(1000));

  // The main wallet keeps no such record.
  let mut main = wallet(1, Some(1000));
  synced(&mut main, 1999);
  rollback(&mut main, Some(1950));
  assert_eq!(main.data.background_rescanned_from, None);
}

// ----- The pool -----

fn random_point() -> [u8; 32] {
  (&random_scalar() * ED25519_BASEPOINT_TABLE).compress().to_bytes()
}

/// A pool transaction and what `get_transactions` serves for it.
struct PoolTx {
  hash: String,
  /// Its public key `R`.
  tx_public: [u8; 32],
  reply: serde_json::Value,
}

/// A pool transaction with one RingCT output paying `amount` to `to`'s
/// subaddress `(0, index)` (to no one we know with `None`), spending the
/// outputs whose key images are `spends` (one we do not know of when empty).
/// `tx_public` reuses another's `R`: paid to the same subaddress, the output
/// repeats its one-time key (the burning bug).
fn pool_tx(
  to: Option<(&AccountKeys, u32)>,
  amount: u64,
  spends: &[&str],
  fee: u64,
  tx_public: Option<[u8; 32]>,
) -> PoolTx {
  let tx_public = match tx_public {
    Some(r) => curve25519_dalek::edwards::CompressedEdwardsY(r).decompress().unwrap(),
    None => &random_scalar() * ED25519_BASEPOINT_TABLE,
  };
  let (key, encrypted, commitment) = match to {
    Some((keys, index)) => {
      let shared = keys.output_shared_scalar(&tx_public, 0);
      let key = &shared * ED25519_BASEPOINT_TABLE + keys.subaddress_spend_public(0, index);
      let pad = monero_wallet::primitives::keccak256([b"amount".as_slice(), &shared.to_bytes()]);
      let encrypted = (amount ^ u64::from_le_bytes(pad[..8].try_into().unwrap())).to_le_bytes();
      let mask = hash_to_dscalar(&[b"commitment_mask".as_slice(), &shared.to_bytes()].concat());
      let commitment = Commitment::new(mscalar(&mask), amount).commit().compress();
      (key.compress().to_bytes(), encrypted, commitment)
    }
    None => (random_point(), [0; 8], CompressedPoint::from(random_point())),
  };
  let foreign = [hex::encode(random_point())];
  let images: Vec<&str> =
    if spends.is_empty() { foreign.iter().map(String::as_str).collect() } else { spends.to_vec() };
  let inputs = images
    .iter()
    .map(|image| Input::ToKey {
      amount: None,
      key_offsets: vec![7; 16],
      key_image: CompressedPoint::from(bytes32(image).unwrap()),
    })
    .collect();
  let mut extra = vec![1u8];
  extra.extend_from_slice(&tx_public.compress().to_bytes());
  let tx = Transaction::<Pruned>::V2 {
    prefix: TransactionPrefix {
      additional_timelock: Timelock::None,
      inputs,
      outputs: vec![Output { amount: None, key: CompressedPoint::from(key), view_tag: None }],
      extra,
    },
    proofs: Some(PrunedRctProofs {
      rct_type: RctType::ClsagBulletproofPlus,
      base: RctBase {
        fee,
        pseudo_outs: vec![],
        encrypted_amounts: vec![EncryptedAmount::Compact { amount: encrypted }],
        commitments: vec![commitment],
      },
    }),
  };
  let prunable = random_point();
  let hash = hex::encode(tx.hash_with_prunable_hash(prunable).unwrap());
  let reply = serde_json::json!({
    "tx_hash": hash, "as_hex": "", "pruned_as_hex": hex::encode(tx.serialize()),
    "prunable_hash": hex::encode(prunable), "in_pool": true,
  });
  PoolTx { hash, tx_public: tx_public.compress().to_bytes(), reply }
}

/// Scan `txs`, mined together in block `height`, as a sync scans a batch of one.
fn mine(w: &mut Wallet, height: u64, txs: &[&PoolTx]) {
  let previous = previous_hash(&w.data);
  let mut block = fake_block(height as usize, previous.unwrap_or([0; 32]), None);
  block.transactions = txs.iter().map(|t| bytes32(&t.hash).unwrap()).collect();
  let read = |t: &&PoolTx| {
    let bytes = hex::decode(t.reply["pruned_as_hex"].as_str().unwrap()).unwrap();
    Transaction::<Pruned>::read(&mut bytes.as_slice()).unwrap()
  };
  let block = ScannableBlock {
    block,
    transactions: txs.iter().map(read).collect(),
    output_index_for_first_ringct_output: Some(height * 100),
  };
  w.data.node.next_height = Some(height);
  let mut scanner = SubaddressScanner::new(&w.keys).unwrap();
  let control = ScanControl::new(1);
  let scans =
    scan_blocks(&mut scanner, 0, height, vec![block], Some(height * 100), previous, &control)
      .unwrap();
  let mut index = ScanIndex::new(&w.data);
  for scan in scans {
    apply_block(w, &mut index, scan).unwrap();
  }
}

#[test]
fn of_outputs_that_share_a_key_the_largest_counts() {
  let mut w = wallet(1, Some(2000));
  let first = pool_tx(Some((&w.keys, 0)), 2 * XMR, &[], 0, None);
  let larger = pool_tx(Some((&w.keys, 0)), 5 * XMR, &[], 0, Some(first.tx_public));
  let received = |w: &Wallet, tx: &PoolTx| w.data.txs[&tx.hash].received;
  mine(&mut w, 2000, &[&first]);
  assert_eq!(w.data.balance(), 2 * XMR);
  mine(&mut w, 2001, &[&larger]);
  assert_eq!((w.data.balance(), w.data.unspent().len()), (5 * XMR, 1));
  assert_eq!((received(&w, &first), received(&w, &larger)), (2 * XMR, 3 * XMR));

  // The larger leaves the chain with its block, and comes back.
  rollback(&mut w, Some(2000));
  assert_eq!((w.data.balance(), received(&w, &first)), (2 * XMR, 2 * XMR));
  mine(&mut w, 2001, &[&larger]);
  assert_eq!(w.data.balance(), 5 * XMR);

  // A spend of their key image spends the one that counts.
  let image = w.data.outputs[0].key_image.clone();
  let spend = pool_tx(None, 0, &[&image], 0, None);
  mine(&mut w, 2002, &[&spend]);
  assert_eq!((w.data.balance(), w.data.txs[&spend.hash].spent), (0, 5 * XMR));
  // What comes after it adds nothing.
  let late = pool_tx(Some((&w.keys, 0)), 9 * XMR, &[], 0, Some(first.tx_public));
  mine(&mut w, 2003, &[&late]);
  assert_eq!((w.data.balance(), received(&w, &late)), (0, 0));
}

/// A block at `height` that holds `tx` alone besides its miner transaction.
fn block_with(height: u64, tx: Transaction<Pruned>) -> ScannableBlock {
  let mut block = fake_block(height as usize, [0; 32], None);
  block.transactions = vec![[height as u8; 32]];
  ScannableBlock {
    block,
    transactions: vec![tx],
    output_index_for_first_ringct_output: Some(height * 100),
  }
}

fn scan_one(w: &mut Wallet, height: u64, mut block: ScannableBlock) -> Result<()> {
  let previous = previous_hash(&w.data);
  block.block.header.previous = previous.unwrap_or([0; 32]);
  w.data.node.next_height = Some(height);
  let mut scanner = SubaddressScanner::new(&w.keys).unwrap();
  let control = ScanControl::new(1);
  let scans =
    scan_blocks(&mut scanner, 0, height, vec![block], Some(height * 100), previous, &control)?;
  let mut index = ScanIndex::new(&w.data);
  scans.into_iter().try_for_each(|scan| apply_block(w, &mut index, scan))
}

/// A version 1 transaction with an output of `amount` for `(0, index)`, after
/// one that is not ours. Also its public key `R` and the output's key.
fn old_tx(
  keys: &AccountKeys,
  index: u32,
  amount: u64,
) -> (Transaction<Pruned>, [u8; 32], [u8; 32]) {
  let r = &random_scalar() * ED25519_BASEPOINT_TABLE;
  let shared = keys.output_shared_scalar(&r, 1);
  let key = &shared * ED25519_BASEPOINT_TABLE + keys.subaddress_spend_public(0, index);
  let (r, key) = (r.compress().to_bytes(), key.compress().to_bytes());
  let out = |amount, key: [u8; 32]| Output {
    amount: Some(amount),
    key: CompressedPoint::from(key),
    view_tag: None,
  };
  let mut extra = vec![1u8];
  extra.extend_from_slice(&r);
  let prefix = TransactionPrefix {
    additional_timelock: Timelock::None,
    inputs: vec![Input::ToKey {
      amount: Some(7),
      key_offsets: vec![1, 2, 3],
      key_image: CompressedPoint::from(random_point()),
    }],
    outputs: vec![out(3, random_point()), out(amount, key)],
    extra,
  };
  (Transaction::V1 { prefix, signatures: () }, r, key)
}

/// wallet2 shows these. They are kept, apart from the balance and the history.
#[test]
fn an_output_of_a_version_1_transaction_is_found_and_kept_apart() {
  for index in [0, 7] {
    let mut w = wallet(1, Some(2000));
    let (tx, _, key) = old_tx(&w.keys, index, 5 * XMR);
    scan_one(&mut w, 2000, block_with(2000, tx)).unwrap();
    let [output] = w.data.outputs.as_slice() else { panic!("{}", w.data.outputs.len()) };
    assert_eq!((output.kind, output.amount, output.subaddress), (OutputKind::Old, 5 * XMR, index));
    assert_eq!((output.index_in_tx, output.output_key.as_str()), (1, hex::encode(key).as_str()));
    let image = output.key_image.clone();
    assert_eq!((w.data.balance(), w.data.not_sent()), (0, 5 * XMR));
    assert!(w.data.txs.is_empty() && w.data.unlocked(9_000).is_empty());

    // Moved with another wallet: seen by its key image.
    let spend = pool_tx(None, 0, &[&image], 0, None);
    mine(&mut w, 2001, &[&spend]);
    assert_eq!((w.data.balance(), w.data.not_sent()), (0, 0));
  }
}

#[test]
fn a_payment_with_a_time_lock_is_kept_apart_whether_or_not_it_ran_out() {
  let locks = [Timelock::Block(1_000), Timelock::Block(9_000_000), Timelock::Time(1_600_000_000)];
  for (lock, value) in locks.into_iter().zip([1_000, 9_000_000, 1_600_000_000]) {
    let mut w = wallet(1, Some(2000));
    let paid = pool_tx(Some((&w.keys, 0)), 3 * XMR, &[], 0, None);
    let bytes = hex::decode(paid.reply["pruned_as_hex"].as_str().unwrap()).unwrap();
    let mut tx = Transaction::<Pruned>::read(&mut bytes.as_slice()).unwrap();
    let Transaction::V2 { prefix, .. } = &mut tx else { unreachable!() };
    prefix.additional_timelock = lock;
    scan_one(&mut w, 2000, block_with(2000, tx)).unwrap();
    let [output] = w.data.outputs.as_slice() else { panic!("not found") };
    assert_eq!((output.kind, output.time_lock), (OutputKind::TimeLocked, value));
    assert_eq!((w.data.balance(), w.data.not_sent()), (0, 3 * XMR));
    assert!(w.data.txs.is_empty() && w.data.unlocked(u64::MAX).is_empty());
  }
}

/// Outputs that share a key share its key image, whatever their kinds.
#[test]
fn the_kinds_that_are_not_sent_count_among_outputs_that_share_a_key() {
  let mut w = wallet(1, Some(2000));
  let (tx, r, key) = old_tx(&w.keys, 0, 5 * XMR);
  scan_one(&mut w, 2000, block_with(2000, tx)).unwrap();
  let same_key = |amount: u64| {
    // The same place in its transaction, so the same one-time key.
    let mut other = w.data.outputs[0].clone();
    (other.tx, other.kind) = (hex::encode([amount as u8; 32]), OutputKind::RingCt);
    (other.amount, other.height, other.global_index) = (amount, Some(2_100), 77);
    other
  };
  assert_eq!(w.data.outputs[0].output_key, hex::encode(key));
  assert_ne!(r, key);
  let (small, large) = (same_key(1), same_key(9 * XMR));
  // A smaller one, later, is not a payment, and is not spent.
  w.data.outputs.push(small);
  w.data.settle_burnt();
  assert_eq!((w.data.balance(), w.data.not_sent()), (0, 5 * XMR));
  // A larger one is.
  w.data.outputs.push(large);
  w.data.settle_burnt();
  assert_eq!((w.data.balance(), w.data.not_sent()), (9 * XMR, 0));

  // One that is not sent never takes the place of one that is.
  let mut w = wallet(1, Some(2000));
  let paid = owned(&w.keys, &"aa".repeat(32), 2 * XMR, 1_500, 10);
  let mut locked = paid.clone();
  (locked.tx, locked.kind, locked.time_lock) = ("bb".repeat(32), OutputKind::TimeLocked, 9_000_000);
  (locked.amount, locked.height, locked.global_index) = (50 * XMR, Some(1_600), 20);
  w.data.outputs = vec![paid, locked];
  w.data.settle_burnt();
  assert_eq!((w.data.balance(), w.data.not_sent()), (2 * XMR, 0));
}

/// Whether a ring spends an old output cannot be told without the spend key,
/// so a copy without it leaves such a block alone.
#[test]
fn a_wallet_without_the_spend_key_stops_at_an_old_output() {
  let mut w = wallet(1, Some(2000));
  let (tx, ..) = old_tx(&w.keys, 0, XMR);
  w.data = w.data.background_projection(&w.keys.public_spend_hex());
  w.keys.forget_spend();
  assert!(scan_one(&mut w, 2000, block_with(2000, tx)).is_err());
  assert_eq!((w.data.node.next_height, w.data.outputs.len()), (Some(2000), 0));
}

/// Put `txs` in the mock's pool.
fn add_to_pool(chain: &Arc<Mutex<Chain>>, txs: &[&PoolTx]) {
  let mut c = chain.lock().unwrap();
  for tx in txs {
    c.pool.push(tx.hash.clone());
    c.pool_txs.insert(tx.hash.clone(), tx.reply.clone());
  }
}

fn entry(cell: &WalletCell, hash: &str) -> Option<serde_json::Value> {
  let history = cell.with(|w| Ok(w.history(false))).unwrap();
  history.as_array().unwrap().iter().find(|t| t["hash"] == hash).cloned()
}

fn balances(cell: &WalletCell) -> (u64, u64) {
  cell.with(|w| Ok((w.data.balance(), w.unlocked_balance()))).unwrap()
}

const XMR: u64 = 1_000_000_000_000;

#[tokio::test]
async fn a_pool_payment_shows_pending_until_it_leaves_the_pool() {
  let chain = Arc::new(Mutex::new(Chain { tip: 1999, ..Default::default() }));
  let cell = synced_cell(&chain).await;
  let paid =
    cell.with(|w| Ok(pool_tx(Some((&w.keys, 7)), 1_500_000_000_000, &[], 0, None))).unwrap();
  let other = pool_tx(None, 0, &[], 30_000_000, None);
  add_to_pool(&chain, &[&paid, &other]);
  let before = balances(&cell);

  cell.sync_once().await.unwrap();

  let found = entry(&cell, &paid.hash).expect("the pool payment is listed");
  assert_eq!(found["direction"], 0);
  assert_eq!(found["amount"], "1500000000000");
  assert_eq!(found["isPending"], true);
  assert_eq!((found["blockHeight"].as_u64(), found["confirmations"].as_u64()), (Some(0), Some(0)));
  assert_eq!(found["subaddrIndex"], "7");
  assert!(found["timestamp"].as_u64().unwrap() > 0, "shown at the time it was first seen");
  assert!(entry(&cell, &other.hash).is_none(), "another wallet's transaction is not");
  assert_eq!(balances(&cell), before, "neither balance counts it");

  // Mined or dropped: gone from the pool, gone from the history.
  chain.lock().unwrap().pool.clear();
  cell.sync_once().await.unwrap();
  assert!(entry(&cell, &paid.hash).is_none());
}

#[tokio::test]
async fn each_pool_transaction_is_downloaded_once() {
  let chain = Arc::new(Mutex::new(Chain { tip: 1999, ..Default::default() }));
  let cell = synced_cell(&chain).await;
  let (a, b, c) = (
    pool_tx(None, 0, &[], 0, None),
    pool_tx(None, 0, &[], 0, None),
    pool_tx(None, 0, &[], 0, None),
  );
  add_to_pool(&chain, &[&a, &b]);
  let asked = |chain: &Arc<Mutex<Chain>>| {
    let mut asked: Vec<String> =
      std::mem::take(&mut chain.lock().unwrap().tx_requests).into_iter().flatten().collect();
    asked.sort();
    asked
  };

  cell.sync_once().await.unwrap();
  let mut both = vec![a.hash.clone(), b.hash.clone()];
  both.sort();
  assert_eq!(asked(&chain), both);

  cell.sync_once().await.unwrap();
  assert!(asked(&chain).is_empty(), "nothing new in the pool");

  add_to_pool(&chain, &[&c]);
  cell.sync_once().await.unwrap();
  assert_eq!(asked(&chain), vec![c.hash.clone()]);
}

#[tokio::test]
async fn a_pool_spend_of_our_output_shows_as_a_pending_send() {
  let chain = Arc::new(Mutex::new(Chain { tip: 1999, ..Default::default() }));
  let cell = synced_cell(&chain).await;
  // Sent from another device with the same seed: spends the 5 XMR output and
  // pays 1 XMR of change back.
  let spend = cell
    .with(|w| {
      let image = w.data.outputs[0].key_image.clone();
      Ok(pool_tx(Some((&w.keys, 0)), XMR, &[&image], 30_000_000, None))
    })
    .unwrap();
  add_to_pool(&chain, &[&spend]);
  let before = balances(&cell);

  cell.sync_once().await.unwrap();

  let found = entry(&cell, &spend.hash).expect("listed");
  assert_eq!(found["direction"], 1, "a send, not its change as a payment");
  assert_eq!(found["amount"], (5 * XMR - XMR - 30_000_000).to_string());
  assert_eq!(found["fee"], "30000000");
  assert_eq!(found["isPending"], true);
  assert_eq!(balances(&cell), before, "nothing changes until it is mined");
}

#[tokio::test]
async fn our_own_send_in_the_pool_is_listed_once() {
  let chain = Arc::new(Mutex::new(Chain { tip: 1999, ..Default::default() }));
  let (cell, _) = wallet_with_unmined_send(&chain).await;
  let ours = cell
    .with(|w| {
      let image = w.data.outputs[0].key_image.clone();
      let tx = pool_tx(Some((&w.keys, 0)), 3_999_970_000_000, &[&image], 30_000_000, None);
      let mut sent = w.data.sent.pop_first().unwrap().1;
      sent.hash = tx.hash.clone();
      w.data.sent.insert(tx.hash.clone(), sent);
      Ok(tx)
    })
    .unwrap();
  add_to_pool(&chain, &[&ours]);

  cell.sync_once().await.unwrap();

  let history = cell.with(|w| Ok(w.history(false))).unwrap();
  let listed: Vec<_> =
    history.as_array().unwrap().iter().filter(|t| t["hash"] == ours.hash.as_str()).collect();
  assert_eq!(listed.len(), 1);
  assert_eq!(
    (&listed[0]["direction"], &listed[0]["amount"]),
    (&serde_json::json!(1), &serde_json::json!("1000000000000"))
  );
  assert!(!cell.with(|w| Ok(w.data.sent[&ours.hash].failed)).unwrap());
}

#[tokio::test]
async fn the_pool_is_not_scanned_without_the_spend_key() {
  let chain = Arc::new(Mutex::new(Chain { tip: 1999, ..Default::default() }));
  let cell = synced_cell(&chain).await;
  let paid = cell.with(|w| Ok(pool_tx(Some((&w.keys, 0)), XMR, &[], 0, None))).unwrap();
  add_to_pool(&chain, &[&paid]);
  cell.sync_once().await.unwrap();
  assert!(entry(&cell, &paid.hash).is_some());

  // Background mode drops the spend key: a send's change would look like a
  // payment, so the pool is let go.
  cell
    .with(|w| {
      w.keys.forget_spend();
      Ok(())
    })
    .unwrap();
  let later = pool_tx(None, 0, &[], 0, None);
  add_to_pool(&chain, &[&later]);
  chain.lock().unwrap().tx_requests.clear();
  cell.sync_once().await.unwrap();
  assert!(chain.lock().unwrap().tx_requests.is_empty());
  assert!(entry(&cell, &paid.hash).is_none());
}

#[tokio::test]
async fn a_transaction_that_left_the_pool_meanwhile_holds_the_rest_back_a_sync() {
  let chain = Arc::new(Mutex::new(Chain { tip: 1999, ..Default::default() }));
  let cell = synced_cell(&chain).await;
  let paid = cell.with(|w| Ok(pool_tx(Some((&w.keys, 0)), XMR, &[], 0, None))).unwrap();
  let gone = pool_tx(None, 0, &[], 0, None);
  add_to_pool(&chain, &[&paid, &gone]);
  // Listed, then mined or dropped before it was asked for.
  chain.lock().unwrap().pool_txs.remove(&gone.hash);

  cell.sync_once().await.unwrap();
  assert!(entry(&cell, &paid.hash).is_none());

  chain.lock().unwrap().pool.retain(|hash| *hash != gone.hash);
  cell.sync_once().await.unwrap();
  assert!(entry(&cell, &paid.hash).is_some());
}

#[tokio::test]
async fn a_large_pool_is_worked_through_over_several_syncs() {
  let chain = Arc::new(Mutex::new(Chain { tip: 1999, ..Default::default() }));
  let cell = synced_cell(&chain).await;
  let flood: Vec<_> = (0..POOL_SCAN_LIMIT + 5).map(|_| pool_tx(None, 0, &[], 0, None)).collect();
  add_to_pool(&chain, &flood.iter().collect::<Vec<_>>());
  let requests = |chain: &Arc<Mutex<Chain>>| -> Vec<usize> {
    std::mem::take(&mut chain.lock().unwrap().tx_requests).iter().map(Vec::len).collect()
  };

  cell.sync_once().await.unwrap();
  assert_eq!(requests(&chain), vec![POOL_FETCH_BATCH; POOL_SCAN_LIMIT / POOL_FETCH_BATCH]);
  cell.sync_once().await.unwrap();
  assert_eq!(requests(&chain), vec![5]);
  cell.sync_once().await.unwrap();
  assert!(requests(&chain).is_empty());
}

#[tokio::test]
async fn a_repeated_output_key_in_the_pool_counts_once() {
  let chain = Arc::new(Mutex::new(Chain { tip: 1999, ..Default::default() }));
  let cell = synced_cell(&chain).await;
  let paid = cell.with(|w| Ok(pool_tx(Some((&w.keys, 3)), XMR, &[], 0, None))).unwrap();
  add_to_pool(&chain, &[&paid]);
  cell.sync_once().await.unwrap();

  let repeat =
    cell.with(|w| Ok(pool_tx(Some((&w.keys, 3)), XMR, &[], 0, Some(paid.tx_public)))).unwrap();
  add_to_pool(&chain, &[&repeat]);
  cell.sync_once().await.unwrap();
  assert!(entry(&cell, &paid.hash).is_some());
  assert!(entry(&cell, &repeat.hash).is_none(), "the burning bug: never counted twice");
}

#[tokio::test]
async fn a_pool_payment_the_chain_lists_already_is_listed_once() {
  let chain = Arc::new(Mutex::new(Chain { tip: 1999, ..Default::default() }));
  let cell = synced_cell(&chain).await;
  let paid = cell.with(|w| Ok(pool_tx(Some((&w.keys, 0)), XMR, &[], 0, None))).unwrap();
  add_to_pool(&chain, &[&paid]);
  cell.sync_once().await.unwrap();

  // Mined: the next pool listing would drop it, but until then the history
  // shows the mined one only.
  cell
    .with(|w| {
      let mined = ChainTx {
        hash: paid.hash.clone(),
        height: Some(1999),
        received: XMR,
        ..Default::default()
      };
      w.data.txs.insert(paid.hash.clone(), mined);
      Ok(())
    })
    .unwrap();
  let history = cell.with(|w| Ok(w.history(false))).unwrap();
  let listed: Vec<_> =
    history.as_array().unwrap().iter().filter(|t| t["hash"] == paid.hash.as_str()).collect();
  assert_eq!(listed.len(), 1);
  assert_eq!(listed[0]["isPending"], false);
}

/// A new wallet made a while before the node could first be reached starts
/// from the block mined when it was made, so a payment mined in between is
/// found. Started from the tip it found, it never was, and a rescan went back
/// no further.
#[tokio::test]
async fn a_new_wallet_finds_a_payment_made_before_its_first_sync() {
  let chain = Arc::new(Mutex::new(Chain { tip: 2100, ..Default::default() }));
  let port = serve(daemon(chain.clone())).await;
  let mut w = wallet(port, None);
  // Made 100 blocks' time ago, and paid 50 blocks ago.
  w.data.created_at = Some(crate::state::now() - 100 * 120);
  chain.lock().unwrap().payments = [(2050, payment_to(&w.keys, 0))].into();
  let cell = WalletCell::new(Ok(w));
  cell.sync_once().await.unwrap();
  let (restore, outputs, balance) =
    cell.with(|w| Ok((w.data.restore_height, w.data.outputs.len(), w.data.balance()))).unwrap();
  // 100 blocks, half as many again, and the margin of 10.
  assert_eq!(restore, Some(2100 - 160));
  assert_eq!(outputs, 1);
  assert!(balance > 0);
  // The start is kept: a reorganization deeper than the wallet remembers
  // scans from it again, and finds the payment again.
  cell
    .with(|w| {
      rollback(w, None);
      Ok(())
    })
    .unwrap();
  assert_eq!(cell.with(|w| Ok(w.data.outputs.len())).unwrap(), 0);
  cell.sync_once().await.unwrap();
  let (restore, outputs) =
    cell.with(|w| Ok((w.data.restore_height, w.data.outputs.len()))).unwrap();
  assert_eq!((restore, outputs), (Some(2100 - 160), 1));
}

#[test]
fn a_new_wallets_start_is_counted_back_from_the_tip() {
  let now = 1_800_000_000;
  // Made this moment: the margin alone.
  assert_eq!(new_wallet_start(5000, Some(now), now), 4990);
  // A day ago: 720 blocks, half as many again, and the margin.
  assert_eq!(new_wallet_start(5000, Some(now - 86_400), now), 5000 - 720 - 360 - 10);
  // Part of a block's time counts as a whole block.
  assert_eq!(new_wallet_start(5000, Some(now - 121), now), 5000 - 2 - 1 - 10);
  // The clock set back since: no time passed, never a start above the tip.
  assert_eq!(new_wallet_start(5000, Some(now + 3600), now), 4990);
  // Longer ago than the chain is long: from the first block.
  assert_eq!(new_wallet_start(100, Some(now - 86_400), now), 0);
  // No time recorded (a wallet file from before it was): the tip, as before.
  assert_eq!(new_wallet_start(5000, None, now), 5000);
}

// ----- A change of server or proxy, and work under way -----

/// The app applies a change of node or proxy (turning Tor on is one) with
/// `init`, whatever the wallet is doing. A catch-up downloading at that moment
/// stops there: it was handed the old client when it began, and used to fetch
/// every batch to the tip with it, over the old route, while the app showed
/// the new one. The next pass uses the new settings.
#[tokio::test]
async fn a_change_of_server_stops_a_catch_up_under_way() {
  // Ten batches to catch up, on either node.
  let old = Arc::new(Mutex::new(Chain { tip: 2949, ..Default::default() }));
  let old_port = serve(daemon(old.clone())).await;
  let new = Arc::new(Mutex::new(Chain { tip: 2949, ..Default::default() }));
  let new_port = serve(daemon(new.clone())).await;
  let mut w = wallet(old_port, Some(1000));
  synced(&mut w, 1999);
  let cell = WalletCell::new(Ok(w));
  {
    let cell = cell.clone();
    let new_address = format!("http://127.0.0.1:{new_port}");
    // While the old node answers the first download.
    old.lock().unwrap().on_blocks = Some(Box::new(move || {
      cell.init(&new_address, "", false).unwrap();
    }));
  }

  let stopped = cell.sync_once().await.unwrap_err();
  assert_eq!(stopped.kind, crate::error::ErrorKind::Superseded);
  assert_eq!(old.lock().unwrap().starts, [2000], "nothing after the change went to the old node");
  assert!(new.lock().unwrap().starts.is_empty());
  assert_eq!(cursor(&cell).1, Some(2000), "and nothing of it was applied");
  // Not the wallet's error: it says nothing about the connection there is now.
  assert_eq!(cell.error(), "");

  cell.sync_once().await.unwrap();
  assert_eq!(old.lock().unwrap().starts, [2000]);
  assert_eq!(new.lock().unwrap().starts.len(), 10);
  assert_eq!(cursor(&cell).1, Some(2950));
}

/// A node that asks the app for a change of settings during the handshake of
/// a new connection: the request given, the wallet's cell (once there is
/// one), and where to point it.
fn changing_settings_at_the_handshake(
  node: Handler,
  cell: Arc<Mutex<Option<Arc<WalletCell>>>>,
  new_address: String,
) -> (Handler, Arc<std::sync::atomic::AtomicUsize>) {
  use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
  let requests = Arc::new(AtomicUsize::new(0));
  let (count, changed) = (requests.clone(), AtomicBool::new(false));
  let handler: Handler = Arc::new(move |route, body| {
    count.fetch_add(1, Ordering::SeqCst);
    // monero-daemon-rpc's batch probe: the first request of a connection.
    if route == "json_rpc" && body.first() == Some(&b'[') && !changed.swap(true, Ordering::SeqCst) {
      let cell = cell.lock().unwrap().clone().unwrap();
      cell.init(&new_address, "", false).unwrap();
    }
    node(route, body)
  });
  (handler, requests)
}

/// The same change arriving while a connection to the old node is being
/// made. That connection was put back as the wallet's once its handshake
/// finished, after `init` had cleared it, and every later sync, fee and
/// decoy request and broadcast reused it until a sync failed.
#[tokio::test]
async fn a_connection_being_made_when_the_server_changes_is_not_kept() {
  use std::sync::atomic::Ordering;
  let old = Arc::new(Mutex::new(Chain { tip: 2010, ..Default::default() }));
  let new = Arc::new(Mutex::new(Chain { tip: 2010, ..Default::default() }));
  let new_port = serve(daemon(new.clone())).await;
  let slot = Arc::new(Mutex::new(None));
  let (handler, old_requests) = changing_settings_at_the_handshake(
    daemon(old.clone()),
    slot.clone(),
    format!("http://127.0.0.1:{new_port}"),
  );
  let old_port = serve(handler).await;
  let mut w = wallet(old_port, Some(1000));
  synced(&mut w, 1999);
  let cell = WalletCell::new(Ok(w));
  *slot.lock().unwrap() = Some(cell.clone());

  let stopped = cell.sync_once().await.unwrap_err();
  assert_eq!(stopped.kind, crate::error::ErrorKind::Superseded);
  assert!(cell.with(|w| Ok(w.conn.is_none())).unwrap(), "the old node's connection was kept");

  let before = old_requests.load(Ordering::SeqCst);
  cell.sync_once().await.unwrap();
  assert_eq!(old_requests.load(Ordering::SeqCst), before, "a later sync went to the old node");
  assert_eq!(new.lock().unwrap().starts, [2000]);
  assert_eq!(cursor(&cell).1, Some(2011));
}

/// A send is published over the settings in force when it goes out. One
/// whose connection was being made when they changed makes it again, rather
/// than broadcasting through the node (and the route) the user just left.
#[tokio::test]
async fn a_send_is_published_over_the_settings_in_force() {
  let old = Arc::new(Mutex::new(Chain::default()));
  let new = Arc::new(Mutex::new(Chain::default()));
  let new_port = serve(daemon(new.clone())).await;
  let slot = Arc::new(Mutex::new(None));
  let (handler, old_requests) = changing_settings_at_the_handshake(
    daemon(old.clone()),
    slot.clone(),
    format!("http://127.0.0.1:{new_port}"),
  );
  let old_port = serve(handler).await;
  let (w, path) = saving_wallet(old_port);
  let cell = WalletCell::new(Ok(w));
  *slot.lock().unwrap() = Some(cell.clone());

  let sent = cell.commit(&built()).await;
  crate::test_support::remove_wallet(&path);

  assert_eq!(sent, Outcome::Taken);
  assert_eq!((old.lock().unwrap().broadcasts, new.lock().unwrap().broadcasts), (0, 1));
  // Nothing more of the handshake went to the old node after the change:
  // only the request it was answering then.
  assert_eq!(old_requests.load(std::sync::atomic::Ordering::SeqCst), 1);
  assert_eq!(cell.with(|w| Ok(w.data.sent.len())).unwrap(), 1);
}

/// What a piece of work may still do to the wallet once the settings it began
/// under are gone: nothing. It is how an answer that had just arrived when
/// they changed is kept from recording a connection, a login or a feed.
#[tokio::test]
async fn work_begun_before_a_change_of_settings_can_no_longer_touch_the_wallet() {
  use crate::error::ErrorKind::Superseded;
  let cell = WalletCell::new(Ok(wallet(1, Some(1000))));
  let touch = |session: &crate::wallet::Session<'_>| session.with(|_| Ok(())).map_err(|e| e.kind);

  let session = cell.session().unwrap();
  assert_eq!(touch(&session), Ok(()));
  // The same settings again (the app reconnecting after a failure) are not
  // a change: work under way carries on, on the route the user chose.
  let same_bundle = |cell: &WalletCell| {
    cell
      .with(|w| {
        w.set_ca_bundle(b"same".to_vec());
        Ok(())
      })
      .unwrap()
  };
  same_bundle(&cell);
  let session = cell.session().unwrap();
  cell.init("http://127.0.0.1:1", "", false).unwrap();
  same_bundle(&cell);
  assert_eq!(touch(&session), Ok(()));
  cell
    .with(|w| {
      w.lws_fees = Some((1, 1, vec![1]));
      Ok(())
    })
    .unwrap();
  cell.init("http://127.0.0.1:2", "", false).unwrap();
  assert_eq!(touch(&session), Err(Superseded));
  assert!(cell.with(|w| Ok(w.lws_fees.is_none())).unwrap(), "the old server's fees are dropped");
  let session = cell.session().unwrap();
  cell.init("http://127.0.0.1:2", "127.0.0.1:9050", false).unwrap();
  assert_eq!(touch(&session), Err(Superseded), "a proxy turned on is a change");

  // Another CA bundle, and a pause, likewise; work begun since is unaffected.
  let session = cell.session().unwrap();
  cell
    .with(|w| {
      w.set_ca_bundle(vec![]);
      Ok(())
    })
    .unwrap();
  assert_eq!(touch(&session), Err(Superseded));
  let session = cell.session().unwrap();
  cell.pause_refresh();
  assert_eq!(touch(&session), Err(Superseded));
  let session = cell.session().unwrap();
  assert_eq!(touch(&session), Ok(()));

  // Work waiting on the network is dropped at once, and by closing the
  // wallet too.
  let waiting = session.run(std::future::pending::<Result<()>>());
  let close = async {
    tokio::time::sleep(std::time::Duration::from_millis(20)).await;
    cell.close();
  };
  let (stopped, ()) = tokio::join!(waiting, close);
  assert_eq!(stopped.unwrap_err().kind, Superseded);
}

// ----- A send racing a lock or a close -----

/// A node-mode wallet with a file and a background copy, pointed at `port`.
fn saving_wallet_with_copy(port: u16) -> (Wallet, PathBuf) {
  let (mut w, path) = saving_wallet(port);
  synced(&mut w, 1999);
  w.store().unwrap();
  w.setup_background_sync(2, "test password").unwrap();
  (w, path)
}

/// The view key is the same in background mode, so the scanner carries on
/// through it and after it.
#[tokio::test]
async fn the_scanner_is_kept_through_background_mode() {
  let chain = Arc::new(Mutex::new(Chain { tip: 2000, ..Default::default() }));
  let port = serve(daemon(chain.clone())).await;
  let (w, path) = saving_wallet_with_copy(port);
  let payments = [3, 4].map(|index| payment_to(&w.keys, index));
  let cell = WalletCell::new(Ok(w));
  cell.sync_once().await.unwrap();
  mark_scanner(&cell);
  let mine = |height, payment| {
    let mut chain = chain.lock().unwrap();
    chain.payments.insert(height, payment);
    chain.tip = height;
  };
  // The newest output: its height, subaddress, and whether its key image is
  // known, which takes the spend key.
  let newest = || {
    cell
      .with(|w| {
        let output = w.data.outputs.last().expect("an output");
        Ok((output.height, output.subaddress, !output.key_image.is_empty()))
      })
      .unwrap()
  };

  cell.with(|w| w.start_background_mode()).unwrap();
  mine(2001, payments[0]);
  cell.sync_once().await.unwrap();
  assert_eq!(newest(), (Some(2001), 3, false));
  assert_eq!(kept_window(&cell), Some(250));

  cell.with(|w| w.stop_background_mode("test password")).unwrap();
  assert_eq!(newest(), (Some(2001), 3, true), "merged into the main wallet");
  mine(2002, payments[1]);
  cell.sync_once().await.unwrap();
  assert_eq!(newest(), (Some(2002), 4, true));
  assert_eq!(kept_window(&cell), Some(250));
  remove_with_copy(&path);
}

/// A transaction paying `RECIPIENT`, with a recognisable key.
fn built_with_secrets() -> crate::send::BuiltTx {
  let mut b = built();
  b.destinations = vec![("RECIPIENT".to_owned(), 1)];
  b.tx_key = Zeroizing::new("ab".repeat(32));
  b
}

/// What the wallet's files hold of the send `hash`: its key and destinations.
fn sent_in_file(path: &std::path::Path, hash: &str) -> Option<(String, Vec<(String, u64)>)> {
  let (data, ..) = crate::files::open(path, "test password", Mode::Node).unwrap();
  data.sent.get(hash).map(|s| (s.tx_key.to_string(), s.destinations.clone()))
}

/// What the background copy holds, decrypted.
fn copy_contents(path: &std::path::Path, key: &str) -> Vec<u8> {
  let key = bytes32(key).unwrap();
  let sealed = std::fs::read(crate::files::background_path(path)).unwrap();
  crate::file::open(crate::file::Kind::Scan, &crate::file::With::Key(&key), &sealed)
    .unwrap()
    .0
    .to_vec()
}

/// Whether `contents` hold the transaction key or the recipient of
/// [`built_with_secrets`].
fn tells_of_the_send(contents: &[u8]) -> bool {
  let holds = |what: &[u8]| contents.windows(what.len()).any(|w| w == what);
  holds(&[0xab; 32]) || holds(b"RECIPIENT")
}

fn remove_with_copy(path: &std::path::Path) {
  crate::test_support::remove_wallet(path);
}

/// App Lock locks a node-mode wallet with background sync (background mode)
/// while a send is with the node. The send stays the main wallet's, with its
/// key, recipient and inputs, and the background copy never holds the key or
/// the recipient. It used to be recorded after the broadcast into whatever
/// the wallet held by then: the view-only copy, whose file then held both,
/// and which unlocking replaced, so the record was gone.
#[tokio::test(flavor = "multi_thread")]
async fn a_send_published_while_the_wallet_locks_stays_the_main_wallets() {
  let chain = Arc::new(Mutex::new(Chain::default()));
  let port = serve(daemon(chain.clone())).await;
  let (w, path) = saving_wallet_with_copy(port);
  let key = w.background_key().unwrap();
  let cell = WalletCell::new(Ok(w));
  let locker = cell.clone();
  chain.lock().unwrap().on_broadcast = Some(Box::new(move || {
    locker.with(|w| w.start_background_mode()).unwrap();
  }));
  let tx = built_with_secrets();
  let hash = hex::encode(tx.hash);

  let sent = cell.commit(&tx).await;
  let in_copy = copy_contents(&path, &key);
  let in_main_file = sent_in_file(&path, &hash);
  cell.with(|w| w.stop_background_mode("test password")).unwrap();
  let after_unlock = cell
    .with(|w| {
      Ok((
        w.data.sent.get(&hash).map(|s| (s.tx_key.to_string(), s.destinations.clone())),
        w.data.pending_key_images().len(),
      ))
    })
    .unwrap();
  remove_with_copy(&path);

  assert_eq!(sent, Outcome::Taken);
  assert_eq!(chain.lock().unwrap().broadcasts, 1);
  let expected = Some(("ab".repeat(32), vec![("RECIPIENT".to_owned(), 1)]));
  assert_eq!(in_main_file, expected, "saved in the main file before it went out");
  assert!(!tells_of_the_send(&in_copy));
  assert_eq!(after_unlock, (expected, 1), "kept at unlock, and its input still reserved");
}

/// The same, with the node refusing the send: its inputs are free, though the
/// main wallet that recorded it is out of memory until the unlock.
#[tokio::test(flavor = "multi_thread")]
async fn a_send_refused_while_the_wallet_locks_is_refused_at_unlock_too() {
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

  let outcome = cell.commit(&tx).await;
  let state = |data: &WalletData| (data.sent[&hash].refused, data.pending_key_images().len());
  let in_background = cell.with(|w| Ok(state(&w.data))).unwrap();
  cell.with(|w| w.stop_background_mode("test password")).unwrap();
  let after_unlock = cell.with(|w| Ok(state(&w.data))).unwrap();
  let (in_main_file, ..) = crate::files::open(&path, "test password", Mode::Node).unwrap();
  remove_with_copy(&path);

  assert_eq!(outcome, Outcome::Refused("double spend".to_owned()));
  assert_eq!((in_background, after_unlock), ((true, 0), (true, 0)));
  assert_eq!(state(&in_main_file), (true, 0), "and saved so");
}

/// A wallet already locked sends nothing, and says so.
#[tokio::test]
async fn a_send_on_a_locked_wallet_never_goes_out() {
  let chain = Arc::new(Mutex::new(Chain::default()));
  let port = serve(daemon(chain.clone())).await;
  let (w, path) = saving_wallet_with_copy(port);
  let key = w.background_key().unwrap();
  let cell = WalletCell::new(Ok(w));
  cell.with(|w| w.start_background_mode()).unwrap();

  let outcome = cell.commit(&built_with_secrets()).await;
  let in_copy = copy_contents(&path, &key);
  remove_with_copy(&path);

  assert_eq!(outcome, Outcome::NotSent("the wallet is locked".to_owned()));
  assert_eq!(chain.lock().unwrap().broadcasts, 0);
  assert!(!tells_of_the_send(&in_copy));
}

/// The app closes the wallet (App Lock in light-wallet mode or with no
/// background copy, a full lock, the wallet disposed) while a send is with
/// the node. The send is in the wallet file, and the app learns that it went
/// out. It used to be recorded nowhere, and the app's next question about
/// the transaction was answered "unknown transaction handle", which it
/// showed as an unknown error with the send sheet still open.
#[tokio::test(flavor = "multi_thread")]
async fn a_send_published_while_the_wallet_closes_is_saved_and_reported() {
  use crate::api::{dispatch, register_built};
  let chain = Arc::new(Mutex::new(Chain::default()));
  let port = serve(daemon(chain.clone())).await;
  let (w, path) = saving_wallet(port);
  let tx = built_with_secrets();
  let hash = hex::encode(tx.hash);
  let (wallet, handle) = register_built(WalletCell::new(Ok(w)), tx);
  chain.lock().unwrap().on_broadcast = Some(Box::new(move || {
    let params = serde_json::json!({"wallet": wallet, "store": false});
    // From another thread, as another isolate's call.
    std::thread::spawn(move || dispatch("wallet.close", &params)).join().unwrap().unwrap();
  }));

  let params = serde_json::json!({"tx": handle});
  let committed =
    tokio::task::spawn_blocking(move || dispatch("tx.commit", &params)).await.unwrap();
  let error = dispatch("tx.error", &serde_json::json!({"tx": handle}));
  let gone = dispatch("wallet.height", &serde_json::json!({"wallet": wallet}));
  let in_file = sent_in_file(&path, &hash);
  crate::test_support::remove_wallet(&path);

  assert_eq!(chain.lock().unwrap().broadcasts, 1);
  assert!(gone.is_err(), "the wallet did close");
  assert_eq!(committed.unwrap(), serde_json::json!("taken"));
  assert_eq!(error.unwrap(), serde_json::json!(""));
  assert_eq!(in_file, Some(("ab".repeat(32), vec![("RECIPIENT".to_owned(), 1)])));
}

#[path = "send_again_tests.rs"]
mod send_again;

#[path = "unsettled_tests.rs"]
mod unsettled;

/// A build waits for the node for as long as that takes. It holds no spend key
/// meanwhile, before a lock (background mode) and after it.
#[tokio::test]
async fn a_build_that_waits_for_the_node_holds_no_spend_key() {
  use core::{
    future::Future,
    task::{Context, Poll},
  };

  let asked = Arc::new(Mutex::new(false));
  let seen = Arc::clone(&asked);
  let port = serve(Arc::new(move |route, body| {
    let body = String::from_utf8_lossy(body).into_owned();
    match route {
      "json_rpc" if body.trim_start().starts_with('[') => json(serde_json::json!([])),
      "json_rpc" if body.contains("get_fee_estimate") => json(serde_json::json!({
      "jsonrpc": "2.0", "id": 0, "result": {
        "status": "OK", "fees": [20000, 80000, 320000, 4000000], "fee": 20000,
        "quantization_mask": 10000,
      }})),
      "json_rpc" => json(serde_json::json!({
        "jsonrpc": "2.0", "id": 0,
        "result": "48ca7cd3c8de5b6a4d53d2861fbdaedca141553559f9be9520068053cda8430b",
      })),
      // What a build asks once it has its inputs. No answer comes.
      "get_height" => {
        *seen.lock().unwrap() = true;
        (crate::test_support::SILENT, vec![])
      }
      other => panic!("unexpected route {other}"),
    }
  }))
  .await;
  let path = temp_path("oxide-build-waits");
  let keys = random_keys(Network::Testnet);
  let spend = *keys.secret_spend_bytes().unwrap();
  let to = random_keys(Network::Testnet).address(0, 0).unwrap().to_string();
  let new = crate::wallet::NewWallet {
    path: path.clone(),
    password: Zeroizing::new("pw".to_owned()),
    network: Network::Testnet,
    mode: Mode::Node,
    replace: false,
  };
  let mut w = Wallet::create(new, keys, NewSeed::none(), Some(1000)).unwrap();
  w.setup_background_sync(2, "pw").unwrap();
  let cell = WalletCell::new(Ok(w));
  cell.init(&format!("http://127.0.0.1:{port}"), "", false).unwrap();

  let mut build = Box::pin(cell.build(vec![(to, 1)], false, 0));
  let holds = |build: &_| {
    // SAFETY: the bytes of a live value, only read, and only compared.
    let bytes =
      unsafe { core::slice::from_raw_parts((build as *const _) as *const u8, size_of_val(build)) };
    bytes.windows(32).any(|w| *w == spend)
  };
  let mut waited = 0;
  while !*asked.lock().unwrap() {
    let mut cx = Context::from_waker(futures_util::task::noop_waker_ref());
    if let Poll::Ready(r) = build.as_mut().poll(&mut cx) {
      panic!("ended early: {:?}", r.map(|_| ()).map_err(|e| e.message));
    }
    assert!(!holds(&*build));
    tokio::time::sleep(std::time::Duration::from_millis(5)).await;
    waited += 1;
    assert!(waited < 2000, "never got to the height request");
  }
  assert!(!holds(&*build), "waiting for the node");

  cell.with(Wallet::start_background_mode).unwrap();
  assert!(!cell.with(|w| Ok(w.keys.has_spend())).unwrap());
  assert!(!holds(&*build), "after the lock");
  // What the app does first as it locks: the build ends at once.
  cell.pause_refresh();
  let ended = tokio::time::timeout(std::time::Duration::from_secs(1), build.as_mut()).await;
  assert!(matches!(ended, Ok(Err(_))));
  drop(build);
  cell.close();
  crate::test_support::remove_wallet(&path);
}

/// A sync waits for the one under way before it begins. A pause meanwhile ends
/// both: the second would otherwise go on to ask the server.
#[tokio::test]
async fn a_pause_ends_a_sync_that_waits_for_another() {
  let port = serve(Arc::new(|_, _| (crate::test_support::SILENT, vec![]))).await;
  let path = temp_path("oxide-queued-sync");
  let new = crate::test_support::new_wallet(&path, "pw", Network::Testnet, Mode::Lws);
  let w = Wallet::create(new, random_keys(Network::Testnet), NewSeed::none(), Some(1000)).unwrap();
  let cell = WalletCell::new(Ok(w));
  cell.init(&format!("http://127.0.0.1:{port}"), "", true).unwrap();
  let sync = |cell: Arc<WalletCell>| tokio::spawn(async move { cell.sync_once().await.is_err() });
  let first = sync(cell.clone());
  tokio::time::sleep(std::time::Duration::from_millis(50)).await;
  let second = sync(cell.clone());
  tokio::time::sleep(std::time::Duration::from_millis(50)).await;

  cell.pause_refresh();
  for sync in [first, second] {
    let ended = tokio::time::timeout(std::time::Duration::from_secs(2), sync).await;
    assert!(ended.expect("still asking the server").unwrap());
  }
  cell.close();
  crate::test_support::remove_wallet(&path);
}

/// The password is right and the disk takes no save. The app is told that it
/// failed and goes on as view-only, so there is no spend key, and what the next
/// unlock has to carry over is still there.
#[cfg(unix)]
#[test]
fn an_unlock_that_cannot_save_holds_no_spend_key() {
  use std::{fs, os::unix::fs::PermissionsExt};

  let path = temp_path("oxide-unlock-full-disk");
  let new = crate::test_support::new_wallet(&path, "pw", Network::Testnet, Mode::Node);
  let mut w =
    Wallet::create(new, random_keys(Network::Testnet), NewSeed::none(), Some(1000)).unwrap();
  w.setup_background_sync(2, "pw").unwrap();
  let image = "11".repeat(32);
  w.start_background_mode().unwrap();
  w.data.synced_height += 10;
  let height = w.data.synced_height;
  w.keep_ring_for_main(&image, vec![1, 2, 3]);

  let dir = path.with_extension("mox");
  let allow = |files: u32, folder: u32| {
    fs::set_permissions(&dir, fs::Permissions::from_mode(0o755)).unwrap();
    for file in fs::read_dir(&dir).unwrap() {
      fs::set_permissions(file.unwrap().path(), fs::Permissions::from_mode(files)).unwrap();
    }
    fs::set_permissions(&dir, fs::Permissions::from_mode(folder)).unwrap();
  };
  allow(0o400, 0o555);
  assert!(w.stop_background_mode("pw").is_err());
  allow(0o600, 0o755);
  assert!(!w.keys.has_spend());
  assert_eq!(w.data.synced_height, height);

  w.stop_background_mode("pw").unwrap();
  assert!(w.keys.has_spend());
  assert_eq!(w.data.synced_height, height);
  assert_eq!(w.data.rings[&image], [1, 2, 3]);
  drop(w);
  crate::test_support::remove_wallet(&path);
}
