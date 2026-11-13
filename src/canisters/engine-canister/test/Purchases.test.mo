/// Pins what `buyEngine` keeps of each purchase (`Purchases`): the keys a
/// repeat is answered by, what a reservation's account still owes back to
/// purchases another buyer beat to its nodes — every return still owed,
/// summed, and nothing once each landed — and which records the tick pass
/// forgets: past two days, never a return still owed nor a purchase that
/// bought its engine. And what a purchase is refused before it reads the
/// ledger: a transfer the ledger is sure to refuse, and a caller whose
/// purchases moved nothing ten times within the hour. Driven by the backend
/// integration test `engine_canister_purchases_rules_tests` through
/// `moc -r`; not part of the canister build.

import Array "mo:core/Array";
import Debug "mo:core/Debug";
import Int "mo:core/Int";
import Int64 "mo:core/Int64";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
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

// What the ledger is sure to refuse is told before anything is read: another
// fee, a memo past 32 bytes, a time past the window or ahead of the clock. A
// time near either edge is left to the ledger.
do {
	let FEE = 100_000_000;
	let args : Types.BuyEngineArgs = {
		engine_id = "engine-1";
		amount = 1_000;
		from_subaccount = null;
		spender_subaccount = null;
		fee = null;
		memo = null;
		created_at_time = null;
	};
	let at = Int64.toNat64(T0);
	assert Purchases.foreseenRefusal(args, FEE, T0) == null;
	assert Purchases.foreseenRefusal({ args with fee = ?FEE; memo = ?Array.toBlob(Array.repeat<Nat8>(7, 32)); created_at_time = ?at }, FEE, T0) == null;
	assert Purchases.foreseenRefusal({ args with fee = ?(FEE + 1) }, FEE, T0) == ?#transfer_failed(#BadFee({ expected_fee = FEE }));
	assert Purchases.foreseenRefusal({ args with fee = ?0 }, FEE, T0) == ?#transfer_failed(#BadFee({ expected_fee = FEE }));
	switch (Purchases.foreseenRefusal({ args with memo = ?Array.toBlob(Array.repeat<Nat8>(7, 33)) }, FEE, T0)) {
		case (?#err(#BadRequest m)) assert Text.contains(m, #text "33 bytes");
		case _ assert false;
	};
	let day : Int64 = 86_400_000_000_000;
	let drift : Int64 = 120_000_000_000;
	// A day old, and a day and the drift: still the ledger's to judge.
	assert Purchases.foreseenRefusal({ args with created_at_time = ?at }, FEE, T0 + day + drift) == null;
	assert Purchases.foreseenRefusal({ args with created_at_time = ?at }, FEE, T0 + day + drift + 1) == ?#transfer_failed(#TooOld);
	assert Purchases.foreseenRefusal({ args with created_at_time = ?(at + Int64.toNat64(drift)) }, FEE, T0) == null;
	assert Purchases.foreseenRefusal({ args with created_at_time = ?(at + Int64.toNat64(drift) + 1) }, FEE, T0) == ?#transfer_failed(#CreatedInFuture({ ledger_time = at }));
};

// A caller whose purchases moved nothing ten times within the hour is
// refused until the oldest of them is an hour old; others are not, and an
// hour on it may buy again.
do {
	let store = Purchases.emptyRefusals();
	let minute : Int64 = 60_000_000_000;
	assert Purchases.refusedUntil(store, buyer, T0) == null;
	var i = 0;
	while (i < Purchases.MAX_REFUSALS) {
		assert Purchases.refusedUntil(store, buyer, T0 + Int.toInt64(i) * minute) == null;
		Purchases.noteRefusal(store, buyer, T0 + Int.toInt64(i) * minute, i % 2 == 0);
		i += 1;
	};
	let last = T0 + 9 * minute;
	assert Purchases.refusedUntil(store, buyer, last) == ?(T0 + Purchases.REFUSAL_WINDOW_NS);
	assert Purchases.refusedUntil(store, other, last) == null;
	// Only the last ten are kept, so one more moves the end on to the second.
	Purchases.noteRefusal(store, buyer, last, false);
	assert Purchases.recentRefusals(store, buyer, last).size() == Purchases.MAX_REFUSALS;
	assert Purchases.refusedUntil(store, buyer, last) == ?(T0 + minute + Purchases.REFUSAL_WINDOW_NS);
	// The oldest left the window: one more may be tried.
	assert Purchases.refusedUntil(store, buyer, T0 + minute + Purchases.REFUSAL_WINDOW_NS) == null;
	// All of them left it: the caller is forgotten.
	assert Purchases.refusedUntil(store, buyer, last + Purchases.REFUSAL_WINDOW_NS) == null;
	assert Map.get(store, Principal.compare, buyer) == null;
};

// The tick pass forgets the callers none of whose refusals is within the
// hour. Past MAX_CALLERS_KEPT, a new caller refused off its reads is not
// kept; one refused while it held a reservation always is.
do {
	let store = Purchases.emptyRefusals();
	Purchases.noteRefusal(store, buyer, T0, false);
	Purchases.noteRefusal(store, other, T0 + 10, true);
	Purchases.pruneRefusals(store, T0 + Purchases.REFUSAL_WINDOW_NS);
	assert Map.get(store, Principal.compare, buyer) == null;
	assert Map.get(store, Principal.compare, other) != null;
	Purchases.pruneRefusals(store, T0 + 10 + Purchases.REFUSAL_WINDOW_NS);
	assert Map.size(store) == 0;

	var n = 0;
	while (Map.size(store) < Purchases.MAX_CALLERS_KEPT) {
		Map.add(store, Principal.compare, Principal.fromBlob(Array.toBlob([Nat.toNat8(n % 256), Nat.toNat8(n / 256), 1])), [T0]);
		n += 1;
	};
	Purchases.noteRefusal(store, buyer, T0, false);
	assert Map.get(store, Principal.compare, buyer) == null;
	Purchases.noteRefusal(store, buyer, T0, true);
	assert Map.get(store, Principal.compare, buyer) != null;
	// Kept, its later refusals off its reads are counted too.
	Purchases.noteRefusal(store, buyer, T0 + 1, false);
	assert Purchases.recentRefusals(store, buyer, T0 + 1).size() == 2;
};

Debug.print("ENGINE CANISTER PURCHASES OK");
