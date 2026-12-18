//! One wallet without a network: closing, and leaving background mode.

use monero_wallet::address::Network;

use super::*;
use crate::test_support::{random_keys, temp_path};

/// A node-mode wallet saved at a fresh path, with background sync set up.
fn wallet_with_background_copy(password: &str) -> (Box<Wallet>, PathBuf) {
  let path = temp_path("oxide-wallet-test");
  let keys = random_keys(Network::Testnet);
  let mut w =
    Wallet::create(path.clone(), password, keys, Mode::Node, SeedRecord::None, Some(1000)).unwrap();
  w.setup_background_sync(2, password, "cache password").unwrap();
  (w, path)
}

fn remove(path: &std::path::Path) {
  crate::test_support::remove_wallet(path);
  crate::test_support::remove_wallet(&background::copy_path(path));
}

#[test]
fn a_wrong_password_keeps_the_wallet_in_background_mode() {
  let (mut w, path) = wallet_with_background_copy("wallet password");
  w.start_background_mode().unwrap();
  assert!(w.background_mode && !w.keys.has_spend() && w.file_key.is_none());

  let refused = w.stop_background_mode("not the password");
  let still_background = w.background_mode && !w.keys.has_spend() && w.file_key.is_none();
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
  let w = Wallet::create(path.clone(), "pw", keys, Mode::Node, SeedRecord::None, None).unwrap();
  let cell = WalletCell::new(Ok(w));
  // As a built transaction holds it.
  let held = cell.clone();
  cell.close();
  crate::test_support::remove_wallet(&path);
  let error = held.with(|w| Ok(w.keys.has_spend())).unwrap_err().message;
  assert_eq!(error, "wallet is not open");
}

#[test]
fn turning_background_sync_off_removes_the_copy_and_any_unfinished_save() {
  let (mut w, path) = wallet_with_background_copy("wallet password");
  let copy = background::copy_path(&path);
  // A save of the copy cut short, by an unattended run that had it open and
  // by the main wallet beside it: each writes through a file of its own.
  let mut unfinished = copy.clone().into_os_string();
  unfinished.push(".oxide-tmp");
  std::fs::write(&unfinished, b"cut short").unwrap();
  let mut unfinished_main = copy.clone().into_os_string();
  unfinished_main.push(".oxide-tmp-main");
  std::fs::write(&unfinished_main, b"cut short").unwrap();
  assert!(copy.exists());

  let result = w.setup_background_sync(0, "wallet password", "");
  let (copy_left, unfinished_left) = (
    copy.exists(),
    PathBuf::from(&unfinished).exists() || PathBuf::from(&unfinished_main).exists(),
  );
  // Closed first: an open wallet holds its file.
  drop(w);
  let reopened = Wallet::open(path.clone(), "wallet password", 1, Mode::Node)
    .map(|w| (w.background_sync_type(), w.background_key.is_none()));
  remove(&path);

  result.unwrap();
  assert!(!copy_left && !unfinished_left);
  assert_eq!(reopened.unwrap(), (0, true));
}

#[test]
fn subaddresses_are_handed_out_up_to_the_limit() {
  let path = temp_path("oxide-wallet-test");
  let keys = random_keys(Network::Testnet);
  let mut w = Wallet::create(path.clone(), "pw", keys, Mode::Node, SeedRecord::None, None).unwrap();
  crate::test_support::remove_wallet(&path);
  assert!(w.address(0, MAX_SUBADDRESS).is_ok());
  assert!(w.address(0, MAX_SUBADDRESS + 1).is_err());
  assert_eq!(w.data.max_subaddress, MAX_SUBADDRESS);
}

/// An open wallet holds its file: a second open is refused until the first
/// is closed, in words nothing reads as a damaged file. Two copies of the app
/// otherwise each saved their whole state over the other's.
#[test]
fn a_wallet_file_is_held_while_it_is_open() {
  let path = temp_path("oxide-wallet-test");
  let keys = random_keys(Network::Testnet);
  let first =
    Wallet::create(path.clone(), "pw", keys, Mode::Node, SeedRecord::None, Some(1)).unwrap();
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
    assert!(e.message.starts_with(file::ALREADY_OPEN), "{}", e.message);
    // What MoneroWallet takes for an unreadable file, and then deletes.
    for word in ["decrypt", "msgpack", "schema", "unable to open wallet file", "corrupt"] {
      assert!(!e.message.to_lowercase().contains(word), "{}", e.message);
    }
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
  let (main, path) = wallet_with_background_copy("wallet password");
  let copy_path = background::copy_path(&path);
  // Held separately from the main wallet's file, as wallet2's are.
  let unattended = Wallet::open(copy_path.clone(), "cache password", 1, Mode::Node).unwrap();
  assert!(unattended.data.is_background && !unattended.keys.has_spend());
  let key = main.background_key.as_ref().unwrap();

  let unreadable = std::sync::atomic::AtomicUsize::new(0);
  let failed = std::sync::atomic::AtomicUsize::new(0);
  let count = |n: &std::sync::atomic::AtomicUsize| {
    n.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
  };
  std::thread::scope(|s| {
    for writer in [&main, &unattended] {
      s.spawn(|| {
        for _ in 0..150 {
          if writer.store().is_err() {
            count(&failed);
          }
          if file::read_with_key(&copy_path, key).is_err() {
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
