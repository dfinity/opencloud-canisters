#!/usr/bin/env bash
# Installs the tools OpenCloud's release builds use, at the same versions, into
# the directory given (default ~/.local/bin), on x86_64 Linux. Needs curl, tar,
# Node.js with npm, and rustup.
#
# rustup is there for one line of output: the Motoko recipe records
# `cargo --version` in the wasm's `cargo:version` metadata, so a build without
# the release's Rust toolchain differs from it in that section alone.
set -euo pipefail

ICP_CLI_VERSION=1.3.0
ICP_CLI_SHA256=f0db04216a7efd6606908f6f48550f0ab3a702883661b1bb94a9082a846c73e1
IC_WASM_VERSION=0.9.11
IC_WASM_SHA256=5aeea4ada46748a4b69e6d97d934074a64c45da4272882412103cce110aaf86b
MOPS_VERSION=2.16.1

bin_dir=${1:-$HOME/.local/bin}
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$bin_dir"

# fetch <url> <sha256> <binary>: downloads a release tarball, checks it and
# puts its one binary in $bin_dir.
fetch() {
	local archive
	archive="$tmp/$(basename "$1")"
	curl -fsSL -o "$archive" "$1"
	echo "$2  $archive" | sha256sum -c --quiet
	tar -xJf "$archive" -C "$tmp"
	install -m 0755 "$tmp/$(basename "$1" .tar.xz)/$3" "$bin_dir/$3"
}

fetch "https://github.com/dfinity/icp-cli/releases/download/v${ICP_CLI_VERSION}/icp-cli-x86_64-unknown-linux-gnu.tar.xz" "$ICP_CLI_SHA256" icp
fetch "https://github.com/dfinity/ic-wasm/releases/download/${IC_WASM_VERSION}/ic-wasm-x86_64-unknown-linux-gnu.tar.xz" "$IC_WASM_SHA256" ic-wasm
npm install --global --silent "ic-mops@${MOPS_VERSION}"
# The first `cargo` run in the repository installs what rust-toolchain.toml
# lists beyond the minimal profile; run it here, so the builds `icp build` runs
# in parallel do not race to install it and record an empty version.
(cd "$root" && rustup toolchain install --profile minimal "$(sed -n 's/^channel = "\(.*\)"$/\1/p' rust-toolchain.toml)" && cargo --version)

echo "Installed icp $ICP_CLI_VERSION and ic-wasm $IC_WASM_VERSION in $bin_dir, mops $MOPS_VERSION with npm"
