//! One HTTP client for both servers: the Monero daemon (as
//! monero-daemon-rpc's `HttpTransport`, which leaves the transport to the
//! caller "such that users can use ... a Tor/i2p-based transport") and the
//! light-wallet server (as monero-patina's `Transport` and `FeedTransport`,
//! likewise).
//!
//! - Through the app's Tor SOCKS proxy when one is set (`socks5h`, so names,
//!   onion or not, resolve at the exit and never locally).
//! - TLS against the CA bundle the app hands over (`setCaFilePath`) and
//!   nothing else: rustls is built without its own roots, so a missing bundle
//!   fails closed instead of trusting a platform store.
//! - Every response is read against a size cap before it is buffered, as
//!   monero-daemon-rpc asks of transports, and the light-wallet server gets a
//!   cap of its own.
//! - The light-wallet server's `/feed` websocket is an upgraded HTTP/1.1
//!   request from a client built the same way, so all of the above holds for
//!   it too; its messages have the same cap.

use std::{future::Future, sync::Arc, time::Duration};

use futures_util::{SinkExt as _, StreamExt as _};
use monero_daemon_rpc::HttpTransport;
use monero_patina::feed::Frame;
use monero_wallet::interface::InterfaceError;
use reqwest::header;
use tokio_tungstenite::{
  tungstenite::{
    handshake::{client::generate_key, derive_accept_key},
    protocol::{Role, WebSocketConfig},
    Message,
  },
  WebSocketStream,
};

use crate::error::{Error, ErrorKind, Result};

/// Used when monero-daemon-rpc gives no limit: its own documented ceiling on
/// a monerod response.
const DEFAULT_RESPONSE_LIMIT: usize = 100 * 1024 * 1024;

/// The light-wallet server's `/feed` websocket, as monero-patina reads it.
pub struct FeedSocket(WebSocketStream<reqwest::Upgraded>);

#[derive(Clone)]
pub struct Http {
  client: reqwest::Client,
  base: String,
  /// What the client was built from, for the websocket's own client.
  proxy: String,
  ca_pem: Option<Arc<Vec<u8>>>,
}

impl Http {
  /// `base` is `http(s)://host:port` with no trailing slash. `proxy` is
  /// `host:port` of a SOCKS5 proxy, or empty.
  pub fn new(base: &str, proxy: &str, ca_pem: Option<&[u8]>) -> Result<Self> {
    Ok(Self {
      client: client(proxy, ca_pem, false)?,
      base: base.trim_end_matches('/').to_owned(),
      proxy: proxy.to_owned(),
      ca_pem: ca_pem.map(|pem| Arc::new(pem.to_vec())),
    })
  }

  /// Open a websocket at `route`, offering `protocols`
  /// (`Sec-WebSocket-Protocol`, in order of preference), with messages of at
  /// most `limit` bytes; with it, the index of the protocol the server named.
  ///
  /// A server that answers anything but the upgrade (an older server without
  /// the route, or a proxy that passes no websockets) gives
  /// [`ErrorKind::Status`] with its status.
  pub async fn websocket(
    &self,
    route: &str,
    protocols: &[&str],
    limit: usize,
  ) -> Result<(FeedSocket, usize)> {
    // HTTP/1.1 only: an upgrade cannot be made over HTTP/2, which ALPN might
    // otherwise pick behind a proxy.
    let client = client(&self.proxy, self.ca_pem.as_deref().map(Vec::as_slice), true)?;
    let key = generate_key();
    let response = client
      .get(format!("{}/{}", self.base, route.trim_start_matches('/')))
      .header(header::CONNECTION, "Upgrade")
      .header(header::UPGRADE, "websocket")
      .header(header::SEC_WEBSOCKET_VERSION, "13")
      .header(header::SEC_WEBSOCKET_KEY, &key)
      .header(header::SEC_WEBSOCKET_PROTOCOL, protocols.join(", "))
      .send()
      .await
      .map_err(describe)?;
    let status = response.status().as_u16();
    if status != 101 {
      return Err(Error::new(
        ErrorKind::Status(status),
        format!("server answered HTTP {status} to /{route}"),
      ));
    }
    let header = |name| response.headers().get(name).and_then(|v| v.to_str().ok());
    if header(header::SEC_WEBSOCKET_ACCEPT) != Some(derive_accept_key(key.as_bytes()).as_str()) {
      return Err(Error::msg(format!("server's websocket handshake for /{route} is invalid")));
    }
    let named = header(header::SEC_WEBSOCKET_PROTOCOL);
    let Some(agreed) = protocols.iter().position(|p| Some(*p) == named) else {
      let offered = protocols.join(", ");
      return Err(Error::msg(format!("server agreed to none of {offered} on /{route}")));
    };
    let upgraded = response.upgrade().await.map_err(describe)?;
    let config =
      WebSocketConfig::default().max_message_size(Some(limit)).max_frame_size(Some(limit));
    let socket = WebSocketStream::from_raw_socket(upgraded, Role::Client, Some(config)).await;
    Ok((FeedSocket(socket), agreed))
  }
}

fn feed_error(e: tokio_tungstenite::tungstenite::Error) -> Error {
  Error::msg(format!("light-wallet feed: {e}"))
}

impl monero_patina::feed::Socket for FeedSocket {
  type Error = Error;

  fn send(&mut self, frame: Frame<'_>) -> impl Send + Future<Output = Result<()>> {
    let message = match frame {
      Frame::Text(text) => Message::text(text),
      Frame::Binary(bytes) => Message::binary(bytes.to_vec()),
    };
    async move { self.0.send(message).await.map_err(feed_error) }
  }

  /// Answers pings on the way (tungstenite queues the pong; the next read or
  /// write sends it).
  fn next(&mut self) -> impl Send + Future<Output = Option<Result<Vec<u8>>>> {
    async move {
      loop {
        let message = match self.0.next().await? {
          Ok(message) => message,
          Err(e) => return Some(Err(feed_error(e))),
        };
        match message {
          Message::Text(_) | Message::Binary(_) => return Some(Ok(message.into_data().into())),
          Message::Close(_) => return None,
          Message::Ping(_) | Message::Pong(_) | Message::Frame(_) => {}
        }
      }
    }
  }

  /// Politely, without waiting long for the server's answer.
  fn close(mut self) -> impl Send + Future<Output = ()> {
    async move {
      let _ = tokio::time::timeout(Duration::from_secs(5), self.0.close(None)).await;
    }
  }
}

impl monero_patina::feed::FeedTransport for Http {
  type Socket = FeedSocket;

  fn websocket(
    &self,
    route: &str,
    protocols: &[&str],
    limit: usize,
  ) -> impl Send + Future<Output = Result<(FeedSocket, usize)>> {
    Http::websocket(self, route, protocols, limit)
  }
}

/// One client as every request here is made, HTTP/1.1 only for an upgrade.
fn client(proxy: &str, ca_pem: Option<&[u8]>, http1_only: bool) -> Result<reqwest::Client> {
  let mut builder = reqwest::Client::builder()
    .use_rustls_tls()
    .tls_built_in_root_certs(false)
    .https_only(false)
    .connect_timeout(Duration::from_secs(if proxy.is_empty() { 20 } else { 60 }))
    .timeout(Duration::from_secs(180))
    // No redirects: a server pointing the wallet elsewhere is not followed,
    // which would otherwise carry the view key to a host the user never chose.
    .redirect(reqwest::redirect::Policy::none())
    .user_agent("");
  if !proxy.is_empty() {
    let proxy = reqwest::Proxy::all(format!("socks5h://{proxy}"))
      .map_err(|e| Error::msg(format!("invalid proxy: {e}")))?;
    builder = builder.proxy(proxy);
  } else {
    builder = builder.no_proxy();
  }
  if let Some(pem) = ca_pem {
    let certs = reqwest::Certificate::from_pem_bundle(pem)
      .map_err(|e| Error::msg(format!("CA bundle: {e}")))?;
    if certs.is_empty() {
      return Err(Error::msg("CA bundle holds no certificates"));
    }
    for cert in certs {
      builder = builder.add_root_certificate(cert);
    }
  }
  if http1_only {
    builder = builder.http1_only();
  }
  builder.build().map_err(|e| Error::msg(format!("http client: {e}")))
}

impl Http {
  /// POST `body` to `route`, returning the status and at most `limit` bytes.
  pub async fn post(
    &self,
    route: &str,
    body: Vec<u8>,
    json: bool,
    limit: usize,
  ) -> Result<(u16, Vec<u8>)> {
    let url = format!("{}/{}", self.base, route.trim_start_matches('/'));
    let mut request = self.client.post(url).body(body);
    if json {
      request = request.header("Content-Type", "application/json");
    }
    let mut response = request.send().await.map_err(describe)?;
    let status = response.status().as_u16();
    if response.content_length().is_some_and(|len| len > limit as u64) {
      return Err(Error::msg("response exceeds the size limit"));
    }
    let mut out = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(describe)? {
      if out.len() + chunk.len() > limit {
        return Err(Error::msg("response exceeds the size limit"));
      }
      out.extend_from_slice(&chunk);
    }
    Ok((status, out))
  }
}

/// Read a PEM CA bundle; `None` when it holds no certificate.
pub fn read_ca_bundle(path: &str) -> Result<Option<Vec<u8>>> {
  let pem = std::fs::read(path).map_err(|e| Error::msg(format!("CA bundle: {e}")))?;
  let usable = reqwest::Certificate::from_pem_bundle(&pem).is_ok_and(|c| !c.is_empty());
  Ok(usable.then_some(pem))
}

/// How the message of a connection that was never made starts. Node mode's
/// errors pass through monero-oxide's `InterfaceError`, which keeps only the
/// text, so this prefix is how their kind survives (`Error`'s
/// `From<InterfaceError>`).
pub const NOT_CONNECTED: &str = "could not connect";

/// reqwest's error with its causes, which is where the useful part ("connection
/// refused", "invalid peer certificate") is; `MoneroWallet` matches on those
/// words to tell an unreachable server from a rejected transaction.
///
/// A failure to connect (TCP, TLS, or the proxy reaching the server) is
/// [`ErrorKind::NotConnected`]: nothing of the request was sent, which
/// `commit` relies on to tell a broadcast that never left from one whose
/// answer was lost.
fn describe(error: reqwest::Error) -> Error {
  let (kind, mut message) = if error.is_connect() {
    (ErrorKind::NotConnected, format!("{NOT_CONNECTED}: {error}"))
  } else {
    (ErrorKind::Other, error.to_string())
  };
  let mut source = std::error::Error::source(&error);
  while let Some(cause) = source {
    message.push_str(": ");
    message.push_str(&cause.to_string());
    source = cause.source();
  }
  Error::new(kind, message)
}

impl HttpTransport for Http {
  fn post(
    &self,
    route: &str,
    body: Vec<u8>,
    response_size_limit: Option<usize>,
  ) -> impl Send + Future<Output = core::result::Result<Vec<u8>, InterfaceError>> {
    let this = self.clone();
    let route = route.to_owned();
    async move {
      let json = !route.ends_with(".bin");
      let batch = json_rpc_batch(&route, &body);
      let (status, body) = this
        .post(&route, body, json, response_size_limit.unwrap_or(DEFAULT_RESPONSE_LIMIT))
        .await
        .map_err(|e| InterfaceError::InterfaceError(e.message))?;
      if status != 200 {
        // On connecting, monero-daemon-rpc sends a JSON-RPC batch to learn
        // whether the node takes them, and accepts only monerod's parse error
        // as a no. Cuprate has no batch support either but refuses the
        // request as a body it cannot take (HTTP 422), which would fail every
        // connection to it; such a refusal means the same no. Only the
        // statuses its web framework gives for such a body count: any other
        // error, a 413 or 429 from a proxy say, stays an error, so that
        // monero-daemon-rpc falls back to one block per request on a node
        // that does take batches.
        if batch && matches!(status, 400 | 415 | 422) {
          return Ok(JSON_RPC_PARSE_ERROR.to_vec());
        }
        return Err(InterfaceError::InterfaceError(format!("HTTP status {status} from /{route}")));
      }
      Ok(body)
    }
  }
}

impl monero_patina::Transport for Http {
  type Error = Error;

  fn post_json(
    &self,
    route: &str,
    body: Vec<u8>,
    limit: usize,
  ) -> impl Send + Future<Output = Result<(u16, Vec<u8>)>> {
    self.post(route, body, true, limit)
  }
}

/// monerod's answer to a JSON-RPC batch, which it cannot parse.
const JSON_RPC_PARSE_ERROR: &[u8] =
  br#"{"jsonrpc":"2.0","id":0,"error":{"code":-32700,"message":"Parse error"}}"#;

/// Whether `body`, posted to `route`, is a JSON-RPC batch (an array).
fn json_rpc_batch(route: &str, body: &[u8]) -> bool {
  route.trim_start_matches('/') == "json_rpc"
    && body.iter().find(|b| !b.is_ascii_whitespace()) == Some(&b'[')
}

#[cfg(test)]
mod tests {
  use super::*;

  #[tokio::test]
  async fn a_response_over_the_limit_is_refused_before_it_is_read() {
    let port =
      crate::test_support::serve(std::sync::Arc::new(|_route, _body| (200, vec![b'x'; 4096])))
        .await;
    let http = Http::new(&format!("http://127.0.0.1:{port}"), "", None).unwrap();
    let (status, body) = http.post("small", vec![], true, 4096).await.unwrap();
    assert_eq!((status, body.len()), (200, 4096));
    let error = http.post("large", vec![], true, 4095).await.unwrap_err();
    assert_eq!(error.message, "response exceeds the size limit");
  }

  /// A node without JSON-RPC batches that refuses one as Cuprate does:
  /// HTTP 422 with a plain-text body.
  fn no_batches() -> crate::test_support::Handler {
    std::sync::Arc::new(|route, body| match (route, body.first()) {
      ("json_rpc", Some(b'[')) => (422, b"Failed to deserialize the JSON body".to_vec()),
      ("json_rpc", _) => crate::test_support::json(serde_json::json!({
        "jsonrpc": "2.0", "id": 0, "result": "11".repeat(32),
      })),
      _ => (422, b"refused".to_vec()),
    })
  }

  #[tokio::test]
  async fn a_node_that_refuses_batches_as_malformed_still_connects() {
    use monero_wallet::interface::prelude::*;
    let port = crate::test_support::serve(no_batches()).await;
    let http = Http::new(&format!("http://127.0.0.1:{port}"), "", None).unwrap();
    let daemon = crate::node::Daemon::new(http).await.unwrap();
    assert_eq!(daemon.block_hash(0).await.unwrap(), [0x11; 32]);
  }

  #[tokio::test]
  async fn other_refusals_still_fail() {
    let port = crate::test_support::serve(no_batches()).await;
    let http = Http::new(&format!("http://127.0.0.1:{port}"), "", None).unwrap();
    let batch = br#" [{"jsonrpc":"2.0","method":"x","id":0}]"#.to_vec();
    assert!(HttpTransport::post(&http, "json_rpc", batch.clone(), None).await.is_ok());
    assert!(HttpTransport::post(&http, "get_blocks.bin", batch, None).await.is_err());
    assert!(HttpTransport::post(&http, "get_height", b"{}".to_vec(), None).await.is_err());

    let batch = br#"[{"jsonrpc":"2.0","method":"x","id":0}]"#.to_vec();
    for status in [413, 429, 500] {
      let failing =
        crate::test_support::serve(std::sync::Arc::new(move |_, _| (status, vec![]))).await;
      let http = Http::new(&format!("http://127.0.0.1:{failing}"), "", None).unwrap();
      let refused = HttpTransport::post(&http, "json_rpc", batch.clone(), None).await;
      assert!(refused.is_err(), "{status} to a batch is not a refusal of batches");
      // Nor is a 4xx to a single call.
      let single = br#"{"jsonrpc":"2.0","method":"x","id":0}"#.to_vec();
      assert!(HttpTransport::post(&http, "json_rpc", single, None).await.is_err(), "{status}");
    }
    let refusing = crate::test_support::serve(std::sync::Arc::new(|_, _| (422, vec![]))).await;
    let http = Http::new(&format!("http://127.0.0.1:{refusing}"), "", None).unwrap();
    let single = br#"{"jsonrpc":"2.0","method":"x","id":0}"#.to_vec();
    assert!(HttpTransport::post(&http, "json_rpc", single, None).await.is_err(), "a single call");
  }

  #[tokio::test]
  async fn a_connection_never_made_is_its_own_kind() {
    // A port nothing listens on: bind one, then let it go.
    let port = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
    let http = Http::new(&format!("http://127.0.0.1:{port}"), "", None).unwrap();
    let error = http.post("x", vec![], true, 1024).await.unwrap_err();
    assert_eq!(error.kind, ErrorKind::NotConnected);
    assert!(error.message.starts_with(NOT_CONNECTED), "{}", error.message);
  }
}
