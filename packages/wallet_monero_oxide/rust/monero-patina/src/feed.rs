//! monero-lws's `/feed` websocket: the server pushes what changes for an
//! account instead of being asked for its whole history at every refresh.
//!
//! The client logs in once ([`Client::feed`]). The server answers with the
//! whole history (`tx_sync`, [`Stream::history`]), then pushes each stretch of
//! blocks it scans for the account (`blocks`), payments it sees in the pool
//! (`mempool`), and warnings (`warning`), such as a reorganization. As
//! monero-lws implements it (`src/rpc/feed*.cpp`, `docs/api/feed.md`;
//! `develop` at bd6256d):
//!
//! - The client offers both subprotocols, msgpack first ([`PROTOCOLS`]); the
//!   server takes the first it supports, names it in its answer, and writes
//!   every message in that [`Format`], as the client writes its login. An
//!   answer that names neither is refused.
//! - msgpack messages are binary, with keys and hashes as bytes where JSON
//!   has hex. They are read by hand (`feed/msgpack.rs`) into the same types,
//!   the bytes as hex, and only as monero-lws writes them: what the JSON
//!   reading lets pass (a count as a string, a negative count, a key of any
//!   length) is refused.
//! - Every message is `<type>:<payload>`. The history's type is `tx_sync`,
//!   as the server sends it and the docs' example shows it (the docs' prose
//!   says `tx-sync`; both are read).
//! - An output carries its global index (`id`, absent while in the pool) and
//!   its commitment mask in the clear. A spend carries the key image.
//! - `mempool` messages list payments only, one output each.
//! - An `error` closes the stream, and the client is to connect again. At
//!   bd6256d every warning came as an `error` (code 0) too, a server bug fixed
//!   by vtnerd/monero-lws#320.
//! - A reorganization warning ([`REORG`]) carries the last block both chains
//!   share.
//!
//! As with the REST API, nothing here checks an answer against the wallet's
//! keys, and the transport is the caller's: [`FeedTransport`] opens the
//! websocket, [`Socket`] carries its messages. Timeouts are the caller's too.

use core::future::Future;

use serde::{de::DeserializeOwned, Deserialize, Deserializer, Serialize};
use zeroize::Zeroizing;

use crate::{AddressMeta, Client, Error, Transport};

mod msgpack;

/// What a feed's messages are written in: the subprotocol agreed on says.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Format {
  /// `lws.feed.v0.msgpack`, which monero-lws recommends: binary messages.
  Msgpack,
  /// `lws.feed.v0.json`: text messages.
  Json,
}

impl Format {
  /// The subprotocol's name.
  pub const fn protocol(self) -> &'static str {
    match self {
      Format::Msgpack => "lws.feed.v0.msgpack",
      Format::Json => "lws.feed.v0.json",
    }
  }
}

/// The formats offered, in order of preference.
const FORMATS: [Format; 2] = [Format::Msgpack, Format::Json];
/// Their subprotocols, as offered (`Sec-WebSocket-Protocol`).
pub const PROTOCOLS: [&str; 2] = [FORMATS[0].protocol(), FORMATS[1].protocol()];
/// The largest message a socket should take. A `tx_sync` is the whole
/// history: as large as `get_address_txs` may be.
pub const MESSAGE_LIMIT: usize = 32 * 1024 * 1024;
/// monero-lws's warning code for a reorganization.
pub const REORG: u16 = 4;

/// A message to send: text for JSON, binary for msgpack.
#[derive(Clone, Copy, Debug)]
pub enum Frame<'a> {
  Text(&'a str),
  Binary(&'a [u8]),
}

/// One open websocket.
pub trait Socket: Send {
  type Error;

  /// Send a message.
  fn send(&mut self, frame: Frame<'_>) -> impl Send + Future<Output = Result<(), Self::Error>>;

  /// The next message, text or binary, as its bytes, or `None` once the
  /// stream is closed. Pings, pongs and other control frames are the
  /// socket's own business.
  fn next(&mut self) -> impl Send + Future<Output = Option<Result<Vec<u8>, Self::Error>>>;

  /// Close the stream.
  fn close(self) -> impl Send + Future<Output = ()>;
}

/// A [`Transport`] that can also open a websocket.
pub trait FeedTransport: Transport {
  type Socket: Socket<Error = Self::Error>;

  /// Open a websocket at `route`, offering `protocols` in order of
  /// preference, with messages of at most `limit` bytes, and return it with
  /// the index of the protocol the server agreed to. An upgrade that names
  /// none of them is an error. A server without the feed (or a proxy that
  /// passes no websockets) answers something other than the upgrade; telling
  /// that apart is the transport's to do, in its error.
  fn websocket(
    &self,
    route: &str,
    protocols: &[&str],
    limit: usize,
  ) -> impl Send + Future<Output = Result<(Self::Socket, usize), Self::Error>>;
}

/// A count as monero-lws writes it: a JSON number (an int64 timestamp
/// included). A numeric string is taken too, as in the REST API, and a
/// negative number is 0.
fn count<'de, D: Deserializer<'de>>(d: D) -> Result<u64, D::Error> {
  #[derive(Deserialize)]
  #[serde(untagged)]
  enum Either {
    U(u64),
    I(i64),
    S(String),
  }
  match Either::deserialize(d)? {
    Either::U(n) => Ok(n),
    Either::I(n) => Ok(u64::try_from(n).unwrap_or(0)),
    Either::S(s) => s.parse().map_err(serde::de::Error::custom),
  }
}

fn count_opt<'de, D: Deserializer<'de>>(d: D) -> Result<Option<u64>, D::Error> {
  #[derive(Deserialize)]
  struct Wrap(#[serde(deserialize_with = "count")] u64);
  Ok(Option::<Wrap>::deserialize(d)?.map(|Wrap(n)| n))
}

/// An output's identity on chain. `legacy` is (amount, index among outputs
/// of that amount): amount 0 for RingCT, whose index is what rings use.
#[derive(Deserialize, Clone, Copy, Debug, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum OutputId {
  Legacy {
    #[serde(deserialize_with = "count")]
    amount: u64,
    #[serde(deserialize_with = "count")]
    index: u64,
  },
  Unified(#[serde(deserialize_with = "count")] u64),
}

/// One output to the account.
#[derive(Deserialize, Clone, Debug)]
pub struct Receive {
  #[serde(deserialize_with = "count")]
  pub amount: u64,
  pub public_key: String,
  #[serde(deserialize_with = "count")]
  pub index: u64,
  /// `None` while in the pool.
  #[serde(default)]
  pub id: Option<OutputId>,
  pub tx_pub_key: String,
  /// The commitment mask in the clear (a miner output's is sent as the
  /// identity point, whose encoding is the scalar 1).
  #[serde(default)]
  pub rct: Option<String>,
  #[serde(default)]
  pub recipient: Option<AddressMeta>,
}

/// A key image the server says the transaction may spend of the account's.
#[derive(Deserialize, Clone, Debug)]
pub struct Spend {
  pub key_image: String,
}

#[derive(Deserialize, Clone, Debug)]
pub struct Tx {
  pub hash: String,
  #[serde(default, deserialize_with = "count")]
  pub timestamp: u64,
  #[serde(default, deserialize_with = "count")]
  pub fee: u64,
  #[serde(default, deserialize_with = "count")]
  pub unlock_time: u64,
  #[serde(default, deserialize_with = "count_opt")]
  pub height: Option<u64>,
  #[serde(default)]
  pub payment_id: Option<String>,
  #[serde(default)]
  pub coinbase: bool,
  #[serde(default)]
  pub mempool: bool,
  #[serde(default)]
  pub spends: Vec<Spend>,
  #[serde(default)]
  pub receives: Vec<Receive>,
}

/// The whole history, the server's answer to the login.
#[derive(Deserialize, Clone, Debug)]
pub struct TxSync {
  #[serde(deserialize_with = "count")]
  pub scanned_block_height: u64,
  /// Sent by monero-lws, though not in its schema.
  #[serde(default, deserialize_with = "count_opt")]
  pub start_height: Option<u64>,
  #[serde(deserialize_with = "count")]
  pub blockchain_height: u64,
  #[serde(default)]
  pub transactions: Vec<Tx>,
}

/// A stretch of blocks scanned for the account.
#[derive(Deserialize, Clone, Debug)]
pub struct Blocks {
  #[serde(deserialize_with = "count")]
  pub scan_end: u64,
  #[serde(deserialize_with = "count")]
  pub blockchain_height: u64,
  #[serde(default)]
  pub transactions: Vec<Tx>,
}

/// One payment in the pool: its transaction's fields and one output's, flat.
#[derive(Deserialize, Clone, Debug)]
pub struct Mempool {
  pub hash: String,
  #[serde(default, deserialize_with = "count")]
  pub fee: u64,
  #[serde(default, deserialize_with = "count")]
  pub unlock_time: u64,
  #[serde(default)]
  pub payment_id: Option<String>,
  #[serde(flatten)]
  pub output: Receive,
}

/// A `warning` or an `error`.
#[derive(Deserialize, Clone, Debug)]
pub struct Notice {
  #[serde(default)]
  pub msg: String,
  #[serde(default)]
  pub code: u16,
  /// A warning's: for a reorganization, the last block both chains share.
  #[serde(default, deserialize_with = "count_opt")]
  pub height: Option<u64>,
}

impl Notice {
  /// An `error`'s notice as the error it ends the stream with.
  pub fn into_error<E>(self) -> Error<E> {
    Error::Closed { msg: self.msg, code: self.code }
  }
}

/// One message.
#[derive(Debug)]
pub enum Event {
  TxSync(TxSync),
  Blocks(Blocks),
  Mempool(Mempool),
  Warning(Notice),
  Error(Notice),
  /// A type this version does not know.
  Other,
}

/// Read one `<type>:<payload>` message, its payload in `format`.
pub fn parse(format: Format, message: &[u8]) -> Result<Event, Error> {
  let colon = message
    .iter()
    .position(|&b| b == b':')
    .ok_or_else(|| Error::Feed("light-wallet feed sent a message with no type".to_owned()))?;
  let (kind, payload) = (&message[..colon], &message[colon + 1..]);
  fn read<T: DeserializeOwned + msgpack::Payload>(
    format: Format,
    kind: &[u8],
    payload: &[u8],
  ) -> Result<T, Error> {
    let read = match format {
      Format::Json => serde_json::from_slice(payload).map_err(|e| e.to_string()),
      Format::Msgpack => msgpack::payload(payload),
    };
    read.map_err(|e| {
      let kind = String::from_utf8_lossy(kind);
      Error::Feed(format!("light-wallet feed sent an unreadable {kind}: {e}"))
    })
  }
  Ok(match kind {
    b"tx_sync" | b"tx-sync" => Event::TxSync(read(format, kind, payload)?),
    b"blocks" => Event::Blocks(read(format, kind, payload)?),
    b"mempool" => Event::Mempool(read(format, kind, payload)?),
    b"warning" => Event::Warning(read(format, kind, payload)?),
    b"error" => Event::Error(read(format, kind, payload)?),
    _ => Event::Other,
  })
}

/// An open, logged-in feed.
pub struct Stream<S> {
  socket: S,
  format: Format,
}

impl<S: Socket> Stream<S> {
  /// The next message.
  pub async fn next_event(&mut self) -> Result<Event, Error<S::Error>> {
    match self.socket.next().await {
      None => Err(Error::Feed("light-wallet feed closed".to_owned())),
      Some(Err(e)) => Err(Error::Transport(e)),
      Some(Ok(message)) => parse(self.format, &message).map_err(Error::widen),
    }
  }

  /// The server's first message, the whole history. An `error` instead is
  /// the server refusing the login.
  pub async fn history(&mut self) -> Result<TxSync, Error<S::Error>> {
    match self.next_event().await? {
      Event::TxSync(sync) => Ok(sync),
      Event::Error(notice) => Err(notice.into_error()),
      _ => Err(Error::Feed("light-wallet feed answered the login with something else".to_owned())),
    }
  }

  /// Close the stream.
  pub async fn close(self) {
    self.socket.close().await
  }
}

impl<T: FeedTransport> Client<T> {
  /// Open the feed and log in; read the history next ([`Stream::history`]).
  /// The view key goes to the server, as with every REST request: in msgpack
  /// as its 32 bytes, so it must be 64 hex digits.
  pub async fn feed(
    &self,
    address: &str,
    view_key: &str,
  ) -> Result<Stream<T::Socket>, Error<T::Error>> {
    #[derive(Serialize)]
    struct Account<'a> {
      address: &'a str,
      view_key: &'a str,
    }
    #[derive(Serialize)]
    struct Login<'a> {
      account: Account<'a>,
      tx_sync: bool,
      receives_only: bool,
    }
    let (mut socket, agreed) = self
      .transport()
      .websocket("feed", &PROTOCOLS, MESSAGE_LIMIT)
      .await
      .map_err(Error::Transport)?;
    let Some(&format) = FORMATS.get(agreed) else {
      socket.close().await;
      return Err(Error::Feed("light-wallet feed agreed to a protocol never offered".to_owned()));
    };
    let sent = match format {
      Format::Json => {
        let login =
          Login { account: Account { address, view_key }, tx_sync: true, receives_only: false };
        let login = Zeroizing::new(format!("login:{}", serde_json::to_string(&login)?));
        socket.send(Frame::Text(&login)).await
      }
      Format::Msgpack => {
        let Some(login) = msgpack::login(address, view_key) else {
          socket.close().await;
          return Err(Error::Invalid(
            "the feed's login needs a view key of 64 hex digits and an address of 255 bytes at most",
          ));
        };
        socket.send(Frame::Binary(&login)).await
      }
    };
    sent.map_err(Error::Transport)?;
    Ok(Stream { socket, format })
  }
}

#[cfg(test)]
mod tests {
  use super::*;
  use std::{
    collections::VecDeque,
    sync::{Arc, Mutex},
  };

  /// A socket that hands out `incoming` and records what is sent (binary
  /// messages as hex).
  struct Mock {
    incoming: VecDeque<Result<Vec<u8>, &'static str>>,
    sent: Arc<Mutex<Vec<String>>>,
  }

  impl Socket for Mock {
    type Error = &'static str;
    fn send(&mut self, frame: Frame<'_>) -> impl Send + Future<Output = Result<(), Self::Error>> {
      let sent = match frame {
        Frame::Text(text) => text.to_owned(),
        Frame::Binary(bytes) => bytes.iter().map(|b| format!("{b:02x}")).collect(),
      };
      self.sent.lock().unwrap().push(sent);
      async { Ok(()) }
    }
    fn next(&mut self) -> impl Send + Future<Output = Option<Result<Vec<u8>, Self::Error>>> {
      let next = self.incoming.pop_front();
      async move { next }
    }
    fn close(self) -> impl Send + Future<Output = ()> {
      async {}
    }
  }

  #[derive(Clone)]
  struct Server {
    /// Which of the protocols offered it agrees to.
    agrees: usize,
    incoming: Vec<Result<Vec<u8>, &'static str>>,
    sent: Arc<Mutex<Vec<String>>>,
    routes: Arc<Mutex<Vec<(String, String)>>>,
  }

  impl Transport for Server {
    type Error = &'static str;
    fn post_json(
      &self,
      _: &str,
      _: Vec<u8>,
      _: usize,
    ) -> impl Send + Future<Output = Result<(u16, Vec<u8>), Self::Error>> {
      async { Err("no REST here") }
    }
  }

  impl FeedTransport for Server {
    type Socket = Mock;
    fn websocket(
      &self,
      route: &str,
      protocols: &[&str],
      _: usize,
    ) -> impl Send + Future<Output = Result<(Mock, usize), Self::Error>> {
      self.routes.lock().unwrap().push((route.to_owned(), protocols.join(", ")));
      let socket =
        Mock { incoming: self.incoming.clone().into_iter().collect(), sent: self.sent.clone() };
      let agrees = self.agrees;
      async move { Ok((socket, agrees)) }
    }
  }

  /// A server that speaks JSON only, and sends `incoming`.
  fn server(incoming: &[&str]) -> Server {
    Server {
      agrees: 1,
      incoming: incoming.iter().map(|m| Ok(m.as_bytes().to_vec())).collect(),
      sent: Arc::default(),
      routes: Arc::default(),
    }
  }

  fn json(message: &str) -> Result<Event, Error> {
    parse(Format::Json, message.as_bytes())
  }

  const HISTORY: &str = r#"tx_sync:{"scanned_block_height": 1000, "start_height": 100,
    "blockchain_height": 1001, "transactions": [{"hash": "aa", "height": 900, "fee": "30000",
    "receives": [{"amount": 5, "public_key": "", "index": 0, "tx_pub_key": "",
    "id": {"legacy": {"amount": 0, "index": 7}}}]}]}"#;

  #[tokio::test]
  async fn the_login_brings_the_history_then_the_pushes() {
    let server = server(&[HISTORY, r#"blocks:{"scan_end": 1001, "blockchain_height": 1002}"#]);
    let client = Client::new(server.clone());
    let mut stream = client.feed("addr", "view").await.unwrap();
    let offered = "lws.feed.v0.msgpack, lws.feed.v0.json";
    assert_eq!(*server.routes.lock().unwrap(), [("feed".to_owned(), offered.to_owned())]);
    let login = server.sent.lock().unwrap()[0].clone();
    let body: serde_json::Value =
      serde_json::from_str(login.strip_prefix("login:").unwrap()).unwrap();
    assert_eq!(body["account"]["view_key"], "view");
    assert_eq!(body["tx_sync"], true);

    let history = stream.history().await.unwrap();
    assert_eq!((history.start_height, history.transactions[0].fee), (Some(100), 30_000));
    assert_eq!(
      history.transactions[0].receives[0].id,
      Some(OutputId::Legacy { amount: 0, index: 7 })
    );
    assert!(matches!(stream.next_event().await.unwrap(), Event::Blocks(b) if b.scan_end == 1001));
    // Nothing more: closed.
    assert_eq!(stream.next_event().await.unwrap_err().to_string(), "light-wallet feed closed");
  }

  #[tokio::test]
  async fn a_refused_login_or_another_first_message_is_an_error() {
    let refused = server(&[r#"error:{"msg": "bad view key", "code": 3}"#]);
    let mut stream = Client::new(refused).feed("addr", "view").await.unwrap();
    let error = stream.history().await.unwrap_err();
    assert_eq!(error.to_string(), "light-wallet feed closed: bad view key (code 3)");

    let early = server(&[r#"blocks:{"scan_end": 1, "blockchain_height": 1}"#]);
    let mut stream = Client::new(early).feed("addr", "view").await.unwrap();
    assert!(matches!(stream.history().await, Err(Error::Feed(_))));

    let mut down = server(&[]);
    down.incoming = vec![Err("reset")];
    let mut stream = Client::new(down).feed("addr", "view").await.unwrap();
    assert!(matches!(stream.history().await, Err(Error::Transport("reset"))));
  }

  #[tokio::test]
  async fn a_server_speaking_msgpack_gets_the_login_and_sends_the_history_in_it() {
    // `tx_sync:{"scanned_block_height": 1000, "blockchain_height": 1001}`, and an
    // error: `{"msg": "gone", "code": 8}`.
    let history =
      b"tx_sync:\x82\xb4scanned_block_height\xcd\x03\xe8\xb1blockchain_height\xcd\x03\xe9";
    let error = b"error:\x82\xa3msg\xa4gone\xa4code\x08";
    let mut server = server(&[]);
    server.agrees = 0;
    server.incoming = vec![Ok(history.to_vec()), Ok(error.to_vec())];
    let mut stream = Client::new(server.clone()).feed("addr", &"0f".repeat(32)).await.unwrap();
    let login = server.sent.lock().unwrap()[0].clone();
    let account = "83a76163636f756e7482a761646472657373a461646472a8766965775f6b6579c420";
    assert!(
      login.starts_with(&format!("{}{account}{}", "6c6f67696e3a", "0f".repeat(32))),
      "{login}"
    );
    let history = stream.history().await.unwrap();
    assert_eq!((history.scanned_block_height, history.blockchain_height), (1000, 1001));
    let error = stream.history().await.unwrap_err();
    assert_eq!(error.to_string(), "light-wallet feed closed: gone (code 8)");

    // A view key that cannot be sent as its bytes is refused before the login.
    server.sent.lock().unwrap().clear();
    let refused = Client::new(server.clone()).feed("addr", "view").await;
    assert!(matches!(refused, Err(Error::Invalid(_))));
    assert!(server.sent.lock().unwrap().is_empty());
    // As is an agreement to a protocol never offered.
    server.agrees = 2;
    let refused = Client::new(server.clone()).feed("addr", "view").await;
    assert!(matches!(refused, Err(Error::Feed(_))));
  }

  #[test]
  fn messages_are_read_by_their_type() {
    assert!(matches!(
      json("tx-sync:{\"scanned_block_height\":1,\"blockchain_height\":1}"),
      Ok(Event::TxSync(_))
    ));
    assert!(matches!(json("newthing:{}"), Ok(Event::Other)));
    assert!(matches!(json("no type"), Err(Error::Feed(_))));
    assert!(matches!(json("blocks:{"), Err(Error::Feed(_))));
    assert!(matches!(parse(Format::Msgpack, b"newthing:\xc1"), Ok(Event::Other)));
    assert!(matches!(parse(Format::Msgpack, b"blocks:\x80"), Err(Error::Feed(_))));
    let Ok(Event::Warning(reorg)) = json(r#"warning:{"msg": "", "code": 4, "height": 950}"#) else {
      panic!("not a warning");
    };
    assert_eq!((reorg.code, reorg.height), (REORG, Some(950)));
    let Ok(Event::Mempool(payment)) =
      json(r#"mempool:{"hash":"bb","amount":"70000","public_key":"","index":1,"tx_pub_key":""}"#)
    else {
      panic!("not a pool payment");
    };
    assert_eq!((payment.output.amount, payment.output.id), (70_000, None));
  }

  #[test]
  fn counts_take_numbers_strings_and_negatives() {
    let tx: Tx =
      serde_json::from_str(r#"{"hash": "", "timestamp": -5, "fee": "7", "height": 3}"#).unwrap();
    assert_eq!((tx.timestamp, tx.fee, tx.height), (0, 7, Some(3)));
  }
}
