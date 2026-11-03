/// Migration 13 — plain `type4` nodes can be priced.
///
/// `NodeType` gains `#type4`, the registry class the engines adopted on it
/// run on (dfinity-prod and the Pakistan engine), so a `type4` price row can
/// bill them. Like a dense node, a `type4` node pays its provider nothing: its
/// whole gross burns (`Payments.rewardsProvider`). moc refuses the widening as
/// an implicit upgrade (M0170: the element type of a mutable `Map` is
/// invariant), so every price row, quote and billing cycle is re-emitted at
/// the widened type, unchanged.
///
/// Reads the frozen `Marketplace.V1PriceEntry` and `ManagedLifecycle.V1Quote`
/// / `V1BillingCycle` shapes, what every environment has; the `V2*` it writes
/// are frozen here, for a later step changing them to read.

import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Order "mo:core/Order";
import Text "mo:core/Text";

import ManagedLifecycleMigration "20260918_000000_ManagedLifecycle";
import MarketplaceMigration "20260901_000000_Marketplace";

module {
	type V1PriceEntry = MarketplaceMigration.V1PriceEntry;
	type V1Quote = ManagedLifecycleMigration.V1Quote;
	type V1BillingCycle = ManagedLifecycleMigration.V1BillingCycle;

	public type V2NodeType = {
		#type4;
		#type4_1;
		#type4_2;
		#type4_3;
		#type4_4;
		#type4_5;
	};

	public type V2PriceEntry = {
		node_type : V2NodeType;
		dc : ?Text;
		provider : ?Principal;
		price : MarketplaceMigration.V1Price;
		updated_at : Int64;
	};

	public type V2QuotedNode = {
		node_id : Principal;
		provider : Principal;
		node_type : V2NodeType;
		dc : ?Text;
		price : MarketplaceMigration.V1Price;
	};

	public type V2Quote = {
		subscription_id : Nat;
		engine_id : Text;
		nodes : [V2QuotedNode];
		account : { owner : Principal; subaccount : Blob };
		required : Nat;
		expires_at : Int64;
		created_at : Int64;
		replica_version : Text;
		extra_subnet_admins : [Principal];
	};

	public type V2BilledNode = {
		node : V2QuotedNode;
		days : Nat;
		net : Nat;
		gross : Nat;
		joined_at : Int64;
		left_at : ?Int64;
		guaranteed_until : Int64;
		guaranteed_days_left : Nat;
	};

	public type V2BillingCycle = {
		subscription_id : Nat;
		cycle_number : Nat;
		started_at : Int64;
		ends_at : Int64;
		next_check_at : Int64;
		closed_at : ?Int64;
		nodes : [V2BilledNode];
		total_gross : Nat;
		total_net : Nat;
		fee_share : Nat;
	};

	public type Key = (Nat, Nat);

	func compareKey(a : Key, b : Key) : Order.Order {
		switch (Nat.compare(a.0, b.0)) {
			case (#equal) Nat.compare(a.1, b.1);
			case other other;
		};
	};

	public func migration(
		old : {
			var prices : Map.Map<Text, V1PriceEntry>;
			var engineQuotes : Map.Map<Nat, V1Quote>;
			var billingCycles : Map.Map<Key, V1BillingCycle>;
		}
	) : {
		var prices : Map.Map<Text, V2PriceEntry>;
		var engineQuotes : Map.Map<Nat, V2Quote>;
		var billingCycles : Map.Map<Key, V2BillingCycle>;
	} {
		let prices = Map.empty<Text, V2PriceEntry>();
		for ((key, entry) in Map.entries(old.prices)) {
			Map.add(prices, Text.compare, key, priceOf(entry));
		};
		let engineQuotes = Map.empty<Nat, V2Quote>();
		for ((id, quote) in Map.entries(old.engineQuotes)) {
			Map.add(engineQuotes, Nat.compare, id, quoteOf(quote));
		};
		let billingCycles = Map.empty<Key, V2BillingCycle>();
		for ((key, cycle) in Map.entries(old.billingCycles)) {
			Map.add(billingCycles, compareKey, key, cycleOf(cycle));
		};
		{
			var prices = prices;
			var engineQuotes = engineQuotes;
			var billingCycles = billingCycles;
		};
	};

	func priceOf(entry : V1PriceEntry) : V2PriceEntry = entry;

	func quoteOf(quote : V1Quote) : V2Quote = quote;

	func cycleOf(cycle : V1BillingCycle) : V2BillingCycle = cycle;
};
