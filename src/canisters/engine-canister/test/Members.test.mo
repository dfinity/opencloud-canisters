/// Pins the member cache (`Members.mo`): only the engine's registered operator
/// reports its members, a report replaces the last one whole and is capped at
/// the operator's own caps, and `listMyEngines` answers each principal the
/// engines it owns and those a live report from the engine's current operator
/// names it on, and `unreported` the engines no report answers for. An engine
/// deleted takes its entry with it (`Engines.Service`).
/// Driven by the backend integration test `engine_canister_members_rules_tests`
/// through `moc -r`; not part of the canister build.

import Array "mo:core/Array";
import Blob "mo:core/Blob";
import Debug "mo:core/Debug";
import Iter "mo:core/Iter";
import List "mo:core/List";
import Map "mo:core/Map";
import Nat8 "mo:core/Nat8";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";
import Text "mo:core/Text";

import Acl "../src/Acl";
import Engines "../src/Engines";
import Members "../src/Members";
import Metadata "../src/Metadata";
import NameSlugIndex "../src/NameSlugIndex";
import Types "../src/Types";

func principal(n : Nat8) : Principal = Principal.fromBlob(Blob.fromArray(Array.tabulate<Nat8>(29, func(_) = n)));

let owner = principal(1);
let admin = principal(2);
let developer = principal(3);
let newcomer = principal(4);
let stranger = principal(5);
let platformAdmin = principal(6);
let operator = principal(7);
let otherOperator = principal(8);
let anonymous = Principal.fromText("2vxsx-fae");

func engine(id : Types.EngineId, by : ?Principal, deleted : Bool) : Types.Engine = {
	id;
	owner;
	subnet_id = null;
	node_ids = [];
	created_at = 0;
	deleted_at = if (deleted) ?1 else null;
	subscription_id = null;
	engine_operator_id = by;
	all_in_one = null;
};

func ids(listed : [Types.MyEngine]) : [Types.EngineId] = Array.map<Types.MyEngine, Types.EngineId>(listed, func(e) = e.engine_id);

func refused(result : Types.Result<()>) : Types.EngineError {
	switch (result) {
		case (#err e) e;
		case (#ok()) Runtime.trap("expected a refusal");
	};
};

// --- who may report ---------------------------------------------------------

do {
	let store = Members.empty();
	let members = Members.Service(store);
	let live = engine("e1", ?operator, false);

	// An unknown engine, and every caller but its operator: its owner, a
	// platform admin, a member, another engine's operator.
	assert refused(members.report(operator, null, [admin])) == #NotFound;
	assert refused(members.report(owner, ?live, [admin])) == #Unauthorized;
	assert refused(members.report(platformAdmin, ?live, [admin])) == #Unauthorized;
	assert refused(members.report(admin, ?live, [admin])) == #Unauthorized;
	assert refused(members.report(otherOperator, ?live, [admin])) == #Unauthorized;
	assert refused(members.report(anonymous, ?live, [admin])) == #Unauthorized;
	// An engine with no operator yet has nobody to report for it.
	assert refused(members.report(operator, ?engine("e1", null, false), [admin])) == #Unauthorized;
	// A deleted engine's members went with it.
	switch (members.report(operator, ?engine("e1", ?operator, true), [admin])) {
		case (#err(#BadRequest _)) ();
		case _ assert false;
	};
	assert members.size() == 0;
	assert Map.size(store.engines) == 0;

	assert members.report(operator, ?live, [owner, admin]) == #ok(());
	assert members.get("e1") == ?{ operator; members = [owner, admin] };
};

// --- a report replaces the last one, whole ----------------------------------

do {
	let store = Members.empty();
	let members = Members.Service(store);
	let live = engine("e1", ?operator, false);
	let lookup = func(id : Types.EngineId) : ?Types.Engine = if (id == "e1") ?live else null;

	assert members.report(operator, ?live, [owner, admin, developer]) == #ok(());
	assert ids(members.mine(developer, [], lookup)) == ["e1"];

	// The developer was removed and a newcomer added: the next report says so,
	// with no delta to lose.
	assert members.report(operator, ?live, [owner, admin, newcomer]) == #ok(());
	assert ids(members.mine(developer, [], lookup)) == [];
	assert ids(members.mine(newcomer, [], lookup)) == ["e1"];
	assert ids(members.mine(admin, [], lookup)) == ["e1"];
	// Nobody is left indexed for an engine they left.
	assert not Map.containsKey(store.engines, Principal.compare, developer);

	// The same report twice is the same entry.
	assert members.report(operator, ?live, [owner, admin, newcomer]) == #ok(());
	assert members.size() == 1;

	// Each member once, the anonymous principal never: it would be every
	// caller that signs nothing.
	assert members.report(operator, ?live, [admin, admin, anonymous]) == #ok(());
	switch (members.get("e1")) {
		case (?{ members = named }) assert named == [admin];
		case null assert false;
	};
	assert not Map.containsKey(store.engines, Principal.compare, anonymous);

	// An empty report empties the entry.
	assert members.report(operator, ?live, []) == #ok(());
	assert ids(members.mine(admin, [], lookup)) == [];
	assert Map.size(store.engines) == 0;
};

// --- at most the operator's caps --------------------------------------------

do {
	let store = Members.empty();
	let members = Members.Service(store);
	let live = engine("e1", ?operator, false);
	let roster = func(n : Nat) : [Principal] = Array.tabulate<Principal>(n, func(i) = principal(Nat8.fromNat(10 + i)));

	assert Members.MAX_MEMBERS == 1 + 25 + 50 + 1;
	assert members.report(operator, ?live, roster(Members.MAX_MEMBERS)) == #ok(());
	switch (members.get("e1")) {
		case (?{ members = named }) assert named.size() == Members.MAX_MEMBERS;
		case null assert false;
	};
	// One more is refused, and the entry it would have replaced stands.
	switch (members.report(operator, ?live, roster(Members.MAX_MEMBERS + 1))) {
		case (#err(#BadRequest _)) ();
		case _ assert false;
	};
	switch (members.get("e1")) {
		case (?{ members = named }) assert named.size() == Members.MAX_MEMBERS;
		case null assert false;
	};
};

// --- what each caller is listed ---------------------------------------------

do {
	let store = Members.empty();
	let members = Members.Service(store);
	let records = Map.empty<Types.EngineId, Types.Engine>();
	let put = func(e : Types.Engine) = Map.add(records, Text.compare, e.id, e);
	let lookup = func(id : Types.EngineId) : ?Types.Engine = Map.get(records, Text.compare, id);
	// As `Engines.Service.byOwner` reads the records: live engines only.
	let ownedBy = func(p : Principal) : [Types.Engine] {
		let out = List.empty<Types.Engine>();
		for (e in Map.values(records)) {
			if (Principal.equal(e.owner, p) and e.deleted_at == null) List.add(out, e);
		};
		List.toArray(out);
	};

	put(engine("e1", ?operator, false));
	put(engine("e2", ?otherOperator, false));
	put(engine("e3", null, false));

	// An owner is listed every engine it owns before any operator reports,
	// one with no operator yet included.
	assert members.mine(owner, ownedBy(owner), lookup) == [
		{ engine_id = "e1"; engine_operator_id = ?operator },
		{ engine_id = "e2"; engine_operator_id = ?otherOperator },
		{ engine_id = "e3"; engine_operator_id = null }
	];
	// Nobody else is, before a report.
	assert members.mine(admin, ownedBy(admin), lookup) == [];

	assert members.report(operator, lookup("e1"), [owner, admin]) == #ok(());
	assert members.report(otherOperator, lookup("e2"), [admin, developer]) == #ok(());

	// A member is listed the engines whose report names it, each with its
	// operator; the owner, reported too, once.
	assert members.mine(admin, ownedBy(admin), lookup) == [
		{ engine_id = "e1"; engine_operator_id = ?operator },
		{ engine_id = "e2"; engine_operator_id = ?otherOperator }
	];
	assert ids(members.mine(developer, ownedBy(developer), lookup)) == ["e2"];
	assert ids(members.mine(owner, ownedBy(owner), lookup)) == ["e1", "e2", "e3"];
	// Never another principal's engines, and nothing to the anonymous one.
	assert members.mine(stranger, ownedBy(stranger), lookup) == [];
	assert members.mine(anonymous, ownedBy(owner), lookup) == [];

	// A report counts only while its operator is still the engine's: an
	// engine given another operator lists nobody off the old one's report
	// until the new one reports.
	put(engine("e2", ?operator, false));
	assert ids(members.mine(developer, ownedBy(developer), lookup)) == [];
	assert members.report(operator, lookup("e2"), [developer]) == #ok(());
	assert ids(members.mine(developer, ownedBy(developer), lookup)) == ["e2"];

	// A deleted engine is listed to nobody, its owner included, even off an
	// entry still standing.
	put(engine("e1", ?operator, true));
	assert ids(members.mine(admin, ownedBy(admin), lookup)) == [];
	assert ids(members.mine(owner, ownedBy(owner), lookup)) == ["e2", "e3"];
	// An engine gone from the records likewise.
	Map.remove(records, Text.compare, "e2");
	assert ids(members.mine(developer, ownedBy(developer), lookup)) == [];
};

// --- who is a member --------------------------------------------------------

do {
	let store = Members.empty();
	let members = Members.Service(store);
	let live = engine("e1", ?operator, false);

	// Nobody before a report.
	assert not members.isMember(admin, live);

	assert members.report(operator, ?live, [admin]) == #ok(());
	assert members.isMember(admin, live);
	assert not members.isMember(developer, live);
	assert not members.isMember(anonymous, live);
	// Only on the engine the report is for.
	assert not members.isMember(admin, engine("e2", ?operator, false));
	// Only while the reporting operator is still the engine's.
	assert not members.isMember(admin, engine("e1", ?otherOperator, false));
	assert not members.isMember(admin, engine("e1", null, false));

	// A later report that leaves the member out.
	assert members.report(operator, ?live, [developer]) == #ok(());
	assert not members.isMember(admin, live);
	assert members.isMember(developer, live);
};

// --- the engines no report answers for --------------------------------------

do {
	let store = Members.empty();
	let members = Members.Service(store);
	let records = Map.empty<Types.EngineId, Types.Engine>();
	let put = func(e : Types.Engine) = Map.add(records, Text.compare, e.id, e);
	let unreported = func() : [Types.UnreportedEngine] = members.unreported(Iter.toArray(Map.values(records)));

	put(engine("e1", ?operator, false));
	put(engine("e2", ?otherOperator, false));
	put(engine("e3", null, false));
	put(engine("e4", ?operator, true));

	// Before any report, every live engine with an operator, with it, in the
	// order given; neither one with no operator nor a deleted one.
	assert unreported() == [
		{ engine_id = "e1"; engine_operator_id = operator },
		{ engine_id = "e2"; engine_operator_id = otherOperator }
	];

	// An engine whose operator reported is answered for, even by an empty
	// report: nobody is on it but whom its operator says.
	assert members.report(operator, Map.get(records, Text.compare, "e1"), []) == #ok(());
	assert unreported() == [{ engine_id = "e2"; engine_operator_id = otherOperator }];
	assert members.report(otherOperator, Map.get(records, Text.compare, "e2"), [admin]) == #ok(());
	assert unreported() == [];

	// A report from an engine's former operator answers for nothing.
	put(engine("e2", ?operator, false));
	assert unreported() == [{ engine_id = "e2"; engine_operator_id = operator }];
};

// --- an entry goes with its engine ------------------------------------------

do {
	let store = Members.empty();
	let members = Members.Service(store);
	let engines = Engines.Service(
		Map.empty<Types.EngineId, Types.Engine>(),
		Acl.Service(Map.empty<Types.EngineId, Acl.EngineAcl>()),
		Metadata.Service(Map.empty<Types.EngineId, Types.Metadata>()),
		NameSlugIndex.Service(Map.empty<NameSlugIndex.Key, Types.EngineId>()),
		members
	);
	let seed = func(e : Types.Engine) = switch (engines.backfill({ engine = e; metadata = { name = e.id; slug = e.id }; admins = [] })) {
		case (#ok()) ();
		case (#err e) Runtime.trap("seed refused: " # debug_show (e));
	};
	for (id in ["e1", "e2", "e3"].vals()) {
		seed(engine(id, ?operator, false));
		assert members.report(operator, engines.get(id), [admin]) == #ok(());
	};
	assert members.size() == 3;

	// A soft delete, which every subscription that ends makes.
	switch (engines.softDelete("e1")) {
		case (#ok _) ();
		case (#err e) Runtime.trap("softDelete refused: " # debug_show (e));
	};
	assert members.get("e1") == null;
	// A hard delete.
	engines.hardDelete("e2");
	assert members.get("e2") == null;
	// A backfill that writes the engine deleted.
	seed(engine("e3", ?operator, true));
	assert members.get("e3") == null;
	assert members.size() == 0;
	assert Map.size(store.engines) == 0;

	// Dropping twice is a no-op.
	members.drop("e1");
	members.drop("never-reported");
	assert members.size() == 0;

	// An entry goes with its operator too: so `size` counts only the engines
	// whose current operator reports.
	for (id in ["e4", "e5"].vals()) {
		seed(engine(id, ?operator, false));
		assert members.report(operator, engines.get(id), [admin]) == #ok(());
	};
	// The same operator recorded again, or backfilled again, keeps it.
	switch (engines.setEngineOperator("e4", operator)) {
		case (#ok _) ();
		case (#err e) Runtime.trap("setEngineOperator refused: " # debug_show (e));
	};
	seed(engine("e5", ?operator, false));
	assert members.size() == 2;
	// Another operator drops it, recorded or backfilled.
	switch (engines.setEngineOperator("e4", otherOperator)) {
		case (#ok _) ();
		case (#err e) Runtime.trap("setEngineOperator refused: " # debug_show (e));
	};
	assert members.get("e4") == null;
	seed(engine("e5", null, false));
	assert members.get("e5") == null;
	assert members.size() == 0;
	assert Map.size(store.engines) == 0;
};

Debug.print("ENGINE CANISTER MEMBERS OK");
