//! A client for the light-wallet server API that monero-lws serves: over
//! REST, logging in, asking for a rescan, a wallet's transactions and unspent
//! outputs, decoys, and publishing a transaction; and the `/feed` websocket
//! ([`feed`]), where the server pushes what changes.
//!
//! It speaks the protocol and nothing more:
//!
//! - Answers come back as the server sent them. Nothing here holds keys or
//!   checks that an output the server calls the wallet's opens with the
//!   wallet's keys; that is the wallet's job, and needs its keys.
//! - How a request reaches the server (a Tor proxy, which TLS roots to trust,
//!   timeouts, how a response is capped) is the caller's [`Transport`], and
//!   [`feed::FeedTransport`] for the websocket.
//! - What the protocol leaves to the client and monero-lws relies on is done
//!   here: a subaddress lookahead the server refuses is dropped and the
//!   request repeated, and a broadcast counts as accepted only on an "OK".

mod client;
pub mod feed;
mod types;

pub use client::{Client, Submitted, RESPONSE_LIMIT};
pub use types::{
  unix_time, AddressMeta, AddressTxs, Output, RandomOut, RandomOutsForAmount, Receive, Spend, Tx,
  UnspentOuts,
};

use core::{convert::Infallible, future::Future};

/// How requests reach the server.
pub trait Transport: Send + Sync {
  type Error;

  /// POST a JSON `body` to `route` (relative to the server's base URL, with
  /// no leading slash), and return the HTTP status and the answer. An answer
  /// longer than `limit` bytes must be an error, not cut short.
  fn post_json(
    &self,
    route: &str,
    body: Vec<u8>,
    limit: usize,
  ) -> impl Send + Future<Output = Result<(u16, Vec<u8>), Self::Error>>;
}

/// What went wrong with a request. `E` is the [`Transport`]'s error; without
/// one (reading a feed message, [`feed::parse`]), there is none.
#[derive(Debug, thiserror::Error)]
pub enum Error<E = Infallible> {
  /// The request did not complete (it may or may not have reached the server).
  #[error("{0}")]
  Transport(E),
  /// HTTP 403: monero-lws has not approved the account yet. The words are
  /// lwsf's, which wallets built on it match on.
  #[error("Account needs approval")]
  AccountNeedsApproval,
  /// Any other status but 200, with the start of the answer.
  #[error("light-wallet server answered HTTP {status} to {route}: {body}")]
  Status { status: u16, route: String, body: String },
  /// An answer that does not fit the protocol's schema.
  #[error("schema: {0}")]
  Json(#[from] serde_json::Error),
  /// An answer that fits the schema but not the request.
  #[error("{0}")]
  Invalid(&'static str),
  /// The feed sent something unreadable or out of order, or closed.
  #[error("{0}")]
  Feed(String),
  /// The feed's `error` message, which ends the stream.
  #[error("light-wallet feed closed: {msg} (code {code})")]
  Closed { msg: String, code: u16 },
}

impl Error {
  /// As the error of a request made over a transport.
  pub fn widen<E>(self) -> Error<E> {
    match self {
      Error::Transport(never) => match never {},
      Error::AccountNeedsApproval => Error::AccountNeedsApproval,
      Error::Status { status, route, body } => Error::Status { status, route, body },
      Error::Json(e) => Error::Json(e),
      Error::Invalid(m) => Error::Invalid(m),
      Error::Feed(m) => Error::Feed(m),
      Error::Closed { msg, code } => Error::Closed { msg, code },
    }
  }
}

impl<E> Error<E> {
  /// The HTTP status the server answered with, if that is what failed.
  pub fn status(&self) -> Option<u16> {
    match self {
      Error::AccountNeedsApproval => Some(403),
      Error::Status { status, .. } => Some(*status),
      _ => None,
    }
  }
}
