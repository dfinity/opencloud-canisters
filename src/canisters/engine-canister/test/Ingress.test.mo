/// Pins `Ingress`: which ingress the canister's `inspect` takes — an argument
/// no larger than any caller of the method sends, no anonymous update but a
/// platform admin's or a controller's, and wasm uploads from those alone.
/// Driven by `engine_canister_ingress_rules_tests` through `moc -r`.

import Debug "mo:core/Debug";
import Principal "mo:core/Principal";

import Ingress "../src/Ingress";

let anonymous = Principal.anonymous();
let user = Principal.fromText("aaaaa-aa");
let MAX = Ingress.MAX_ARG_BYTES;

// --- an update that refuses the anonymous principal ---
assert Ingress.accepts(#signedIn, user, false, 0);
assert Ingress.accepts(#signedIn, user, false, MAX);
assert not Ingress.accepts(#signedIn, user, false, MAX + 1);
assert not Ingress.accepts(#signedIn, anonymous, false, 0);
// A local stack installs the canister as the anonymous principal.
assert Ingress.accepts(#signedIn, anonymous, true, MAX);
// No caller sends more, however privileged.
assert not Ingress.accepts(#signedIn, user, true, MAX + 1);
assert not Ingress.accepts(#signedIn, anonymous, true, MAX + 1);

// --- a query sent as an update, or an update anyone may make ---
assert Ingress.accepts(#anyone, anonymous, false, 0);
assert Ingress.accepts(#anyone, anonymous, false, MAX);
assert not Ingress.accepts(#anyone, anonymous, false, MAX + 1);
assert not Ingress.accepts(#anyone, user, true, MAX + 1);

// --- a wasm upload: its size is the protocol's to bound ---
assert Ingress.accepts(#privileged, user, true, 2 * 1_048_576);
assert not Ingress.accepts(#privileged, user, false, 0);
assert not Ingress.accepts(#privileged, anonymous, false, 0);

Debug.print("ENGINE CANISTER INGRESS OK");
