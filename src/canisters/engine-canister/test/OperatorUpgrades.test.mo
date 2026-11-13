/// Pins which engines the operator roll-out upgrades, in what order, and
/// which wasm it upgrades from: none while it is off or halted; only live
/// engines with an operator and no install of it under way; not one known to
/// run the wasm in place, nor one tried in the last hour with an error or set
/// aside until later, its wait doubling with each failure; the
/// canaries first, and the others once every canary has run the wasm for the
/// soak; a few per pass. And when the operators set aside on a wasm make the
/// roll-out halt. Driven by the backend integration test
/// `engine_canister_operator_upgrades_rules_tests` through `moc -r`; not part
/// of the canister build.

import Array "mo:core/Array";
import Debug "mo:core/Debug";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";
import Text "mo:core/Text";

import OperatorUpgrades "../src/OperatorUpgrades";
import Operators "../src/Operators";
import Types "../src/Types";

let owner = Principal.fromText("2vxsx-fae");
let operatorA = Principal.fromText("rwlgt-iiaaa-aaaaa-aaaaa-cai");
let operatorB = Principal.fromText("rrkah-fqaaa-aaaaa-aaaaq-cai");
let old : Blob = "\01";
let target : Blob = "\02";

func engine(id : Types.EngineId, operator : ?Principal) : Types.Engine = {
	id;
	owner;
	subnet_id = ?owner;
	node_ids = [];
	created_at = 0;
	deleted_at = null;
	subscription_id = null;
	engine_operator_id = operator;
	all_in_one = null;
};

let creations = Map.empty<Types.EngineId, Operators.Creation>();
let checks = Map.empty<Types.EngineId, OperatorUpgrades.Check>();
let setAsides = Map.empty<Types.EngineId, OperatorUpgrades.SetAside>();

func found(id : Types.EngineId, operator : Principal, hash : Blob, upgradedAt : ?Types.Timestamp) {
	let check : OperatorUpgrades.Check = {
		operator;
		module_hash = ?hash;
		checked_at = 0;
		upgraded_at = upgradedAt;
		error = null;
	};
	Map.add(checks, Text.compare, id, check);
};

func failed(id : Types.EngineId, operator : Principal, at : Types.Timestamp) {
	let check : OperatorUpgrades.Check = {
		operator;
		module_hash = ?old;
		checked_at = at;
		upgraded_at = null;
		error = ?"no answer";
	};
	Map.add(checks, Text.compare, id, check);
};

let on : OperatorUpgrades.Rollout = {
	settings = { enabled = true; canaries = [] };
	halted = null;
	upgrade_from = [old];
};

// Live with an operator: a, b, c, d (d's operator is mid-install). Not
// upgradable: one deleted, one with no operator.
let engines : [Types.Engine] = [
	engine("a", ?operatorA),
	engine("b", ?operatorA),
	engine("c", ?operatorA),
	{ engine("deleted", ?operatorA) with deleted_at = ?(1 : Types.Timestamp) },
	engine("d", ?operatorA),
	engine("none", null)
];
Map.add(creations, Text.compare, "d", { canister_id = operatorA; platform_admin = owner });

func noWaiver(_ : Types.EngineId) : Bool = false;

func select(rollout : OperatorUpgrades.Rollout, now : Types.Timestamp) : [Types.EngineId] {
	OperatorUpgrades.select(engines, creations, checks, setAsides, noWaiver, rollout, target, now);
};

// Nothing while off or halted.
assert select({ on with settings = { enabled = false; canaries = [] } }, 0) == [];
assert select({ on with halted = ?"install failed" }, 0) == [];

// Every upgradable engine not known to run the wasm in place.
assert select(on, 0) == ["a", "b", "c"];
assert OperatorUpgrades.pending(engines, creations, checks, target) == ["a", "b", "c"];

// One found on it is done; one found on another wasm, or whose operator
// changed since it was found on it, is not.
found("a", operatorA, target, null);
found("b", operatorA, old, null);
found("c", operatorB, target, null);
assert select(on, 0) == ["b", "c"];
assert OperatorUpgrades.pending(engines, creations, checks, target) == ["b", "c"];

// A try that ended in an error waits an hour; one on the wasm with an error
// (left stopped) is not done.
failed("b", operatorA, 10);
assert select(on, 10 + OperatorUpgrades.RETRY_NS - 1) == ["c"];
assert select(on, 10 + OperatorUpgrades.RETRY_NS) == ["b", "c"];
// ...unless it is waived (`retryNow`), which keeps its check.
assert OperatorUpgrades.select(engines, creations, checks, setAsides, func(id) = id == "b", on, target, 10) == ["b", "c"];
let leftStopped : OperatorUpgrades.Check = {
	operator = operatorA;
	module_hash = ?target;
	checked_at = 0;
	upgraded_at = ?0;
	error = ?"left stopped";
};
Map.add(checks, Text.compare, "a", leftStopped);
assert OperatorUpgrades.pending(engines, creations, checks, target) == ["a", "b", "c"];
found("a", operatorA, target, null);

// Canaries go first; the others wait until every canary runs the wasm.
let canaryC = { on with settings = { enabled = true; canaries = ["c"] } };
Map.remove(checks, Text.compare, "b");
assert select(canaryC, 0) == ["c"];

// ...and, upgraded by this canister, has for the soak.
found("c", operatorA, target, ?100);
assert select(canaryC, 100 + OperatorUpgrades.CANARY_SOAK_NS - 1) == [];
assert select(canaryC, 100 + OperatorUpgrades.CANARY_SOAK_NS) == ["b"];

// A canary found on it, not put there, needs no soak.
found("c", operatorA, target, null);
assert select(canaryC, 0) == ["b"];

// A canary whose try failed holds the others back.
failed("c", operatorA, 0);
assert select(canaryC, 0) == [];

// A canary that is deleted, has no operator or is unknown holds nothing back.
Map.remove(checks, Text.compare, "c");
assert select({ on with settings = { enabled = true; canaries = ["deleted", "none", "gone"] } }, 0) == ["b", "c"];

// Every operator in one pass, canaries first.
let many = Array.tabulate<Types.Engine>(12, func(i) = engine("e" # Nat.toText(i + 10), ?operatorA));
func pick(canaries : [Types.EngineId]) : [Types.EngineId] {
	OperatorUpgrades.select(many, creations, checks, setAsides, noWaiver, { on with settings = { enabled = true; canaries } }, target, 0);
};
assert pick([]) == Array.tabulate<Types.EngineId>(12, func(i) = "e" # Nat.toText(i + 10));
assert pick(["e15", "e20"]) == ["e15", "e20"];

// A failed upgrade sets the operator aside: tried again an hour later, then
// after a wait that doubles with each failure in a row, a day at most.
assert OperatorUpgrades.backoff(1) == OperatorUpgrades.RETRY_NS;
assert OperatorUpgrades.backoff(2) == 2 * OperatorUpgrades.RETRY_NS;
assert OperatorUpgrades.backoff(3) == 4 * OperatorUpgrades.RETRY_NS;
assert OperatorUpgrades.backoff(10) == OperatorUpgrades.MAX_SET_ASIDE_NS;
assert OperatorUpgrades.backoff(1_000) == OperatorUpgrades.MAX_SET_ASIDE_NS;

assert select(on, 0) == ["b", "c"];
let first = OperatorUpgrades.setAside(setAsides, "b", operatorA, target, "install refused", 0);
assert first.failures == 1 and first.counted and first.retry_at == OperatorUpgrades.RETRY_NS;
let second = OperatorUpgrades.setAside(setAsides, "b", operatorA, target, "install refused again", 5);
assert second.failures == 2 and second.counted and second.error == "install refused again";
assert second.failed_at == 5 and second.retry_at == 5 + 2 * OperatorUpgrades.RETRY_NS;

// The pass goes on to the others, and takes it up again from `retry_at`...
assert select(on, 5 + 2 * OperatorUpgrades.RETRY_NS - 1) == ["c"];
assert select(on, 5 + 2 * OperatorUpgrades.RETRY_NS) == ["b", "c"];
// ...or at once when waived.
assert OperatorUpgrades.select(engines, creations, checks, setAsides, func(id) = id == "b", on, target, 5) == ["b", "c"];
// Set aside on another wasm, or with another operator, it is due.
assert OperatorUpgrades.select(engines, creations, checks, setAsides, noWaiver, on, old, 5) == ["a", "b", "c"];
ignore OperatorUpgrades.setAside(setAsides, "c", operatorB, target, "install refused", 5);
assert select(on, 5) == ["c"];
// A failure with another operator or on another wasm counts from one again.
assert OperatorUpgrades.setAside(setAsides, "c", operatorA, target, "install refused", 5).failures == 1;
assert OperatorUpgrades.setAside(setAsides, "b", operatorA, old, "install refused", 5).failures == 1;
Map.clear(setAsides);

// The roll-out halts once the operators of [HALT_OWNERS] engine owners are
// set aside on one wasm: one owner's operators, however many, are not
// enough. Only live engines with the operator set aside count, and not an
// operator excused by turning the roll-out on again.
let ownerX = Principal.fromText("ryjl3-tyaaa-aaaaa-aaaba-cai");
let ownerY = Principal.fromText("r7inp-6aaaa-aaaaa-aaabq-cai");
let ownerZ = Principal.fromText("aaaaa-aa");
let tenants : [Types.Engine] = [
	{ engine("t1", ?operatorA) with owner = ownerX },
	{ engine("t2", ?operatorA) with owner = ownerX },
	{ engine("t3", ?operatorA) with owner = ownerY },
	{ engine("t4", ?operatorA) with owner = ownerZ },
	{ engine("t5", ?operatorA) with deleted_at = ?(1 : Types.Timestamp) }
];
func tenant(id : Types.EngineId) : ?Types.Engine = Array.find<Types.Engine>(tenants, func(e) = e.id == id);
let tally = Map.empty<Types.EngineId, OperatorUpgrades.SetAside>();
func owners() : Nat = OperatorUpgrades.failingOwners(tally, tenant, target);
assert OperatorUpgrades.HALT_OWNERS == 3;
ignore OperatorUpgrades.setAside(tally, "t1", operatorA, target, "refused", 0);
ignore OperatorUpgrades.setAside(tally, "t2", operatorA, target, "refused", 0);
assert owners() == 1;
ignore OperatorUpgrades.setAside(tally, "t5", operatorA, target, "refused", 0);
ignore OperatorUpgrades.setAside(tally, "t3", operatorB, target, "refused", 0);
ignore OperatorUpgrades.setAside(tally, "t4", operatorA, old, "refused", 0);
ignore OperatorUpgrades.setAside(tally, "gone", operatorA, target, "refused", 0);
assert owners() == 1;
ignore OperatorUpgrades.setAside(tally, "t3", operatorA, target, "refused", 0);
assert owners() == 2;
ignore OperatorUpgrades.setAside(tally, "t4", operatorA, target, "refused", 0);
assert owners() == OperatorUpgrades.HALT_OWNERS;
assert OperatorUpgrades.haltOwners(tally, tenant, target, ?target) == ?OperatorUpgrades.HALT_OWNERS;
// Not once another wasm replaced the one they failed on: those upgrades were
// under way at the upload, and say nothing of the wasm rolling out now.
assert OperatorUpgrades.haltOwners(tally, tenant, target, ?old) == null;
assert OperatorUpgrades.haltOwners(tally, tenant, target, null) == null;
let ?t4 = Map.get(tally, Text.compare, "t4") else Runtime.trap("t4 set aside");
Map.add(tally, Text.compare, "t4", { t4 with counted = false });
let again = OperatorUpgrades.setAside(tally, "t4", operatorA, target, "refused", 1);
assert again.failures == 2 and not again.counted;
assert owners() == 2;

// An upload adds the wasm it replaces to what the roll-out upgrades from,
// once, keeping the latest.
let empty : OperatorUpgrades.Rollout = { on with upgrade_from = [] };
assert OperatorUpgrades.replaced(empty, old).upgrade_from == [old];
assert OperatorUpgrades.replaced(OperatorUpgrades.replaced(empty, old), old).upgrade_from == [old];
// A hash replaced again moves to the end, as the latest, not the next to drop.
assert OperatorUpgrades.replaced({ empty with upgrade_from = [old, target] }, old).upgrade_from == [target, old];
var rollout = empty;
var n = 0;
while (n < OperatorUpgrades.MAX_UPGRADE_FROM + 2) {
	rollout := OperatorUpgrades.replaced(rollout, Text.encodeUtf8(Nat.toText(n)));
	n += 1;
};
assert rollout.upgrade_from.size() == OperatorUpgrades.MAX_UPGRADE_FROM;
assert rollout.upgrade_from[0] == Text.encodeUtf8("2");
assert rollout.upgrade_from[OperatorUpgrades.MAX_UPGRADE_FROM - 1] == Text.encodeUtf8(Nat.toText(OperatorUpgrades.MAX_UPGRADE_FROM + 1));

Debug.print("ENGINE CANISTER OPERATOR UPGRADES OK");
