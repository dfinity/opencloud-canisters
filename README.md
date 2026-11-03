# OpenCloud canisters

The source of the canisters [OpenCloud](https://opencloud.org) runs on the
Internet Computer, as each OpenCloud release builds and deploys them:

| Canister                                                      | What it does                                                                                                                                                                     | On mainnet                                                                                                  |
| ------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------- |
| [`engine-canister`](src/canisters/engine-canister)            | The record of every engine: its owner, its nodes and their prices, its lifecycle, and the cycles it is billed.                                                                   | [`q6cfj-fyaaa-aaaar-qb77q-cai`](https://dashboard.internetcomputer.org/canister/q6cfj-fyaaa-aaaar-qb77q-cai) |
| [`engine-operator`](src/canisters/engine-operator)            | Installed on every engine by the engine canister: the engine's members and their roles, its custom domains, its name.                                                            | one per engine                                                                                              |
| [`payment-processor`](src/canisters/payment-processor)        | Takes card payments on Stripe's hosted pages, runs automatic top-ups, and sends the cycles bought to the engine's billing account.                                              | [`rqkqg-niaaa-aaaay-aadpa-cai`](https://dashboard.internetcomputer.org/canister/rqkqg-niaaa-aaaay-aadpa-cai) |

## How this repository is made

OpenCloud is developed in a private repository. Each release copies these three
canister folders here as one commit, `Sync OpenCloud <release>`, with nothing of
that repository's history. Changes are made there, so this repository takes no
pull requests. Paths the code and READMEs mention outside `src/canisters/`
(`src/backend/`, `local-env/`, `docs/ai/`) are in that repository.

`engine-operator` is the operator the engine canister installs on new engines
(`getOperatorWasmHash`), which can be older than the release's own.

[`release.json`](release.json) names the release and gives the sha256 of each
wasm it built, the bytes OpenCloud deploys.

## Checking the wasm

The build is reproducible: these folders build to the released wasm, byte for
byte. On x86_64 Linux with Node.js, rustup, curl and jq:

```bash
scripts/install-tools.sh     # icp-cli, ic-wasm and mops, at the release build's versions
scripts/verify.sh            # rebuilds the three canisters and compares them with release.json
scripts/check-mainnet.sh     # whether mainnet runs them yet
```

The folder layout is the release build's on purpose: the compiler writes source
paths into the wasm. `rust-toolchain.toml` is there because the Motoko build
records `cargo --version` in the wasm's `cargo:version` metadata, so it takes
the same Rust toolchain to build the same bytes.

`scripts/test.sh` runs the Motoko unit tests. The integration tests, which run
the canisters on PocketIC, stay in the private repository.

The [Verify](.github/workflows/verify.yml) workflow runs all three checks on
every commit.
