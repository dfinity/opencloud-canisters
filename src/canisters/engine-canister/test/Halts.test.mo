/// Pins the halt line (`Halts.mo`): where it falls, what it asks of a billed
/// engine, and which lines may be drawn. One line serves both ways: a running
/// engine is halted from the instant its drain is the line's days away, and a
/// halted one runs again once the drain is past them — or as soon as it has no
/// line. Driven by the backend integration test
/// `engine_canister_halts_rules_tests` through `moc -r`; not part of the
/// canister build.

import Debug "mo:core/Debug";
import Map "mo:core/Map";

import Billing "../src/Billing";
import Halts "../src/Halts";

let day = Billing.DAY_NS;
let drains : Int64 = 100 * day;
let line = ?3;

// The line falls its days before the drain; nothing falls without a line or
// a drain.
assert Halts.haltsAt(line, ?drains) == ?(97 * day);
assert Halts.haltsAt(null, ?drains) == null;
assert Halts.haltsAt(line, null) == null;

// A running engine: halted from the line's instant on, not a moment before.
assert Halts.step(#Active, line, ?drains, 97 * day - 1, false) == null;
assert Halts.step(#Active, line, ?drains, 97 * day, false) == ?#halt;
assert Halts.step(#Active, line, ?drains, 99 * day, false) == ?#halt;
// With no line, or nothing to drain, it is never halted.
assert Halts.step(#Active, null, ?drains, 99 * day, false) == null;
assert Halts.step(#Active, line, null, 99 * day, false) == null;

// A halted engine: held inside its line, run again outside it, and run again
// at once with no line or nothing to drain.
assert Halts.step(#Frozen, line, ?drains, 97 * day, false) == null;
assert Halts.step(#Frozen, line, ?drains, 97 * day - 1, false) == ?#resume;
assert Halts.step(#Frozen, null, ?drains, 99 * day, false) == ?#resume;
assert Halts.step(#Frozen, line, null, 99 * day, false) == ?#resume;

// A payment out of the account still unresolved may be counted twice in the
// balance: it halts nothing, and still lets a halted engine run again.
assert Halts.step(#Active, line, ?drains, 99 * day, true) == null;
assert Halts.step(#Frozen, line, ?drains, 97 * day - 1, true) == ?#resume;
assert Halts.step(#Frozen, null, ?drains, 99 * day, true) == ?#resume;

// No other state is moved by a line.
assert Halts.step(#Pending, line, ?drains, 99 * day, false) == null;
assert Halts.step(#Canceling, line, ?drains, 99 * day, false) == null;

// A line is one to thirty whole days; `null` rubs it out.
do {
	let halts = Halts.Service(Map.empty());
	switch (halts.set("e", ?0)) { case (#err(#BadRequest _)) (); case _ assert false };
	switch (halts.set("e", ?31)) { case (#err(#BadRequest _)) (); case _ assert false };
	assert halts.get("e") == null;
	assert halts.set("e", ?30) == #ok(());
	assert halts.get("e") == ?30;
	assert halts.set("e", ?1) == #ok(());
	assert halts.get("e") == ?1;
	assert halts.set("e", null) == #ok(());
	assert halts.get("e") == null;
	halts.drop("e");
	assert halts.get("e") == null;
};

Debug.print("HALTS RULES OK");
