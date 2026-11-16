#!/usr/bin/env bash
# Says whether mainnet runs the wasms in release.json: the engine canister's and
# the payment processor's module hashes, read from the IC's state tree, and the
# hashes of the engine-operator wasm the engine canister installs on new engines
# and of the proxy canister wasm it installs on new proxies.
# Reads only public data, as the anonymous identity. A release reaches mainnet
# some time after it is published, so a difference is reported, not an error.
set -euo pipefail
cd "$(dirname "$0")/.."

# report <canister> <hash on mainnet>
report() {
	local want
	want=$(jq -er --arg c "$1" '.wasm_sha256[$c]' release.json)
	if [ "$2" = "$want" ]; then
		echo "$1: mainnet runs this release ($2)"
	else
		echo "$1: mainnet runs ${2:-nothing readable}, not this release ($want)"
	fi
}

module_hash() {
	icp canister status --public "$1" -n ic --json | jq -r '.module_hash // "" | ltrimstr("0x")'
}

engine_canister=$(jq -er '.mainnet["engine-canister"]' release.json)
report engine-canister "$(module_hash "$engine_canister")"
report payment-processor "$(module_hash "$(jq -er '.mainnet["payment-processor"]' release.json)")"

# wasm_hash <query>: the hash an engine canister query of type
# `() -> (opt blob)` answers, read raw: the Candid header for `opt blob`
# holding 32 bytes, then the bytes.
wasm_hash() {
	local reply some_32_bytes=4449444c026e016d7b01000120
	reply=$(icp canister call "$engine_canister" "$1" '()' --query -n ic -o hex)
	if [[ "$reply" == "$some_32_bytes"* ]]; then echo "${reply#"$some_32_bytes"}"; fi
}
report engine-operator "$(wasm_hash getOperatorWasmHash)"
report proxy-canister "$(wasm_hash getProxyWasmHash)"
