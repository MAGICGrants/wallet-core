//! What several modules' tests share: a small local HTTP/1.1 server, random
//! keys, and throwaway file paths.

use std::{
  path::PathBuf,
  sync::{
    atomic::{AtomicUsize, Ordering},
    Arc,
  },
};

use curve25519_dalek::scalar::Scalar as DScalar;
use rand_core::{OsRng, RngCore as _};
use tokio::{
  io::{AsyncReadExt, AsyncWriteExt},
  net::TcpListener,
};
use zeroize::Zeroizing;

use monero_wallet::address::Network;

use crate::{files, keys::AccountKeys, state::Mode, wallet::NewWallet};

/// Answers a request (route, body) with (status, body).
pub type Handler = Arc<dyn Fn(&str, &[u8]) -> (u16, Vec<u8>) + Send + Sync>;

/// A status that is never sent: the request gets no answer, on a connection
/// that stays open. (0 closes it.)
pub const SILENT: u16 = 1;

fn find(hay: &[u8], needle: &[u8]) -> Option<usize> {
  hay.windows(needle.len()).position(|w| w == needle)
}

/// Serve `handler` on a local port. A status of 0 drops the connection after
/// reading the request: a lost reply.
pub async fn serve(handler: Handler) -> u16 {
  serve_counting(handler).await.0
}

/// [`serve`], also counting the connections accepted: more than one means
/// requests ran side by side.
pub async fn serve_counting(handler: Handler) -> (u16, Arc<AtomicUsize>) {
  let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
  let port = listener.local_addr().unwrap().port();
  let connections = Arc::new(AtomicUsize::new(0));
  let counted = connections.clone();
  tokio::spawn(async move {
    while let Ok((mut sock, _)) = listener.accept().await {
      counted.fetch_add(1, Ordering::SeqCst);
      let handler = handler.clone();
      tokio::spawn(async move {
        let mut buf = Vec::new();
        let mut tmp = [0u8; 8192];
        loop {
          let head_end = loop {
            if let Some(p) = find(&buf, b"\r\n\r\n") {
              break p;
            }
            let n = sock.read(&mut tmp).await.unwrap_or(0);
            if n == 0 {
              return;
            }
            buf.extend_from_slice(&tmp[..n]);
          };
          let head = String::from_utf8_lossy(&buf[..head_end]).to_string();
          let route =
            head.split_whitespace().nth(1).unwrap_or("/").trim_start_matches('/').to_string();
          let len = head
            .lines()
            .find_map(|l| {
              l.to_ascii_lowercase()
                .strip_prefix("content-length:")
                .map(|v| v.trim().parse::<usize>().unwrap())
            })
            .unwrap_or(0);
          while buf.len() < head_end + 4 + len {
            let n = sock.read(&mut tmp).await.unwrap_or(0);
            if n == 0 {
              return;
            }
            buf.extend_from_slice(&tmp[..n]);
          }
          let body = buf[head_end + 4..head_end + 4 + len].to_vec();
          buf.drain(..head_end + 4 + len);
          let (status, response) = handler(&route, &body);
          if status == 0 {
            return;
          }
          if status == SILENT {
            // The connection stays open, with no answer on it.
            std::future::pending::<()>().await;
          }
          let header = format!(
            "HTTP/1.1 {status} X\r\nContent-Length: {}\r\nContent-Type: application/json\r\n\r\n",
            response.len()
          );
          if sock.write_all(header.as_bytes()).await.is_err()
            || sock.write_all(&response).await.is_err()
          {
            return;
          }
        }
      });
    }
  });
  (port, connections)
}

/// A 200 answer with a JSON body.
pub fn json(v: serde_json::Value) -> (u16, Vec<u8>) {
  (200, v.to_string().into_bytes())
}

/// Keys from a random spend key.
pub fn random_keys(network: Network) -> AccountKeys {
  let mut b = Zeroizing::new([0u8; 32]);
  OsRng.fill_bytes(b.as_mut());
  AccountKeys::from_spend_bytes(b, network).unwrap()
}

pub fn random_scalar() -> DScalar {
  let mut wide = [0u8; 64];
  OsRng.fill_bytes(&mut wide);
  DScalar::from_bytes_mod_order_wide(&wide)
}

/// A path in the temporary directory that nothing uses yet.
pub fn temp_path(prefix: &str) -> PathBuf {
  let mut name = [0u8; 8];
  OsRng.fill_bytes(&mut name);
  std::env::temp_dir().join(format!("{prefix}-{}", hex::encode(name)))
}

/// Delete a test wallet's files, and the lock files opening it left.
pub fn remove_wallet(path: &std::path::Path) {
  let _ = files::delete(path);
  let _ = std::fs::remove_file(files::lock_path(path));
  let _ = std::fs::remove_file(files::background_lock_path(path));
}

/// Where and how to make a test wallet.
pub fn new_wallet(
  path: &std::path::Path,
  password: &str,
  network: Network,
  mode: Mode,
) -> NewWallet {
  NewWallet {
    path: path.to_path_buf(),
    password: Zeroizing::new(password.to_owned()),
    network,
    mode,
    replace: false,
  }
}
