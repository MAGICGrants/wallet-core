//! A command-line driver for the JSON API, for testing against a real
//! network without the app. Throwaway test wallets only.
//!
//! ```text
//! oxide_cli new     <wallet path> <password> <network 0|1|2> <node|lws> <server url> [proxy]
//! oxide_cli status  <wallet path> <password> <network> <node|lws> <server url> [proxy]
//! oxide_cli migrate <wallet path> <password> <network> <node|lws> -
//! oxide_cli send    <wallet path> <password> <network> <node|lws> <server url> <address> <piconero|all>
//! oxide_cli build   <wallet path> <password> <network> <node|lws> <server url> <address> <piconero|all>
//! oxide_cli address <wallet path> <password> <network> <node|lws> <server url> <subaddress index>
//! oxide_cli watch   <wallet path> <password> <network> lws <server url> <seconds>
//! ```
//!
//! `build` is `send` without publishing (the rings it chose are kept).
//! `watch` connects once, then for that many seconds only reads the wallet,
//! printing each change: what a light-wallet server's `/feed` pushes shows
//! up with no refresh asked for.
//! `address` prints a subaddress of account 0 without saving that it was
//! handed out.
//!
//! Environment: `OXIDE_CLI_RESTORE_HEIGHT` sets the restore height of a wallet
//! that has scanned nothing, as the app does after creating a node-mode
//! wallet; `OXIDE_CLI_SHOW_VIEW_KEY` prints the private view key, to query a
//! light-wallet server by hand; `OXIDE_CLI_WATCH_AFTER` (seconds) keeps
//! `send` watching the wallet after publishing, as `watch` does.

use serde_json::{json, Value};

fn call(method: &str, params: Value) -> Value {
  let answer: Value = serde_json::from_str(&monero_oxide_ffi::call(
    &json!({"method": method, "params": params}).to_string(),
  ))
  .unwrap();
  if let Some(err) = answer.get("err") {
    panic!("{method}: {err}");
  }
  answer["ok"].clone()
}

fn main() {
  let args: Vec<String> = std::env::args().collect();
  if args[1].starts_with("bg-") {
    return background_main(&args);
  }
  let (cmd, path, password, network) =
    (&args[1], &args[2], &args[3], args[4].parse::<i64>().unwrap());
  let light = args[5] == "lws";
  let manager = call("manager.get", json!({"kind": if light { "lws" } else { "node" }}));
  if cmd == "migrate" {
    // Take over what an earlier app left at the path, then show it.
    println!("found: {}", call("manager.wallet_probe", json!({"path": path})));
    let report = call(
      "wallet.migrate",
      json!({
        "manager": manager, "path": path, "password": password, "network": network,
        "seed": null, "known": {"app_version": "oxide_cli"},
      }),
    );
    println!("migrated: {report}");
    let wallet = call(
      "wallet.open",
      json!({"manager": manager, "path": path, "password": password, "network": network}),
    );
    for method in ["error_kind", "open_notes", "migration", "stats", "height", "restore_height"] {
      println!("{method}: {}", call(&format!("wallet.{method}"), json!({"wallet": wallet})));
    }
    call("wallet.close", json!({"wallet": wallet, "store": true}));
    return;
  }
  let server = &args[6];

  let wallet = if cmd == "new" {
    let phrase =
      polyseed::Polyseed::new(&mut rand_core::OsRng, polyseed::Language::English).to_string();
    call(
      "wallet.restore_polyseed",
      json!({
        "manager": manager, "mnemonic": phrase.as_str(), "offset": "", "restore_height": 0,
        "path": path, "password": password, "new_wallet": true, "network": network, "replace": false,
      }),
    )
  } else {
    call(
      "wallet.open",
      json!({"manager": manager, "path": path, "password": password, "network": network}),
    )
  };
  let error = call("wallet.error", json!({"wallet": wallet}));
  assert_eq!(error, json!(""), "open: {error}");
  if cmd == "address" {
    let index = args[7].parse::<u64>().unwrap();
    println!(
      "subaddress {index}: {}",
      call("wallet.address", json!({"wallet": wallet, "account": 0, "index": index}))
    );
    call("wallet.close", json!({"manager": manager, "wallet": wallet, "store": false}));
    return;
  }
  // What the app does right after creating a node-mode polyseed wallet.
  if let Ok(height) = std::env::var("OXIDE_CLI_RESTORE_HEIGHT") {
    call(
      "wallet.set_restore_height",
      json!({"wallet": wallet, "height": height.parse::<u64>().unwrap()}),
    );
  }

  let spends = cmd == "send" || cmd == "build";
  let proxy =
    if spends || cmd == "watch" { String::new() } else { args.get(7).cloned().unwrap_or_default() };
  call(
    "wallet.init",
    json!({"wallet": wallet, "daemon_address": server, "proxy_address": proxy, "light_wallet": light}),
  );
  let connected = call("wallet.connect", json!({"wallet": wallet}));
  println!("connected: {connected} {}", call("wallet.error", json!({"wallet": wallet})));
  let t = std::time::Instant::now();
  let ok = call("wallet.refresh", json!({"wallet": wallet}));
  println!(
    "refresh: {ok} in {:?} {}",
    t.elapsed(),
    call("wallet.error", json!({"wallet": wallet}))
  );
  println!(
    "address: {}",
    call("wallet.address", json!({"wallet": wallet, "account": 0, "index": 0}))
  );
  // Throwaway test wallets only: lets a light-wallet server be queried by hand.
  if std::env::var("OXIDE_CLI_SHOW_VIEW_KEY").is_ok() {
    println!("view key: {}", call("wallet.secret_view_key", json!({"wallet": wallet})));
  }
  println!("stats: {}", call("wallet.stats", json!({"wallet": wallet})));
  println!("daemon height: {}", call("wallet.daemon_height", json!({"wallet": wallet})));
  println!("restore height: {}", call("wallet.restore_height", json!({"wallet": wallet})));
  for tx in
    call("wallet.history", json!({"wallet": wallet, "with_tx_keys": true})).as_array().unwrap()
  {
    println!("tx: {tx}");
  }

  if cmd == "watch" {
    watch(&wallet, args[7].parse().unwrap());
  }

  if spends {
    let (to, amount) = (&args[7], &args[8]);
    let sweep = amount == "all";
    let amount = if sweep { "0".to_owned() } else { amount.clone() };
    let fee = call(
      "wallet.estimate_fee",
      json!({"wallet": wallet, "destinations": [to], "amounts": [amount], "priority": 0}),
    );
    println!("estimated fee: {fee}");
    let tx = call(
      "wallet.create_tx",
      json!({
        "wallet": wallet, "destinations": [to], "amounts": [amount], "sweep_all": sweep, "priority": 0,
      }),
    );
    let error = call("tx.error", json!({"tx": tx}));
    assert_eq!(error, json!(""), "create_tx: {error}");
    println!(
      "built {} amount {} fee {}",
      call("tx.ids", json!({"tx": tx})),
      call("tx.amount", json!({"tx": tx})),
      call("tx.fee", json!({"tx": tx}))
    );
    if cmd == "build" {
      println!("built only, not published");
    } else {
      let committed = call("tx.commit", json!({"tx": tx}));
      println!("committed: {committed} {}", call("tx.error", json!({"tx": tx})));
      if let Ok(seconds) = std::env::var("OXIDE_CLI_WATCH_AFTER") {
        watch(&wallet, seconds.parse().unwrap());
      }
    }
  }
  println!(
    "stored: {}",
    call("wallet.close", json!({"manager": manager, "wallet": wallet, "store": true}))
  );
}

/// Print the wallet's state whenever it changes, for `seconds`, asking the
/// server for nothing.
fn watch(wallet: &Value, seconds: u64) {
  let start = std::time::Instant::now();
  let mut last = String::new();
  while start.elapsed() < std::time::Duration::from_secs(seconds) {
    let history: Vec<String> =
      call("wallet.history", json!({"wallet": wallet, "with_tx_keys": false}))
        .as_array()
        .unwrap()
        .iter()
        .map(|tx| {
          format!(
            "{}{}@{}{}",
            if tx["direction"] == 1 { "-" } else { "+" },
            tx["amount"].as_str().unwrap(),
            tx["blockHeight"],
            if tx["isPending"] == true { "(pending)" } else { "" }
          )
        })
        .collect();
    let now = format!(
      "stats {} daemon height {} connected {} error {:?} txs [{}]",
      call("wallet.stats", json!({"wallet": wallet})),
      call("wallet.daemon_height", json!({"wallet": wallet})),
      call("wallet.connected", json!({"wallet": wallet})),
      call("wallet.error", json!({"wallet": wallet})),
      history.join(" ")
    );
    if now != last {
      println!("[{:>6.1}s] {now}", start.elapsed().as_secs_f64());
      last = now;
    }
    std::thread::sleep(std::time::Duration::from_millis(250));
  }
}

/// Background-sync drivers, used when the first argument starts with `bg-`:
///
/// ```text
/// oxide_cli bg-setup  <wallet> <password> <network> <server>   (prints the copy's key)
/// oxide_cli bg-run    <wallet> <the copy's key> <network> <server>
/// oxide_cli bg-inproc <wallet> <password> <network> <server>
/// ```
fn background_main(args: &[String]) {
  let (cmd, path, password, network, server) =
    (&args[1], &args[2], &args[3], args[4].parse::<i64>().unwrap(), &args[5]);
  let manager = call("manager.get", json!({"kind": "node"}));
  let wallet = if cmd == "bg-run" {
    call("wallet.open_background", json!({"path": path, "key": password, "network": network}))
  } else {
    call(
      "wallet.open",
      json!({"manager": manager, "path": path, "password": password, "network": network}),
    )
  };
  let error = call("wallet.error", json!({"wallet": wallet}));
  assert_eq!(error, json!(""), "open: {error}");
  println!(
    "opened: background wallet {} type {}",
    call("wallet.is_background_wallet", json!({"wallet": wallet})),
    call("wallet.background_sync_type", json!({"wallet": wallet}))
  );
  println!("stats at open: {}", call("wallet.stats", json!({"wallet": wallet})));
  let sync = |label: &str| {
    call(
      "wallet.init",
      json!({"wallet": wallet, "daemon_address": server, "proxy_address": "", "light_wallet": false}),
    );
    call("wallet.connect", json!({"wallet": wallet}));
    let t = std::time::Instant::now();
    let ok = call("wallet.refresh", json!({"wallet": wallet}));
    println!(
      "{label}: refresh {ok} in {:?} {}",
      t.elapsed(),
      call("wallet.error", json!({"wallet": wallet}))
    );
    println!("{label}: stats {}", call("wallet.stats", json!({"wallet": wallet})));
  };
  match cmd.as_str() {
    "bg-setup" => {
      let key = call(
        "wallet.setup_background_sync",
        json!({"wallet": wallet, "type": 2, "wallet_password": password}),
      );
      println!(
        "setup: key {key} {} -> type {}",
        call("wallet.error", json!({"wallet": wallet})),
        call("wallet.background_sync_type", json!({"wallet": wallet}))
      );
    }
    "bg-run" => {
      sync("background run");
      println!(
        "seed: {:?}",
        monero_oxide_ffi::call(
          &json!({"method": "wallet.seed", "params": {"wallet": wallet, "offset": ""}}).to_string()
        )
      );
      println!("spend key: {}", call("wallet.secret_spend_key", json!({"wallet": wallet})));
    }
    "bg-inproc" => {
      sync("foreground");
      let ok = call("wallet.start_background_sync", json!({"wallet": wallet}));
      println!("start background mode: {ok} {}", call("wallet.error", json!({"wallet": wallet})));
      println!(
        "spend key in background mode: {}",
        call("wallet.secret_spend_key", json!({"wallet": wallet}))
      );
      sync("background mode");
      let bad = call("wallet.stop_background_sync", json!({"wallet": wallet, "password": "wrong"}));
      println!(
        "stop with a wrong password: {bad} {}",
        call("wallet.error", json!({"wallet": wallet}))
      );
      let ok = call("wallet.stop_background_sync", json!({"wallet": wallet, "password": password}));
      println!("stop: {ok} {}", call("wallet.error", json!({"wallet": wallet})));
      println!("after stop: stats {}", call("wallet.stats", json!({"wallet": wallet})));
    }
    _ => panic!("unknown command"),
  }
  for tx in
    call("wallet.history", json!({"wallet": wallet, "with_tx_keys": false})).as_array().unwrap()
  {
    println!(
      "tx: {} {} at {} pending {}",
      tx["direction"], tx["amount"], tx["blockHeight"], tx["isPending"]
    );
  }
  println!(
    "closed: {}",
    call("wallet.close", json!({"manager": manager, "wallet": wallet, "store": true}))
  );
}
