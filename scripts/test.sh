#!/usr/bin/env bash
# Runs every canister's Motoko unit tests (`src/canisters/*/test/*.test.mo`) in
# moc's interpreter. A test traps on its first failed check, so one that runs to
# the end passed.
set -euo pipefail
cd "$(dirname "$0")/.."

mops install
moc=$(mops toolchain bin moc)
read -ra packages <<<"$(mops sources | tr '\n' ' ')"

failed=0
for test in src/canisters/*/test/*.test.mo; do
	if "$moc" -r "${packages[@]}" "$test" >/dev/null; then
		echo "ok   $test"
	else
		echo "FAIL $test" >&2
		failed=$((failed + 1))
	fi
done
[ "$failed" -eq 0 ] || {
	echo "$failed test file(s) failed" >&2
	exit 1
}
