/// Pins the provider key rules (`Inference.mo`): which keys the operator
/// takes, the inference key hint, and how `setKeys` keeps, removes and sets each
/// key. Driven by the backend integration test
/// `engine_operator_inference_provider_keys_tests` through `moc -r`; not part
/// of the canister build.

import Debug "mo:core/Debug";
import Map "mo:core/Map";
import Text "mo:core/Text";

import Inference "../src/Inference";

func repeat(c : Text, n : Nat) : Text {
	var t = "";
	var i = 0;
	while (i < n) { t #= c; i += 1 };
	t;
};

// A key is 1 to 512 visible ASCII characters.
assert Inference.isValidKey("cic_abc123");
assert Inference.isValidKey("!~");
assert Inference.isValidKey(repeat("k", 512));
assert not Inference.isValidKey("");
assert not Inference.isValidKey(repeat("k", 513));
for (bad in ["has space", "tab\tkey", "line\nbreak", "cr\rkey", "del\u{7F}", "caf\u{E9}"].vals()) {
	assert not Inference.isValidKey(bad);
};

// The hint is the last 4 characters.
assert Inference.keyHint("cic_0123456789abcd") == "abcd";
assert Inference.keyHint("abcd") == "abcd";
assert Inference.keyHint("ab") == "ab";

let keys = Map.empty<Text, Inference.Keys>();

func keysOf(id : Text) : Inference.Keys = Inference.getKeys(keys, id);

// No keys reads as both null.
assert keysOf("caffeine") == { inferenceKey = null; accountKey = null };

// Each key is set on its own; null keeps the other.
assert Inference.setKeys(keys, "caffeine", null, ?"cek_one") == #ok;
assert keysOf("caffeine") == { inferenceKey = null; accountKey = ?"cek_one" };
assert Inference.setKeys(keys, "caffeine", ?"cic_one", null) == #ok;
assert keysOf("caffeine") == { inferenceKey = ?"cic_one"; accountKey = ?"cek_one" };
assert Inference.setKeys(keys, "caffeine", ?"cic_two", ?"cek_two") == #ok;
assert keysOf("caffeine") == { inferenceKey = ?"cic_two"; accountKey = ?"cek_two" };
assert Inference.setKeys(keys, "caffeine", null, null) == #ok;
assert keysOf("caffeine") == { inferenceKey = ?"cic_two"; accountKey = ?"cek_two" };

// A bad key changes nothing, the good one next to it included.
switch (Inference.setKeys(keys, "caffeine", ?"cic_three", ?"bad key")) {
	case (#err(message)) assert Text.startsWith(message, #text "account_key must be");
	case (#ok) assert false;
};
switch (Inference.setKeys(keys, "caffeine", ?repeat("k", 513), null)) {
	case (#err(message)) assert Text.startsWith(message, #text "inference_key must be");
	case (#ok) assert false;
};
assert keysOf("caffeine") == { inferenceKey = ?"cic_two"; accountKey = ?"cek_two" };

// "" removes a key, and a provider with neither is gone.
assert Inference.setKeys(keys, "caffeine", ?"", null) == #ok;
assert keysOf("caffeine") == { inferenceKey = null; accountKey = ?"cek_two" };
assert Inference.setKeys(keys, "caffeine", null, ?"") == #ok;
assert keysOf("caffeine") == { inferenceKey = null; accountKey = null };
assert Map.size(keys) == 0;

// IIG keeps its own key, and an id must be valid.
for (id in ["iig", "", "Caffeine", "-x", repeat("a", 33)].vals()) {
	switch (Inference.setKeys(keys, id, ?"key", null)) {
		case (#err(_)) ();
		case (#ok) assert false;
	};
};
assert Map.size(keys) == 0;

// Providers are apart.
assert Inference.setKeys(keys, "caffeine", ?"cic_c", null) == #ok;
assert Inference.setKeys(keys, "other", ?"sk_o", null) == #ok;
assert keysOf("caffeine").inferenceKey == ?"cic_c";
assert keysOf("other").inferenceKey == ?"sk_o";

Debug.print("INFERENCE KEYS OK");
