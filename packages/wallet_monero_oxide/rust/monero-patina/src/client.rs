use serde::{Deserialize, Serialize};
use zeroize::Zeroizing;

use crate::{
  types::{AddressTxs, Lookahead, LoginResponse, RandomOuts, RandomOutsForAmount, UnspentOuts},
  Error, Transport,
};

/// The size limit handed to the transport. Answers are JSON lists of a
/// wallet's outputs and transactions; generous, but bounded.
pub const RESPONSE_LIMIT: usize = 32 * 1024 * 1024;

type Result<T, E> = core::result::Result<T, Error<E>>;

/// A light-wallet server, reached through `T`.
#[derive(Clone)]
pub struct Client<T> {
  transport: T,
}

/// What the server said to a transaction it was given.
#[derive(Debug, PartialEq, Eq)]
pub enum Submitted {
  Accepted,
  /// Refused, with the reason: it was not relayed.
  Rejected(String),
  /// An answer that says neither: the transaction may or may not be in the
  /// network.
  Unknown(String),
}

/// A lookahead the server will not scan (monero-lws answers 409 when it is
/// above its `--max-subaddresses`; another server may answer another 4xx).
/// 403 is the account's approval, not the lookahead.
fn lookahead_refused<E>(error: &Error<E>) -> bool {
  matches!(error, Error::Status { status, .. } if (400..500).contains(status))
}

impl<T: Transport> Client<T> {
  pub fn new(transport: T) -> Self {
    Self { transport }
  }

  pub(crate) fn transport(&self) -> &T {
    &self.transport
  }

  async fn post(&self, route: &str, body: &impl Serialize) -> Result<(u16, Vec<u8>), T::Error> {
    // The body carries the private view key.
    let body = Zeroizing::new(serde_json::to_vec(body)?);
    self.transport.post_json(route, body.to_vec(), RESPONSE_LIMIT).await.map_err(Error::Transport)
  }

  async fn call<A: for<'de> Deserialize<'de>>(
    &self,
    route: &str,
    body: &impl Serialize,
  ) -> Result<A, T::Error> {
    let (status, response) = self.post(route, body).await?;
    match status {
      200 => Ok(serde_json::from_slice(&response)?),
      403 => Err(Error::AccountNeedsApproval),
      _ => Err(Error::Status {
        status,
        route: route.to_owned(),
        body: String::from_utf8_lossy(&response[..response.len().min(200)]).into_owned(),
      }),
    }
  }

  /// Log in, creating the account if the server has none; whether it was
  /// created. `lookahead` asks the server to scan that many subaddresses of
  /// account 0 from the start, as lwsf does: a subaddress registered later
  /// (`upsert_subaddrs`) is only scanned from then on, so one already handed
  /// out needs to be covered here. A server whose subaddress limit is lower
  /// refuses it; the login is then repeated without one.
  pub async fn login(
    &self,
    address: &str,
    view_key: &str,
    generated_locally: bool,
    lookahead: u32,
  ) -> Result<bool, T::Error> {
    #[derive(Serialize)]
    struct Login<'a> {
      address: &'a str,
      view_key: &'a str,
      #[serde(skip_serializing_if = "Option::is_none")]
      lookahead: Option<Lookahead>,
      create_account: bool,
      generated_locally: bool,
    }
    let request =
      |lookahead| Login { address, view_key, lookahead, create_account: true, generated_locally };
    let r: LoginResponse =
      match self.call("login", &request(Some(Lookahead::account0(lookahead)))).await {
        Ok(r) => r,
        Err(e) if lookahead_refused(&e) => self.call("login", &request(None)).await?,
        Err(e) => return Err(e),
      };
    Ok(r.new_address)
  }

  /// Ask for a rescan from `from_height` (with the same lookahead as
  /// [`Client::login`]). `false` while the request waits for the server's
  /// approval, including when one is already waiting (monero-lws answers that
  /// with 403).
  pub async fn import_from(
    &self,
    address: &str,
    view_key: &str,
    from_height: u64,
    lookahead: u32,
  ) -> Result<bool, T::Error> {
    #[derive(Serialize)]
    struct Import<'a> {
      address: &'a str,
      view_key: &'a str,
      from_height: u64,
      #[serde(skip_serializing_if = "Option::is_none")]
      lookahead: Option<Lookahead>,
    }
    #[derive(Deserialize)]
    struct ImportResponse {
      #[serde(default)]
      request_fulfilled: bool,
    }
    let request = |lookahead| Import { address, view_key, from_height, lookahead };
    let r: ImportResponse = match self
      .call("import_wallet_request", &request(Some(Lookahead::account0(lookahead))))
      .await
    {
      Ok(r) => r,
      Err(Error::AccountNeedsApproval) => return Ok(false),
      Err(e) if lookahead_refused(&e) => self.call("import_wallet_request", &request(None)).await?,
      Err(e) => return Err(e),
    };
    Ok(r.request_fulfilled)
  }

  /// The wallet's transactions, each with its outputs to the wallet
  /// (`receives`, which monero-lws lists only when asked, and is the only
  /// place it lists those of a transaction still in the pool).
  pub async fn address_txs(&self, address: &str, view_key: &str) -> Result<AddressTxs, T::Error> {
    #[derive(Serialize)]
    struct Req<'a> {
      address: &'a str,
      view_key: &'a str,
      receives: bool,
    }
    self.call("get_address_txs", &Req { address, view_key, receives: true }).await
  }

  /// Every unspent output, of any amount, and the fee figures.
  pub async fn unspent_outs(&self, address: &str, view_key: &str) -> Result<UnspentOuts, T::Error> {
    #[derive(Serialize)]
    struct Req<'a> {
      address: &'a str,
      view_key: &'a str,
      amount: &'a str,
      mixin: u32,
      use_dust: bool,
      dust_threshold: &'a str,
    }
    self
      .call(
        "get_unspent_outs",
        // mixin 0, as lwsf asks: monero-lws drops outputs whose creating
        // transaction had fewer ring members than this, which with 15 would
        // drop every coinbase output.
        &Req { address, view_key, amount: "0", mixin: 0, use_dust: true, dust_threshold: "0" },
      )
      .await
  }

  /// `count` decoy candidates for each of `inputs` RingCT inputs.
  pub async fn random_outs(
    &self,
    inputs: usize,
    count: u32,
  ) -> Result<Vec<RandomOutsForAmount>, T::Error> {
    #[derive(Serialize)]
    struct Req {
      amounts: Vec<String>,
      count: u32,
    }
    let r: RandomOuts =
      self.call("get_random_outs", &Req { amounts: vec!["0".to_owned(); inputs], count }).await?;
    if r.amount_outs.len() != inputs {
      return Err(Error::Invalid("light-wallet server returned the wrong number of rings"));
    }
    Ok(r.amount_outs)
  }

  /// Publish a serialized transaction (hex). An `Err` is the transport's: the
  /// request may have reached the server and the transaction the network.
  pub async fn submit(&self, tx_hex: &str) -> Result<Submitted, T::Error> {
    #[derive(Serialize)]
    struct Req<'a> {
      tx: &'a str,
    }
    #[derive(Deserialize)]
    struct Resp {
      #[serde(default)]
      status: String,
      #[serde(default)]
      reason: String,
      #[serde(default)]
      not_relayed: bool,
    }
    let (status, response) = self.post("submit_raw_tx", &Req { tx: tx_hex }).await?;
    let parsed: Option<Resp> = serde_json::from_slice(&response).ok();
    Ok(match status {
      200 => match parsed {
        None => Submitted::Unknown("light-wallet server sent an unreadable answer".to_owned()),
        // monero-lws answers "OK", with `not_relayed` when the node kept the
        // transaction without relaying it (it may yet reach the network). An
        // answer with no status says nothing either way.
        Some(r) => match r.status.as_str() {
          "OK" | "success" if r.not_relayed => {
            Submitted::Unknown("the node did not relay the transaction".to_owned())
          }
          "OK" | "success" => Submitted::Accepted,
          "" => Submitted::Unknown("the light-wallet server's answer had no status".to_owned()),
          _ => Submitted::Rejected(if r.reason.is_empty() { r.status } else { r.reason }),
        },
      },
      // monero-lws answers 422 with the node's reason when the node refused
      // the transaction, and another 4xx when it refused the request itself.
      400..=499 => Submitted::Rejected(
        parsed
          .map(|r| if r.reason.is_empty() { r.status } else { r.reason })
          .filter(|s| !s.is_empty())
          .unwrap_or_else(|| format!("HTTP {status}")),
      ),
      _ => Submitted::Unknown(format!("light-wallet server answered HTTP {status}")),
    })
  }
}

#[cfg(test)]
mod tests {
  use super::*;
  use core::future::Future;
  use serde_json::{json, Value};
  use std::sync::{
    atomic::{AtomicUsize, Ordering},
    Arc,
  };

  /// Answers a request (route, body) with (status, body).
  type Answer = Arc<dyn Fn(&str, &[u8]) -> (u16, Vec<u8>) + Send + Sync>;

  /// Answers each request, and counts them.
  #[derive(Clone)]
  struct Mock {
    answer: Answer,
    requests: Arc<AtomicUsize>,
  }

  impl Mock {
    fn new(answer: impl Fn(&str, &[u8]) -> (u16, Vec<u8>) + Send + Sync + 'static) -> Self {
      Mock { answer: Arc::new(answer), requests: Arc::new(AtomicUsize::new(0)) }
    }

    fn count(&self) -> usize {
      self.requests.load(Ordering::SeqCst)
    }
  }

  impl Transport for Mock {
    type Error = &'static str;

    fn post_json(
      &self,
      route: &str,
      body: Vec<u8>,
      _limit: usize,
    ) -> impl Send + Future<Output = core::result::Result<(u16, Vec<u8>), Self::Error>> {
      self.requests.fetch_add(1, Ordering::SeqCst);
      let answer = (self.answer)(route, &body);
      async move { Ok(answer) }
    }
  }

  /// A server that answers `login` and `import_wallet_request` with
  /// `with_lookahead` when the request carries a lookahead and `without`
  /// otherwise.
  fn server(with_lookahead: u16, without: u16) -> (Client<Mock>, Mock) {
    let mock = Mock::new(move |_route, body| {
      let has_lookahead = String::from_utf8_lossy(body).contains("lookahead");
      let status = if has_lookahead { with_lookahead } else { without };
      let answer = json!({"new_address": false, "request_fulfilled": true});
      (status, answer.to_string().into_bytes())
    });
    (Client::new(mock.clone()), mock)
  }

  #[tokio::test]
  async fn a_refused_lookahead_is_dropped_and_the_request_repeated() {
    // monero-lws answers 409 to a lookahead above its limit.
    let (client, mock) = server(409, 200);
    assert!(!client.login("addr", "view", false, 250).await.unwrap());
    assert_eq!(mock.count(), 2);
    assert!(client.import_from("addr", "view", 1000, 250).await.unwrap());
    assert_eq!(mock.count(), 4);
  }

  #[tokio::test]
  async fn an_unapproved_account_or_a_server_error_is_not_retried() {
    let (client, mock) = server(403, 200);
    let error = client.login("addr", "view", false, 250).await.unwrap_err();
    assert!(matches!(error, Error::AccountNeedsApproval));
    assert_eq!(error.to_string(), "Account needs approval");
    assert_eq!(mock.count(), 1);

    let (client, mock) = server(500, 200);
    let error = client.login("addr", "view", false, 250).await.unwrap_err();
    assert_eq!(error.status(), Some(500));
    assert_eq!(mock.count(), 1);
  }

  #[tokio::test]
  async fn an_import_already_waiting_for_approval_is_pending() {
    // monero-lws answers 403 to a second request while one waits.
    let (client, mock) = server(403, 200);
    assert!(!client.import_from("addr", "view", 1000, 250).await.unwrap());
    assert_eq!(mock.count(), 1);
  }

  #[tokio::test]
  async fn unspent_outs_ask_for_every_output() {
    let mock = Mock::new(|route, body| {
      assert_eq!(route, "get_unspent_outs");
      let body: Value = serde_json::from_slice(body).unwrap();
      // 15 would hide every coinbase output.
      assert_eq!(body["mixin"], json!(0));
      (200, br#"{"per_byte_fee": 20, "outputs": []}"#.to_vec())
    });
    let outs = Client::new(mock).unspent_outs("addr", "view").await.unwrap();
    assert_eq!(outs.per_byte_fee, 20);
  }

  #[tokio::test]
  async fn a_short_list_of_rings_is_refused() {
    let mock = Mock::new(|_, _| (200, br#"{"amount_outs": [{"outputs": []}]}"#.to_vec()));
    let client = Client::new(mock);
    assert_eq!(client.random_outs(1, 16).await.unwrap().len(), 1);
    assert!(matches!(client.random_outs(2, 16).await, Err(Error::Invalid(_))));
  }

  #[tokio::test]
  async fn only_an_ok_broadcast_is_accepted() {
    let submit = |status: u16, answer: Value| async move {
      let mock = Mock::new(move |_, _| (status, answer.to_string().into_bytes()));
      Client::new(mock).submit("00").await.unwrap()
    };
    assert_eq!(submit(200, json!({"status": "OK"})).await, Submitted::Accepted);
    // No status: unknown, so the send is kept and settled later.
    assert!(matches!(submit(200, json!({})).await, Submitted::Unknown(_)));
    // Kept by the node but not relayed: unknown too.
    let kept = submit(200, json!({"status": "OK", "not_relayed": true})).await;
    assert!(matches!(kept, Submitted::Unknown(_)));
    let refused = submit(200, json!({"status": "Failed", "reason": "double spend"})).await;
    assert_eq!(refused, Submitted::Rejected("double spend".to_owned()));
    let refused = submit(422, json!({"status": "Failed", "reason": "fee too low"})).await;
    assert_eq!(refused, Submitted::Rejected("fee too low".to_owned()));
    assert!(matches!(submit(502, json!({})).await, Submitted::Unknown(_)));
  }

  #[tokio::test]
  async fn a_transport_failure_is_the_transports() {
    #[derive(Clone)]
    struct Down;
    impl Transport for Down {
      type Error = &'static str;
      fn post_json(
        &self,
        _: &str,
        _: Vec<u8>,
        _: usize,
      ) -> impl Send + Future<Output = core::result::Result<(u16, Vec<u8>), Self::Error>> {
        async { Err("could not connect") }
      }
    }
    let error = Client::new(Down).submit("00").await.unwrap_err();
    assert!(matches!(error, Error::Transport("could not connect")));
  }
}
