/// Runs `20261008_000000_ProxyCallerSubnet` on synthetic proxies in the shape
/// every environment stores and traps on the first mismatch. Driven by the
/// backend integration test `engine_canister_migration_tests` through
/// `moc -r`; not part of the canister build.
///
/// What it pins: a proxy funded from its engine's current subscription gets
/// that engine's subnet as its callers', and every other proxy none — one of
/// an earlier subscription under the id, one whose engine has no subnet or no
/// record; every other field comes through unchanged; the engines and the
/// subscription index are carried over as they are; and new proxies are left
/// for the cycles minting canister to place.

import Debug "mo:core/Debug";
import Map "mo:core/Map";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";
import Text "mo:core/Text";

import ProxiesMigration "../src/migrations/20261005_000000_Proxies";
import Migration "../src/migrations/20261008_000000_ProxyCallerSubnet";

let owner = Principal.fromText("aaaaa-aa");
let subnet = Principal.fromText("2vxsx-fae");
let placed = Principal.fromText("rwlgt-iiaaa-aaaaa-aaaaa-cai");
let range = { start = placed; end = placed };

func engine(id : Text, subnetId : ?Principal) : Migration.V4Engine = {
	id;
	owner;
	subnet_id = subnetId;
	node_ids = [owner];
	created_at = 1;
	deleted_at = null;
	subscription_id = null;
	engine_operator_id = null;
	all_in_one = null;
};

func proxy(engineId : Text, proxyId : Text, subscriptionId : Nat) : ProxiesMigration.V1EngineProxy = {
	engine_id = engineId;
	proxy_id = proxyId;
	subscription_id = subscriptionId;
	state = #Ready({ canister_id = placed });
	initial_cycles = 3;
	allowance = 7;
	low_threshold = 1;
	top_up_amount = 2;
	allowed_ranges = [range];
	subnet_id = ?placed;
	hour_started_at = ?5;
	sent_this_hour = 4;
	drawn = 9;
	created_by = owner;
	created_at = 11;
};

let engines = Map.empty<Text, Migration.V4Engine>();
Map.add(engines, Text.compare, "live", engine("live", ?subnet));
Map.add(engines, Text.compare, "building", engine("building", null));

// "live" bills subscription 2 now; it billed 1 before a hard delete took the
// engine and the id was backfilled again. "gone" has no record any more.
let subscriptionsByEngine = Map.empty<Text, Nat>();
Map.add(subscriptionsByEngine, Text.compare, "live", 2);
Map.add(subscriptionsByEngine, Text.compare, "building", 3);
Map.add(subscriptionsByEngine, Text.compare, "gone", 4);

let proxies : ProxiesMigration.V1Store = Map.empty();
func put(p : ProxiesMigration.V1EngineProxy) {
	let ofEngine = switch (Map.get(proxies, Text.compare, p.engine_id)) {
		case (?m) m;
		case null {
			let m = Map.empty<Text, ProxiesMigration.V1EngineProxy>();
			Map.add(proxies, Text.compare, p.engine_id, m);
			m;
		};
	};
	Map.add(ofEngine, Text.compare, p.proxy_id, p);
};
put(proxy("live", "current", 2));
put(proxy("live", "earlier", 1));
put(proxy("building", "unplaced", 3));
put(proxy("gone", "orphan", 4));

let out = Migration.migration({
	var proxies;
	var engines;
	var subscriptionsByEngine;
});

func migrated(engineId : Text, proxyId : Text) : Migration.V2EngineProxy {
	let ?ofEngine = Map.get(out.proxies, Text.compare, engineId) else Runtime.trap("no proxies of " # engineId);
	let ?p = Map.get(ofEngine, Text.compare, proxyId) else Runtime.trap("no proxy " # proxyId);
	p;
};

assert migrated("live", "current").caller_subnet == ?subnet;
assert migrated("live", "earlier").caller_subnet == null;
assert migrated("building", "unplaced").caller_subnet == null;
assert migrated("gone", "orphan").caller_subnet == null;

// Everything else as it was.
let p = migrated("live", "current");
assert p.engine_id == "live" and p.proxy_id == "current" and p.subscription_id == 2;
assert p.initial_cycles == 3 and p.allowance == 7 and p.low_threshold == 1 and p.top_up_amount == 2;
assert p.subnet_id == ?placed and p.hour_started_at == ?5 and p.sent_this_hour == 4 and p.drawn == 9;
assert p.created_by == owner and p.created_at == 11;
switch (p.state) {
	case (#Ready { canister_id }) assert canister_id == placed;
	case _ assert false;
};
assert Map.size(out.proxies) == 3;
let ?live = Map.get(out.proxies, Text.compare, "live") else Runtime.trap("no proxies of live");
assert Map.size(live) == 2;

assert Map.size(out.engines) == 2;
assert Map.get(out.subscriptionsByEngine, Text.compare, "gone") == ?4;
assert out.proxySubnet == null;

Debug.print("PROXY CALLER SUBNET MIGRATION OK");
