# OpenCloud canisters

The source of the canisters [OpenCloud](https://opencloud.org) runs on the
Internet Computer, as each OpenCloud release builds and deploys them:

| Canister                                               | What it does                                                                                                                                                                                                                                 | On mainnet                                                                                                   |
| ------------------------------------------------------ | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------ |
| [`engine-canister`](src/canisters/engine-canister)     | The record of every engine: its owner, its nodes and their prices, its lifecycle, and the cycles it is billed.                                                                                                                               | [`q6cfj-fyaaa-aaaar-qb77q-cai`](https://dashboard.internetcomputer.org/canister/q6cfj-fyaaa-aaaar-qb77q-cai) |
| [`engine-operator`](src/canisters/engine-operator)     | Installed on every engine by the engine canister: the engine's members and their roles, the proposals they vote on, its canisters, and its custom domains.                                                                                   | one per engine                                                                                               |
| [`payment-processor`](src/canisters/payment-processor) | Takes card payments on Stripe's hosted pages, runs automatic top-ups, and sends the cycles bought to the engine's billing account.                                                                                                           | [`rqkqg-niaaa-aaaay-aadpa-cai`](https://dashboard.internetcomputer.org/canister/rqkqg-niaaa-aaaay-aadpa-cai) |
| [`proxy-canister`](src/canisters/proxy-canister)       | Created for an engine by the engine canister, on an ordinary subnet: makes the calls that carry cycles (exchange rates, threshold signing, vetKD, Bitcoin, EVM and Solana RPC) for the engine's canisters, which a cloud engine cannot send. | one per proxy an engine's owner creates                                                                      |

## How this repository is made

OpenCloud is developed in a private repository. Once a release is deployed to
mainnet, its four canister folders are copied here as one commit, `Sync OpenCloud <release>`, tagged with the release, with nothing of
that repository's history. Changes are made there, so this repository takes no
pull requests. Paths the code and READMEs mention outside `src/canisters/`
(`src/backend/`, `local-env/`, `docs/ai/`) are in that repository.

`engine-operator` is the build the release hands the engine canister, which
installs it on new engines and upgrades the running operators to it (its
`getOperatorWasmHash`). `proxy-canister` is the build the release's backend
uploads to the engine canister, which installs it on new proxies (its
`getProxyWasmHash`).

The proxy canister is a member of OpenCloud's Cargo workspace, which holds
OpenCloud's backend too. [`Cargo.toml`](Cargo.toml) here is that workspace for
the proxy alone (the release's resolver, package fields, profiles and the
dependency entries the proxy takes from it), and [`Cargo.lock`](Cargo.lock) is
the release's lock file cut down to what the proxy builds. Its PocketIC tests
stay in the private repository, and its `Cargo.toml` here leaves out their
dev-dependencies, which never reach the wasm.

[`release.json`](release.json) names the release and gives the sha256 of each
wasm it built, the bytes OpenCloud deploys.

[`CHANGELOG.md`](CHANGELOG.md) lists, for each release this repository got,
the canisters whose sha256 changed from the release before. Each sync writes
it again from the `release.json` of every earlier sync commit, so it tells
only what this repository shows. A release that mainnet went back to (a
rollback) gets a new section.

The [OpenCloud changelog](https://opencloud.org/changelog) lists the changes in
the OpenCloud console.

## Checking the wasm

The build is reproducible: these folders build to the released wasm, byte for
byte. On x86_64 Linux with Node.js, rustup, curl, jq and GNU gzip:

```bash
scripts/install-tools.sh     # icp-cli, ic-wasm and mops, at the release build's versions
scripts/verify.sh            # rebuilds the four canisters and compares them with release.json
scripts/check-mainnet.sh     # whether mainnet runs them yet
```

The folder layout is the release build's on purpose: the compilers write source
paths into the wasm. `rust-toolchain.toml` is there because the Motoko build
records `cargo --version` in the wasm's `cargo:version` metadata, and the proxy
canister is Rust, so it takes the same Rust toolchain to build the same bytes.
rustc also writes the paths of the crates.io sources into the proxy's wasm,
under Cargo's home, which the release build has at `/opt/rust/cargo`:
`scripts/verify.sh` maps yours onto it with `--remap-path-prefix`, which a
plain `icp build proxy-canister` does not, so that build differs in those
strings.

The engine-operator's wasm is gzipped (`compress` in [`icp.yaml`](icp.yaml)),
to fit the one message the engine canister takes it in. Its hash in
`release.json` is the gzipped file's, as `getOperatorWasmHash` and each
operator's module hash are. The release build gzips with GNU gzip, as Ubuntu
ships it; another gzip (BusyBox, pigz, macOS) may write different bytes for
the same module.

`scripts/test.sh` runs the Motoko unit tests and the proxy canister's Rust unit
tests. The integration tests, which run the canisters on PocketIC, stay in the
private repository.

The [Verify](.github/workflows/verify.yml) workflow runs all three checks on
every commit.

## Reporting a bug

Open an [issue](https://github.com/dfinity/opencloud-canisters/issues/new/choose):
a bug in a canister, or a rebuild that does not match `release.json`.
[CONTRIBUTING.md](CONTRIBUTING.md) says what happens to issues and pull
requests here.

## Reporting a vulnerability

Please do not open a public report. [SECURITY.md](SECURITY.md) says how to
reach DFINITY privately.

## License

Licensed under the [Apache License, Version 2.0](LICENSE).
