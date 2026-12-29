//! One wallet without a network: closing, and leaving background mode.

use monero_wallet::address::Network;

use super::*;
use crate::test_support::{new_wallet, random_keys, remove_wallet as remove, temp_path};

/// A node-mode wallet saved at a fresh path, with background sync set up.
fn wallet_with_background_copy(password: &str) -> (Box<Wallet>, PathBuf) {
  let path = temp_path("oxide-wallet-test");
  let keys = random_keys(Network::Testnet);
  let mut w = Wallet::create(
    new_wallet(&path, password, Network::Testnet, Mode::Node),
    keys,
    SeedRecord::None,
    Some(1000),
  )
  .unwrap();
  w.setup_background_sync(2, password).unwrap();
  (w, path)
}

#[test]
fn a_wrong_password_keeps_the_wallet_in_background_mode() {
  let (mut w, path) = wallet_with_background_copy("wallet password");
  w.start_background_mode().unwrap();
  assert!(w.background_mode && !w.keys.has_spend() && w.files.is_none());

  let refused = w.stop_background_mode("not the password");
  let still_background = w.background_mode && !w.keys.has_spend() && w.files.is_none();
  let resumed = w.stop_background_mode("wallet password");
  let spends = w.keys.has_spend();
  remove(&path);

  assert!(refused.is_err());
  assert!(still_background, "nothing secret came back");
  resumed.unwrap();
  assert!(!w.background_mode && spends);
}

#[test]
fn closing_drops_the_wallet_whatever_still_holds_the_cell() {
  let path = temp_path("oxide-wallet-test");
  let keys = random_keys(Network::Testnet);
  let w = Wallet::create(
    new_wallet(&path, "pw", Network::Testnet, Mode::Node),
    keys,
    SeedRecord::None,
    None,
  )
  .unwrap();
  let cell = WalletCell::new(Ok(w));
  // As a built transaction holds it.
  let held = cell.clone();
  cell.close();
  remove(&path);
  let error = held.with(|w| Ok(w.keys.has_spend())).unwrap_err().message;
  assert_eq!(error, "wallet is not open");
}

#[test]
fn turning_background_sync_off_removes_the_copy_and_any_unfinished_save() {
  let (mut w, path) = wallet_with_background_copy("wallet password");
  let copy = files::background_path(&path);
  // A save of the copy cut short, by an unattended run that had it open and
  // by the main wallet beside it: each writes through a file of its own.
  let unfinished = [".tmp", ".tmp-main"].map(|temp| crate::file::beside(&copy, temp));
  for path in &unfinished {
    std::fs::write(path, b"cut short").unwrap();
  }
  assert!(copy.exists());

  let result = w.setup_background_sync(0, "wallet password");
  let left = copy.exists() || unfinished.iter().any(|path| path.exists());
  // Closed first: an open wallet holds its files.
  drop(w);
  let reopened = Wallet::open(path.clone(), "wallet password", 1, Mode::Node)
    .map(|w| (w.background_sync_type(), w.background_key().is_none()));
  remove(&path);

  assert!(result.unwrap().is_none());
  assert!(!left);
  assert_eq!(reopened.unwrap(), (0, true));
}

#[test]
fn subaddresses_are_handed_out_up_to_the_limit() {
  let path = temp_path("oxide-wallet-test");
  let keys = random_keys(Network::Testnet);
  let mut w = Wallet::create(
    new_wallet(&path, "pw", Network::Testnet, Mode::Node),
    keys,
    SeedRecord::None,
    None,
  )
  .unwrap();
  remove(&path);
  assert!(w.address(0, MAX_SUBADDRESS).is_ok());
  assert!(w.address(0, MAX_SUBADDRESS + 1).is_err());
  assert_eq!(w.data.max_subaddress, MAX_SUBADDRESS);
}

/// The history names the address a payment came to. That does not widen the scan
/// to it, unless a scan would have got there. One beyond the limit can be in a
/// scan saved by an earlier version.
#[test]
fn naming_the_address_of_a_payment_does_not_widen_the_scan() {
  let keys = random_keys(Network::Testnet);
  let address = keys.address(0, 0).unwrap().to_string();
  let mut w = Wallet::lws_view_only(&address, &keys.secret_view_hex(), 1).unwrap();
  for index in [MAX_SUBADDRESS + 150, 99_999, 340] {
    assert_eq!(w.paid_address(0, index).unwrap(), keys.address(0, index).unwrap().to_string());
    assert_eq!(w.data.max_subaddress, 0);
  }
  for index in [150, 340] {
    w.paid_address(0, index).unwrap();
    assert_eq!(w.data.max_subaddress, index);
  }
}

/// Whoever is shown an address may be paid there, so the scan covers it however
/// far it is, and also when it was used before.
#[test]
fn an_address_that_is_shown_is_scanned_for() {
  let keys = random_keys(Network::Testnet);
  let address = keys.address(0, 0).unwrap().to_string();
  let mut w = Wallet::lws_view_only(&address, &keys.secret_view_hex(), 1).unwrap();
  let output = crate::send::tests::signed_offline().inputs.remove(0);
  w.data.outputs = vec![OwnedOutput { subaddress: 99_999, ..output }];
  for index in [5_000, 99_999] {
    w.address(0, index).unwrap();
    assert_eq!(w.data.max_subaddress, index);
  }
  w.address(0, 1).unwrap();
  assert_eq!(w.data.max_subaddress, 99_999);
}

/// An open wallet holds its file: a second open is refused until the first
/// is closed, in words nothing reads as a damaged file. Two copies of the app
/// otherwise each saved their whole state over the other's.
#[test]
fn a_wallet_file_is_held_while_it_is_open() {
  let path = temp_path("oxide-wallet-test");
  let keys = random_keys(Network::Testnet);
  let first = Wallet::create(
    new_wallet(&path, "pw", Network::Testnet, Mode::Node),
    keys,
    SeedRecord::None,
    Some(1),
  )
  .unwrap();
  let Err(refused) = Wallet::open(path.clone(), "pw", 1, Mode::Node) else {
    panic!("opened a wallet file that is held")
  };
  // The lock comes before the password: no second copy learns whether its
  // password was right from a file it may not have.
  let Err(refused_wrong) = Wallet::open(path.clone(), "not the password", 1, Mode::Node) else {
    panic!("opened a wallet file that is held")
  };
  drop(first);
  let reopened = Wallet::open(path.clone(), "pw", 1, Mode::Node).map(|_| ());
  remove(&path);

  for e in [&refused, &refused_wrong] {
    assert_eq!(e.kind, ErrorKind::AlreadyOpen);
    assert!(e.message.starts_with(crate::file::ALREADY_OPEN), "{}", e.message);
  }
  reopened.unwrap();
}

/// A background copy has two writers: an unattended run that has it open,
/// and the main wallet beside it, which refreshes it with every save. Each
/// writes through a temporary file of its own, so the copy is always one
/// whole save or the other. Through one shared file their writes mixed, and
/// a file that opened under no key was renamed into place.
#[test]
fn the_background_copys_two_writers_never_mix_their_saves() {
  let (mut main, path) = wallet_with_background_copy("wallet password");
  let key = main.background_key().unwrap();
  // Held separately from the main wallet, as wallet2's are.
  let mut unattended = Wallet::open_background(path.clone(), &key, 1).unwrap();
  assert!(unattended.data.is_background && !unattended.keys.has_spend());
  let mut secret = [0; 32];
  hex::decode_to_slice(key.as_str(), &mut secret).unwrap();

  let unreadable = std::sync::atomic::AtomicUsize::new(0);
  let failed = std::sync::atomic::AtomicUsize::new(0);
  let count = |n: &std::sync::atomic::AtomicUsize| {
    n.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
  };
  std::thread::scope(|s| {
    for writer in [&mut main, &mut unattended] {
      s.spawn(|| {
        for i in 0..100 {
          // Something to save each time.
          writer.data.max_subaddress = i;
          if writer.store().is_err() {
            count(&failed);
          }
          if files::open_background(&path, &secret).is_err() {
            count(&unreadable);
          }
        }
      });
    }
  });
  drop(unattended);
  remove(&path);
  assert_eq!(failed.into_inner(), 0, "saves that failed");
  assert_eq!(unreadable.into_inner(), 0, "reads that found a copy that would not open");
}
