#!/usr/bin/env bash
# Rebuilds the four canisters from this repository and checks each wasm,
# byte for byte, against the sha256 OpenCloud's release published for it
# (release.json). Exits non-zero on any difference. Needs the tools
# scripts/install-tools.sh installs, and jq.
set -euo pipefail
cd "$(dirname "$0")/.."

canisters=(engine-canister engine-operator payment-processor proxy-canister)
mops install
# What each wasm's `cargo:version` will say. It must be the release's
# (rust-toolchain.toml), and running it once before the parallel builds settles
# any install rustup still has to do.
cargo --version
# rustc writes source paths into the proxy canister's wasm (panic locations).
# The crates.io sources lie under Cargo's home, which the release build has at
# /opt/rust/cargo. The standard library's are /rustc/<commit>/library/..., but
# a local path when rustup's rust-src component is installed; the release build
# has none.
rust_commit=$(rustc -vV | sed -n 's/^commit-hash: //p')
CARGO_ENCODED_RUSTFLAGS=$(printf '%s\x1f%s' \
	"--remap-path-prefix=${CARGO_HOME:-$HOME/.cargo}/registry/src=/opt/rust/cargo/registry/src" \
	"--remap-path-prefix=$(rustc --print sysroot)/lib/rustlib/src/rust=/rustc/$rust_commit")
export CARGO_ENCODED_RUSTFLAGS
icp build "${canisters[@]}"

status=0
for canister in "${canisters[@]}"; do
	want=$(jq -er --arg c "$canister" '.wasm_sha256[$c]' release.json)
	got=$(sha256sum ".icp/cache/artifacts/$canister" | cut -d' ' -f1)
	if [ "$got" = "$want" ]; then
		echo "$canister: $got, as released"
	else
		echo "$canister: built $got, but the release has $want" >&2
		status=1
	fi
done
exit "$status"
