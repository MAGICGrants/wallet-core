//! One error type for the crate: a message the Dart layer shows or matches on,
//! and a kind for the code here that decides on it.
//!
//! The messages keep wallet2's wording where `MoneroWallet` matches on it
//! ("file already exists", "Failed polyseed decode", "double spend", ...).

/// What failed, as far as code here needs to tell.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum ErrorKind {
  #[default]
  Other,
  /// The connection was never made, so nothing of the request was sent.
  NotConnected,
  /// The server answered with this HTTP status.
  Status(u16),
  /// The wallet file is held by another open wallet ([`crate::file::Lock`]).
  AlreadyOpen,
  /// The server, proxy or CA bundle changed, or refreshing was paused, while
  /// this was under way ([`crate::wallet::Session`]): it was dropped, and
  /// says nothing about the connection there is now.
  Superseded,
}

#[derive(Clone, Debug, thiserror::Error)]
#[error("{message}")]
pub struct Error {
  pub kind: ErrorKind,
  pub message: String,
}

impl Error {
  pub fn msg(message: impl Into<String>) -> Self {
    Error { kind: ErrorKind::Other, message: message.into() }
  }

  pub fn new(kind: ErrorKind, message: impl Into<String>) -> Self {
    Error { kind, message: message.into() }
  }

  pub fn superseded() -> Self {
    Error::new(ErrorKind::Superseded, "the connection settings changed meanwhile")
  }
}

pub type Result<T> = core::result::Result<T, Error>;

impl From<monero_wallet::interface::InterfaceError> for Error {
  /// The transport's errors reach here through monero-oxide's
  /// `InterfaceError`, which carries text only, so a connection that was
  /// never made is recognised by the prefix the transport gives it
  /// ([`crate::http::NOT_CONNECTED`]).
  fn from(e: monero_wallet::interface::InterfaceError) -> Self {
    let message = e.to_string();
    let kind = if message.contains(crate::http::NOT_CONNECTED) {
      ErrorKind::NotConnected
    } else {
      ErrorKind::Other
    };
    Error { kind, message }
  }
}

impl From<monero_patina::Error<Error>> for Error {
  /// A light-wallet request's failure: the transport's own error as it was
  /// (so a connection never made stays [`ErrorKind::NotConnected`]), the
  /// server's status as the kind, and monero-patina's words, which keep
  /// lwsf's where `MoneroWallet` matches on them.
  fn from(e: monero_patina::Error<Error>) -> Self {
    match e {
      monero_patina::Error::Transport(e) => e,
      e => Error::new(e.status().map_or(ErrorKind::Other, ErrorKind::Status), e.to_string()),
    }
  }
}

impl From<monero_patina::Error> for Error {
  /// A light-wallet failure with no transport in it (a feed message).
  fn from(e: monero_patina::Error) -> Self {
    Error::from(e.widen::<Error>())
  }
}

impl From<monero_wallet::interface::TransactionsError> for Error {
  fn from(e: monero_wallet::interface::TransactionsError) -> Self {
    Error::msg(e.to_string())
  }
}

impl From<monero_wallet::send::SendError> for Error {
  fn from(e: monero_wallet::send::SendError) -> Self {
    Error::msg(e.to_string())
  }
}

impl From<serde_json::Error> for Error {
  fn from(e: serde_json::Error) -> Self {
    Error::msg(format!("schema: {e}"))
  }
}

impl From<std::io::Error> for Error {
  fn from(e: std::io::Error) -> Self {
    Error::msg(e.to_string())
  }
}
