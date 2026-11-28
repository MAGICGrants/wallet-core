//! One wallet without a network: closing, and leaving background mode.

use monero_wallet::address::Network;

use super::*;
use crate::test_support::{random_keys, temp_path};

/// A node-mode wallet saved at a fresh path, with background sync set up.
fn wallet_with_background_copy(password: &str) -> (Wallet, PathBuf) {
  let path = temp_path("oxide-wallet-test");
  let keys = random_keys(Network::Testnet);
  let mut w =
    Wallet::create(path.clone(), password, keys, Mode::Node, SeedRecord::None, Some(1000)).unwrap();
  w.setup_background_sync(2, password, "cache password").unwrap();
  (w, path)
}

fn remove(path: &std::path::Path) {
  let _ = std::fs::remove_file(path);
  let _ = std::fs::remove_file(background::copy_path(path));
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
  let _ = std::fs::remove_file(&path);
  let error = held.with(|w| Ok(w.keys.has_spend())).unwrap_err().message;
  assert_eq!(error, "wallet is not open");
}

#[test]
fn turning_background_sync_off_removes_the_copy_and_any_unfinished_save() {
  let (mut w, path) = wallet_with_background_copy("wallet password");
  let copy = background::copy_path(&path);
  let mut unfinished = copy.clone().into_os_string();
  unfinished.push(".oxide-tmp");
  std::fs::write(&unfinished, b"cut short").unwrap();
  assert!(copy.exists());

  let result = w.setup_background_sync(0, "wallet password", "");
  let (copy_left, unfinished_left) = (copy.exists(), PathBuf::from(&unfinished).exists());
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
  let _ = std::fs::remove_file(&path);
  assert!(w.address(0, MAX_SUBADDRESS).is_ok());
  assert!(w.address(0, MAX_SUBADDRESS + 1).is_err());
  assert_eq!(w.data.max_subaddress, MAX_SUBADDRESS);
}
