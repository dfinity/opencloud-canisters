/// Runs `20261009_000000_NodeTypeType4` on synthetic stores in the shape
/// every environment stores and traps on the first mismatch. Driven by the
/// backend integration test `engine_canister_migration_tests` through
/// `moc -r`; not part of the canister build.
///
/// What it pins: every price row, quote and billing cycle comes through at the
/// widened `NodeType`, under the same key and with nothing on it changed.

import Debug "mo:core/Debug";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Order "mo:core/Order";
import Principal "mo:core/Principal";
import Text "mo:core/Text";

import ManagedLifecycleMigration "../src/migrations/20260918_000000_ManagedLifecycle";
import MarketplaceMigration "../src/migrations/20260901_000000_Marketplace";
import Migration "../src/migrations/20261009_000000_NodeTypeType4";

let provider = Principal.fromText("aaaaa-aa");
let price = { net_cycles = 80; gross_cycles = 100 };

let prices = Map.empty<Text, MarketplaceMigration.V1PriceEntry>();
let byDefault : MarketplaceMigration.V1PriceEntry = {
	node_type = #type4_1;
	dc = null;
	provider = null;
	price;
	updated_at = 1;
};
let byDc : MarketplaceMigration.V1PriceEntry = {
	node_type = #type4_5;
	dc = ?"ge1";
	provider = ?provider;
	price;
	updated_at = 2;
};
Map.add(prices, Text.compare, "type4.1", byDefault);
Map.add(prices, Text.compare, "aaaaa-aa,type4.5,ge1", byDc);

let node : ManagedLifecycleMigration.V1QuotedNode = {
	node_id = provider;
	provider;
	node_type = #type4_3;
	dc = ?"ge1";
	price;
};

let quote : ManagedLifecycleMigration.V1Quote = {
	subscription_id = 12;
	engine_id = "engine-12";
	nodes = [node];
	account = { owner = provider; subaccount = "\01" : Blob };
	required = 700;
	expires_at = 3;
	created_at = 2;
	replica_version = "v";
	extra_subnet_admins = [];
};
let quotes = Map.empty<Nat, ManagedLifecycleMigration.V1Quote>();
Map.add(quotes, Nat.compare, 12, quote);

func compareKey(a : Migration.Key, b : Migration.Key) : Order.Order {
	switch (Nat.compare(a.0, b.0)) {
		case (#equal) Nat.compare(a.1, b.1);
		case other other;
	};
};

let cycles = Map.empty<Migration.Key, ManagedLifecycleMigration.V1BillingCycle>();
func cycle(id : Nat, number : Nat) : ManagedLifecycleMigration.V1BillingCycle = {
	subscription_id = id;
	cycle_number = number;
	started_at = 10;
	ends_at = 20;
	next_check_at = 11;
	closed_at = null;
	nodes = [{
		node;
		days = 1;
		net = 80;
		gross = 100;
		joined_at = 10;
		left_at = null;
		guaranteed_until = 10;
		guaranteed_days_left = 0;
	}];
	total_gross = 100;
	total_net = 80;
	fee_share = 20;
};
Map.add(cycles, compareKey, (7, 0), cycle(7, 0));
Map.add(cycles, compareKey, (7, 1), cycle(7, 1));

let out = Migration.migration({
	var prices = prices;
	var engineQuotes = quotes;
	var billingCycles = cycles;
});

assert Map.size(out.prices) == 2;
assert Map.get(out.prices, Text.compare, "type4.1") == ?{
	node_type = #type4_1;
	dc = null;
	provider = null;
	price;
	updated_at = 1;
};
switch (Map.get(out.prices, Text.compare, "aaaaa-aa,type4.5,ge1")) {
	case (?entry) assert entry.node_type == #type4_5 and entry.dc == ?"ge1" and entry.updated_at == 2;
	case null assert false;
};

assert Map.size(out.engineQuotes) == 1;
switch (Map.get(out.engineQuotes, Nat.compare, 12)) {
	case (?q) {
		assert q.engine_id == "engine-12" and q.required == 700 and q.account.subaccount == ("\01" : Blob);
		assert q.nodes.size() == 1 and q.nodes[0].node_type == #type4_3 and q.nodes[0].price == price;
	};
	case null assert false;
};

assert Map.size(out.billingCycles) == 2;
for (((id, number), c) in Map.entries(out.billingCycles)) {
	assert id == 7 and c.subscription_id == id and c.cycle_number == number;
	assert c.total_gross == 100 and c.fee_share == 20 and c.closed_at == null;
	assert c.nodes.size() == 1 and c.nodes[0].node.node_type == #type4_3 and c.nodes[0].gross == 100;
};

Debug.print("NODE TYPE TYPE4 MIGRATION OK");
