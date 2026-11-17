/// Pins the shape of an engine id a user may bring when reserving an engine
/// themselves: `engine-` and a lowercase, hyphenated v4 UUID, what the
/// console mints; `page`, which `listEngineViews` walks the engines with;
/// and `hasBuilt`, the owners `quoteEngine` does not hold to what all users
/// reserve together.
/// Driven by `engine_canister_engines_rules_tests` through `moc -r`.

import Array "mo:core/Array";
import Debug "mo:core/Debug";
import Map "mo:core/Map";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";
import Text "mo:core/Text";

import Acl "../src/Acl";
import Engines "../src/Engines";
import Members "../src/Members";
import Metadata "../src/Metadata";
import NameSlugIndex "../src/NameSlugIndex";
import Types "../src/Types";

assert Engines.isUserMintedId("engine-123e4567-e89b-42d3-a456-426614174000");
assert Engines.isUserMintedId("engine-00000000-0000-4000-8000-000000000000");
assert not Engines.isUserMintedId("engine-123e4567-e89b-12d3-a456-426614174000"); // not v4
assert not Engines.isUserMintedId("engine-123e4567-e89b-42d3-c456-426614174000"); // bad variant
assert not Engines.isUserMintedId("engine-123E4567-E89B-42D3-A456-426614174000"); // uppercase
assert not Engines.isUserMintedId("123e4567-e89b-42d3-a456-426614174000");
assert not Engines.isUserMintedId("engine-123e4567-e89b-42d3-a456-42661417400");
assert not Engines.isUserMintedId("engine-123e4567-e89b-42d3-a456-4266141740000");
assert not Engines.isUserMintedId("engine-123e4567e89b-42d3-a456-426614174000x");
assert not Engines.isUserMintedId("my-engine");
assert not Engines.isUserMintedId("");

// --- `page`: the engines not deleted that `keep` passes, in id order ------

let owner = Principal.fromText("2vxsx-fae");

let engines = Engines.Service(
	Map.empty<Types.EngineId, Types.Engine>(),
	Acl.Service(Map.empty<Types.EngineId, Acl.EngineAcl>()),
	Metadata.Service(Map.empty<Types.EngineId, Types.Metadata>()),
	NameSlugIndex.Service(Map.empty<NameSlugIndex.Key, Types.EngineId>()),
	Members.Service(Members.empty())
);

func seed(id : Types.EngineId, deleted : Bool) {
	let engine : Types.Engine = {
		id;
		owner;
		subnet_id = null;
		node_ids = [];
		created_at = 0;
		deleted_at = if (deleted) ?1 else null;
		subscription_id = null;
		engine_operator_id = null;
		all_in_one = null;
	};
	switch (engines.backfill({ engine; metadata = { name = id; slug = id }; admins = [] })) {
		case (#ok()) ();
		case (#err e) Runtime.trap("seed refused: " # debug_show (e));
	};
};

// Seeded out of order: the page is in id order all the same.
seed("e3", false);
seed("e1", false);
seed("e5", false);
seed("e2", true);
seed("e4", false);
seed("e6", false);

let all = func(_ : Types.Engine) : Bool = true;
let ids = func(page : { engines : [Types.Engine]; next : ?Types.EngineId }) : [Types.EngineId] = Array.map<Types.Engine, Types.EngineId>(page.engines, func(e) = e.id);

// Everything not deleted, in id order, in one page.
let whole = engines.page(null, 100, all);
assert ids(whole) == ["e1", "e3", "e4", "e5", "e6"];
assert whole.next == null;

// Two at a time: `next` is the first engine of the following page, and a
// deleted engine counts toward no page.
let first = engines.page(null, 2, all);
assert ids(first) == ["e1", "e3"];
assert first.next == ?"e4";
let second = engines.page(first.next, 2, all);
assert ids(second) == ["e4", "e5"];
assert second.next == ?"e6";
let third = engines.page(second.next, 2, all);
assert ids(third) == ["e6"];
assert third.next == null;

// A page that ends on the last engine has no `next`.
assert engines.page(?"e5", 2, all).next == null;

// A `start` no engine has starts at the next one.
assert ids(engines.page(?"e2", 100, all)) == ["e3", "e4", "e5", "e6"];
assert ids(engines.page(?"e7", 100, all)) == [];

// An engine `keep` refuses is skipped without counting toward the page.
let notE3 = func(e : Types.Engine) : Bool = e.id != "e3";
let kept = engines.page(null, 2, notE3);
assert ids(kept) == ["e1", "e4"];
assert kept.next == ?"e5";
// A hidden engine is never `next`: the walk moves past it.
assert engines.page(null, 1, notE3).next == ?"e4";

// `keep` never sees a deleted engine.
ignore engines.page(null, 100, func(e) { assert not Text.equal(e.id, "e2"); true });

// --- `hasBuilt`: owners of an engine the canister built ---------------------

do {
	let buyer = Principal.fromText("aaaaa-aa");
	let builtBefore = Principal.fromText("rrkah-fqaaa-aaaaa-aaaaq-cai");
	let subnet = Principal.fromText("ryjl3-tyaaa-aaaaa-aaaba-cai");
	let base : Types.Engine = {
		id = "";
		owner;
		subnet_id = null;
		node_ids = [];
		created_at = 0;
		deleted_at = null;
		subscription_id = null;
		engine_operator_id = null;
		all_in_one = null;
	};
	// A store as an upgrade finds it: an engine with a subnet, deleted since,
	// and a reservation never built.
	let store = Map.empty<Types.EngineId, Types.Engine>();
	Map.add(store, Text.compare, "b1", { base with id = "b1"; owner = builtBefore; subnet_id = ?subnet; deleted_at = ?(5 : Types.Timestamp) });
	Map.add(store, Text.compare, "r1", { base with id = "r1"; owner = buyer });
	let service = Engines.Service(
		store,
		Acl.Service(Map.empty<Types.EngineId, Acl.EngineAcl>()),
		Metadata.Service(Map.empty<Types.EngineId, Types.Metadata>()),
		NameSlugIndex.Service(Map.empty<NameSlugIndex.Key, Types.EngineId>()),
		Members.Service(Members.empty())
	);
	assert service.hasBuilt(builtBefore);
	// A reservation is no build: its owner has paid for nothing yet.
	assert not service.hasBuilt(buyer);
	// Its subnet built, they have.
	switch (service.stampSubnet("r1", subnet)) {
		case (#ok _) ();
		case (#err e) Runtime.trap("stamp refused: " # debug_show (e));
	};
	assert service.hasBuilt(buyer);

	// A backfilled engine with a subnet counts; one without does not.
	assert not engines.hasBuilt(owner);
	seed("e7", false);
	assert not engines.hasBuilt(owner);
	switch (engines.backfill({ engine = { base with id = "e8"; subnet_id = ?subnet }; metadata = { name = "e8"; slug = "e8" }; admins = [] })) {
		case (#ok()) ();
		case (#err e) Runtime.trap("backfill refused: " # debug_show (e));
	};
	assert engines.hasBuilt(owner);
};

Debug.print("ENGINE CANISTER ENGINES OK");
