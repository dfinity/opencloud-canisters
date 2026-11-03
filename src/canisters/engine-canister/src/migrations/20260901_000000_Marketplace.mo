/// Migration 2 — node marketplace.
///
/// Purely additive: introduces the marketplace state. No existing field
/// is read or transformed, so everything else carries through unchanged
/// (input = `{}`, output = the new fields only).
///
///   * `prices`         — the single flat price table keyed by
///                        `"[provider,]type[,dc]"` (empty);
///   * `vettedProviders`— the set of principals allowed to set their own
///                        prices (empty);
///   * `networkFee`     — the fraction (e.g. 0.25) added to a net price
///                        to derive gross; seeded to the default and
///                        changeable later by a platform admin.
///
/// No prices are seeded — an FX rate must not be baked into a migration.
/// Platform admins set the initial defaults via `adminSetPrice` after
/// deploy.
///
/// The price table is minted at the frozen `V1*` shapes. They were the live
/// `Types` shapes until `20261009_000000_NodeTypeType4` widened `NodeType`,
/// and had not changed since this step was applied: pinned then, so that
/// step reads what this one wrote.

import Map "mo:core/Map";

import Marketplace "../Marketplace";
import Types "../Types";

module {

	public type V1NodeType = {
		#type4_1;
		#type4_2;
		#type4_3;
		#type4_4;
		#type4_5;
	};

	public type V1Price = { net_cycles : Nat; gross_cycles : Nat };

	public type V1PriceEntry = {
		node_type : V1NodeType;
		dc : ?Text;
		provider : ?Principal;
		price : V1Price;
		updated_at : Int64;
	};

	public func migration(_ : {}) : {
		var prices : Map.Map<Text, V1PriceEntry>;
		var vettedProviders : Marketplace.VettedProviders;
		var networkFee : Types.NetworkFee;
	} {
		{
			var prices = Map.empty<Text, V1PriceEntry>();
			var vettedProviders = Map.empty<Principal, ()>();
			var networkFee = Marketplace.DEFAULT_NETWORK_FEE;
		};
	};
};
