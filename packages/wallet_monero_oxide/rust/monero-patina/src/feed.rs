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
//! - The subprotocol is [`PROTOCOL`] (`lws.feed.v0.msgpack` is the other),
//!   and every message is `<type>:<payload>`. The history's type is
//!   `tx_sync`, as the server sends it and the docs' example shows it (the
//!   docs' prose says `tx-sync`; both are read).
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

use serde::{Deserialize, Deserializer, Serialize};
use zeroize::Zeroizing;

use crate::{AddressMeta, Client, Error, Transport};

/// The subprotocol asked for (`Sec-WebSocket-Protocol`).
pub const PROTOCOL: &str = "lws.feed.v0.json";
/// The largest message a socket should take. A `tx_sync` is the whole
/// history: as large as `get_address_txs` may be.
pub const MESSAGE_LIMIT: usize = 32 * 1024 * 1024;
/// monero-lws's warning code for a reorganization.
pub const REORG: u16 = 4;

/// One open websocket.
pub trait Socket: Send {
  type Error;

  /// Send a text message.
  fn send(&mut self, text: &str) -> impl Send + Future<Output = Result<(), Self::Error>>;

  /// The next text message (a binary one as its text), or `None` once the
  /// stream is closed. Pings, pongs and other control frames are the
  /// socket's own business.
  fn next(&mut self) -> impl Send + Future<Output = Option<Result<String, Self::Error>>>;

  /// Close the stream.
  fn close(self) -> impl Send + Future<Output = ()>;
}

/// A [`Transport`] that can also open a websocket.
pub trait FeedTransport: Transport {
  type Socket: Socket<Error = Self::Error>;

  /// Open a websocket at `route`, asking for `protocol`, with messages of at
  /// most `limit` bytes. A server without the feed (or a proxy that passes no
  /// websockets) answers something other than the upgrade; telling that
  /// apart is the transport's to do, in its error.
  fn websocket(
    &self,
    route: &str,
    protocol: &str,
    limit: usize,
  ) -> impl Send + Future<Output = Result<Self::Socket, Self::Error>>;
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

/// Read one `<type>:<payload>` message.
pub fn parse(text: &str) -> Result<Event, Error> {
  let (kind, payload) = text
    .split_once(':')
    .ok_or_else(|| Error::Feed("light-wallet feed sent a message with no type".to_owned()))?;
  fn read<'a, T: Deserialize<'a>>(kind: &str, payload: &'a str) -> Result<T, Error> {
    serde_json::from_str(payload)
      .map_err(|e| Error::Feed(format!("light-wallet feed sent an unreadable {kind}: {e}")))
  }
  Ok(match kind {
    "tx_sync" | "tx-sync" => Event::TxSync(read(kind, payload)?),
    "blocks" => Event::Blocks(read(kind, payload)?),
    "mempool" => Event::Mempool(read(kind, payload)?),
    "warning" => Event::Warning(read(kind, payload)?),
    "error" => Event::Error(read(kind, payload)?),
    _ => Event::Other,
  })
}

/// An open, logged-in feed.
pub struct Stream<S> {
  socket: S,
}

impl<S: Socket> Stream<S> {
  /// The next message.
  pub async fn next_event(&mut self) -> Result<Event, Error<S::Error>> {
    match self.socket.next().await {
      None => Err(Error::Feed("light-wallet feed closed".to_owned())),
      Some(Err(e)) => Err(Error::Transport(e)),
      Some(Ok(text)) => parse(&text).map_err(Error::widen),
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
  /// The view key goes to the server, as with every REST request.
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
    let mut socket = self
      .transport()
      .websocket("feed", PROTOCOL, MESSAGE_LIMIT)
      .await
      .map_err(Error::Transport)?;
    let login =
      Login { account: Account { address, view_key }, tx_sync: true, receives_only: false };
    let login = Zeroizing::new(format!("login:{}", serde_json::to_string(&login)?));
    socket.send(login.as_str()).await.map_err(Error::Transport)?;
    Ok(Stream { socket })
  }
}

#[cfg(test)]
mod tests {
  use super::*;
  use std::{
    collections::VecDeque,
    sync::{Arc, Mutex},
  };

  /// A socket that hands out `incoming` and records what is sent.
  struct Mock {
    incoming: VecDeque<Result<String, &'static str>>,
    sent: Arc<Mutex<Vec<String>>>,
  }

  impl Socket for Mock {
    type Error = &'static str;
    fn send(&mut self, text: &str) -> impl Send + Future<Output = Result<(), Self::Error>> {
      self.sent.lock().unwrap().push(text.to_owned());
      async { Ok(()) }
    }
    fn next(&mut self) -> impl Send + Future<Output = Option<Result<String, Self::Error>>> {
      let next = self.incoming.pop_front();
      async move { next }
    }
    fn close(self) -> impl Send + Future<Output = ()> {
      async {}
    }
  }

  #[derive(Clone)]
  struct Server {
    incoming: Vec<Result<String, &'static str>>,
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
      protocol: &str,
      _: usize,
    ) -> impl Send + Future<Output = Result<Mock, Self::Error>> {
      self.routes.lock().unwrap().push((route.to_owned(), protocol.to_owned()));
      let socket =
        Mock { incoming: self.incoming.clone().into_iter().collect(), sent: self.sent.clone() };
      async { Ok(socket) }
    }
  }

  fn server(incoming: &[&str]) -> Server {
    Server {
      incoming: incoming.iter().map(|m| Ok((*m).to_owned())).collect(),
      sent: Arc::default(),
      routes: Arc::default(),
    }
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
    assert_eq!(*server.routes.lock().unwrap(), [("feed".to_owned(), PROTOCOL.to_owned())]);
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

  #[test]
  fn messages_are_read_by_their_type() {
    assert!(matches!(
      parse("tx-sync:{\"scanned_block_height\":1,\"blockchain_height\":1}"),
      Ok(Event::TxSync(_))
    ));
    assert!(matches!(parse("newthing:{}"), Ok(Event::Other)));
    assert!(matches!(parse("no type"), Err(Error::Feed(_))));
    assert!(matches!(parse("blocks:{"), Err(Error::Feed(_))));
    let Ok(Event::Warning(reorg)) = parse(r#"warning:{"msg": "", "code": 4, "height": 950}"#)
    else {
      panic!("not a warning");
    };
    assert_eq!((reorg.code, reorg.height), (REORG, Some(950)));
    let Ok(Event::Mempool(payment)) = parse(
      r#"mempool:{"hash":"bb","amount":"70000","public_key":"","index":1,"tx_pub_key":""}"#,
    ) else {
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
