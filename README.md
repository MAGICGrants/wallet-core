# wallet-core

Shared wallet packages for
[Skylight Wallet](https://github.com/MAGICGrants/skylight-wallet) (Monero-only)
and [Spice Wallet](https://github.com/MAGICGrants/spice-wallet) (multi-coin).

This repo contains the shared components for both apps, which makes maintenance
easier. Each app only pulls the specific pieces that they need.

## Packages

```
packages/
  wallet_infra/      transport, storage, logging, at-rest crypto (no coin or app knowledge)
  wallet_domain/     CryptoWallet, WalletManager, seeds, stores, alias policy
  wallet_monero/     Monero: light-wallet server and full node; polyseed, BIP39, 25-word
  wallet_monero_oxide/  wallet_monero's native backend, in Rust on monero-oxide (proof of concept)
  wallet_bitcoin/    Bitcoin and testnet: BIP84 over Electrum
  wallet_ethereum/   Ethereum, Sepolia and ERC-20: JSON-RPC plus Blockscout history
  wallet_openalias/  OpenAlias resolution over Tor, DNSSEC-validated (Rust FFI)
  wallet_fhse/       FHSE: security keys (FIDO2 hmac-secret) guarding the wallet password (C FFI)
  wallet_backup/     metadata backup: payment destinations, tx keys and contacts as sealed files (pure Dart)
  wallet_backup_platform/  the backup's iCloud location (Swift), Auto Backup folder, backup file, screens
  wallet_background/ background sync and incoming-transaction notifications, view-only
  wallet_fiat/       fiat exchange rates from Kraken
  wallet_ui/         shared Flutter widgets, the route policy and the payment-link gate
scripts/             reproducible-build tooling for the Rust toolchains, and the CA bundle refresh
Dockerfile.builder   pinned build image
test_fixtures/       wallet2's addresses for published Monero test seeds
```

One package per capability, so an app compiles only what it uses.

Alias resolution is split in two. `wallet_domain` holds the policy: bounds,
sanitization, per-coin address validation, and a Tor gate that fails closed.
`wallet_openalias` holds the resolver, which is a Rust build and would otherwise
drag a Rust toolchain into every consumer. `AliasResolver` is the seam; the app
installs `resolveOpenAlias` in `main()`.

Anything that runs without the user is view-only: a Periodic run and Android's
Continuous Sync (the "Sync Frequency" setting) open Monero's view-only
background copy (or ask its light-wallet server with the view key), a Bitcoin
account xpub or an Ethereum address, never the wallet password, the seed or a
spend key. When the spend wallet locks, the app's own wallets drop their
spending keys the same way. `packages/wallet_background/README.md` has what
each Sync Frequency runs, per platform and per coin, and the details.

Logging is a privacy surface. Seeds, keys and raw server payloads never reach a
log; addresses and transaction ids only as salted fingerprints; amounts only as
an order of magnitude. `Redact` in `wallet_infra` is the toolkit.

## Getting started

Requires Flutter 3.50.3. The packages form a Dart pub workspace, so one command
at the root resolves all of them.

```bash
flutter pub get
flutter analyze
dart format packages/*/lib packages/*/test packages/*/tool
```

Run the tests for one package from its own directory:

```bash
cd packages/wallet_domain && flutter test
```

Format the three directories listed above rather than `.`. `dart format` reads
`page_width` from `analysis_options.yaml` but ignores its `exclude:`, so `.`
rewrites the vendored cargokit build tools under `wallet_openalias` and
`wallet_monero_oxide`.

### Working on an app and the core together

Add a gitignored `pubspec_overrides.yaml` to the app repo, pointing at your
local clone:

```yaml
dependency_overrides:
  # Every wallet-core package the app's pubspec.yaml pins (all twelve for
  # Spice; Skylight leaves out wallet_bitcoin and wallet_ethereum):
  wallet_infra:
    path: ../wallet-core/packages/wallet_infra
  wallet_domain:
    path: ../wallet-core/packages/wallet_domain
  wallet_monero:
    path: ../wallet-core/packages/wallet_monero
  wallet_openalias:
    path: ../wallet-core/packages/wallet_openalias
  wallet_bitcoin:
    path: ../wallet-core/packages/wallet_bitcoin
  wallet_ethereum:
    path: ../wallet-core/packages/wallet_ethereum
  wallet_fhse:
    path: ../wallet-core/packages/wallet_fhse
  wallet_backup:
    path: ../wallet-core/packages/wallet_backup
  wallet_backup_platform:
    path: ../wallet-core/packages/wallet_backup_platform
  wallet_background:
    path: ../wallet-core/packages/wallet_background
  wallet_fiat:
    path: ../wallet-core/packages/wallet_fiat
  wallet_ui:
    path: ../wallet-core/packages/wallet_ui
  # Plus every override from the app's own pubspec.yaml, copied verbatim:
  # hashlib, bip39, blockchain_utils, web3dart, intl. See the table below.
```

**`pubspec_overrides.yaml` replaces `pubspec.yaml`'s `dependency_overrides`
rather than merging with them**, so it has to restate every override the app
already declares, not just the paths. Dropping one usually fails at resolution;
dropping `hashlib` is worse, because it resolves fine and then fails as a
compile error inside `polyseed`.

### Consuming from an app

These packages are not published, so an app depends on them by git SHA with a
`path:` into the repo.

```yaml
  wallet_monero:
    git:
      url: https://github.com/MAGICGrants/wallet-core
      ref: <sha>
      path: packages/wallet_monero
```

Apps must repeat this repo's `dependency_overrides` in their own `pubspec.yaml`.
Pub honours overrides only in the package it resolves from, so the ones here
apply when you run `flutter pub get` in this repo and nowhere else. Which ones
you need depends on the packages you take:

| Override | Needed when you depend on |
| --- | --- |
| `hashlib: 1.19.2` | `wallet_domain` or `wallet_monero` (both pull `polyseed`), so also `wallet_backup` |
| `bip39` at the `cypherstack/stack-bip39` SHA | any coin package or `wallet_domain` |
| `blockchain_utils` at the `cake-tech` SHA | `wallet_bitcoin`, `wallet_ethereum` or `wallet_monero` |
| `web3dart` at the `cake-tech` SHA | `wallet_ethereum` |
| `intl: 0.20.3` | `wallet_bitcoin` (its `bitcoin_base` asks for `intl: ^0.19.0`, which it never imports) |

Copy the values from the root `pubspec.yaml`.

## Pins and reproducible builds

Everything is pinned to a commit to make builds verifiable.

- `monero-oxide`: every crate at one commit (`3c0222e`), and the seed crates
  from `monero-oxide/monero-wallet-util@011f90d`, in
  `packages/wallet_monero_oxide/rust/Cargo.toml`. That package's README has
  what it keeps from monero-oxide and what it does not do yet.
- `tor_ffi_plugin`: `MAGICGrants/tor@4375470`, a fork of `cypherstack/tor`
  `native-0.2.0` that uses rustls (ring) instead of OpenSSL, and whose build
  hook sets a fixed `SOURCE_DATE_EPOCH` and remaps the cargo home, so the Tor
  library is reproducible.
- `bip39`: `cypherstack/stack-bip39@0cd6d54`, which fixes an entropy bug
  upstream still has.

`scripts/` holds the build tooling, since this repo owns the pins. Apps get it
as a git submodule. The F-Droid recipe already sets `submodules: true`.

One of the scripts looks odd:

- `pin-tor-rust-toolchain.sh` patches cargokit after it is fetched. cargokit
  hardcodes `rustup run stable`, a channel that moves over time, and its config
  accepts only a channel name rather than an exact version, so patching the
  fetched package is the only way to fix the compiler version. Since
  `native-0.2.0` Tor no longer uses cargokit: its native-assets build hook
  builds with the toolchain pinned in the package's own `rust-toolchain.toml`
  (Rust 1.99.1) and `cargo --locked`, so the script matters for the two
  cargokit copies, `wallet_openalias`'s and `wallet_monero_oxide`'s.

`update-cacert.sh` refreshes the CA bundle (see below).

## TLS to Monero servers

Every TLS connection to an LWS or a node is verified against one CA set,
Mozilla's, shipped as `packages/wallet_infra/assets/cacert.pem`. The Monero
backend gets it as a file (`CaBundle.path()`, written into the app's own
directory, handed over with `setCaFilePath`); Dart's requests to the same
server use `CaBundle.securityContext()`. The backend's rustls is built without
roots of its own, so it trusts that file and nothing else, and a missing bundle
fails closed rather than falling back to a platform store.

This is a choice, not a limitation: a light-wallet server is sent the view key,
and a node sees which outputs the wallet asks about, so these connections trust
one known set on every platform (older Androids included) and never a root
only the device trusts, such as an enterprise or antivirus inspection root.
Other coins' requests use the platform's store.

Refresh the bundle at least once a year with `scripts/update-cacert.sh`; the
nightly job fails once it is 400 days old.

## Monero test seeds

`test_fixtures/wallets/MANIFEST.json` records the addresses wallet2 derived
from published stagenet seeds (a polyseed, and a 25-word seed derived from a
BIP39 mnemonic), so none can hold real value. A changed address means the
derivation changed, which is otherwise silent: the wallet still opens, it just
belongs to someone else.

Two independent implementations are checked against it:
`packages/wallet_monero/test/fixture_known_answers_test.dart` derives the
addresses in pure Dart (`blockchain_utils`), and the Rust backend's seed tests
(`packages/wallet_monero_oxide/rust/src/seed.rs`) derive them with
monero-oxide.

## CI

`ci.yml` runs on every push: analysis, formatting and the unit tests for every
package (wallet_fhse's against its native library, built in the job), plus
`cargo test` for the OpenAlias resolver and for the Monero backend (with its
light-wallet client, monero-patina), and a native-crypto job. `wallet_monero`'s tests run `MoneroWallet` against
`FakeMoneroBackend`; the backend's own tests drive node mode against a mock
daemon.

`native.yml` runs nightly the checks that depend on the date rather than on a
change, such as the CA bundle's age.
