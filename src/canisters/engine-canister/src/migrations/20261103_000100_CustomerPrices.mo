/// Migration 24 — a provider's prices for one customer.
///
/// One new store, empty: `customerPrices`, the prices a provider sets for the
/// nodes one customer's engines take (`setCustomerPrice`), keyed
/// `"customer,provider,type[,dc]"`. Empty, so every node keeps pricing off the
/// public table until a provider sets one.
///
/// Output-only, so existing state carries through unchanged. The shape is
/// spelled out rather than read off `Types` so this step keeps type-checking
/// against what it wrote should the live type ever change.

import Map "mo:core/Map";

module {
	type NodeType = {
		#type4;
		#type4_1;
		#type4_2;
		#type4_3;
		#type4_4;
		#type4_5;
	};

	type CustomerPriceEntry = {
		customer : Principal;
		provider : Principal;
		node_type : NodeType;
		dc : ?Text;
		net_cycles : Nat;
		updated_at : Int64;
	};

	public func migration(_ : {}) : {
		var customerPrices : Map.Map<Text, CustomerPriceEntry>;
	} {
		{ var customerPrices = Map.empty<Text, CustomerPriceEntry>() };
	};
};
