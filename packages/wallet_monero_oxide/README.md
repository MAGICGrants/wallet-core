# wallet_monero_oxide (proof of concept)

wallet_monero's `MoneroBackend` in Rust, on
[monero-oxide](https://github.com/monero-oxide/monero-oxide), replacing
monero_c (wallet2 for node mode, LWSF for light-wallet mode). `MoneroWallet`
runs on it unchanged:

```dart
MoneroWallet(backend: const OxideMoneroBackend());
```

## Layout

| Path | What |
|---|---|
| `rust/src/lib.rs` | The C surface: `moxw_call` (JSON request in, JSON answer out), `moxw_free` (wipes, then frees, the answer), `moxw_set_notify_port` and `moxw_pbkdf2_sha256`. |
| `rust/src/api.rs` | Request dispatch, one method per `MoneroBackend` method; integer handles. |
| `rust/src/keys.rs` | Account keys, addresses, subaddress offsets, key images. |
| `rust/src/seed.rs` | Polyseed and 25-word seeds (`polyseed`, `monero-seed`), for restoring wallets and for wallet_domain's `MoneroSeedCodec`. |
| `rust/src/node.rs` | Node mode: scanning with monero-oxide's `Scanner` over a daemon. |
| `rust/src/lws_sync.rs` | Light-wallet mode: the server's answers checked against the keys and turned into the wallet's outputs and history. |
| `rust/src/feed.rs` | Light-wallet mode's push channel, monero-lws's `/feed` websocket, applied to the wallet: the view, checks, and the background stream. |
| `rust/monero-patina/` | monero-patina, a crate of its own: the light-wallet server client (monero-lws), over REST and the `/feed` websocket. Protocol only: no keys, no monero-oxide, and the transport (`Http`, with its websocket) is the caller's. |
| `rust/src/send.rs` | Coin selection and `SignableTransaction` for both modes. |
| `rust/src/state.rs` | What a wallet knows; which outputs count; balances. |
| `rust/src/files.rs` | A wallet's files: finding, making, opening, saving and deleting them. |
| `rust/src/contents.rs` | What each of them holds, as CBOR. |
| `rust/src/file.rs` | One sealed file (XChaCha20-Poly1305, a checksum, Argon2id for the password), and the lock an open wallet holds. |
| `rust/src/legacy/` | Reading the files of wallet2 and LWSF, which earlier versions of the apps used. Never writes to them. |
| `rust/src/migrate.rs` | Taking a wallet over from those files. |
| `rust/src/kdf.rs` | PBKDF2-HMAC-SHA256 for wallet_infra's `WalletFileCrypto` (the seed store, the per-coin caches), which is not this crate's wallet file. |
| `rust/src/background.rs` | Background sync: the view-only copy, and merging it back. |
| `rust/src/notify.rs` | Change notices to the app: a wallet whose visible state changed posts its handle to a Dart `ReceivePort` (`moxw_set_notify_port`). |
| `rust/src/secret.rs` | Keeping secrets from being copied where they are not wiped: the library's allocator (wipes every block it frees), JSON written at its exact size, wiped request and answer trees, and a thread of its own, its stack wiped, for calls that handle the spend key, seeds or passwords. |
| `rust/src/http.rs` | One HTTP client (Tor SOCKS, the app's CA bundle, response caps) for daemon and server, and the feed's websocket upgrade. |
| `rust/examples/oxide_cli.rs` | Drives the same JSON API from the command line, for testing against a network. |
| `lib/src/oxide_monero_backend.dart` | The Dart `MoneroBackend`. |
| `lib/src/oxide_pbkdf2.dart` | The Dart `Pbkdf2Kdf` on `kdf.rs`. |
| `lib/src/oxide_seed_codec.dart` | The Dart `MoneroSeedCodec` on `seed.rs`. |

All monero-oxide crates are pinned to one commit (`3c0222e`); the seed crates
come from its companion repository, `monero-wallet-util` (`011f90d`).

## What it keeps from monero-oxide

monero-oxide's README says what it does not do: be a wallet, keep state,
select coins, run in the background. This crate is that wallet layer, written
to keep monero-oxide's own rules wherever they apply:

- **Outputs only from scanning (node mode).** Blocks come through
  monero-interface's *validated* `ProvidesScannableBlocks`, and only `Scanner`
  turns them into `WalletOutput`s. An output's first ring comes from
  `OutputWithDecoys::new` over that `WalletOutput`.
- **Local RingCT index tracking.** `ScannableBlock` documents that callers
  SHOULD track the first RingCT output index themselves and treat a node that
  disagrees as invalid. Node mode does, from the first block it scans.
- **Nothing wallet-specific asked of the node.** Spends are found by matching
  our key images against inputs in blocks downloaded anyway, never with
  `is_key_image_spent`. Decoy selection asks for the real output among its
  first candidates, as monero-wallet does. The ring chosen for an output is
  kept (wallet2's ring database) as soon as the node has been asked for it,
  even if that build then fails, so building another transaction from the
  same output (a cancelled send, a retry) asks for exactly the same outputs
  again: the node never sees two rings that overlap only in the real output.
  `OutputWithDecoys::new` only selects new decoys, so a kept ring is rebuilt
  through monero-wallet's public deserializer, as light-wallet mode builds
  every ring (departure 2 below): the node's view of the real output must
  match the scan's, and every member must pass the checks monero-oxide makes
  on the decoys it selects.
- **Nodes behind, on another network, or changing under the wallet.** A node
  behind the wallet is waited for, never followed down; only blocks it has are
  compared with the wallet's, and the restore height changes only for a wallet
  that has scanned nothing. A node whose genesis block is not the wallet's
  network's is refused. Each batch must build on the wallet's last block
  (monero-interface checks a range's own links, not its link to what the
  wallet holds). Every network call is made before the state it informs is
  changed. The unlocked balance and confirmations are counted against the
  node's height or the wallet's own scan, whichever is further, as wallet2
  counts them against its own. A node behind the wallet, or none yet, would
  otherwise show every output as locked. Building a send still uses the
  node's height, since a node cannot take a spend of outputs above its tip.
- **A new wallet's start.** A new wallet has no restore height until its
  first sync. That sync starts where the chain was when the wallet was made,
  not at the tip it finds: the time is kept in the keys file, and the start
  is counted back from the tip (one block per two minutes since, half as many
  again, and ten). An address handed out and paid before the node could first
  be reached (no connection, Tor still starting, a wallet made offline) is
  then found. wallet2 fixes a generated wallet's start when it is made; no
  node is known yet at that moment here, so the clock stands in. Only the
  difference between two readings of it is used.
- **A change of server or proxy stops what is under way.** `init` (another
  node or light-wallet server, a proxy such as Tor's turned on or off),
  another CA bundle, and `pauseRefresh` each end every piece of network work
  begun before them: a catch-up downloading, a connection or a feed still
  being opened, a fee or decoy request. Each holds its own copy of the old
  client, so forgetting the wallet's is not enough. The work is dropped at
  the request it is waiting on, and anything that slips past that can no
  longer change the wallet (`Session` in `rust/src/wallet.rs`), so no
  connection, login or feed for the old settings is put back afterwards. A
  send is published over the settings in force when it goes out. Closing the
  wallet stops the same work. A cached light-wallet fee is the old server's
  and is dropped too. `init` with the settings unchanged (the app reconnecting
  after a failure) and the same CA bundle again only remake the connection, as
  before, and leave work under way running.
- **Burning bug.** Every output key is checked against those already seen
  (the `Scanner` documentation's MUST). Outputs that share one share its key
  image, so only one can ever be spent. As in wallet2 the largest counts (the
  earliest of equals); the others are kept as burnt, never counted or spent,
  and spends are matched to the counted output only. A transaction is credited
  with what its output added to those before it, and with nothing if it came
  after the key was spent, by a send of ours not mined yet included. Both
  modes use the same rule (`count_outputs` in `rust/src/state.rs`), which
  runs again on opening, on a reorganization, on merging the background copy
  and when a send is given up on. Without the spend key (that copy, a
  view-only session) nothing tells whether a key is spent, so there the first
  counts and a repeat adds nothing.
- **Outputs that cost more than they are worth.** An output worth no more than
  the fee for spending it is left out of every send, a sweep included, as
  wallet2 does (`ignore-fractional-outputs`). It stays in the balance.
- **Subaddresses.** Node mode scans 200 subaddresses beyond the highest handed
  out (wallet2's lookahead), and a payment found to one moves the window on,
  so a restored wallet finds subaddresses handed out one per payment. Indexes
  stop at 100,000, so a payer reaching for the window's edge block after block
  cannot make every sync register more and more of them. Nothing is scanned for
  beyond that, and an output a light-wallet server lists there is left out:
  everything the history holds has an address. `MoneroWallet` moves its receive
  address only as far as a restore from the phrase would find payments (in steps
  of 200 at most), whatever is listed further ahead. Once synced, an index more
  than 200 past what the history reaches goes back there, but never below one
  that was reached with each index before it shown and paid. It opens on the
  primary address if a saved one cannot be made. An address to be paid to is
  always one the scan covers, a used one too (`wallet.address`). Naming that of a
  listed payment does not widen the scan (`wallet.paid_address`).
- **Reorganizations.** Outputs are bound to their blocks; the last 128 block
  hashes are kept, and everything above a fork point is discarded and
  rescanned.
- **Outputs that are not sent.** Two kinds are found, and kept apart from the
  balance and the history: those a sender put a time lock on, which
  `Timelocked` recommends ignoring, and those of version 1 transactions
  (before RingCT, and miners' until November 2019), which `Scanner` passes over
  and monero-oxide cannot spend. wallet2 shows both, so a wallet taken over
  from it, or restored from an old seed, would otherwise hold less than it did
  without a word. `not_sent` in the wallet's figures says how much. In a wallet
  without the spend key a version 1 output stops the scan before its block, as
  its spends could not be recognised.
- **Transactions shaped as wallet2's.** CLSAG + Bulletproofs+, ring 16, change
  through `Change::new` to the wallet's own address, payments shuffled by
  monero-wallet. A fresh random `outgoing_view_key` for every transaction,
  never reused. The transaction key shown to the user is re-derived with
  `TransactionKeys` (as monero-wallet documents for payment proofs) and checked
  against the transaction.
- **Bounded fees.** `ProvidesFeeRates`'s `max_per_weight` (and the same
  bound on a light-wallet server's) caps the fee per weight unit a server can
  set. The fee is also rounded up to a multiple of the server's mask, which
  monero-oxide does not check, so a mask above Monero's own (10^4) is
  refused in both modes. A signed transaction whose fee is more than its
  rate times its weight, plus one step of that rounding, is not used.
- **Sends that are never mined.** As wallet2 does, a send that is neither
  mined nor in the pool is given up on, once 500 s and 10 blocks have passed
  since it was sent (or at once when one of its inputs is spent by another
  transaction): its inputs are spendable again, its change is no longer
  counted, and the history marks it failed. It is pending again if it
  reappears. Only blocks the scan has been over count, up to the chain's end. A
  height of sending that turns out to be ahead of the chain's is lowered to that,
  and a time more than a day ahead of the clock to the clock's, unless that is
  behind the newest block the wallet knows. Node mode asks for the pool's
  transaction hashes (all of them) while a send is unmined, and at every sync at
  the tip (pool payments, below).
- **In light-wallet mode the wait is three days**, for which nodes keep a
  transaction in their pools: a server lists pool transactions only if it
  follows them, and does not say whether it does. And only a server that lists
  one of the send's inputs is asked at all; one whose account began later, or
  that scans no subaddresses, cannot know the send. In the same way, one seen
  mined before stays confirmed while a scan has yet to reach its block, or has
  been past it without knowing its inputs. Those are not offered, or counted,
  meanwhile.
- **A payment after one that was refused, or given up on.** That a server
  refused a send, or does not have it, is its word, and no proof that the send
  is not in the network. So its record is kept, with the outputs it spends, and
  the next payment (a sweep too) spends one of those again, by the wallet's own
  copy even if the server now calls it locked or does not list it. One that the
  wallet could send anyway comes first. Of two that spend the same output, one
  at most can be mined. A refused send does not show in the history and holds
  nothing. If it turns up after all, it is a send like any other, with its
  recipients and key, and the next build stops once, until the user has been
  told (`refused_went_out`): they may be about to pay a second time. The tie
  ends when another transaction that spends one of those outputs is mined; after
  three days, when no pool has the send any more; or on another server (or a
  scan of the wallet's own) that has all of the wallet's blocks and does not
  know the output, which then never existed.

  In light-wallet mode this goes as far as the server's word does. One that lists
  a spend of the output that is not there ends the tie, and one that keeps the
  payment can still pass it on after the three days. Both payments can then be
  mined. The history shows such a spend; nothing shows a payment that was kept.

  In node mode the output's kept ring is used again. An unrelated payment made in
  that time replaces the refused one. If the wallet could not send that output by
  itself just now (locked, or not listed), its largest one goes with it: there may
  be no such output, and the payments after this one can then be settled with one
  that there is. A payment that merely waits, or whose answer was lost, keeps its
  inputs to itself instead.
- **One server's word is not the last.** In light-wallet mode a send that was
  confirmed and is no longer listed waits again, for three days from then. What it
  spent is kept until a second server lists it too: one with all of the wallet's
  blocks that knows neither the payment nor what it spent shows that there was no
  such payment. The change of a waiting send counts only while the scan knows the
  send or what it spends.
- **A send is saved before it goes out.** Its record (transaction key,
  destinations, the inputs it spends) is written to the wallet's records
  before the transaction is broadcast, so a lock (background mode) or a close
  that arrives while the broadcast is in flight neither loses it nor waits for
  it. A broadcast whose answer was lost stays recorded as sent, so its key
  survives and its inputs are not spent twice. One never sent (no connection,
  or the wallet already locked or closed, or not saveable) is forgotten again,
  and one refused is kept out of sight (above): at once, at unlock if the
  wallet locked meanwhile, or, if it closed meanwhile, by the rules above,
  which give it up as failed. A close during a broadcast leaves the
  transaction's handle in place until the broadcast ends, so the app still
  learns how it ended; the transaction and its key are dropped then. A
  transaction whose build ends after its wallet closed is not kept.
- **Bounded responses.** The transport enforces monero-daemon-rpc's response
  size limits (and its own for the light-wallet server) before buffering.
- **One holder per wallet.** An open wallet holds a lock on `<name>.mox.lock`,
  as wallet2 locks its keys file, and a second copy of the app is refused the
  wallet ("already open in another copy of the app") instead of each saving
  its whole state over the other's. The lock is a file of its own beside the
  wallet's directory, so that it covers making, replacing and deleting that
  too. Inside one process a second open takes the wallet over, closing the
  earlier handle unsaved: Android can destroy the app's isolate with its wallet
  open while the process lives on. The background copy has a lock of its own,
  for the unattended run that opens it, and the main wallet saves the copy
  through a temporary file of its own name, so the copy's two writers never
  share one. Where a file system has no locks, the wallet opens without one.
- **Downloads side by side (node mode).** Released monerod (up to v0.18.5.4)
  sends no prunable hashes in pruned `get_blocks.bin` answers, so
  monero-interface cannot check those transactions. It fetches each block again
  over about three JSON requests, one after another, and a sync mostly waits
  on the node. Node mode therefore keeps several 100-block batches downloading
  while it scans: 8 from a node on this device, the local network, or an onion
  or I2P service, and 2 from any other node. monerod allows 3 RPC connections
  per public address by default and drops the rest. The first batch is fetched
  alone, and the others only once it has passed the sync's checks. Batches are
  scanned and applied strictly in order. If a download
  fails once others have run, its range is fetched again alone, and the rest
  of the sync goes one batch at a time.
- **Cuprate nodes.** On connecting, monero-daemon-rpc sends a JSON-RPC batch to
  learn whether the node takes them, and accepts only monerod's parse error as
  a no. Cuprate (cuprated 0.1.0-preview) has no batch support and answers
  HTTP 422 instead, which failed every connection to it, so the transport
  answers that refusal of a batch (400, 415 or 422, its web framework's
  statuses for a body it cannot take) as monerod would. Any other error stays
  an error. Cuprate sends real
  prunable hashes in `get_blocks.bin`, so node mode downloads its blocks one
  request per batch, with no JSON fallback.
- **Scanning on several threads (node mode).** Each batch's blocks are scanned
  side by side, one thread per core up to 16, each thread with its own copy of
  the `Scanner`. This runs off the async runtime, so downloads carry on
  meanwhile. Blocks are handed out one at a time, and the results are applied
  in block order. The result is the same as scanning block by block: a payment
  that moves the subaddress window on means the blocks after it in the batch
  are scanned again with the wider window. That happens for a payment to a
  subaddress above the highest handed out or paid before, as when a restored
  wallet finds the subaddresses it handed out earlier. A sync that is stopped
  (a pause, or the wallet closed) stops its scan threads at the next block,
  with their copies of the view key.
- **Pool payments (node mode).** Once the wallet is at the node's tip, each
  sync lists the pool and downloads every transaction in it not seen before,
  whatever it holds, so the requests tell the node nothing about the wallet
  (wallet2 asks for the same). They come through monero-interface's validated
  `pruned_transactions`, which checks each against its hash. `Scanner` scans
  blocks, not single transactions, so they are scanned as stand-in blocks
  holding nothing else, with a made-up number, header and RingCT index
  (hard fork version 16, the newest monero-oxide scans). Nothing found there
  becomes an output: the results are kept in memory only, as the history's
  pending entries, and each goes once its transaction is mined or leaves the
  pool. As in wallet2, a pool payment counts in neither balance until mined.
  A pool transaction that spends our outputs (sent from another device with
  the same seed) shows as a pending send, its change taken off; our own sends
  are listed once. Output keys are checked against the wallet's and each
  other's (burning bug). At most 1,000 new transactions are downloaded per
  sync, 100 per request (what a restricted monerod serves), so a flooded pool
  is worked through over several syncs; a request that fails (most likely a
  transaction left the pool meanwhile) leaves the rest to the next sync.
  Without the spend key (background mode, the background copy) the pool is
  not scanned, as wallet2's background wallet does not: without key images,
  a send's change would look like a payment. Tested against monerod and
  Cuprate.
- **Secrets.** Keys, masks and key offsets are `Zeroizing`. What can spend or
  unlock (the spend key, seeds, passwords, file keys) is also kept from being
  copied anywhere it is not wiped (`rust/src/secret.rs`):
  - the library's allocator wipes every block before freeing it, and never
    resizes one in place, so a buffer that grows (here or in a dependency)
    leaves no copy behind;
  - wallet saves and FFI answers are written once, at their exact size; an
    FFI request's parameters are taken, not cloned, and the request and the
    answer are wiped once answered; the answer buffer is wiped before it is
    freed, and Dart wipes its native request buffer;
  - the calls that handle these secrets run on a thread of their own, whose
    stack is wiped before it exits; key images wipe the stack below them;
  - Argon2's 32 MiB of working memory is the wallet's own, and wiped;
  - a wallet is put together on a wiped stack, in a zeroed heap block it never
    leaves, so the bytes its empty fields leave unused hold nothing of what
    came before (they held half the spend key, found in a wallet in background
    mode), and closing it frees and wipes that block whole; the spend key is
    dropped where it lies, not moved out first.

  Checked in December 2026 with an instrumented allocator and scans of live
  memory and dead stacks: after every wallet is closed, and in background
  mode, no copy of the spend key, a seed, a password or a file key is left.
  The seed crates' growing buffers, and on debug builds the send's future and
  one of monero-oxide's signing buffers, are left to the allocator. Copies of
  the view key remain in network buffers. Dart's own strings are not wiped
  (below).
  `overflow-checks = true` in release builds, as monero-oxide recommends.
- **No `#[doc(hidden)]` API.** monero-oxide marks its scalar/point conversions
  as outside its API commitment; this crate converts through canonical byte
  encodings instead.

## Light-wallet mode, and where it departs

A light-wallet server holds the view key: it already knows every output the
wallet receives, so monero-oxide's remote-node privacy model does not apply.
Nor can the wallet verify what the server reports: everything checked below
can be computed from the view key and the public spend key, which the server
has, so a server that lies deliberately can make up outputs that pass every
check. A light-wallet balance is the server's word. The checks catch a
server's mistakes and inconsistent answers, and keep its data from reaching
places where a lie would do more harm (the real input's key and commitment in
a ring, the key image of a spend).

The requests and answers, over REST and the `/feed` websocket, are
monero-patina's (`rust/monero-patina`), which speaks the protocol and nothing
more: the lookahead retry, how a broadcast's answer is read, and the feed's
messages, login and history (all below) are done there. Everything that needs
the wallet's keys is in `rust/src/lws_sync.rs` and `rust/src/feed.rs`, and
the transport (Tor, the CA bundle, size caps, timeouts) in `rust/src/http.rs`.

- Every reported output must open with our keys: its key must equal
  `Hs(8vR || i) G + B_sub`. Over REST its commitment must also equal
  `mask G + amount H` after decrypting the mask (monero-lws re-encrypts masks
  in RingCT's original form; compact masks and coinbase outputs are handled
  too), though monero-lws computes that commitment itself from the same mask
  and amount. The feed sends the mask in the clear, so there is nothing to
  compare it with; a coinbase output's mask is 1 whatever is sent. Failures
  are dropped.
- Outputs with an additional timelock (`unlock_time`), except a miner
  transaction's, and version 1 outputs, which the server lists with no
  commitment, are kept apart and not sent, as in node mode.
- The server cannot compute key images, so it reports every possible spend. A
  spend is counted only when the key image we compute matches.
- Login and rescan requests carry a subaddress lookahead (account 0, the
  highest subaddress handed out plus 200, node mode's and wallet2's). lwsf's
  carried 200 subaddresses too, for 50 accounts; this wallet has one account,
  so it asks for one. monero-lws scans a
  subaddress registered later only from then on, so one already in use must be
  covered when the account is created or rescanned. A server that refuses the
  lookahead (monero-lws answers 409 when it is above its subaddress limit)
  gets the request again without; 403 is the account's approval, not the
  lookahead, and is not retried.
- Payments still in the pool are shown as pending. The feed pushes them as
  they arrive (`mempool`). Over REST, `get_unspent_outs` lists mined outputs
  only, so `get_address_txs` asks for `receives`, a monero-lws extension that
  lists each transaction's outputs, including those of pool transactions; each
  is checked as above. As in wallet2, a pool payment is neither spendable nor
  in the balance until mined. A REST server without the extension shows pool
  payments once mined.
- Publishing tells a refusal (monero-lws answers 422 with the node's reason,
  or another 4xx) from an unknown outcome (a 5xx, "not relayed", an answer
  with no status, or no answer), which is recorded as sent like node mode's.
- Every figure the server sends is added with saturation, so a made-up height
  or amount cannot stop refreshes or break the balance.

### The `/feed` websocket

monero-lws (`develop`; no release has it yet) pushes changes over a
websocket instead of answering polls. Where a server has it, the wallet uses
it for everything it owns; the REST API still creates the account, asks for
rescans, fees and decoys, and publishes. A server that answers the upgrade
with anything but `101` (a release up to v1.0.5, `--feed-timeout 0`, or a
proxy without websockets) is polled over REST as before, for as long as that
connection lasts.

- **msgpack, or JSON.** The upgrade offers `lws.feed.v0.msgpack` first and
  `lws.feed.v0.json` second; monero-lws takes the first it supports and names
  it in its answer, and every message after, the login included, is in that
  one. msgpack is what monero-lws recommends: binary messages, smaller, with
  keys and hashes as bytes instead of hex. An answer that names neither is an
  error (the server has a feed this wallet cannot read), not a reason to poll.
- **msgpack read by hand, strictly.** monero-patina reads it without a
  library (`rust/monero-patina/src/feed/msgpack.rs`, after monero-oxide's epee
  reader), into the same types as JSON, so the wallet never sees which was
  used. It takes only what monero-lws writes: integers in any width but never
  negative, keys and hashes of exactly 32 bytes (payment IDs 8 or 32), no
  `nil`, floats or `ext` where a field is expected, no repeated fields,
  nothing after the message. Every declared length is checked against the
  bytes left before anything is allocated for it, an array at the fewest
  bytes its items can take (as lwsf does), and nesting stops at 100 levels,
  in skipped fields too. Unknown fields are skipped, as in JSON.
- **Open once, then pushed.** The first sync logs in, and
  the server answers with the whole history (`tx_sync`): every transaction,
  each output with its global index and mask, each possible spend with its key
  image. It then pushes each stretch of blocks it scans for the account
  (`blocks`) and pool payments (`mempool`). A refresh that finds the stream
  open asks the server for nothing. `MoneroWallet`'s 20-second `refresh()`
  calls are the watchdog that opens it again when it is closed.
- **Shown when it arrives.** A wallet whose visible state changed (balances,
  heights, history, connection state, the error) posts its handle to the app
  (`rust/src/notify.rs`, `moxw_set_notify_port`), and `MoneroWallet` reads
  itself then, instead of on its 20-second timer. The check runs after every
  push and at the end of every sync, and compares a fingerprint, so nothing is
  posted when nothing changed. On the iOS simulator a pushed pool payment was
  on screen 0.2 s after the notice; before, it waited up to 20 s.
- **Held in memory, checked once.** The server's lists are kept as a view,
  merged by transaction hash (the server subscribes before it reads the
  history, so the first blocks can repeat it, and a pool listing can arrive
  after the block). Each output is checked as it arrives, and outputs and
  history are rebuilt from the view after every message with the REST path's
  rules: burnt repeats, timelocks, spends matched by our own key images.
  Nothing of the view is persisted.
- **Our own sends.** Pool *spends* are only ever in a `tx_sync`: a send made
  while the stream is open is pushed as its change output alone. Its inputs
  are taken from the wallet's own record of the send, so it shows as a send,
  with its change counted once.
- **What a push cannot say starts a fresh history.** Nothing says when a
  transaction leaves the pool unmined, and only a `tx_sync` lists a send of
  ours waiting in the pool. So the refresh that finds the stream
  open still opens a new one when a pool transaction has been listed for 10
  blocks, when a send of ours is due to be given up on (only a fresh history
  can say it is not in the pool), or when the restore height is below the
  account's start. That asks the server for a rescan. One that leaves those to
  its operator may take days, so what it has is applied first and shows
  meanwhile, as in lwsf, and each refresh only asks again until it is approved.
- **Reorganizations.** The warning carries the last block both chains
  share. Everything mined above it is dropped from the view (a payment there
  is back in the pool or gone) and the stream goes on: the server sends the
  new branch's blocks next. It only goes on when the account resumes from
  exactly that block; otherwise its own continuity check ends the stream with
  an `error`, as below.
- **Errors end the stream, and the client connects again**, as the protocol
  asks: the next refresh opens a new stream with a fresh history. So do 15
  minutes without a message. `pauseRefresh` and closing the wallet close it,
  and a change of server or proxy does; one still opening is stopped too.
  monero-lws `develop` up to `bd6256d` sent every warning as
  `error: expect<T> was given an error value of zero` (code 0); fixed by
  [vtnerd/monero-lws#320](https://github.com/vtnerd/monero-lws/pull/320).
  On such a server a reorganization is an error like any other.
- **Fees** are not on the feed: they come from `get_unspent_outs` when a send
  needs them, and are kept until the next block.
- **Same transport.** The upgrade is an HTTP/1.1 request from the same client
  as everything else (Tor SOCKS, the app's CA bundle, no redirects), with
  messages capped at 32 MiB like REST answers.

Tested against monero-lws `develop` and monerod on regtest, over JSON:
history, pushed blocks and pool payments, sends and their confirmation, a
stream left idle past the server's 4-minute timeout (it answers the server's
pings), the REST fallback (`--feed-timeout 0`), which reached the same
balances and history, and reorganizations: at `bd6256d` (an error, then a
fresh history) and with #320 applied (the warning, a paying block rolled back,
the stream kept). msgpack is tested against shared vectors (each message's
msgpack and JSON must read the same, the widest encodings included), every
feed test run in both formats against a local server that converts its
messages as lwsf's tests do, and malformed and mutated messages. It was also
run against monero-lws `develop` (`faef6bb`) and monerod on regtest, which
chose msgpack when offered both: the login and history, pushed blocks, a pool
payment and its confirmation, a one-block reorganization (the warning at the
right height, the stream kept), and a history that matched the REST API's.
A reorganization deeper than 10 blocks makes monero-lws on regtest warn at
height 0 and end the stream, a regtest artifact explained above the
reorganization test in `rust/src/feed_tests.rs`.

### Departures

Two departures, both forced by the protocol:

1. **Decoys come from the server** (`get_random_outs`): there is no output
   distribution to sample locally and no `ProvidesDecoys` for a light-wallet
   server. Each decoy is checked to be a valid, torsion-free, non-identity
   point with a distinct index; the real output never comes from that list.
   One more candidate is asked for than needed, and the decoys used are
   picked from them at random: monero-lws sends a ring's candidates sorted by
   index, so taking the first would always drop the newest.
2. **`OutputWithDecoys` is built through monero-wallet's public deserializer**
   from those checked values, since without a local scan there is no
   `WalletOutput`. Every field is read back through the public getters to
   catch a layout change upstream. A constructor for this case would be the
   clean fix, and a natural thing to ask monero-oxide for.

## Background sync

The same shape as wallet2's custom-password background sync, so the app's
Sync Frequency, App Lock and unattended-run code drives it unchanged (node
mode only, as with wallet2; a light-wallet server already scans on its own,
see *Light-wallet unattended runs* below):

- `setupBackgroundSync` writes `scan-background`: the view key and the public
  spend key, outputs and history, and no spend key, seed, transaction keys,
  recipients or app attributes. It is sealed with a key of its own, which the
  app gets back and keeps in the keystore; that key opens no other file. The
  main wallet works it out again from the root in `keys`, so every save of its scan
  refreshes the copy, and the next open reads it back.
- An unattended run (iOS background task, Android WorkManager) opens the copy
  with that key, scans with the view key, and saves it.
- App Lock's in-process background mode (`startBackgroundSync`) saves the
  wallet, then turns it into that copy in memory: spend key, seed and the main
  file's key are dropped, and scanning carries on into the copy. It does not
  wait for a send in flight (whose record is already in the main file). A
  build holds no spend key: it asks the wallet for it to sign, and one the lock
  came before is refused. And
  what a send or a build in flight still has to change in the main wallet
  (rings it asked for, that a send was refused) is held in memory, never in
  the copy, until `stopBackgroundSync`.
  `stopBackgroundSync` checks the password against the main file, reloads it
  and merges.
- **Merging, without a rescan.** The copy keeps the key images of outputs the
  main wallet already knew, so it sees their spends directly. For an output it
  found itself it cannot compute the key image; it records every transaction
  whose ring includes that output (as a light-wallet server reports "possible
  spends"), and the merge keeps the one whose key image the spend key computes.
  Outputs are matched by transaction and index, not by key (a burnt repeat
  shares its original's key).
- **What is not merged.** The copy records the main wallet's newest block when
  it was written, and the lowest height a reorganization made it rescan from.
  A copy written from another state of the main wallet, one whose
  reorganization reached the main wallet's blocks (those may be gone from the
  chain, and only the main wallet's own reorganization handling removes them,
  however far the copy scanned on), one that is not ahead, one that belongs to
  another wallet (its view key, public spend key or network), one that looked
  for fewer subaddresses than the main wallet has handed out, or claims more
  than 100,000, and one that disagrees with the main
  wallet's recent block hashes are not merged; the main wallet then scans
  those blocks itself. Key images are always computed from the spend key,
  never taken from the copy, and a merge that fails partway changes nothing.
- **Turning it off** deletes the copy before saving the main wallet, as
  wallet2 does, so an interruption never leaves a copy nothing will remove.


### Light-wallet unattended runs

An unattended light-wallet run (Continuous Sync on Android, a Background sync
run) holds no wallet password, so it opens no file. `wallet.open_lws_view_only`
(`Wallet::lws_view_only`) builds a session from the primary address and the
private view key the app keeps in the keystore for this: no spend key, no
seed, no path, and `store` writes nothing. It is otherwise an ordinary
light-wallet wallet: it logs in, follows the server's feed where there is one,
checks each output, and posts change notices, so `MoneroWallet` reads it, and
the app announces a payment, as soon as the server reports it. The address
must be the view key's own primary address.

Without the spend key a key image cannot be computed, so outputs are kept
without one and nothing is marked spent by key image. A transaction that both
pays this wallet and lists a possible spend of one of its outputs reads as
outgoing: it is either the wallet's own send (the payment is its change) or
someone else's ring using one of the wallet's outputs as a decoy, and neither
should be announced as a payment. The cost is a missed alert for an incoming
payment whose ring happened to pick one of this wallet's outputs. Balances in
such a session are approximate and never shown; the next open with the
password syncs the real wallet.

## The wallet's files

`<name>.mox/`, one directory for both modes. `files.rs` and `contents.rs` say
exactly what is in it; the ideas behind it:

| File | Holds | If it is damaged |
|---|---|---|
| `keys` | spend key, view key, seed, the root of the other files' keys | made again from the seed the app keeps, or typed |
| `records` | transaction keys, recipients, what unsettled sends spend, rings, app attributes, notes | the one before the last save (`records.prev`) is used |
| `scan-node`, `scan-lws` | outputs, spends, history, position | scanned again; nothing else is lost |

- **What a scan finds again is apart from what it cannot find**, so no trouble
  with a scan ever touches a transaction key.
- **Facts are stored, not conclusions.** Which output of a key counts, balances
  and what a transaction received are worked out again on every open. A rule
  corrected later also corrects the wallets there are.
- **Each way of failing has one meaning.** A checksum tells damage from a wrong
  password, and both from a newer version of the app and a file that cannot be
  read just now. The app acts on that word (`wallet.error_kind`), never on an
  error's text, and nothing but a scan is ever deleted for not opening.
- **Only `keys` is sealed with the password.** The others' keys come from a
  root it holds, so a new password rewrites one small file. The root comes
  from the seed where the seed can give one, and the records then open again
  when it is typed:

  | Seed | Root |
  |---|---|
  | Polyseed | `H_32[keygen(64)[32:64]]("Monero wallet files secret")` (`seed.rs`) |
  | BIP39 | SLIP-21 `Key(m/"<the app's label>"/"Monero wallet files")`, which the app derives (wallet_domain's `SeedSecret`) |
  | 25 words | random: they are the spend key, and nothing is derived from that. Without `keys`, the records are lost and the funds are not |
- **Saves are atomic**: a temporary file, synced, renamed. `records` is saved
  before a node or server is asked for decoys and before a transaction goes
  out. A scan that only got further is saved every 5 minutes (60 seconds while
  catching up), and when the app pauses.
- **A wallet is made whole or not at all**, under another name, read back, then
  renamed, whether it is new, restored, or taken over. One made again from its
  Polyseed or BIP39 phrase takes the records of the one it replaces, if they
  name the same wallet, and the replaced directory is kept as `<name>.mox.aside-<time>` until the wallet is
  deleted.

### Taking over an earlier app's wallet

Earlier versions kept a wallet2 wallet for node mode and an LWSF one for
light-wallet mode. `wallet.migrate` reads both, once, and never writes to them:

- The wallet is the one of the mode the app was in, if its file opens, else the
  other's. The other file adds its transaction keys, recipients and rings if it
  holds the same wallet. One that does not, or does not open, is left alone and
  named (`unused_files`).
- The seed the app stores must be that wallet's, or nothing is done
  (`mismatch`). If no file opens, the wallet is made from that seed, with what
  the app's own cache knows of its payments.
- A payment that the earlier app only found by scanning has no recipients in
  either file. The history shows what the chain says it paid.
- wallet2's cache shows no damage by itself. Its scan is taken over only if
  every output is proven to be the wallet's, its key images are the ones the
  spend key gives, and the total is what the app last showed. Otherwise the
  scan starts again, at the lowest restore height recorded anywhere.
- The old files go when the user deletes the wallet; or 30 days on, once the
  totals agree or the user accepted the difference, a later version of the app
  is running, and the files are as they were when read.

## Not done in this proof of concept

- **Seed passphrases** (wallet2's seed offset): wallet2 applies them with
  CryptoNight, which is here only to read wallet2's files. Refused, not
  ignored.
- **Payments that need more than 60 inputs.** wallet2 splits them into
  several transactions; here they are refused with "too many inputs", and so
  is sending everything from a wallet with more than 60 unlocked outputs.
- **Daemon digest authentication**, multiple accounts, view-only wallets.
- Passwords and seeds reach this package as Dart strings, and seeds read
  back leave it as one, which Dart cannot wipe (as with monero_c before).
  The wrapper adds no copies of its own: requests are written straight into
  native memory, wiped once answered, and answers parsed from the native
  side's buffer.
