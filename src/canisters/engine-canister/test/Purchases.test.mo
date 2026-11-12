/// Pins what `buyEngine` keeps of each purchase (`Purchases`): the keys a
/// repeat is answered by, what a reservation's account still owes back to
/// purchases another buyer beat to its nodes — every return still owed,
/// summed, and nothing once each landed — and which records the tick pass
/// forgets: past two days, never a return still owed nor a purchase that
/// bought its engine. Driven by the backend
/// integration test `engine_canister_purchases_rules_tests` through
/// `moc -r`; not part of the canister build.

import Debug "mo:core/Debug";
import Map "mo:core/Map";
import Principal "mo:core/Principal";
import Text "mo:core/Text";

import Purchases "../src/Purchases";
import Types "../src/Types";

let buyer = Principal.fromText("aaaaa-aa");
let other = Principal.fromText("2vxsx-fae");
let node = Principal.fromText("rrkah-fqaaa-aaaaa-aaaaq-cai");
let T0 : Int64 = 1_700_000_000_000_000_000;

func returned(sub : Nat, amount : Nat, block : ?Nat, at : Int64) : Types.Purchase = {
	subscription_id = sub;
	block = 1;
	outcome = #returned({ nodes = [node]; to = { owner = buyer; subaccount = null }; amount; block });
	at;
};

// Keys: by caller, engine and time; the block form never meets the time form.
assert Purchases.key(buyer, "engine-1", 5) == Purchases.key(buyer, "engine-1", 5);
assert Purchases.key(buyer, "engine-1", 5) != Purchases.key(other, "engine-1", 5);
assert Purchases.key(buyer, "engine-1", 5) != Purchases.key(buyer, "engine-1", 6);
assert Purchases.key(buyer, "engine-1", 5) != Purchases.blockKey(buyer, "engine-1", 5);

do {
	let store : Purchases.Store = Map.empty();
	assert Purchases.owedReturn(store, 1) == null;
	Map.add(store, Text.compare, "bought", { subscription_id = 1; block = 3; outcome = #bought; at = T0 });
	assert Purchases.owedReturn(store, 1) == null;
	// Two returns owed on one account: summed, with how many fees they cost.
	Map.add(store, Text.compare, "a", returned(1, 100, null, T0));
	Map.add(store, Text.compare, "b", returned(1, 50, null, T0));
	Map.add(store, Text.compare, "elsewhere", returned(2, 999, null, T0));
	switch (Purchases.owedReturn(store, 1)) {
		case (?o) assert o.amount == 150 and o.returns == 2 and o.nodes == [node];
		case null assert false;
	};
	assert Purchases.owed(store).size() == 3;
	// Sent: owed no more.
	Map.add(store, Text.compare, "a", returned(1, 100, ?7, T0));
	switch (Purchases.owedReturn(store, 1)) {
		case (?o) assert o.amount == 50 and o.returns == 1;
		case null assert false;
	};
	Map.add(store, Text.compare, "b", returned(1, 50, ?8, T0));
	assert Purchases.owedReturn(store, 1) == null;

	// Forgotten past two days, except a return still owed and a purchase
	// that bought its engine: a late repeat is still answered bought.
	let later = T0 + Purchases.KEEP_NS + 1;
	Purchases.prune(store, later);
	assert Map.get(store, Text.compare, "bought") != null;
	Purchases.prune(store, later + 365 * 86_400_000_000_000);
	assert Map.get(store, Text.compare, "bought") != null;
	assert Map.get(store, Text.compare, "a") == null;
	assert Map.get(store, Text.compare, "elsewhere") != null;
	assert Purchases.returnTime(returned(1, 1, null, T0)) == 1_700_000_000_000_000_000;
};

Debug.print("ENGINE CANISTER PURCHASES OK");
