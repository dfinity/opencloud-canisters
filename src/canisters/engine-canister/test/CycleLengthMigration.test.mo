/// Runs `20261007_000000_CycleLength` on synthetic cycles in the shape every
/// environment stores and traps on the first mismatch. Driven by the backend
/// integration test `engine_canister_migration_tests` through `moc -r`; not
/// part of the canister build.
///
/// What it pins: an open cycle longer or shorter than 30 days ends 30 days
/// after it started; one whose clock is past that day ends at its next
/// check; a 30-day open cycle and a closed one are left as they are; nothing
/// else on a cycle changes, and the open-cycle index comes through as it was.

import Debug "mo:core/Debug";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Order "mo:core/Order";
import Principal "mo:core/Principal";

import Migration "../src/migrations/20261007_000000_CycleLength";

let DAY : Int64 = 86_400_000_000_000;
let start : Int64 = 1_790_000_000_000_000_000;
let provider = Principal.fromText("aaaaa-aa");

let line : Migration.V1BilledNode = {
	node = {
		node_id = provider;
		provider;
		node_type = #type4_1;
		dc = ?"ge1";
		price = { net_cycles = 80; gross_cycles = 100 };
	};
	days = 16;
	net = 1_280;
	gross = 1_600;
	joined_at = start;
	left_at = null;
	guaranteed_until = start;
	guaranteed_days_left = 0;
};

func cycle(id : Nat, number : Nat, days : Int64, checked : Int64, closed : ?Int64) : Migration.V1BillingCycle = {
	subscription_id = id;
	cycle_number = number;
	started_at = start;
	ends_at = start + days * DAY;
	next_check_at = start + checked * DAY;
	closed_at = closed;
	nodes = [line];
	total_gross = 0;
	total_net = 0;
	fee_share = 0;
};

func compareKey(a : Migration.V1Key, b : Migration.V1Key) : Order.Order {
	switch (Nat.compare(a.0, b.0)) {
		case (#equal) Nat.compare(a.1, b.1);
		case other other;
	};
};

let cycles = Map.empty<Migration.V1Key, Migration.V1BillingCycle>();
let open = Map.empty<Nat, Nat>();
// An adopted cycle 0 to a period end 172 days out, at day 16.
Map.add(cycles, compareKey, (67, 0), cycle(67, 0, 172, 16, null));
Map.add(open, Nat.compare, 67, 0);
// One to a period end 18 days out, at day 16.
Map.add(cycles, compareKey, (74, 0), cycle(74, 0, 18, 16, null));
Map.add(open, Nat.compare, 74, 0);
// A 30-day cycle, as every cycle opened since runs.
Map.add(cycles, compareKey, (5, 2), cycle(5, 2, 30, 9, null));
Map.add(open, Nat.compare, 5, 2);
// A long one whose clock is already past day 30.
Map.add(cycles, compareKey, (9, 0), cycle(9, 0, 60, 41, null));
Map.add(open, Nat.compare, 9, 0);
// A closed 18-day cycle, history: untouched.
Map.add(cycles, compareKey, (74, 1), cycle(74, 1, 18, 18, ?(start + 18 * DAY)));

let out = Migration.migration({
	var billingCycles = cycles;
	var openBillingCycles = open;
});

func endsAt(key : Migration.V1Key) : Int64 {
	switch (Map.get(out.billingCycles, compareKey, key)) {
		case (?c) {
			// Nothing but the end moves.
			assert c.started_at == start and c.nodes.size() == 1 and c.nodes[0].gross == 1_600;
			assert c.subscription_id == key.0 and c.cycle_number == key.1;
			c.ends_at;
		};
		case null { assert false; 0 };
	};
};

assert endsAt((67, 0)) == start + 30 * DAY;
assert endsAt((74, 0)) == start + 30 * DAY;
assert endsAt((5, 2)) == start + 30 * DAY;
assert endsAt((9, 0)) == start + 41 * DAY;
assert endsAt((74, 1)) == start + 18 * DAY;
assert Map.size(out.billingCycles) == 5;
assert Map.size(out.openBillingCycles) == 4;
assert Map.get(out.openBillingCycles, Nat.compare, 74) == ?0;

Debug.print("CYCLE LENGTH MIGRATION OK");
