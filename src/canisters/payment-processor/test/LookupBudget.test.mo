/// Pins how the minute's promotion-code lookups are shared: a payer past
/// their share leaves the rest of the minute to every other payer, an engine's
/// share holds across its managers, the processor's ceiling holds over all of
/// them, and the counts start again each minute and never outgrow the
/// ceiling. Driven by `payment_processor_rules_lookup_budget` through `moc -r`.

import Debug "mo:core/Debug";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import Text "mo:core/Text";

import LookupBudget "../src/LookupBudget";

let MINUTE = LookupBudget.MINUTE_NANOS;
let t0 : Int = 1_000 * MINUTE;

func payer(n : Nat) : Principal = Principal.fromBlob(Text.encodeUtf8("payer-" # Nat.toText(n)));

let alice = payer(1_001);
let bob = payer(1_002);
let carol = payer(1_003);

// The processor's ceiling is what it was, and twelve payers with an engine
// each fill it, where one could.
assert LookupBudget.PER_MINUTE == 60;
assert LookupBudget.PER_CALLER_PER_MINUTE == 5;
assert LookupBudget.PER_MINUTE / LookupBudget.PER_CALLER_PER_MINUTE == 12;

// A payer past their share is refused; another payer, on another engine,
// still looks codes up.
do {
	let b = LookupBudget.Budget(LookupBudget.PER_MINUTE, LookupBudget.PER_CALLER_PER_MINUTE);
	for (i in Nat.range(0, 5)) assert b.admit({ caller = alice; engine_id = "engine-a" }, t0 + i);
	assert not b.admit({ caller = alice; engine_id = "engine-a" }, t0 + 5);
	for (i in Nat.range(0, 100)) assert not b.admit({ caller = alice; engine_id = "engine-a" }, t0 + 6 + i);
	assert b.admit({ caller = bob; engine_id = "engine-b" }, t0 + 200);
	// Their other engines do not give them more.
	assert not b.admit({ caller = alice; engine_id = "engine-c" }, t0 + 201);
};

// An engine's share holds however many of its managers type codes; the
// managers still look up codes for engines of their own.
do {
	let b = LookupBudget.Budget(LookupBudget.PER_MINUTE, LookupBudget.PER_CALLER_PER_MINUTE);
	for (i in Nat.range(0, 5)) assert b.admit({ caller = payer(i); engine_id = "engine-a" }, t0);
	assert not b.admit({ caller = payer(5); engine_id = "engine-a" }, t0);
	assert b.admit({ caller = payer(5); engine_id = "engine-b" }, t0);
	assert b.admit({ caller = carol; engine_id = "engine-c" }, t0);
};

// The ceiling holds over every payer and engine together.
do {
	let b = LookupBudget.Budget(LookupBudget.PER_MINUTE, LookupBudget.PER_CALLER_PER_MINUTE);
	for (i in Nat.range(0, 12)) {
		for (_ in Nat.range(0, 5)) assert b.admit({ caller = payer(i); engine_id = "engine-" # Nat.toText(i) }, t0);
	};
	assert not b.admit({ caller = payer(12); engine_id = "engine-12" }, t0);
	assert b.tracked() == (12, 12);
};

// The counts start again at the next whole minute, and a refusal counts for
// nothing.
do {
	let b = LookupBudget.Budget(LookupBudget.PER_MINUTE, LookupBudget.PER_CALLER_PER_MINUTE);
	for (_ in Nat.range(0, 5)) assert b.admit({ caller = alice; engine_id = "engine-a" }, t0 + MINUTE - 1);
	assert not b.admit({ caller = alice; engine_id = "engine-a" }, t0 + MINUTE - 1);
	assert b.admit({ caller = alice; engine_id = "engine-a" }, t0 + MINUTE);
	assert b.tracked() == (1, 1);
};

// Many payers over many minutes: what is kept is the current minute's only,
// never more than the ceiling's worth of payers and engines.
do {
	let b = LookupBudget.Budget(LookupBudget.PER_MINUTE, LookupBudget.PER_CALLER_PER_MINUTE);
	for (minute in Nat.range(0, 10)) {
		for (i in Nat.range(0, 1_000)) ignore b.admit({ caller = payer(minute * 1_000 + i); engine_id = Nat.toText(minute * 1_000 + i) }, t0 + minute * MINUTE);
		let (callers, engines) = b.tracked();
		assert callers == LookupBudget.PER_MINUTE and engines == LookupBudget.PER_MINUTE;
	};
};

Debug.print("PAYMENT PROCESSOR LOOKUP BUDGET OK");
